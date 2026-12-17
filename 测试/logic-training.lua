-- logic-training.lua -- training-ground time settlement + persistence tests
--   1. every mutating training handler calls ctx.store_dirty()
--   2. onTimeAdvanced: practice SETOUT -> RETURN -> HOME, events/reward built, take grants + resets
--   3. onTimeAdvanced: nursery running -> done (student exp/stat, teacher release)
--   4. onTimeAdvanced: learn -> skill learned (skillId+lvl+1), idempotent, next level
--   5. offline big jump settles once with the scheduled months (not elapsed months)
--   6. ctx == nil safe, (ctx, old, new) ordering safe, missing castle fields safe
--   7. JSON roundtrip keeps events/reward/status
--   8. leaveReq: no frames, store_dirty called
--   9. _G.CastleConfig stub is honoured by rules()

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local Logic = require "logic.init"
local store_mod = require "data.store"
local castle = require "logic.castle"
local thing = require "logic.thing"

Logic.install()

local pass, fail = 0, 0
local function ok(cond, msg)
    if cond then pass = pass + 1
    else fail = fail + 1; print("  FAIL: " .. msg) end
end

local function newCtx(store)
    local frames = {}
    local ctx = { role = "game", store = store, frames = frames, dirty = 0 }
    ctx.respond = function(cmdID, subID, msg)
        frames[#frames + 1] = { cmd = cmdID, sub = subID, msg = msg }
    end
    ctx.parse = function() return nil end
    ctx.store_dirty = function() ctx.dirty = ctx.dirty + 1 end
    return ctx
end

local function findFrame(ctx, cmdID, subID)
    for _, f in ipairs(ctx.frames) do
        if f.cmd == cmdID and f.sub == subID then return f end
    end
    return nil
end

local function countFrames(ctx, cmdID, subID)
    local n = 0
    for _, f in ipairs(ctx.frames) do
        if f.cmd == cmdID and f.sub == subID then n = n + 1 end
    end
    return n
end

local E = C.pb.Castle
local SUB = {
    PRACTICE_OUT = E.eCastlePracticeSetOutCSC,
    PRACTICE_SET = E.eCastlePracticeSetCSC,
    PRACTICE_TAKE = E.eCastlePracticeTakeCSC,
    PRACTICE_RET = E.eCastlePracticeReturnCSC,
    NURSERY_RUN = E.eCastleNurserySetRunCSC,
    LEARN_SET = E.eCastleSetLearnSkillCSC,
}
local THING_BRUSH = C.pb.Thing.eBrushPropSC
local THING_SKILLS = C.pb.Thing.eSkillsSC or 1011
local THING_LEARN = C.pb.Thing.eLearnSkillSC or 1038

local store = store_mod.newGame()
store.user.worldTime = 25
thing.ensureResources(store)

local teacher = thing.createActor(store, { kind = "role", name = "T1", age = 40 })
local student = thing.createActor(store, { kind = "role", name = "S1", age = 16 })
local tid, sid = teacher.uid, student.uid
ok(tid and tid > 0 and sid and sid > 0, "actors created")
ok(student.props[C.prop.ACTOR_PROP_EXP] ~= nil, "actor has EXP prop after createActor")

local function expOf(actor) return tonumber(actor.props[C.prop.ACTOR_PROP_EXP]) or 0 end
local function silverOf(s)
    local u = s.user or {}
    local v = (u.props or {})[C.prop.USER_PROP_SILVER]
    if type(v) ~= "number" then v = u.silver end
    return tonumber(v) or 0
end
local function resOf(s, id)
    local r = (s.resources or {})[id]
    if type(r) == "table" then return tonumber(r.value) or 0 end
    return tonumber(r) or 0
end

--------------------------------------------------------------------------------
-- 1) store_dirty on every mutating handler
--------------------------------------------------------------------------------
local c1 = newCtx(store)
local reqT = pbwrap.new("CastlelMsg_pb", "SetNurseryTeachersCS")
reqT.teachers:append(tid)
castle.setNurseryReq(c1, reqT)
ok(c1.dirty >= 1, "setNurseryReq must call store_dirty")

local c2 = newCtx(store)
local reqS = pbwrap.new("CastlelMsg_pb", "SetNurseryStudentsCS")
reqS.students:append(sid)
castle.setNurseryStudentsReq(c2, reqS)
ok(c2.dirty >= 1, "setNurseryStudentsReq must call store_dirty")

local c3 = newCtx(store)
castle.setNurseryRunReq(c3)
ok(c3.dirty >= 1, "setNurseryRunReq must call store_dirty")
local n = store.castle.nursery
ok(n.running == 1 and n.startTime == 25 and n.endTime == 37,
    "nursery run should stamp start/end, got " .. tostring(n.startTime) .. "->" .. tostring(n.endTime))

local c4 = newCtx(store)
local reqP = pbwrap.new("CastlelMsg_pb", "SetPracticeCS")
reqP.loc = 0; reqP.teacher = tid; reqP.student = sid
castle.setPracticeReq(c4, reqP)
ok(c4.dirty >= 1, "setPracticeReq must call store_dirty")

local c5 = newCtx(store)
local reqL = pbwrap.new("CastlelMsg_pb", "SetLearnSkillCS")
reqL.loc = 0; reqL.teacher = tid; reqL.student = sid; reqL.skillId = 2101
castle.setLearnSkillReq(c5, reqL)
ok(c5.dirty >= 1, "setLearnSkillReq must call store_dirty")
ok(store.castle.learns[1].startTime == 25 and store.castle.learns[1].endTime == 31,
    "learn slot should start at now and end at now+6")
store.castle.learns[1] = nil   -- keep section 2 isolated (learn has its own section 7)

--------------------------------------------------------------------------------
-- 2) nursery: running at 25, endTime 37; settle at 37
--------------------------------------------------------------------------------
local expBefore = expOf(student)
local tExpBefore = expOf(teacher)
local c6 = newCtx(store)
local settled = castle.onTimeAdvanced(store, nil, 37, c6)
ok(settled >= 1, "nursery due at 37 should settle, got " .. tostring(settled))
ok(n.running == 0, "nursery running reset to 0")
ok(#n.teachers == 0 and #n.students == 0, "nursery lists released after done")
ok(expOf(student) == expBefore + 180, "student nursery exp +180, got " .. tostring(expOf(student) - expBefore))
ok(expOf(teacher) == tExpBefore + 60, "teacher nursery exp +60, got " .. tostring(expOf(teacher) - tExpBefore))
ok(c6.dirty >= 1, "onTimeAdvanced must store_dirty when settled")
ok(findFrame(c6, C.cmd.CASTLE, SUB.NURSERY_RUN) ~= nil, "nursery done should push UpdateNurserySC")
-- idempotent
local settled2 = castle.onTimeAdvanced(store, nil, 37, newCtx(store))
ok(settled2 == 0, "nursery must not settle twice, got " .. tostring(settled2))
ok(expOf(student) == expBefore + 180, "student exp unchanged on second advance")

--------------------------------------------------------------------------------
-- 3) practice: set out at 37 (now) for 12 months -> end 49
--------------------------------------------------------------------------------
store.user.worldTime = 37
local c7 = newCtx(store)
local reqOut = pbwrap.new("CastlelMsg_pb", "SetOutPracticeCS")
reqOut.teacher = tid; reqOut.student = sid
reqOut.region = 1; reqOut.strategy = 0; reqOut.cost = 0; reqOut.month = 12
castle.setOutPracticeReq(c7, reqOut)
ok(c7.dirty >= 1, "setOutPracticeReq must call store_dirty")
local d = store.castle.practice[1]
ok(d and d.status == 1, "practice slot status=1 after setOut")
ok(d.startTime == 37 and d.endTime == 49 and d.initialEndTime == 49,
    "practice times 37->49, got " .. tostring(d.startTime) .. "->" .. tostring(d.endTime))

-- not due yet
ok(castle.onTimeAdvanced(store, nil, 48, newCtx(store)) == 0, "practice not due at 48")
ok(d.status == 1, "still SETOUT at 48")

-- due at 49
local c8 = newCtx(store)
local n8 = castle.onTimeAdvanced(store, nil, 49, c8)
ok(n8 == 1, "practice due at 49 settles once, got " .. tostring(n8))
ok(d.status == 2, "practice status=2 (RETURN) at endTime, got " .. tostring(d.status))
ok(d.returnTime == 50, "returnTime = endTime+1, got " .. tostring(d.returnTime))
ok(d.reward and d.reward.exp == 360 and d.reward.silver == 480 and d.reward.sand == 2,
    "reward exp=360 silver=480 sand=2, got " .. tostring(d.reward and d.reward.exp)
    .. "/" .. tostring(d.reward and d.reward.silver) .. "/" .. tostring(d.reward and d.reward.sand))
ok(type(d.events) == "table" and #d.events == 7, "events = 6 EXP rows + 1 LOOT row, got " .. tostring(d.events and #d.events))
ok(d.events and d.events[1].id == 100001 and d.events[1].params[1] == 60,
    "first EXP row id=100001 exp=60")
ok(d.events and d.events[7].id == 103001 and d.events[7].params[1] == 2
    and d.events[7].params[3] == 480 and d.events[7].params[5] == 14 and d.events[7].params[6] == 2,
    "LOOT row carries silver 480 + resource 14 x2")
ok(c8.dirty >= 1, "practice settle calls store_dirty")
local pf = findFrame(c8, C.cmd.CASTLE, SUB.PRACTICE_OUT)
ok(pf ~= nil and pf.msg.practices[1].status == 2, "UpdatePracticeSC pushed with new status")
ok(pf ~= nil and #pf.msg.practices[1].events == 7, "UpdatePracticeSC carries 7 events")

-- idempotent
local c9 = newCtx(store)
ok(castle.onTimeAdvanced(store, nil, 49, c9) == 0, "practice must not settle twice")
ok(d.reward and d.reward.exp == 360, "reward unchanged after second advance")

-- JSON roundtrip while settled (status 2, events present)
local raw = store_mod.encode(store)
local back = store_mod.decode(raw)
store_mod.restoreNumericKeys(back)
ok(back.castle and back.castle.practice and back.castle.practice[1] ~= nil,
    "roundtrip keeps practice[1] numeric key")
ok(back.castle.practice[1].status == 2, "roundtrip keeps status=2")
ok(type(back.castle.practice[1].events) == "table" and #back.castle.practice[1].events == 7,
    "roundtrip keeps 7 events")
ok(back.castle.practice[1].reward and back.castle.practice[1].reward.exp == 360,
    "roundtrip keeps reward")

--------------------------------------------------------------------------------
-- 4) take: grants to student + user, resets slot, no double grant
--------------------------------------------------------------------------------
local sExp0, sSilver0, sSand0 = expOf(student), silverOf(store), resOf(store, 14)
local c10 = newCtx(store)
local reqTake = pbwrap.new("CastlelMsg_pb", "TakePracticeCS")
reqTake.teacher = tid; reqTake.student = sid
castle.takePracticeReq(c10, reqTake)
ok(expOf(student) == sExp0 + 360, "take grants student exp +360, got " .. tostring(expOf(student) - sExp0))
ok(silverOf(store) == sSilver0 + 480, "take grants silver +480, got " .. tostring(silverOf(store) - sSilver0))
ok(resOf(store, 14) == sSand0 + 2, "take grants sandstone +2, got " .. tostring(resOf(store, 14) - sSand0))
ok(d.teacher == 0 and d.student == 0 and d.status == 0, "take resets slot")
ok(c10.dirty >= 1, "takePracticeReq must call store_dirty")
ok(findFrame(c10, C.cmd.THING, THING_BRUSH) ~= nil, "take pushes brush silver/exp frame")
-- no double grant: second take must not add anything
local expAfterTake, silverAfterTake = expOf(student), silverOf(store)
local c11 = newCtx(store)
castle.takePracticeReq(c11, reqTake)
ok(expOf(student) == expAfterTake and silverOf(store) == silverAfterTake,
    "second take must not grant twice")

--------------------------------------------------------------------------------
-- 5) offline big jump: settle once with scheduled months (12), land on HOME
--------------------------------------------------------------------------------
local c12 = newCtx(store)
local reqSet = pbwrap.new("CastlelMsg_pb", "SetPracticeCS")
reqSet.loc = 0; reqSet.teacher = tid; reqSet.student = sid
castle.setPracticeReq(c12, reqSet)
local reqOut2 = pbwrap.new("CastlelMsg_pb", "SetOutPracticeCS")
reqOut2.teacher = tid; reqOut2.student = sid; reqOut2.region = 1; reqOut2.strategy = 0
reqOut2.cost = 0; reqOut2.month = 12
store.user.worldTime = 49
castle.setOutPracticeReq(newCtx(store), reqOut2)
ok(d.endTime == 61, "second out 49->61, got " .. tostring(d.startTime) .. "->" .. tostring(d.endTime))
local c13 = newCtx(store)
local n13 = castle.onTimeAdvanced(store, nil, 500, c13)
ok(n13 == 1, "big jump settles once")
ok(d.status == 3, "big jump lands directly on HOME(3), got " .. tostring(d.status))
ok(d.reward and d.reward.exp == 360, "big jump exp uses scheduled 12 months, got " .. tostring(d.reward and d.reward.exp))

--------------------------------------------------------------------------------
-- 6) ctx=nil / (ctx, old, new) ordering / missing castle table
--------------------------------------------------------------------------------
store.user.worldTime = 500
-- ctx-first ordering with a fresh due practice
local c14 = newCtx(store)
castle.setPracticeReq(c14, reqSet)
local reqOut3 = pbwrap.new("CastlelMsg_pb", "SetOutPracticeCS")
reqOut3.teacher = tid; reqOut3.student = sid; reqOut3.month = 6
castle.setOutPracticeReq(c14, reqOut3)
ok(d.endTime == 506, "third out 500->506, got " .. tostring(d.endTime))
local c15 = newCtx(store)
local n15 = castle.onTimeAdvanced(c15, nil, 506)
ok(n15 >= 1 and d.status == 2, "ctx-first ordering settles practice, got " .. tostring(n15) .. "/" .. tostring(d.status))

-- ctx nil: must not error, must still mutate
local c16 = newCtx(store)
castle.setPracticeReq(c16, reqSet)
local reqOut4 = pbwrap.new("CastlelMsg_pb", "SetOutPracticeCS")
reqOut4.teacher = tid; reqOut4.student = sid; reqOut4.month = 6
castle.setOutPracticeReq(c16, reqOut4)
store.user.worldTime = 506
local n16 = castle.onTimeAdvanced(store, nil, 506, nil)
ok(n16 == 1 and d.status == 2, "ctx=nil settles without frames, got " .. tostring(n16))
store.user.worldTime = 507
-- newTime nil falls back to store.user.worldTime (507 -> HOME)
local n17 = castle.onTimeAdvanced(store, nil, nil, nil)
ok(n17 == 1 and d.status == 3, "nil newTime falls back to store time, got " .. tostring(n17) .. "/" .. tostring(d.status))

--------------------------------------------------------------------------------
-- 7) learn: set at 600 -> due at 606 -> skill 2102, lvl 1; then 2103 at 612
--------------------------------------------------------------------------------
store.user.worldTime = 600
local c17 = newCtx(store)
local reqL1 = pbwrap.new("CastlelMsg_pb", "SetLearnSkillCS")
reqL1.loc = 0; reqL1.teacher = tid; reqL1.student = sid; reqL1.skillId = 2101
castle.setLearnSkillReq(c17, reqL1)
local ld = store.castle.learns[1]
ok(ld.startTime == 600 and ld.endTime == 606 and ld.lvl == 0,
    "learn starts lvl0 600->606, got " .. tostring(ld.lvl) .. " " .. tostring(ld.startTime) .. "->" .. tostring(ld.endTime))
-- not due yet
ok(castle.onTimeAdvanced(store, nil, 605, newCtx(store)) == 0, "learn not due at 605")
local c18 = newCtx(store)
local n18 = castle.onTimeAdvanced(store, nil, 606, c18)
ok(n18 == 1, "learn due at 606 settles, got " .. tostring(n18))
ok(ld.lvl == 1, "learn lvl 1 after 6 months, got " .. tostring(ld.lvl))
ok(ld.startTime == 0, "learn startTime cleared")
local has2102, has2103 = false, false
for _, v in ipairs(student.skills or {}) do
    if v == 2102 then has2102 = true end
    if v == 2103 then has2103 = true end
end
ok(has2102, "student learned skill 2102 (skillId+lvl+1)")
ok(not has2103, "student must not know 2103 yet")
ok(findFrame(c18, C.cmd.THING, THING_SKILLS) ~= nil, "learn pushes SkillsSC")
ok(findFrame(c18, C.cmd.THING, THING_LEARN) ~= nil, "learn pushes LearnSkillSC")
-- idempotent
local n19 = castle.onTimeAdvanced(store, nil, 606, newCtx(store))
ok(n19 == 0 and ld.lvl == 1, "learn must not settle twice")
local cnt2102 = 0
for _, v in ipairs(student.skills or {}) do if v == 2102 then cnt2102 = cnt2102 + 1 end end
ok(cnt2102 == 1, "skill 2102 stored once")

-- next level: re-set at 606 -> lvl starts at learned level 1, learns 2103 in 6 months
store.user.worldTime = 606
local c20 = newCtx(store)
local reqL2 = pbwrap.new("CastlelMsg_pb", "SetLearnSkillCS")
reqL2.loc = 0; reqL2.teacher = tid; reqL2.student = sid; reqL2.skillId = 2101
castle.setLearnSkillReq(c20, reqL2)
ok(ld.lvl == 1 and ld.startTime == 606 and ld.endTime == 612,
    "second learn starts at lvl1 606->612, got lvl=" .. tostring(ld.lvl) .. " " .. tostring(ld.startTime) .. "->" .. tostring(ld.endTime))
castle.onTimeAdvanced(store, nil, 612, newCtx(store))
local hasNext = false
for _, v in ipairs(student.skills or {}) do if v == 2103 then hasNext = true end end
ok(ld.lvl == 2 and hasNext, "second learn grants 2103 at lvl 2")

--------------------------------------------------------------------------------
-- 8) leaveReq: no frames, store_dirty
--------------------------------------------------------------------------------
local c21 = newCtx(store)
castle.leaveReq(c21, pbwrap.new("CastlelMsg_pb", "CastleLeaveCS"))
ok(#c21.frames == 0, "leaveReq must not push frames")
ok(c21.dirty >= 1, "leaveReq must call store_dirty")

--------------------------------------------------------------------------------
-- 9) _G.CastleConfig stub drives rules()
--------------------------------------------------------------------------------
local saved = _G.CastleConfig
_G.CastleConfig = { datebase = { train = {
    practice = { unitTime = 24, maxTime = 48 },
    learn = { learnTime = 3 },
    nursery = { learnTime = 9 },
} } }
local R = castle.rules()
ok(R.practiceMonths == 24 and R.practiceMaxMonths == 48 and R.learnMonths == 3 and R.nurseryMonths == 9,
    "rules() honours _G.CastleConfig stub, got " .. tostring(R.practiceMonths) .. "/"
    .. tostring(R.practiceMaxMonths) .. "/" .. tostring(R.learnMonths) .. "/" .. tostring(R.nurseryMonths))
_G.CastleConfig = saved

-- 10) missing castle table is rebuilt by onTimeAdvanced
local bare = store_mod.newGame()
bare.castle = nil
local nb = castle.onTimeAdvanced(bare, nil, 9999, nil)
ok(nb == 0, "missing castle table settles nothing")
ok(type(bare.castle) == "table" and type(bare.castle.practice) == "table",
    "onTimeAdvanced rebuilds castle tables")

print(string.format("logic-training: pass=%d fail=%d", pass, fail))
if fail > 0 then os.exit(1) end
