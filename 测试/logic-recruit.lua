-- logic-recruit.lua —— 酒馆招募 / 水晶招募 / 解雇（logic/recruit.lua）离线单测
--
-- 覆盖点：
--   1. RecruitOpenCS → RecruitOpenSC：cityId 回显、heros 数、idx 连续 1..N、
--      age 是「月」、descent.descents[].partId 非空、cost>0
--   2. RecruitSelectCS(银币, idx)：先扣银币 + 刷 USER_PROP_SILVER；
--      帧序必须是 CreateActorSC → GetDescentSC → ActorPartSC(ADD) → RecruitSelectSC；
--      新角色落在 store.actors 且 CAREER_STATUS=4(可入队)、BORN_MONTH 正确、
--      派生属性与六维一致；uid 与 RecruitSelectSC.uid 相同
--   3. 抽走的英雄从池子消失，再开列表 idx 重排为 1..N（客户端按 idx 当列表 id）
--   4. 银币不足 → eErrNotEnoughSilver 且不建角色、不扣钱；idx 越界 → eErrNullObject
--   5. 水晶招募（useCrystal=true, idx=0）：扣 100 水晶、datas[42] -1、
--      补 DataRefreshSC、建角色成功；次数为 0 → 失败；水晶不足 → 失败
--   6. LaidOffActorCS：CAREER_STATUS→8(eLaidOff) + ThingBrushPropsMsgSC 刷该属性 +
--      ActorPartSC(op=2 REMOVE) + LaidOffActorSC(eErrOK)；主角不能解雇；重复解雇失败
--   7. MakeChildCS → MakeChildSC（errCode=eOperationWrong，childUid=0）

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local Logic = require "logic.init"
local store_mod = require "data.store"
local recruit = require "logic.recruit"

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

local function findFrame(ctx, cmd, sub)
    local out = {}
    for _, f in ipairs(ctx.frames) do
        if f.cmd == cmd and f.sub == sub then out[#out + 1] = f end
    end
    return out
end

local store = store_mod.newGame()
store.account = { userId = 10001 }
store.user = nil
local Thing = require "logic.thing"
local user = Thing.ensureUser(store)
user.worldTime = 25
user.props[C.prop.USER_PROP_TIME] = 25
local role = Thing.commitRole(store, "测试主角")
store.role.uid = role.uid
store.role.created = true
local silver0 = user.silver
local crystal0 = user.crystal

--------------------------------------------------------------------------------
-- 1) RecruitOpenCS → RecruitOpenSC
--------------------------------------------------------------------------------
local ctx = newCtx(store)
local req = pbwrap.new("RecruitMsg_pb", "RecruitOpenCS")
req.cityId = 3
req.update = false
recruit.openReq(ctx, req)

local opens = findFrame(ctx, C.cmd.RECRUIT, C.pb.Recruit.eRecruitOpenSC)
ok(#opens == 1, "必须回 1 帧 RecruitOpenSC（cmd=3004）")
local sc = opens[1] and opens[1].msg
ok(sc and sc.errCode == C.pb.Err.eErrOK, "errCode 必须是 eErrOK")
ok(sc and sc.cityId == 3, "cityId 要回显 3")
ok(sc and #sc.heros == recruit.HERO_SLOTS, "heros 数量 = HERO_SLOTS(6)")

local idxSeq, ageOk, partOk, costOk = true, true, true, true
for i = 1, #(sc and sc.heros or {}) do
    local h = sc.heros[i]
    if h.idx ~= i then idxSeq = false end
    if not (h.age and h.age >= 12 * 12) then ageOk = false end
    if not (h.cost and h.cost > 0) then costOk = false end
    if h.canRecruit ~= true then idxSeq = false end
    local anyPart = false
    for _, dp in ipairs(h.descent and h.descent.descents or {}) do
        if dp.partId and dp.partId > 0 then anyPart = true end
    end
    if not anyPart then partOk = false end
end
ok(idxSeq, "idx 必须 1..N 连续且 canRecruit=true")
ok(ageOk, "age 必须是月（>=144）")
ok(costOk, "cost 必须 > 0")
ok(partOk, "descent.descents[].partId 必须非空（头像/立绘要）")
ok(store.datas[recruit.DAILY_DATA_ID] == recruit.DAILY_LIMIT, "DataPart 42 要补成每日上限 50")
ok(#findFrame(ctx, C.cmd.THING, C.pb.Thing.eDataRefreshSC) >= 1, "首次补 42 要顺带一帧 DataRefreshSC")

local firstHero = sc.heros[1]
local firstCost = firstHero.cost
local firstIdx = firstHero.idx

--------------------------------------------------------------------------------
-- 2) RecruitSelectCS(银币)
--------------------------------------------------------------------------------
ctx = newCtx(store)
req = pbwrap.new("RecruitMsg_pb", "RecruitSelectCS")
req.useCrystal = false
req.idx = firstIdx
recruit.selectReq(ctx, req)

local sels = findFrame(ctx, C.cmd.RECRUIT, C.pb.Recruit.eRecruitSelectSC)
ok(#sels == 1, "必须回 1 帧 RecruitSelectSC")
local sel = sels[1] and sels[1].msg
ok(sel and sel.errCode == C.pb.Err.eErrOK, "招募应成功 eErrOK")
local newUid = sel and sel.uid or 0
ok(newUid > 0, "RecruitSelectSC.uid 必须 > 0")
ok(store.actors[newUid] ~= nil, "store.actors 里要有新角色")

-- 帧序：CreateActorSC → GetDescentSC → ActorPartSC → RecruitSelectSC
local order = {}
for _, f in ipairs(ctx.frames) do
    if f.cmd == C.cmd.THING and f.sub == C.pb.Thing.eCreateActorSC then order[#order + 1] = "create" end
    if f.cmd == C.cmd.THING and f.sub == C.pb.Thing.eGetDescentCSC then order[#order + 1] = "descent" end
    if f.cmd == C.cmd.THING and f.sub == C.pb.Thing.eActorPartSC then order[#order + 1] = "part" end
    if f.cmd == C.cmd.RECRUIT and f.sub == C.pb.Recruit.eRecruitSelectSC then order[#order + 1] = "select" end
end
ok(table.concat(order, ",") == "create,descent,part,select",
    "帧序应为 create,descent,part,select，实际: " .. table.concat(order, ","))

local actor = store.actors[newUid]
local ap = actor and actor.props
ok(ap and ap[C.prop.ACTOR_PROP_CAREER_STATUS] == C.CAREER.WAIT_JOIN, "新角色 CAREER_STATUS=4（可入队）")
ok(ap and ap[C.prop.ACTOR_PROP_BORN_MONTH] == 25 - firstHero.age, "BORN_MONTH = now - ageMonths")
ok(ap and ap[C.prop.CREATURE_PROP_LVL] == firstHero.level, "LVL 与列表一致")
ok(ap and ap[C.prop.CREATURE_PROP_OCCUP] == firstHero.job, "OCCUP 与列表一致")
ok(ap and ap[C.prop.CREATURE_PROP_PATK] == (ap[C.prop.CREATURE_PROP_STR] or 0) * 2, "PATK 应=STR*2")
ok(ap and ap[C.prop.CREATURE_PROP_HP_MAX] == ap[C.prop.CREATURE_PROP_HP], "HP_MAX 应=HP")
ok(ap and (ap[C.prop.CREATURE_PROP_HP_MAX] or 0) > 40, "HP 不应是模板默认值")
ok(actor and actor.descent and #actor.descent.partIds > 0, "新角色要有血统 partIds")

ok(user.silver == silver0 - firstCost, "银币应扣掉 cost")
ok(user.props[C.prop.USER_PROP_SILVER] == silver0 - firstCost, "props 里的银币要同步")
local silverBrushes = 0
for _, f in ipairs(findFrame(ctx, C.cmd.THING, C.pb.Thing.eBrushPropSC)) do
    if f.msg.propID == C.prop.USER_PROP_SILVER
        and f.msg.intValue == silver0 - firstCost then
        silverBrushes = silverBrushes + 1
    end
end
ok(silverBrushes == 1, "必须推 1 帧 USER_PROP_SILVER 属性刷")
ok(#store.recruit.heroes == recruit.HERO_SLOTS - 1, "招募成功后池子少 1 人")

--------------------------------------------------------------------------------
-- 3) 池子重排 + 越界
--------------------------------------------------------------------------------
ctx = newCtx(store)
req = pbwrap.new("RecruitMsg_pb", "RecruitOpenCS")
req.cityId = 3
req.update = false
recruit.openReq(ctx, req)
local sc2 = findFrame(ctx, C.cmd.RECRUIT, C.pb.Recruit.eRecruitOpenSC)[1].msg
local seq2 = true
for i = 1, #sc2.heros do if sc2.heros[i].idx ~= i then seq2 = false end end
ok(#sc2.heros == recruit.HERO_SLOTS - 1 and seq2, "重开列表：人数少 1 且 idx 重排为 1..N")

ctx = newCtx(store)
req = pbwrap.new("RecruitMsg_pb", "RecruitSelectCS")
req.useCrystal = false
req.idx = 99
recruit.selectReq(ctx, req)
local bad = findFrame(ctx, C.cmd.RECRUIT, C.pb.Recruit.eRecruitSelectSC)[1].msg
ok(bad.errCode == C.pb.Err.eErrNullObject, "idx 越界应回 eErrNullObject")
ok(store.actors[newUid] ~= nil and #store.recruit.heroes == recruit.HERO_SLOTS - 1, "越界不能改存档")

--------------------------------------------------------------------------------
-- 4) 银币不足
--------------------------------------------------------------------------------
local poorHero = store.recruit.heroes[1]
store.user.silver = 1
store.user.props[C.prop.USER_PROP_SILVER] = 1
ctx = newCtx(store)
req = pbwrap.new("RecruitMsg_pb", "RecruitSelectCS")
req.useCrystal = false
req.idx = 1
recruit.selectReq(ctx, req)
local poor = findFrame(ctx, C.cmd.RECRUIT, C.pb.Recruit.eRecruitSelectSC)[1].msg
ok(poor.errCode == C.pb.Err.eErrNotEnoughSilver, "银币不足应回 eErrNotEnoughSilver")
ok(store.user.silver == 1 and #store.recruit.heroes == recruit.HERO_SLOTS - 1,
    "钱不够不能扣钱、不能抽走英雄")
ok(poorHero ~= nil, "（占位）")

-- 把钱补回来
store.user.silver = silver0
store.user.props[C.prop.USER_PROP_SILVER] = silver0

--------------------------------------------------------------------------------
-- 5) 水晶招募
--------------------------------------------------------------------------------
local crystalBefore = store.user.crystal
local leftBefore = store.datas[recruit.DAILY_DATA_ID]
ctx = newCtx(store)
req = pbwrap.new("RecruitMsg_pb", "RecruitSelectCS")
req.useCrystal = true
req.idx = 0
recruit.selectReq(ctx, req)
local csel = findFrame(ctx, C.cmd.RECRUIT, C.pb.Recruit.eRecruitSelectSC)[1].msg
ok(csel.errCode == C.pb.Err.eErrOK, "水晶招募应成功")
ok(csel.uid > 0 and store.actors[csel.uid] ~= nil, "水晶招募也要建出角色")
ok(store.user.crystal == crystalBefore - recruit.CRYSTAL_COST, "应扣 100 水晶")
ok(store.user.props[C.prop.USER_PROP_CRYSTAL] == crystalBefore - recruit.CRYSTAL_COST,
    "props 水晶要同步")
ok(store.datas[recruit.DAILY_DATA_ID] == leftBefore - 1, "42 号 DataPart 应 -1")
ok(#findFrame(ctx, C.cmd.THING, C.pb.Thing.eDataRefreshSC) == 1, "要补 1 帧 DataRefreshSC")
local cAct = store.actors[csel.uid]
ok(cAct and cAct.props[C.prop.ACTOR_PROP_CAREER_STATUS] == C.CAREER.WAIT_JOIN,
    "水晶角色要可入队")

-- 次数用完
store.datas[recruit.DAILY_DATA_ID] = 0
ctx = newCtx(store)
req = pbwrap.new("RecruitMsg_pb", "RecruitSelectCS")
req.useCrystal = true
req.idx = 0
recruit.selectReq(ctx, req)
local c0 = findFrame(ctx, C.cmd.RECRUIT, C.pb.Recruit.eRecruitSelectSC)[1].msg
ok(c0.errCode ~= C.pb.Err.eErrOK, "次数为 0 时水晶招募必须失败")

-- 水晶不足
store.datas[recruit.DAILY_DATA_ID] = 5
store.user.crystal = 10
store.user.props[C.prop.USER_PROP_CRYSTAL] = 10
ctx = newCtx(store)
recruit.selectReq(ctx, req)
local cb = findFrame(ctx, C.cmd.RECRUIT, C.pb.Recruit.eRecruitSelectSC)[1].msg
ok(cb.errCode ~= C.pb.Err.eErrOK, "水晶不足必须失败")
ok(store.user.crystal == 10 and store.datas[recruit.DAILY_DATA_ID] == 5, "失败不能扣次数/水晶")
store.user.crystal = crystal0
store.user.props[C.prop.USER_PROP_CRYSTAL] = crystal0

--------------------------------------------------------------------------------
-- 6) 解雇
--------------------------------------------------------------------------------
ctx = newCtx(store)
req = pbwrap.new("RecruitMsg_pb", "LaidOffActorCS")
req.actorUid = newUid
recruit.laidOffReq(ctx, req)

local lsc = findFrame(ctx, C.cmd.RECRUIT, C.pb.Recruit.eLaidOffActorSC)[1].msg
ok(lsc.errCode == C.pb.Err.eErrOK, "解雇应成功")
ok(store.actors[newUid].props[C.prop.ACTOR_PROP_CAREER_STATUS] == C.CAREER.LAID_OFF,
    "CAREER_STATUS 应变成 8(eLaidOff)")

local brushFrame
for _, f in ipairs(findFrame(ctx, C.cmd.THING, C.pb.Thing.eBrushPropsSC)) do
    if f.msg.uid == newUid
        and f.msg.propID and f.msg.propID[1] == C.prop.ACTOR_PROP_CAREER_STATUS
        and f.msg.intValue and f.msg.intValue[1] == C.CAREER.LAID_OFF then
        brushFrame = f
    end
end
ok(brushFrame ~= nil, "必须推 ThingBrushPropsMsgSC{CAREER_STATUS=8}")
local partFrame
for _, f in ipairs(findFrame(ctx, C.cmd.THING, C.pb.Thing.eActorPartSC)) do
    if f.msg.op == C.OPERATE.REMOVE and f.msg.uids and f.msg.uids[1] == newUid then
        partFrame = f
    end
end
ok(partFrame ~= nil, "必须推 ActorPartSC{op=2, uids={uid}} 摘角色")
ok(store.actors[newUid] ~= nil, "解雇不删 store.actors（血统/编队还引用）")

-- 重复解雇
ctx = newCtx(store)
recruit.laidOffReq(ctx, req)
local l2 = findFrame(ctx, C.cmd.RECRUIT, C.pb.Recruit.eLaidOffActorSC)[1].msg
ok(l2.errCode ~= C.pb.Err.eErrOK, "重复解雇应失败")

-- 主角不能解雇
ctx = newCtx(store)
req = pbwrap.new("RecruitMsg_pb", "LaidOffActorCS")
req.actorUid = store.role.uid
recruit.laidOffReq(ctx, req)
local l3 = findFrame(ctx, C.cmd.RECRUIT, C.pb.Recruit.eLaidOffActorSC)[1].msg
ok(l3.errCode ~= C.pb.Err.eErrOK, "主角不能被解雇")

-- 不存在 uid
ctx = newCtx(store)
req = pbwrap.new("RecruitMsg_pb", "LaidOffActorCS")
req.actorUid = 99999
recruit.laidOffReq(ctx, req)
local l4 = findFrame(ctx, C.cmd.RECRUIT, C.pb.Recruit.eLaidOffActorSC)[1].msg
ok(l4.errCode == C.pb.Err.eErrNullObject, "不存在的 uid 回 eErrNullObject")

--------------------------------------------------------------------------------
-- 7) MakeChildCS
--------------------------------------------------------------------------------
ctx = newCtx(store)
req = pbwrap.new("RecruitMsg_pb", "MakeChildCS")
req.maleUid = 1
req.femaleUid = 2
recruit.makeChildReq(ctx, req)
local mc = findFrame(ctx, C.cmd.RECRUIT, C.pb.Recruit.eMakeChildSC)[1]
ok(mc ~= nil, "必须回 MakeChildSC")
ok(mc and mc.msg.errCode == C.pb.Err.eOperationWrong, "离线版生育应回 eOperationWrong")
ok(mc and mc.msg.childUid == 0, "childUid 必须 0")

--------------------------------------------------------------------------------
-- 8) 路由是否合并进 init.ROUTES
--------------------------------------------------------------------------------
local routed = {}
for _, r in ipairs(Logic.ROUTES or {}) do
    if r[1] == C.cmd.RECRUIT then routed[r[2]] = true end
end
ok(routed[C.pb.Recruit.eRecruitOpenCS] and routed[C.pb.Recruit.eRecruitSelectCS]
    and routed[C.pb.Recruit.eMakeChildCS] and routed[C.pb.Recruit.eLaidOffActorCS],
    "4 条招募路由必须并进 init.ROUTES")

--------------------------------------------------------------------------------
-- 9) 换月自动重掷 + 42 重置
--------------------------------------------------------------------------------
store.user.worldTime = 26
store.user.props[C.prop.USER_PROP_TIME] = 26
store.datas[recruit.DAILY_DATA_ID] = 0
ctx = newCtx(store)
req = pbwrap.new("RecruitMsg_pb", "RecruitOpenCS")
req.cityId = 3
req.update = false
recruit.openReq(ctx, req)
local sc3 = findFrame(ctx, C.cmd.RECRUIT, C.pb.Recruit.eRecruitOpenSC)[1].msg
ok(#sc3.heros == recruit.HERO_SLOTS, "换月后英雄池重掷满 6 人")
ok(store.datas[recruit.DAILY_DATA_ID] == recruit.DAILY_LIMIT, "换月后 42 号重置为 50")

print(string.format("[logic-recruit] pass=%d fail=%d", pass, fail))
if fail > 0 then os.exit(1) end

