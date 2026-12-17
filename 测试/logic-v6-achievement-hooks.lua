-- logic-v6-achievement-hooks.lua —— v6 成就业务事件埋点验收
--
-- 覆盖：
--   A. 目标定义核对（真实 targetLib 阈值 / 派生 key 修正 40023/40043）
--   B. recordEvent 规则：真目标/正整增量/拒绝非法/活跃目标达标即 FINISHED 并推
--      AchievementUpdateSC(7002/1003)，Take 只发一次，encode/decode 往返保持
--   C. task 完成钩子：按 TaskConfig.stars(盾数) 真实阈值累计 t10011/10021/10041/10051，
--      重复/失败/3盾/主线 stars=0 不记；达标后 Take 一次
--   D. trade 启航节兑换钩子：成功才计 t30012，失败与普通购买不计，达标推 UpdateSC
--   E. castle 钩子：建筑升级派生目标刷新+推帧；历练出发只计一次游历 t30022
--   F. battle 钩子：胜利用于派生型 maxActorLevel 目标刷新，失败/重复不重复结算
--
-- 运行：powershell -NoProfile -ExecutionPolicy Bypass -File 测试\logic-run.ps1 -Filter v6-achievement

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")
local ok, eq = env.ok, env.eq

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local Store = require "data.store"
local thing = require "logic.thing"
local ach = require "logic.achievement"
local task = require "logic.task"
local trade = require "logic.trade"
local castle = require "logic.castle"
local battle = require "logic.battle"

local ACH = 7002
local SUB_PART, SUB_TAKE, SUB_START, SUB_UPDATE = 1000, 1001, 1002, 1003

--------------------------------------------------------------------------------
-- 测试夹具
--------------------------------------------------------------------------------
local function newCtx(store)
    local ctx = { role = "game", store = store, frames = {}, dirty = 0 }
    ctx.respond = function(cmdID, subID, msg)
        ctx.frames[#ctx.frames + 1] = { cmd = cmdID, sub = subID, msg = msg }
    end
    ctx.parse = function() return nil end
    ctx.store_dirty = function() ctx.dirty = ctx.dirty + 1 end
    return ctx
end
local function framesOf(ctx, cmd, sub)
    local out = {}
    for _, f in ipairs(ctx.frames) do
        if f.cmd == cmd and f.sub == sub then out[#out + 1] = f end
    end
    return out
end
local function canEncode(msg)
    local good, bytes = pcall(pbwrap.encode, msg)
    return good and type(bytes) == "string" and #bytes > 0, bytes
end
local function roundtrip(store)
    local t = Store.decode(Store.encode(store))
    local function restore(v)
        if type(v) ~= "table" then return v end
        local todo = {}
        for k, x in pairs(v) do
            restore(x)
            if type(k) == "string" and k:match("^%d+$") then todo[#todo + 1] = k end
        end
        for _, k in ipairs(todo) do v[tonumber(k)] = v[k]; v[k] = nil end
        return v
    end
    return restore(t)
end
local function newStore()
    local s = Store.newGame()
    s.user.worldTime = 25
    s.user.props = s.user.props or {}
    s.user.props[C.prop.USER_PROP_TIME] = 25
    return s
end
local function targetOf(goalId, targetId)
    for _, g in ipairs(ach.GOALS) do
        if g[1] == goalId then
            for _, t in ipairs(g[5]) do
                if t[1] == targetId then return t end
            end
        end
    end
    return nil
end
local function goalStateOf(store, id)
    local st = ach.ensure(store)
    for _, g in ipairs(st.goals) do if g.id == id then return g end end
    return nil
end

--------------------------------------------------------------------------------
-- 全局配置桩（task / trade）
--------------------------------------------------------------------------------
local taskRows = {
    [101001] = { taskID = 101001, isStoryLine = 1, groupID = 0, taskType = 0, stars = 0,
                 time = 0, triggersID = 0, mapPoint = 101, lootGroup = 0, earnestMoney = 0 },
    [30011]  = { taskID = 30011, isStoryLine = 0, groupID = 100, taskType = 2, stars = 3,
                 time = 9, triggersID = 0, mapPoint = 191, lootGroup = 0, earnestMoney = 0 },
    [40011]  = { taskID = 40011, isStoryLine = 0, groupID = 100, taskType = 2, stars = 4,
                 time = 9, triggersID = 0, mapPoint = 191, lootGroup = 0, earnestMoney = 0 },
    [50011]  = { taskID = 50011, isStoryLine = 0, groupID = 100, taskType = 2, stars = 5,
                 time = 9, triggersID = 0, mapPoint = 191, lootGroup = 0, earnestMoney = 0 },
    [70011]  = { taskID = 70011, isStoryLine = 0, groupID = 100, taskType = 2, stars = 7,
                 time = 9, triggersID = 0, mapPoint = 191, lootGroup = 0, earnestMoney = 0 },
    [80011]  = { taskID = 80011, isStoryLine = 0, groupID = 100, taskType = 2, stars = 8,
                 time = 9, triggersID = 0, mapPoint = 191, lootGroup = 0, earnestMoney = 0 },
}
_G.TaskConfig = {
    getAll = function() return taskRows end,
    get = function(_, id) return taskRows[tonumber(id)] end,
}

local SCR = {
    [130111] = { targetres = 11, targetnum = 3, res1 = 13, num1 = 4 },
    [70821]  = { targetres = 0,  targetnum = 300, res1 = 82, num1 = 1 },
}
local SHOP_ROWS = {
    [1001] = { id = 1001, shopid = 1, type = 2, goodsid = 130111, prize = 0, crystal_prize1 = 0,
               has_res_num = 1, max_num = 10, min_num = 1, prestige = 0, prestigeLvl = 0 },
    [1002] = { id = 1002, shopid = 1, type = 2, goodsid = 70821, prize = 0, crystal_prize1 = 0,
               has_res_num = 0, max_num = 9999, min_num = 1, prestige = 0, prestigeLvl = 0 },
    [1003] = { id = 1003, shopid = 1, type = 0, goodsid = 1500001, prize = 10, crystal_prize1 = 0,
               has_res_num = 0, max_num = 9999, min_num = 1, prestige = 0, prestigeLvl = 0 },
}
local EQUIP = { [1500001] = { id = 1500001, type = 11, atk = 5, pdef = 0 } }
_G.ResourcetransferConfig = { get = function(_, id) return SCR[tonumber(id)] end }
_G.EquipmentConfig = { get = function(_, id) return EQUIP[tonumber(id)] end }
_G.ResouceConfig = {
    get = function(_, id)
        id = tonumber(id)
        if id == 13 or id == 11 or id == 82 then return { id = id } end
        return nil
    end,
}
_G.ShopConfig = {
    get = function(_, id) return SHOP_ROWS[tonumber(id)] end,
    getShopList = function(_, shopid)
        if tonumber(shopid) ~= 1 then return {} end
        return { SHOP_ROWS[1001], SHOP_ROWS[1002], SHOP_ROWS[1003] }
    end,
    datebase = SHOP_ROWS,
}

--------------------------------------------------------------------------------
env.section("A. 真实目标定义核对（goal.lua targetLib）")
--------------------------------------------------------------------------------
do
    local t
    t = targetOf(1001, 10011); ok(t and t[2] == 15 and t[3] == "t10011", "10011 完成4盾及以上任务 阈值15")
    t = targetOf(1002, 10021); ok(t and t[2] == 20 and t[3] == "t10021", "10021 完成5盾及以上任务 阈值20")
    t = targetOf(1004, 10041); ok(t and t[2] == 30 and t[3] == "t10041", "10041 完成7盾及以上任务 阈值30")
    t = targetOf(1005, 10051); ok(t and t[2] == 40 and t[3] == "t10051", "10051 完成8盾及以上任务 阈值40")
    t = targetOf(3001, 30012); ok(t and t[2] == 2 and t[3] == "t30012", "30012 参加2次启航节 阈值2")
    t = targetOf(3002, 30022); ok(t and t[2] == 6 and t[3] == "t30022", "30022 进行6次游历 阈值6")
    t = targetOf(2002, 20021); ok(t and t[2] == 3 and t[3] == "t20021", "20021 打造3次装备 阈值3（离线未实现打造，保持0）")
    t = targetOf(4002, 40023)
    ok(t and t[2] == 1 and t[3] == "spouseTitleAtLeast3", "40023 配偶爵位达伯爵 num=1 派生 key 修正")
    t = targetOf(4004, 40043)
    ok(t and t[2] == 1 and t[3] == "spouseTitleAtLeast4", "40043 配偶爵位达公爵 num=1 派生 key 修正")
    ok(ach.RECORD_EVENTS.t10011 ~= nil and ach.RECORD_EVENTS.t30012 ~= nil and ach.RECORD_EVENTS.t40022 ~= nil,
        "RECORD_EVENTS 含已接线/待接线真实目标")

    -- 配偶爵位派生：只有真实已婚且配偶爵位达标的角色才计数（不是任意高爵位角色）
    local s = newStore()
    local st = ach.ensure(s)
    st.goals[16].status = 2                      -- 前置 4001 已完成，解锁 4002（GOAL_ORDER[16]）
    s.actors[201] = { uid = 201, props = { [155] = 0 } }
    s.actors[202] = { uid = 202, props = { [155] = 3 } }
    s.actors[201].spouseUid = 202
    s.prestige = { [1] = 300000 }
    s.achievement.counters.t40022 = 25
    local ctx = newCtx(s)
    local started = ach.achStartReq(ctx, { goal = 4002 })
    ok(started, "goal 4002 Start 合法")
    eq(st.curTargets[3].id, 40023, "第三目标为 40023 配偶爵位")
    eq(st.curTargets[3].value, 1, "配偶爵位≥伯爵按 1 计数")
    eq(st.curTargets[3].targetValue, 1, "40023 阈值修正为 1")
    eq(goalStateOf(s, 4002).status, 2, "4002 三目标达标即 FINISHED")
end

--------------------------------------------------------------------------------
env.section("B. recordEvent 规则 / 达标推 UpdateSC / Take 一次 / 往返保持")
--------------------------------------------------------------------------------
do
    local s = newStore()
    local ctx = newCtx(s)
    local st = ach.ensure(s)
    local okStart, why = ach.achStartReq(ctx, { goal = 1001 })
    ok(okStart and why == "active", "goal 1001 合法 Start 进入 active")
    ctx.frames = {}

    eq(ach.recordEvent(s, 10012, 0), false, "0 增量被拒")
    eq(ach.recordEvent(s, 10012, -1), false, "负增量被拒")
    eq(ach.recordEvent(s, 10012, 1.5), false, "小数增量被拒")
    eq(ach.recordEvent(s, 10012, 0 / 0), false, "NaN 被拒")
    eq(ach.recordEvent(s, 10012, math.huge), false, "inf 被拒")
    eq(ach.recordEvent(s, 99999, 1), false, "非真实目标 ID 被拒")
    eq(st.counters.t10012, nil, "非法调用不改计数器")

    eq(ach.recordEvent(s, 10012, 4), true, "真实目标 10012 +4 接受")
    -- 10013 已改为队伍状态派生（不再接受转职次数累加）：主战队 6 个三阶职业 + 1 个二阶
    s.actorGroups = { [0] = { name = "队伍", actors = { 100, 101, 102, 103, 104, 105, 106 } } }
    for uid = 100, 106 do
        s.actors[uid] = { uid = uid, name = "A" .. uid, props = {
            [C.prop.CREATURE_PROP_OCCUP] = (uid <= 105) and 111 or 110,
        } }
    end
    ach.sync(s)
    eq(st.curTargets[3].id, 10013, "第三目标为 10013 高级职业队员数")
    eq(st.curTargets[3].value, 6, "主战队 6 个高级职业（defSlot>=3）派生计数")
    eq(#ctx.frames, 0, "未传 ctx 不产生帧")

    -- 传 ctx 的中间进度：活跃目标可观测值变化 → 推 UpdateSC
    eq(ach.recordEvent(s, 10011, 14, ctx), true, "真实目标 10011 +14 接受")
    local upd = framesOf(ctx, ACH, SUB_UPDATE)
    eq(#upd, 1, "活跃目标进度变化推 1 条 AchievementUpdateSC(1003)")
    local encOK, bytes = canEncode(upd[1].msg)
    ok(encOK, "UpdateSC 可编码")
    local dec = pbwrap.decode("AchievementMsg_pb", "AchievementPartSC", bytes)
    eq(#dec.achievement.goals, 20, "UpdateSC 线上解码为 AchievementPartSC 含 20 项")
    eq(dec.achievement.curTargets[1].value, 14, "解码后目标进度 14/15")
    eq(goalStateOf(s, 1001).status, 1, "14/15 仍 START")

    -- 达标瞬间：第 15 次事件 → FINISHED + 推 UpdateSC
    eq(ach.recordEvent(s, "t10011", 1, ctx), true, "t10011 第 15 次接受（字符串事件名）")
    eq(goalStateOf(s, 1001).status, 2, "三目标全达标 → FINISHED(2)")
    eq(st.curGoal, 0, "达标清 curGoal")
    eq(#st.finishedGoals, 1, "finishedGoals 追加 1 项")
    eq(st.finishedGoals[1], 1001, "finishedGoals=1001")
    eq(#framesOf(ctx, ACH, SUB_UPDATE), 2, "达标瞬间再推 1 条 UpdateSC")

    -- Take 只发一次，重复请求不再发奖/不再推 TakeSC
    local silver0 = (thing.ensureUser(s)).silver
    ctx.frames = {}
    local take1 = ach.achTakeReq(ctx, { goal = 1001 })
    eq(take1, true, "首次 Take 成功")
    eq(goalStateOf(s, 1001).status, 3, "Take 后 RECEIVED(3)")
    eq(#framesOf(ctx, ACH, SUB_TAKE), 1, "首次 Take 发一条 TakeSC")
    local silver1 = thing.ensureUser(s).silver
    eq(silver1, silver0 + 3000, "Take 真实发奖 +3000 银币")
    ctx.frames = {}
    local take2, why2 = ach.achTakeReq(ctx, { goal = 1001 })
    eq(take2, false, "二次 Take 被拒")
    eq(why2, "not_claimable", "二次 Take 原因")
    eq(#framesOf(ctx, ACH, SUB_TAKE), 0, "二次 Take 不发 TakeSC")
    eq(thing.ensureUser(s).silver, silver1, "二次 Take 不重复发奖")

    -- encode/decode 往返后计数与状态保持
    local copy = roundtrip(s)
    local rst = ach.ensure(copy)
    eq(rst.counters.t10011, 15, "往返后计数器 t10011=15 保持")
    eq(rst.counters.t10012, 4, "往返后计数器 t10012=4 保持")
    eq(goalStateOf(copy, 1001).status, 3, "往返后 RECEIVED 状态保持")
    local c2 = newCtx(copy)
    eq(ach.achTakeReq(c2, { goal = 1001 }), false, "重载后仍不可重复领奖")
end

--------------------------------------------------------------------------------
env.section("C. task 完成钩子：按真实 stars(盾数) 累计，重复/失败/低盾/主线不记")
--------------------------------------------------------------------------------
do
    local s = newStore()
    thing.ensureUser(s)
    ach.ensure(s)
    local tr = task.ensure(s)
    local ctx = newCtx(s)

    local function completeBranch(id)
        tr.accepted[id] = { taskId = id, cityId = 100, gotMonth = 1, status = 3, kind = "branch" }
        tr.branchId = id
        return task.completeTask(ctx, id)
    end

    eq(completeBranch(30011), true, "3盾支线 30011 完成")
    eq(s.achievement.counters.t10011, nil, "3盾任务不累计 4盾目标")

    eq(completeBranch(40011), true, "4盾支线 40011 完成")
    eq(s.achievement.counters.t10011, 1, "4盾任务 → t10011 +1")
    eq(s.achievement.counters.t10021, nil, "4盾任务不记 t10021")
    eq(s.achievement.counters.t10041, nil, "4盾任务不记 t10041")
    eq(s.achievement.counters.t10051, nil, "4盾任务不记 t10051")

    local again, whyAgain = task.completeTask(ctx, 40011)
    eq(again, false, "已完成任务重复提交被拒")
    eq(whyAgain, "already finished", "重复提交原因")
    eq(s.achievement.counters.t10011, 1, "重复提交不重复累计 t10011")

    local bad = task.completeTask(ctx, 99999)
    eq(bad, false, "不存在/未接任务完成失败")
    eq(s.achievement.counters.t10011, 1, "失败路径不累计")

    eq(completeBranch(50011), true, "5盾支线 50011 完成")
    eq(s.achievement.counters.t10011, 2, "5盾任务同时累计 4盾及以上 t10011=2")
    eq(s.achievement.counters.t10021, 1, "5盾任务 → t10021=1")

    eq(completeBranch(70011), true, "7盾支线 70011 完成")
    eq(s.achievement.counters.t10011, 3, "7盾累计 t10011=3")
    eq(s.achievement.counters.t10021, 2, "7盾累计 t10021=2")
    eq(s.achievement.counters.t10041, 1, "7盾 → t10041=1")
    eq(s.achievement.counters.t10051, nil, "7盾任务不记 8盾 t10051")

    eq(completeBranch(80011), true, "8盾支线 80011 完成")
    eq(s.achievement.counters.t10011, 4, "8盾累计 t10011=4")
    eq(s.achievement.counters.t10021, 3, "8盾累计 t10021=3")
    eq(s.achievement.counters.t10041, 2, "8盾累计 t10041=2")
    eq(s.achievement.counters.t10051, 1, "8盾 → t10051=1")

    -- 主线 stars=0：完成成功但战斗类目标不增长
    s.task.mainline = { inited = true, done = false, current = 101001, finished = {} }
    s.task.trunkId = 101001
    s.task.accepted[101001] = { taskId = 101001, cityId = 0, gotMonth = 1, status = 3, kind = "trunk" }
    local beforeAll = Store.encode(s.achievement.counters or {})
    eq(task.completeMainlineTask(ctx, 101001), true, "主线 101001 完成成功")
    eq(Store.encode(s.achievement.counters or {}), beforeAll, "主线 stars=0 不累计任何盾数目标")

    -- 端到端：活跃目标 1001 在完成 4盾任务达 15 次时置 FINISHED 并推 UpdateSC
    local s2 = newStore()
    thing.ensureUser(s2)
    local st2 = ach.ensure(s2)
    local c2 = newCtx(s2)
    ok(ach.achStartReq(c2, { goal = 1001 }), "新档 Start 1001")
    ach.recordEvent(s2, 10011, 14)
    ach.recordEvent(s2, 10012, 4)
    -- 10013 是队伍状态派生：给主战队 6 个高级职业，而不是累加转职事件
    s2.actorGroups = { [0] = { name = "队伍", actors = { 100, 101, 102, 103, 104, 105 } } }
    for uid = 100, 105 do
        s2.actors[uid] = { uid = uid, name = "Adv" .. uid, props = { [C.prop.CREATURE_PROP_OCCUP] = 111 } }
    end
    ach.sync(s2)
    eq(goalStateOf(s2, 1001).status, 1, "还差 1 次 4盾任务")
    local tr2 = task.ensure(s2)
    local c3 = newCtx(s2)
    tr2.accepted[40011] = { taskId = 40011, cityId = 100, gotMonth = 1, status = 3, kind = "branch" }
    tr2.branchId = 40011
    eq(task.completeTask(c3, 40011), true, "完成第 15 个 4盾任务")
    eq(goalStateOf(s2, 1001).status, 2, "任务完成触发目标 1001 FINISHED")
    eq(#framesOf(c3, ACH, SUB_UPDATE), 1, "任务成功帧末尾补 1 条 AchievementUpdateSC")
    local lastF = c3.frames[#c3.frames]
    eq(lastF.cmd, ACH, "UpdateSC 属于 7002 模块")
    eq(lastF.sub, SUB_UPDATE, "UpdateSC 子号 1003")
    ok(canEncode(lastF.msg), "任务触发的 UpdateSC 可编码")
    -- 达标后 Take 只发一次
    local c4 = newCtx(s2)
    eq(ach.achTakeReq(c4, { goal = 1001 }), true, "达标后首次 Take 成功")
    eq(ach.achTakeReq(c4, { goal = 1001 }), false, "达标后二次 Take 拒绝")
    eq(#framesOf(c4, ACH, SUB_TAKE), 1, "Take 只发一次")
end

--------------------------------------------------------------------------------
env.section("D. trade 启航节兑换钩子：成功才计 t30012，失败与普通购买不计")
--------------------------------------------------------------------------------
do
    local function newTradeStore(res)
        local s = newStore()
        thing.ensureUser(s)
        s.user.worldTime = 100
        s.resources = {}
        for id, v in pairs(res or {}) do
            s.resources[id] = { value = v, gen = 0, lastYear = 0, curYear = 0 }
        end
        return s
    end
    -- 失败路径：材料不足
    local s = newTradeStore({ [13] = 3 })
    local ctx = newCtx(s)
    trade.shopBuyReq(ctx, { shopId = 1, itemId = 1001, num = 1, uid = 0 })
    local buySC
    for _, f in ipairs(ctx.frames) do if f.cmd == C.cmd.TRADE and f.sub == 1000 then buySC = f.msg end end
    ok(buySC and #buySC.goods == 0, "材料不足回空 goods 失败")
    eq(s.achievement and s.achievement.counters and s.achievement.counters.t30012, nil, "兑换失败不累计 t30012")

    -- 成功：4×资源13 → 3×资源11
    s.resources[13].value = 10
    local ctx2 = newCtx(s)
    trade.shopBuyReq(ctx2, { shopId = 1, itemId = 1001, num = 1, uid = 0 })
    eq(s.resources[13].value, 6, "兑换成功扣料 4")
    eq(s.resources[11].value, 3, "兑换成功入账资源 11 ×3")
    eq(s.achievement.counters.t30012, 1, "成功一次启航节交易 → t30012=1")
    local upd = framesOf(ctx2, ACH, SUB_UPDATE)
    eq(#upd, 0, "未激活成就目标时不推额外 UpdateSC")

    -- 普通装备购买不计入启航节
    local ctx3 = newCtx(s)
    trade.shopBuyReq(ctx3, { shopId = 1, itemId = 1003, num = 1, uid = 0 })
    eq(s.achievement.counters.t30012, 1, "装备购买不累计 t30012")

    -- 达标端到端：goal 3001 的 30012 目标阈值 2
    local s2 = newTradeStore({ [13] = 20, [11] = 0 })
    thing.ensureUser(s2)
    local st2 = ach.ensure(s2)
    local c2 = newCtx(s2)
    ach.recordEvent(s2, 30013, 2)
    st2.goals[1].status = 2
    st2.goals[2].status = 2
    local okS = ach.achStartReq(c2, { goal = 3001 })
    eq(okS, true, "goal 3001 Start 合法")
    castle.ensure(s2); s2.castle.buildings[4] = { level = 5, upStartTime = 0 }
    ach.sync(s2, nil)
    eq(goalStateOf(s2, 3001).status, 1, "30011/30013 达标但 30012 仍差 2 次")
    c2.frames = {}
    trade.shopBuyReq(c2, { shopId = 1, itemId = 1001, num = 1, uid = 0 })
    eq(s2.achievement.counters.t30012, 1, "第 1 次兑换 t30012=1 仍 active")
    eq(goalStateOf(s2, 3001).status, 1, "1/2 未完成")
    trade.shopBuyReq(c2, { shopId = 1, itemId = 1001, num = 1, uid = 0 })
    eq(s2.achievement.counters.t30012, 2, "第 2 次兑换 t30012=2")
    eq(goalStateOf(s2, 3001).status, 2, "达标 → FINISHED")
    -- 第 1 次兑换进度 0→1 推 1 条，第 2 次达标推 1 条（只在活跃目标真实变化时推）
    eq(#framesOf(c2, ACH, SUB_UPDATE), 2, "兑换进度变化与达标各推 1 条 UpdateSC")
    local du = framesOf(c2, ACH, SUB_UPDATE)
    eq(du[2].msg.achievement.finishedGoals[1], 3001, "最后一条 UpdateSC 携带 finishedGoals=3001")
end

--------------------------------------------------------------------------------
env.section("E. castle 钩子：建筑升级派生刷新 / 游历出发幂等累计")
--------------------------------------------------------------------------------
do
    local s = newStore()
    thing.ensureUser(s)
    thing.ensureResources(s)
    s.resources[14].value = 5000
    s.resources[15].value = 5000
    castle.ensure(s)
    s.castle.buildings[3].level = 4           -- 铁匠铺 L4 → L5 即目标 20011(阈值5)
    local st = ach.ensure(s)
    local ctx = newCtx(s)
    ach.recordEvent(s, 20012, 3)
    ach.recordEvent(s, 20013, 1)
    st.goals[1].status = 2                     -- 解锁同类别下一项 2001
    local okS = ach.achStartReq(ctx, { goal = 2001 })
    ok(okS, "goal 2001 Start 合法")
    eq(goalStateOf(s, 2001).status, 1, "铁匠铺 L4 时目标 2001 进行中")
    ctx.frames = {}
    castle.levelUpReq(ctx, { building = 3 })
    eq(castle.getLevel(s, 3), 5, "铁匠铺升级 4→5 成功")
    eq(goalStateOf(s, 2001).status, 2, "建筑升级派生目标 2001 FINISHED")
    eq(#framesOf(ctx, ACH, SUB_UPDATE), 1, "建筑升级后补 1 条 AchievementUpdateSC")
    ok(canEncode(framesOf(ctx, ACH, SUB_UPDATE)[1].msg), "建筑升级 UpdateSC 可编码")

    -- 失败分支（材料不足）不升等级、不推 UpdateSC、不改目标
    local s2 = newStore()
    thing.ensureUser(s2)
    castle.ensure(s2)
    s2.castle.buildings[3].level = 4
    s2.resources = {}
    local st2 = ach.ensure(s2)
    local c2 = newCtx(s2)
    ach.recordEvent(s2, 20012, 3)
    ach.recordEvent(s2, 20013, 1)
    st2.goals[1].status = 2
    eq(ach.achStartReq(c2, { goal = 2001 }), true, "失败用例 goal 2001 Start")
    c2.frames = {}
    castle.levelUpReq(c2, { building = 3 })
    eq(castle.getLevel(s2, 3), 4, "材料不足等级不变")
    eq(goalStateOf(s2, 2001).status, 1, "材料不足目标仍进行中")
    eq(#framesOf(c2, ACH, SUB_UPDATE), 0, "失败升级不推 UpdateSC")

    -- 游历（历练出发）t30022：真正非外出→SETOUT 才计一次
    local s3 = newStore()
    thing.ensureUser(s3)
    local c3 = newCtx(s3)
    eq(s3.achievement and s3.achievement.counters and s3.achievement.counters.t30022, nil, "初始 t30022 为 0")
    local reqOut = { teacher = 1, student = 2, region = 1, strategy = 1, month = 12 }
    castle.setOutPracticeReq(c3, reqOut)
    eq(s3.achievement.counters.t30022, 1, "首次出发 → t30022=1")
    local slot = s3.castle.practice[1] or next(s3.castle.practice)
    eq(slot.status, castle.PRACTICE_STATUS.SETOUT, "槽位进入 SETOUT")
    -- 重复 SetOut（调整已在外的队伍）不重复计数
    castle.setOutPracticeReq(c3, reqOut)
    eq(s3.achievement.counters.t30022, 1, "重复/调整出发不重复累计 t30022")
    -- 召回不算新游历
    castle.returnPracticeReq(c3, { teacher = 1, student = 2 })
    eq(s3.achievement.counters.t30022, 1, "召回不累计 t30022")
    -- 时间推进结算也不累计次数（出发时已计）
    castle.onTimeAdvanced(s3, 25, 60, nil)
    eq(s3.achievement.counters.t30022, 1, "时间结算不重复累计 t30022")
    -- 再次真正出发才 +1
    s3.user.worldTime = 61
    c3.store = s3
    castle.setOutPracticeReq(c3, reqOut)
    eq(s3.achievement.counters.t30022, 2, "结束/归途后再次出发 → t30022=2")
    -- 无教师无学生的空请求不计
    local s4 = newStore()
    thing.ensureUser(s4)
    local c4 = newCtx(s4)
    castle.setOutPracticeReq(c4, { teacher = 0, student = 0, region = 0, strategy = 0, month = 0 })
    eq(s4.achievement and s4.achievement.counters and s4.achievement.counters.t30022, nil, "空队伍出发不累计 t30022")
end

--------------------------------------------------------------------------------
env.section("F. battle 钩子：胜利派生 maxActorLevel 达标，失败/重复不触发")
--------------------------------------------------------------------------------
do
    _G.LevelUpConfig = {
        get = function(_, lv)
            if lv == 59 then return { lv = 59, exp = 10 } end
            if lv == 60 then return { lv = 60, exp = 100 } end
            return nil
        end,
    }
    local s = newStore()
    thing.ensureUser(s)
    s.role = { uid = 100 }
    s.actors[100] = { uid = 100, name = "A", props = { [C.prop.CREATURE_PROP_LVL] = 59, [C.prop.ACTOR_PROP_EXP] = 0 } }
    local st = ach.ensure(s)
    local ctx = newCtx(s)
    ach.recordEvent(s, 10021, 20)
    ach.recordEvent(s, 10022, 2)
    st.goals[1].status = 2
    eq(ach.achStartReq(ctx, { goal = 1002 }), true, "goal 1002 Start 合法")
    eq(goalStateOf(s, 1002).status, 1, "最高等级 59 < 60，目标进行中")
    s.battle = {
        endPending = true, ally = 100, participants = { 100 },
        triggerId = 101001, levelId = 101, monsterIds = { 10100 },
    }
    local dirtyN = 0
    local out = battle.tick({ store = s, store_dirty = function() dirtyN = dirtyN + 1 end })
    ok(type(out) == "table" and #out > 0, "battle.tick 返回结算帧")
    eq(s.actors[100].props[C.prop.CREATURE_PROP_LVL], 60, "胜利经验使角色升到 60 级")
    eq(goalStateOf(s, 1002).status, 2, "胜利结算后派生目标 1002 FINISHED")
    eq(dirtyN, 1, "battle.tick 仍只标脏一次")
    local found = nil
    for _, f in ipairs(out) do
        if f.cmdID == ACH and f.subID == SUB_UPDATE then found = f end
    end
    ok(found ~= nil, "结算帧末尾含 AchievementUpdateSC(7002/1003)")
    if found then
        local best = canEncode(found.msg)
        ok(best, "battle 追加的 UpdateSC 可编码")
    end
    eq(s.achievement.counters.t10011, nil, "普通战斗胜利不伪造任务盾数计数")
    eq(battle.tick({ store = s, store_dirty = function() dirtyN = dirtyN + 1 end }), nil, "同会话二次 tick 不重复结算")
    eq(dirtyN, 1, "重复 tick 不再标脏")

    -- 失败战斗：无经验更新、不推 UpdateSC、不改变活跃目标
    local s2 = newStore()
    thing.ensureUser(s2)
    s2.role = { uid = 100 }
    s2.actors[100] = { uid = 100, name = "A", props = { [C.prop.CREATURE_PROP_LVL] = 59, [C.prop.ACTOR_PROP_EXP] = 0 } }
    local st2 = ach.ensure(s2)
    local c2 = newCtx(s2)
    ach.recordEvent(s2, 10021, 20)
    ach.recordEvent(s2, 10022, 2)
    st2.goals[1].status = 2
    eq(ach.achStartReq(c2, { goal = 1002 }), true, "失败用例 goal 1002 Start")
    s2.battle = {
        endPending = true, win = false, ally = 100, participants = { 100 },
        triggerId = 101001, levelId = 101, monsterIds = { 10100 },
    }
    local out2 = battle.tick({ store = s2, store_dirty = function() end })
    local found2 = false
    for _, f in ipairs(out2 or {}) do
        if f.cmdID == ACH and f.subID == SUB_UPDATE then found2 = true end
    end
    eq(found2, false, "战斗失败不推 AchievementUpdateSC")
    eq(s2.actors[100].props[C.prop.CREATURE_PROP_LVL], 59, "战斗失败不加经验/等级")
    eq(goalStateOf(s2, 1002).status, 1, "战斗失败目标仍进行中")
end

---------------------------------------------------------------------------------
env.section("G. 10013 高级职业队员数：只算主出战组，换队/退队/转职实时重算")
---------------------------------------------------------------------------------
do
    local s = newStore()
    local st = ach.ensure(s)
    local ctx = newCtx(s)
    ok(ach.achStartReq(ctx, { goal = 1001 }), "Start goal 1001（高级职业派生）")
    s.actorGroups = {
        [0] = { name = "主战队", actors = { 100, 101, 102, 103, 104, 105 } },
        [1] = { name = "候补", actors = { 106, 107, 108 } },
    }
    for uid = 100, 108 do
        s.actors[uid] = { uid = uid, name = "J" .. uid, props = {
            [C.prop.CREATURE_PROP_OCCUP] = (uid == 105) and 110 or 111,
        } }
    end
    ach.sync(s)
    eq(st.curTargets[3].value, 5, "主战队 5 个高级职业；候补组不计入")
    s.actorGroups[0].actors = { 101, 102, 103, 104, 105 }
    ach.sync(s)
    eq(st.curTargets[3].value, 4, "退队后派生值随主战队减少")
    s.actors[104].props[C.prop.CREATURE_PROP_OCCUP] = 110
    ach.sync(s)
    eq(st.curTargets[3].value, 3, "转回二阶职业后派生值减少")
    eq(st.counters.t10013, nil, "派生目标不写 t10013 事件计数器")
end

local code = env.finish("成就业务事件埋点（v6）")
os.exit(code)
