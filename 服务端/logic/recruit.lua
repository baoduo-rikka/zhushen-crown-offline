--------------------------------------------------------------------------------
-- logic/recruit.lua —— 酒馆招募（银币 / 水晶）+ 解雇 + 生育占位（离线版）
--
-- 协议（RecruitMsg_pb，cmdID=3004 eRecruitMsg）：
--   RecruitOpenCS{cityId, update}     → RecruitOpenSC{errCode, errDescription, cityId, heros[]}
--   RecruitSelectCS{useCrystal, idx}  → [扣费帧] + CreateActorSC + GetDescentSC + ActorPartSC
--                                       + RecruitSelectSC{errCode, errDescription, uid}
--   LaidOffActorCS{actorUid}          → ThingBrushPropsMsgSC + ActorPartSC(op=REMOVE) + LaidOffActorSC
--   MakeChildCS{maleUid, femaleUid}   → MakeChildSC（离线版不开放生育，直接回错误码）
--
-- 【客户端事实（反编译核对过，别凭感觉改）】
--   1) RunGameState.dec:1624-1652 解 RecruitOpenSC 时把 RecruitActor.age（单位=月）
--      除以 12 存成年，并且 actor.id = v.idx —— idx 必须是 1..N 连续小整数，列表项 id
--      与回传 RecruitSelectCS.idx 都用它（RecruitWnd:updateItem 里 sureBtn:setTag(v.id)）。
--   2) RecruitWnd 只渲染 canRecruit 的项；cost 是银币价，银币不够时按钮置灰
--      （dataPart 的 USER_PROP_SILVER >= v.cost）。
--   3) 水晶招募：按钮只看两件事——
--        dataPart:getValue(42) > 0（DataPropID.DATA_CRYSTAL_RECRUIT_NUM_U_D）
--        and UIRewardHelper.checkCostEnough(当前月 tavern 配置的 crystalCost 奖励)
--      点击固定发 RecruitSelectCS{useCrystal=true, idx=0}。
--      改完 42 必须发 DataRefreshSC，否则客户端还拿着旧值。
--   4) RecruitSelectSC 成功后客户端立刻
--        GameApp.thingTable_:getThing(ret.uid)  → 弹 RecruitSureWnd 读 sex/age/lvl/occup/属性
--      所以必须先发 CreateActorSC + GetDescentSC，再回 RecruitSelectSC（顺序不能反）。
--   5) 解雇：客户端 LaidOffActorSC 处理器只把成功分支注释掉了（不删 thing），
--      服务端必须自己补两帧：ActorPartSC{op=REMOVE}(摘 ActorPart) +
--      ACTOR_PROP_CAREER_STATUS=8(eLaidOff) 的属性刷新（RecruitSureWnd:onEvent 收到会关界面）。
--   6) 属性刷新：单个 actor 的多个属性走 ThingBrushPropsMsgSC{uid, propID[], intValue[]}；
--      User 的单个属性（银币/水晶/时间）走 ThingBrushPropMsgSC{uid, propID, valueType=0, intValue}。
--
-- 【存档结构】
--   store.recruit = {
--       cityId = 1,          -- 当前酒馆所在城
--       day    = 25,         -- 生成这批英雄时的 worldTime（月）；换月自动重掷
--       heroes = {           -- 只存未招募的，idx 在 buildOpenSC 时按 1..N 重排
--           { name, sex, job, level, ageMonths, cost, titleId, stats={str,dex,agi,vit,per,wil},
--             partIds={}, giveWeights={} }, ...
--       },
--   }
--   store.datas[42] = 每日水晶招募剩余次数（上限 50，换月重置）
--------------------------------------------------------------------------------
local C = require "logic.const"
local pbwrap = require "logic.pbwrap"

local M = {}

local P = C.prop
local R = C.pb.Recruit
local ThingPB = C.pb.Thing
local Err = C.pb.Err

local OK        = Err.eErrOK
local E_NULL    = Err.eErrNullObject
local E_OPWRONG = Err.eOperationWrong
local E_SILVER  = Err.eErrNotEnoughSilver

--------------------------------------------------------------------------------
-- 常量（离线版数值，客户端不校验，只显示）
--------------------------------------------------------------------------------
M.HERO_SLOTS    = 6      -- 一次刷出的英雄数
M.SILVER_BASE   = 120    -- 银币起价
M.CRYSTAL_COST  = 100    -- 水晶招募一次（客户端按 LootConfig 显示，离线版固定 100）
M.DAILY_DATA_ID = 42     -- DataPropID.DATA_CRYSTAL_RECRUIT_NUM_U_D
M.DAILY_LIMIT   = 50     -- ConstConfig:getTavernCrystalRecruitDailyCount()

-- 可招募职业：基础职业 id（jobs 表里都存在；客户端会 JobConfig:get(job) + isEliteJob）
M.JOBS = { 30, 33, 100, 200, 300, 400 }

local NAMES_M = { "艾德里安", "巴尔托", "塞德里克", "洛伦佐", "加雷斯", "奥斯温", "菲利克斯", "罗兰", "维克托", "昆廷" }
local NAMES_F = { "艾莉娅", "薇尔莉特", "赛琳娜", "伊莎贝拉", "芙蕾雅", "米兰达", "奥菲莉亚", "卡珊德拉", "薇薇安", "希尔达" }

local STAT_KEYS = { "str", "dex", "agi", "vit", "per", "wil" }

--------------------------------------------------------------------------------
-- 随机数：自己写 Park-Miller（lcg），不依赖 math.random 的全局状态
-- 同一天 + 同一账号 + 同一城 → 同一批英雄（离线版不用持久化 rand 种子）
--------------------------------------------------------------------------------
local function makeRng(seed)
    local s = math.floor(math.abs(tonumber(seed) or 1)) % 2147483646 + 1
    return function(n)
        s = (s * 16807) % 2147483647
        return s % (n or 1000)
    end
end

--------------------------------------------------------------------------------
-- store 侧：保证表结构存在
--------------------------------------------------------------------------------
function M.ensure(store)
    store.recruit = store.recruit or {}
    local rec = store.recruit
    rec.cityId = tonumber(rec.cityId) or 1
    rec.heroes = rec.heroes or {}
    rec.day = tonumber(rec.day) or 0
    return rec
end

-- 跨月（worldTime 变化）重置每日水晶招募次数 + 清空英雄池。
-- 返回 true 表示改过数据（调用方需要补发 DataRefreshSC）。
function M.ensureDaily(store)
    local rec = M.ensure(store)
    local user = store.user or {}
    local day = tonumber(user.worldTime) or tonumber(rec.day) or 0
    store.datas = store.datas or {}
    local changed = false
    if rec.day ~= day then
        rec.day = day
        rec.heroes = {}
        store.datas[M.DAILY_DATA_ID] = M.DAILY_LIMIT
        changed = true
    elseif store.datas[M.DAILY_DATA_ID] == nil then
        store.datas[M.DAILY_DATA_ID] = M.DAILY_LIMIT
        changed = true
    end
    return changed
end

--------------------------------------------------------------------------------
-- 英雄生成
--------------------------------------------------------------------------------
local function partSet(rng)
    local descent = require "logic.descent"
    local parts = descent.partsForType(descent.DEFAULT_TYPE)
    local ids, wts = {}, {}
    if #parts == 0 then return ids, wts end
    local start = rng(#parts)
    for j = 1, #parts do
        local p = parts[((start + j - 1) % #parts) + 1]
        ids[j] = p.part_id
        wts[j] = p.give_weights or 0
    end
    return ids, wts
end

-- @param rng function(n)
-- @param minLvl number|nil 最低等级
local function rollHero(rng, minLvl)
    local sex = rng(2)                                   -- 0 = 女，1 = 男（SEX.FEMALE=0 / SEX.MALE=1）
    local job = M.JOBS[rng(#M.JOBS) + 1]
    local level = (minLvl or 1) + rng(4) + rng(3)
    local names = (sex == 0) and NAMES_F or NAMES_M
    local name = names[rng(#names) + 1]

    local base = 6 + level * 2
    local stats = {}
    for _, k in ipairs(STAT_KEYS) do stats[k] = base + rng(6) end

    local sum = 0
    for _, k in ipairs(STAT_KEYS) do sum = sum + stats[k] end
    local cost = M.SILVER_BASE + level * 70 + math.floor(sum / 3) + rng(80)

    local pids, wts = partSet(rng)
    return {
        name = name,
        sex = sex,
        job = job,
        level = level,
        ageMonths = 16 * 12 + rng(14 * 12),              -- 16..30 岁（单位=月）
        cost = cost,
        titleId = 0,
        stats = stats,
        partIds = pids,
        giveWeights = wts,
    }
end

function M.genHeroes(store)
    local rec = M.ensure(store)
    local uid = (store.account and store.account.userId) or 1
    local rng = makeRng(uid * 100003 + rec.cityId * 7919 + rec.day * 104729 + 17)
    local heroes = {}
    for i = 1, M.HERO_SLOTS do
        heroes[i] = rollHero(rng)
    end
    rec.heroes = heroes
    return heroes
end

--------------------------------------------------------------------------------
-- RecruitOpenSC
--------------------------------------------------------------------------------
local function fillDescent(ra, h)
    local desc = pbwrap.nested(ra, "descent")
    for j, pid in ipairs(h.partIds or {}) do
        local dp = desc.descents:add()
        dp.partId = pid
        dp.giveWeights = (h.giveWeights and h.giveWeights[j]) or 0
    end
end

function M.buildOpenSC(store, cityId)
    local rec = M.ensure(store)
    local msg = pbwrap.new("RecruitMsg_pb", "RecruitOpenSC")
    msg.errCode = OK
    msg.errDescription = ""
    msg.cityId = cityId or rec.cityId or 1
    for i, h in ipairs(rec.heroes or {}) do
        local ra = msg.heros:add()
        ra.idx = i                                          -- 必须连续 1..N（客户端当列表 id 用）
        ra.name = h.name or ""
        ra.age = h.ageMonths or 0                           -- 单位=月，客户端自己 /12
        ra.level = h.level or 1
        ra.sex = h.sex or 1
        ra.job = h.job or 30
        ra.cost = h.cost or 0
        ra.canRecruit = true
        ra.titleId = h.titleId or 0
        fillDescent(ra, h)
    end
    return msg
end

--------------------------------------------------------------------------------
-- 小工具：回包 / 刷属性 / 扣费
--------------------------------------------------------------------------------
local function respondSelect(ctx, code, desc, uid)
    local sc = pbwrap.new("RecruitMsg_pb", "RecruitSelectSC")
    sc.errCode = code or E_OPWRONG
    sc.errDescription = desc or ""
    sc.uid = uid or 0
    ctx.respond(C.cmd.RECRUIT, R.eRecruitSelectSC, sc)
end

local function respondLaidOff(ctx, code, desc, actorUid)
    local sc = pbwrap.new("RecruitMsg_pb", "LaidOffActorSC")
    sc.errCode = code or E_OPWRONG
    sc.errDescription = desc or ""
    sc.actorUid = actorUid or 0
    ctx.respond(C.cmd.RECRUIT, R.eLaidOffActorSC, sc)
end

-- User 单属性刷（银币 / 水晶）：ThingBrushPropMsgSC（同 trade.lua 的 brushProp）
local function brushUserProp(ctx, user, propID, value)
    local msg = pbwrap.new("ThingMsg_pb", "ThingBrushPropMsgSC")
    msg.uid = user.uid
    msg.propID = propID
    msg.valueType = 0
    msg.intValue = value
    ctx.respond(C.cmd.THING, ThingPB.eBrushPropSC, msg)
end

-- actor 多属性刷：ThingBrushPropsMsgSC（同 battle.lua 的刷属性帧）
local function brushActorProps(ctx, uid, ids, values)
    local msg = pbwrap.new("ThingMsg_pb", "ThingBrushPropsMsgSC")
    msg.uid = uid
    pbwrap.fillRepeated(msg, "propID", ids)
    pbwrap.fillRepeated(msg, "intValue", values)
    ctx.respond(C.cmd.THING, ThingPB.eBrushPropsSC, msg)
end

local function respondDataRefresh(ctx, store)
    local part = require "logic.part"
    ctx.respond(C.cmd.THING, ThingPB.eDataRefreshSC,
        part.buildDataPartSC(store, part.dataEntries(store)))
end

-- 给 ActorPart 加/删角色（ThingFactory:ActorPartSC：op==2 摘，否则加）
local function respondActorPart(ctx, store, op, uid)
    local Thing = require "logic.thing"
    local user = Thing.ensureUser(store)
    local msg = pbwrap.new("ThingMsg_pb", "ActorPartSC")
    msg.master = user.uid
    msg.op = op
    msg.uids:append(uid)
    ctx.respond(C.cmd.THING, ThingPB.eActorPartSC, msg)
end

--------------------------------------------------------------------------------
-- 把英雄变成 store.actors 里的正式角色（uid / 血统 / 全部属性）
--------------------------------------------------------------------------------
local function spawnActor(store, hero)
    local Thing = require "logic.thing"
    local Descent = require "logic.descent"
    local user = Thing.ensureUser(store)
    local now = tonumber(user.worldTime) or tonumber(user.props[P.USER_PROP_TIME]) or C.OFFLINE.startWorldTime

    local stats = hero.stats or {}
    local str = stats.str or 10
    local dex = stats.dex or 10
    local agi = stats.agi or 10
    local vit = stats.vit or 10
    local per = stats.per or 10
    local wil = stats.wil or 10
    local hpMax = 40 + vit * 6
    local ageMonths = hero.ageMonths or 18 * 12
    local born = now - ageMonths

    -- 【注意】thing.propsFromTemplate 先按模板算好全部派生值，再让 overrides.props 覆盖。
    -- 所以这里必须把「跟六维相关的派生属性」一并覆写，否则会留着模板值（攻击 0 那种）。
    local ov = {
        [P.CREATURE_PROP_OCCUP]      = hero.job,
        [P.CREATURE_PROP_SEX]        = hero.sex,
        [P.CREATURE_PROP_LVL]        = hero.level,
        [P.CREATURE_PROP_HP]         = hpMax,
        [P.CREATURE_PROP_HP_MAX]     = hpMax,
        [P.CREATURE_PROP_STR]        = str,
        [P.CREATURE_PROP_DEX]        = dex,
        [P.CREATURE_PROP_AGI]        = agi,
        [P.CREATURE_PROP_VIT]        = vit,
        [P.CREATURE_PROP_PER]        = per,
        [P.CREATURE_PROP_WIL]        = wil,
        [P.CREATURE_PROP_PATK]       = str * 2,
        [P.CREATURE_PROP_PDEF]       = math.floor(vit / 2),
        [P.CREATURE_PROP_MATK]       = wil * 2,
        [P.CREATURE_PROP_MDEF]       = math.floor(wil / 2),
        [P.CREATURE_PROP_BATTLE_AGI] = agi,
        [P.CREATURE_PROP_WGT]        = 0,
        [P.CREATURE_PROP_WGT_MAX]    = 1000 + str * 100,
        [P.CREATURE_PROP_PHIT]       = 100 + dex * 2,
        [P.CREATURE_PROP_MHIT]       = 100 + wil * 2,
        [P.CREATURE_PROP_MOVNUM]     = 1,
        [P.CREATURE_PROP_ACTNUM]     = 1,
        [P.CREATURE_PROP_ATKNUM]     = 1,
        [P.CREATURE_PROP_AATKNUM]    = 1,
        [P.CREATURE_PROP_ATKRNG]     = 1,
        [P.CREATURE_PROP_AP]         = 0,
        [P.ACTOR_PROP_TITLEID]       = hero.titleId or 0,
        [P.ACTOR_PROP_CAREER_STATUS] = C.CAREER.WAIT_JOIN,   -- 4 = 已成年可入队
        [P.ACTOR_PROP_APPEARANCE_AGE]= math.floor(ageMonths / 12),
        [P.ACTOR_PROP_RETIRE_MONTH]  = born + 65 * 12,
        [P.ACTOR_PROP_DEAD_MONTH]    = born + 80 * 12,
        [P.ACTOR_PROP_PREMATURE_MONTH] = 0,
    }

    local actor = Thing.createActor(store, {
        cfgId = C.DEFAULT_ACTOR_CFG_ID,
        name = hero.name or "",
        kind = "role",
        bornMonth = born,
        props = ov,
    })
    actor.age = math.floor(ageMonths / 12)
    actor.descent = {
        descentType = Descent.DEFAULT_TYPE,
        partIds = hero.partIds or {},
        giveWeights = hero.giveWeights or {},
    }
    return actor, user, now
end

--------------------------------------------------------------------------------
-- 1. RecruitOpenCS → RecruitOpenSC
--------------------------------------------------------------------------------
function M.openReq(ctx, req)
    local store = ctx.store
    local rec = M.ensure(store)
    local cityId = tonumber(req and req.cityId) or rec.cityId or 1
    local update = req and (req.update == true or req.update == 1)

    local changed = M.ensureDaily(store)
    local cityChanged = (rec.cityId ~= cityId)
    rec.cityId = cityId
    if cityChanged or update or #rec.heroes == 0 then
        M.genHeroes(store)
    end

    ctx.respond(C.cmd.RECRUIT, R.eRecruitOpenSC, M.buildOpenSC(store, cityId))
    -- 42 号 DataPart 变了就补一帧，不然 RecruitWnd 的水晶按钮还是按旧次数置灰
    if changed then respondDataRefresh(ctx, store) end
    if ctx.store_dirty then ctx.store_dirty() end
end

--------------------------------------------------------------------------------
-- 2. RecruitSelectCS → 扣费 + 建角色 + RecruitSelectSC
--------------------------------------------------------------------------------
function M.selectReq(ctx, req)
    local store = ctx.store
    local rec = M.ensure(store)
    M.ensureDaily(store)
    local Thing = require "logic.thing"
    local user = Thing.ensureUser(store)
    local props = user.props

    local useCrystal = req and (req.useCrystal == true or req.useCrystal == 1)
    local idx = tonumber(req and req.idx) or 0

    local hero, heroIndex
    if useCrystal then
        -- 水晶招募：不看池子，现场捏一个高等级角色
        local left = tonumber(store.datas and store.datas[M.DAILY_DATA_ID]) or 0
        if left <= 0 then return respondSelect(ctx, E_OPWRONG, "今日水晶招募次数已用完", 0) end
        local crystal = tonumber(props[P.USER_PROP_CRYSTAL] or user.crystal) or 0
        if crystal < M.CRYSTAL_COST then return respondSelect(ctx, E_SILVER, "水晶不足", 0) end

        local rng = makeRng((store.account and store.account.userId or 1) * 100003
            + rec.cityId * 7919 + rec.day * 104729 + left * 31 + 7)
        hero = rollHero(rng, 3)

        local after = crystal - M.CRYSTAL_COST
        props[P.USER_PROP_CRYSTAL] = after
        user.crystal = after
        store.datas[M.DAILY_DATA_ID] = left - 1
        brushUserProp(ctx, user, P.USER_PROP_CRYSTAL, after)
        respondDataRefresh(ctx, store)
    else
        if idx <= 0 or idx > #(rec.heroes or {}) then
            return respondSelect(ctx, E_NULL, "招募位不存在", 0)
        end
        heroIndex = idx
        hero = rec.heroes[idx]
        if not hero then return respondSelect(ctx, E_NULL, "招募位不存在", 0) end

        local silver = tonumber(props[P.USER_PROP_SILVER] or user.silver) or 0
        if silver < (hero.cost or 0) then
            return respondSelect(ctx, E_SILVER, "银币不足", 0)
        end
        local after = silver - (hero.cost or 0)
        props[P.USER_PROP_SILVER] = after
        user.silver = after
        brushUserProp(ctx, user, P.USER_PROP_SILVER, after)

        -- 从池子里抽走（数组重排，buildOpenSC 时 idx 会按 1..N 重算）
        table.remove(rec.heroes, heroIndex)
    end

    -- 建角色 + 血统（顺序：CreateActorSC → GetDescentSC → ActorPartSC → RecruitSelectSC）
    local actor = spawnActor(store, hero)
    local Descent = require "logic.descent"
    Descent.emitForActor(ctx, store, actor)            -- CreateActorSC + GetDescentSC
    respondActorPart(ctx, store, C.OPERATE.ADD, actor.uid)

    respondSelect(ctx, OK, "", actor.uid)
    if ctx.store_dirty then ctx.store_dirty() end
end

--------------------------------------------------------------------------------
-- 3. LaidOffActorCS → 解雇
--------------------------------------------------------------------------------
function M.laidOffReq(ctx, req)
    local store = ctx.store
    local Thing = require "logic.thing"
    local user = Thing.ensureUser(store)
    local uid = tonumber(req and req.actorUid) or 0
    local actor = store.actors and store.actors[uid]

    if not actor or uid == 0 then
        return respondLaidOff(ctx, E_NULL, "角色不存在", uid)
    end
    if store.role and store.role.uid == uid then
        return respondLaidOff(ctx, E_OPWRONG, "主角不能解雇", uid)
    end
    local props = actor.props or {}
    actor.props = props
    if props[P.ACTOR_PROP_CAREER_STATUS] == C.CAREER.LAID_OFF then
        return respondLaidOff(ctx, E_OPWRONG, "该角色已解雇", uid)
    end

    -- 只改状态，不删 store.actors[uid]（编队/血统/家族里可能还引用它）
    props[P.ACTOR_PROP_CAREER_STATUS] = C.CAREER.LAID_OFF
    store.fired = store.fired or {}
    store.fired[uid] = true

    -- ① 刷 CAREER_STATUS：客户端 RecruitSureWnd:onEvent 监听 THING_PROPCHANGE_EVENT，
    --    收到 CAREER_STATUS 变化会自己 onClose()
    brushActorProps(ctx, uid, { P.ACTOR_PROP_CAREER_STATUS }, { C.CAREER.LAID_OFF })
    -- ② 从 ActorPart 摘掉（客户端不会自己删，必须服务端推）
    respondActorPart(ctx, store, C.OPERATE.REMOVE, uid)
    -- ③ 回执
    respondLaidOff(ctx, OK, "", uid)
    if ctx.store_dirty then ctx.store_dirty() end
end

--------------------------------------------------------------------------------
-- 4. MakeChildCS → MakeChildSC（离线版不开放生育）
--------------------------------------------------------------------------------
function M.makeChildReq(ctx, req)
    local sc = pbwrap.new("RecruitMsg_pb", "MakeChildSC")
    sc.errCode = E_OPWRONG
    sc.errDescription = "离线版不开放生育"
    sc.childUid = 0
    ctx.respond(C.cmd.RECRUIT, R.eMakeChildSC, sc)
end

--------------------------------------------------------------------------------
-- 路由表（由 logic/init.lua 合并进总 ROUTES）
--------------------------------------------------------------------------------
M.ROUTES = {
    { C.cmd.RECRUIT, R.eRecruitOpenCS,  M.openReq,      "酒馆招募列表 -> RecruitOpenSC（每日/换月自动重掷）" },
    { C.cmd.RECRUIT, R.eRecruitSelectCS, M.selectReq,    "招募（银币 idx / 水晶 idx=0）-> CreateActor/GetDescent/ActorPart + RecruitSelectSC" },
    { C.cmd.RECRUIT, R.eMakeChildCS,    M.makeChildReq, "生育（离线版不开放）-> MakeChildSC{errCode=eOperationWrong}" },
    { C.cmd.RECRUIT, R.eLaidOffActorCS, M.laidOffReq,   "解雇 -> CAREER_STATUS=eLaidOff + ActorPartSC{REMOVE} + LaidOffActorSC" },
}

return M
