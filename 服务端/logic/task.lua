--------------------------------------------------------------------------------
-- logic/task.lua —— 城市任务 / 主线推进 / 章节解锁（eTaskMsg 3005，离线版）
--
-- 【客户端协议依据（只读源码：新包_2.1.36.87091\decrypted\assets\src\app\）】
--   1) TaskMsg_pb 枚举（net/pb_lua/TaskMsg_pb.luac 末尾）：
--        eAcceptTaskCS=1000 / eAcceptTaskSC=1001 / eSubmitTaskSC=1002
--        eSyncTaskDetailSC=1003 / eListAvailableTaskCS=1004 / eListAvailableTaskSC=1005
--        eAbortTaskCS=1006 / eAbortTaskSC=1007 / eGetTaskMedalCS=1008 / eGetTaskMedalSC=1009
--        eSetTaskUseMedalCS=1010 / eRefreshTaskCS=1011 / eRefreshTaskSC=1012
--      【关键事实】**没有 SubmitTaskCS**！GameController.luac:813-817 的
--        SubmitTaskCS 里访问 TaskMsg_pb.SubmitTaskCS / TaskMsg_pb.eSubmitTaskCS
--        （两者都不存在），且全工程没有任何调用点 → 客户端不会发提交请求，
--        SubmitTaskSC(1002) 是**纯服务端推送**：服务端在任务达成时主动推
--        RunGameState.luac:1821-1832 → 若 TaskConfig.lootGroup>0 弹 TaskRewardWnd
--        （TaskRewardWnd.luac:45-98 读 LootConfig:get(lootGroup).rewards）。
--   2) SyncTaskDetailSC（RunGameState.luac:1834-1845）：
--        tasks[i] 只取 {taskId, status, gotMonth} 传 taskPart:refresh(taskData)；
--        TaskPart:refresh（thing/part/taskPart.luac:80-87）**只用 data[1] 当主线槽
--        trunkTask_、data[2] 当支线槽 branchTask_**（其余元素被忽略）。
--        ⇒ 本模块固定下发两条：tasks[1]=主线槽(type=eTrunk)，tasks[2]=支线槽(type=eBranch)；
--        空槽也必须填 taskId=0 的占位（TaskPart:updateTask 会 TaskConfig:get(0)=nil → 槽置空），
--        否则 refresh 里 index nil 会直接崩。
--        同时 todayMedalCount → dataPart:setTaskMedal；crystalRefreshCount → setRefreshTaskCount。
--   3) ListAvailableTaskSC（RunGameState.luac:1847-1860）：只负责城市「可接列表」，
--      发 EventID.TASK_LIST_REFRESH({cityId, taskIds}) → TaskWnd.luac:128-136 打开任务栏。
--   4) AcceptTaskCS{taskId(REQ), cityId(OPT)}（GameController.luac:775-781；schema）→
--      AcceptTaskSC{errCode, errDescription}（RunGameState.luac:1804-1811）：
--      errOK → ACCEPT_TASK_SUC → TaskWnd:onAcceptSuc（TaskWnd.luac:560-563）关任务栏+关城市。
--   5) AbortTaskCS{taskId(REQ), cityId(OPT)}（GameController.luac:783-789）→
--      AbortTaskSC{errCode, errDescription}（RunGameState.luac:1813-1819）成功无 UI 刷新，
--      必须补 SyncTaskDetailSC 才会清掉任务栏的「放弃」状态。
--   6) GetTaskMedalCS{userId(REQ)}→GetTaskMedalSC{count,leftCount}（RunGameState.luac:1862-1869）；
--      SetTaskUseMedalCS{useMedal} 无对应 SC；RefreshTaskCS{cityId}→
--      RefreshTaskSC{crystalRefreshCount}（RunGameState.luac:1871-1876）。
--   7) 主线/章节解锁（windows/castle/CastleWnd.luac:387-488）：
--        TaskPart:isEndTaskById(id) = trunkTask_ 且 trunkTask_.getTaskID() >= id
--        TaskPart:isEndTask2()      = trunkTask_ 且 trunkTask_.getTaskID() >= ConstConfig.endStory1
--        （thing/part/taskPart.luac:90-109,134-142；ConstConfig.endStory1=699999）。
--        点金工坊 = BuildingTypeEnum.BUILDING_TYPE_ALCHEMY=13（base/global.luac:1197），
--        CastleConfig.alchemy = { castleLevel=0, prestigeType=21, prestigeLevel=2 }
--        （cfg/data/castle.luac 内嵌 castle.lua:910-915；prestige.luac [21].lv2=3200）：
--          prestige 等级不足 2 且 taskPart:isEndTask2()==false → 显示「通关主线任务」锁；
--          所以解锁条件 = 主线全部完成（trunk 槽 taskId>=699999）+ 声望 21 达到 lv2。
--        TaskConfig（cfg/data/task.luac）没有 taskNeed 之类前置字段：主线行
--        isStoryLine=1 共 150 行（taskType 全 0、无 lootGroup/triggersID），按 taskID
--        升序即链条，最后是哨兵行 699999；支线行 isStoryLine=0 才是任务栏可接项。
--
-- 【存档结构（store.task，旧档缺字段自动补默认）】
--   store.task = {
--     accepted = { [taskId] = { taskId, cityId, gotMonth, status, kind="branch"|"trunk" } },
--     finished = { [taskId] = true },
--     branchId = 0,                       -- 当前支线槽（tasks[2]）
--     trunkId  = 0,                       -- 当前主线槽（tasks[1]）
--     mainline = { inited, done, current, finished = { [id]=true } },
--     medals = { leftCount = 0 }, todayMedalCount = 0, crystalRefreshCount = 0,
--     useMedal = 0, lastTrigger = 0, lastSeenBattleTrigger = 0,
--     prestige = { [21] = 3200 },         -- 主线完成后的声望加成（part.buildPrestigePartSC 覆盖）
--     unlocked = { mainlineDone = true, buildings = { [13] = true } },
--     totalFinished = 0,
--   }
--
-- 【离线可玩规则（保守可回退）】
--   * 支线：一次只能接 1 个（TaskWnd.luac:459 branchTaskID_>0 时接取按钮本就置灰）。
--     接取写 gotMonth=worldTime；完成条件（任一）：
--       ① 战斗触发匹配（store.lastBattleTrigger / task.onBattleWin）
--       ② 到达任务 mapPoint（store.point == row.mapPoint）
--       ③ 接取后经过 M.COMPLETE_MONTHS（默认 1）个月
--     达成后由 M.tick(ctx) 自动走 completeTask → 发奖 → 推 SubmitTaskSC + SyncTaskDetailSC。
--   * 发奖：优先 TaskConfig.lootGroup → LootConfig:get(lootGroup).rewards
--     （type 2 银币 / 3 水晶 / 4 道具；道具入 store.things 并复用 battle.buildGoodsFrames
--     发 CreateGoodsSC+PackageAddItemSC；银币/水晶发 ThingBrushPropsMsgSC）。
--     配置缺失或没有可用奖励 → 只发 M.DEFAULT_REWARD_SILVER（默认 200）并在日志标 default。
--   * 主线：M.tick 首次看到主线时自动把当前主线行放进 trunk 槽（接取），
--     满足同上条件后推进到下一行（每次 tick 最多推进 1 行，避免一帧烧穿整条链）；
--     全部完成后 trunk 槽 = 699999（eHasBeenDone）→ 客户端 isEndTask2/endTaskID 全满足，
--     同时写 store.task.prestige[21]=lv2 并推 PrestigeRefreshSC + CastleRefreshSC。
--     M.advanceMainline(ctx, steps) 供测试/Lead 调试快速推进。
--   * 所有请求 req=nil / 未知 taskId / 条件不满足一律回错误码，不抛错。
--------------------------------------------------------------------------------

local pbwrap = require "logic.pbwrap"
local C      = require "logic.const"

local M = {}

local P     = C.prop
local T     = C.pb.Task
local Thing = C.pb.Thing
local Err   = C.pb.Err

local OK         = Err.eErrOK
local E_INVALID  = Err.eInvalidNum
local E_NULL     = Err.eErrNullObject
local E_OPWRONG  = Err.eOperationWrong
local E_INELIG   = Err.eIneligible
local E_SILVER   = Err.eErrNotEnoughSilver

-- TaskStatus / TaskType（TaskMsg_pb.luac）
local ST_EMPTY      = T.eEmpty        -- 1
local ST_CAN_TAKE   = T.eCanTakeOver  -- 2
local ST_INPROCESS  = T.eInProcess    -- 3
local ST_DONE       = T.eHasBeenDone  -- 4
local TY_TRUNK      = T.eTrunk        -- 1
local TY_BRANCH     = T.eBranch       -- 2

M.LIST_LIMIT             = 6      -- 任务栏一屏 6 条（world.tasksForCity 默认值）
M.COMPLETE_MONTHS        = 1      -- 保守完成规则：接取后 N 个月可提交
M.DEFAULT_REWARD_SILVER  = 200    -- 无 LootConfig 时的保底银币
M.MAINLINE_SENTINEL      = 699999 -- ConstConfig.endStory1（taskPart.dec:105）
M.ALCHEMY_BUILDING_ID    = 13     -- BuildingTypeEnum.BUILDING_TYPE_ALCHEMY（点金工坊）
M.PRESTIGE_ALCHEMY_ID    = 21     -- CastleConfig.alchemy.prestigeType
M.PRESTIGE_ALCHEMY_LV2   = 3200   -- prestige.luac [21].lv2（CastleWnd 要求 prestigeLevel=2）

--------------------------------------------------------------------------------
-- 客户端配置访问（真机 _G.TaskConfig 等已加载；纯 Lua 单测可 stub）
--------------------------------------------------------------------------------
local function globalCfg(name)
    local v = rawget(_G, name)
    if type(v) == "table" then return v end
    return nil
end

local function allRows(name)
    local cfg = globalCfg(name)
    if not cfg then return {} end
    local out, seen = {}, {}
    local function add(v)
        if type(v) == "table" and not seen[v] then
            seen[v] = true
            out[#out + 1] = v
        end
    end
    local ok, all = pcall(function()
        if type(cfg.getAll) == "function" then return cfg:getAll() end
        return nil
    end)
    if ok and type(all) == "table" then
        for _, v in pairs(all) do add(v) end
    end
    local db = rawget(cfg, "datebase") or rawget(cfg, "database")
    if type(db) == "table" then
        for _, v in pairs(db) do add(v) end
    end
    return out
end

local function cfgGet(name, id)
    local cfg = globalCfg(name)
    if not cfg or id == nil then return nil end
    if type(cfg.get) == "function" then
        local ok, row = pcall(function() return cfg:get(id) end)
        if ok and type(row) == "table" then return row end
    end
    local db = rawget(cfg, "datebase") or rawget(cfg, "database")
    if type(db) == "table" and type(db[id]) == "table" then return db[id] end
    return nil
end

local function taskRow(taskId)
    if type(taskId) ~= "number" or taskId <= 0 then return nil end
    return cfgGet("TaskConfig", taskId)
end

local function mainlineEndId()
    local cc = globalCfg("ConstConfig")
    local v = cc and tonumber(cc.endStory1)
    if v and v > 0 then return v end
    return M.MAINLINE_SENTINEL
end

local function prestigeLv2(id)
    local row = cfgGet("PrestigeConfig", id or M.PRESTIGE_ALCHEMY_ID)
    local v = row and tonumber(row.lv2)
    if v and v > 0 then return v end
    return M.PRESTIGE_ALCHEMY_LV2
end

local function nowMonth(store)
    return tonumber(store and store.user and store.user.worldTime) or 0
end

local function silverOf(store)
    local user = store and store.user
    if type(user) ~= "table" then return 0 end
    local props = user.props
    local v = type(props) == "table" and props[P.USER_PROP_SILVER] or nil
    if type(v) ~= "number" then v = user.silver end
    return tonumber(v) or 0
end

--------------------------------------------------------------------------------
-- 主线链（TaskConfig.isStoryLine ~= 0，按 taskID 升序；按配置表对象缓存）
--------------------------------------------------------------------------------
local mlCache, mlCacheCfg

function M.mainlineRows()
    local cfg = globalCfg("TaskConfig")
    if mlCache and mlCacheCfg == cfg then return mlCache end
    local rows = {}
    if cfg then
        for _, r in ipairs(allRows("TaskConfig")) do
            if type(r) == "table" and r.taskID and (tonumber(r.isStoryLine) or 0) ~= 0 then
                rows[#rows + 1] = r
            end
        end
        table.sort(rows, function(a, b)
            return (tonumber(a.taskID) or 0) < (tonumber(b.taskID) or 0)
        end)
    end
    mlCache, mlCacheCfg = rows, cfg
    return rows
end

local function mainlineEnsure(store, t)
    local ml = t.mainline
    if type(ml) ~= "table" then ml = {}; t.mainline = ml end
    if type(ml.finished) ~= "table" then ml.finished = {} end
    if ml.inited then return ml end
    local rows = M.mainlineRows()
    if #rows == 0 then return ml end
    ml.inited = true
    local endId = mainlineEndId()
    local first = tonumber(rows[1].taskID) or 0
    if first >= endId then
        ml.done = true
        ml.current = 0
    else
        if ml.done == nil then ml.done = false end
        local cur = tonumber(ml.current) or 0
        if cur <= 0 then cur = first end
        ml.current = cur
    end
    return ml
end

--------------------------------------------------------------------------------
-- 存档
--------------------------------------------------------------------------------
function M.ensure(store)
    if type(store) ~= "table" then return nil end
    local t = store.task
    if type(t) ~= "table" then
        t = {}
        store.task = t
    end
    if type(t.accepted) ~= "table" then t.accepted = {} end
    if type(t.finished) ~= "table" then t.finished = {} end
    t.branchId = tonumber(t.branchId) or 0
    t.trunkId  = tonumber(t.trunkId) or 0
    t.totalFinished = tonumber(t.totalFinished) or 0
    t.todayMedalCount = tonumber(t.todayMedalCount) or 0
    t.crystalRefreshCount = tonumber(t.crystalRefreshCount) or 0
    t.useMedal = tonumber(t.useMedal) or 0
    t.lastTrigger = tonumber(t.lastTrigger) or 0
    t.lastSeenBattleTrigger = tonumber(t.lastSeenBattleTrigger) or 0
    if type(t.medals) ~= "table" then t.medals = {} end
    t.medals.leftCount = tonumber(t.medals.leftCount) or 0
    if type(t.prestige) ~= "table" then t.prestige = {} end
    if type(t.unlocked) ~= "table" then t.unlocked = {} end
    if type(t.unlocked.buildings) ~= "table" then t.unlocked.buildings = {} end
    -- 旧档自愈：accepted 里有但槽位丢失的，按 kind 归位（只保留最新一个）
    for taskId, acc in pairs(t.accepted) do
        if type(acc) == "table" then
            acc.taskId = tonumber(acc.taskId) or taskId
            acc.gotMonth = tonumber(acc.gotMonth) or nowMonth(store)
            acc.status = tonumber(acc.status) or ST_INPROCESS
            if acc.kind == "trunk" and t.trunkId == 0 then
                t.trunkId = taskId
            elseif acc.kind ~= "trunk" and t.branchId == 0 then
                t.branchId = taskId
            end
        end
    end
    if t.branchId > 0 and not t.accepted[t.branchId] then t.branchId = 0 end
    if t.trunkId > 0 and not t.accepted[t.trunkId] and not t.finished[t.trunkId] then
        t.trunkId = 0
    end
    mainlineEnsure(store, t)
    return t
end

-- 当前主线行 table（无配置/已完成返回 nil）
function M.mainlineCurrent(store)
    local t = M.ensure(store)
    if not t then return nil end
    local ml = t.mainline
    if ml.done or ml.current <= 0 then return nil end
    return taskRow(ml.current)
end

--------------------------------------------------------------------------------
-- 消息构造
--------------------------------------------------------------------------------
local function appendDetail(msg, taskId, status, cityId, typ, gotMonth)
    local d = msg.tasks:add()
    d.taskId  = tonumber(taskId) or 0
    d.status  = status or ST_EMPTY
    d.cityId  = tonumber(cityId) or 0
    d.type    = typ or TY_BRANCH
    d.gotMonth = tonumber(gotMonth) or 0
    return d
end

-- SyncTaskDetailSC：固定两条槽位（tasks[1]=主线，tasks[2]=支线；见文件头依据 2）
function M.buildSyncTaskDetailSC(store)
    local t = M.ensure(store)
    local msg = pbwrap.new("TaskMsg_pb", "SyncTaskDetailSC")

    local trunkId = t and t.trunkId or 0
    local trunkStatus, trunkCity, trunkGot = ST_EMPTY, 0, 0
    if trunkId > 0 then
        local acc = t.accepted[trunkId]
        if acc then
            trunkStatus = tonumber(acc.status) or ST_INPROCESS
            trunkCity = tonumber(acc.cityId) or 0
            trunkGot = tonumber(acc.gotMonth) or 0
        elseif t.finished[trunkId] then
            trunkStatus = ST_DONE
        else
            trunkStatus = ST_DONE
        end
    end
    appendDetail(msg, trunkId, trunkStatus, trunkCity, TY_TRUNK, trunkGot)

    local bid = t and t.branchId or 0
    local bStatus, bCity, bGot = ST_EMPTY, 0, 0
    if bid > 0 then
        local acc = t.accepted[bid]
        if acc then
            bStatus = tonumber(acc.status) or ST_INPROCESS
            bCity = tonumber(acc.cityId) or 0
            bGot = tonumber(acc.gotMonth) or 0
        else
            bStatus = ST_DONE
        end
    end
    appendDetail(msg, bid, bStatus, bCity, TY_BRANCH, bGot)

    msg.todayMedalCount = t and t.todayMedalCount or 0
    msg.crystalRefreshCount = t and t.crystalRefreshCount or 0
    return msg
end

-- 城市可接任务 ID 列表（过滤已接/已完成，最多 M.LIST_LIMIT 条）
function M.availableTasks(store, cityId)
    local t = M.ensure(store)
    local out = {}
    local okW, world = pcall(require, "logic.world")
    if not (okW and type(world) == "table" and type(world.tasksForCity) == "function") then
        return out
    end
    local okL, rows = pcall(world.tasksForCity, cityId, 100000)
    if not okL or type(rows) ~= "table" then return out end
    for _, row in ipairs(rows) do
        local id = tonumber(row.taskID)
        if id and id > 0
            and (tonumber(row.isStoryLine) or 0) == 0
            and not t.finished[id]
            and not t.accepted[id] then
            out[#out + 1] = row
            if #out >= M.LIST_LIMIT then break end
        end
    end
    return out
end

function M.buildListAvailableTaskSC(store, cityId)
    local msg = pbwrap.new("TaskMsg_pb", "ListAvailableTaskSC")
    msg.errCode = OK
    msg.errDescription = ""
    msg.cityId = cityId or 0
    for _, row in ipairs(M.availableTasks(store, cityId)) do
        msg.taskIds:append(tonumber(row.taskID))
    end
    return msg
end

-- 声望部件覆盖：在 part.buildPrestigePartSC 基础上套用 store.task.prestige
-- （Lead 登录补发声望时改调本函数，主线解锁的 lv2 才不会在重登后掉回 lv1）
function M.buildPrestigePartSC(store)
    local part = require "logic.part"
    local msg = part.buildPrestigePartSC(store)
    local t = M.ensure(store)
    local overrides = t and t.prestige
    if type(overrides) == "table" then
        for _, kv in ipairs(msg.prestiges) do
            local v = tonumber(overrides[kv.key])
            if v and v > (tonumber(kv.value) or 0) then kv.value = v end
        end
    end
    return msg
end

-- CastlePartSC 刷新（复用 acquire 只读 castle.buildPartSC；不改 castle.lua）
local function pushCastleRefresh(ctx, store)
    if not (ctx and ctx.respond) then return end
    local ok, castle = pcall(require, "logic.castle")
    if ok and type(castle) == "table" and type(castle.buildPartSC) == "function" then
        local okB, sc = pcall(castle.buildPartSC, store)
        if okB and sc then
            ctx.respond(C.cmd.CASTLE, C.pb.Castle.eCastleRefreshSC, sc)
        end
    end
end

local function pushPrestigeRefresh(ctx, store)
    if not (ctx and ctx.respond) then return end
    local ok, sc = pcall(M.buildPrestigePartSC, store)
    if ok and sc then
        ctx.respond(C.cmd.THING, Thing.ePrestigeRefreshSC, sc)
    end
end

local function respondSync(ctx, store)
    if ctx and ctx.respond then
        ctx.respond(C.cmd.TASK, T.eSyncTaskDetailSC, M.buildSyncTaskDetailSC(store))
    end
end

--------------------------------------------------------------------------------
-- 请求校验 / 错误回包
--------------------------------------------------------------------------------
local function respondAccept(ctx, code, desc)
    local sc = pbwrap.new("TaskMsg_pb", "AcceptTaskSC")
    sc.errCode = code
    sc.errDescription = desc or ""
    ctx.respond(C.cmd.TASK, T.eAcceptTaskSC, sc)
end

local function respondAbort(ctx, code, desc)
    local sc = pbwrap.new("TaskMsg_pb", "AbortTaskSC")
    sc.errCode = code
    sc.errDescription = desc or ""
    ctx.respond(C.cmd.TASK, T.eAbortTaskSC, sc)
end

local function respondSubmit(ctx, taskId, isUsedMedal)
    local sc = pbwrap.new("TaskMsg_pb", "SubmitTaskSC")
    sc.errCode = OK
    sc.errDescription = ""
    sc.taskId = taskId
    sc.isUsedMedal = isUsedMedal or 0
    ctx.respond(C.cmd.TASK, T.eSubmitTaskSC, sc)
end

local function respondRefresh(ctx, count)
    local sc = pbwrap.new("TaskMsg_pb", "RefreshTaskSC")
    sc.crystalRefreshCount = count or 0
    ctx.respond(C.cmd.TASK, T.eRefreshTaskSC, sc)
end

-- 任务是否属于该城市（同 country；MapConfig 缺失时保守放行）
function M.taskInCity(cityId, taskId)
    cityId = tonumber(cityId)
    taskId = tonumber(taskId)
    if not cityId or cityId <= 0 or not taskId or taskId <= 0 then return true end
    local okW, world = pcall(require, "logic.world")
    if okW and type(world) == "table" and type(world.tasksForCity) == "function" then
        local okL, list = pcall(world.tasksForCity, cityId, 100000)
        if okL and type(list) == "table" and #list > 0 then
            for _, r in ipairs(list) do
                if tonumber(r.taskID) == taskId then return true end
            end
            return false
        end
    end
    local row = taskRow(taskId)
    if row and row.mapPoint and tonumber(row.mapPoint) == cityId then return true end
    return true
end

--------------------------------------------------------------------------------
-- 完成条件
--------------------------------------------------------------------------------
function M.readyReason(store, taskId, row)
    local t = store and store.task
    if not t then return nil end
    local acc = t.accepted and t.accepted[taskId]
    if not acc then return nil end
    row = row or taskRow(taskId)
    if not row then return nil end
    -- ① 战斗触发匹配（显式 onBattleWin / battle.lua 的 store.lastBattleTrigger）
    local trig = tonumber(t.lastTrigger) or 0
    if trig > 0 then
        if tonumber(row.triggersID) == trig then return "trigger" end
        local trow = cfgGet("TriggersConfig", trig)
        if trow and row.mapPoint and tonumber(trow.param1) == tonumber(row.mapPoint) then
            return "trigger"
        end
    end
    -- ② 到达任务目标地图点
    local mp = tonumber(row.mapPoint) or 0
    if mp > 0 and tonumber(store.point) == mp then return "arrive" end
    -- ③ 接取后经过 COMPLETE_MONTHS 个月（保守可提交规则）
    local now = nowMonth(store)
    local got = tonumber(acc.gotMonth) or now
    local need = tonumber(M.COMPLETE_MONTHS) or 1
    if now - got >= need then return "time" end
    return nil
end

--------------------------------------------------------------------------------
-- 发奖
--------------------------------------------------------------------------------
local REWARD_SILVER  = 2   -- REWARD_TYPE.SILVER（base/global.luac）
local REWARD_CRYSTAL = 3
local REWARD_GOODS   = 4

local function computeRewards(row)
    local silver, crystal, goods = 0, 0, {}
    local lootId = row and tonumber(row.lootGroup) or 0
    local loot = nil
    if lootId > 0 then loot = cfgGet("LootConfig", lootId) end
    local rewards = loot and loot.rewards
    if type(rewards) == "table" then
        for _, r in ipairs(rewards) do
            local ty  = tonumber(r.type) or 0
            local num = tonumber(r.num) or 0
            local id  = tonumber(r.id) or 0
            if ty == REWARD_SILVER then
                silver = silver + num
            elseif ty == REWARD_CRYSTAL then
                crystal = crystal + num
            elseif ty == REWARD_GOODS and id > 0 and num > 0 then
                goods[#goods + 1] = { id = id, num = num }
            end
        end
    end
    if silver <= 0 and crystal <= 0 and #goods == 0 then
        silver = M.DEFAULT_REWARD_SILVER
        return silver, 0, {}, true
    end
    return silver, crystal, goods, false
end

local function dailyTaskBonus()
    local cc = globalCfg("ConstConfig")
    local v = cc and tonumber(cc.DailyTaskBonus)
    if v and v > 1 then return v end
    return 4
end

local function grantRewards(ctx, store, silver, crystal, goods)
    local okT, thing = pcall(require, "logic.thing")
    local user
    if okT and type(thing) == "table" and type(thing.ensureUser) == "function" then
        local okU, u = pcall(thing.ensureUser, store)
        if okU then user = u end
    end
    if not user then
        store.user = store.user or {}
        user = store.user
    end
    user.props = user.props or {}
    local propIds, vals = {}, {}
    if silver > 0 then
        user.silver = (tonumber(user.silver) or 0) + silver
        user.props[P.USER_PROP_SILVER] = user.silver
        propIds[#propIds + 1] = P.USER_PROP_SILVER
        vals[#vals + 1] = user.silver
    end
    if crystal > 0 then
        user.crystal = (tonumber(user.crystal) or 0) + crystal
        user.props[P.USER_PROP_CRYSTAL] = user.crystal
        propIds[#propIds + 1] = P.USER_PROP_CRYSTAL
        vals[#vals + 1] = user.crystal
    end
    if #propIds > 0 and ctx and ctx.respond then
        local brush = pbwrap.new("ThingMsg_pb", "ThingBrushPropsMsgSC")
        brush.uid = user.uid or 0
        pbwrap.fillRepeated(brush, "propID", propIds)
        pbwrap.fillRepeated(brush, "intValue", vals)
        ctx.respond(C.cmd.THING, Thing.eBrushPropsSC, brush)
    end

    if #goods > 0 then
        store.things = store.things or {}
        local okS, Store = pcall(require, "data.store")
        local created = {}
        for _, g in ipairs(goods) do
            local uid = 0
            if okS and type(Store) == "table" and type(Store.allocUid) == "function" then
                local okA, u = pcall(Store.allocUid, store, "thing")
                if okA and type(u) == "number" then uid = u end
            end
            if uid == 0 then
                uid = (store.nextThingUid or 900000) + 1
                store.nextThingUid = uid
            end
            local th = { uid = uid, kind = "goods", goodsId = g.id, count = g.num, params = {} }
            store.things[uid] = th
            created[#created + 1] = th
        end
        local okB, battle = pcall(require, "logic.battle")
        if okB and type(battle) == "table" and type(battle.buildGoodsFrames) == "function" then
            local okF, frames = pcall(battle.buildGoodsFrames, created)
            if okF and type(frames) == "table" and ctx and ctx.respond then
                for _, f in ipairs(frames) do
                    ctx.respond(f.cmdID, f.subID, f.msg)
                end
            end
        end
    end
end

--------------------------------------------------------------------------------
-- 完成支线
--------------------------------------------------------------------------------
-- v6 成就埋点：任务真正完成（状态已写入 t.finished，且本函数入口已用 finished
-- 去重）后，按 TaskConfig.stars（客户端 TaskWnd 版面难度 = N 盾，含"及以上"累计）
-- 累加战斗类目标。真实目标见 goal.lua targetLib：
--   10011(type19,num15) 完成4盾及以上任务 / 10021(num20) 5盾 / 10041(num30) 7盾 / 10051(num40) 8盾。
-- 主线行 stars=0，不满足任何阈值，自然不计数；3 盾及以下任务不产生伪造进度。
-- 传轻量 proxy 仅用于推 AchievementUpdateSC，不额外触发 store_dirty（业务末尾自己调）。
local SHIELD_ACH = { {4,"t10011"}, {5,"t10021"}, {7,"t10041"}, {8,"t10051"} }
local function recordTaskDoneAchievement(store, row, ctx)
    if type(store) ~= "table" or type(row) ~= "table" then return end
    local stars = tonumber(row.stars) or 0
    if stars < 4 then return end
    local okA, ach = pcall(require, "logic.achievement")
    if not (okA and type(ach) == "table" and type(ach.recordEvent) == "function") then return end
    local proxy = (type(ctx) == "table" and type(ctx.respond) == "function")
        and { respond = ctx.respond } or nil
    for _, pair in ipairs(SHIELD_ACH) do
        if stars >= pair[1] then
            pcall(ach.recordEvent, store, pair[2], 1, proxy)
        end
    end
end

-- @return boolean ok, string err
function M.completeTask(ctx, taskId, opts)
    opts = opts or {}
    local store = ctx and ctx.store or opts.store
    if type(store) ~= "table" then return false, "no store" end
    local t = M.ensure(store)
    if not t then return false, "no task store" end
    taskId = tonumber(taskId)
    if not taskId or taskId <= 0 then return false, "invalid taskId" end
    if t.finished[taskId] then return false, "already finished" end
    local acc = t.accepted[taskId]
    if not acc then return false, "not accepted" end
    local row = taskRow(taskId)
    if row and (tonumber(row.isStoryLine) or 0) ~= 0 then
        return M.completeMainlineTask(ctx, taskId, opts)
    end

    -- 消耗触发标记
    t.lastTrigger = 0

    local silver, crystal, goods, usedDefault = computeRewards(row)
    local isUsedMedal = (t.useMedal and t.useMedal > 0) and 1 or 0
    local bonus = 1
    if isUsedMedal > 0 and silver > 0 then
        bonus = dailyTaskBonus()
        silver = silver * bonus
    end

    t.accepted[taskId] = nil
    if t.branchId == taskId then t.branchId = 0 end
    if t.trunkId == taskId then t.trunkId = 0 end
    t.finished[taskId] = true
    t.totalFinished = (t.totalFinished or 0) + 1

    if ctx then
        grantRewards(ctx, store, silver, crystal, goods)
        if row then
            -- RunGameState:SubmitTaskSC 会读 TaskConfig:get(taskId).lootGroup，
            -- 无配置行时绝不能推 SubmitTaskSC（会 nil 索引崩）
            respondSubmit(ctx, taskId, isUsedMedal)
        end
        respondSync(ctx, store)
    else
        -- 无 ctx 的静默路径仍入账（供 tick 无 ctx 测试），只是不发帧
        grantRewards(nil, store, silver, crystal, goods)
    end
    -- v6 成就埋点：仅在上面状态迁移成功（已写入 finished）后按真实星级记录一次。
    recordTaskDoneAchievement(store, row, ctx)
    if ctx and ctx.store_dirty then ctx.store_dirty() end
    print(string.format("[TASKDBG] complete task=%s silver=%d crystal=%d goods=%d default=%s usedMedal=%d bonus=%d",
        tostring(taskId), silver, crystal, #goods, tostring(usedDefault), isUsedMedal, bonus))
    return true
end

--------------------------------------------------------------------------------
-- 主线推进 / 解锁
--------------------------------------------------------------------------------
function M.applyUnlocks(ctx, store)
    local t = M.ensure(store)
    if not t then return false end
    t.unlocked = t.unlocked or {}
    t.unlocked.buildings = t.unlocked.buildings or {}
    t.unlocked.mainlineDone = true
    -- 点金工坊（alchemy=13）解锁：客户端条件 = isEndTask2()（trunkId>=699999）
    -- + prestige(21) 等级 >= 2
    t.unlocked.buildings[M.ALCHEMY_BUILDING_ID] = true
    t.prestige = t.prestige or {}
    local need = prestigeLv2(M.PRESTIGE_ALCHEMY_ID)
    if (tonumber(t.prestige[M.PRESTIGE_ALCHEMY_ID]) or 0) < need then
        t.prestige[M.PRESTIGE_ALCHEMY_ID] = need
    end
    pushPrestigeRefresh(ctx, store)
    pushCastleRefresh(ctx, store)
    if ctx and ctx.store_dirty then ctx.store_dirty() end
    print(string.format("[TASKDBG] unlock mainlineDone=true building=%d prestige[%d]=%d",
        M.ALCHEMY_BUILDING_ID, M.PRESTIGE_ALCHEMY_ID, t.prestige[M.PRESTIGE_ALCHEMY_ID]))
    return true
end

function M.completeMainlineTask(ctx, taskId, opts)
    opts = opts or {}
    local store = ctx and ctx.store or opts.store
    if type(store) ~= "table" then return false, "no store" end
    local t = M.ensure(store)
    if not t then return false, "no task store" end
    local ml = t.mainline
    taskId = tonumber(taskId)
    if not taskId or taskId <= 0 then return false, "invalid taskId" end
    if t.finished[taskId] then return false, "already finished" end
    if not t.accepted[taskId] and ml.current ~= taskId then return false, "not accepted" end

    t.lastTrigger = 0
    ml.finished[taskId] = true
    t.finished[taskId] = true
    t.accepted[taskId] = nil
    t.totalFinished = (t.totalFinished or 0) + 1
    if t.trunkId == taskId then t.trunkId = 0 end

    local rows = M.mainlineRows()
    local endId = mainlineEndId()
    local nextId, nextRow = nil, nil
    for _, r in ipairs(rows) do
        local id = tonumber(r.taskID) or 0
        if id > taskId then
            nextId, nextRow = id, r
            break
        end
    end
    local done = false
    if not nextRow or nextId >= endId then
        done = true
    end

    if done then
        ml.done = true
        ml.current = 0
        -- 让客户端 TaskPart.trunkTask_.taskID >= ConstConfig.endStory1(699999)
        -- 同时满足 isEndTask()(415004) / isEndTaskById(606120 厨房等) 的阈值判断
        t.trunkId = endId
        t.finished[endId] = true
        t.accepted[endId] = nil
        if ctx then
            respondSync(ctx, store)
            M.applyUnlocks(ctx, store)
        else
            M.applyUnlocks(nil, store)
        end
        print(string.format("[TASKDBG] mainline done task=%s trunk=%s", tostring(taskId), tostring(endId)))
    else
        ml.current = nextId
        t.trunkId = nextId
        t.accepted[nextId] = {
            taskId = nextId,
            cityId = 0,
            gotMonth = nowMonth(store),
            status = ST_INPROCESS,
            kind = "trunk",
        }
        if ctx then
            respondSync(ctx, store)
        end
        print(string.format("[TASKDBG] mainline advance task=%s -> next=%s", tostring(taskId), tostring(nextId)))
    end
    -- v6 成就埋点：主线完成同样按真实 TaskConfig.stars 归类（当前主线行 stars=0 不计）。
    recordTaskDoneAchievement(store, taskRow(taskId), ctx)
    if ctx and ctx.store_dirty then ctx.store_dirty() end
    return true
end

-- 显式推进主线（测试/调试用）：忽略完成条件，连续完成 steps 步
function M.advanceMainline(ctx, steps)
    local store = ctx and ctx.store or ctx
    local t = M.ensure(store)
    if not t then return 0 end
    local n = tonumber(steps) or 1
    local count = 0
    for _ = 1, n do
        local ml = t.mainline
        if ml.done then break end
        local cur = tonumber(ml.current) or 0
        if cur <= 0 then break end
        if t.trunkId ~= cur or not t.accepted[cur] then
            t.trunkId = cur
            t.accepted[cur] = {
                taskId = cur, cityId = 0, gotMonth = nowMonth(store),
                status = ST_INPROCESS, kind = "trunk",
            }
        end
        local ok = M.completeMainlineTask(ctx, cur, { store = store })
        if not ok then break end
        count = count + 1
    end
    return count
end

-- 战斗胜利通知（供 Lead 在 battle 结算后调用；也可由 tick 吸收 store.lastBattleTrigger）
function M.onBattleWin(store, triggerId)
    if type(store) ~= "table" then return end
    local t = M.ensure(store)
    if not t then return end
    local id = tonumber(triggerId) or 0
    if id > 0 then
        t.lastTrigger = id
        t.lastSeenBattleTrigger = id
    end
end

--------------------------------------------------------------------------------
-- tick：吸收战斗触发、启动/推进主线、自动提交到期的支线
--------------------------------------------------------------------------------
function M.tick(ctx)
    local store = ctx and ctx.store or ctx
    if type(store) ~= "table" then return 0 end
    local t = M.ensure(store)
    if not t then return 0 end
    local ctxObj = (ctx and ctx.respond) and ctx or nil
    local changed = 0

    -- 1) 吸收 battle.lua 落盘的最近一次战斗触发（无需改 battle.lua）
    local lastB = tonumber(store.lastBattleTrigger)
    if lastB and lastB > 0 and lastB ~= t.lastSeenBattleTrigger then
        t.lastSeenBattleTrigger = lastB
        t.lastTrigger = lastB
        changed = changed + 1
    end

    -- 2) 主线：自动接管当前主线行；满足条件则推进一行（每次 tick 最多一步）
    local ml = t.mainline
    if ml and not ml.done and (tonumber(ml.current) or 0) > 0 then
        local cur = tonumber(ml.current)
        if t.trunkId ~= cur then
            local oldTrunk = t.trunkId
            if oldTrunk > 0 and oldTrunk ~= cur and t.accepted[oldTrunk] then
                t.accepted[oldTrunk] = nil
            end
            t.trunkId = cur
            if not t.accepted[cur] then
                t.accepted[cur] = {
                    taskId = cur, cityId = 0, gotMonth = nowMonth(store),
                    status = ST_INPROCESS, kind = "trunk",
                }
            end
            changed = changed + 1
            respondSync(ctxObj, store)
        end
        local row = taskRow(cur)
        local acc = t.accepted[cur]
        if acc and row and M.readyReason(store, cur, row) then
            local okC = M.completeMainlineTask(ctxObj, cur, { store = store })
            if okC then changed = changed + 1 end
        end
    elseif ml and ml.done and t.trunkId ~= mainlineEndId() then
        -- 旧档已完成但槽位没对齐到 699999（客户端 isEndTask2 依赖它）
        t.trunkId = mainlineEndId()
        t.finished[t.trunkId] = true
        t.accepted[t.trunkId] = nil
        respondSync(ctxObj, store)
        M.applyUnlocks(ctxObj, store)
        changed = changed + 1
    end

    -- 3) 支线：到期/到达/触发即提交
    if t.branchId > 0 then
        local bid = t.branchId
        local row = taskRow(bid)
        local acc = t.accepted[bid]
        if acc and row and M.readyReason(store, bid, row) then
            local okC = M.completeTask(ctxObj, bid, { store = store, auto = true })
            if okC then changed = changed + 1 end
        end
    end

    if changed > 0 and ctx and ctx.store_dirty then ctx.store_dirty() end
    return changed
end

--------------------------------------------------------------------------------
-- 请求处理
--------------------------------------------------------------------------------

-- eListAvailableTaskCS(1004)：可接列表 + 槽位详情（替换 world.listAvailableTaskReq 时用）
function M.listAvailableTaskReq(ctx, req)
    local store = ctx.store
    local t = M.ensure(store)
    -- 打开任务栏顺手推进一次（支线/主线到期就会在列表前先结算并推 SubmitTaskSC）
    pcall(M.tick, ctx)

    local cityId = (req and tonumber(req.cityId)) or (store and tonumber(store.city)) or 0
    if cityId <= 0 then
        local okW, world = pcall(require, "logic.world")
        cityId = (okW and type(world) == "table" and world.START_CITY) or 100
    end
    ctx.respond(C.cmd.TASK, T.eListAvailableTaskSC, M.buildListAvailableTaskSC(store, cityId))
    respondSync(ctx, store)
    return nil
end

-- eAcceptTaskCS(1000) → AcceptTaskSC(+SyncTaskDetailSC)
function M.acceptTaskReq(ctx, req)
    local store = ctx and ctx.store
    local t = store and M.ensure(store)
    if not t then
        respondAccept(ctx, E_INVALID, "存档无效")
        return nil
    end
    local taskId = req and tonumber(req.taskId) or 0
    if taskId <= 0 then
        respondAccept(ctx, E_INVALID, "任务ID无效")
        return nil
    end
    local row = taskRow(taskId)
    if not row then
        respondAccept(ctx, E_NULL, "任务不存在")
        return nil
    end
    if t.finished[taskId] then
        respondAccept(ctx, E_OPWRONG, "任务已完成")
        return nil
    end
    if t.accepted[taskId] or t.branchId == taskId or t.trunkId == taskId then
        respondAccept(ctx, E_OPWRONG, "任务已接取")
        return nil
    end

    local cityId = tonumber(req and req.cityId) or tonumber(store.city) or 0
    local isStory = (tonumber(row.isStoryLine) or 0) ~= 0
    local now = nowMonth(store)

    if isStory then
        -- 主线：只能按链条接当前主线行
        local ml = t.mainline
        if ml.done then
            respondAccept(ctx, E_OPWRONG, "主线已完成")
            return nil
        end
        if (tonumber(ml.current) or 0) ~= taskId then
            respondAccept(ctx, E_INELIG, "前置主线未完成")
            return nil
        end
        if t.trunkId > 0 and t.trunkId ~= taskId and t.accepted[t.trunkId] then
            respondAccept(ctx, E_OPWRONG, "已有进行中的主线任务")
            return nil
        end
        t.trunkId = taskId
        t.accepted[taskId] = {
            taskId = taskId, cityId = cityId, gotMonth = now,
            status = ST_INPROCESS, kind = "trunk",
        }
    else
        -- 支线：单槽位（与 TaskWnd.luac:459 的按钮置灰逻辑一致）
        if t.branchId > 0 and t.accepted[t.branchId] then
            respondAccept(ctx, E_INELIG, "已有进行中的任务")
            return nil
        end
        if not M.taskInCity(cityId, taskId) then
            respondAccept(ctx, E_INELIG, "任务不在该城市")
            return nil
        end
        local earnest = tonumber(row.earnestMoney) or 0
        if earnest > 0 and silverOf(store) < earnest then
            respondAccept(ctx, E_SILVER, "银币不足")
            return nil
        end
        t.accepted[taskId] = {
            taskId = taskId, cityId = cityId, gotMonth = now,
            status = ST_INPROCESS, kind = "branch",
        }
        t.branchId = taskId
    end

    respondAccept(ctx, OK, "")
    respondSync(ctx, store)
    if ctx.store_dirty then ctx.store_dirty() end
    print(string.format("[TASKDBG] accept task=%s city=%s story=%s gotMonth=%s",
        tostring(taskId), tostring(cityId), tostring(isStory), tostring(now)))
    return nil
end

-- eAbortTaskCS(1006) → AbortTaskSC(+SyncTaskDetailSC)
function M.abortTaskReq(ctx, req)
    local store = ctx and ctx.store
    local t = store and M.ensure(store)
    if not t then
        respondAbort(ctx, E_INVALID, "存档无效")
        return nil
    end
    local taskId = req and tonumber(req.taskId) or 0
    if taskId <= 0 then
        respondAbort(ctx, E_INVALID, "任务ID无效")
        return nil
    end
    local acc = t.accepted[taskId]
    if not acc then
        respondAbort(ctx, E_OPWRONG, "未接取该任务")
        return nil
    end
    if acc.kind == "trunk" or t.trunkId == taskId then
        respondAbort(ctx, E_OPWRONG, "主线任务不可放弃")
        return nil
    end
    t.accepted[taskId] = nil
    if t.branchId == taskId then t.branchId = 0 end
    respondAbort(ctx, OK, "")
    respondSync(ctx, store)
    if ctx.store_dirty then ctx.store_dirty() end
    print(string.format("[TASKDBG] abort task=%s", tostring(taskId)))
    return nil
end

-- eGetTaskMedalCS(1008) → GetTaskMedalSC(1009)
function M.getTaskMedalReq(ctx, req)
    local t = M.ensure(ctx and ctx.store)
    local left = t and t.medals and tonumber(t.medals.leftCount) or 0
    local sc = pbwrap.new("TaskMsg_pb", "GetTaskMedalSC")
    sc.count = 0
    sc.leftCount = left
    ctx.respond(C.cmd.TASK, T.eGetTaskMedalSC, sc)
    return nil
end

-- eSetTaskUseMedalCS(1010)：客户端无对应 SC handler，只存状态供发奖倍率用
function M.setTaskUseMedalReq(ctx, req)
    local t = M.ensure(ctx and ctx.store)
    if t then
        t.useMedal = tonumber(req and req.useMedal) or 0
        if ctx.store_dirty then ctx.store_dirty() end
    end
    return nil
end

-- eRefreshTaskCS(1011) → RefreshTaskSC(1012) + 列表/详情刷新
function M.refreshTaskReq(ctx, req)
    local store = ctx and ctx.store
    local t = store and M.ensure(store)
    if not t then
        respondRefresh(ctx, 0)
        return nil
    end
    t.crystalRefreshCount = (tonumber(t.crystalRefreshCount) or 0) + 1
    respondRefresh(ctx, t.crystalRefreshCount)

    local cityId = tonumber(req and req.cityId) or tonumber(store.city) or 0
    if cityId <= 0 then
        local okW, world = pcall(require, "logic.world")
        cityId = (okW and type(world) == "table" and world.START_CITY) or 100
    end
    ctx.respond(C.cmd.TASK, T.eListAvailableTaskSC, M.buildListAvailableTaskSC(store, cityId))
    respondSync(ctx, store)
    if ctx.store_dirty then ctx.store_dirty() end
    return nil
end

--------------------------------------------------------------------------------
-- 登录补发帧（供 Lead 在 login.flushPendingGroups 末尾 append；结构同 flushPendingGroups
-- 的 {cmdID, subID, msg}）：让客户端进游戏后立即拿到主线/支线槽位，否则不打开任务栏
-- 直接进城堡时 TaskPart.trunkTask_ 为 nil，isEndTask2() 恒 false（点金工坊仍显示锁）
--------------------------------------------------------------------------------
function M.loginFrames(store)
    local out = {}
    out[#out + 1] = {
        cmdID = C.cmd.TASK,
        subID = T.eSyncTaskDetailSC,
        msg = M.buildSyncTaskDetailSC(store),
    }
    return out
end

--------------------------------------------------------------------------------
-- 路由表（由 logic/init.lua 自动合并；eListAvailableTaskCS 与 init.lua 现有
-- world 路由重复会被跳过 —— Lead 迁移时把 init.lua:238-240 的 handler 换成
-- task.listAvailableTaskReq 或删除旧条目即可）
-- 本模块枚举去 e 后与消息类名完全一致，无需 CLASS_OVERRIDE。
--------------------------------------------------------------------------------
M.ROUTES = {
    { C.cmd.TASK, T.eAcceptTaskCS,        M.acceptTaskReq,      "接取任务 -> AcceptTaskSC + SyncTaskDetailSC" },
    { C.cmd.TASK, T.eAbortTaskCS,         M.abortTaskReq,       "放弃任务 -> AbortTaskSC + SyncTaskDetailSC" },
    { C.cmd.TASK, T.eListAvailableTaskCS, M.listAvailableTaskReq, "城市可接任务 -> ListAvailableTaskSC + SyncTaskDetailSC（替换 world 路由）" },
    { C.cmd.TASK, T.eGetTaskMedalCS,      M.getTaskMedalReq,    "任务勋章 -> GetTaskMedalSC" },
    { C.cmd.TASK, T.eSetTaskUseMedalCS,   M.setTaskUseMedalReq, "设置是否用勋章（仅存档，无回包）" },
    { C.cmd.TASK, T.eRefreshTaskCS,       M.refreshTaskReq,     "水晶刷新任务 -> RefreshTaskSC + 列表/详情刷新" },
}

return M
