--------------------------------------------------------------------------------
-- logic-v3-integration.lua —— v3 集成验收（Lead 改的共享文件：init.lua / login.lua）
--
-- 覆盖：
--   A. init.lua 路由改指：eListAvailableTaskCS → task.listAvailableTaskReq
--   B. 登录 → 心跳：task.tick 把主线放进 trunk 槽（SyncTaskDetailSC）
--   C. 心跳第 2 拍 flushPendingGroups：补发 SyncTaskDetailSC（两槽位）
--   D. 任务栏请求：ListAvailableTaskSC + SyncTaskDetailSC 两槽位不被 6 条城市任务污染
--   E. 时间推进 → 心跳：主线推进到下一行
--   F. 声望覆盖：store.task.prestige[21]=3200 重登补发 PrestigePartSC 不丢
--
-- 跑法：powershell -NoProfile -ExecutionPolicy Bypass -File 测试/logic-run.ps1 -Filter v3
--------------------------------------------------------------------------------

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local pbwrap = require "logic.pbwrap"
local Logic  = require "logic.init"
local Store  = require "data.store"
local C      = require "logic.const"
local world  = require "logic.world"

local LoginMsg = C.pb.Login
local GameMsg  = C.pb.Game
local TaskMsg  = C.pb.Task

--------------------------------------------------------------------------------
-- 配置 stub（最小行）
--------------------------------------------------------------------------------
local taskRows = {
    [101001] = { taskID = 101001, isStoryLine = 1, groupID = 0, taskType = 0, stars = 0,
                 time = 0, needPrestige = 0, needPrestigeType = 0, pro = 0,
                 triggersID = 0, mapPoint = 101, lootTarget = 0, lootGroup = 0, earnestMoney = 0 },
    [102001] = { taskID = 102001, isStoryLine = 1, groupID = 0, taskType = 0, stars = 0,
                 time = 0, needPrestige = 0, needPrestigeType = 0, pro = 0,
                 triggersID = 0, mapPoint = 102, lootTarget = 0, lootGroup = 0, earnestMoney = 0 },
    [699999] = { taskID = 699999, isStoryLine = 1, groupID = 0, taskType = 0, stars = 0,
                 time = 0, needPrestige = 0, needPrestigeType = 0, pro = 0,
                 triggersID = 0, mapPoint = 0, lootTarget = 0, lootGroup = 0, earnestMoney = 0 },
    [11111]  = { taskID = 11111, isStoryLine = 0, groupID = 100, taskType = 2, stars = 3,
                 time = 9, needPrestige = 0, needPrestigeType = 1, pro = 0,
                 triggersID = 0, mapPoint = 191, lootTarget = 0, lootGroup = 0,
                 earnestMoney = 0, isUrgent = 0 },
}
_G.TaskConfig = {
    getAll = function() return taskRows end,
    get = function(_, id) return taskRows[id] end,
}
_G.PrestigeConfig = {
    get = function(_, id) return { id = id, lv2 = 3200 } end,
}

local MODS = {
    [C.cmd.GAME] = { mod = "GameMsg_pb", rev = {
        [GameMsg.eLoginGameRet] = "LoginGameRet",
    } },
    [C.cmd.TASK] = { mod = "TaskMsg_pb", rev = {
        [TaskMsg.eSubmitTaskSC]     = "SubmitTaskSC",
        [TaskMsg.eSyncTaskDetailSC] = "SyncTaskDetailSC",
        [TaskMsg.eListAvailableTaskSC] = "ListAvailableTaskSC",
        [TaskMsg.eAcceptTaskSC]     = "AcceptTaskSC",
    } },
    [C.cmd.THING] = { mod = "ThingMsg_pb", rev = {
        [C.pb.Thing.ePrestigePartSC] = "PrestigePartSC",
        [C.pb.Thing.eBrushPropSC]     = "ThingBrushPropMsgSC",
        [C.pb.Thing.eRestCSC]         = "UserRestCSC",
        [C.pb.Thing.eCreateActorGroupCSC] = "CreateActorGroupSC",
        [C.pb.Thing.eDeleteActorGroupCSC] = "DeleteActorGroupSC",
        [C.pb.Thing.eCreateActorSC]     = "CreateActorSC",
        [C.pb.Thing.eSkillsSC]          = "SkillsSC",
    } },
}

Logic.install()
local task = require "logic.task"

env.section("A. 路由改指：eListAvailableTaskCS → task.listAvailableTaskReq")
do
    local hit = nil
    for _, r in ipairs(Logic.ROUTES) do
        if r[1] == C.cmd.TASK and r[2] == TaskMsg.eListAvailableTaskCS then hit = r end
    end
    env.ok(hit ~= nil, "ROUTES 含 eListAvailableTaskCS 路由")
    if hit then
        env.ok(hit[3] == task.listAvailableTaskReq,
            "handler 已改指 task.listAvailableTaskReq（不再是 world.listAvailableTaskReq）")
    end
    local router = Logic.resolveRouter()
    env.ok(router.has(C.cmd.TASK, TaskMsg.eListAvailableTaskCS), "router 已注册 3005/1004")
end

--------------------------------------------------------------------------------
-- 登录沙箱
--------------------------------------------------------------------------------
local store = Store.newGame()
Store.setCurrent(store)
store.user = store.user or {}
store.user.worldTime = 25
store.user.silver = 50000
store.user.crystal = 500
store.point = 100
store.city = 100

local function send(role, cmdID, subID, reqMsg)
    local raw = reqMsg and reqMsg:SerializePartialToString() or ""
    local frames = Logic.handleFrame(role, cmdID, subID, raw, { store = store })
    local out = {}
    for i, f in ipairs(frames or {}) do
        local item = { cmdID = f.cmdID, subID = f.subID, data = f.data }
        local info = MODS[f.cmdID]
        if info and info.rev[f.subID] then
            item.msgName = info.rev[f.subID]
            local okD, msg = pcall(pbwrap.decode, info.mod, item.msgName, f.data)
            if okD then item.msg = msg else item.decodeError = tostring(msg) end
        end
        out[i] = item
    end
    return out
end

local function framesNamed(frames, name)
    local out = {}
    for _, f in ipairs(frames) do
        if f.msgName == name then out[#out + 1] = f end
    end
    return out
end

local function lastNamed(frames, name)
    local hit = nil
    for _, f in ipairs(frames) do if f.msgName == name then hit = f end end
    return hit
end

local hb = GameMsg.HeartBeat()

--------------------------------------------------------------------------------
env.section("B. 登录 → 第 1 拍心跳：task.tick 接管主线 → trunk 槽")
--------------------------------------------------------------------------------
do
    local req = LoginMsg.LoginReq()
    req.name = "tester"; req.pass = "pw"; req.serverId = 1
    req.language = "cn"; req.platform = ""; req.deviceId = "offline-uuid"
    req.channel = 0; req.clientVersion = "2.1.36"
    local r1 = send("login", C.cmd.LOGIN, LoginMsg.eLoginReq, req)
    env.eq(#r1, 1, "LoginReq 回 1 帧")

    local greq = GameMsg.LoginGameReq()
    greq.token = store.account.token
    greq.usrId = store.account.userId
    greq.msgIdx = 0
    greq.language = "cn"
    greq.clientVer = "2.1.36"
    greq.deviceId = "offline-uuid"
    local r2 = send("game", C.cmd.GAME, GameMsg.eLoginGameReq, greq)
    env.ok(#r2 >= 8, "LoginGameReq 帧数 >= 8（实际 " .. #r2 .. "）")
    env.ok(store.pending and store.pending.taskPending == true,
        "loginGameReq 置 store.pending.taskPending")

    local h1 = send("game", C.cmd.GAME, GameMsg.eHeartBeat, hb)
    local sync = lastNamed(h1, "SyncTaskDetailSC")
    env.ok(sync ~= nil, "第 1 拍心跳帧含 SyncTaskDetailSC（tick 接管主线）")
    if sync and sync.msg then
        env.eq(#sync.msg.tasks, 2, "SyncTaskDetailSC 固定 2 槽（主线+支线）")
        env.eq(sync.msg.tasks[1].taskId, 101001, "主线槽 = 第 1 条主线 101001")
        env.eq(sync.msg.tasks[1].status, 3, "主线槽 status = eInProcess(3)")
        env.eq(sync.msg.tasks[2].taskId, 0, "支线槽空占位 taskId=0")
    end
end

--------------------------------------------------------------------------------
env.section("C. 第 2 拍心跳：flushPendingGroups 补发 SyncTaskDetailSC")
--------------------------------------------------------------------------------
do
    local h2 = send("game", C.cmd.GAME, GameMsg.eHeartBeat, hb)
    local syncs = framesNamed(h2, "SyncTaskDetailSC")
    env.ok(#syncs >= 1, "flush 后帧含 SyncTaskDetailSC（实际 " .. #syncs .. " 帧）")
    local s = syncs[#syncs]
    if s and s.msg then
        env.eq(#s.msg.tasks, 2, "补发 SyncTaskDetailSC 仍为 2 槽")
        env.eq(s.msg.tasks[1].taskId, 101001, "补发时主线槽仍 101001")
    end
    env.ok(store.pending.taskPending == nil, "flush 后 taskPending 清掉")
    env.ok(store.pending.prestigePending == nil, "flush 后 prestigePending 清掉")
end

--------------------------------------------------------------------------------
env.section("D. 任务栏请求（3005/1004）：两槽位不被城市任务污染")
--------------------------------------------------------------------------------
do
    local listReq = TaskMsg.ListAvailableTaskCS()
    local res = send("game", C.cmd.TASK, TaskMsg.eListAvailableTaskCS, listReq)
    local list = lastNamed(res, "ListAvailableTaskSC")
    local sync = lastNamed(res, "SyncTaskDetailSC")
    env.ok(list ~= nil, "打开任务栏回 ListAvailableTaskSC")
    env.ok(sync ~= nil, "同时回 SyncTaskDetailSC")
    if sync and sync.msg then
        env.eq(#sync.msg.tasks, 2, "SyncTaskDetailSC.tasks 仍只有 2 条（不被 6 条城市任务刷满）")
        env.eq(sync.msg.tasks[1].taskId, 101001, "主线槽仍 101001")
        env.eq(sync.msg.tasks[2].taskId, 0, "支线槽仍空占位（未接支线）")
    end
    if list and list.msg then
        env.ok(list.msg.taskIds ~= nil, "ListAvailableTaskSC 带 taskIds")
        if list.msg.taskIds then
            env.ok(#list.msg.taskIds <= task.LIST_LIMIT, "ListAvailableTaskSC.taskIds <= 6")
        end
    end
end

--------------------------------------------------------------------------------
env.section("E. 时间推进 1 个月 → 心跳：主线 101001 完成 → 推进到 102001")
--------------------------------------------------------------------------------
do
    store.user.worldTime = 26
    local h3 = send("game", C.cmd.GAME, GameMsg.eHeartBeat, hb)
    local sync = lastNamed(h3, "SyncTaskDetailSC")
    env.ok(sync ~= nil, "推进后帧含 SyncTaskDetailSC")
    if sync and sync.msg then
        env.eq(sync.msg.tasks[1].taskId, 102001, "主线槽推进到 102001")
        env.eq(sync.msg.tasks[1].status, 3, "102001 status = eInProcess(3)")
    end
    env.ok(store.task.finished[101001] == true, "101001 已入 finished")
end

--------------------------------------------------------------------------------
env.section("F. 声望覆盖：store.task.prestige[21]=3200 → 补发 PrestigePartSC 不丢")
--------------------------------------------------------------------------------
do
    store.task = store.task or {}
    store.task.prestige = store.task.prestige or {}
    store.task.prestige[21] = 3200
    store.pending.prestigePending = true
    local h4 = send("game", C.cmd.GAME, GameMsg.eHeartBeat, hb)
    local prest = lastNamed(h4, "PrestigePartSC")
    env.ok(prest ~= nil, "心跳补发 PrestigePartSC")
    if prest and prest.msg then
        local got = nil
        for _, kv in ipairs(prest.msg.prestiges) do
            if kv.key == 21 then got = kv.value end
        end
        env.eq(got, 3200, "PrestigePartSC 中 21 号声望 = 3200（覆盖 part 的 800）")
    end
end

--------------------------------------------------------------------------------
env.section("G. 休息（Thing/eRestCSC 1065）：时间帧 + 确认帧 + worldTime +1")
--------------------------------------------------------------------------------
do
    local hit = nil
    for _, r in ipairs(Logic.ROUTES) do
        if r[1] == C.cmd.THING and r[2] == C.pb.Thing.eRestCSC then hit = r end
    end
    env.ok(hit ~= nil, "ROUTES 含 eRestCSC(1065) 路由")
    if hit then env.ok(hit[3] == world.restReq, "handler = world.restReq") end

    store.user.worldTime = 30
    local res = send("game", C.cmd.THING, C.pb.Thing.eRestCSC, C.pb.Thing.UserRestCSC())
    local timeFrame = nil
    for _, f in ipairs(res) do
        if f.msgName == "ThingBrushPropMsgSC" and f.msg and f.msg.propID == C.prop.USER_PROP_TIME then timeFrame = f end
    end
    env.ok(timeFrame ~= nil, "回 ThingBrushPropMsgSC(propID=USER_PROP_TIME)")
    if timeFrame then env.eq(timeFrame.msg.intValue, 31, "时间帧 value = 31（来自 30）") end
    env.eq(store.user.worldTime, 31, "存档 worldTime = 31")
    env.ok(#res >= 2, "至少 2 帧（时间帧 + 确认帧）")
    env.ok(res[#res] ~= nil and res[#res].msgName == "UserRestCSC", "最后一帧 = UserRestCSC 确认")
    env.ok(res[1] ~= nil and res[1].msgName == "ThingBrushPropMsgSC", "第一帧 = 时间帧（先于确认帧）")
    -- 帧是序列化过的 → 解得出 UserRestCSC 说明 pb 编码没崩
    local ack = lastNamed(res, "UserRestCSC")
    env.ok(ack ~= nil and ack.msg ~= nil, "UserRestCSC 可解码")
end

--------------------------------------------------------------------------------
env.section("H. 编队组保存（Thing/eCreateActorGroupCSC 1020）：存档 + 回帧 + 登录补发")
--------------------------------------------------------------------------------
do
    local thing = require "logic.thing"
    local login = require "logic.login"
    local hitC, hitD = nil, nil
    for _, r in ipairs(Logic.ROUTES) do
        if r[1] == C.cmd.THING and r[2] == C.pb.Thing.eCreateActorGroupCSC then hitC = r end
        if r[1] == C.cmd.THING and r[2] == C.pb.Thing.eDeleteActorGroupCSC then hitD = r end
    end
    env.ok(hitC ~= nil and hitC[3] == thing.createActorGroupReq,
        "ROUTES 含 eCreateActorGroupCSC → thing.createActorGroupReq")
    env.ok(hitD ~= nil and hitD[3] == thing.deleteActorGroupReq,
        "ROUTES 含 eDeleteActorGroupCSC → thing.deleteActorGroupReq")

    -- 学校候补教师队列：groupId=17，6 槽（0=空）
    local req = C.pb.Thing.CreateActorGroupCS()
    req.name = ""
    req.groupId = 17
    for _, v in ipairs({ 0, 2, 3, 0, 0, 0 }) do req.actorIds:append(v) end
    local res = send("game", C.cmd.THING, C.pb.Thing.eCreateActorGroupCSC, req)
    env.eq(#res, 1, "CreateActorGroupCS 回 1 帧")
    local sc = res[1]
    env.ok(sc ~= nil and sc.msgName == "CreateActorGroupSC", "回帧 = CreateActorGroupSC")
    if sc and sc.msg then
        env.eq(sc.msg.groupId, 17, "groupId 回显 17")
        env.eq(sc.msg.errCode, (C.pb.Err and C.pb.Err.eErrOK) or 1,
        "errCode = eErrOK(1)（=0 时客户端 RunGameState 判错直接 return，addGroup 不执行）")
        env.eq(#sc.msg.actorIds, 6, "actorIds 长度 6")
        env.eq(sc.msg.actorIds[2], 2, "actorIds[2] = 2")
    end
    env.ok(store.actorGroups and store.actorGroups[17] ~= nil, "store.actorGroups[17] 已存")
    if store.actorGroups and store.actorGroups[17] then
        env.eq(store.actorGroups[17].actors[2], 2, "存档 actors[2] = 2")
    end

    -- 登录补发：flushPendingGroups 会带上组 17
    store.pending = store.pending or {}
    store.pending.actorGroupsPending = true
    local frames = login.flushPendingGroups({ store = store, respond = function() end }, store)
    local found = nil
    for _, f in ipairs(frames or {}) do
        if f.cmdID == C.cmd.THING and f.subID == C.pb.Thing.eCreateActorGroupCSC
            and f.msg and f.msg.groupId == 17 then found = f end
    end
    env.ok(found ~= nil, "flushPendingGroups 补发组 17")
    if found and found.msg then
        env.eq(#found.msg.actorIds, 6, "补发组 17 的 actorIds 长度 6")
    end

    -- 删除组
    local dreq = C.pb.Thing.DeleteActorGroupCS()
    dreq.groupId = 17
    local dres = send("game", C.cmd.THING, C.pb.Thing.eDeleteActorGroupCSC, dreq)
    env.ok(dres[1] ~= nil and dres[1].msgName == "DeleteActorGroupSC",
        "DeleteActorGroupCS 回 DeleteActorGroupSC")
    if dres[1] and dres[1].msg then
        env.eq(dres[1].msg.groupId, 17, "删除回显 groupId 17")
        env.eq(dres[1].msg.errCode, (C.pb.Err and C.pb.Err.eErrOK) or 1, "删除 errCode = eErrOK")
    end
    env.ok(store.actorGroups[17] == nil, "store.actorGroups[17] 已删")
end

--------------------------------------------------------------------------------
env.section("I. 学校候补教师资格：13 角色（含 v7 两位死亡先祖）/ 默认队 6 槽 / 7 人未出战 / 年龄≥20 / msg.age=0")
--------------------------------------------------------------------------------
do
    local thing = require "logic.thing"
    local login = require "logic.login"
    local P = C.prop

    -- 1) 1 主角 + 10 家族 = 11（前 8 先祖 + 教官 + 学徒，见 J 节）
    local roleN, famN = 0, 0
    for _, a in pairs(store.actors or {}) do
        if a.kind == "role" then roleN = roleN + 1 end
        if a.kind == "family" then famN = famN + 1 end
    end
    env.eq(roleN, 1, "主角 1 个")
    env.eq(famN, 10, "家族 10 个（ensureFamily(store, 10)）")

    -- 2) 默认战斗组只垫前 6 人 → 余下 3 人 findInGroup=-1
    store.pending = store.pending or {}
    store.pending.actorGroupsPending = true
    local frames = login.flushPendingGroups({ store = store, respond = function() end }, store)
    local g0 = nil
    for _, f in ipairs(frames or {}) do
        if f.cmdID == C.cmd.THING and f.subID == C.pb.Thing.eCreateActorGroupCSC
            and f.msg and f.msg.groupId == 0 then g0 = f end
    end
    env.ok(g0 ~= nil, "flush 补发战斗组 0")
    local inTeam, slots = {}, 0
    if g0 and g0.msg then
        for _, v in ipairs(g0.msg.actorIds) do
            if (v or 0) > 0 then slots = slots + 1; inTeam[v] = true end
        end
    end
    env.eq(slots, C.OFFLINE.teamSlots, "战斗组 0 非零槽位 = teamSlots(6)")
    local free = 0
    for _, a in pairs(store.actors or {}) do
        if not inTeam[a.uid] then free = free + 1 end
    end
    env.eq(free, 7, "未进战斗组的人 = 7（11 原角色 + v7 两位死亡先祖 - 战斗组 6；先祖不计教师候选）")

    -- 3) 年龄：floor((worldTime - BORN_MONTH)/12) ≥ 20（学校筛人要求 ≥teachAge[1]/12）
    --    例外：学徒（CAREER_STATUS=2 eUnderage）按设计 10 岁，供学校选学生（5..15 岁）
    local wt = store.user.worldTime
    local minAge = 20
    local allOk, retireOk, appearOk, msgAgeOk = true, true, true, true
    local underAge = 0
    for _, a in pairs(store.actors or {}) do
        local pr = a.props
        local age = math.floor((wt - (pr[P.ACTOR_PROP_BORN_MONTH] or 0)) / 12)
        local isChild = (pr[P.ACTOR_PROP_CAREER_STATUS] or 0) == 2
        if isChild then
            underAge = underAge + 1
        else
            if age < minAge then
                allOk = false
                print(string.format("[AGEDBG] %s(%s) age=%s born=%s wt=%s",
                    tostring(a.name), tostring(a.uid), tostring(age),
                    tostring(pr[P.ACTOR_PROP_BORN_MONTH]), tostring(wt)))
            end
            if (pr[P.ACTOR_PROP_APPEARANCE_AGE] or 0) < minAge then appearOk = false end
        end
        if (pr[P.ACTOR_PROP_RETIRE_MONTH] or 0) - (pr[P.ACTOR_PROP_BORN_MONTH] or 0) ~= 65 * 12 then
            retireOk = false
        end
        local msg = thing.buildActorMsgSC(store, a)
        if msg.age ~= 0 then msgAgeOk = false end
    end
    env.eq(underAge, 1, "未成年角色 1 个（学徒：CAREER_STATUS=2 eUnderage）")
    env.ok(allOk, "成年的 10 个角色 getAge ≥ 20")
    env.ok(retireOk, "RETIRE_MONTH - BORN_MONTH = 65*12（退休月对齐出生月）")
    env.ok(appearOk, "成年角色 APPEARANCE_AGE ≥ 20（按岁填，不是按月份）")
    env.ok(msgAgeOk, "buildActorMsgSC.age = 0（不发 draftAge，年龄随世界时间走）")
end

--------------------------------------------------------------------------------
env.section("J. 训练所教官/学徒模板 + 组 1/3/2（hasTeacher / getAllTeamActors）")
--------------------------------------------------------------------------------
do
    local thing = require "logic.thing"
    local login = require "logic.login"
    local castle = require "logic.castle"
    local P = C.prop
    local OK = (C.pb.Err and C.pb.Err.eErrOK) or 1

    local teacher, apprentice = nil, nil
    for _, a in pairs(store.actors or {}) do
        if a.kind == "family" and a.name == "离线教官·玖" then teacher = a end
        if a.kind == "family" and a.name == "离线学徒·拾" then apprentice = a end
    end
    env.ok(teacher ~= nil, "家族含教官模板「离线教官·玖」")
    env.ok(apprentice ~= nil, "家族含学徒模板「离线学徒·拾」")
    if teacher then
        local pr = teacher.props
        env.eq(pr[P.CREATURE_PROP_LVL], 30, "教官等级 30（传授 teachLvl=30 / 历练 ≥21）")
        env.eq(pr[P.CREATURE_PROP_OCCUP], 100, "教官职业 occ=100（传授筛 occ ~= 99）")
        local age = math.floor((store.user.worldTime - (pr[P.ACTOR_PROP_BORN_MONTH] or 0)) / 12)
        env.eq(age, 30, "教官 30 岁（≥15）")
        env.ok(type(teacher.skills) == "table" and #teacher.skills == 2, "教官 2 个技能（>1 才能当传授教师）")
        if type(teacher.skills) == "table" then
            env.eq(teacher.skills[1], 50204, "教官技能 1 = 50204（slot 129 / actor_prop DEX）")
            env.eq(teacher.skills[2], 50402, "教官技能 2 = 50402（slot 129 / actor_prop DEX）")
        end
    end
    if apprentice then
        local pr = apprentice.props
        env.eq(pr[P.ACTOR_PROP_CAREER_STATUS], 2, "学徒 CAREER_STATUS=2（eUnderage，getChildActors 只认 2）")
        local age = math.floor((store.user.worldTime - (pr[P.ACTOR_PROP_BORN_MONTH] or 0)) / 12)
        env.eq(age, 10, "学徒 10 岁（学校 studentAge 5..15）")
    end

    -- 历练教官：PracticeView 候选要求 level ∈ [21,999]、age ≥ 15 且不在组 0/1/3/17。
    --   玖 通常被学校教师（组 1）占用 → 必须有第二个 21+ 的未编组角色（陆 21 / 柒 22）。
    do
        local byName = {}
        for _, a in pairs(store.actors or {}) do
            if a.kind == "family" and type(a.name) == "string" then byName[a.name] = a end
        end
        local lu, qi = byName["离线先祖·陆"], byName["离线先祖·柒"]
        env.ok(lu ~= nil and qi ~= nil, "家族含「离线先祖·陆」「离线先祖·柒」（历练教官备选）")
        if lu then env.eq(lu.props[P.CREATURE_PROP_LVL], 21, "陆 21 级（≥ 历练 teachLvl[1]=21）") end
        if qi then env.eq(qi.props[P.CREATURE_PROP_LVL], 22, "柒 22 级（≥ 历练 teachLvl[1]=21）") end
        -- 演练：玖 在组 1 时，陆/柒 仍满足「≥21 级 + 不在 0/1/3/17 组」
        local inTeamGroups = { [0] = true, [1] = true, [3] = true, [17] = true }
        local function teachable(a)
            if not a then return false end
            local lvl = a.props[P.CREATURE_PROP_LVL] or 0
            local age = math.floor((store.user.worldTime - (a.props[P.ACTOR_PROP_BORN_MONTH] or 0)) / 12)
            local grp = nil
            for gid, g in pairs(store.actorGroups or {}) do
                for _, id in ipairs(g.actors or {}) do if id == a.uid then grp = gid end end
            end
            return lvl >= 21 and lvl <= 999 and age >= 15 and not inTeamGroups[grp or -1]
        end
        env.ok(teachable(lu), "陆 可当历练教官（21 级 / 未入战斗·学校等组）")
        env.ok(teachable(qi), "柒 可当历练教官（22 级 / 未入战斗·学校等组）")
    end

    -- 组帧必须带 errCode=eErrOK：不写的话 RunGameState:CreateActorGroupSC 判错 return
    local gm = thing.buildActorGroupSC(store, 1, { teacher and teacher.uid or 0 }, "学校教师")
    env.eq(gm.errCode, OK, "buildActorGroupSC.errCode = eErrOK")
    local back = pbwrap.decode("ThingMsg_pb", "CreateActorGroupSC",
        gm:SerializePartialToString())
    env.eq(back.errCode, OK, "CreateActorGroupSC 编解码后 errCode 仍 = eErrOK")

    -- 登录补发：SkillsSC（教官 2 技能）在 CreateActorSC 之后 + 组 1/3/2
    store.pending = store.pending or {}
    store.pending.actorGroupsPending = true
    store.pending.actorUids = store.pending.actorUids or {}
    local frames = login.flushPendingGroups({ store = store, respond = function() end }, store)
    local g1, g2, g3, sk = nil, nil, nil, nil
    local actorIdx, skillIdx = nil, nil
    for i, f in ipairs(frames or {}) do
        if f.cmdID == C.cmd.THING and f.subID == C.pb.Thing.eCreateActorGroupCSC and f.msg then
            if f.msg.groupId == 1 then g1 = f.msg end
            if f.msg.groupId == 2 then g2 = f.msg end
            if f.msg.groupId == 3 then g3 = f.msg end
        end
        if f.cmdID == C.cmd.THING and f.subID == C.pb.Thing.eSkillsSC and f.msg then
            if teacher and f.msg.uid == teacher.uid then sk = f.msg; skillIdx = i end
        end
        if teacher and f.subID == C.pb.Thing.eCreateActorSC and f.msg then
            local okU, uid = pcall(function() return f.msg.uid end)
            if okU and uid == teacher.uid then actorIdx = i end
        end
    end
    env.ok(g1 ~= nil and g2 ~= nil and g3 ~= nil, "flush 补发训练所编组 1(教师)/2(历练)/3(学生)")
    if g1 then env.eq(g1.errCode, OK, "组 1 帧 errCode = eErrOK") end
    if g2 then env.eq(g2.errCode, OK, "组 2 帧 errCode = eErrOK") end
    if g3 then env.eq(g3.errCode, OK, "组 3 帧 errCode = eErrOK") end
    env.ok(sk ~= nil, "flush 补发教官 SkillsSC")
    if sk then
        env.eq(#sk.skills, 2, "SkillsSC.skills 2 个")
        env.eq(sk.skills[1], 50204, "SkillsSC.skills[1] = 50204")
        if actorIdx and skillIdx then
            env.ok(actorIdx < skillIdx, "SkillsSC 排在 CreateActorSC 之后（getThing(uid) 要能取到角色）")
        end
    end

    -- setNurseryReq：回 UpdateNurserySC + 组 1 带教师 uid（hasTeacher() 认组 1）
    local rec = {}
    local ctx = { store = store, respond = function(cmd, sub, msg)
        rec[#rec + 1] = { cmd = cmd, sub = sub, msg = msg }
    end, store_dirty = function() end }
    local tid = teacher and teacher.uid or 0
    local aid = apprentice and apprentice.uid or 0
    castle.setNurseryReq(ctx, { teachers = { tid, 0, 0 } })
    local upN, grp1 = nil, nil
    for _, fr in ipairs(rec) do
        if fr.sub == C.pb.Castle.eCastleNurserySetTeacherCSC then upN = fr.msg end
        if fr.sub == C.pb.Thing.eCreateActorGroupCSC and fr.msg and fr.msg.groupId == 1 then grp1 = fr.msg end
    end
    env.ok(upN ~= nil, "setNurseryReq 回 UpdateNurserySC")
    env.ok(grp1 ~= nil, "setNurseryReq 回组 1 帧")
    if grp1 then
        env.eq(grp1.errCode, OK, "组 1（保存教师）errCode = eErrOK")
        env.eq(grp1.actorIds[1], tid, "组 1 actorIds[1] = 教官 uid")
    end
    rec = {}
    castle.setNurseryStudentsReq(ctx, { students = { aid, 0, 0 } })
    local grp3 = nil
    for _, fr in ipairs(rec) do
        if fr.sub == C.pb.Thing.eCreateActorGroupCSC and fr.msg and fr.msg.groupId == 3 then grp3 = fr.msg end
    end
    env.ok(grp3 ~= nil, "setNurseryStudentsReq 回组 3 帧")
    if grp3 then
        env.eq(grp3.errCode, OK, "组 3（保存学生）errCode = eErrOK")
        env.eq(grp3.actorIds[1], aid, "组 3 actorIds[1] = 学徒 uid")
    end
    -- 历练：SetPracticeReq 存 teacher/student → 组 2 带两人
    rec = {}
    castle.setPracticeReq(ctx, { loc = 0, teacher = tid, student = aid })
    local grp2 = nil
    for _, fr in ipairs(rec) do
        if fr.sub == C.pb.Thing.eCreateActorGroupCSC and fr.msg and fr.msg.groupId == 2 then grp2 = fr.msg end
    end
    env.ok(grp2 ~= nil, "setPracticeReq 回组 2 帧")
    if grp2 then
        local n = 0
        for _, v in ipairs(grp2.actorIds) do if v > 0 then n = n + 1 end end
        env.ok(n == 2, "组 2 帧含教师+学生 2 个 uid")
    end
    -- 清理：恢复空槽，避免影响存档/后续用例
    castle.setNurseryReq(ctx, { teachers = {} })
    castle.setNurseryStudentsReq(ctx, { students = {} })
    castle.setPracticeReq(ctx, { loc = 0, teacher = 0, student = 0 })
end

os.exit(env.finish("v3 集成：路由改指 / 心跳 tick / 登录补发 / 两槽位 / 声望覆盖 / 休息推进 / 编队组 / 教师资格 / 训练所模板+编组"))
