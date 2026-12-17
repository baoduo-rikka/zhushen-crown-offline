--------------------------------------------------------------------------------
-- castle.lua —— 城堡（eCastleMsg 3009，离线版）
--
-- 【为什么必须有这个模块】
--   主界面点「城堡」页签 → MainWnd.dec:85-89 发 ENTER_CASTLE_ON_MAIN
--   → CastleWnd:onEnterCastle（app/windows/castle/CastleWnd.dec:148）
--     ① 先读 GameApp.user_:getCastleTriggerID()，<=0 直接弹 StringConfig 'notOpen'
--        （真机文案「暂未获得城堡」）。该值由 mapPart:addMapPoints 里
--        TriggersConfig.type == CASTLE_TRIGGER 的地图点写入 —— 地图侧已挂，
--        见 world.buildMapPointsSC。
--     ② 再读 castlePart:getName()，空串 → 派发 CASTLECREATE 打开起名窗
--        （CastleCreateWnd → CastleSetNameCS）。
--     ③ 之后 CastleOpenCS()，窗口数据全靠 CastlePartSC 里已有的缓存，
--        这条回包在客户端**没有** handler（RunGameState 的 castleMsg 表里
--        没有 eCastleOpenCS），所以必须由登录/心跳主动推 eCastlePartSC。
--
-- 【CastlePartSC 三个必填结构】app/thing/part/castlePart.dec:10-53
--   data.name                 城堡名，nil/空 → 起名窗
--   data.buildings[]          每项 {id, level, upStartTime}（DbEntity_pb.BUILDING）
--   data.library              图书馆：storyLogs/bookCollect/equipmentCollect/
--                             artifactCollect/exp/lv/rewardsLv —— init 里直接
--                             table.sort(library.storyLogs)，**缺了会抛错**
--   data.ancients[]           神殿祖先，可空
--
-- 【升级链路】CastleWnd:onCastle / BuildingUpgradeCostWnd.onSure 都发
--   CastleLevelUpCS{building, foods}（GameController.dec:528-541）。
--   客户端没有 CastleLevelUpSC 的 handler，升级结果靠 eCastleRefreshSC(1001)
--   推送同结构的 CastlePartSC → CastlePart:update（castlePart.dec:78-121）
--   → 逐个建筑发 CASTLE_PART_REFRESH + 成功飘字。
--   注意 update 里 `if build.upStartTime > 0 then return end`：
--   单机版升级一律即时完成（upStartTime = 0），否则要等世界时间推进。
--
-- 【建筑 id】base/global.dec:1165 BuildingTypeEnum，与
--   CastleConfig:getBuilding 的 BuildingKey 下标一一对应。
--   本模块初始只开放 castle=3 / market / smithy / mercenary / library=1，
--   其余（媒婆/训练所/神殿/家族/庄园/炼金/加工）留 lv0，由玩家自己花钱建。
--
-- 【扣费】客户端弹窗只负责「显示 + 灰按钮」：
--   CastleLevelUpWnd.dec:192-193   LootConfig:get(cfg.lvlup).rewards
--   BuildingUpgradeCostWnd.dec     cfg.levels[level+1].lvlup
--   ⇒ 从 L 升到 L+1 的价 = levels[L+1].lvlup 指向的战利品组。
--   真机实测：只改等级不扣钱 → 银币/砂岩/木材一分不少，等于白嫖。
--   现在按 buildcost.lua（由 gen_buildcost.py 从客户端配置生成）真实扣：
--     银币 走 User.props[USER_PROP_SILVER]，回包后必须补 ThingBrushPropMsgSC
--          （trade.lua:26-28 的同一坑，顶栏数字只认这一帧）；
--     资源 走 store.resources[id].value，补 ResourcePartSC 整表刷新
--          （part.buildResourcePartSC 的字段顺序）。
--   材料不够时**不动存档**，原样回一帧 CastlePartSC，客户端按钮本来就是灰的，
--   这里只是防手滑/防改包。
--------------------------------------------------------------------------------

local M = {}

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local buildcost = require "logic.buildcost"

local E = C.pb.Castle
local P = C.prop

-- BuildingTypeEnum（base/global.dec:1165）
M.BUILDING = {
    CASTLE     = 1,
    MERCENARY  = 2,
    SMITHY     = 3,
    MARKET     = 4,
    LIBRARY    = 5,
    MATCHMAKER = 6,
    HOSPITAL   = 7,   -- 配置里 key 为空串，客户端 getBuilding 返回 nil，别下发
    TRAINING   = 8,
    TEMPLE     = 9,
    CLAN       = 10,
    MANOR      = 12,
    ALCHEMY    = 13,
    WORKSHOP   = 14,
}

-- 初始等级表：只写「已建成」的，未列出的视为 0（可建造）
local DEFAULT_LEVELS = {
    [1] = 3,   -- 城堡 Lv3：解锁媒婆（castleLevel=3），但媒婆本体仍要自己建
    [4] = 1,   -- 市场
    [3] = 1,   -- 铁匠
    [2] = 1,   -- 佣兵
    [5] = 1,   -- 图书馆
}

local NAME_MAX = 16          -- MERCENARY_NAME_LEN_MAX，客户端按字节限
local LEVEL_CAP = 30         -- 防手滑：配置里没有这么高等级
-- 首次进存档就带名字：空串会让 CastleWnd:onEnterCastle 派发 CASTLECREATE，
-- 弹起名窗挡住整张城堡页；单机版优先「点进去就能用」，改名走「变更城堡名」。
local DEFAULT_NAME = "寒鸦堡"

--------------------------------------------------------------------------------
-- 存档结构
--------------------------------------------------------------------------------
-- store.castle = {
--     name = "寒鸦堡",
--     buildings = { [id] = { level = n, upStartTime = 0 } },
-- }
function M.ensure(store)
    store.castle = store.castle or {}
    local c = store.castle
    c.buildings = c.buildings or {}
    if next(c.buildings) == nil then
        for id, lv in pairs(DEFAULT_LEVELS) do
            c.buildings[id] = { level = lv, upStartTime = 0 }
        end
    end
    if c.name == nil or c.name == "" then c.name = DEFAULT_NAME end
    return c
end

M.ensure = M.ensure

function M.getLevel(store, id)
    local c = M.ensure(store)
    local b = c.buildings[id]
    return b and b.level or 0
end

function M.setLevel(store, id, level)
    local c = M.ensure(store)
    local b = c.buildings[id] or {}
    b.level = level
    b.upStartTime = 0
    c.buildings[id] = b
    return b
end

--------------------------------------------------------------------------------
-- 组包
--------------------------------------------------------------------------------
-- 按 protobuf 的 repeated 字段追加；空列表就保持「没有元素」——
-- 客户端 ipairs 得到空表，table.sort 不报错。
-- protobuf.dec 禁止 `msg.composite = other`（"Assignment not allowed to
-- composite field"），嵌套消息只能通过父消息的 getter 取引用再逐字段写。
local function fillLibrary(msg)
    local lib = pbwrap.nested(msg, "library")
    lib.exp = 0
    lib.lv = 0
    lib.rewardsLv = 0
    return lib
end

-- @param onlyId number|nil  只带这一栋建筑（升级刷新用，见 levelUpReq 注释）
function M.buildPartSC(store, onlyId)
    local c = M.ensure(store)

    local msg = pbwrap.new("CastlelMsg_pb", "CastlePartSC")
    msg.name = c.name or ""

    -- 建筑按 id 升序，方便肉眼比对；顺序不影响客户端（它按 id 建字典）
    local ids = {}
    if onlyId then
        ids[1] = onlyId
    else
        for id in pairs(c.buildings) do ids[#ids + 1] = id end
        table.sort(ids)
    end
    for _, id in ipairs(ids) do
        local b = c.buildings[id]
        if b then
            local row = msg.buildings:add()
            row.id = id
            row.level = b.level or 0
            row.upStartTime = b.upStartTime or 0
        end
    end

    fillLibrary(msg)
    -- v7 神殿先祖槽位：客户端 CastlePart 缓存 ancients，重登/刷新时一并恢复
    local ts = store.temple
    if type(ts) == "table" and type(ts.ancients) == "table" then
        local slots = {}
        for i in pairs(ts.ancients) do slots[#slots + 1] = tonumber(i) or 0 end
        table.sort(slots)
        for _, i in ipairs(slots) do
            local a = ts.ancients[i]
            if type(a) == "table" then
                local row = msg.ancients:add()
                row.actorDBId = tonumber(a.actorDBId) or 0
                row.month = tonumber(a.month) or 0
                row.bindChilidId = tonumber(a.bindChildId) or 0
            end
        end
    end
    return msg
end

--------------------------------------------------------------------------------
-- 字节级截断（与 mercenary.utf8Truncate 同一套规则）
--------------------------------------------------------------------------------
local function utf8Truncate(s, maxBytes)
    if type(s) ~= "string" then return "" end
    if #s <= maxBytes then return s end
    local cut = maxBytes
    while cut > 1 do
        local b = string.byte(s, cut + 1)
        if b and b >= 0x80 and b < 0xC0 then
            cut = cut - 1
        else
            break
        end
    end
    return string.sub(s, 1, cut)
end

--------------------------------------------------------------------------------
-- 扣费
--------------------------------------------------------------------------------
-- 价格表来自 buildcost.lua（gen_buildcost.py 生成）：
--   BUILDING[type][当前等级] → 战利品组 id → LOOT[id] = {silver, res={[id]=n}}
-- 拿不到行（配置没有该建筑/到顶）就返回 nil，由调用方按「不扣、不升」处理。
local MAX_LEVEL = 30   -- 与 LEVEL_CAP 一致，真正的上限由配置决定

local function priceOf(typeId, level)
    local ok, row = pcall(buildcost.cost, typeId, level)
    if ok then return row end
    return nil
end

-- 玩家当前银币：User.props 是权威（trade.lua:100-117 同一份），user.silver 兜底
local function silverOf(store)
    local user = store.user or {}
    local props = user.props or {}
    local v = props[P.USER_PROP_SILVER]
    if type(v) ~= "number" then v = user.silver end
    return tonumber(v) or 0
end

local function resOf(store, id)
    local r = (store.resources or {})[id]
    if type(r) == "table" then return tonumber(r.value) or 0 end
    return tonumber(r) or 0
end

-- @return boolean 能不能付（只读，不改存档）
local function canPay(store, cost)
    if not cost then return true end
    if (cost.silver or 0) > silverOf(store) then return false end
    for id, need in pairs(cost.res or {}) do
        if resOf(store, id) < need then return false end
    end
    return true
end

-- @return table {silver=剩余, res={[id]=剩余}}  已写回 store
local function pay(store, cost)
    local after = { silver = silverOf(store), res = {} }
    if not cost then return after end

    if (cost.silver or 0) > 0 then
        after.silver = after.silver - cost.silver
        local user = store.user or {}
        user.props = user.props or {}
        user.props[P.USER_PROP_SILVER] = after.silver
        user.silver = after.silver
        store.user = user
    end

    for id, need in pairs(cost.res or {}) do
        local cur = resOf(store, id)
        local left = cur - need
        store.resources[id] = {
            value = left,
            gen = 0,
            lastYear = 0,
            curYear = 0,
        }
        after.res[id] = left
    end
    return after
end

-- 银币顶栏：只认 ThingBrushPropMsgSC（同 trade.lua:66-73）
local function brushSilver(ctx, uid, value)
    local msg = pbwrap.new("ThingMsg_pb", "ThingBrushPropMsgSC")
    msg.uid = uid
    msg.propID = P.USER_PROP_SILVER
    msg.valueType = 0
    msg.intValue = value
    ctx.respond(C.cmd.THING, C.pb.Thing.eBrushPropSC, msg)
end

-- 资源条：整表重发最简单，ResourcePart 收到即覆盖 value
local function pushResources(ctx, store)
    local part = require "logic.part"
    ctx.respond(C.cmd.THING, C.pb.Thing.eResourcePartSC,
        part.buildResourcePartSC(part.resourceEntries(store)))
end

--------------------------------------------------------------------------------
-- 请求处理
--------------------------------------------------------------------------------
-- eCastleOpenCS(1020)：开窗请求。客户端没有回包 handler，回 CastlePartSC 当缓存延续。
function M.openReq(ctx)
    local store = ctx.store
    ctx.respond(C.cmd.CASTLE, E.eCastlePartSC, M.buildPartSC(store))
    return nil
end

-- eCastleSetNameCS(1004) → CastleSetNameSC（同 subID）
-- ThingFactory:CastleSetNameSC（thingfactory.dec:765-780）：
--   isChange == 0 → 关起名窗 + 派发 ENTER_CASTLE（再走一次 onEnterCastle）
--   isChange != 0 → 关改名窗 + CastleWnd:setCastleName()
function M.setNameReq(ctx, req)
    local store = ctx.store
    local c = M.ensure(store)

    local name = (req and req.name) or ""
    if type(name) ~= "string" then name = "" end
    name = utf8Truncate(name, NAME_MAX)
    if #name > 0 then
        c.name = name
        if ctx.store_dirty then ctx.store_dirty() end
    end

    local sc = pbwrap.new("CastlelMsg_pb", "CastleSetNameSC")
    sc.errCode = (C.pb.Err and C.pb.Err.eErrOK) or 1
    sc.name = c.name or ""
    sc.isChange = (req and req.isChange) or 0
    ctx.respond(C.cmd.CASTLE, E.eCastleSetNameCSC, sc)

    print(string.format("[CASTLEDBG] SetName name=%s isChange=%s", tostring(sc.name), tostring(sc.isChange)))
    return nil
end

-- eCastleLevelUpCS(1002)：建造（0→1）或升级（n→n+1）
-- 客户端不发 CastleLevelUpSC，靠 eCastleRefreshSC(1001) 的 CastlePartSC 刷新。
function M.levelUpReq(ctx, req)
    local store = ctx.store
    local c = M.ensure(store)

    local id = (req and req.building) or 0
    if type(id) ~= "number" or id <= 0 then
        id = M.BUILDING.CASTLE
    end

    local before = M.getLevel(store, id)
    local cost = priceOf(id, before)

    -- 到顶：配置里没有「再上一级」的价
    if before >= LEVEL_CAP or (cost == nil and before > 0) then
        ctx.respond(C.cmd.CASTLE, E.eCastleRefreshSC, M.buildPartSC(store, id))
        print(string.format("[CASTLEDBG] LevelUp 到顶 building=%s level=%s", tostring(id), tostring(before)))
        return nil
    end

    -- 付不起：不改存档，原样回一次当前状态（按钮本来就灰，这里是防改包）
    if not canPay(store, cost) then
        ctx.respond(C.cmd.CASTLE, E.eCastleRefreshSC, M.buildPartSC(store, id))
        print(string.format("[CASTLEDBG] LevelUp 材料不足 building=%s level=%s silver=%s",
            tostring(id), tostring(before), tostring(silverOf(store))))
        return nil
    end

    local paid = pay(store, cost)

    local after = before + 1
    if after > LEVEL_CAP then after = LEVEL_CAP end
    M.setLevel(store, id, after)
    if ctx.store_dirty then ctx.store_dirty() end

    -- 只回被升级的那一栋：CastlePart:update 会对**每一条** buildings 弹一次
    -- 「建造/升级成功」飘字，整表重发等于把市场/铁匠/佣兵/图书馆全弹一遍。
    -- update 是合并语义（缺的 id 不动），所以单条足够，也不会冲掉其它建筑。
    local msg = M.buildPartSC(store, id)
    ctx.respond(C.cmd.CASTLE, E.eCastleRefreshSC, msg)

    -- 顶栏银币 / 资源条：不补这两帧，客户端数字停在扣钱前（trade.lua 同坑）
    local uid = (store.user and store.user.uid) or 0
    if cost and (cost.silver or 0) > 0 then
        brushSilver(ctx, uid, paid.silver)
    end
    if cost and next(cost.res or {}) ~= nil then
        pushResources(ctx, store)
    end

    -- v6 成就埋点：建筑等级是派生型目标（goal.lua targetLib type=3：smithy/market/
    -- training/temple/castle/alchemy 等；以及 30042 buildings9），由 achievement.measure
    -- 直接读 store.castle.buildings，无需计数器。升级成功后只做只读重算，活跃目标
    -- 真实变化时补一条 AchievementUpdateSC(7002/1003)；失败/到顶分支已提前 return。
    local okA, ach = pcall(require, "logic.achievement")
    if okA and type(ach) == "table" and type(ach.sync) == "function" then
        pcall(ach.sync, store, ctx)
    end

    print(string.format("[CASTLEDBG] LevelUp building=%s %s->%s 花费 silver=%s res=%s 余 silver=%s",
        tostring(id), tostring(before), tostring(after),
        tostring(cost and cost.silver or 0),
        tostring(cost and (next(cost.res or {}) and "yes" or "no") or "no"),
        tostring(paid.silver)))
    return nil
end

--------------------------------------------------------------------------------
-- 训练所三个子页：学校(1005 OpenNurseryCSC) / 历练(10013 OpenPracticeCSC)
--               / 传授(1015 OpenLearnSkillCSC)
--
-- 【为什么必须回包】这三个按钮都是「先发请求、等回包才撤遮罩」：
--   CastleTrainingWnd 点下去立刻上全屏暗罩 + 右下角转圈，
--   handler 收到 SC 才 removeWait。不回 = 整页点不动（不是崩溃，是干等）。
--   真机日志只有 `recv[game] cmd=3009 sub=1005` 后面跟一串 3000/2001 心跳。
--
-- 【回什么】只用 eErrOK(=1) + 空表：页面就会走「已开、没有教练/队伍/技能」分支，
--   按钮亮着、列表显示空，比锁死整页好。字段名来自 CastlelMsg_pb：
--   OpenNurserySC{errCode, nurseryCost, teachers[], students[]}
--   OpenPracticeSC{errCode, practices[]}
--   UpdateLearnSkillSC{errCode, learns[]}
--   三个 CSC 都是请求与回包共用同一个 subID，所以 ctx.respond 用原 subID。
--------------------------------------------------------------------------------
-- 注意 ctx 里没有 subID 字段（protocol/router.lua:7 只有 role/store/respond），
-- 回包必须显式带子命令号；这三个 CSC 靠「请求与回包同号」约定。
-- 子命令号（CastlelMsg_pb 枚举；名字与 schema 完全一致）
local SID = {
    NURSERY        = E.eCastleOpenNurseryCSC,        -- 1005 开学校
    NURSERY_SET    = E.eCastleNurserySetTeacherCSC,  -- 1006 存教师
    NURSERY_RUN    = E.eCastleNurserySetRunCSC,      -- 1007 开学
    NURSERY_STU    = E.eCastleNurserySetStudentsCSC, -- 1012 存学生
    PRACTICE       = E.eCastleOpenPracticeCSC,       -- 10013 开历练
    PRACTICE_SET   = E.eCastlePracticeSetCSC,        -- 1008 存历练队伍
    PRACTICE_RET   = E.eCastlePracticeReturnCSC,     -- 1009 召回
    PRACTICE_TAKE  = E.eCastlePracticeTakeCSC,       -- 1010 领取
    PRACTICE_OUT   = E.eCastlePracticeSetOutCSC,     -- 1011 出发/调整
    LEARNSKILL     = E.eCastleOpenLearnSkillCSC,     -- 1015 开传授
    LEARN_SET      = E.eCastleSetLearnSkillCSC,      -- 1014 存传授
}

--------------------------------------------------------------------------------
-- 存档结构（都挂在 castle 下，跟建筑一起落盘）
--   castle.nursery = { teachers = {actorId...}, students = {actorId...}, running = 0/1 }
--   castle.practice = { [loc] = { teacher, student, status, startTime, endTime,
--                                 returnTime, region, strategy, budget } }
--   castle.learns   = { [loc] = { teacher, student, skillId, lvl, startTime } }
--
-- 【为什么按 slot 下标存】客户端是 `for i, v in ipairs(list) do ... [i]` ——
--   第 i 项就是第 i 个槽位。只回「有人的那几格」会让后面整体左移，
--   所以中间的空槽必须补一行全零。
--------------------------------------------------------------------------------
local function trainStore(store)
    local c = M.ensure(store)
    local n = c.nursery or {}
    n.teachers = n.teachers or {}
    n.students = n.students or {}
    n.running = n.running or 0
    c.nursery = n
    c.practice = c.practice or {}
    c.learns = c.learns or {}
    return c
end

-- protobuf repeated 容器 -> 普通数组（存档里只存普通 table）
local function asArray(v)
    local out = {}
    if type(v) == "table" then
        for i = 1, #v do out[i] = v[i] end
    end
    return out
end

local function maxSlot(t)
    local m = 0
    for k in pairs(t or {}) do
        if type(k) == "number" and k > m then m = k end
    end
    return m
end

local PRACTICE_FIELDS = {
    "startTime", "endTime", "select", "teacher", "student",
    "status", "returnTime", "region", "strategy", "budget", "initialEndTime",
}

local function nurserySC(store, clsName)
    local c = trainStore(store)
    local msg = pbwrap.new("CastlelMsg_pb", clsName)
    msg.errCode = C.pb.Err.eErrOK
    if clsName == "OpenNurserySC" then msg.nurseryCost = 0 end
    pbwrap.fillRepeated(msg, "teachers", c.nursery.teachers)
    pbwrap.fillRepeated(msg, "students", c.nursery.students)
    return msg
end

-- DbEntity_pb.Practice 的 events 是 repeated PracticeEvent（字段 4，type=11），
-- 客户端 PracticeView:setPracticesData 直接 table.insert 进 events，
-- PracticeResultWnd 再用 PracticeEvent.parse 逐条渲染文字与奖励，
-- 所以**结算后必须把这些行回给客户端**，否则结果窗是空的。
local function practiceSC(store, clsName)
    local c = trainStore(store)
    local msg = pbwrap.new("CastlelMsg_pb", clsName)
    msg.errCode = C.pb.Err.eErrOK
    for i = 1, maxSlot(c.practice) do
        local row = msg.practices:add()
        local d = c.practice[i] or {}
        for _, f in ipairs(PRACTICE_FIELDS) do row[f] = tonumber(d[f]) or 0 end
        for _, ev in ipairs(d.events or {}) do
            local er = row.events:add()
            er.id = tonumber(ev.id) or 0
            er.time = tonumber(ev.time) or 0
            for _, pv in ipairs(ev.params or {}) do
                er.params:append(tonumber(pv) or 0)
            end
        end
    end
    return msg
end

local function learnSC(store)
    local c = trainStore(store)
    local msg = pbwrap.new("CastlelMsg_pb", "UpdateLearnSkillSC")
    msg.errCode = C.pb.Err.eErrOK
    for i = 1, maxSlot(c.learns) do
        local row = msg.learns:add()
        local d = c.learns[i] or {}
        row.startTime = d.startTime or 0
        row.teacher = d.teacher or 0
        row.student = d.student or 0
        row.skillId = d.skillId or 0
        row.lvl = d.lvl or 0
    end
    return msg
end

-- 按 teacher 找历练槽：Return/Take 的请求里只有 teacher/student，没有 loc
local function slotByTeacher(c, actorId)
    if not actorId or actorId == 0 then return nil, nil end
    for i = 1, maxSlot(c.practice) do
        local d = c.practice[i]
        if d and d.teacher == actorId then return i, d end
    end
    return nil, nil
end

local function slotByStudent(c, actorId)
    if not actorId or actorId == 0 then return nil, nil end
    for i = 1, maxSlot(c.practice) do
        local d = c.practice[i]
        if d and d.student == actorId then return i, d end
    end
    return nil, nil
end

local function findPracticeSlot(c, req)
    req = req or {}
    local _, d = slotByTeacher(c, tonumber(req.teacher) or 0)
    if not d then
        local _, d2 = slotByStudent(c, tonumber(req.student) or 0)
        d = d2
    end
    return d
end

--------------------------------------------------------------------------------
-- 时间推进结算（castle.onTimeAdvanced）
--
-- 由 world.advanceTime 在每次推进后调用；纯 Lua 单测里直接调。
-- 约定：onTimeAdvanced(store, oldTime, newTime, ctx)，ctx 可为 nil（只改存档）。
-- 返回本次发生状态迁移的条数（>0 时调用方会 store_dirty + 推刷新帧）。
--
-- 【口径】客户端 CastleConfig.train 只给了时长框架：
--   practice.unitTime=12(月) / practice.maxTime=60 / learn.learnTime=6(月)
--   配置存在时优先用配置（pcall 降级，单测无配置 → DEFAULT_RULES）。
--   经验 / 银币 / 属性 / 事件行的「产出量」原版在服务端配置里，本解包没有该表，
--   所以下面这些数值是 **自定规则，非原版精确复刻**：
--     历练：每月 30 经验 + 40 银币；strategy==2(激进) +25%；region 每 +1 级 +5%(上限+50%)；
--           每 6 个月给 1 个砂岩(资源 14)；每 6 个月折一行 EXP 事件、末尾一行 LOOT 事件。
--     学校：每月 15 经验(历练的一半)，每 6 个月 +1 主属性(按 ACTORID 轮转)；
--           教师每月 5 经验；到期清空名单(released)。
--     传授：满 6 个月学会 skillId+lvl+1，lvl+1。
--   规则表与依据见 文档\v3\training.md。
--------------------------------------------------------------------------------
local DEFAULT_RULES = {
    practiceMonths = 12,
    practiceMaxMonths = 60,
    learnMonths = 6,
    nurseryMonths = 12,
    expPerMonth = 30,
    silverPerMonth = 40,
    nurseryExpPerMonth = 15,
    teacherExpPerMonth = 5,
    expPerEvent = 30,
    sandPerMonths = 6,
    maxSkillLvl = 10,
}

M.PRACTICE_STATUS = { INIT = 0, SETOUT = 1, RETURN = 2, HOME = 3 }
M.EVENT_ID = { EXP = 100001, LOOT = 103001, NOTHING = 109001 }
M.EVENT_TYPE = { EXP = 0, INJURED = 1, LOOT = 3, NOTHING = 9 }
M.REWARD_TYPE = { SILVER = 2, CRYSTAL = 3, RESOUCE = 5, PRESTIGE = 6 }
M.RES_SANDSTONE = 14

local STAT_PROPS = {}
for _, k in ipairs({ "CREATURE_PROP_STR", "CREATURE_PROP_DEX", "CREATURE_PROP_AGI",
                     "CREATURE_PROP_VIT", "CREATURE_PROP_PER", "CREATURE_PROP_WIL" }) do
    if P and P[k] then STAT_PROPS[#STAT_PROPS + 1] = P[k] end
end

local function globalCfg(name)
    local v = rawget(_G, name)
    if v ~= nil then return v end
    local ok, mod = pcall(require, "app.cfg." .. name)
    if ok and type(mod) == "table" then return mod end
    ok, mod = pcall(require, "app.CastleConfig")
    if ok and type(mod) == "table" then return mod end
    return nil
end

local function castleTrainCfg()
    local cfg = globalCfg("CastleConfig")
    if type(cfg) ~= "table" then return nil end
    local db = cfg.datebase
    if type(cfg.getBuildings) == "function" then
        local ok, v = pcall(cfg.getBuildings, cfg)
        if ok and type(v) == "table" then db = v end
    end
    if type(db) == "table" and type(db.train) == "table" then return db.train end
    if type(cfg.train) == "table" then return cfg.train end
    return nil
end

local function cfgNum2(t, key, default)
    if type(t) ~= "table" then return default end
    local v = t[key]
    if type(v) == "number" and v > 0 then return v end
    return default
end

local function rules()
    local train = castleTrainCfg() or {}
    local per = type(train.practice) == "table" and train.practice or {}
    local learn = type(train.learn) == "table" and train.learn or {}
    local nur = type(train.nursery) == "table" and train.nursery or {}
    return {
        practiceMonths = cfgNum2(per, "unitTime", DEFAULT_RULES.practiceMonths),
        practiceMaxMonths = cfgNum2(per, "maxTime", DEFAULT_RULES.practiceMaxMonths),
        learnMonths = cfgNum2(learn, "learnTime", DEFAULT_RULES.learnMonths),
        nurseryMonths = cfgNum2(nur, "learnTime", DEFAULT_RULES.nurseryMonths),
        expPerMonth = DEFAULT_RULES.expPerMonth,
        silverPerMonth = DEFAULT_RULES.silverPerMonth,
        nurseryExpPerMonth = DEFAULT_RULES.nurseryExpPerMonth,
        teacherExpPerMonth = DEFAULT_RULES.teacherExpPerMonth,
        expPerEvent = DEFAULT_RULES.expPerEvent,
        sandPerMonths = DEFAULT_RULES.sandPerMonths,
        maxSkillLvl = DEFAULT_RULES.maxSkillLvl,
    }
end

M.rules = rules

local function nowOf(store)
    local t = store and store.user and tonumber(store.user.worldTime)
    if not t or t < 0 then t = tonumber(C.OFFLINE and C.OFFLINE.startWorldTime) or 25 end
    return math.floor(t)
end

------------------------------------------------------------------ 角色读写
-- 请求里的 teacher/student 是客户端传的槽位数字：可能是 thing uid，
-- 也可能是 actor.props[ACTOR_PROP_ACTORID]，两种都认。
local function findActor(store, id)
    id = tonumber(id) or 0
    if id <= 0 then return nil end
    local actors = store.actors or {}
    local a = actors[id] or actors[tostring(id)]
    if type(a) == "table" then
        if not a.uid then a.uid = id end
        return a
    end
    for uid, v in pairs(actors) do
        if type(v) == "table" and type(v.props) == "table"
            and v.props[P.ACTOR_PROP_ACTORID] == id then
            if not v.uid then v.uid = tonumber(uid) or id end
            return v
        end
    end
    return nil
end

local function actorPropsOf(actor)
    actor.props = actor.props or {}
    return actor.props
end

local function propAdd(actor, propId, delta)
    if not actor or not propId or not delta or delta == 0 then return 0 end
    local props = actorPropsOf(actor)
    props[propId] = (tonumber(props[propId]) or 0) + delta
    return delta
end

-- 主属性轮转：同一个角色永远加同一项，重复结算也不会飘
local function gainStat(actor, steps)
    if not actor or steps <= 0 or #STAT_PROPS == 0 then return nil end
    local props = actorPropsOf(actor)
    local id = tonumber(props[P.ACTOR_PROP_ACTORID]) or tonumber(actor.uid) or 1
    local propId = STAT_PROPS[(math.floor(id) % #STAT_PROPS) + 1]
    propAdd(actor, propId, steps)
    return propId
end

local function actorSkills(actor)
    if type(actor.skills) ~= "table" then actor.skills = {} end
    return actor.skills
end

local function hasSkill(actor, skillId)
    if type(actor.skills) ~= "table" or not skillId or skillId == 0 then return false end
    for _, v in ipairs(actor.skills) do
        if v == skillId then return true end
    end
    return false
end

local function addSkill(actor, skillId)
    if not actor or not skillId or skillId == 0 then return false end
    if hasSkill(actor, skillId) then return false end
    local list = actorSkills(actor)
    list[#list + 1] = skillId
    return true
end

-- 已学等级：skills 里存的是 skillId + 1 .. skillId + lvl 连号
local function learnedLevel(actor, baseId, maxLv)
    local lv = 0
    baseId = tonumber(baseId) or 0
    if not actor or baseId <= 0 then return 0 end
    while lv < maxLv and hasSkill(actor, baseId + lv + 1) do lv = lv + 1 end
    return lv
end

------------------------------------------------------------------ 刷新帧
local function pushBrushProp(ctx, uid, propId, value)
    if not (ctx and ctx.respond and propId) then return end
    local msg = pbwrap.new("ThingMsg_pb", "ThingBrushPropMsgSC")
    msg.uid = tonumber(uid) or 0
    msg.propID = propId
    msg.valueType = 0
    msg.intValue = tonumber(value) or 0
    ctx.respond(C.cmd.THING, C.pb.Thing.eBrushPropSC, msg)
end

local function pushActorProps(ctx, actor, propIds)
    if not (ctx and ctx.respond and actor) then return end
    local props = actorPropsOf(actor)
    local uid = tonumber(actor.uid) or 0
    for _, propId in ipairs(propIds or {}) do
        if propId then pushBrushProp(ctx, uid, propId, props[propId] or 0) end
    end
end

-- SkillsSC：thingfactory 里没有 skillPart 会直接 return，所以既要推这条，
-- 也要保证下次开窗/登录时 thing 包里带 skills（角色面板会重建）。
local function pushSkills(ctx, actor)
    if not (ctx and ctx.respond and actor) then return end
    local msg = pbwrap.new("ThingMsg_pb", "SkillsSC")
    msg.uid = tonumber(actor.uid) or 0
    pbwrap.fillRepeated(msg, "skills", actor.skills or {})
    pbwrap.fillRepeated(msg, "slots", actor.slots or {})
    msg.skillId = tonumber(actor.skillId) or 0
    msg.adSkillId = tonumber(actor.adSkillId) or 0
    ctx.respond(C.cmd.THING, C.pb.Thing.eSkillsSC, msg)
end

local function pushLearnSkill(ctx, actor, skillId)
    if not (ctx and ctx.respond) then return end
    local msg = pbwrap.new("ThingMsg_pb", "LearnSkillSC")
    msg.errCode = C.pb.Err.eErrOK
    msg.uid = tonumber(actor and actor.uid) or 0
    msg.skillId = tonumber(skillId) or 0
    ctx.respond(C.cmd.THING, C.pb.Thing.eLearnSkillSC, msg)
end

local function pushPractice(ctx, store)
    if not (ctx and ctx.respond) then return end
    ctx.respond(C.cmd.CASTLE, SID.PRACTICE_OUT, practiceSC(store, "UpdatePracticeSC"))
end

local function pushNursery(ctx, store)
    if not (ctx and ctx.respond) then return end
    ctx.respond(C.cmd.CASTLE, SID.NURSERY_RUN, nurserySC(store, "UpdateNurserySC"))
end

local function pushLearn(ctx, store)
    if not (ctx and ctx.respond) then return end
    ctx.respond(C.cmd.CASTLE, SID.LEARN_SET, learnSC(store))
end

------------------------------------------------------------------ 历练结算
local function practiceMul(d)
    local mul = 1.0
    if tonumber(d.strategy) == 2 then mul = mul + 0.25 end
    local region = tonumber(d.region) or 0
    if region > 1 then mul = mul + math.min((region - 1) * 0.05, 0.5) end
    return mul
end

-- 生成 events + reward：只依赖 d.startTime/d.endTime，不看 now → 幂等
local function buildPracticeResult(d)
    local R = rules()
    local startT = tonumber(d.startTime) or 0
    local endT = tonumber(d.endTime) or 0
    local months = endT - startT
    if months <= 0 then months = 1 end
    local mul = practiceMul(d)
    local expTotal = math.floor(R.expPerMonth * months * mul)
    local silver = math.floor(R.silverPerMonth * months * mul)
    local sand = math.floor(months / R.sandPerMonths)
    local events = {}
    local chunk = math.max(1, math.ceil(months / 6))
    local done = 0
    while done < months do
        local step = math.min(chunk, months - done)
        done = done + step
        events[#events + 1] = {
            id = M.EVENT_ID.EXP,
            time = startT + done,
            params = { math.floor(R.expPerMonth * step * mul) },
        }
    end
    local loot = { M.REWARD_TYPE.SILVER, 0, silver }
    if sand > 0 then
        loot[#loot + 1] = M.REWARD_TYPE.RESOUCE
        loot[#loot + 1] = M.RES_SANDSTONE
        loot[#loot + 1] = sand
    end
    events[#events + 1] = { id = M.EVENT_ID.LOOT, time = endT, params = loot }
    d.events = events
    d.reward = { exp = expTotal, silver = silver, sand = sand }
    return d.reward
end

-- 状态机：0 INIT → 1 SETOUT(外出中) → 2 RETURN(归途中/可领) → 3 HOME(已归家)
-- 到期：newTime >= endTime → 发事件 + 置 2；returnTime = endTime+1（归途 1 个月）；
--       若 newTime 已越过 returnTime（离线很久/跳时间），同一次直接落到 3。
local function settlePractice(d, now)
    if type(d) ~= "table" then return false end
    local S = M.PRACTICE_STATUS
    local st = tonumber(d.status) or 0
    local endT = tonumber(d.endTime) or 0
    if st == S.SETOUT and endT > 0 and now >= endT then
        if type(d.reward) ~= "table" then buildPracticeResult(d) end
        d.status = S.RETURN
        d.returnTime = endT + 1
        if now >= d.returnTime then d.status = S.HOME end
        print(string.format("[CASTLEDBG] practice settle teacher=%s student=%s endTime=%s now=%s -> status=%s exp=%s silver=%s",
            tostring(d.teacher), tostring(d.student), tostring(endT), tostring(now), tostring(d.status),
            tostring(d.reward and d.reward.exp), tostring(d.reward and d.reward.silver)))
        return true
    end
    if st == S.RETURN then
        local ret = tonumber(d.returnTime) or 0
        if ret <= 0 then
            ret = endT + 1
            d.returnTime = ret
        end
        if now >= ret then
            d.status = S.HOME
            print(string.format("[CASTLEDBG] practice home teacher=%s student=%s at %s",
                tostring(d.teacher), tostring(d.student), tostring(now)))
            return true
        end
    end
    return false
end

local function slotHasData(d)
    if type(d) ~= "table" then return false end
    for _, k in ipairs({ "teacher", "student", "startTime", "endTime", "returnTime",
                         "region", "strategy", "budget" }) do
        if (tonumber(d[k]) or 0) ~= 0 then return true end
    end
    if type(d.events) == "table" and #d.events > 0 then return true end
    return (tonumber(d.status) or 0) ~= 0
end

local function resetPracticeSlot(d)
    for _, k in ipairs(PRACTICE_FIELDS) do d[k] = 0 end
    d.month = 0
    d.events = nil
    d.reward = nil
end

-- 发奖：学生经验/属性 + 用户银币 + 砂岩资源。返回 {actor=..., stat=...} 供刷帧
local function applyPracticeReward(store, d, ctx)
    local r = d.reward
    if type(r) ~= "table" then return nil end
    local out = {}
    local student = findActor(store, d.student)
    if student then
        local exp = tonumber(r.exp) or 0
        if exp > 0 then
            propAdd(student, P.ACTOR_PROP_EXP, exp)
            out.actor = student
        end
        local steps = math.floor((tonumber(r.exp) or 0) / 900)
        if steps > 0 then
            out.stat = gainStat(student, steps)
        end
    end
    local silver = tonumber(r.silver) or 0
    if silver > 0 then
        local user = store.user or {}
        local cur = silverOf(store) + silver
        user.props = user.props or {}
        user.props[P.USER_PROP_SILVER] = cur
        user.silver = cur
        store.user = user
        if ctx and ctx.respond then brushSilver(ctx, user.uid or 0, cur) end
    end
    local sand = tonumber(r.sand) or 0
    if sand > 0 then
        store.resources = store.resources or {}
        store.resources[M.RES_SANDSTONE] = {
            value = resOf(store, M.RES_SANDSTONE) + sand,
            gen = 0, lastYear = 0, curYear = 0,
        }
        if ctx and ctx.respond then pushResources(ctx, store) end
    end
    d.reward = nil
    print(string.format("[CASTLEDBG] practice reward teacher=%s student=%s exp=%s silver=%s sand=%s",
        tostring(d.teacher), tostring(d.student), tostring(r.exp), tostring(r.silver), tostring(r.sand)))
    return out
end

-- 归途/已归家都可以领；领了先发奖再清槽
local function grantPractice(ctx, store, d)
    local out = applyPracticeReward(store, d, ctx)
    if out and out.actor then
        pushActorProps(ctx, out.actor, { P.ACTOR_PROP_EXP })
        if out.stat then pushBrushProp(ctx, out.actor.uid, out.stat, out.actor.props[out.stat] or 0) end
    end
    resetPracticeSlot(d)
end

------------------------------------------------------------------ 学校结算
local function settleNursery(store, c, now, ctx)
    local n = c.nursery
    if (tonumber(n.running) or 0) ~= 1 then return false end
    local R = rules()
    local startT = tonumber(n.startTime) or 0
    local endT = tonumber(n.endTime) or 0
    if endT <= 0 then
        if startT <= 0 then startT = now end
        endT = startT + R.nurseryMonths
        n.startTime = startT
        n.endTime = endT
    end
    if now < endT then return false end

    local months = math.max(1, endT - startT)
    local studentExp = math.floor(R.nurseryExpPerMonth * months)
    local steps = math.max(1, math.floor(months / 6))
    local touched = {}
    for _, id in ipairs(n.students or {}) do
        local actor = findActor(store, id)
        if actor then
            propAdd(actor, P.ACTOR_PROP_EXP, studentExp)
            local stat = gainStat(actor, steps)
            touched[#touched + 1] = { actor = actor, stat = stat }
        end
    end
    for _, id in ipairs(n.teachers or {}) do
        local actor = findActor(store, id)
        if actor then
            propAdd(actor, P.ACTOR_PROP_EXP, math.floor(R.teacherExpPerMonth * months))
            touched[#touched + 1] = { actor = actor }
        end
    end

    n.running = 0
    n.startTime = 0
    n.endTime = 0
    n.lastDone = now
    n.teachers = {}   -- 到期释放教师占用
    n.students = {}
    print(string.format("[CASTLEDBG] nursery done at %s months=%s students=%d exp=%s",
        tostring(now), tostring(months), #touched, tostring(studentExp)))
    if ctx and ctx.respond then
        for _, t in ipairs(touched) do
            pushBrushProp(ctx, t.actor.uid, P.ACTOR_PROP_EXP, t.actor.props[P.ACTOR_PROP_EXP] or 0)
            if t.stat then pushBrushProp(ctx, t.actor.uid, t.stat, t.actor.props[t.stat] or 0) end
        end
    end
    return true
end

------------------------------------------------------------------ 传授结算
local function settleLearns(store, c, now, ctx)
    local R = rules()
    local changed = false
    for i = 1, math.max(1, maxSlot(c.learns)) do
        local d = c.learns[i]
        if type(d) == "table" and (tonumber(d.startTime) or 0) > 0 then
            local startT = tonumber(d.startTime) or 0
            local student = findActor(store, d.student)
            local skillId = tonumber(d.skillId) or 0
            if now >= startT + R.learnMonths and student and skillId > 0 then
                local lvl = tonumber(d.lvl) or 0
                if lvl >= R.maxSkillLvl then
                    d.startTime = 0
                    changed = true
                else
                    local newId = skillId + lvl + 1
                    addSkill(student, newId)
                    d.lvl = lvl + 1
                    d.startTime = 0
                    d.endTime = startT + R.learnMonths
                    changed = true
                    print(string.format("[CASTLEDBG] learn done slot=%d student=%s skill=%s lvl=%s at %s",
                        i, tostring(d.student), tostring(newId), tostring(d.lvl), tostring(now)))
                    if ctx and ctx.respond then
                        pushLearnSkill(ctx, student, newId)
                        pushSkills(ctx, student)
                    end
                end
            end
        end
    end
    return changed
end

--------------------------------------------------------------------------------
-- onTimeAdvanced：时间推进的唯一入口（world.advanceTime 每次推进后调用）
--   pcall 保护时 ctx 可能为 nil；兼容 (store, old, new, ctx) 与 (ctx, old, new)。
--------------------------------------------------------------------------------
function M.onTimeAdvanced(store, oldTime, newTime, ctx)
    if type(store) == "table" and store.store and store.respond then
        local c0 = store
        store = c0.store
        ctx = ctx or c0
    end
    if type(store) ~= "table" then return 0 end
    local now = tonumber(newTime)
    if not now then now = nowOf(store) end
    now = math.floor(now)

    local c = trainStore(store)
    local settled = 0
    local practiceTouched, learnTouched = false, false

    -- 1) 历练：先补全缺省时间，再走状态机
    for i = 1, maxSlot(c.practice) do
        local d = c.practice[i]
        if type(d) == "table" then
            if tonumber(d.status) == M.PRACTICE_STATUS.SETOUT and (tonumber(d.endTime) or 0) <= 0 then
                d.endTime = now
            end
            if settlePractice(d, now) then
                settled = settled + 1
                practiceTouched = true
            end
        end
    end

    -- 2) 学校
    if settleNursery(store, c, now, ctx) then
        settled = settled + 1
        if ctx and ctx.respond then pushNursery(ctx, store) end
    end

    -- 3) 传授
    if settleLearns(store, c, now, ctx) then
        settled = settled + 1
        learnTouched = true
    end

    if settled > 0 then
        if ctx and ctx.store_dirty then ctx.store_dirty() end
        if practiceTouched and ctx and ctx.respond then pushPractice(ctx, store) end
        if learnTouched and ctx and ctx.respond then pushLearn(ctx, store) end
    end
    return settled
end

-- 开窗 / 读状态前的静默补算：不推帧（开窗自己会回全量），有变化才落盘
local function silentCatchup(ctx)
    local changed = 0
    if ctx and ctx.store then
        changed = M.onTimeAdvanced(ctx.store, nil, nowOf(ctx.store), nil) or 0
        if changed > 0 and ctx.store_dirty then ctx.store_dirty() end
    end
    return changed
end

--------------------------------------------------------------------------------
-- 训练所编组（组 1 学校教师 / 组 3 学校学生 / 组 2 历练队伍）
--
-- 客户端不是只看 SC 数组：几个关键开关读的是 ActorPart 的「组」缓存
--   actorPart:hasTeacher()  = 组 1（NURSERY_TEACH_GROUP_ID）里有 >0 的 uid
--     → NurseryStudentCtrl:onChoiceStudent / 重点培养 / EditTeam 先判 hasTeacher()，
--       否则直接弹 UI_TRAINING_ADD_TEACHER_TIPS（「请先选择教师」）。
--   getChildActors() 选学生要求 not isInAllTeam(v) → 选进组 3 的学生会被排除，
--     清掉后恢复可选。
--   PracticeView:updateActors 用 getAllTeamActors(2) 排除已在历练里的人。
-- 服务端此前只发组 0/4/17（login.flushPendingGroups），组 1/2/3 从未下发 →
--   真机上「学校 / 重点培养」永远提示先选教师。这里统一补发。
--------------------------------------------------------------------------------
M.trainGroupSpecs = function(store)
    local c = trainStore(store)
    local specs = {}
    local function pack(list, n)
        local ids = {}
        local len = math.max(n or 0, type(list) == "table" and #list or 0)
        for i = 1, len do ids[i] = tonumber(list and list[i]) or 0 end
        return ids
    end
    local n = c.nursery
    specs[#specs + 1] = { gid = 1, name = "学校教师", ids = pack(n.teachers, 3) }
    specs[#specs + 1] = { gid = 3, name = "学校学生", ids = pack(n.students, 3) }
    local pids, seen = {}, {}
    for loc = 1, math.max(1, maxSlot(c.practice)) do
        local d = c.practice[loc]
        if type(d) == "table" then
            for _, k in ipairs({ "teacher", "student" }) do
                local v = tonumber(d[k]) or 0
                if v > 0 and not seen[v] then
                    seen[v] = true
                    pids[#pids + 1] = v
                end
            end
        end
    end
    specs[#specs + 1] = { gid = 2, name = "历练队伍", ids = pids }
    return specs
end

function M.pushTrainGroups(ctx, store)
    if not (ctx and ctx.respond) then return end
    local ThingMod = require "logic.thing"
    for _, sp in ipairs(M.trainGroupSpecs(store)) do
        ctx.respond(C.cmd.THING, C.pb.Thing.eCreateActorGroupCSC,
            ThingMod.buildActorGroupSC(store, sp.gid, sp.ids, sp.name))
    end
end

--------------------------------------------------------------------------------
-- 三个开页：带着上次存下来的数据回，页面直接显示（不是每次空表）
--------------------------------------------------------------------------------
M.openNurseryReq = function(ctx)
    silentCatchup(ctx)
    ctx.respond(C.cmd.CASTLE, SID.NURSERY, nurserySC(ctx.store, "OpenNurserySC"))
    M.pushTrainGroups(ctx, ctx.store)
    return nil
end

M.openPracticeReq = function(ctx)
    silentCatchup(ctx)
    ctx.respond(C.cmd.CASTLE, SID.PRACTICE, practiceSC(ctx.store, "OpenPracticeSC"))
    M.pushTrainGroups(ctx, ctx.store)
    return nil
end

M.openLearnSkillReq = function(ctx)
    silentCatchup(ctx)
    ctx.respond(C.cmd.CASTLE, SID.LEARNSKILL, learnSC(ctx.store))
    return nil
end

--------------------------------------------------------------------------------
-- 学校：教师 / 学生 / 开学
--   客户端 SetNurseryTeachersCS 发的是**整个槽位数组**（0 = 空位），
--   NurseryCtrl.dec:410-413  `teacherListData_[selectIndex] = actoid` 后整表发出。
--------------------------------------------------------------------------------
M.setNurseryReq = function(ctx, req)
    local c = trainStore(ctx.store)
    c.nursery.teachers = asArray(req and req.teachers)
    if ctx and ctx.store_dirty then ctx.store_dirty() end
    ctx.respond(C.cmd.CASTLE, SID.NURSERY_SET, nurserySC(ctx.store, "UpdateNurserySC"))
    M.pushTrainGroups(ctx, ctx.store)
    return nil
end

M.setNurseryStudentsReq = function(ctx, req)
    local c = trainStore(ctx.store)
    c.nursery.students = asArray(req and req.students)
    if ctx and ctx.store_dirty then ctx.store_dirty() end
    ctx.respond(C.cmd.CASTLE, SID.NURSERY_STU, nurserySC(ctx.store, "UpdateNurserySC"))
    M.pushTrainGroups(ctx, ctx.store)
    return nil
end

M.setNurseryRunReq = function(ctx)
    local c = trainStore(ctx.store)
    local R = rules()
    local n = c.nursery
    if (tonumber(n.running) or 0) ~= 1 then
        local now = nowOf(ctx.store)
        n.startTime = now
        n.endTime = now + R.nurseryMonths
    end
    n.running = 1
    if ctx and ctx.store_dirty then ctx.store_dirty() end
    -- 客户端 SetNurseryRunSC 的窗口刷新是注释掉的，但 waiting 遮罩要靠这条撤
    ctx.respond(C.cmd.CASTLE, SID.NURSERY_RUN, nurserySC(ctx.store, "UpdateNurserySC"))
    M.pushTrainGroups(ctx, ctx.store)
    return nil
end

--------------------------------------------------------------------------------
-- 历练：设置队伍 / 召回 / 领取 / 出发
--------------------------------------------------------------------------------
M.setPracticeReq = function(ctx, req)
    local c = trainStore(ctx.store)
    -- 【loc 是 0 基】客户端 GameController:SetPracticeCS(teacher, student, loc) 里
    --   `request.loc = loc - 1`（GameController.dec:682），UI 传的是 1 基槽位号 →
    --   线上第 1 槽 loc=0、第 2 槽 loc=1。服务端存档 practice 是 1 基，这里 +1 归一。
    --   之前按 loc>0 直用 → 第 1 槽 loc=0 被跳过，选完学员页面不刷新（真机 s78→s79）。
    local loc = (tonumber(req and req.loc) or 0) + 1
    if loc < 1 then loc = 1 end
    if loc <= 3 then
        local d = c.practice[loc] or {}
        d.teacher = req.teacher or 0
        d.student = req.student or 0
        d.status = d.status or 0
        c.practice[loc] = d
    end
    if ctx and ctx.store_dirty then ctx.store_dirty() end
    ctx.respond(C.cmd.CASTLE, SID.PRACTICE_SET, practiceSC(ctx.store, "UpdatePracticeSC"))
    M.pushTrainGroups(ctx, ctx.store)
    return nil
end

-- 召回：外出中(status=1) 按已过月数提前结算（endTime 改成 now 再走状态机），
-- 其余状态直接清槽（兼容旧断言：status=0 的槽召回后归零）。
M.returnPracticeReq = function(ctx, req)
    local c = trainStore(ctx.store)
    local d = findPracticeSlot(c, req)
    local now = nowOf(ctx.store)
    if type(d) == "table" then
        local st = tonumber(d.status) or 0
        if st == M.PRACTICE_STATUS.SETOUT then
            local endT = tonumber(d.endTime) or 0
            if endT <= 0 or now < endT then d.endTime = now end
            settlePractice(d, now)
            silentCatchup(ctx)
        else
            resetPracticeSlot(d)
        end
    end
    if ctx and ctx.store_dirty then ctx.store_dirty() end
    ctx.respond(C.cmd.CASTLE, SID.PRACTICE_RET, practiceSC(ctx.store, "UpdatePracticeSC"))
    M.pushTrainGroups(ctx, ctx.store)
    return nil
end

M.takePracticeReq = function(ctx, req)
    local c = trainStore(ctx.store)
    local d = findPracticeSlot(c, req)
    local now = nowOf(ctx.store)
    if type(d) == "table" then
        -- 到期没结算过的槽先结算（离线很久 / 跳过时间）
        settlePractice(d, now)
        local st = tonumber(d.status) or 0
        if st >= M.PRACTICE_STATUS.RETURN then
            grantPractice(ctx, ctx.store, d)
        elseif slotHasData(d) and st < M.PRACTICE_STATUS.SETOUT then
            resetPracticeSlot(d)
        end
    end
    if ctx and ctx.store_dirty then ctx.store_dirty() end
    ctx.respond(C.cmd.CASTLE, SID.PRACTICE_TAKE, practiceSC(ctx.store, "UpdatePracticeSC"))
    M.pushTrainGroups(ctx, ctx.store)
    return nil
end

-- 「出发」：写 region/strategy/budget/month，起算 startTime/endTime 并置 SETOUT(=1)
M.setOutPracticeReq = function(ctx, req)
    local c = trainStore(ctx.store)
    if not findPracticeSlot(c, req) then
        -- 客户端没发过 SetPracticeCS 就出发：按 teacher 建槽
        local loc = math.max(1, maxSlot(c.practice) + 1)
        c.practice[loc] = { teacher = tonumber(req and req.teacher) or 0,
                            student = tonumber(req and req.student) or 0, status = 0 }
    end
    local d = findPracticeSlot(c, req)
    -- 记录变更前是否已在外出态：只有真正从非 SETOUT 迁移到 SETOUT 才计一次游历。
    local prevStatus = type(d) == "table" and (tonumber(d.status) or 0) or 0
    local newTrip = false
    if type(d) == "table" then
        local R = rules()
        local now = nowOf(ctx.store)
        local months = tonumber(req and req.month) or 0
        if months <= 0 then months = tonumber(d.month) or 0 end
        if months <= 0 then months = R.practiceMonths end
        if months < 1 then months = 1 end
        if months > R.practiceMaxMonths then months = R.practiceMaxMonths end
        if req and req.teacher then d.teacher = tonumber(req.teacher) or d.teacher or 0 end
        if req and req.student then d.student = tonumber(req.student) or d.student or 0 end
        d.region = tonumber(req and req.region) or 0
        d.strategy = tonumber(req and req.strategy) or 0
        d.budget = tonumber(req and req.cost) or 0
        d.month = months
        d.startTime = now
        d.endTime = now + months
        d.initialEndTime = now + months
        d.returnTime = 0
        d.status = M.PRACTICE_STATUS.SETOUT
        d.events = nil
        d.reward = nil
        -- v6 成就埋点：真正出发（原先非外出态 + 至少有教师或学生）才计 1 次游历；
        -- 重复 SetOut 调整已在外出的槽不重复累计。真实目标 30022（type19 param116 num6
        -- "进行6次游历"，practice 事件即游历事件，见 SCRIPT_STATUS_DES_16021 游历事件）。
        if prevStatus ~= M.PRACTICE_STATUS.SETOUT
            and ((tonumber(d.student) or 0) > 0 or (tonumber(d.teacher) or 0) > 0) then
            newTrip = true
        end
        print(string.format("[CASTLEDBG] practice out teacher=%s student=%s region=%s strategy=%s months=%s %s->%s",
            tostring(d.teacher), tostring(d.student), tostring(d.region), tostring(d.strategy),
            tostring(months), tostring(now), tostring(d.endTime)))
    end
    if ctx and ctx.store_dirty then ctx.store_dirty() end
    ctx.respond(C.cmd.CASTLE, SID.PRACTICE_OUT, practiceSC(ctx.store, "UpdatePracticeSC"))
    M.pushTrainGroups(ctx, ctx.store)
    if newTrip then
        local okA, ach = pcall(require, "logic.achievement")
        if okA and type(ach) == "table" and type(ach.recordEvent) == "function" then
            local proxy = type(ctx.respond) == "function" and { respond = ctx.respond } or nil
            pcall(ach.recordEvent, ctx.store, "t30022", 1, proxy)
        end
    end
    return nil
end

--------------------------------------------------------------------------------
-- 传授：三个技能槽（5/7/9 级训练所解锁）
--   客户端发的是 {teacher, student, skillId, loc}；skillId=0 视为取消该槽。
--   传了合法师徒与技能 → startTime=now 起算；lvl 取学生已学等级（0 表示新学）。
--------------------------------------------------------------------------------
M.setLearnSkillReq = function(ctx, req)
    local c = trainStore(ctx.store)
    -- 【loc 是 0 基】TeachSkillCostWnd.dec:184 `SetLearnSkillCS(..., self.body_.loc - 1, ...)`
    --   / TeachSkillItem.dec:605 `SetLearnSkillCS(0, 0, self.idx_ - 1, 0)`；存档 learns 是 1 基 → +1。
    local loc = (tonumber(req and req.loc) or 0) + 1
    if loc < 1 then loc = 1 end
    if loc > 3 then loc = 3 end
    local d = c.learns[loc] or {}
    local teacher = tonumber(req and req.teacher) or 0
    local student = tonumber(req and req.student) or 0
    local skillId = tonumber(req and req.skillId) or 0
    d.teacher = teacher
    d.student = student
    d.skillId = skillId
    if skillId <= 0 or student <= 0 then
        d.startTime = d.startTime or 0
    else
        local R = rules()
        local actor = findActor(ctx.store, student)
        d.lvl = learnedLevel(actor, skillId, R.maxSkillLvl)
        d.startTime = nowOf(ctx.store)
        d.endTime = d.startTime + R.learnMonths
    end
    d.lvl = d.lvl or 0
    d.startTime = d.startTime or 0
    c.learns[loc] = d
    if ctx and ctx.store_dirty then ctx.store_dirty() end
    ctx.respond(C.cmd.CASTLE, SID.LEARN_SET, learnSC(ctx.store))
    return nil
end

-- eCastleLeaveCS(1003)：离开城堡窗口。
-- 查遍客户端（GameController/CastleTrainingWnd/NurseryCtrl/PracticeCtrl 等）：
--   只有 `GameController:CastleLeaveCS(reserve)` 的发送函数，server 侧没有对应 SC，
--   也没有任何 UI 调用点（窗口关闭走本地 Close）。服务端收到它只需做一次
--   时间补算（把离线期间到期的东西结算掉）并落盘，不回包。
function M.leaveReq(ctx)
    silentCatchup(ctx)
    if ctx and ctx.store_dirty then ctx.store_dirty() end
    print("[CASTLEDBG] leave")
    return nil
end

return M
