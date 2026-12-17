--------------------------------------------------------------------------------
-- achievement.lua —— 成就(7002) + 爵位称号(3007/1005, 3001/1160) 离线闭环
--
-- 只读核对依据：
--   AchievementMsg_pb: PartSC=1000, TakeCSC=1001, StartCSC=1002, UpdateSC=1003
--   RunGameState.luac:449-452,3335-3369；thing/part/AchievementPart.luac:16-67
--   称号：TradeMsg_pb.BuyTitleCS{actorUid,title} -> BuyTitleSC{errCode,actorUid,title}
--         ThingMsg_pb.SetTitleCS{titleId} -> SynTitleSC{titles repeated int32}
--         Actor:getTitle() 读 ACTOR_PROP_TITLE；TitlePart:update(titles) 缓存当前称号
--
-- 设计边界：
--   * 20 个成就 ID / 分类 / 三目标 / 奖励组来自 2.1.36 goal.dec；loot 取真实表。
--   * 原版 target.type 是联网服埋点，没有公开逐事件定义。这里用离线评估器：
--     可观测的等级/建筑/头衔直接读 store；其余事件由 M.recordEvent 累加。
--     没有外部事件时这些计数为 0，绝不伪造已完成、也不假装原版精确复刻。
--   * 称号是爵位(ACTOR_PROP_TITLE)，不是 TitleConfig 的 348 条英雄头衔皮肤。
--------------------------------------------------------------------------------
local M = {}

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"

local ACH_CMD = (C.pb.Global and C.pb.Global.eAchievementMsg) or 7002
local A = pbwrap.mod("AchievementMsg_pb")
local SUB = {
    part = A.eAchievementPartSC or 1000,
    take = A.eAchievementTakeCSC or 1001,
    start = A.eAchievementStartCSC or 1002,
    update = A.eAchievementUpdateSC or 1003,
}
-- 供其他模块在非 router 响应路径（如 battle.tick 返回帧数组）拼帧用
M.CMD = ACH_CMD
M.SUB = SUB

local THING_SUB = {
    brushOne = C.pb.Thing.eBrushPropSC or 1005,
    brushMany = C.pb.Thing.eBrushPropsSC or 1067,
    setTitle = C.pb.Thing.eSetTitleCS or 1160,
    synTitle = C.pb.Thing.eSynTitleSC or 1161,
}
local OK = 1
local BAD = 2                 -- GameErrCode.eInvalidNum，客户端仅判 ~= eErrOK

local function prop(name, fallback)
    return (C.prop and tonumber(C.prop[name])) or fallback
end
local P_SILVER = prop("USER_PROP_SILVER", 245)
local P_CRYSTAL = prop("USER_PROP_CRYSTAL", 247)
local P_TIME = prop("USER_PROP_TIME", 248)
local P_ACTOR_TITLE = prop("ACTOR_PROP_TITLE", 155)
local P_ACTOR_LV = prop("CREATURE_PROP_LVL", 5)
local P_MARRIED = prop("ACTOR_PROP_MARRY_STATUS", 162)

local function nowMonth(store)
    local u = store and store.user or {}
    return tonumber(u.worldTime) or tonumber((u.props or {})[P_TIME]) or 1
end
local function markDirty(ctx)
    if ctx and type(ctx.store_dirty) == "function" then ctx.store_dirty() end
end
local function hasValue(list, v)
    for _, x in ipairs(list or {}) do if x == v then return true end end
    return false
end

--------------------------------------------------------------------------------
-- 真实配置（只存数据，不抄客户端源码）
-- targets: {真实目标ID, 客户端进度条应显示的 targetValue, 离线评估 key}
--------------------------------------------------------------------------------
local GOALS = {
    -- 战斗：任务/要塞/职业/竞技场等联网埋点走 t<目标ID> 计数器
    {1001,1,60,91001,{{10011,15,"t10011"},{10012,4,"t10012"},{10013,6,"advancedJobActors"}}},
    {1002,1,60,91002,{{10021,20,"t10021"},{10022,2,"t10022"},{10023,60,"maxActorLevel"}}},
    {1003,1,120,91003,{{10031,3,"t10031"},{10032,2,"t10032"},{10033,10,"t10033"}}},
    {1004,1,120,91004,{{10041,30,"t10041"},{10042,4,"t10042"},{10043,80,"maxActorLevel"}}},
    {1005,1,240,91005,{{10051,40,"t10051"},{10052,100,"t10052"},{10053,100,"maxActorLevel"}}},
    -- 装备：铁匠铺等级可读；余下强化/改造/传家宝/神器为离线计数
    {2001,2,60,92001,{{20011,5,"building:3"},{20012,3,"t20012"},{20013,1,"t20013"}}},
    {2002,2,60,92002,{{20021,3,"t20021"},{20022,2,"t20022"},{20023,10,"t20023"}}},
    {2003,2,120,92003,{{20031,8,"building:3"},{20032,5,"t20032"},{20033,10,"t20033"}}},
    {2004,2,120,92004,{{20041,12,"t20041"},{20042,6,"t20042"},{20043,1,"t20043"}}},
    {2005,2,240,92005,{{20051,4,"t20051"},{20052,12,"t20052"},{20053,3,"t20053"}}},
    -- 内政：建筑等级可读；“升至9级建筑数”可由 store.castle.buildings 实算
    {3001,3,60,93001,{{30011,5,"building:4"},{30012,2,"t30012"},{30013,2,"t30013"}}},
    {3002,3,60,93002,{{30021,6,"building:8"},{30022,6,"t30022"},{30023,1,"t30023"}}},
    {3003,3,120,93003,{{30031,8,"building:9"},{30032,6,"t30032"},{30033,6,"t30033"}}},
    {3004,3,120,93004,{{30041,15,"building:1"},{30042,5,"buildings9"},{30043,8,"t30043"}}},
    {3005,3,240,93005,{{30051,10,"building:13"},{30052,100,"t30052"},{30053,4,"t30053"}}},
    -- 外交：爵位购买/头衔数可读；声望取存档数值；联姻及血统为离线计数
    -- v6 核对 goal.lua targetLib：40023/40043 的 num=1 且文案是「任意结婚对象的爵位
    -- 达到伯爵/公爵」，不是「拥有 N 名伯爵/公爵」（后者是 40032/40052）。改按已婚角色
    -- 配偶的 ACTOR_PROP_TITLE 派生，阈值 1。
    {4001,4,60,94001,{{40011,1,"t40011"},{40012,5,"t40012"},{40013,1,"titlePurchases"}}},
    {4002,4,60,94002,{{40021,300000,"prestigeMax"},{40022,25,"t40022"},{40023,1,"spouseTitleAtLeast3"}}},
    {4003,4,120,94003,{{40031,500000,"prestigeMax"},{40032,5,"titleAtLeast3"},{40033,70,"t40033"}}},
    {4004,4,120,94004,{{40041,1,"t40041"},{40042,6,"t40042"},{40043,1,"spouseTitleAtLeast4"}}},
    {4005,4,240,94005,{{40051,3,"t40051"},{40052,8,"titleAtLeast4"},{40053,100,"t40053"}}},
}
local GOAL_BY_ID, GOAL_ORDER = {}, {}
for i, g in ipairs(GOALS) do
    local row = { id=g[1], type=g[2], time=g[3], loot=g[4], targets={} }
    for j, t in ipairs(g[5]) do row.targets[j] = { id=t[1], tv=t[2], key=t[3] } end
    GOAL_BY_ID[row.id] = row; GOAL_ORDER[#GOAL_ORDER+1] = row
end
M.GOALS = GOALS

-- goal.dec 对应 loot.dec 真实奖励组。银/水晶进 user.props，道具进 store.things。
local REWARDS = {
    [91001]={silver=3000,crystal=20,goods={{5,1}}},
    [91002]={silver=4000,crystal=20,goods={{5,2}}},
    [91003]={silver=6000,crystal=30,goods={{5,6}}},
    [91004]={silver=8000,crystal=30,goods={{5,10}}},
    [91005]={silver=10000,crystal=50,goods={{5,15}}},
    [92001]={crystal=20,goods={{24,30},{5,1}}},
    [92002]={crystal=20,goods={{118,5},{5,2}}},
    [92003]={crystal=30,goods={{119,8},{5,6}}},
    [92004]={crystal=30,goods={{2,8},{5,10}}},
    [92005]={crystal=50,goods={{120,5},{5,15}}},
    [93001]={crystal=20,goods={{102,30},{5,1}}},
    [93002]={crystal=20,goods={{101,80},{5,2}}},
    [93003]={crystal=30,goods={{103,40},{5,6}}},
    [93004]={crystal=30,goods={{1,80},{5,10}}},
    [93005]={crystal=50,goods={{208,5},{5,15}}},
    [94001]={crystal=20,goods={{105,40},{5,1}}},
    [94002]={crystal=20,goods={{104,80},{5,2}}},
    [94003]={crystal=30,goods={{108,40},{5,6}}},
    [94004]={crystal=30,goods={{207,8},{5,10}}},
    [94005]={crystal=50,goods={{205,15},{5,15}}},
}
M.REWARDS = REWARDS

--------------------------------------------------------------------------------
-- 成就状态
--------------------------------------------------------------------------------
local function newGoalState(row)
    return { id=row.id, status=0 }             -- 0 NONE / 1 START / 2 FINISHED / 3 RECEIVED
end

function M.ensure(store)
    store = store or {}
    local st = store.achievement
    if type(st) ~= "table" then st = {}; store.achievement = st end
    st.version = 1
    if type(st.goals) ~= "table" then st.goals = {} end
    local old = {}
    for _, g in ipairs(st.goals) do
        if type(g)=="table" and GOAL_BY_ID[tonumber(g.id) or 0] then
            old[tonumber(g.id)] = tonumber(g.status) or 0
        end
    end
    local dense = {}
    for i,row in ipairs(GOAL_ORDER) do
        local s = old[row.id]
        if s and s >= 0 and s <= 3 then dense[i] = { id=row.id, status=s }
        else dense[i] = newGoalState(row) end
    end
    st.goals = dense
    st.curGoal = tonumber(st.curGoal) or 0
    if not GOAL_BY_ID[st.curGoal] then st.curGoal = 0 end
    st.curGoalMonth = tonumber(st.curGoalMonth) or 0
    st.goalPoint = tonumber(st.goalPoint) or 0
    st.counters = type(st.counters)=="table" and st.counters or {}
    if type(st.curTargets)~="table" then st.curTargets = {} end
    st.synced = st.synced == true
    return st
end

local function goalState(st, id)
    for _, g in ipairs(st.goals) do if g.id == id then return g end end
end
local function containsGoal(list, id)
    for _, v in ipairs(list or {}) do if v == id then return true end end
    return false
end

local function maxActorLevel(store)
    local mx = 0
    for _, a in pairs(store.actors or {}) do
        if type(a)=="table" then
            local v = tonumber((a.props or {})[P_ACTOR_LV]) or tonumber(a.level) or 0
            if v > mx then mx = v end
        end
    end
    return mx
end
local function buildingLevel(store, id)
    local b = (((store.castle or {}).buildings) or {})[id]
    if type(b)=="table" then return tonumber(b.level) or 0 end
    return tonumber(b) or 0
end
local function buildingsAtLeast9(store)
    local n = 0
    for _, b in pairs((store.castle or {}).buildings or {}) do
        local lv = type(b)=="table" and (tonumber(b.level) or 0) or (tonumber(b) or 0)
        if lv >= 9 then n = n + 1 end
    end
    return n
end
local function actorsWithTitleAtLeast(store, n)
    local c = 0
    for _, a in pairs(store.actors or {}) do
        if type(a)=="table" and (tonumber((a.props or {})[P_ACTOR_TITLE]) or 0) >= n then c = c + 1 end
    end
    return c
end
-- v6：真正已婚（spouseUid 指向存在的角色）且配偶爵位 >= n 的角色数。
-- 结婚状态由 marriage 模块写在 actor.spouseUid；这里只读存档，不改 marriage。
local function marriedSpouseTitleAtLeast(store, n)
    local c = 0
    local actors = store.actors or {}
    for _, a in pairs(actors) do
        if type(a) == "table" then
            local sid = tonumber(a.spouseUid) or 0
            local sp = sid > 0 and actors[sid] or nil
            if type(sp) == "table" and sid ~= (tonumber(a.uid) or -1)
                and (tonumber((sp.props or {})[P_ACTOR_TITLE]) or 0) >= n then
                c = c + 1
            end
        end
    end
    return c
end
local function maxPrestige(store)
    local mx, p = 0, store.prestige
    if type(p)=="table" then
        for k,v in pairs(p) do
            if type(k)=="number" and type(v)=="table" then v = v.value end
            if type(k)=="number" and type(v)=="number" and v>mx then mx=v end
        end
    end
    return mx
end

-- 10013「队伍中拥有6个高级职业角色」（targetLib type=15 param={3}）：
-- 离线按主出战组 groupId=0 中、职业 defSlot>=3（三阶职业及其精英职阶）的角色数派生。
-- 不用 recordEvent 累加：转职/换队/退队都应重算当前队伍状态，避免刷次数。
local function advancedJobActors(store)
    local groups = type(store.actorGroups) == "table" and store.actorGroups or {}
    local g = groups[0] or groups["0"]
    if type(g) ~= "table" then return 0 end
    local ids = g.actors or g.ids or {}
    local okG, growth = pcall(require, "logic.growth")
    local jobs = okG and type(growth) == "table" and growth.JOBS or nil
    if type(jobs) ~= "table" then return 0 end
    local seen, n = {}, 0
    for _, rawUid in ipairs(ids) do
        local uid = tonumber(rawUid) or 0
        if uid > 0 and not seen[uid] then
            seen[uid] = true
            local actors = type(store.actors) == "table" and store.actors or {}
            local actor = actors[uid] or actors[tostring(uid)]
            local props = type(actor) == "table" and actor.props or {}
            local jobId = tonumber(props[C.prop.CREATURE_PROP_OCCUP]) or 0
            local job = jobs[jobId]
            if type(job) == "table" and (tonumber(job.defSlot) or 0) >= 3 then n = n + 1 end
        end
    end
    return n
end

local function measure(store, st, key)
    if key == "maxActorLevel" then return maxActorLevel(store) end
    if key == "advancedJobActors" then return advancedJobActors(store) end
    if key == "buildings9" then return buildingsAtLeast9(store) end
    if key == "titleAtLeast3" then return actorsWithTitleAtLeast(store,3) end
    if key == "titleAtLeast4" then return actorsWithTitleAtLeast(store,4) end
    if key == "spouseTitleAtLeast3" then return marriedSpouseTitleAtLeast(store,3) end
    if key == "spouseTitleAtLeast4" then return marriedSpouseTitleAtLeast(store,4) end
    if key == "titlePurchases" then return tonumber((store.titles or {}).purchases) or 0 end
    if key == "prestigeMax" then return maxPrestige(store) end
    local b = key:match("^building:(%d+)$")
    if b then return buildingLevel(store, tonumber(b)) end
    return tonumber(st.counters[key]) or 0
end

-- 当前活跃目标的可观测快照（只覆盖 refresh 会改的字段），用于判断一次事件是否
-- 真的让客户端可见进度/状态变化，避免无关事件重复推 AchievementUpdateSC。
local function activeSnapshot(st)
    local activeId, activeStatus = 0, 0
    for _, g in ipairs(st.goals or {}) do
        if g.status == 1 then activeId, activeStatus = g.id, g.status; break end
    end
    local parts = { tostring(st.curGoal or 0), tostring(activeId), tostring(activeStatus) }
    for _, t in ipairs(st.curTargets or {}) do
        parts[#parts + 1] = tostring(t.id) .. ":" .. tostring(t.status) .. ":" .. tostring(t.value)
    end
    for _, id in ipairs(st.finishedGoals or {}) do parts[#parts + 1] = "f" .. tostring(id) end
    return table.concat(parts, "|")
end

-- 仅推帧：客户端 RunGameState:AchievementUpdateSC 只是 part:update(ret) 全量覆盖
-- （RunGameState.luac:3343-3351），任何时机收到都安全；不依赖成就窗打开。
local function pushUpdate(ctx, store, st)
    if type(ctx) ~= "table" or type(ctx.respond) ~= "function" then return false end
    local ok = pcall(ctx.respond, ACH_CMD, SUB.update, M.buildPartSC(store))
    if ok and st then st.synced = true end
    return ok
end

-- 供外部模块对「派生型目标」（建筑等级/角色最高等级/爵位等）做只读重算：
-- 不递增计数器、不改业务状态；refresh 后仅当活跃目标真实变化才推 UpdateSC。
-- 调用方通常已有自己的 store_dirty，这里不再重复标脏。
-- @return changed:boolean, partSC:消息对象|nil（ctx 无 respond 时返回供调用方自行 append）
function M.sync(store, ctx)
    if type(store) ~= "table" then return false, nil end
    local st = M.ensure(store)
    local before = activeSnapshot(st)
    M.refresh(store)
    local changed = activeSnapshot(st) ~= before
    local msg = nil
    if changed then
        msg = M.buildPartSC(store)
        if type(ctx) == "table" and type(ctx.respond) == "function" then
            local ok = pcall(ctx.respond, ACH_CMD, SUB.update, msg)
            if ok then st.synced = true; msg = nil end
        end
    end
    return changed, msg
end

-- 对外：让已有模块把真实事件计入成就；也用于单测与 Lead 后续挂接。
-- event = 目标ID(数字或 "t10011")；只接受真实目标，避免脏存档膨胀。
-- 规则：只接受正整增量（nil 视为 1）；调用方必须只在真实成功状态迁移处调用一次
-- （幂等去重由业务状态机负责，如 task.finished / 出发状态迁移 / 单次交易成功）。
function M.recordEvent(store, event, delta, ctx)
    local st = M.ensure(store)
    if type(event)=="number" then event = "t"..tostring(event) end
    if type(event)~="string" or not event:match("^t%d+$") then return false end
    local id = tonumber(event:sub(2))
    local exists = false
    for _, row in ipairs(GOAL_ORDER) do
        for _, t in ipairs(row.targets) do if t.id == id then exists = true end end
    end
    if not exists then return false end
    -- nil 表示一次；显式传入非法值必须拒绝，不能悄悄当成 1 或小数进度。
    if delta == nil then delta = 1 else delta = tonumber(delta) end
    if not delta or delta <= 0 or delta ~= delta or delta == math.huge or delta % 1 ~= 0 then
        return false
    end
    local before = activeSnapshot(st)
    st.counters[event] = (tonumber(st.counters[event]) or 0) + delta
    M.refresh(store)
    -- 活跃目标进度/完成态变化时，若调用方带 respond 上下文则同步推一条
    -- AchievementUpdateSC(7002/1003)，让客户端 AchievementPart 立即看到达标；
    -- 未激活目标/未传 ctx 时保持纯落库，不产生额外帧。
    if activeSnapshot(st) ~= before then pushUpdate(ctx, store, st) end
    -- 供 login/心跳等非 router 响应路径显式落盘；请求内可传 ctx。
    markDirty(ctx)
    return true
end

M.RECORD_EVENTS = {
    t10011="完成4盾及以上任务次数",t10012="同时占领次级城堡数",t10013="高级职业队员数",
    t10021="完成5盾及以上任务次数",t10022="同时占领核心城堡数",t10031="贵族竞技场胜场",
    t10032="要塞勋章持有数",t10033="诸神试炼最高层",t10041="完成7盾任务次数",t10042="要塞勋章持有数",
    t10051="完成8盾任务次数",t10052="诸神试炼最高层",t20012="+3及以上装备件数",t20013="已开启神器阶段数",
    t20021="打造装备次数",t20022="双改造属性装备件数",t20023="最高传家宝等级",t20032="5级改造属性数",
    t20033="最高传家宝等级",t20041="4级改造属性数",t20042="+6装备件数",t20043="神器件数",
    t20051="40级传家宝数",t20052="5级改造属性数",t20053="2级以上神器数",t30012="启航节交易次数",
    t30013="商会任务完成次数",t30022="游历次数",t30023="重点培育儿童数",t30032="神像修建数",
    t30033="拜祭先祖数",t30043="10级神像数",t30052="炼金成功次数",t30053="炼金术师人数",
    t40011="任一达到信赖的声望数",t40012="帮助团员结婚次数",t40022="城堡主厅联姻次数",t40033="高级血统成员百分比(70)",
    t40041="达到尊敬的声望数",t40042="达到信赖的声望数",t40051="达到尊敬的声望数",t40053="高级血统成员百分比(100)",
}

local function targetRows(store, st, row)
    local out = {}
    for i, t in ipairs(row.targets) do
        local v = measure(store, st, t.key)
        if v < 0 then v = 0 end
        if v > t.tv then v = t.tv end
        out[i] = { id=t.id, status=(v>=t.tv) and 1 or 0, value=v, targetValue=t.tv }
    end
    return out
end

-- 纯重算：不碰时间/发帧。活跃目标达标自动 START -> FINISHED(待领)。
function M.refresh(store)
    local st = M.ensure(store)
    local active
    for _, g in ipairs(st.goals) do if g.status == 1 then active = g end end
    if not active then st.curGoal = 0; return st end
    local row = GOAL_BY_ID[active.id]
    local rows = targetRows(store, st, row)
    st.curTargets = rows
    local allDone = true
    for _, t in ipairs(rows) do if t.value < t.targetValue then allDone = false end end
    if allDone then
        active.status = 2
        st.curGoal = 0
        if not containsGoal(st.finishedGoals, active.id) then
            st.finishedGoals = st.finishedGoals or {}; st.finishedGoals[#st.finishedGoals+1] = active.id
            table.sort(st.finishedGoals)
        end
    else
        st.curGoal = active.id
    end
    return st
end

local function buildDB(st)
    local db = pbwrap.new("DbEntity_pb", "AchievementPartDBEntity")
    for _, g in ipairs(st.goals) do
        local kv = db.goals:add(); kv.key = g.id; kv.value = g.status
    end
    db.curGoal = st.curGoal or 0
    db.curGoalMonth = st.curGoalMonth or 0
    for _, t in ipairs(st.curTargets or {}) do
        local r = db.curTargets:add()
        r.id=t.id; r.status=t.status; r.value=t.value; r.targetValue=t.targetValue
    end
    db.goalPoint = st.goalPoint or 0
    for _, id in ipairs(st.finishedGoals or {}) do db.finishedGoals:append(id) end
    return db
end

function M.buildPartSC(store)
    local st = M.ensure(store)
    local msg = pbwrap.new("AchievementMsg_pb", "AchievementPartSC")
    -- 嵌套消息不能整体赋值；pbwrap.nested 取父消息的 getter 引用。
    local db = pbwrap.nested(msg, "achievement")
    local built = buildDB(st)
    for i=1,#built.goals do
        local a,d = built.goals[i], db.goals:add(); d.key=a.key; d.value=a.value
    end
    db.curGoal=built.curGoal; db.curGoalMonth=built.curGoalMonth; db.goalPoint=built.goalPoint
    for i=1,#built.curTargets do
        local a,d=built.curTargets[i],db.curTargets:add(); d.id=a.id; d.status=a.status; d.value=a.value; d.targetValue=a.targetValue
    end
    for i=1,#built.finishedGoals do db.finishedGoals:append(built.finishedGoals[i]) end
    return msg
end
M.firstSC = function(store) return M.buildPartSC(store) end

local function sendPart(ctx, store, update)
    local st = M.ensure(store)
    ctx.respond(ACH_CMD, update and SUB.update or SUB.part, M.buildPartSC(store))
    st.synced = true
end

-- Lead 在 loginGameReq 成功后的 RunGameState 阶段（心跳/补发）调用。
-- 可传 ctx 或 store；重复调用只重推快照，不改奖励状态。
function M.onEnter(ctx, store)
    if type(ctx)=="table" and ctx.store then store = ctx.store end
    store = store or ctx
    if type(store)~="table" then return nil end
    -- 只有首次物化或进度真正跨状态（START→FINISHED / 追加 finishedGoals）才脏；
    -- 已落盘快照的重复重推不应让每次心跳都写文件。
    local fresh = type(store.achievement)~="table" or type(store.achievement.goals)~="table"
    local prevStatus, prevCur
    if not fresh then
        prevStatus = {}
        for i,g in ipairs(store.achievement.goals) do
            prevStatus[i] = type(g)=="table" and tonumber(g.status) or nil
        end
        prevCur = tonumber(store.achievement.curGoal)
    end
    M.refresh(store)
    local changed = fresh
    if not changed then
        local st = store.achievement
        if tonumber(st.curGoal) ~= prevCur or #st.goals ~= #prevStatus then
            changed = true
        else
            for i,g in ipairs(st.goals) do if g.status ~= prevStatus[i] then changed = true; break end end
        end
    end
    if changed then markDirty(ctx) end
    if type(ctx)=="table" and type(ctx.respond)=="function" then sendPart(ctx, store, false) end
    return store.achievement
end
M.pushProgression = M.onEnter

--------------------------------------------------------------------------------
-- 发奖（奖励只在此处、仅在 Take 合法状态迁移后发放）
--------------------------------------------------------------------------------
local function grantRewards(ctx, store, lootId)
    local rw = REWARDS[lootId] or {}
    local thing = require "logic.thing"
    local user = thing.ensureUser(store)
    user.props = user.props or {}
    local ids, vals = {}, {}
    if (rw.silver or 0) > 0 then
        user.silver = (tonumber(user.silver) or 0) + rw.silver
        user.props[P_SILVER] = user.silver
        ids[#ids+1] = P_SILVER; vals[#vals+1] = user.silver
    end
    if (rw.crystal or 0) > 0 then
        user.crystal = (tonumber(user.crystal) or 0) + rw.crystal
        user.props[P_CRYSTAL] = user.crystal
        ids[#ids+1] = P_CRYSTAL; vals[#vals+1] = user.crystal
    end
    if #ids > 0 then
        local brush = pbwrap.new("ThingMsg_pb", "ThingBrushPropsMsgSC")
        brush.uid = user.uid or 0
        pbwrap.fillRepeated(brush, "propID", ids); pbwrap.fillRepeated(brush, "intValue", vals)
        ctx.respond(C.cmd.THING, THING_SUB.brushMany, brush)
    end
    local created = {}
    store.things = store.things or {}
    local okS, Store = pcall(require, "data.store")
    for _, g in ipairs(rw.goods or {}) do
        local uid = 0
        if okS and type(Store)=="table" and type(Store.allocUid)=="function" then
            local okA, u = pcall(Store.allocUid, store, "thing"); if okA then uid=u end
        end
        if uid==0 then uid=(tonumber(store.nextThingUid) or 900000)+1; store.nextThingUid=uid end
        local th = { uid=uid, kind="goods", goodsId=g[1], count=g[2], params={} }
        store.things[uid] = th; created[#created+1] = th
    end
    if #created > 0 then
        local okB, battle = pcall(require, "logic.battle")
        if okB and type(battle)=="table" and type(battle.buildGoodsFrames)=="function" then
            local okF, frames = pcall(battle.buildGoodsFrames, created)
            if okF then for _, f in ipairs(frames or {}) do ctx.respond(f.cmdID, f.subID, f.msg) end end
        end
    end
end

local function prevGoal(id)
    local row = GOAL_BY_ID[id]
    for i=2,#GOAL_ORDER do
        if GOAL_ORDER[i].id==id and GOAL_ORDER[i-1].type==row.type then return GOAL_ORDER[i-1].id end
    end
    return nil
end

function M.achStartReq(ctx, req)
    local store = ctx.store
    local st = M.ensure(store)
    local id = type(req)=="table" and tonumber(req.goal) or nil
    local sc = pbwrap.new("AchievementMsg_pb", "AchievementStartSC")
    sc.goal = id or 0
    local valid = id and GOAL_BY_ID[id] and id%1==0
    local g = valid and goalState(st,id) or nil
    local prevId = valid and prevGoal(id) or nil
    local prevOk = false
    if prevId then local pg=goalState(st,prevId); prevOk = pg and pg.status>=2 end
    if prevId==nil then prevOk=true end
    local reason
    if not g then reason="bad_goal"
    elseif (tonumber(st.curGoal) or 0) ~= 0 then reason="already_active"
    elseif g.status ~= 0 then reason="not_available"
    elseif not prevOk then reason="previous_goal_locked"
    end
    if reason then
        if not st.synced then sendPart(ctx, store, false) end
        sc.errCode = BAD
        ctx.respond(ACH_CMD, SUB.start, sc)
        return false, reason
    end
    -- Start 先落状态再评估：即使当前存档已经满足目标，也必须先合法 Start 才可领奖。
    g.status = 1
    st.curGoal = id
    st.curGoalMonth = nowMonth(store)
    st.curTargets = targetRows(store, st, GOAL_BY_ID[id])
    st.finishedGoals = st.finishedGoals or {}
    M.refresh(store)
    markDirty(ctx)
    if not st.synced then sendPart(ctx, store, false) end
    sc.errCode = OK
    ctx.respond(ACH_CMD, SUB.start, sc)
    sendPart(ctx, store, true)
    return true, st.curGoal==0 and "finished" or "active"
end

function M.achTakeReq(ctx, req)
    local store = ctx.store
    local st = M.ensure(store)
    local id = type(req)=="table" and tonumber(req.goal) or nil
    local valid = id and GOAL_BY_ID[id] and id%1==0
    local g = valid and goalState(st,id) or nil
    if not g or g.status ~= 2 or not containsGoal(st.finishedGoals,id) then
        -- TakeSC 没有 errCode；非法领取绝不回成功帧/发奖，只回当前快照。
        sendPart(ctx, store, st.synced == true)
        return false, "not_claimable"
    end
    g.status = 3
    for i,v in ipairs(st.finishedGoals) do if v==id then table.remove(st.finishedGoals,i); break end end
    st.goalPoint = (tonumber(st.goalPoint) or 0) + 10
    markDirty(ctx)
    if not st.synced then sendPart(ctx, store, false) end
    local sc = pbwrap.new("AchievementMsg_pb", "AchievementTakeSC")
    sc.goal = id
    ctx.respond(ACH_CMD, SUB.take, sc)
    sendPart(ctx, store, true)
    grantRewards(ctx, store, GOAL_BY_ID[id].loot)
    return true
end

--------------------------------------------------------------------------------
-- 爵位称号：真实协议；透明离线规则
--   * 可买 1..4：骑士/男爵/伯爵/公爵；0=平民，不可购买。
--   * 真实 city.dec titleshop 价格：2 / 16 / 120 / 1000（软币“金币”图标）。
--     离线版把 ResourcePart id=1 作为 user.silver 的同步镜像（首次按当前银币建账），
--     购买同时扣两者并刷顶栏；不做免费，也不够则拒绝。
--   * 购买对象是 actorUid：要升级到 N，该角色当前爵位必须 N-1（TitleChoiceWnd
--     的筛选条件）。扣费一次；成功后角色 ACTOR_PROP_TITLE 立即变为 N。
--   * store.titles.owned 是账号已拥有爵位（去重递增）；current 是 SetTitleCS 选中的
--     展示爵位，0 表示卸下。BuyTitle 若尚未选择展示则自动选新爵位。
--------------------------------------------------------------------------------
local TITLE_PRICES = { [1]=2, [2]=16, [3]=120, [4]=1000 }
M.TITLE_PRICES = TITLE_PRICES

local function ensureTitleState(store)
    local ts = store.titles
    if type(ts) ~= "table" then ts = {}; store.titles = ts end
    ts.version = 1
    if type(ts.owned) ~= "table" then ts.owned = {} end
    local seen, ids = {}, {}
    for _, e in ipairs(ts.owned) do
        local id = type(e)=="table" and tonumber(e.id) or tonumber(e)
        if id and id>=0 and id<=4 and not seen[id] then seen[id]=true; ids[#ids+1]=id end
    end
    if not seen[0] then ids[#ids+1]=0; seen[0]=true end
    table.sort(ids)
    ts.owned = {}
    for i,id in ipairs(ids) do ts.owned[i] = { id=id } end
    ts.current = tonumber(ts.current) or 0
    if not seen[ts.current] then ts.current = 0 end
    ts.purchases = tonumber(ts.purchases) or 0
    if not ts.goldSeeded then ts.goldSeeded = false end
    return ts
end
local function ownsTitle(ts, id)
    for _, e in ipairs(ts.owned) do if e.id == id then return true end end
    return false
end
local function ownTitle(ts, id)
    if ownsTitle(ts,id) then return end
    ts.owned[#ts.owned+1] = { id=id }
    table.sort(ts.owned, function(a,b) return a.id < b.id end)
end
local function goldState(store, user)
    local ts = ensureTitleState(store)
    store.resources = type(store.resources)=="table" and store.resources or {}
    local g = store.resources[1]
    if type(g) ~= "table" then
        store.resources[1] = { value=(tonumber(user.silver) or 0), gen=0, lastYear=0, curYear=0 }
        g = store.resources[1]
    end
    if not ts.goldSeeded then
        -- 老存档若已有 id=1 资源以真实余额为准；缺失才由银币建镜像。
        ts.goldSeeded = true
    end
    g.value = tonumber(g.value) or 0
    return g
end

function M.buildTitleSC(store)
    local ts = ensureTitleState(store or {})
    local sc = pbwrap.new("ThingMsg_pb", "SynTitleSC")
    if (tonumber(ts.current) or 0) > 0 then sc.titles:append(ts.current) end
    return sc
end

local function actorBrush(ctx, actor, propId, value)
    local sc = pbwrap.new("ThingMsg_pb", "ThingBrushPropMsgSC")
    sc.uid = actor.uid
    sc.propID = propId
    sc.valueType = 0
    sc.intValue = value
    ctx.respond(C.cmd.THING, THING_SUB.brushOne, sc)
end

-- 兼容宿主 init.lua 尚未登记两家枚举名例外时的真实请求：
-- protocol.router 会把未映射请求的 req 传成 nil，但原始帧保存在 ctx.raw。
-- 仅在自己的 handler 入口、仅当 req 缺失时，按确切的请求类名解码；
-- 正常 req 已是消息对象时零开销。Lead 在 init.lua 的 CLASS_OVERRIDE 补上后
-- 这里自然不再触发（保留也无害，便于模块脱离宿主单测/灰发）。
local function decodeOwnReq(ctx, req, modName, clsName)
    if type(req)=="table" then return req end
    if type(ctx)=="table" and type(ctx.raw)=="string" and #ctx.raw>0 then
        local okObj, msg = pcall(pbwrap.decode, modName, clsName, ctx.raw)
        if okObj and type(msg)=="table" then return msg end
    end
    return req
end

function M.buyTitleReq(ctx, req)
    local store = ctx.store
    local ts = ensureTitleState(store)
    req = decodeOwnReq(ctx, req, "TradeMsg_pb", "BuyTitleCS")
    local actorUid = type(req)=="table" and tonumber(req.actorUid) or nil
    local title = type(req)=="table" and tonumber(req.title) or nil
    local sc = pbwrap.new("TradeMsg_pb", "BuyTitleSC")
    sc.errCode = BAD; sc.actorUid = actorUid or 0; sc.title = title or 0
    local actor = actorUid and (store.actors or {})[actorUid] or nil
    local price = title and TITLE_PRICES[title] or nil
    local reason
    if not actor or type(actor)~="table" then reason="bad_actor"
    elseif not price or title%1~=0 then reason="bad_title"
    end
    local cur = 0
    local user
    if not reason then
        local thing = require "logic.thing"
        user = thing.ensureUser(store)
        actor.props = actor.props or {}
        cur = tonumber(actor.props[P_ACTOR_TITLE]) or 0
        local g = goldState(store, user)
        local silver = tonumber(user.silver) or tonumber(user.props[P_SILVER]) or 0
        if cur ~= title-1 then reason="title_order"
        elseif silver < price or g.value < price then reason="not_enough"
        end
    end
    if reason then
        ctx.respond(C.cmd.TRADE, C.pb.Trade.eBuyTitleCSC or 1005, sc)
        return false, reason
    end
    local g = store.resources[1]
    local silver = (tonumber(user.silver) or tonumber(user.props[P_SILVER]) or 0) - price
    g.value = (tonumber(g.value) or 0) - price
    user.silver = silver; user.crystal = tonumber(user.crystal) or 0
    user.props[P_SILVER] = silver
    actor.props[P_ACTOR_TITLE] = title
    ownTitle(ts,title); ts.purchases = (ts.purchases or 0) + 1
    if (tonumber(ts.current) or 0) == 0 then ts.current = title end
    local st = M.ensure(store)
    local snapBefore = activeSnapshot(st)
    M.refresh(store)
    -- 爵位购买/角色爵位变化会让外交类派生目标（titlePurchases/titleAtLeast*/配偶爵位）
    -- 立即推进；只有活跃目标真实变化才在业务帧末尾补一条 AchievementUpdateSC。
    local achChanged = activeSnapshot(st) ~= snapBefore
    markDirty(ctx)

    sc.errCode = OK
    ctx.respond(C.cmd.TRADE, C.pb.Trade.eBuyTitleCSC or 1005, sc)
    actorBrush(ctx, actor, P_ACTOR_TITLE, title)
    local brush = pbwrap.new("ThingMsg_pb", "ThingBrushPropsMsgSC")
    brush.uid = user.uid or 0
    pbwrap.fillRepeated(brush, "propID", {P_SILVER})
    pbwrap.fillRepeated(brush, "intValue", {silver})
    ctx.respond(C.cmd.THING, THING_SUB.brushMany, brush)
    local okP, part = pcall(require, "logic.part")
    if okP and type(part)=="table" and type(part.resourceEntries)=="function" and type(part.buildResourcePartSC)=="function" then
        ctx.respond(C.cmd.THING, C.pb.Thing.eResourcePartSC or 1010, part.buildResourcePartSC(part.resourceEntries(store)))
    end
    ctx.respond(C.cmd.THING, THING_SUB.synTitle, M.buildTitleSC(store))
    if achChanged then pushUpdate(ctx, store, st) end
    return true, sc
end

function M.setTitleReq(ctx, req)
    local store = ctx.store
    local ts = ensureTitleState(store)
    req = decodeOwnReq(ctx, req, "ThingMsg_pb", "SetTitleCS")
    local id = type(req)=="table" and tonumber(req.titleId) or nil
    local valid = id ~= nil and id >= 0 and id <= 4 and id%1==0
    if valid and id > 0 and not ownsTitle(ts,id) then valid = false end
    local changed = false
    if valid then
        local nextCur = id
        if ts.current ~= nextCur then ts.current = nextCur; changed = true end
        if changed then M.refresh(store); markDirty(ctx) end
    end
    -- 无 errCode，只有真实状态快照；非法请求回当前状态且不改存档。
    ctx.respond(C.cmd.THING, THING_SUB.synTitle, M.buildTitleSC(store))
    return changed, id
end

M.ROUTES = {
    { ACH_CMD, SUB.start, M.achStartReq, "成就开始 StartCS(1002)->StartSC + UpdateSC" },
    { ACH_CMD, SUB.take,  M.achTakeReq,  "成就领奖 TakeCS(1001)->TakeSC + 实发奖励 + UpdateSC" },
    { C.cmd.TRADE, C.pb.Trade.eBuyTitleCSC or 1005, M.buyTitleReq, "爵位购买 BuyTitleCS->BuyTitleSC + 扣费/角色属性刷新" },
    { C.cmd.THING, THING_SUB.setTitle, M.setTitleReq, "成就称号装备/卸下 SetTitleCS->SynTitleSC" },
}

return M
