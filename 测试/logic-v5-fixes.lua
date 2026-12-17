--------------------------------------------------------------------------------
-- logic-v5-fixes.lua —— v5 共享层修复回归（纯 LuaJIT，不启动 Cocos）
--
-- 覆盖：
--   A. 心跳必须调用 task.tick；传给它的代理具备 role/store/store_dirty/respond，
--      代理发出的响应帧进入同一批心跳回包；tick 抛错不能拖垮心跳。
--   B. 关注编队(FOLLOW_GROUP_ID=15) 单元素 ±uid 增量合并、去重、删除、空名保留；
--      多元素全量下发仍正常；负数绝不落盘；其它编队保持覆盖语义。
--
-- 运行：powershell -NoProfile -ExecutionPolicy Bypass -File 测试/logic-run.ps1 -Filter v5-fixes
--------------------------------------------------------------------------------

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local pbwrap = require "logic.pbwrap"
local Logic  = require "logic.init"
local Store  = require "data.store"
local C      = require "logic.const"
local thing  = require "logic.thing"

Logic.install()

env.section("A. 心跳自动推进任务（task.tick 接线）")

local savedTask = package.loaded["logic.task"]
local tickCalls = 0
local lastTickCtx = nil
local fakeResult
package.loaded["logic.task"] = {
    tick = function(ctx)
        tickCalls = tickCalls + 1
        lastTickCtx = ctx
        if fakeResult == "explode" then error("synthetic task tick failure") end
        -- 模拟任务完成发出的真实 protobuf 帧：CreateActorGroupSC 仅作为可解码载体。
        local m = pbwrap.new("ThingMsg_pb", "CreateActorGroupSC")
        m.errCode = (C.pb.Err and C.pb.Err.eErrOK) or 1
        m.groupId = 15
        m.name = "task-tick-frame"
        m.actorIds:append(4242)
        ctx.respond(C.cmd.THING, C.pb.Thing.eCreateActorGroupCSC, m)
        if type(ctx.store_dirty) == "function" then ctx.store_dirty() end
        return 1
    end,
}

local store = Store.newGame()
Store.setCurrent(store)
local dirty = 0
local function opts()
    return { store = store, store_dirty = function() dirty = dirty + 1 end }
end

local hb = C.pb.Game.HeartBeat()
hb.heart = 1
local fr = Logic.handleFrame("game", C.cmd.GAME, C.pb.Game.eHeartBeat, hb:SerializeToString(), opts())
env.eq(tickCalls, 1, "心跳调用 task.tick 恰好一次")
env.ok(lastTickCtx ~= nil and lastTickCtx.store == store, "task.tick 收到存档 store")
env.ok(type(lastTickCtx.respond) == "function", "task.tick 收到 respond 回调")
env.ok(type(lastTickCtx.store_dirty) == "function", "task.tick 收到 store_dirty 回调")
env.eq(lastTickCtx.role, "game", "task.tick 代理 role=game")
local foundTickFrame, tickFrame
for _, f in ipairs(fr) do
    if f.cmdID == C.cmd.THING and f.subID == C.pb.Thing.eCreateActorGroupCSC then
        local dec = pbwrap.decode("ThingMsg_pb", "CreateActorGroupSC", f.data)
        if dec.name == "task-tick-frame" then foundTickFrame = dec; tickFrame = f end
    end
end
env.ok(foundTickFrame ~= nil and tickFrame ~= nil, "task.tick 响应帧被序列化并进入心跳回包")
env.eq(foundTickFrame and foundTickFrame.groupId, 15, "回包帧内容可由客户端 protobuf 解码")
env.ok(dirty >= 1, "task.tick 调用 store_dirty 触发落盘")

local before = tickCalls
fakeResult = "explode"
local okRun, frErr = pcall(Logic.handleFrame, "game", C.cmd.GAME, C.pb.Game.eHeartBeat, hb:SerializeToString(), opts())
env.ok(okRun and type(frErr) == "table", "task.tick 抛错被隔离，心跳仍返回帧数组")
env.eq(tickCalls, before + 1, "即使前次抛错，下一次心跳仍会尝试推进任务")
env.ok(tostring(fakeResult):find("explode") ~= nil, "异常场景夹具生效")
fakeResult = nil
if savedTask ~= nil then package.loaded["logic.task"] = savedTask else package.loaded["logic.task"] = nil end

env.section("B. 关注编队(15) 单元素 ±uid 增量")

local function sendGroup(gid, name, ids)
    local req = C.pb.Thing.CreateActorGroupCS()
    req.name = name
    req.groupId = gid
    for _, uid in ipairs(ids) do req.actorIds:append(uid) end
    local frames = Logic.handleFrame("game", C.cmd.THING, C.pb.Thing.eCreateActorGroupCSC,
        pbwrap.encode(req), opts())
    local out = {}
    for _, f in ipairs(frames) do
        if f.cmdID == C.cmd.THING and f.subID == C.pb.Thing.eCreateActorGroupCSC then
            local dec = pbwrap.decode("ThingMsg_pb", "CreateActorGroupSC", f.data)
            for _, uid in ipairs(dec.actorIds or {}) do out[#out + 1] = uid end
            return dec, out
        end
    end
    return nil, out
end

local function stored(gid)
    local g = (store.actorGroups or {})[gid]
    return g and g.actors or nil
end

local r1, ids1 = sendGroup(15, "随身", { 2 })
env.eq(r1 and r1.name, "", "单元素首次关注：回包保持增量协议（原样回 uid）")
env.eq((store.actorGroups[15] or {}).name, "随身", "单元素首次关注：队名写入服务端缓存")
env.eq(#ids1, 1, "首次全量：包含 uid2")
env.eq(ids1[1], 2, "首次全量：uid2 正确")

local r2, ids2 = sendGroup(15, "", { 5 })
env.eq(#ids2, 1, "追加 +5 回包保持单元素增量")
env.eq(ids2[1], 5, "追加 +5 回包值")
env.eq(#stored(15), 2, "服务端合并保存 2 人，不覆盖")
env.eq(stored(15)[1], 2, "旧成员 2 保留且有序")
env.eq(stored(15)[2], 5, "新成员 5 追加")
env.eq((store.actorGroups[15]).name, "随身", "空名字不清掉旧队名")

local r3, ids3 = sendGroup(15, "", { 5 })
env.eq(#ids3, 1, "重复 +5 仍回单元素")
env.eq(#stored(15), 2, "重复关注不产生重复成员")
env.eq(stored(15)[2], 5, "重复关注成员顺序稳定")

local r4, ids4 = sendGroup(15, "", { -2 })
env.eq(#ids4, 1, "取消 -2 回单元素增量")
env.eq(ids4[1], -2, "取消回包保留负数以命中客户端 removeFollowActor")
env.eq(#stored(15), 1, "取消后仅剩 5")
env.eq(stored(15)[1], 5, "取消目标后剩余成员正确")

local r5, ids5 = sendGroup(15, "", { -999 })
env.eq(ids5[1], -999, "取消不存在成员仍回增量")
env.eq(#stored(15), 1, "取消不存在成员不改集合")

-- 负数落盘防线：直接做一次其余方向的验证，确保存档中不出现负 uid。
local r6, ids6 = sendGroup(15, "新名", { 7, 8 })
env.eq(#ids6, 2, "多元素下发回全量")
env.eq(#stored(15), 2, "多元素下发替换为 7,8")
env.eq(stored(15)[1], 7, "全量第一人")
env.eq(stored(15)[2], 8, "全量第二人")
env.eq((store.actorGroups[15]).name, "新名", "多元素下发可更新队名")

local r7, ids7 = sendGroup(15, "", { 0 })
env.ok(r7 ~= nil and (#ids7 == 1 and ids7[1] == 0), "0 原样回包，不崩溃")
env.eq(#stored(15), 2, "0 不会加入或覆盖关注名单")

-- 非 15 编队保持原有覆盖语义。
sendGroup(8, "训练", { 2, 3 })
sendGroup(8, "训练", { 3 })
env.eq(#stored(8), 1, "其它编队仍按全量覆盖")
env.eq(stored(8)[1], 3, "其它编队成员正确")

for gid, g in pairs(store.actorGroups or {}) do
    for _, uid in ipairs(g.actors or {}) do
        env.ok(uid > 0, string.format("编队 %s 成员 uid>0（实际 %s）", tostring(gid), tostring(uid)))
    end
end

env.ok(type(thing.createActorGroupReq) == "function", "thing 模块导出处理器")

local code = env.finish("v5 共享层修复：心跳任务调度 / 关注编队增量")
os.exit(code)
