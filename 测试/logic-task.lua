--------------------------------------------------------------------------------
-- logic-task.lua —— 任务/主线模块验收测试（纯 LuaJIT）
--
-- 覆盖：
--   A. 协议常量 / 路由 / CLASS_OVERRIDE 需求核对
--   B. 城市可接列表 + 槽位详情（trunk/branch 双槽）
--   C. 接取 / 重复接取 / 不存在 / 跨城 / 已有任务 / 余额不足 / 放弃
--   D. 时间推进自动提交 → 发奖（银币/水晶/道具）→ SubmitTaskSC → 幂等
--   E. 战斗触发完成（task.onBattleWin + battle.lua 的 store.lastBattleTrigger）
--   F. 主线链条推进 → 699999 完成 → 点金工坊解锁字段 + PrestigePart/CastlePart 刷新
--   G. 勋章/刷新任务/无配置/非法请求安全
--
-- 运行：powershell -NoProfile -ExecutionPolicy Bypass -File 测试/logic-run.ps1 -Filter task
--------------------------------------------------------------------------------

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local pbwrap = require "logic.pbwrap"
local Logic  = require "logic.init"
local Store  = require "data.store"
local C      = require "logic.const"

Logic.install()

--------------------------------------------------------------------------------
-- 配置 stub（真机 _G.TaskConfig / MapConfig / LootConfig / TriggersConfig / PrestigeConfig）
--------------------------------------------------------------------------------
local taskRows = {
    -- 主线第 1 步（isStoryLine=1；故事行 taskType 全 0、无 lootGroup）
    [101001] = { taskID = 101001, isStoryLine = 1, groupID = 0, taskType = 0, stars = 0,
                 time = 0, needPrestige = 0, needPrestigeType = 0, pro = 0,
                 triggersID = 0, mapPoint = 101, lootTarget = 0, lootGroup = 0, earnestMoney = 0 },
    -- 主线第 2 步
    [102001] = { taskID = 102001, isStoryLine = 1, groupID = 0, taskType = 0, stars = 0,
                 time = 0, needPrestige = 0, needPrestigeType = 0, pro = 0,
                 triggersID = 0, mapPoint = 102, lootTarget = 0, lootGroup = 0, earnestMoney = 0 },
    -- 主线哨兵行（ConstConfig.endStory1 = 699999）
    [699999] = { taskID = 699999, isStoryLine = 1, groupID = 0, taskType = 0, stars = 0,
                 time = 0, needPrestige = 0, needPrestigeType = 0, pro = 0,
                 triggersID = 0, mapPoint = 0, lootTarget = 0, lootGroup = 0, earnestMoney = 0 },
    -- 支线（城市 100 所属国家 1，mapPoint=191）
    [11111] = { taskID = 11111, isStoryLine = 0, groupID = 100, taskType = 2, stars = 3,
                time = 9, needPrestige = 0, needPrestigeType = 1, pro = 0,
                triggersID = 1111110, mapPoint = 191, lootTarget = 0, lootGroup = 1111100,
                earnestMoney = 0, isUrgent = 0 },
    [11112] = { taskID = 11112, isStoryLine = 0, groupID = 100, taskType = 1, stars = 1,
                time = 9, needPrestige = 0, needPrestigeType = 1, pro = 0,
                triggersID = 0, mapPoint = 191, lootTarget = 0, lootGroup = 0,
                earnestMoney = 0, isUrgent = 0 },
    -- 需要保证金的支线（测试银币不足）
    [33333] = { taskID = 33333, isStoryLine = 0, groupID = 100, taskType = 1, stars = 1,
                time = 9, needPrestige = 0, needPrestigeType = 1, pro = 0,
                triggersID = 0, mapPoint = 191, lootTarget = 0, lootGroup = 0,
                earnestMoney = 1000, isUrgent = 0 },
    -- 另一国家（country 2）的支线
    [22222] = { taskID = 22222, isStoryLine = 0, groupID = 200, taskType = 3, stars = 2,
                time = 9, needPrestige = 0, needPrestigeType = 2, pro = 0,
                triggersID = 0, mapPoint = 999, lootTarget = 0, lootGroup = 0,
                earnestMoney = 0, isUrgent = 0 },
}

_G.TaskConfig = {
    getAll = function() return taskRows end,
    get = function(_, id) return taskRows[id] end,
}

local mapRows = {
    { id = 1, point = 100, type = 0, country = 1, view = "map_chengzhen_lv1" },
    { id = 1, point = 191, type = 1, country = 1, view = "map_field" },
    { id = 1, point = 101, type = 1, country = 1, view = "map_field" },
    { id = 1, point = 102, type = 1, country = 1, view = "map_field" },
    { id = 1, point = 999, type = 0, country = 2, view = "map_chengzhen_lv1" },
}
local mapByPoint = {}
for _, r in ipairs(mapRows) do mapByPoint[r.point] = r end
_G.MapConfig = {
    maps = { [1] = mapRows },
    getAll = function() return mapByPoint end,
    get = function(_, id) return mapByPoint[id] end,
}

local lootRows = {
    [1111100] = {
        rewards = {
            { type = 2, num = 300, id = 0 },      -- 银币
            { type = 3, num = 5,   id = 0 },      -- 水晶
            { type = 4, num = 2,   id = 1500100 },-- 道具（装备 id）
        },
    },
}
_G.LootConfig = {
    get = function(_, id) return lootRows[id] end,
}

_G.TriggersConfig = {
    get = function(_, id)
        if id == 1111110 then return { id = 1111110, type = 1, param1 = 191 } end
        if id == 101001 then return { id = 101001, type = 1, param1 = 101, is_mainline = 1 } end
        if id == 102001 then return { id = 102001, type = 1, param1 = 102, is_mainline = 1 } end
        return nil
    end,
}
_G.PrestigeConfig = {
    get = function(_, id) return { id = id, lv2 = 3200 } end,
}

--------------------------------------------------------------------------------
-- 辅助
--------------------------------------------------------------------------------
local MODS = {
    [C.cmd.TASK] = { mod = "TaskMsg_pb", rev = {
        [C.pb.Task.eAcceptTaskSC]      = "AcceptTaskSC",
        [C.pb.Task.eAbortTaskSC]       = "AbortTaskSC",
        [C.pb.Task.eSubmitTaskSC]      = "SubmitTaskSC",
        [C.pb.Task.eSyncTaskDetailSC]  = "SyncTaskDetailSC",
        [C.pb.Task.eListAvailableTaskSC] = "ListAvailableTaskSC",
        [C.pb.Task.eGetTaskMedalSC]    = "GetTaskMedalSC",
        [C.pb.Task.eRefreshTaskSC]     = "RefreshTaskSC",
    } },
    [C.cmd.THING] = { mod = "ThingMsg_pb", rev = {
        [C.pb.Thing.eBrushPropsSC]    = "ThingBrushPropsMsgSC",
        [C.pb.Thing.ePrestigeRefreshSC] = "PrestigePartSC",
        [C.pb.Thing.eCreateGoods]     = "CreateGoodsSC",
        [C.pb.Thing.ePackageAddItemSC] = "PackageAddItemSC",
    } },
    [C.cmd.CASTLE] = { mod = "CastlelMsg_pb", rev = {
        [C.pb.Castle.eCastleRefreshSC] = "CastlePartSC",
    } },
}

local function newStore()
    -- Store.new 不存在；Store.newGame() 返回全新初档（不落盘）
    local s = Store.newGame()
    s.user = s.user or {}
    s.user.worldTime = 25
    s.user.silver = 50000
    s.user.crystal = 500
    s.user.uid = s.user.uid or 0
    s.user.props = s.user.props or {}
    s.point = 100
    s.city = 100
    return s
end

local dirtyCount = 0
local function optsFor(store)
    return { store = store, store_dirty = function() dirtyCount = dirtyCount + 1 end }
end

-- 通过路由发请求（验证 init 合并 + parseRequest + respond）
local function send(store, subID, reqMsg)
    local raw = reqMsg and reqMsg:SerializePartialToString() or ""
    local frames = Logic.handleFrame("game", C.cmd.TASK, subID, raw, optsFor(store))
    local out = {}
    for i, f in ipairs(frames or {}) do
        local item = { cmdID = f.cmdID, subID = f.subID }
        local info = MODS[f.cmdID]
        if info and info.rev[f.subID] then
            item.msgName = info.rev[f.subID]
            item.msg = pbwrap.decode(info.mod, item.msgName, f.data)
        end
        out[i] = item
    end
    return out
end

-- 直接调用 handler（用于 list/tick/advance 等非路由或内部函数）
local function makeCtx(store)
    local frames = {}
    local ctx = {
        role = "game",
        store = store,
        respond = function(cmdID, subID, msg)
            frames[#frames + 1] = { cmdID = cmdID, subID = subID, msg = msg }
        end,
        store_dirty = function() dirtyCount = dirtyCount + 1 end,
    }
    return ctx, frames
end

local function nameFrames(frames)
    local out = {}
    for i, f in ipairs(frames) do
        local item = { cmdID = f.cmdID, subID = f.subID, msg = f.msg }
        local info = MODS[f.cmdID]
        if info and info.rev[f.subID] then
            item.msgName = info.rev[f.subID]
        end
        out[i] = item
    end
    return out
end

local function findFrame(frames, msgName)
    for _, f in ipairs(frames) do
        if f.msgName == msgName then return f end
    end
    return nil
end

local function findLastFrame(frames, msgName)
    local hit = nil
    for _, f in ipairs(frames) do
        if f.msgName == msgName then hit = f end
    end
    return hit
end

local function countFrames(frames, msgName)
    local n = 0
    for _, f in ipairs(frames) do
        if f.msgName == msgName then n = n + 1 end
    end
    return n
end

local task = require "logic.task"

--------------------------------------------------------------------------------
env.section("A. 协议常量 / 路由 / 命名约定")
--------------------------------------------------------------------------------
env.eq(C.cmd.TASK, 3005, "eTaskMsg = 3005")
env.eq(C.pb.Task.eAcceptTaskCS, 1000, "eAcceptTaskCS=1000")
env.eq(C.pb.Task.eAcceptTaskSC, 1001, "eAcceptTaskSC=1001")
env.eq(C.pb.Task.eSubmitTaskSC, 1002, "eSubmitTaskSC=1002")
env.eq(C.pb.Task.eSyncTaskDetailSC, 1003, "eSyncTaskDetailSC=1003")
env.eq(C.pb.Task.eListAvailableTaskCS, 1004, "eListAvailableTaskCS=1004")
env.eq(C.pb.Task.eListAvailableTaskSC, 1005, "eListAvailableTaskSC=1005")
env.eq(C.pb.Task.eAbortTaskCS, 1006, "eAbortTaskCS=1006")
env.eq(C.pb.Task.eAbortTaskSC, 1007, "eAbortTaskSC=1007")
env.eq(C.pb.Task.eInProcess, 3, "eInProcess=3")
env.eq(C.pb.Task.eHasBeenDone, 4, "eHasBeenDone=4")
env.eq(C.pb.Task.eTrunk, 1, "eTrunk=1")
env.eq(C.pb.Task.eBranch, 2, "eBranch=2")

-- 协议事实：没有任何 SubmitTaskCS 消息类 / 枚举
env.eq(C.pb.Task.SubmitTaskCS, nil, "TaskMsg_pb 不存在 SubmitTaskCS（提交只能服务端推 SubmitTaskSC）")
env.eq(C.pb.Task.eSubmitTaskCS, nil, "TaskMsg_pb 不存在 eSubmitTaskCS（GameController.luac:813 是死代码）")
env.ok(C.pb.Task.SubmitTaskSC ~= nil, "SubmitTaskSC 消息类存在（服务端推送）")

-- 模块路由齐全 + 反向映射无需 CLASS_OVERRIDE
local routeSeen = {}
for _, r in ipairs(task.ROUTES or {}) do
    if r[1] == C.cmd.TASK then routeSeen[r[2]] = true end
end
env.ok(routeSeen[C.pb.Task.eAcceptTaskCS], "M.ROUTES 含 AcceptTaskCS")
env.ok(routeSeen[C.pb.Task.eAbortTaskCS], "M.ROUTES 含 AbortTaskCS")
env.ok(routeSeen[C.pb.Task.eListAvailableTaskCS], "M.ROUTES 含 ListAvailableTaskCS（待 Lead 改指）")
env.ok(routeSeen[C.pb.Task.eGetTaskMedalCS], "M.ROUTES 含 GetTaskMedalCS")
env.ok(routeSeen[C.pb.Task.eSetTaskUseMedalCS], "M.ROUTES 含 SetTaskUseMedalCS")
env.ok(routeSeen[C.pb.Task.eRefreshTaskCS], "M.ROUTES 含 RefreshTaskCS")
env.eq(Logic.requestClassName(C.cmd.TASK, C.pb.Task.eAcceptTaskCS), "AcceptTaskCS",
    "init 反向映射 eAcceptTaskCS -> AcceptTaskCS（无需 CLASS_OVERRIDE）")
env.eq(Logic.requestClassName(C.cmd.TASK, C.pb.Task.eAbortTaskCS), "AbortTaskCS", "AbortTaskCS 反查")
env.eq(Logic.requestClassName(C.cmd.TASK, C.pb.Task.eRefreshTaskCS), "RefreshTaskCS", "RefreshTaskCS 反查")

--------------------------------------------------------------------------------
env.section("B. 城市可接列表 + 槽位详情")
--------------------------------------------------------------------------------
local store = newStore()
local ctx, frames = makeCtx(store)
task.listAvailableTaskReq(ctx, { cityId = 100 })
local nf = nameFrames(frames)
local listSC = findFrame(nf, "ListAvailableTaskSC")
env.ok(listSC ~= nil, "listAvailableTaskReq 回 ListAvailableTaskSC")
env.eq(listSC.msg.errCode, C.pb.Err.eErrOK, "ListAvailableTaskSC.errCode = eErrOK")
env.eq(listSC.msg.cityId, 100, "ListAvailableTaskSC.cityId 回显")
local ids = {}
for _, id in ipairs(listSC.msg.taskIds) do ids[id] = true end
env.ok(ids[11111] and ids[11112] and ids[33333], "本城任务进入可接列表")
env.ok(not ids[22222], "异国任务 22222 不进本城列表")
env.ok(not ids[101001], "主线（isStoryLine=1）不进城市任务栏")
env.ok(not ids[699999], "主线哨兵行不进列表")

local syncSC = findFrame(nf, "SyncTaskDetailSC")
env.ok(syncSC ~= nil, "listAvailableTaskReq 回 SyncTaskDetailSC")
env.eq(#syncSC.msg.tasks, 2, "SyncTaskDetailSC 固定两条槽位（TaskPart 只读 data[1]/data[2]）")
env.eq(syncSC.msg.tasks[1].taskId, 101001, "主线槽 tasks[1] 自动接管首条主线 101001")
env.eq(syncSC.msg.tasks[1].status, C.pb.Task.eInProcess, "主线槽 status = eInProcess")
env.eq(syncSC.msg.tasks[1].type, C.pb.Task.eTrunk, "主线槽 type = eTrunk")
env.eq(syncSC.msg.tasks[2].taskId, 0, "空支线槽用 taskId=0 占位（避免 TaskPart:refresh nil 崩）")
env.eq(store.task.trunkId, 101001, "store.task.trunkId = 101001")
env.ok(store.task.accepted[101001] ~= nil, "首条主线已自动接取到存档")
env.eq(store.task.accepted[101001].gotMonth, 25, "主线 gotMonth = worldTime(25)")

--------------------------------------------------------------------------------
env.section("C. 接取 / 错误分支 / 放弃")
--------------------------------------------------------------------------------
local req = C.pb.Task.AcceptTaskCS()
req.taskId = 11111
req.cityId = 100
dirtyCount = 0
local fr = send(store, C.pb.Task.eAcceptTaskCS, req)
local accSC = findFrame(fr, "AcceptTaskSC")
env.ok(accSC ~= nil, "AcceptTaskCS 经路由得到 AcceptTaskSC")
env.eq(accSC.msg.errCode, C.pb.Err.eErrOK, "接取 11111 成功 errOK")
env.eq(store.task.branchId, 11111, "branchId = 11111")
env.eq(store.task.accepted[11111].gotMonth, 25, "接取写 gotMonth=worldTime")
env.eq(store.task.accepted[11111].status, C.pb.Task.eInProcess, "status=eInProcess")
local sync2 = findFrame(fr, "SyncTaskDetailSC")
env.ok(sync2 ~= nil, "接取成功同批推 SyncTaskDetailSC")
env.eq(sync2.msg.tasks[2].taskId, 11111, "支线槽 tasks[2]=11111")
env.eq(sync2.msg.tasks[2].status, C.pb.Task.eInProcess, "支线槽 status=eInProcess")
env.eq(sync2.msg.tasks[2].cityId, 100, "支线槽 cityId=100")
env.ok(dirtyCount >= 1, "改存档后调用 store_dirty")

-- 重复接取
local dup = send(store, C.pb.Task.eAcceptTaskCS, req)
env.ok(findFrame(dup, "AcceptTaskSC").msg.errCode ~= C.pb.Err.eErrOK, "重复接取回错误码")

-- 不存在的任务
local reqBad = C.pb.Task.AcceptTaskCS()
reqBad.taskId = 99999
reqBad.cityId = 100
local bad = send(store, C.pb.Task.eAcceptTaskCS, reqBad)
env.eq(findFrame(bad, "AcceptTaskSC").msg.errCode, C.pb.Err.eErrNullObject, "接不存在任务 -> eErrNullObject")

-- 跨城任务
local reqFar = C.pb.Task.AcceptTaskCS()
reqFar.taskId = 22222
reqFar.cityId = 100
local far = send(store, C.pb.Task.eAcceptTaskCS, reqFar)
env.ok(findFrame(far, "AcceptTaskSC").msg.errCode ~= C.pb.Err.eErrOK, "跨城任务被拒")

-- 已有进行中的支线（11112 应被拒）
local req2 = C.pb.Task.AcceptTaskCS()
req2.taskId = 11112
req2.cityId = 100
local busy = send(store, C.pb.Task.eAcceptTaskCS, req2)
env.ok(findFrame(busy, "AcceptTaskSC").msg.errCode ~= C.pb.Err.eErrOK, "已有支线时再接被拒（单槽）")

-- 放弃未接任务
local abBad = C.pb.Task.AbortTaskCS()
abBad.taskId = 11112
abBad.cityId = 100
local ab1 = send(store, C.pb.Task.eAbortTaskCS, abBad)
env.eq(findFrame(ab1, "AbortTaskSC").msg.errCode, C.pb.Err.eOperationWrong, "放弃未接任务 -> eOperationWrong")

-- 放弃已接任务
local ab = C.pb.Task.AbortTaskCS()
ab.taskId = 11111
ab.cityId = 100
local ab2 = send(store, C.pb.Task.eAbortTaskCS, ab)
env.eq(findFrame(ab2, "AbortTaskSC").msg.errCode, C.pb.Err.eErrOK, "放弃 11111 成功")
env.eq(store.task.branchId, 0, "放弃后 branchId 清 0")
env.ok(store.task.accepted[11111] == nil, "放弃后 accepted 清除")
local abSync = findFrame(ab2, "SyncTaskDetailSC")
env.eq(abSync and abSync.msg.tasks[2].taskId, 0, "放弃后支线槽回占位 0")

-- 银币不足（33333 earnestMoney=1000）
local savedSilver = store.user.silver
store.user.silver = 0
store.user.props[C.prop.USER_PROP_SILVER] = 0
local reqEarn = C.pb.Task.AcceptTaskCS()
reqEarn.taskId = 33333
reqEarn.cityId = 100
local earn = send(store, C.pb.Task.eAcceptTaskCS, reqEarn)
env.eq(findFrame(earn, "AcceptTaskSC").msg.errCode, C.pb.Err.eErrNotEnoughSilver, "保证金不足 -> eErrNotEnoughSilver")
store.user.silver = savedSilver
store.user.props[C.prop.USER_PROP_SILVER] = savedSilver

-- req=nil 不崩（直接调 handler）
local ctxNil, frNil = makeCtx(store)
local okNil = pcall(task.acceptTaskReq, ctxNil, nil)
env.ok(okNil, "acceptTaskReq(ctx,nil) 不抛错")
env.ok(findFrame(nameFrames(frNil), "AcceptTaskSC").msg.errCode ~= C.pb.Err.eErrOK, "req=nil 回错误码")

--------------------------------------------------------------------------------
env.section("D. 时间推进提交 → 发奖 → 幂等")
--------------------------------------------------------------------------------
-- 重新接 11111
local re = send(store, C.pb.Task.eAcceptTaskCS, req)
env.eq(findFrame(re, "AcceptTaskSC").msg.errCode, C.pb.Err.eErrOK, "重新接取 11111 成功")
env.eq(store.user.silver, 50000, "接取前 silver=50000")

local ctx2, fr2 = makeCtx(store)
local ticked0 = task.tick(ctx2)   -- 同月未到期/未到达/未触发 → 不完成
env.eq(ticked0, 0, "worldTime 未推进时 tick 不提交")
env.eq(store.task.branchId, 11111, "任务仍在进行中")

store.user.worldTime = 26          -- 模拟 world.advanceTime(store, 1)
local ctx3, fr3 = makeCtx(store)
dirtyCount = 0
local ticked1 = task.tick(ctx3)
local f3 = nameFrames(fr3)
env.ok(ticked1 >= 1, "worldTime +1 后 tick 提交任务")
local submitSC = findFrame(f3, "SubmitTaskSC")
env.ok(submitSC ~= nil, "推送 SubmitTaskSC")
env.eq(submitSC.msg.taskId, 11111, "SubmitTaskSC.taskId=11111")
env.eq(submitSC.msg.errCode, C.pb.Err.eErrOK, "SubmitTaskSC.errCode=eErrOK")
env.eq(submitSC.msg.isUsedMedal, 0, "isUsedMedal=0")

local brush = findFrame(f3, "ThingBrushPropsMsgSC")
env.ok(brush ~= nil, "发奖推 ThingBrushPropsMsgSC")
local brushMap = {}
for i, pid in ipairs(brush.msg.propID) do brushMap[pid] = brush.msg.intValue[i] end
env.eq(brushMap[C.prop.USER_PROP_SILVER], 50300, "银币 50000+300=50300")
env.eq(brushMap[C.prop.USER_PROP_CRYSTAL], 505, "水晶 500+5=505")
env.eq(store.user.silver, 50300, "存档 silver=50300")
env.eq(store.user.crystal, 505, "存档 crystal=505")

local goodsSC = findFrame(f3, "CreateGoodsSC")
env.ok(goodsSC ~= nil, "道具奖励推 CreateGoodsSC")
env.eq(goodsSC.msg.goodsId, 1500100, "CreateGoodsSC.goodsId=1500100")
env.eq(goodsSC.msg.num, 2, "CreateGoodsSC.num=2")
local addSC = findFrame(f3, "PackageAddItemSC")
env.ok(addSC ~= nil and #addSC.msg.items == 1, "PackageAddItemSC items=1")
local goodsCount = 0
local savedGoods
for _, th in pairs(store.things or {}) do
    if th.kind == "goods" and th.goodsId == 1500100 then
        goodsCount = goodsCount + 1
        savedGoods = th
    end
end
env.eq(goodsCount, 1, "store.things 入档 1 件道具")
env.eq(savedGoods and savedGoods.count, 2, "道具数量=2")
env.eq(store.task.finished[11111], true, "finished[11111]=true")
env.eq(store.task.branchId, 0, "支线槽清空")
env.ok(store.task.accepted[11111] == nil, "accepted 清除")
local sync3 = findLastFrame(f3, "SyncTaskDetailSC")
env.eq(sync3 and sync3.msg.tasks[2].taskId, 0, "提交后 SyncTaskDetailSC 支线槽=0")
env.ok(dirtyCount >= 1, "提交后 store_dirty")

-- 幂等：再 tick / 再 completeTask 都不再发奖
local ctx4, fr4 = makeCtx(store)
task.tick(ctx4)
env.eq(#fr4, 0, "重复 tick 不产生新帧")
local okDup = task.completeTask(ctx4, 11111)
env.eq(okDup, false, "重复 completeTask 返回 false")
env.eq(store.user.silver, 50300, "重复提交不重复发银币")
env.eq(store.user.crystal, 505, "重复提交不重复发水晶")

-- 已完成任务不可再接、不再出现在可接列表
local reDone = send(store, C.pb.Task.eAcceptTaskCS, req)
env.ok(findFrame(reDone, "AcceptTaskSC").msg.errCode ~= C.pb.Err.eErrOK, "已完成任务不可再接")
local ctx5, fr5 = makeCtx(store)
task.listAvailableTaskReq(ctx5, { cityId = 100 })
local list5 = findFrame(nameFrames(fr5), "ListAvailableTaskSC")
local has11111 = false
for _, id in ipairs(list5.msg.taskIds) do if id == 11111 then has11111 = true end end
env.ok(not has11111, "已完成任务不再出现在列表")

-- 默认奖励（11112 lootGroup=0 → 保守发 200 银币）
local reqD = C.pb.Task.AcceptTaskCS()
reqD.taskId = 11112
reqD.cityId = 100
env.eq(findFrame(send(store, C.pb.Task.eAcceptTaskCS, reqD), "AcceptTaskSC").msg.errCode,
    C.pb.Err.eErrOK, "接取 11112 成功")
local silverBefore = store.user.silver
local ctx6, fr6 = makeCtx(store)
local okDef = task.completeTask(ctx6, 11112)
env.eq(okDef, true, "显式 completeTask(11112) 成功")
local f6 = nameFrames(fr6)
env.eq(store.user.silver, silverBefore + task.DEFAULT_REWARD_SILVER, "无 LootConfig 保底发 200 银币")
env.eq(findFrame(f6, "SubmitTaskSC") and findFrame(f6, "SubmitTaskSC").msg.taskId, 11112, "默认奖励也推 SubmitTaskSC")
env.eq(countFrames(f6, "CreateGoodsSC"), 0, "默认奖励不造道具")

--------------------------------------------------------------------------------
env.section("E. 战斗触发完成（onBattleWin / store.lastBattleTrigger）")
--------------------------------------------------------------------------------
local store2 = newStore()
local ctxB = makeCtx(store2)
local frB = send(store2, C.pb.Task.eAcceptTaskCS, req)
env.eq(findFrame(frB, "AcceptTaskSC").msg.errCode, C.pb.Err.eErrOK, "store2 接取 11111")
task.onBattleWin(store2, 1111110)
local ctxB2, frB2 = makeCtx(store2)
task.tick(ctxB2)
local fB = nameFrames(frB2)
env.ok(findFrame(fB, "SubmitTaskSC") ~= nil, "触发匹配（triggersID=1111110）后 tick 提交")
env.eq(store2.task.finished[11111], true, "store2 finished[11111]=true")
env.eq(store2.task.lastTrigger, 0, "触发标记已消耗")

-- 兼容 battle.lua 落盘的 store.lastBattleTrigger（无需改 battle.lua）
local store2b = newStore()
send(store2b, C.pb.Task.eAcceptTaskCS, req)
store2b.lastBattleTrigger = 1111110
local ctxB3, frB3 = makeCtx(store2b)
task.tick(ctxB3)
env.ok(findFrame(nameFrames(frB3), "SubmitTaskSC") ~= nil, "tick 自动吸收 store.lastBattleTrigger")
env.eq(store2b.task.finished[11111], true, "store2b 任务完成")

--------------------------------------------------------------------------------
env.section("F. 主线推进 → 699999 → 点金工坊解锁")
--------------------------------------------------------------------------------
local store3 = newStore()
local ctxM1, frM1 = makeCtx(store3)
local n1 = task.tick(ctxM1)
local fm1 = nameFrames(frM1)
env.ok(n1 >= 1, "首次 tick 自动启动主线 101001")
env.eq(store3.task.trunkId, 101001, "trunkId=101001")
local sm1 = findFrame(fm1, "SyncTaskDetailSC")
env.eq(sm1 and sm1.msg.tasks[1].taskId, 101001, "Sync 主线槽=101001")
env.eq(sm1 and sm1.msg.tasks[1].status, C.pb.Task.eInProcess, "主线状态 eInProcess")

-- 同月不推进
local ctxM2, frM2 = makeCtx(store3)
env.eq(task.tick(ctxM2), 0, "同月 tick 不推进主线")
env.eq(store3.task.trunkId, 101001, "主线仍停在 101001")

-- 主线不可放弃
local abML = C.pb.Task.AbortTaskCS()
abML.taskId = 101001
local abMLRes = send(store3, C.pb.Task.eAbortTaskCS, abML)
env.eq(findFrame(abMLRes, "AbortTaskSC").msg.errCode, C.pb.Err.eOperationWrong, "主线不可放弃")

-- 跳到前置任务 102001 应被拒
local reqSkip = C.pb.Task.AcceptTaskCS()
reqSkip.taskId = 102001
reqSkip.cityId = 100
local skipRes = send(store3, C.pb.Task.eAcceptTaskCS, reqSkip)
env.ok(findFrame(skipRes, "AcceptTaskSC").msg.errCode ~= C.pb.Err.eErrOK, "跳过前置主线被拒")

-- 推进 1 个月 → 101001 完成、切到 102001
store3.user.worldTime = 26
local ctxM3, frM3 = makeCtx(store3)
task.tick(ctxM3)
env.eq(store3.task.finished[101001], true, "101001 完成")
env.eq(store3.task.trunkId, 102001, "主线推进到 102001")
env.ok(store3.task.accepted[102001] ~= nil, "102001 自动接取")
local fm3 = nameFrames(frM3)
env.eq(findFrame(fm3, "SyncTaskDetailSC") and findFrame(fm3, "SyncTaskDetailSC").msg.tasks[1].taskId,
    102001, "Sync 主线槽=102001")

-- 战斗触发完成主线（104? 这里 102001 mapPoint=102；模拟到达/触发）
store3.point = 102
local ctxM4, frM4 = makeCtx(store3)
task.tick(ctxM4)
env.eq(store3.task.mainline.done, true, "到达目标点后 102001 完成，主线 done")
env.eq(store3.task.trunkId, 699999, "trunkId=699999（满足 isEndTask2）")
env.eq(store3.task.finished[699999], true, "finished[699999]=true")
env.eq(store3.task.unlocked.buildings[13], true, "解锁点金工坊（building 13）")
env.eq(store3.task.unlocked.mainlineDone, true, "unlocked.mainlineDone=true")
env.eq(store3.task.prestige[21], 3200, "声望 21 提升到 lv2 门槛 3200")

local fm4 = nameFrames(frM4)
local syncDone = findFrame(fm4, "SyncTaskDetailSC")
env.eq(syncDone and syncDone.msg.tasks[1].taskId, 699999, "完成 Sync 主线槽=699999")
env.eq(syncDone and syncDone.msg.tasks[1].status, C.pb.Task.eHasBeenDone, "主线槽 status=eHasBeenDone")
local prest = findFrame(fm4, "PrestigePartSC")
env.ok(prest ~= nil, "推 PrestigePartSC 刷新")
local p21 = nil
if prest then
    for _, kv in ipairs(prest.msg.prestiges) do
        if kv.key == 21 then p21 = kv.value end
    end
end
env.eq(p21, 3200, "PrestigePartSC 中 id=21 的 value=3200（≥ lv2 → 2 级）")
env.ok(findFrame(fm4, "CastlePartSC") ~= nil, "推 CastlePartSC 刷新城堡界面")

-- 重登用 buildPrestigePartSC 也带出覆盖值
local pm = task.buildPrestigePartSC(store3)
local p21b = nil
for _, kv in ipairs(pm.prestiges) do if kv.key == 21 then p21b = kv.value end end
env.eq(p21b, 3200, "task.buildPrestigePartSC 重登仍保留 prestige[21]=3200")

-- 登录补发帧：SyncTaskDetailSC 带主线槽 699999
local loginFrames = task.loginFrames(store3)
env.eq(#loginFrames, 1, "loginFrames 返回 1 帧")
env.eq(loginFrames[1].cmdID, C.cmd.TASK, "loginFrames cmd=eTaskMsg")
env.eq(loginFrames[1].subID, C.pb.Task.eSyncTaskDetailSC, "loginFrames sub=eSyncTaskDetailSC")
env.eq(#loginFrames[1].msg.tasks, 2, "loginFrames Sync 两条槽位")
env.eq(loginFrames[1].msg.tasks[1].taskId, 699999, "loginFrames 主线槽=699999")
env.eq(loginFrames[1].msg.tasks[1].status, C.pb.Task.eHasBeenDone, "loginFrames 主线槽 status=done")

-- 已完成主线后 advanceMainline 不再推进
local stopCount = task.advanceMainline(store3, 5)
env.eq(stopCount, 0, "主线完成后 advanceMainline 返回 0")

-- 校验后续主线接线：accept 当前主线（fresh store4）
local store4 = newStore()
local ctxM5, _ = makeCtx(store4)
task.tick(ctxM5)  -- 启动 101001
local reqSkip2 = C.pb.Task.AcceptTaskCS()
reqSkip2.taskId = 102001
local skip2 = send(store4, C.pb.Task.eAcceptTaskCS, reqSkip2)
env.ok(findFrame(skip2, "AcceptTaskSC").msg.errCode ~= C.pb.Err.eErrOK, "未到当前主线不可接 102001")
local reqML = C.pb.Task.AcceptTaskCS()
reqML.taskId = 101001
local dupML = send(store4, C.pb.Task.eAcceptTaskCS, reqML)
env.ok(findFrame(dupML, "AcceptTaskSC").msg.errCode ~= C.pb.Err.eErrOK, "已自动接取的主线不可重复接")

--------------------------------------------------------------------------------
env.section("G. 勋章 / 刷新 / 无配置 / 非法请求")
--------------------------------------------------------------------------------
local store5 = newStore()
local medalReq = C.pb.Task.GetTaskMedalCS()
medalReq.userId = 1
local frMedal = send(store5, C.pb.Task.eGetTaskMedalCS, medalReq)
local medalSC = findFrame(frMedal, "GetTaskMedalSC")
env.ok(medalSC ~= nil, "GetTaskMedalCS -> GetTaskMedalSC")
env.eq(medalSC.msg.count, 0, "GetTaskMedalSC.count=0")
env.eq(medalSC.msg.leftCount, 0, "GetTaskMedalSC.leftCount=0")

local useMedal = C.pb.Task.SetTaskUseMedalCS()
useMedal.useMedal = 1
local frUM = send(store5, C.pb.Task.eSetTaskUseMedalCS, useMedal)
env.eq(#frUM, 0, "SetTaskUseMedalCS 无回包（客户端无 SC handler）")
env.eq(store5.task.useMedal, 1, "useMedal 存到存档")

local refReq = C.pb.Task.RefreshTaskCS()
refReq.cityId = 100
local frRef = send(store5, C.pb.Task.eRefreshTaskCS, refReq)
local refSC = findFrame(frRef, "RefreshTaskSC")
env.ok(refSC ~= nil, "RefreshTaskCS -> RefreshTaskSC")
env.eq(refSC.msg.crystalRefreshCount, 1, "crystalRefreshCount=1")
env.eq(store5.task.crystalRefreshCount, 1, "存档计数=1")
env.ok(findFrame(frRef, "ListAvailableTaskSC") ~= nil, "刷新后补 ListAvailableTaskSC")
env.ok(findFrame(frRef, "SyncTaskDetailSC") ~= nil, "刷新后补 SyncTaskDetailSC")

-- 无配置环境安全 no-op
_G.TaskConfig = nil
_G.MapConfig = nil
_G.LootConfig = nil
_G.TriggersConfig = nil
_G.PrestigeConfig = nil
local store6 = newStore()
local ctx6b, fr6b = makeCtx(store6)
local okNoCfg = pcall(function()
    task.ensure(store6)
    task.tick(ctx6b)
    task.listAvailableTaskReq(ctx6b, { cityId = 100 })
    task.acceptTaskReq(ctx6b, { taskId = 11111, cityId = 100 })
    task.abortTaskReq(ctx6b, { taskId = 11111 })
    task.getTaskMedalReq(ctx6b, nil)
    task.setTaskUseMedalReq(ctx6b, nil)
    task.refreshTaskReq(ctx6b, { cityId = 100 })
end)
env.ok(okNoCfg, "无 TaskConfig/MapConfig/LootConfig 时全部 handler 不抛错")
local noCfgAcc = nil
for _, f in ipairs(nameFrames(fr6b)) do
    if f.msgName == "AcceptTaskSC" then noCfgAcc = f end
end
env.eq(noCfgAcc and noCfgAcc.msg.errCode, C.pb.Err.eErrNullObject, "无配置接任务 -> eErrNullObject")

-- 恢复 stub，测 taskId<=0 / nil store
_G.TaskConfig = {
    getAll = function() return taskRows end,
    get = function(_, id) return taskRows[id] end,
}
_G.MapConfig = {
    maps = { [1] = mapRows },
    getAll = function() return mapByPoint end,
    get = function(_, id) return mapByPoint[id] end,
}
_G.LootConfig = { get = function(_, id) return lootRows[id] end }

local ctx7, fr7 = makeCtx(store6)
local okBadId = pcall(task.acceptTaskReq, ctx7, { taskId = 0, cityId = 100 })
env.ok(okBadId, "taskId=0 不抛错")
local badIdSC = nil
for _, f in ipairs(nameFrames(fr7)) do
    if f.msgName == "AcceptTaskSC" then badIdSC = f end
end
env.eq(badIdSC and badIdSC.msg.errCode, C.pb.Err.eInvalidNum, "taskId=0 -> eInvalidNum")
local okNoStore = pcall(task.tick, nil)
env.ok(okNoStore, "tick(nil) 不抛错")
env.ok(task.readyReason(store6, 11111, nil) == nil, "未接任务 readyReason=nil")
env.ok(task.completeTask(makeCtx(store6), 11111) == false, "未接任务 completeTask=false")
local okOnB = pcall(task.onBattleWin, nil, 1)
env.ok(okOnB, "onBattleWin(nil) 不抛错")

os.exit(env.finish("任务/主线：可接列表→接取→推进/触发→发奖→幂等→主线解锁→异常安全"))
