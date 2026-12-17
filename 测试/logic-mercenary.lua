-- logic-mercenary.lua —— 佣兵团（logic/mercenary.lua）离线单测
--
-- 覆盖点：
--   1. SetMercenaryCS → SetMercenarySC 同 subID(1001)，errCode 必须 eErrOK
--   2. 成功路径必须补刷 3 个属性：242(字符串, valueType=1) / 252 / 262
--      —— 客户端 SETMERCENARYSC 处理器读的是 User 属性，不是回包字段
--   3. 242 不能留在 props 里（dense 只发 >=244，但显式清掉防以后改区间炸 int32）
--   4. UnlockMercenaryCS → UnlockMercenarySC(errOK)，解锁记录进存档
--   5. MercenaryPartSC 用 MercenaryConfig 全解锁；配置缺失时给空列表也不崩

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local Logic = require "logic.init"
local store_mod = require "data.store"
local merc = require "logic.mercenary"

Logic.install()

local pass, fail = 0, 0
local function ok(cond, msg)
    if cond then pass = pass + 1
    else fail = fail + 1; print("  FAIL: " .. msg) end
end

local function newCtx(store)
    local frames = {}
    return {
        role = "game",
        store = store,
        frames = frames,
        respond = function(cmdID, subID, msg)
            frames[#frames + 1] = { cmd = cmdID, sub = subID, msg = msg }
        end,
        parse = function() return nil end,
        store_dirty = function() end,
    }
end

local store = store_mod.new and store_mod.new() or store_mod.current()
store.account = { userId = 10001 }
store.user = nil
local user = require("logic.thing").ensureUser(store)

-- 1) 改名 + 换旗
local ctx = newCtx(store)
local req = pbwrap.new("MercenaryMsg_pb", "SetMercenaryCS")
req.name = "银月骑士团"
req.flag = 12345
req.emblemFlag = 7
merc.setMercenaryReq(ctx, req)

local scFrame, nameBrush, flagBrush, emblemBrush
for _, f in ipairs(ctx.frames) do
    if f.cmd == C.cmd.MERCENARY and f.sub == C.pb.Mercenary.eSetMercenaryCSC then scFrame = f end
    if f.cmd == C.cmd.THING and f.sub == C.pb.Thing.eBrushPropSC then
        if f.msg.propID == C.prop.USER_PROP_LEAGUENAME then nameBrush = f
        elseif f.msg.propID == C.prop.USER_PROP_LEAGUEFLAG then flagBrush = f
        elseif f.msg.propID == C.prop.USER_PROP_EMBLEM_FLAG then emblemBrush = f end
    end
end

ok(scFrame ~= nil, "必须回 SetMercenarySC（cmd=7000 sub=1001）")
ok(scFrame and scFrame.msg.errCode == C.pb.Err.eErrOK, "errCode 必须是 eErrOK")
ok(scFrame and scFrame.msg.name == "银月骑士团", "回包 name 要回显")
ok(user.leagueName == "银月骑士团", "存档里的佣兵团名要更新")
ok(user.props[C.prop.USER_PROP_LEAGUEFLAG] == 12345, "252 旗帜属性要落存档")
ok(user.props[C.prop.USER_PROP_EMBLEM_FLAG] == 7, "262 徽记属性要落存档")

ok(nameBrush ~= nil, "必须补刷 USER_PROP_LEAGUENAME(242)，否则界面名称不变")
ok(nameBrush and nameBrush.msg.valueType == 1, "242 是字符串属性，valueType 必须是 1")
ok(nameBrush and nameBrush.msg.strValue == "银月骑士团", "strValue 要带新名字")
ok(flagBrush and flagBrush.msg.valueType == 0 and flagBrush.msg.intValue == 12345,
    "252 用 valueType=0 + intValue")
ok(emblemBrush and emblemBrush.msg.valueType == 0 and emblemBrush.msg.intValue == 7,
    "262 用 valueType=0 + intValue")
ok(user.props[C.prop.USER_PROP_LEAGUENAME] == nil, "242 不能留在 props 里（防 dense 序列化炸 int32）")

-- 2) 超长名字截断
local ctx2 = newCtx(store)
local r2 = pbwrap.new("MercenaryMsg_pb", "SetMercenaryCS")
r2.name = string.rep("长", 40)
r2.flag = 1
merc.setMercenaryReq(ctx2, r2)
-- frames[1] 现在是刷属性帧（顺序断言要求它在回包前面），按 cmd 取回包
-- 注意：本文件 newCtx 造的是 {cmd=,sub=,msg=}，而 handleFrameRaw 回的是 {cmdID=,subID=,msg=}
local sc2
for _, f in ipairs(ctx2.frames) do
    if f.cmd == C.cmd.MERCENARY then sc2 = f.msg end
end
ok(sc2 ~= nil, "截断用例必须收到 SetMercenarySC")
sc2 = sc2 or {}
-- 客户端 limitStrLength 的上限是字节数（UIHelper.dec:2591 string.len(str)>len）
ok(#sc2.name == 15, "16 字节上限只能放下 5 个汉字(15B)，实际 " .. #sc2.name .. " 字节")
ok(#sc2.name % 3 == 0, "不能出现半个汉字的残字节，实际 " .. #sc2.name)
ok(merc.utf8Truncate(string.rep("长", 20), 16):sub(-3) == "长", "末字节必须落在码点边界")
ok(merc.utf8Truncate("abcdefghijklmnopq", 16) == "abcdefghijklmnop", "ASCII 按字节直切")

-- 3) req=nil：沿用存档名，不抛异常
local ctx3 = newCtx(store)
local okCall = pcall(merc.setMercenaryReq, ctx3, nil)
ok(okCall, "req=nil 时 handler 不能抛异常")

-- 4) 解锁
local ctx4 = newCtx(store)
local ur = pbwrap.new("MercenaryMsg_pb", "UnlockMercenaryCS")
ur.flagBg = 3
ur.flagIcon = 4
ur.flagEmblem = 5
merc.unlockMercenaryReq(ctx4, ur)
local usc = ctx4.frames[1]
ok(usc and usc.sub == C.pb.Mercenary.eUnLockMercenaryCSC, "解锁回包同 subID(1002)")
ok(usc and usc.msg.errCode == C.pb.Err.eErrOK, "解锁 errCode 必须 eErrOK")
ok(user.mercenaryUnlock and user.mercenaryUnlock.flagBg[3] == true, "解锁记录要落存档")
ok(user.mercenaryUnlock and user.mercenaryUnlock.flagEmblem[5] == true, "徽记解锁记录要落存档")

-- 5) MercenaryPartSC：无配置时是空列表；有配置时全量下发
local empty = merc.buildPartSC(store)
ok(empty ~= nil, "MercenaryPartSC 必须能构造")
ok(#empty.flagBgs == 0, "客户端配置缺失时 flagBgs 为空（不崩）")

_G.MercenaryConfig = {
    mercenaryFlag = {
        flagBg     = { { id = 1, path = "a" }, { id = 2, path = "b" } },
        flagIcon   = { { id = 11, path = "c" } },
        flagEmblem = { { id = 21, path = "d" }, { id = 22, path = "e" } },
    },
}
local full = merc.buildPartSC(store)
ok(#full.flagBgs == 2, "flagBgs 应下发 2 个解锁 id，实际 " .. #full.flagBgs)
ok(#full.flagIcons == 1, "flagIcons 应下发 1 个")
ok(#full.flagEmblem == 2, "flagEmblem 应下发 2 个")
_G.MercenaryConfig = nil

-- 6) 路由登记（GAME 通道的 pending 由 login.flushPendingGroups 消费，这里只验路由存在）
local routes = Logic.ROUTES
local found = 0
for _, r in ipairs(routes) do
    if r[1] == C.cmd.MERCENARY or r[1] == C.cmd.SOCIAL then found = found + 1 end
end
ok(found >= 5, "必须登记 5 条 4000/7000 路由，实际 " .. found)

-- 7) 类名解析：枚举名去 e 之后不一定是类名，解析不出来 ⇒ parseRequest 返回 nil
--    ⇒ handler 只能拿到 nil，真机表现是「点了确认但服务端读到旧值」。
--    eSetMercenaryCSC / eUnLockMercenaryCSC 都多一个 C，且 UnLock 的大小写也不对。
ok(Logic.requestClassName(C.cmd.MERCENARY, C.pb.Mercenary.eSetMercenaryCSC) == "SetMercenaryCS",
    "SetMercenaryCSC 必须解析到类 SetMercenaryCS（实际 " ..
    tostring(Logic.requestClassName(C.cmd.MERCENARY, C.pb.Mercenary.eSetMercenaryCSC)) .. "）")
ok(Logic.requestClassName(C.cmd.MERCENARY, C.pb.Mercenary.eUnLockMercenaryCSC) == "UnlockMercenaryCS",
    "UnLockMercenaryCSC 必须解析到类 UnlockMercenaryCS（实际 " ..
    tostring(Logic.requestClassName(C.cmd.MERCENARY, C.pb.Mercenary.eUnLockMercenaryCSC)) .. "）")
ok(Logic.requestClassName(C.cmd.SOCIAL, C.pb.Social.eReqGetRankList) == "GetRankListCS",
    "eReqGetRankList 必须解析到类 GetRankListCS")

-- 端到端：真发一帧 SetMercenaryCS 字节流，回包里名字必须是新名字
local frames2 = Logic.handleFrameRaw("game", C.cmd.MERCENARY,
    C.pb.Mercenary.eSetMercenaryCSC,
    (function()
        local m = C.pb.Mercenary.SetMercenaryCS()
        m.name, m.flag, m.emblemFlag = "霜狼团", 5, 2
        return m:SerializeToString()
    end)())
local reply = nil
for _, f in ipairs(frames2 or {}) do
    -- 必须同时判 cmdID：刷属性帧走 eThingMsg，而它的 eThingBrushPropMsgSC 也是 1001，
    -- 只按 subID 过滤会拿到 Thing 的帧再按 Mercenary 解码 → 字段全空（踩过一次）。
    if f.cmdID == C.cmd.MERCENARY and f.subID == C.pb.Mercenary.eSetMercenaryCSC then
        reply = f
    end
end
ok(reply ~= nil, "SetMercenaryCS 必须有回包")
-- handleFrameRaw 返回的是**未序列化**帧（{cmdID, subID, msg}），不是 handleFrame 的 data。
-- 只有走 pbwrap.encode 之后才是字节流；这里直接读 msg，省一次编解码。
local rmsg = reply and (reply.msg or pbwrap.decode("MercenaryMsg_pb", "SetMercenarySC", reply.data))
ok(rmsg and rmsg.name == "霜狼团", "回包名字必须是请求里的新名字（实际 " ..
    tostring(rmsg and rmsg.name) .. "）")
ok(rmsg and rmsg.flag == 5, "回包旗帜 id 必须回显 5（实际 " .. tostring(rmsg and rmsg.flag) .. "）")

-- 顺序断言：客户端在收到 SetMercenarySC 的那一帧就同步派发事件并读 User 属性重画，
-- 所以刷属性帧必须排在回包前面。反过来的真机表现是「日志已是新名字、头部还是旧名字」。
local idxBrush, idxReply = 0, 0
for i, f in ipairs(frames2 or {}) do
    if f.cmdID == C.cmd.THING then idxBrush = i end
    if f.cmdID == C.cmd.MERCENARY then idxReply = i end
end
ok(idxBrush > 0 and idxBrush < idxReply,
    "刷属性帧必须早于 SetMercenarySC（brush=" .. idxBrush .. " reply=" .. idxReply .. "）")

-- 登录补发：242 是字符串属性、落在属性整段区间外，登录请求本身带不下来，
-- 必须靠 pushUserFlagFrames 主动补一针，否则重启后头部回落成默认名。
local ctx4 = newCtx(store)
user.leagueName = "霜狼团"
user.props[C.prop.USER_PROP_LEAGUEFLAG] = 5
user.props[C.prop.USER_PROP_EMBLEM_FLAG] = 2
merc.pushUserFlagFrames(ctx4, store)
ok(#ctx4.frames == 3, "补发必须正好三帧（实际 " .. #ctx4.frames .. "）")
local seenName, seenFlag, seenEmblem = false, false, false
for _, f in ipairs(ctx4.frames) do
    if f.cmd == C.cmd.THING and f.msg.propID == C.prop.USER_PROP_LEAGUENAME then
        seenName = (f.msg.valueType == 1 and f.msg.strValue == "霜狼团")
    end
    if f.cmd == C.cmd.THING and f.msg.propID == C.prop.USER_PROP_LEAGUEFLAG then
        seenFlag = (f.msg.valueType == 0 and f.msg.intValue == 5)
    end
    if f.cmd == C.cmd.THING and f.msg.propID == C.prop.USER_PROP_EMBLEM_FLAG then
        seenEmblem = (f.msg.valueType == 0 and f.msg.intValue == 2)
    end
end
ok(seenName, "242 必须以 valueType=1 + strValue 下发")
ok(seenFlag, "252 必须以 valueType=0 + intValue=5 下发")
ok(seenEmblem, "262 必须以 valueType=0 + intValue=2 下发")

print(string.format("logic-mercenary: PASS=%d FAIL=%d", pass, fail))
os.exit(fail == 0 and 0 or 1)
