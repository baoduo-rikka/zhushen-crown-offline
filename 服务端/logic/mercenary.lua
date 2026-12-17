--------------------------------------------------------------------------------
-- mercenary.lua —— 佣兵团（eMercenaryMsg = 7000）：改名 / 换旗 / 解锁
--
-- 【真机现象】佣兵团界面「变更旗帜」「改名」点了没反应；旗帜选择窗里全是锁。
--   原因：服务端没有 7000 的路由，SetMercenaryCS / UnlockMercenaryCS 无回包，
--   而且登录时也没下发 MercenaryPartSC（解锁列表为空 ⇒ isUnlockFlagBg 恒 false）。
--
-- 【客户端链路（已核对）】
--   windows/main/MercenaryWnd.dec:694-705 onChangeFlag
--     WindowManager:setWndVisible(WindowID.ChangeFlagWnd,true,true):init(body)
--     body.emblemFlag / params = {iconColor, iconId, bgColor, bgId}
--     callBack(flagID, emblemFlag) → controller_:SetMercenaryCS(name, flagID, emblemFlag)
--   windows/general/ChangeFlagWnd.dec:196
--     isLock = not part:isUnlockFlagBg(data.id)     ← 依赖 MercenaryPart 的解锁列表
--     flagBg / flagIcon / flagEmblem 三个下拉的候选来自
--     MercenaryConfig.mercenaryFlag.flagBg / flagIcon / flagEmblem（客户端配置表）
--   net/RunGameState.dec:3235-3245 SetMercenarySC(ret)
--     errCode ~= eErrOK → printMsg + MercenaryChangeName:clearInput() 并 return
--     成功 → 关闭 MercenaryChangeName、派发 EventID.SETMERCENARYSC、关闭 MercenaryCreateWnd
--   windows/main/MercenaryWnd.dec:717-727 SETMERCENARYSC 处理器
--     **重读 User 的属性**（不是读回包字段）：
--       getProp(USER_PROP_LEAGUENAME=242)  字符串
--       getProp(USER_PROP_LEAGUEFLAG=252)  整数（旗帜打包值）
--       getProp(USER_PROP_EMBLEM_FLAG=262) 整数
--   ⇒ 只回 SetMercenarySC 不刷属性，界面名称/旗帜不会变。必须补刷属性帧。
--
-- 【刷属性帧】ThingMsg_pb.ThingBrushPropMsgSC { uid, propID, valueType, intValue, strValue }
--   app/thing/thingfactory.dec:277-282
--     if ret.valueType == 0 then newValue = ret.intValue
--     elseif ret.valueType == 1 then newValue = ret.strValue end
--   ⇒ 字符串属性（242）必须 valueType=1，否则 setProp 会把 nil 写进 User。
--
-- 【242 不能进稠密数组】logic/pbwrap.lua:165-180 的 dense 只遍历
--   [minProp, maxProp] = [USER_PROP_USERID=244, ...]，242 在区间外，
--   所以把字符串写进 props[242] 不会被序列化成 int32（安全，但仍显式清掉更稳）。
--------------------------------------------------------------------------------

local M = {}

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"

local P = C.prop
local E = C.pb.Mercenary

local NAME_MAX = 16   -- 客户端 MERCENARY_NAME_LEN_MAX，单位是**字节**（见下方 utf8Truncate）

--------------------------------------------------------------------------------
-- UTF-8 安全截断（按字节上限，回退到码点边界）
--
-- 客户端 app/base/UIHelper.dec:2590-2596 limitStrLength(str,len)：
--     if string.len(str) > len then return string.sub(str, 1, getSubStrIndex(str,len)) end
--   ⇒ 上限是 **string.len = 字节数**，再用 getSubStrIndex 回退到完整字符。
--   所以服务端必须给 <=16 字节且尾部完整：16 字节里塞 5 个汉字（15B）刚好，
--   第 6 个汉字会切在 1/3 处 → 客户端显示乱码方块，且名字回存后越来越脏。
--------------------------------------------------------------------------------
local function utf8Truncate(s, maxBytes)
    if type(s) ~= "string" then return s end
    if not maxBytes or maxBytes <= 0 then return "" end
    if #s <= maxBytes then return s end
    local cut = maxBytes
    while cut >= 1 do
        local b = s:byte(cut + 1)          -- 截断点后的第一个字节
        if b == nil then break end
        if b < 0x80 or b >= 0xC0 then break end  -- 是字符首字节/ASCII ⇒ 边界合法
        cut = cut - 1                       -- 0x80-0xBF 是续字节 ⇒ 切到字中间了
    end
    return s:sub(1, cut)
end
M.utf8Truncate = utf8Truncate

--------------------------------------------------------------------------------
-- 可解锁旗帜：从客户端配置表取
--
-- MercenaryConfig.mercenaryFlag = { flagBg = {...}, flagIcon = {...}, flagEmblem = {...} }
-- 每项 { id, path, unLockCost?, countryId? }；单机版全部解锁（不判 unLockCost）。
-- 配置缺失（单测）时给空列表：重复字段为空合法，客户端下拉为空但不会崩。
--------------------------------------------------------------------------------
local function flagNode()
    local cfg = rawget(_G, "MercenaryConfig")
    return cfg and cfg.mercenaryFlag or nil
end

local function collectIds(list)
    local ids = {}
    if type(list) ~= "table" then return ids end
    local seen = {}
    local function push(v)
        local id = (type(v) == "table" and v.id) or v
        if type(id) == "number" and id > 0 and not seen[id] then
            seen[id] = true
            ids[#ids + 1] = id
        end
    end
    for _, v in ipairs(list) do push(v) end
    if #ids == 0 then
        for _, v in pairs(list) do push(v) end
    end
    table.sort(ids)
    return ids
end

function M.buildPartSC(store)
    local msg = pbwrap.new("MercenaryMsg_pb", "MercenaryPartSC")
    local node = flagNode() or {}
    pbwrap.fillRepeated(msg, "flagBgs",    collectIds(node.flagBg))
    pbwrap.fillRepeated(msg, "flagIcons",  collectIds(node.flagIcon))
    pbwrap.fillRepeated(msg, "flagEmblem", collectIds(node.flagEmblem))
    return msg
end

--------------------------------------------------------------------------------
-- 属性刷帧
--------------------------------------------------------------------------------
local function brushInt(ctx, uid, propID, value)
    local msg = pbwrap.new("ThingMsg_pb", "ThingBrushPropMsgSC")
    msg.uid = uid
    msg.propID = propID
    msg.valueType = 0
    msg.intValue = value
    ctx.respond(C.cmd.THING, C.pb.Thing.eBrushPropSC, msg)
end

local function brushStr(ctx, uid, propID, value)
    local msg = pbwrap.new("ThingMsg_pb", "ThingBrushPropMsgSC")
    msg.uid = uid
    msg.propID = propID
    msg.valueType = 1        -- 1 = strValue（thingfactory.dec:279-282）
    msg.strValue = value
    ctx.respond(C.cmd.THING, C.pb.Thing.eBrushPropSC, msg)
end

--------------------------------------------------------------------------------
-- eSetMercenaryCSC(1001) → SetMercenarySC（同 subID）
--------------------------------------------------------------------------------
-- 把「佣兵团名 / 旗帜 / 徽记」这三条 User 属性重发给客户端。
-- 登录补发（login.flushPendingGroups）也调这个：242 是字符串且落在属性整段区间外，
-- 登录本身不会带下来，不补就永远是客户端默认值。
function M.pushUserFlagFrames(ctx, store)
    store = store or ctx.store
    local thing = require "logic.thing"
    local user = thing.ensureUser(store)
    local props = user.props or {}
    local uid = (store.user and store.user.uid) or 0
    local name = user.leagueName or C.OFFLINE.leagueName
    brushStr(ctx, uid, P.USER_PROP_LEAGUENAME, name)
    brushInt(ctx, uid, P.USER_PROP_LEAGUEFLAG, props[P.USER_PROP_LEAGUEFLAG] or 1)
    brushInt(ctx, uid, P.USER_PROP_EMBLEM_FLAG, props[P.USER_PROP_EMBLEM_FLAG] or 0)
end

function M.setMercenaryReq(ctx, req)
    local store = ctx.store
    local thing = require "logic.thing"
    local user = thing.ensureUser(store)
    local props = user.props

    local name = (req and req.name) or user.leagueName or C.OFFLINE.leagueName
    if type(name) ~= "string" or name == "" then
        name = user.leagueName or C.OFFLINE.leagueName
    end
    if #name > NAME_MAX then name = utf8Truncate(name, NAME_MAX) end

    local flag = (req and req.flag) or props[P.USER_PROP_LEAGUEFLAG] or 1
    if type(flag) ~= "number" or flag <= 0 then
        flag = props[P.USER_PROP_LEAGUEFLAG] or 1
    end
    local emblem = (req and req.emblemFlag) or props[P.USER_PROP_EMBLEM_FLAG] or 0

    -- 存档
    user.leagueName = name
    props[P.USER_PROP_LEAGUEFLAG] = flag
    props[P.USER_PROP_EMBLEM_FLAG] = emblem
    -- 242 在 dense 区间（244 起）之外，但显式清掉，避免以后有人把区间下移时炸 int32
    if props[P.USER_PROP_LEAGUENAME] ~= nil then
        props[P.USER_PROP_LEAGUENAME] = nil
    end

    local sc = pbwrap.new("MercenaryMsg_pb", "SetMercenarySC")
    sc.errCode = C.pb.Err.eErrOK
    sc.name = name
    sc.flag = flag
    sc.emblemFlag = emblem

    -- ⚠️ 顺序：三帧刷属性必须发在 SetMercenarySC **之前**。
    -- 界面重画的真实数据源是 User 属性（MercenaryWnd:717-727 → getLeagueName 读 242），
    -- 而客户端的 SETMERCENARYSC 事件在收到回包那一帧就同步派发、立刻读属性渲染。
    -- 先发回包 = 窗口拿到的是旧名字；真机实测就是「服务端日志已是 Frostwolf，
    -- 头部还挂着自由佣兵团」，直到下次开窗才变。把刷属性挪到前面，事件触发时属性已就位。
    local uid = (store.user and store.user.uid) or 0
    brushStr(ctx, uid, P.USER_PROP_LEAGUENAME, name)
    brushInt(ctx, uid, P.USER_PROP_LEAGUEFLAG, flag)
    brushInt(ctx, uid, P.USER_PROP_EMBLEM_FLAG, emblem)

    ctx.respond(C.cmd.MERCENARY, E.eSetMercenaryCSC, sc)

    print(string.format("[MERCDBG] SetMercenary name=%s flag=%s emblem=%s",
        tostring(name), tostring(flag), tostring(emblem)))
    return nil
end

--------------------------------------------------------------------------------
-- eUnLockMercenaryCSC(1002) → UnlockMercenarySC（同 subID）
--
-- 客户端 RunGameState.dec:3247-3259：errCode 非 OK 直接 return；
-- 成功 → MercenaryPart:update(ret) 再派发 UNLOCKMERCENARY_SC。
-- 单机版没有购买流程，任何解锁请求都直接成功并把该 id 记进存档。
--------------------------------------------------------------------------------
function M.unlockMercenaryReq(ctx, req)
    local store = ctx.store
    local user = store and store.user
    local unlocks = user and (user.mercenaryUnlock or {})
    if user then
        user.mercenaryUnlock = unlocks
        unlocks.flagBg     = unlocks.flagBg     or {}
        unlocks.flagIcon   = unlocks.flagIcon   or {}
        unlocks.flagEmblem = unlocks.flagEmblem or {}
    end

    local bg     = (req and req.flagBg) or 0
    local icon   = (req and req.flagIcon) or 0
    local emblem = (req and req.flagEmblem) or 0
    if bg > 0 then unlocks.flagBg[bg] = true end
    if icon > 0 then unlocks.flagIcon[icon] = true end
    if emblem > 0 then unlocks.flagEmblem[emblem] = true end

    local sc = pbwrap.new("MercenaryMsg_pb", "UnlockMercenarySC")
    sc.errCode = C.pb.Err.eErrOK
    sc.flagBg = bg
    sc.flagIcon = icon
    sc.flagEmblem = emblem
    ctx.respond(C.cmd.MERCENARY, E.eUnLockMercenaryCSC, sc)
    return nil
end

-- 给单测/调试用
M.NAME_MAX = NAME_MAX

return M
