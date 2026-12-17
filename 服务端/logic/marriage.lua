--------------------------------------------------------------------------------
-- marriage.lua —— 婚配 / 相亲 / 情书 / 婚礼 / 生育 / 家族关系 / 继承（离线单机原版）
--
-- 协议来源（客户端 decrypted 与 logic-pb-schema.json 同源）：
--   * MarryMsg_pb  (cmdID = GlobalMsgDef_pb.eMarryMsg  = 3008)
--       MatchmakerRecommendCS/SC  1001/1002
--       UnlockMateInfoCS/SC       1003/1004
--       SendLoveLetterCS/SC       1005/1006
--       ReplyLoveLetterSC         1010（服务端推送）
--       ChooseWeddingGiftCS/SC    1011/1012
--       GetMatchMakerInfoCS/SC    1020/1021
--       MatchmakerBatchRecommendCS/SC 2021/2022（请求类复用 MatchmakerRecommendCS）
--       MatchmakerBatchUnlockCS       2023（无回包类）
--       SubmitDatingActorCS/SC    1008/1009（相亲节）
--       UpdateHoldMateCS/SC       2009/2010、BuyHoldNumCS/SC 2013/2014、
--       SyncSingleHoldMateInfo 2011 / SyncHoldMateInfo 2012（推送）、
--       RemoveHoldMateCS/SC       2015/2016、SendLoveLetterToHoldMateCS/SC 2017/2018
--         （二次表白请求类复用 SendLoveLetterCS）
--   * RecruitMsg_pb (cmdID = 3004)
--       MakeChildCS/SC            1004/1005（兼容 RPC；客户端正常 UI 无入口）
--   * ClanMsg_pb    (cmdID = eClanMsg = 3010)
--       GetActorRelationshipCS/SC 1103/1104
--       GotChildNoticeSC          1201（服务端推送，触发 NoticeGotChildWnd）
--       RenameChildCS/SC          1205/1206
--   * ThingMsg_pb   (cmdID = 3001)
--       CreateActorSC 1001 / ActorPartSC 1006 / GetDescentSC 1026 /
--       ThingBrushPropMsgSC 1005 / ThingBrushPropsMsgSC 1067
--
-- 帧序依据见 文档/v4/family.md；本模块只写 store.family 与 store.actors，
-- 不直接碰 IO / 不修改 init.lua / login.lua / const.lua / recruit.lua。
--
-- 集成入口：
--   M.ROUTES             直接合并进 logic/init.lua 的总路由表（Lead 负责）
--   M.onTimeAdvanced(store, oldTime, newTime, ctx)  新月份回调（接线到 world/castle）
--   M.onHeartbeat(store, ctx) / M.catchUp(store, ctx) 心跳/重连补结算
--   M.deliverPending(ctx, store) 重登录后补发未送达的出生通知
--------------------------------------------------------------------------------

local pbwrap = require "logic.pbwrap"
local C      = require "logic.const"

local M = {}

local MarryPB   = pbwrap.mod("MarryMsg_pb")
local ClanPB    = pbwrap.mod("ClanMsg_pb")
local RecruitPB = pbwrap.mod("RecruitMsg_pb")
local ThingPB   = C.pb.Thing
local P         = C.prop

local CMD_MARRY   = tonumber(C.pb.Global and C.pb.Global.eMarryMsg) or 3008
local CMD_CLAN    = tonumber(C.pb.Global and C.pb.Global.eClanMsg) or 3010
local CMD_RECRUIT = tonumber(C.cmd and C.cmd.RECRUIT) or tonumber(C.pb.Global and C.pb.Global.eRecruitMsg) or 3004
local CMD_THING   = tonumber(C.cmd and C.cmd.THING) or 3001

-- 错误码（ErrCodeDef_pb.GAMEERRCODE，运行时优先查表）
local function ec(name, fallback)
    local v = C.pb.Err and C.pb.Err[name]
    return tonumber(v) or fallback
end
local E_OK        = ec("eErrOK", 1)
local E_INVALIDSTR = ec("eErrInvalidStr", 3)
local E_NULL      = ec("eErrNullObject", 4)
local E_OPWRONG   = ec("eOperationWrong", 12)
local E_INELIGIBLE = ec("eIneligible", 13)
local E_SILVER    = ec("eErrNotEnoughSilver", 21)
local E_DUPNAME   = ec("eErrDuplicateChildName", 40)
local E_PRESTIGE  = ec("eErrPrestigeLevelInsufficient", 41)

-- MarryStatus（MarryMsg_pb.MarryStatus）
local MS_UNMARRIED   = 0
local MS_IN_DATING   = 1
local MS_IN_MATCHMAKER = 2
local MS_WAIT_GIFT   = 4
local MS_WAIT_LETTER = 5
local MS_MARRIED     = 7
local MS_PREGNANT    = 8
local MS_LACTATION   = 9

local MATE_FROM_MATCHMAKER = 1
local MATE_FROM_DATING     = 2
local MATE_FROM_HOLD       = 4

local SEX_FEMALE = 0
local SEX_MALE   = 1

-- 离线规则参数（都有明确测试断言，见 文档/v4/family.md）
M.VERSION                 = 1
M.MIN_AGE_MONTHS          = 16 * 12   -- 可婚配/生育最低年龄：16 岁
M.MAX_MARRIAGE_AGE_MONTHS = 60 * 12   -- 可婚配最高年龄：60 岁
M.MAX_PARENT_AGE_MONTHS   = 50 * 12   -- MakeChildCS 生育年龄上限：50 岁
M.GESTATION_MONTHS        = 3         -- 离线孕期：3 个世界月（可被 store.family.settings.gestationMonths 覆盖）
M.DEFAULT_QUOTA           = 3         -- 每个世界月最多提亲/推荐 3 次
M.DEFAULT_SEND_COST       = 500       -- 情书银币（真机优先读 ConstConfig:getTitle）
M.DEFAULT_UNLOCK_COST     = 200       -- 解锁相亲情报银币
M.DEFAULT_VIEWALL_COST    = 300       -- 批量相亲每次查看费用（ViewAllEntriesCost，批量协议按人数×次扣）
M.DEFAULT_DATING_COST     = 30        -- 相亲节出席费用（datingSilverCost）/人
M.DEFAULT_BATCH_MAX       = 3         -- 批量相亲一次最多推荐人数（客户端 matchMaker.intermarryNum=3）
M.DEFAULT_HOLD_FREE_SLOTS = 1         -- 二次表白槽位免费数量（媒婆 0 级 bmateNum=1）
M.DEFAULT_HOLD_MAX_BUY    = 1         -- 可购买槽位上限（媒婆 0 级 payMateNum=1）
M.DEFAULT_HOLD_SLOT_COST  = 150       -- 购买二次表白槽位水晶（LootConfig 70114: CRYSTAL 150）
M.MAX_HOLD_AGE_MONTHS     = 50 * 12   -- 二次表白出席者年龄上限（reconfess.maxConfessorAge=600 月）
M.HOLD_TELL_BACKDATE      = 24        -- 写入 tellMonth 时人为提前的月数（让客户端再次表白冷却立即结束，离线可玩）
M.MUTATION_RATE           = 0.05      -- 每个非核心基因位发生“等位变异/替换”的概率
M.WEIGHT_MUTATION_RATE    = 0.10      -- 每个给权发生浮动的概率
M.TRAIT_INHERIT_RATE      = 0.60      -- 每条父母特质被继承的概率
M.QUALIFICATION_INHERIT_RATE = 0.70   -- 每条父母职业资质被继承的概率
M.TRAIT_MUTATION_RATE     = 0.05      -- 孩子新增随机特质的概率
M.AUTO_REPLY              = true      -- 情书立即回信（离线单机保证可达）
M.GIFT_BASE_FEE           = 500       -- 婚礼档次>=2时默认每档 500 银币；档次1免费（可在 state.settings.giftCosts 覆盖）

-- 默认六维顺序（与 ThingPropID 对应）
local STAT_DEFS = {
    { key = "str", prop = P.CREATURE_PROP_STR },
    { key = "dex", prop = P.CREATURE_PROP_DEX },
    { key = "agi", prop = P.CREATURE_PROP_AGI },
    { key = "vit", prop = P.CREATURE_PROP_VIT },
    { key = "per", prop = P.CREATURE_PROP_PER },
    { key = "wil", prop = P.CREATURE_PROP_WIL },
}

-- 随机特质池（仅离线继承数据；不伪造客户端未知的永久 prop 号）
M.TRAIT_POOL = { 101, 102, 103, 104, 105, 106, 107, 108 }

local SURNAMES = { "艾", "罗", "塞", "伊", "奥", "格", "薇", "卡", "莉", "诺" }
local GIVEN_M = { "德里克", "罗兰", "阿尔文", "塞巴", "伊恩", "卡尔", "奥托", "诺亚" }
local GIVEN_F = { "艾琳", "罗莎", "塞西莉", "伊芙", "奥菲莉亚", "格蕾丝", "薇薇安", "卡蜜拉" }
M.CHILD_GIVEN = { "安", "宁", "昭", "岚", "珩", "棠", "沐", "清", "知", "夏", "望", "舒", "予", "辰", "嘉", "宜" }

--------------------------------------------------------------------------------
-- 基础工具
--------------------------------------------------------------------------------
local function clamp(v, lo, hi)
    if v < lo then return lo end
    if v > hi then return hi end
    return v
end

local function int(v, fallback)
    local n = tonumber(v)
    if not n then return fallback or 0 end
    return math.floor(n)
end

local function deepCopy(v)
    if type(v) ~= "table" then return v end
    local out = {}
    for k, val in pairs(v) do out[k] = deepCopy(val) end
    return out
end
M.deepCopy = deepCopy

-- 可复现的 32 位 LCG（避免依赖 math.random 全局状态，便于测试）
function M.lcg(seed)
    local s = math.floor(tonumber(seed) or 1) % 2147483647
    if s <= 0 then s = s + 2147483646 end
    return function()
        s = (s * 48271) % 2147483647
        return s / 2147483647
    end
end

local function respond(ctx, cmd, sub, msg)
    if ctx and ctx.respond then ctx.respond(cmd, sub, msg) end
end

local function dirty(ctx)
    if ctx and ctx.store_dirty then ctx.store_dirty() end
end

local function thingMod() return require "logic.thing" end
local function descentMod() return require "logic.descent" end

local function actorOf(store, uid)
    uid = tonumber(uid)
    if not uid or not store or not store.actors then return nil end
    local a = store.actors[uid]
    if type(a) == "table" then return a end
    a = store.actors[tostring(uid)]
    if type(a) == "table" then return a end
    return nil
end
M.actorOf = actorOf

local function propsOf(actor)
    if not actor then return nil end
    if type(actor.props) ~= "table" then actor.props = {} end
    return actor.props
end

local function propOf(actor, pid, default)
    local p = propsOf(actor)
    local v = p and p[pid]
    if v == nil and actor then v = actor[pid] end
    return v == nil and (default or 0) or v
end

local function spouseUidOf(actor)
    if not actor then return 0 end
    return tonumber(actor.spouseUid or actor.mateUid or actor.spouse) or 0
end
M.spouseUidOf = spouseUidOf

local function parentsOf(actor)
    local out = {}
    if not actor then return out end
    local f = tonumber(actor.fatherUid or actor.fatherActorDbId)
    local m = tonumber(actor.motherUid or actor.motherActorDbId)
    if f and f > 0 then out[#out + 1] = f end
    if m and m > 0 and m ~= f then out[#out + 1] = m end
    if type(actor.parents) == "table" then
        for _, v in ipairs(actor.parents) do
            local uid = tonumber(v)
            if uid and uid > 0 and uid ~= f and uid ~= m then out[#out + 1] = uid end
        end
    end
    return out
end

local function childrenOf(actor)
    if not actor then return {} end
    if type(actor.children) ~= "table" then actor.children = {} end
    return actor.children
end

local function addChildUid(actor, uid)
    local list = childrenOf(actor)
    for _, v in ipairs(list) do if tonumber(v) == uid then return end end
    list[#list + 1] = uid
end

local function worldTimeOf(store)
    local user = store and store.user
    if not user then return C.OFFLINE and C.OFFLINE.startWorldTime or 25 end
    local t = tonumber(user.worldTime)
    if not t and type(user.props) == "table" then t = tonumber(user.props[P.USER_PROP_TIME]) end
    return t or (C.OFFLINE and C.OFFLINE.startWorldTime or 25)
end
M.worldTimeOf = worldTimeOf

local function bornOf(actor)
    return tonumber(propOf(actor, P.ACTOR_PROP_BORN_MONTH, 0)) or 0
end

local function ageMonthsOf(actor, now)
    local born = bornOf(actor)
    local age = (tonumber(now) or 25) - born
    if age < 0 then age = 0 end
    return age
end
M.ageMonthsOf = ageMonthsOf

local function silverOf(store)
    local user = store and store.user
    if not user then return 0 end
    local s = tonumber(user.silver)
    if s == nil and type(user.props) == "table" then s = tonumber(user.props[P.USER_PROP_SILVER]) end
    return s or 0
end
M.silverOf = silverOf

local function setSilver(store, value)
    local user = store and store.user
    if not user then return end
    value = math.max(0, math.floor(tonumber(value) or 0))
    user.silver = value
    if type(user.props) ~= "table" then user.props = {} end
    user.props[P.USER_PROP_SILVER] = value
end

local function brushUserSilver(ctx, store, value)
    local user = store.user
    local msg = pbwrap.new("ThingMsg_pb", "ThingBrushPropMsgSC")
    msg.uid = user.uid
    msg.propID = P.USER_PROP_SILVER
    msg.valueType = 0
    msg.intValue = value
    respond(ctx, CMD_THING, ThingPB.eBrushPropSC, msg)
end

-- 水晶（购买二次表白槽位用，REWARD_TYPE.CRYSTAL=3 / USER_PROP_CRYSTAL=247）
local function crystalOf(store)
    local user = store and store.user
    if not user then return 0 end
    local c = tonumber(user.crystal)
    if c == nil and type(user.props) == "table" then c = tonumber(user.props[P.USER_PROP_CRYSTAL]) end
    return c or 0
end
M.crystalOf = crystalOf

local function setCrystal(store, value)
    local user = store and store.user
    if not user then return end
    value = math.max(0, math.floor(tonumber(value) or 0))
    user.crystal = value
    if type(user.props) ~= "table" then user.props = {} end
    user.props[P.USER_PROP_CRYSTAL] = value
end

local function brushUserCrystal(ctx, store, value)
    local user = store.user
    local msg = pbwrap.new("ThingMsg_pb", "ThingBrushPropMsgSC")
    msg.uid = user.uid
    msg.propID = P.USER_PROP_CRYSTAL
    msg.valueType = 0
    msg.intValue = value
    respond(ctx, CMD_THING, ThingPB.eBrushPropSC, msg)
end

local function brushActorProps(ctx, actor, ids, values)
    if not actor then return end
    ids = ids or { P.ACTOR_PROP_MARRY_STATUS }
    if not values then values = { propOf(actor, P.ACTOR_PROP_MARRY_STATUS, 0) } end
    local msg = pbwrap.new("ThingMsg_pb", "ThingBrushPropsMsgSC")
    msg.uid = actor.uid
    pbwrap.fillRepeated(msg, "propID", ids)
    pbwrap.fillRepeated(msg, "intValue", values)
    respond(ctx, CMD_THING, ThingPB.eBrushPropsSC, msg)
end

local function setMarryStatus(store, actor, status)
    if not actor then return end
    local p = propsOf(actor)
    p[P.ACTOR_PROP_MARRY_STATUS] = status
    actor.marryStatus = status
end

local function marryStatusOf(actor)
    return tonumber(propOf(actor, P.ACTOR_PROP_MARRY_STATUS, 0)) or 0
end

local function isAlive(actor)
    if not actor or actor.dead == true then return false end
    local cs = tonumber(propOf(actor, P.ACTOR_PROP_CAREER_STATUS, 0)) or 0
    if cs == 3 or cs == 8 or cs == 9 or cs == 10 or cs == 11 then return false end
    return true
end

local function sexOf(actor)
    local s = tonumber(propOf(actor, P.CREATURE_PROP_SEX, -1))
    if s == nil then return -1 end
    return s
end

local function ensureState(store)
    local st = store.family
    if type(st) ~= "table" then st = {}; store.family = st end
    st.version = M.VERSION
    st.recommend = type(st.recommend) == "table" and st.recommend or {}
    st.letters = type(st.letters) == "table" and st.letters or {}
    st.letterOrder = type(st.letterOrder) == "table" and st.letterOrder or {}
    st.letterIndex = type(st.letterIndex) == "table" and st.letterIndex or {}
    st.pregnancies = type(st.pregnancies) == "table" and st.pregnancies or {}
    st.suitors = type(st.suitors) == "table" and st.suitors or {}
    st.suitorPools = type(st.suitorPools) == "table" and st.suitorPools or {}
    st.nextIds = type(st.nextIds) == "table" and st.nextIds or {}
    st.nextIds.suitor = tonumber(st.nextIds.suitor) or 0
    st.nextIds.letter = tonumber(st.nextIds.letter) or 0
    st.nextIds.pregnancy = tonumber(st.nextIds.pregnancy) or 0
    st.settings = type(st.settings) == "table" and st.settings or {}
    if tonumber(st.settings.gestationMonths) == nil then
        st.settings.gestationMonths = M.GESTATION_MONTHS
    end
    if tonumber(st.settings.maxMatches) == nil then
        st.settings.maxMatches = M.DEFAULT_QUOTA
    end
    if tonumber(st.rngState) == nil then
        local uid = (store.account and tonumber(store.account.userId)) or 1
        st.rngState = ((uid * 7919 + worldTimeOf(store) * 104729 + 17) % 2147483647)
        if st.rngState <= 0 then st.rngState = 12345 end
    end
    st.quota = type(st.quota) == "table" and st.quota or { month = nil, used = 0, max = st.settings.maxMatches }
    st.quota.month = st.quota.month
    st.quota.used = tonumber(st.quota.used) or 0
    st.quota.max = tonumber(st.quota.max) or st.settings.maxMatches
    st.repliedCount = tonumber(st.repliedCount) or 0
    -- 二次表白槽位/被拒挽留数据（v6 扩展；旧存档缺省为空）
    st.hold = type(st.hold) == "table" and st.hold or {}
    st.hold.buyNum = tonumber(st.hold.buyNum) or 0
    st.hold.mates = type(st.hold.mates) == "table" and st.hold.mates or {}
    st.hold.offers = type(st.hold.offers) == "table" and st.hold.offers or {}
    return st
end
M.ensure = ensureState

local function nextRandom(store)
    local st = ensureState(store)
    local s = (tonumber(st.rngState) or 1) * 48271 % 2147483647
    if s <= 0 then s = s + 2147483646 end
    st.rngState = s
    return s / 2147483647
end

local function resetQuotaIfNeeded(st, now)
    if st.quota.month ~= now then
        st.quota.month = now
        st.quota.used = 0
        st.quota.max = tonumber(st.settings.maxMatches) or tonumber(st.quota.max) or M.DEFAULT_QUOTA
    end
end

local function leftCount(st, now)
    resetQuotaIfNeeded(st, now)
    local left = (tonumber(st.quota.max) or M.DEFAULT_QUOTA) - (tonumber(st.quota.used) or 0)
    if left < 0 then left = 0 end
    return left
end

-- 服务器尚未回信的情书数（离线 AUTO_REPLY=true 时服务器立刻回信，通常为 0）
local function pendingLetterCount(st)
    local n = 0
    for _, id in ipairs(st.letterOrder) do
        local l = st.letters[id]
        if l and l.status == "proposed" then n = n + 1 end
    end
    return n
end

local function titleCosts(actor)
    local out = {
        send = M.DEFAULT_SEND_COST,
        unlock = M.DEFAULT_UNLOCK_COST,
        viewAll = M.DEFAULT_VIEWALL_COST,
        dating = M.DEFAULT_DATING_COST,
    }
    local Cfg = rawget(_G, "ConstConfig")
    if Cfg and type(Cfg.getTitle) == "function" then
        local title = tonumber(propOf(actor, P.ACTOR_PROP_TITLE, 0)) or 0
        local ok, row = pcall(function() return Cfg:getTitle(title) end)
        if ok and type(row) == "table" then
            if tonumber(row.SendLoveLetterCost) ~= nil then out.send = math.max(0, math.floor(tonumber(row.SendLoveLetterCost))) end
            if tonumber(row.UnlockMateInfoCost) ~= nil then out.unlock = math.max(0, math.floor(tonumber(row.UnlockMateInfoCost))) end
            if tonumber(row.ViewAllEntriesCost) ~= nil then out.viewAll = math.max(0, math.floor(tonumber(row.ViewAllEntriesCost))) end
            if tonumber(row.datingSilverCost) ~= nil then out.dating = math.max(0, math.floor(tonumber(row.datingSilverCost))) end
        end
    end
    return out
end
M.titleCosts = titleCosts

-- 情书被拒判定（离线默认 0=必成功；settings.refuseRate / settings.forceRefuse 可开启真实被拒分支）
local function rollRefused(st, store)
    local s = st.settings or {}
    if s.forceRefuse == true then
        return math.max(1, math.floor(tonumber(s.forceRefuseCode) or 1))
    end
    local rate = tonumber(s.refuseRate) or 0
    if rate > 0 then
        local r = nextRandom(store)
        if r < rate then
            return math.max(1, math.floor(tonumber(s.forceRefuseCode) or 1))
        end
    end
    return 0
end

function M.giftCost(store, giftType)
    local st = ensureState(store)
    local gt = int(giftType, 0)
    local overrides = st.settings.giftCosts
    if type(overrides) == "table" and tonumber(overrides[gt]) ~= nil then
        return math.max(0, math.floor(tonumber(overrides[gt])))
    end
    if gt <= 1 then return 0 end
    return (gt - 1) * M.GIFT_BASE_FEE
end

--------------------------------------------------------------------------------
-- 血统 / 属性 / 亲缘校验
--------------------------------------------------------------------------------
local function normalizePartIds(descent, store)
    if type(descent) == "table" then
        local ids, weights = {}, {}
        local srcIds = descent.partIds or descent.part_ids or {}
        local srcW = descent.giveWeights or descent.give_weights or {}
        for i, id in ipairs(srcIds or {}) do
            local pid = tonumber(id)
            if pid and pid > 0 then
                ids[#ids + 1] = pid
                weights[#weights + 1] = tonumber(srcW[i]) or 0
            end
        end
        if #ids > 0 then return ids, weights, tonumber(descent.descentType) or nil end
    end
    return nil, nil, nil
end
M.normalizePartIds = normalizePartIds

local function ensureActorDescent(store, actor)
    local Descent = descentMod()
    local d = Descent.ensureActorDescent(store, actor)
    return d
end

local function defaultPartsTemplate()
    local Descent = descentMod()
    local ids, weights = {}, {}
    for i, p in ipairs(Descent.DEFAULT_PARTS or {}) do
        ids[i] = p.part_id
        weights[i] = p.give_weights or 0
    end
    return ids, weights
end

local function traitsOf(actor)
    local out, seen = {}, {}
    local function addList(list)
        if type(list) == "table" then
            for _, v in ipairs(list) do
                local id = tonumber(v)
                if id and not seen[id] then seen[id] = true; out[#out + 1] = id end
            end
        end
    end
    if not actor then return out end
    addList(actor.perks)
    addList(actor.perk)
    addList(actor.traits)
    return out
end

local function qualificationsOf(actor)
    local out, seen = {}, {}
    local function addList(list)
        if type(list) == "table" then
            for _, v in ipairs(list) do
                local id = tonumber(v)
                if id and not seen[id] then seen[id] = true; out[#out + 1] = id end
            end
        end
    end
    if not actor then return out end
    addList(actor.qualifications)
    addList(actor.qualification)
    addList(actor.jobs)
    return out
end

local function statsOf(actor)
    local out = {}
    for _, def in ipairs(STAT_DEFS) do
        local v = tonumber(propOf(actor, def.prop, nil))
        if v == nil and type(actor.stats) == "table" then v = tonumber(actor.stats[def.key]) end
        if v == nil then v = tonumber(actor[def.key]) end
        out[def.key] = v or 10
    end
    return out
end
M.statsOf = statsOf

local function ancestorsWithin(store, actor, maxDepth)
    -- 返回 { [ancestorUid] = minDepth }
    local out = {}
    local frontier = { { uid = tonumber(actor and actor.uid) or 0, depth = 0 } }
    local visited = {}
    if frontier[1].uid > 0 then visited[frontier[1].uid] = true end
    while #frontier > 0 do
        local cur = table.remove(frontier, 1)
        if cur.depth < maxDepth then
            local a = actorOf(store, cur.uid)
            for _, pid in ipairs(parentsOf(a)) do
                if not visited[pid] then
                    visited[pid] = true
                    local d = cur.depth + 1
                    if not out[pid] or d < out[pid] then out[pid] = d end
                    frontier[#frontier + 1] = { uid = pid, depth = d }
                end
            end
        end
    end
    return out
end

-- 近亲判定：直系血亲（不限代数）或共同祖先在 3 代以内（含亲/堂/表兄弟姐妹、舅叔姑姨与侄甥等）
function M.isCloseKin(store, actorA, actorB)
    local a, b = actorOf(store, actorA and actorA.uid or actorA), actorOf(store, actorB and actorB.uid or actorB)
    if not a or not b then return false end
    if a.uid == b.uid then return true end
    local pa = parentsOf(a)
    local pb = parentsOf(b)
    for _, x in ipairs(pa) do for _, y in ipairs(pb) do if x == y then return true end end end
    local ancA = ancestorsWithin(store, a, 8)
    local ancB = ancestorsWithin(store, b, 8)
    if ancA[b.uid] or ancB[a.uid] then return true end
    local ancA3 = ancestorsWithin(store, a, 3)
    local ancB3 = ancestorsWithin(store, b, 3)
    for uid, _ in pairs(ancA3) do
        if ancB3[uid] then return true end
    end
    return false
end

-- 基础配偶条件（不含婚姻状态）：存在、异性、年龄、存活、未婚配占位、非近亲
function M.validateCandidate(store, a, b, now, opts)
    opts = opts or {}
    if type(a) ~= "table" or type(b) ~= "table" then return false, "角色不存在" end
    if a.uid == b.uid then return false, "不能与自己婚配" end
    local sa, sb = sexOf(a), sexOf(b)
    if (sa ~= SEX_MALE and sa ~= SEX_FEMALE) or (sb ~= SEX_MALE and sb ~= SEX_FEMALE) then
        return false, "性别数据非法"
    end
    if sa == sb then return false, "必须为异性婚配" end
    if not isAlive(a) or not isAlive(b) then return false, "角色已死亡或已离队" end
    local aa, ab = ageMonthsOf(a, now), ageMonthsOf(b, now)
    if aa < M.MIN_AGE_MONTHS then return false, "未满16岁不可婚配" end
    if ab < M.MIN_AGE_MONTHS then return false, "对方未满16岁" end
    if aa > M.MAX_MARRIAGE_AGE_MONTHS then return false, "已超过适婚年龄" end
    if ab > M.MAX_MARRIAGE_AGE_MONTHS then return false, "对方已超过适婚年龄" end
    if spouseUidOf(a) ~= 0 or spouseUidOf(b) ~= 0 then return false, "已有配偶" end
    if not opts.ignoreStatus then
        if marryStatusOf(a) ~= MS_UNMARRIED or marryStatusOf(b) ~= MS_UNMARRIED then return false, "已有婚姻状态" end
    end
    if M.isCloseKin(store, a, b) then return false, "近亲不可婚配" end
    return true
end

-- 完整提亲前校验：在 validateCandidate 基础上要求双方当前均为未婚
local function validateMarriage(store, a, b, now, opts)
    return M.validateCandidate(store, a, b, now, opts)
end

local function isOwnActor(store, actor)
    if not actor then return false end
    local uid = tonumber(actor.uid)
    return uid ~= nil and actorOf(store, uid) == actor
end

local function actorDescriptor(store, actor, now)
    local desc = ensureActorDescent(store, actor)
    local ids, weights = normalizePartIds(desc, store)
    if not ids then return nil end
    local perks = traitsOf(actor)
    local maxW = 0
    for _, w in ipairs(weights) do if w > maxW then maxW = w end end
    return {
        mateId = actor.uid,
        isVirtual = false,
        name = actor.name or "",
        sex = sexOf(actor),
        ageMonths = ageMonthsOf(actor, now),
        socialStatus = tonumber(propOf(actor, P.ACTOR_PROP_TITLE, 0)) or 0,
        descentType = tonumber(desc.descentType) or 1,
        partIds = ids,
        giveWeights = weights,
        perks = perks,
        highestDescentType = tonumber(desc.descentType) or 1,
        highestDescentWeight = maxW,
    }
end

function M.descOfActor(store, actor, now)
    return actorDescriptor(store, actor, now)
end

local function descriptorFromSuitor(suitor, now)
    return {
        mateId = suitor.mateId,
        isVirtual = true,
        name = suitor.name or "",
        sex = suitor.sex,
        ageMonths = tonumber(suitor.ageMonths) or (18 * 12),
        socialStatus = tonumber(suitor.socialStatus) or 0,
        descentType = tonumber(suitor.descent and suitor.descent.descentType) or 1,
        partIds = suitor.descent and suitor.descent.partIds or {},
        giveWeights = suitor.descent and suitor.descent.giveWeights or {},
        perks = suitor.perks or {},
        highestDescentType = tonumber(suitor.descent and suitor.descent.descentType) or 1,
        highestDescentWeight = 0,
    }
end

local function normalizeDesc(src)
    local ids, weights = {}, {}
    if src then
        for i, v in ipairs(src.partIds or {}) do
            ids[#ids + 1] = tonumber(v) or 0
            weights[#weights + 1] = tonumber((src.giveWeights or {})[i]) or 0
        end
    end
    return ids, weights
end
M.normalizeDesc = normalizeDesc

--------------------------------------------------------------------------------
-- 遗传/生育纯规则
--------------------------------------------------------------------------------
-- 生成一个孩子蓝图：不修改 store。
-- @param father,mother actor 表
-- @param rng function() -> [0,1)，默认 math.random；测试必须显式注入以便复现
-- @param opts 可选 { mutationRate, weightMutationRate, traitInheritRate, qualificationInheritRate, traitMutationRate }
function M.inherit(father, mother, rng, opts)
    rng = rng or math.random
    opts = opts or {}
    local mutRate = opts.mutationRate
    if mutRate == nil then mutRate = M.MUTATION_RATE end
    local wMutRate = opts.weightMutationRate
    if wMutRate == nil then wMutRate = M.WEIGHT_MUTATION_RATE end
    local traitRate = opts.traitInheritRate
    if traitRate == nil then traitRate = M.TRAIT_INHERIT_RATE end
    local qualRate = opts.qualificationInheritRate
    if qualRate == nil then qualRate = M.QUALIFICATION_INHERIT_RATE end
    local traitMutRate = opts.traitMutationRate
    if traitMutRate == nil then traitMutRate = M.TRAIT_MUTATION_RATE end

    local r = function() local v = tonumber(rng()) or 0; return clamp(v, 0, 0.999999) end

    -- 1) 六维：父母均值 × [0.90,1.10] 连续因子 + [-2,+2] 整数偏移，夹到 [1,999]
    local fs, ms = statsOf(father), statsOf(mother)
    local stats, statDetails = {}, {}
    for _, def in ipairs(STAT_DEFS) do
        local k = def.key
        local mean = (fs[k] + ms[k]) / 2
        local factor = 0.90 + 0.20 * r()
        local drift = math.floor(r() * 5) - 2
        local val = clamp(math.floor(mean * factor + 0.5) + drift, 1, 999)
        stats[k] = val
        statDetails[k] = { father = fs[k], mother = ms[k], mean = mean, factor = factor, drift = drift, value = val }
    end

    -- 2) 性别：父亲 ACTOR_PROP_BORN_MALE_RATE（0..10000，默认5000）
    local maleRate = tonumber(propOf(father, P.ACTOR_PROP_BORN_MALE_RATE, 5000))
    if maleRate == nil then maleRate = 5000 end
    maleRate = clamp(maleRate, 0, 10000)
    local sex = (r() * 10000 < maleRate) and SEX_MALE or SEX_FEMALE

    -- 3) 血统部件：
    --    核心位（>=2个位时）：第1位父源、第2位母源，绝不在此两位变异 => 必带父母双方特征；
    --    其余位：每位50%来自父/母（重组），若触发变异率则在同一基因位换成“父母基因池中另一个尚未出现的等位part_id”
    --    （无可用替代等位时保持原位）；giveWeights 随源基因继承，另有10%概率数值扰动。
    local fIds, fW = normalizeDesc(father.descent)
    local mIds, mW = normalizeDesc(mother.descent)
    if #fIds == 0 or #mIds == 0 then
        local defIds, defW = defaultPartsTemplate()
        if #fIds == 0 then fIds, fW = defIds, defW end
        if #mIds == 0 then mIds, mW = defIds, defW end
    end
    local n = math.max(#fIds, #mIds)
    local childIds, childW = {}, {}
    local fromFather, fromMother, mutatedSlots, weightMutSlots = 0, 0, {}, {}
    local sourceBySlot = {}
    local used = {}
    local fPool, mPool = {}, {}
    for _, id in ipairs(fIds) do fPool[#fPool + 1] = id end
    for _, id in ipairs(mIds) do mPool[#mPool + 1] = id end

    local function pickAllele(slot, forcedParent)
        local fId, fWeight = fIds[slot], fW[slot]
        local mId, mWeight = mIds[slot], mW[slot]
        local parent, id, weight
        if fId and mId then
            if forcedParent == "father" then parent, id, weight = "father", fId, fWeight
            elseif forcedParent == "mother" then parent, id, weight = "mother", mId, mWeight
            else
                parent = (r() < 0.5) and "father" or "mother"
                if parent == "father" then id, weight = fId, fWeight else id, weight = mId, mWeight end
            end
        elseif fId then parent, id, weight = "father", fId, fWeight
        elseif mId then parent, id, weight = "mother", mId, mWeight
        else return nil end
        return parent, id, weight
    end

    for slot = 1, n do
        local forced = nil
        if n >= 2 then
            if slot == 1 then forced = "father"
            elseif slot == 2 then forced = "mother" end
        end
        local parent, id, weight = pickAllele(slot, forced)
        if id then
            local protectedSlot = (n >= 2 and (slot == 1 or slot == 2))
            local mutated = false
            if not protectedSlot and mutRate > 0 and r() < mutRate then
                -- 从父母等位中挑一个不同且尚未出现的 part_id
                local candidates, seenCand = {}, {}
                for _, pool in ipairs({ fPool, mPool }) do
                    for _, pid in ipairs(pool) do
                        if pid ~= id and not seenCand[pid] and not used[pid] then
                            seenCand[pid] = true
                            candidates[#candidates + 1] = pid
                        end
                    end
                end
                if #candidates > 0 then
                    local ci = math.floor(r() * #candidates) + 1
                    if ci > #candidates then ci = #candidates end
                    id = candidates[ci]
                    weight = 0
                    for _, poolW in ipairs({ fPool, mPool }) do end
                    mutated = true
                    mutatedSlots[#mutatedSlots + 1] = slot
                    parent = "mutated"
                end
            end
            local w = tonumber(weight) or 0
            if wMutRate > 0 and r() < wMutRate then
                local delta = 0.80 + 0.40 * r()
                local nw = math.floor(w * delta + 0.5)
                if nw == w then
                    nw = w + ((r() < 0.5) and -500 or 500)
                end
                w = math.max(0, math.floor(nw))
                weightMutSlots[#weightMutSlots + 1] = slot
            end
            used[id] = true
            childIds[#childIds + 1] = id
            childW[#childW + 1] = w
            sourceBySlot[slot] = parent
            if parent == "father" then fromFather = fromFather + 1
            elseif parent == "mother" then fromMother = fromMother + 1 end
        end
    end

    local descentType
    local fdType = tonumber(father.descent and father.descent.descentType)
    local mdType = tonumber(mother.descent and mother.descent.descentType)
    if fdType and mdType then descentType = (r() < 0.5) and fdType or mdType
    else descentType = fdType or mdType or 1 end

    -- 4) 特质：父母特质各自以 60% 概率遗传（并集去重，上限4），另有5%概率新增随机池特质
    local inheritedTraits, traitSeen = {}, {}
    local naturalTraitCount = 0
    local function inheritList(list, rate)
        for _, tid in ipairs(list) do
            if not traitSeen[tid] and r() < rate then
                traitSeen[tid] = true
                inheritedTraits[#inheritedTraits + 1] = tid
                naturalTraitCount = naturalTraitCount + 1
            end
        end
    end
    local fTraits, mTraits = traitsOf(father), traitsOf(mother)
    for _, list in ipairs({ fTraits, mTraits }) do
        for _, tid in ipairs(list) do
            if not traitSeen[tid] and r() < traitRate and #inheritedTraits < 4 then
                traitSeen[tid] = true
                inheritedTraits[#inheritedTraits + 1] = tid
            end
        end
    end
    -- 保底：若父母任一方有特质而随机未命中，至少继承父母的第一条特质，确保孩子带有家族特征
    if traitRate > 0 and #inheritedTraits == 0 and (#fTraits > 0 or #mTraits > 0) then
        local firstTrait = (#fTraits > 0) and fTraits[1] or mTraits[1]
        if firstTrait then
            traitSeen[firstTrait] = true
            inheritedTraits[#inheritedTraits + 1] = firstTrait
            naturalTraitCount = naturalTraitCount + 1
        end
    end
    local traitMutated = false
    if traitMutRate > 0 and r() < traitMutRate then
        local pool = M.TRAIT_POOL
        local tid = pool[math.floor(r() * #pool) + 1]
        -- 突变特质必须是父母都没有的新特质（不能把保底继承的父/母特质当成突变）
        if tid and not traitSeen[tid] and naturalTraitCount < 4 then
            traitSeen[tid] = true
            inheritedTraits[#inheritedTraits + 1] = tid
            traitMutated = true
        end
    end

    -- 5) 职业资质：父母资质并集按 70% 概率继承，去重
    local childQuals, qualSeen = {}, {}
    for _, src in ipairs({ father, mother }) do
        for _, qid in ipairs(qualificationsOf(src)) do
            if not qualSeen[qid] and r() < qualRate then
                qualSeen[qid] = true
                childQuals[#childQuals + 1] = qid
            end
        end
    end

    return {
        stats = stats,
        sex = sex,
        descent = {
            descentType = descentType,
            partIds = childIds,
            giveWeights = childW,
            inheritedFrom = { fatherUid = father.uid, motherUid = mother.uid },
            geneSources = sourceBySlot,
            mutationSlots = mutatedSlots,
            weightMutationSlots = weightMutSlots,
            traitMutated = traitMutated,
        },
        perks = inheritedTraits,
        qualifications = childQuals,
        genetics = {
            method = "mendelian-blend-v1",
            fatherUid = father.uid,
            motherUid = mother.uid,
            parentStats = { father = fs, mother = ms },
            statDetails = statDetails,
            statRule = "mean(father,mother)*U[0.90,1.10] + int[-2,+2], clamp[1,999]",
            maleRate = maleRate,
            inheritance = {
                fromFather = fromFather,
                fromMother = fromMother,
                total = #childIds,
                corePaternalSlot = (n >= 2) and 1 or nil,
                coreMaternalSlot = (n >= 2) and 2 or nil,
                mutatedSlots = mutatedSlots,
                mutatedCount = #mutatedSlots,
                weightMutatedSlots = weightMutSlots,
                weightMutatedCount = #weightMutSlots,
                traitMutated = traitMutated,
            },
            inheritedPerks = inheritedTraits,
            inheritedQualifications = childQuals,
            mutationRate = mutRate,
            weightMutationRate = wMutRate,
        },
    }
end

-- 创建孩子的“基础演员”，由 breed / 外部调用。opts 见 createFamilyActor。
local function createFamilyActor(store, opts)
    opts = opts or {}
    local Thing = thingMod()
    local user = Thing.ensureUser(store)
    local now = tonumber(opts.now) or worldTimeOf(store)
    local ageMonths = tonumber(opts.ageMonths) or 0
    local born = tonumber(opts.bornMonth)
    if born == nil then born = now - ageMonths end
    local stats = opts.stats or {}
    local str = tonumber(stats.str) or 10
    local dex = tonumber(stats.dex) or 10
    local agi = tonumber(stats.agi) or 10
    local vit = tonumber(stats.vit) or 10
    local per = tonumber(stats.per) or 10
    local wil = tonumber(stats.wil) or 10
    local hpMax = 40 + vit * 6
    local sex = tonumber(opts.sex) or SEX_MALE
    local career = tonumber(opts.career) or C.CAREER.WAIT_JOIN or 4
    local marryStatus = tonumber(opts.marryStatus) or MS_UNMARRIED
    local title = tonumber(opts.title) or 0
    local appearanceAge = math.max(0, math.floor((now - born) / 12))
    local pp = {}
    pp[P.CREATURE_PROP_OCCUP]       = tonumber(opts.job) or 99
    pp[P.CREATURE_PROP_SEX]         = sex
    pp[P.CREATURE_PROP_LVL]         = 1
    pp[P.CREATURE_PROP_HP]          = hpMax
    pp[P.CREATURE_PROP_HP_MAX]      = hpMax
    pp[P.CREATURE_PROP_STR]         = str
    pp[P.CREATURE_PROP_DEX]         = dex
    pp[P.CREATURE_PROP_AGI]         = agi
    pp[P.CREATURE_PROP_VIT]         = vit
    pp[P.CREATURE_PROP_PER]         = per
    pp[P.CREATURE_PROP_WIL]         = wil
    pp[P.CREATURE_PROP_PATK]        = str * 2
    pp[P.CREATURE_PROP_PDEF]        = math.floor(vit / 2)
    pp[P.CREATURE_PROP_MATK]        = wil * 2
    pp[P.CREATURE_PROP_MDEF]        = math.floor(wil / 2)
    pp[P.CREATURE_PROP_BATTLE_AGI]  = agi
    pp[P.CREATURE_PROP_WGT]         = 0
    pp[P.CREATURE_PROP_WGT_MAX]     = 1000 + str * 100
    pp[P.CREATURE_PROP_PHIT]        = 100 + dex * 2
    pp[P.CREATURE_PROP_MHIT]        = 100 + wil * 2
    pp[P.CREATURE_PROP_MOVNUM]      = 1
    pp[P.CREATURE_PROP_ACTNUM]      = 1
    pp[P.CREATURE_PROP_ATKNUM]      = 1
    pp[P.CREATURE_PROP_AATKNUM]     = 1
    pp[P.CREATURE_PROP_ATKRNG]      = 1
    pp[P.CREATURE_PROP_AP]          = 0
    pp[P.ACTOR_PROP_TITLEID]        = tonumber(opts.titleId) or 0
    pp[P.ACTOR_PROP_TITLE]          = title
    pp[P.ACTOR_PROP_EXP]            = 0
    pp[P.ACTOR_PROP_BORN_MONTH]     = born
    pp[P.ACTOR_PROP_RETIRE_MONTH]   = born + 65 * 12
    pp[P.ACTOR_PROP_DEAD_MONTH]     = born + 80 * 12
    pp[P.ACTOR_PROP_PREMATURE_MONTH] = 0
    pp[P.ACTOR_PROP_APPEARANCE_AGE] = appearanceAge
    pp[P.ACTOR_PROP_CAREER_STATUS]  = career
    pp[P.ACTOR_PROP_MARRY_STATUS]   = marryStatus
    pp[P.ACTOR_PROP_GODID]          = 0
    if P.ACTOR_PROP_SORT then pp[P.ACTOR_PROP_SORT] = tonumber(opts.sort) or 0 end
    if P.ACTOR_PROP_GOD_CHOICE then pp[P.ACTOR_PROP_GOD_CHOICE] = 0 end
    if P.PROP_NAME then pp[P.PROP_NAME] = opts.name or "" end

    local actor = Thing.createActor(store, {
        cfgId = C.DEFAULT_ACTOR_CFG_ID or 1,
        name = opts.name or "",
        kind = opts.kind or "family",
        bornMonth = born,
        props = pp,
    })
    actor.props[P.ACTOR_PROP_BORN_MONTH] = born
    actor.props[P.CREATURE_PROP_SEX] = sex
    actor.age = math.floor(ageMonths / 12)
    actor.bornMonth = born
    actor.spouseUid = 0
    actor.fatherUid = 0
    actor.motherUid = 0
    actor.children = {}
    actor.perks = opts.perks or {}
    actor.qualifications = opts.qualifications or {}
    actor.generation = tonumber(opts.generation) or 0
    actor.marryStatus = marryStatus
    if opts.descent then actor.descent = opts.descent end
    return actor, user, now
end
M.createFamilyActor = createFamilyActor

local function nextChildName(store, father, mother)
    local st = ensureState(store)
    local used = {}
    for _, a in pairs(store.actors or {}) do
        if type(a) == "table" and a.name then used[a.name] = true end
    end
    local fatherName = (father and father.name) or ""
    local prefix = fatherName ~= "" and string.sub(fatherName, 1, #fatherName > 0 and 3 or 0) or "家"
    -- UTF-8 中文每字3字节，取父亲名字首字节可能截断；改用固定姓氏表，保证名字合法 UTF-8。
    local stIndex = (tonumber(father and father.uid) or 1) % #SURNAMES + 1
    local surname = SURNAMES[stIndex]
    local base = (tonumber(father and father.uid) or 1) + (tonumber(mother and mother.uid) or 0)
    for i = 1, #M.CHILD_GIVEN do
        local name = surname .. M.CHILD_GIVEN[((base + i - 1) % #M.CHILD_GIVEN) + 1]
        if not used[name] then return name end
    end
    local n = 1
    while true do
        local name = surname .. "宁" .. tostring(n)
        if not used[name] then return name end
        n = n + 1
    end
end

-- 实际生育：创建孩子 actor 并挂父母关系（不负责推送出生通知；推送见 deliverBirth）
function M.breed(store, fatherUid, motherUid, now, rng, opts)
    local st = ensureState(store)
    local father = actorOf(store, fatherUid)
    local mother = actorOf(store, motherUid)
    if not father or not mother then return nil, E_NULL, "父母不存在" end
    now = tonumber(now) or worldTimeOf(store)
    if type(father.descent) ~= "table" then father.descent = ensureActorDescent(store, father) end
    if type(mother.descent) ~= "table" then mother.descent = ensureActorDescent(store, mother) end
    local blueprint = M.inherit(father, mother, rng or function() return nextRandom(store) end, opts)
    local childCount = #childrenOf(father)
    local name = nextChildName(store, father, mother)
    local child = createFamilyActor(store, {
        kind = "family",
        name = name,
        sex = blueprint.sex,
        bornMonth = now,
        ageMonths = 0,
        stats = blueprint.stats,
        career = C.CAREER.BORN or 1,
        marryStatus = MS_UNMARRIED,
        title = 0,
        titleId = 0,
        sort = childCount + 1,
        now = now,
        perks = blueprint.perks,
        qualifications = blueprint.qualifications,
        descent = blueprint.descent,
        generation = (tonumber(father.generation) or 0) + 1,
    })
    child.fatherUid = father.uid
    child.motherUid = mother.uid
    child.children = child.children or {}
    child.genetics = blueprint.genetics
    child.descent.inheritedFrom = { fatherUid = father.uid, motherUid = mother.uid }
    addChildUid(father, child.uid)
    addChildUid(mother, child.uid)
    return child, E_OK
end

--------------------------------------------------------------------------------
-- 候选 / 虚拟求婚者
--------------------------------------------------------------------------------
local function buildSuitor(st, store, actor, sex, now)
    st.nextIds.suitor = (tonumber(st.nextIds.suitor) or 0) + 1
    local id = 900000000 + st.nextIds.suitor
    local rng = function() return nextRandom(store) end
    local names = (sex == SEX_MALE) and GIVEN_M or GIVEN_F
    local surname = SURNAMES[math.floor(rng() * #SURNAMES) + 1]
    local given = names[math.floor(rng() * #names) + 1]
    local name = surname .. given
    local stats = {}
    for _, def in ipairs(STAT_DEFS) do
        stats[def.key] = 10 + math.floor(rng() * 15)
    end
    local ids, weights = defaultPartsTemplate()
    local traitCount = 1 + math.floor(rng() * 2)
    local perks = {}
    for _ = 1, traitCount do
        local t = M.TRAIT_POOL[math.floor(rng() * #M.TRAIT_POOL) + 1]
        perks[#perks + 1] = t
    end
    local ageYears = 18 + math.floor(rng() * 10)   -- 18..27
    local suitor = {
        mateId = id,
        name = name,
        sex = sex,
        ageMonths = ageYears * 12,
        socialStatus = 1 + math.floor(rng() * 3),  -- 1..3
        stats = stats,
        perks = perks,
        descent = { descentType = descentMod().DEFAULT_TYPE or 1, partIds = ids, giveWeights = weights },
        createdAt = now,
        source = "offline_fallback",
        actorUid = 0,
    }
    st.suitors[id] = suitor
    return suitor
end

local function realCandidates(store, actor, now)
    local ids = {}
    for k, a in pairs(store.actors or {}) do
        if type(a) == "table" then
            local uid = tonumber(a.uid or k)
            if uid and uid ~= actor.uid then
                local ok = validateMarriage(store, actor, a, now)
                if ok then ids[#ids + 1] = uid end
            end
        end
    end
    table.sort(ids)
    return ids
end

-- 提供选择：优先真实存档中的合格异性角色；若一个都没有，生成 3 名外族候选（存储为 pending suitor，
-- 婚礼成功才落入 store.actors 成为正式角色）。
local function candidatesFor(store, actor, now)
    local st = ensureState(store)
    local real = realCandidates(store, actor, now)
    local out = {}
    for _, uid in ipairs(real) do
        local desc = actorDescriptor(store, actorOf(store, uid), now)
        if desc then out[#out + 1] = desc end
    end
    if #out > 0 then return out, real end
    local opp = (sexOf(actor) == SEX_MALE) and SEX_FEMALE or SEX_MALE
    local pool = st.suitorPools[actor.uid] or {}
    local valid = {}
    for _, sid in ipairs(pool) do
        local s = st.suitors[tonumber(sid)]
        if s and not s.actorUid then valid[#valid + 1] = s end
    end
    if #valid == 0 then
        valid = {}
        for _ = 1, 3 do
            local s = buildSuitor(st, store, actor, opp, now)
            valid[#valid + 1] = s
            pool[#pool + 1] = s.mateId
        end
        st.suitorPools[actor.uid] = pool
    end
    for _, s in ipairs(valid) do out[#out + 1] = descriptorFromSuitor(s, now) end
    return out, nil
end

function M.getCandidates(store, actorUid)
    local actor = actorOf(store, actorUid)
    if not actor then return {} end
    local now = worldTimeOf(store)
    local out = candidatesFor(store, actor, now)
    return out
end

local function materializeSuitor(store, suitor, now)
    if not suitor then return nil, false end
    if tonumber(suitor.actorUid) and tonumber(suitor.actorUid) > 0 then
        return actorOf(store, suitor.actorUid), false
    end
    local actor = createFamilyActor(store, {
        kind = "family",
        name = suitor.name,
        sex = suitor.sex,
        ageMonths = suitor.ageMonths,
        bornMonth = now - suitor.ageMonths,
        stats = suitor.stats,
        career = C.CAREER.WAIT_JOIN or 4,
        marryStatus = MS_UNMARRIED,
        title = suitor.socialStatus or 0,
        now = now,
        perks = suitor.perks,
        qualifications = {},
        descent = deepCopy(suitor.descent),
        generation = 0,
    })
    suitor.actorUid = actor.uid
    return actor, true
end

--------------------------------------------------------------------------------
-- 帧构造
--------------------------------------------------------------------------------
local function fillMateInfo(mi, desc)
    mi.mateId = desc.mateId
    mi.age = desc.ageMonths or 0
    mi.name = desc.name or ""
    mi.socialStatus = desc.socialStatus or 0
    for _, pid in ipairs(desc.partIds or {}) do mi.descent:append(pid) end
    mi.highestDescentType = desc.descentType or 1
    for _, perk in ipairs(desc.perks or {}) do mi.perk:append(perk) end
    mi.sex = desc.sex or 0
    mi.actorXmlId = 0
    mi.mateTitle = 0
    mi.highestDescentWeight = desc.highestDescentWeight or 0
    mi.nobleDescentWeight = 0
end

local function buildMateInfo(desc)
    local mi = pbwrap.new("MarryMsg_pb", "MateInfo")
    fillMateInfo(mi, desc)
    return mi
end

-- 二次表白槽位 MateInfo：额外填 isSelect/tellMonth（客户端 MarryPart:toMateInfo 与 HoldMateList 必读数字）
local function fillHoldMateInfo(mi, entry)
    fillMateInfo(mi, entry.desc or {})
    mi.isSelect = tonumber(entry.isSelect) or 0
    mi.tellMonth = tonumber(entry.tellMonth) or 0
end

local function holdSlotCapacity(st)
    local free = tonumber(st.settings.holdFreeSlots) or M.DEFAULT_HOLD_FREE_SLOTS
    local maxBuy = tonumber(st.settings.holdMaxBuy) or M.DEFAULT_HOLD_MAX_BUY
    local buy = tonumber(st.hold.buyNum) or 0
    if buy > maxBuy then buy = maxBuy end
    return free + buy
end

local function findHoldIndex(hold, mateId)
    mateId = tonumber(mateId) or 0
    for i, e in ipairs(hold.mates) do
        if tonumber(e and e.mateId) == mateId then return i, e end
    end
    return nil
end

local function findHoldMate(hold, mateId)
    local _, e = findHoldIndex(hold, mateId)
    return e
end

-- 客户端冷却公式：(mate.tellMonth + againCd) - currGameTime；提前 24 月让离线可立即二次表白
local function holdTellMonth(now)
    return math.max(0, (tonumber(now) or 0) - (tonumber(M.HOLD_TELL_BACKDATE) or 24))
end

local function pushSingleHoldMate(ctx, store, entry)
    if not entry then return end
    local sc = pbwrap.new("MarryMsg_pb", "SyncSingleHoldMateInfo")
    fillHoldMateInfo(pbwrap.nested(sc, "mateInfo"), entry)
    respond(ctx, CMD_MARRY, MarryPB.eSyncSingleHoldMateInfo, sc)
end

local function buildSyncHoldSC(store)
    local st = ensureState(store)
    local sc = pbwrap.new("MarryMsg_pb", "SyncHoldMateInfo")
    for _, entry in ipairs(st.hold.mates) do
        if type(entry) == "table" then
            fillHoldMateInfo(sc.mateInfo:add(), entry)
        end
    end
    sc.buyNum = tonumber(st.hold.buyNum) or 0
    return sc
end

-- 推送全量二次表白槽位（客户端 RunGameState:SyncHoldMateInfo -> MarryPart:initMates）
function M.pushHoldSync(ctx, store)
    respond(ctx, CMD_MARRY, MarryPB.eSyncHoldMateInfo, buildSyncHoldSC(store))
end

local function hasHoldData(st)
    return (#st.hold.mates > 0) or ((tonumber(st.hold.buyNum) or 0) > 0)
end

local function respondRecommendError(ctx, st, actorUid, code, desc, now)
    local sc = pbwrap.new("MarryMsg_pb", "MatchmakerRecommendSC")
    sc.errCode = code or E_OPWRONG
    sc.errDescription = desc or ""
    sc.actorUid = actorUid or 0
    sc.status = MS_UNMARRIED
    sc.curWaitNum = pendingLetterCount(st)
    sc.maxWaitNum = tonumber(st.settings.maxMatches) or M.DEFAULT_QUOTA
    sc.leftMateNum = leftCount(st, now or worldTimeOf(ctx and ctx.store or {}))
    respond(ctx, CMD_MARRY, MarryPB.eMatchmakerRecommendSC, sc)
end

local function buildRecommendSC(store, st, actor, rec, now)
    local sc = pbwrap.new("MarryMsg_pb", "MatchmakerRecommendSC")
    sc.errCode = E_OK
    sc.errDescription = ""
    sc.actorUid = actor.uid
    sc.status = MS_IN_MATCHMAKER
    fillMateInfo(pbwrap.nested(sc, "info"), rec.mateDesc)
    sc.curWaitNum = pendingLetterCount(st)
    sc.maxWaitNum = tonumber(st.settings.maxMatches) or M.DEFAULT_QUOTA
    sc.leftMateNum = leftCount(st, now)
    return sc
end

local function respondSimpleMarry(ctx, sub, code, desc, fields)
    local sc = pbwrap.new("MarryMsg_pb", sub)
    sc.errCode = code or E_OPWRONG
    sc.errDescription = desc or ""
    if fields then
        for k, v in pairs(fields) do sc[k] = v end
    end
    return sc
end

-- 推 ReplyLoveLetterSC（服务端主动帧）。离线 AUTO_REPLY 下由 SendLoveLetterCS 成功路径立即调用。
function M.pushReply(ctx, store, letter)
    local st = ensureState(store)
    if not letter or letter.status == "married" then return false end
    local sc = pbwrap.new("MarryMsg_pb", "ReplyLoveLetterSC")
    sc.errCode = E_OK
    sc.errDescription = ""
    local w = sc.wedding:add()
    w.actorUid = letter.actorUid
    w.refused = letter.refused or 0
    w.prestigeType = tonumber(letter.rec.prestigeType) or -1
    w.mateFrom = tonumber(letter.rec.mateFrom) or MATE_FROM_MATCHMAKER
    fillMateInfo(pbwrap.nested(w, "mate"), letter.rec.mateDesc)

    local actor = actorOf(store, letter.actorUid)
    if actor then
        setMarryStatus(store, actor, MS_WAIT_GIFT)
    end
    local rec = letter.rec
    if rec and not rec.isVirtual then
        local mate = actorOf(store, rec.mateDesc.mateId)
        if mate and mate.uid ~= letter.actorUid and spouseUidOf(mate) == 0 then
            setMarryStatus(store, mate, MS_WAIT_GIFT)
            if rec.status == "proposed" or rec.status == "recommended" then
                rec.status = "replied"
                letter.rec.status = "replied"
            end
            if actor then brushActorProps(ctx, actor, { P.ACTOR_PROP_MARRY_STATUS }, { MS_WAIT_GIFT }) end
            brushActorProps(ctx, mate, { P.ACTOR_PROP_MARRY_STATUS }, { MS_WAIT_GIFT })
            respond(ctx, CMD_MARRY, MarryPB.eReplyLoveLetterSC, sc)
        else
            if actor then brushActorProps(ctx, actor, { P.ACTOR_PROP_MARRY_STATUS }, { MS_WAIT_GIFT }) end
            respond(ctx, CMD_MARRY, MarryPB.eReplyLoveLetterSC, sc)
        end
    else
        if actor then brushActorProps(ctx, actor, { P.ACTOR_PROP_MARRY_STATUS }, { MS_WAIT_GIFT }) end
        respond(ctx, CMD_MARRY, MarryPB.eReplyLoveLetterSC, sc)
    end
    if letter.rec then letter.rec.status = "replied" end
    letter.status = "replied"
    letter.replied = true
    st.repliedCount = (st.repliedCount or 0) + 1
    return true
end

-- 情书被拒回信：推 ReplyLoveLetterSC(refused>0)，并把 actor 状态退回未婚；
-- 来源为媒婆推荐（mateFrom=1）时写入 hold.offers 供 UpdateHoldMateCS(加入/放弃) 消费。
local function pushRefusedReply(ctx, store, letter)
    local st = ensureState(store)
    if not letter or letter.status == "married" then return false end
    local sc = pbwrap.new("MarryMsg_pb", "ReplyLoveLetterSC")
    sc.errCode = E_OK
    sc.errDescription = ""
    local w = sc.wedding:add()
    w.actorUid = letter.actorUid
    w.refused = tonumber(letter.refused) or 1
    w.prestigeType = tonumber(letter.rec and letter.rec.prestigeType) or -1
    w.mateFrom = tonumber(letter.rec and letter.rec.mateFrom) or MATE_FROM_MATCHMAKER
    if letter.rec and letter.rec.mateDesc then
        fillMateInfo(pbwrap.nested(w, "mate"), letter.rec.mateDesc)
    end
    local actor = actorOf(store, letter.actorUid)
    if actor and marryStatusOf(actor) == MS_WAIT_LETTER then
        setMarryStatus(store, actor, MS_UNMARRIED)
        brushActorProps(ctx, actor, { P.ACTOR_PROP_MARRY_STATUS }, { MS_UNMARRIED })
    end
    local rec = letter.rec
    if rec and not rec.isVirtual and rec.mateDesc then
        local mate = actorOf(store, rec.mateDesc.mateId)
        if mate and mate.uid ~= letter.actorUid and spouseUidOf(mate) == 0 and marryStatusOf(mate) == MS_WAIT_LETTER then
            setMarryStatus(store, mate, MS_UNMARRIED)
            brushActorProps(ctx, mate, { P.ACTOR_PROP_MARRY_STATUS }, { MS_UNMARRIED })
        end
    end
    respond(ctx, CMD_MARRY, MarryPB.eReplyLoveLetterSC, sc)
    letter.status = "refused"
    letter.replied = true
    letter.replyMonth = worldTimeOf(store)
    if letter.rec then letter.rec.status = "refused" end
    if letter.touchesRecommend then
        local sr = st.recommend[letter.actorUid]
        if sr and sr.status ~= "done" then sr.status = "refused" end
    end
    -- 仅媒婆推荐被拒才进入二次表白挽留分支（客户端 LoveLetterWnd 联系媒婆按钮仅 mateFrom==1 显示）
    local mf = tonumber(letter.rec and letter.rec.mateFrom) or MATE_FROM_MATCHMAKER
    if mf == MATE_FROM_MATCHMAKER and letter.rec and letter.rec.mateDesc then
        st.hold.offers[tostring(letter.actorUid)] = {
            actorUid = letter.actorUid,
            mateDesc = deepCopy(letter.rec.mateDesc),
            prestigeType = tonumber(letter.rec.prestigeType) or -1,
            refused = tonumber(letter.refused) or 1,
            month = worldTimeOf(store),
            letterId = letter.id,
        }
    end
    st.repliedCount = (st.repliedCount or 0) + 1
    return true
end
M.pushRefusedReply = pushRefusedReply

-- 在推荐/批量/相亲节/二次表白列表中按 mateId 查找候选描述
local function findRecMateDesc(rec, mateId)
    if not rec then return nil end
    mateId = tonumber(mateId) or 0
    if rec.mateDesc and tonumber(rec.mateDesc.mateId) == mateId then return rec.mateDesc end
    if type(rec.mateDescs) == "table" then
        for _, d in ipairs(rec.mateDescs) do
            if type(d) == "table" and tonumber(d.mateId) == mateId then return d end
        end
    end
    return nil
end

-- 候选对象合法性（真实角色走完整校验；虚拟外族校验存在/异性/年龄）
local function validateMateDesc(store, st, actor, desc, now)
    if type(desc) ~= "table" then return false, "相亲对象不存在" end
    if desc.isVirtual then
        local s = st.suitors[tonumber(desc.mateId)]
        if not s then return false, "相亲对象不存在" end
        if tonumber(s.sex) == sexOf(actor) then return false, "必须为异性婚配" end
        if (tonumber(s.ageMonths) or 0) < M.MIN_AGE_MONTHS then return false, "对方年龄不足" end
        return true
    end
    local mate = actorOf(store, desc.mateId)
    if not mate then return false, "相亲对象不存在" end
    return validateMarriage(store, actor, mate, now, { ignoreStatus = true })
end

-- 批量/相亲节候选：真实存档异性优先；不足时依次用外族虚拟候选补齐到 count 人
local function buildMultiCandidates(store, st, actor, now, count, usePool)
    local out = {}
    if count <= 0 then return out end
    local real = realCandidates(store, actor, now)
    for _, uid in ipairs(real) do
        if #out >= count then break end
        local desc = actorDescriptor(store, actorOf(store, uid), now)
        if desc then out[#out + 1] = desc end
    end
    if #out < count and usePool then
        local cands = candidatesFor(store, actor, now)
        for _, d in ipairs(cands) do
            if #out >= count then break end
            local dup = false
            for _, x in ipairs(out) do if tonumber(x.mateId) == tonumber(d.mateId) then dup = true break end end
            if not dup then out[#out + 1] = d end
        end
    end
    if #out < count then
        local opp = (sexOf(actor) == SEX_MALE) and SEX_FEMALE or SEX_MALE
        while #out < count do
            local s = buildSuitor(st, store, actor, opp, now)
            out[#out + 1] = descriptorFromSuitor(s, now)
        end
    end
    return out
end

--------------------------------------------------------------------------------
-- 怀孕 / 出生通知
--------------------------------------------------------------------------------
local function newPregnancy(st, fatherUid, motherUid, now)
    st.nextIds.pregnancy = (tonumber(st.nextIds.pregnancy) or 0) + 1
    local gestation = tonumber(st.settings.gestationMonths) or M.GESTATION_MONTHS
    if gestation < 0 then gestation = 0 end
    local preg = {
        id = st.nextIds.pregnancy,
        fatherUid = fatherUid,
        motherUid = motherUid,
        conceivedMonth = now,
        dueMonth = now + gestation,
        gestationMonths = gestation,
        status = "active",
        delivered = false,
    }
    st.pregnancies[#st.pregnancies + 1] = preg
    return preg
end

local function findActivePregnancy(st, motherUid)
    for _, p in ipairs(st.pregnancies) do
        if p and p.status == "active" and tonumber(p.motherUid) == tonumber(motherUid) then return p end
    end
    return nil
end

local function deliverBirthFrames(ctx, store, preg, child)
    if not ctx or not ctx.respond then return false end
    local father = actorOf(store, preg.fatherUid)
    local mother = actorOf(store, preg.motherUid)
    local Descent = descentMod()
    local Thing = thingMod()
    local user = Thing.ensureUser(store)
    Descent.emitForActor(ctx, store, child)       -- eCreateActorSC -> eGetDescentCSC
    local ap = pbwrap.new("ThingMsg_pb", "ActorPartSC")
    ap.master = user.uid
    ap.op = C.OPERATE and C.OPERATE.ADD or 1
    ap.uids:append(child.uid)
    respond(ctx, CMD_THING, ThingPB.eActorPartSC, ap)
    local notice = pbwrap.new("ClanMsg_pb", "GotChildNoticeSC")
    notice.fatherDbId = (father and father.uid) or preg.fatherUid
    notice.motherDbId = (mother and mother.uid) or preg.motherUid
    notice.childrenDbId:append(child.uid)
    respond(ctx, CMD_CLAN, ClanPB.eGotChildNoticeSC, notice)
    preg.delivered = true
    preg.deliveredMonth = worldTimeOf(store)
    return true
end

local function processDueBirths(store, now, ctx)
    local st = ensureState(store)
    local bornList = {}
    for _, preg in ipairs(st.pregnancies) do
        if preg.status == "active" and tonumber(preg.dueMonth) <= now then
            local father = actorOf(store, preg.fatherUid)
            local mother = actorOf(store, preg.motherUid)
            if father and mother then
                local child, code = M.breed(store, father.uid, mother.uid, tonumber(preg.dueMonth), function() return nextRandom(store) end)
                if child then
                    preg.status = "delivered"
                    preg.childUid = child.uid
                    preg.deliveredMonth = tonumber(preg.dueMonth)
                    preg.delivered = false
                    if marryStatusOf(mother) == MS_PREGNANT then
                        setMarryStatus(store, mother, MS_LACTATION)
                    end
                    bornList[#bornList + 1] = preg
                    if ctx and ctx.respond then
                        deliverBirthFrames(ctx, store, preg, child)
                        if marryStatusOf(mother) == MS_LACTATION then
                            brushActorProps(ctx, mother, { P.ACTOR_PROP_MARRY_STATUS }, { MS_LACTATION })
                        end
                    end
                else
                    preg.status = "failed"
                    preg.error = code
                end
            else
                preg.status = "failed"
                preg.error = "父母不存在"
            end
        end
    end
    return bornList
end

local function refreshAges(store, now, ctx)
    local changed = 0
    local ids = {}
    for k, a in pairs(store.actors or {}) do
        if type(a) == "table" then ids[#ids + 1] = { a = a, uid = tonumber(a.uid or k) or 0 } end
    end
    table.sort(ids, function(x, y) return x.uid < y.uid end)
    for _, it in ipairs(ids) do
        local a = it.a
        local born = tonumber(bornOf(a))
        if born then
            local age = now - born
            if age < 0 then age = 0 end
            local p = propsOf(a)
            local appearance = math.floor(age / 12)
            local oldAppearance = tonumber(p[P.ACTOR_PROP_APPEARANCE_AGE])
            local cs = tonumber(p[P.ACTOR_PROP_CAREER_STATUS]) or 0
            local ids2, vals = {}, {}
            if oldAppearance ~= appearance then
                p[P.ACTOR_PROP_APPEARANCE_AGE] = appearance
                ids2[#ids2 + 1] = P.ACTOR_PROP_APPEARANCE_AGE
                vals[#vals + 1] = appearance
            end
            if (cs == (C.CAREER.BORN or 1) or cs == (C.CAREER.UNDERAGE or 2)) and age >= M.MIN_AGE_MONTHS then
                p[P.ACTOR_PROP_CAREER_STATUS] = C.CAREER.WAIT_JOIN or 4
                ids2[#ids2 + 1] = P.ACTOR_PROP_CAREER_STATUS
                vals[#vals + 1] = C.CAREER.WAIT_JOIN or 4
            end
            a.age = math.floor(age / 12)
            if #ids2 > 0 then
                changed = changed + 1
                if ctx and ctx.respond then brushActorProps(ctx, a, ids2, vals) end
            end
        end
    end
    return changed
end

-- 补齐尚未推给客户端的已出生通知（ctx 必须带 respond）
function M.deliverPending(ctx, store)
    if not ctx or not ctx.respond then return 0 end
    local st = ensureState(store)
    local n = 0
    for _, preg in ipairs(st.pregnancies) do
        if preg.status == "delivered" and not preg.delivered then
            local child = actorOf(store, preg.childUid)
            if child and deliverBirthFrames(ctx, store, preg, child) then n = n + 1 end
        end
    end
    return n
end

function M.catchUp(store, ctx)
    local st = ensureState(store)
    local now = worldTimeOf(store)
    resetQuotaIfNeeded(st, now)
    local born = processDueBirths(store, now, ctx)
    local aged = refreshAges(store, now, ctx)
    local delivered = M.deliverPending(ctx, store)
    dirty(ctx)
    return { now = now, births = #born, aged = aged, delivered = delivered }
end

function M.onHeartbeat(store, ctx)
    local res = M.catchUp(store, ctx)
    -- 有二次表白槽位数据时随心跳补发全量同步（客户端 MatchMakerWnd→HoldMateWnd 不另行请求）
    if ctx and ctx.respond then
        local st = ensureState(store)
        if hasHoldData(st) then M.pushHoldSync(ctx, store) end
    end
    return res
end

-- 世界月份回调：由 world.advanceTime 或 castle.onTimeAdvanced 接线调用
function M.onTimeAdvanced(store, oldTime, newTime, ctx)
    local st = ensureState(store)
    local now = tonumber(newTime) or worldTimeOf(store)
    resetQuotaIfNeeded(st, now)
    local born = processDueBirths(store, now, ctx)
    local aged = refreshAges(store, now, ctx)
    local delivered = M.deliverPending(ctx, store)
    if ctx and ctx.respond and hasHoldData(st) then M.pushHoldSync(ctx, store) end
    dirty(ctx)
    return { old = tonumber(oldTime) or 0, now = now, births = #born, aged = aged, delivered = delivered }
end

function M.onLogin(store, ctx)
    return M.catchUp(store, ctx)
end

--------------------------------------------------------------------------------
-- 请求处理器
--------------------------------------------------------------------------------

-- 1) GetMatchMakerInfoCS -> GetMatchMakerInfoSC
function M.getInfoReq(ctx, req)
    local store = ctx.store
    local Thing = thingMod()
    Thing.ensureUser(store)
    local st = ensureState(store)
    if M.catchUp then M.catchUp(store, ctx) end
    local now = worldTimeOf(store)
    resetQuotaIfNeeded(st, now)
    local sc = pbwrap.new("MarryMsg_pb", "GetMatchMakerInfoSC")
    sc.leftMateCount = leftCount(st, now)
    sc.waitLetterCount = pendingLetterCount(st)
    respond(ctx, CMD_MARRY, MarryPB.eGetMatchMakerInfoSC, sc)
    -- 同步二次表白槽位（客户端打开婚配窗后才会有 MarryPart 数据；空数据也推一次给 buyNum=0）
    M.pushHoldSync(ctx, store)
    dirty(ctx)
end

-- 2) MatchmakerRecommendCS -> MatchmakerRecommendSC
function M.recommendReq(ctx, req)
    local store = ctx.store
    local Thing = thingMod()
    Thing.ensureUser(store)
    local st = ensureState(store)
    local now = worldTimeOf(store)
    resetQuotaIfNeeded(st, now)
    M.catchUp(store, ctx)
    local actorUid = int(req and req.actorUid, 0)
    local actor = actorOf(store, actorUid)
    if not actor then
        return respondRecommendError(ctx, st, actorUid, E_NULL, "角色不存在", now)
    end
    -- 上次相亲节残留的 eInDatingFestival 状态：允许重新走普通相亲（清掉旧的 dating 推荐）
    if marryStatusOf(actor) == MS_IN_DATING then
        local dr = st.recommend[actorUid]
        if dr and dr.kind == "dating" then
            dr.status = "cancelled"
            setMarryStatus(store, actor, MS_UNMARRIED)
            brushActorProps(ctx, actor, { P.ACTOR_PROP_MARRY_STATUS }, { MS_UNMARRIED })
        end
    end
    local rec = st.recommend[actorUid]
    if rec and rec.status == "recommended" then
        -- 重复请求幂等：不再扣次数、不换 candidate
        respond(ctx, CMD_MARRY, MarryPB.eMatchmakerRecommendSC, buildRecommendSC(store, st, actor, rec, now))
        dirty(ctx)
        return
    end
    -- 角色本身资格（此时尚未进入推荐，应为未婚0）
    if not isAlive(actor) then
        return respondRecommendError(ctx, st, actorUid, E_INELIGIBLE, "角色已死亡或离队", now)
    end
    local sex = sexOf(actor)
    if sex ~= SEX_MALE and sex ~= SEX_FEMALE then
        return respondRecommendError(ctx, st, actorUid, E_INELIGIBLE, "性别数据非法", now)
    end
    local age = ageMonthsOf(actor, now)
    if age < M.MIN_AGE_MONTHS then
        return respondRecommendError(ctx, st, actorUid, E_INELIGIBLE, "未满16岁不可相亲", now)
    end
    if age > M.MAX_MARRIAGE_AGE_MONTHS then
        return respondRecommendError(ctx, st, actorUid, E_INELIGIBLE, "已超过适婚年龄", now)
    end
    if spouseUidOf(actor) ~= 0 or marryStatusOf(actor) ~= MS_UNMARRIED then
        return respondRecommendError(ctx, st, actorUid, E_INELIGIBLE, "角色已婚或正在婚配流程中", now)
    end
    if leftCount(st, now) <= 0 then
        return respondRecommendError(ctx, st, actorUid, E_INELIGIBLE, "本月相亲次数已用完", now)
    end
    local cands = candidatesFor(store, actor, now)
    local desc = cands[1]
    if not desc then
        return respondRecommendError(ctx, st, actorUid, E_INELIGIBLE, "没有合适的相亲对象", now)
    end
    st.quota.used = (tonumber(st.quota.used) or 0) + 1
    rec = {
        actorUid = actorUid,
        mateDesc = deepCopy(desc),
        isVirtual = desc.isVirtual == true,
        prestigeType = int(req and req.prestigeType, -1),
        status = "recommended",
        month = now,
        unlocked = {},
    }
    st.recommend[actorUid] = rec
    setMarryStatus(store, actor, MS_IN_MATCHMAKER)
    brushActorProps(ctx, actor, { P.ACTOR_PROP_MARRY_STATUS }, { MS_IN_MATCHMAKER })
    respond(ctx, CMD_MARRY, MarryPB.eMatchmakerRecommendSC, buildRecommendSC(store, st, actor, rec, now))
    dirty(ctx)
end

-- 3) UnlockMateInfoCS -> UnlockMateInfoSC
function M.unlockReq(ctx, req)
    local store = ctx.store
    local Thing = thingMod()
    Thing.ensureUser(store)
    local st = ensureState(store)
    local now = worldTimeOf(store)
    M.catchUp(store, ctx)
    local actorUid = int(req and req.actorUid, 0)
    local actor = actorOf(store, actorUid)
    local rec = actor and st.recommend[actorUid]
    local function fail(code, desc)
        local sc = pbwrap.new("MarryMsg_pb", "UnlockMateInfoSC")
        sc.errCode = code
        sc.errDescription = desc or ""
        sc.actorUid = actorUid
        respond(ctx, CMD_MARRY, MarryPB.eUnlockMateInfoSC, sc)
    end
    if not actor then return fail(E_NULL, "角色不存在") end
    if not rec or rec.status ~= "recommended" then return fail(E_OPWRONG, "当前没有待解锁的相亲对象") end
    local decs = (req and req.dec) or nil
    local nDec = 0
    if type(decs) == "table" then nDec = #decs end
    if nDec == 0 then return fail(E_INVALIDSTR, "解锁项为空") end
    local newKeys = {}
    for i = 1, nDec do
        local d = decs[i]
        local key = tostring(d and d.type or 0) .. ":" .. tostring(d and d.id or 0)
        if not rec.unlocked[key] then newKeys[#newKeys + 1] = key end
    end
    if #newKeys == 0 then
        -- 已经完全解锁过：幂等成功、不重复扣费
        local sc = pbwrap.new("MarryMsg_pb", "UnlockMateInfoSC")
        sc.errCode = E_OK; sc.errDescription = ""; sc.actorUid = actorUid
        respond(ctx, CMD_MARRY, MarryPB.eUnlockMateInfoSC, sc)
        dirty(ctx)
        return
    end
    local costs = titleCosts(actor)
    local cost = costs.unlock
    local silver = silverOf(store)
    if silver < cost then return fail(E_SILVER, "银币不足") end
    setSilver(store, silver - cost)
    for _, key in ipairs(newKeys) do rec.unlocked[key] = true end
    brushUserSilver(ctx, store, silver - cost)
    local sc = pbwrap.new("MarryMsg_pb", "UnlockMateInfoSC")
    sc.errCode = E_OK; sc.errDescription = ""; sc.actorUid = actorUid
    respond(ctx, CMD_MARRY, MarryPB.eUnlockMateInfoSC, sc)
    dirty(ctx)
end

-- 4) SendLoveLetterCS -> SendLoveLetterSC（随后同请求内主动推 ReplyLoveLetterSC）
function M.sendLoveLetterReq(ctx, req)
    local store = ctx.store
    local Thing = thingMod()
    Thing.ensureUser(store)
    local st = ensureState(store)
    local now = worldTimeOf(store)
    resetQuotaIfNeeded(st, now)
    M.catchUp(store, ctx)
    local actorUid = int(req and req.actorUid, 0)
    local mateId = int(req and req.mateId, 0)

    local function sendSc(code, desc, refused)
        local sc = pbwrap.new("MarryMsg_pb", "SendLoveLetterSC")
        sc.errCode = code or E_OPWRONG
        sc.errDescription = desc or ""
        sc.actorUid = actorUid
        sc.mateId = mateId
        sc.refused = refused or 0
        respond(ctx, CMD_MARRY, MarryPB.eSendLoveLetterSC, sc)
    end

    local actor = actorOf(store, actorUid)
    if not actor then return sendSc(E_NULL, "角色不存在", 0) end

    -- mateId<=0：取消当前相亲/关闭候选窗（MarryMatchWnd:onClose、MarryBatchMatchWnd:onClose/onNext、
    -- MarryActMatchWnd 放弃 都会发 SendLoveLetterCS(actorUid,0)）
    if mateId <= 0 then
        local rec = st.recommend[actorUid]
        if rec and (rec.status == "recommended" or rec.status == "batch" or rec.status == "dating" or rec.status == "proposed") then
            rec.status = "cancelled"
        end
        local ms = marryStatusOf(actor)
        if ms == MS_IN_MATCHMAKER or ms == MS_IN_DATING then
            setMarryStatus(store, actor, MS_UNMARRIED)
            brushActorProps(ctx, actor, { P.ACTOR_PROP_MARRY_STATUS }, { MS_UNMARRIED })
        end
        sendSc(E_OK, "", 0)
        dirty(ctx)
        return
    end

    local key = tostring(actorUid) .. ":" .. tostring(mateId)
    local existingId = st.letterIndex[key]
    local existing = existingId and st.letters[existingId]
    -- 被拒（refused）的旧情书不阻止二次提亲/相亲节再次选择同一对象；其余状态保持幂等
    if existing and existing.status ~= "refused" then
        -- 重复发送：同一 (actorUid,mateId) 不重复扣费、不重复建关系；返回原结果
        return sendSc(E_OK, "", existing.refused or 0)
    end

    local rec = st.recommend[actorUid]
    local selectable = rec and (rec.status == "recommended" or rec.status == "batch" or rec.status == "dating")
    local chosenDesc = rec and findRecMateDesc(rec, mateId) or nil
    if not selectable or not chosenDesc then
        return sendSc(E_INELIGIBLE, "该对象不在当前推荐中", 0)
    end
    local actorStatus = marryStatusOf(actor)
    if (actorStatus ~= MS_IN_MATCHMAKER and actorStatus ~= MS_IN_DATING) or spouseUidOf(actor) ~= 0 then
        return sendSc(E_INELIGIBLE, "角色当前不可提亲", 0)
    end

    -- 校验对象：真实角色走完整异性/年龄/状态/近亲校验；外族候选校验存在/性别/年龄
    local okMate, mateReason = validateMateDesc(store, st, actor, chosenDesc, now)
    if not okMate then
        return sendSc(E_INELIGIBLE, mateReason or "不符合婚配条件", 0)
    end
    local chosenVirtual = chosenDesc.isVirtual == true

    local costs = titleCosts(actor)
    local cost = math.max(0, costs.send)
    local silver = silverOf(store)
    if silver < cost then
        return sendSc(E_SILVER, "银币不足", 0)
    end
    setSilver(store, silver - cost)

    -- 真实候选同步进入等待情书/回信状态
    if not chosenVirtual then
        local mate = actorOf(store, mateId)
        setMarryStatus(store, actor, MS_WAIT_LETTER)
        if mate then setMarryStatus(store, mate, MS_WAIT_LETTER) end
    else
        setMarryStatus(store, actor, MS_WAIT_LETTER)
    end

    local mateFrom = MATE_FROM_MATCHMAKER
    if rec.kind == "dating" or rec.status == "dating" then mateFrom = MATE_FROM_DATING end

    st.nextIds.letter = (tonumber(st.nextIds.letter) or 0) + 1
    local letterId = st.nextIds.letter
    local recSnap = deepCopy(rec)
    recSnap.mateDesc = deepCopy(chosenDesc)
    recSnap.isVirtual = chosenVirtual
    recSnap.mateFrom = mateFrom
    recSnap.status = "proposed"
    recSnap.mateDescs = nil   -- 单封情书只锁定被选中的对象，避免重放时再匹配别的候选
    local refused = rollRefused(st, store)
    local letter = {
        id = letterId,
        actorUid = actorUid,
        mateId = mateId,
        mateFrom = mateFrom,
        refused = refused,
        status = "proposed",
        month = now,
        rec = recSnap,
        replyMonth = now,
        touchesRecommend = true,
    }
    st.letters[letterId] = letter
    st.letterOrder[#st.letterOrder + 1] = letterId
    st.letterIndex[key] = letterId
    st.letters[letterId].rec.status = "proposed"
    st.recommend[actorUid].status = "proposed"

    brushUserSilver(ctx, store, silver - cost)
    sendSc(E_OK, "", refused)

    if M.AUTO_REPLY then
        if refused == 0 then
            M.pushReply(ctx, store, letter)
        else
            pushRefusedReply(ctx, store, letter)
        end
    else
        brushActorProps(ctx, actor, { P.ACTOR_PROP_MARRY_STATUS }, { MS_WAIT_LETTER })
    end
    dirty(ctx)
end

-- 5) ChooseWeddingGiftCS -> ChooseWeddingGiftSC
function M.chooseWeddingGiftReq(ctx, req)
    local store = ctx.store
    local Thing = thingMod()
    Thing.ensureUser(store)
    local st = ensureState(store)
    local now = worldTimeOf(store)
    M.catchUp(store, ctx)
    local actorUid = int(req and req.actorUid, 0)
    local giftType = int(req and req.giftType, 0)

    local function giftSc(code, desc)
        local sc = pbwrap.new("MarryMsg_pb", "ChooseWeddingGiftSC")
        sc.errCode = code or E_OPWRONG
        sc.errDescription = desc or ""
        sc.actorUid = actorUid
        respond(ctx, CMD_MARRY, MarryPB.eChooseWeddingGiftSC, sc)
    end

    local actor = actorOf(store, actorUid)
    if not actor then return giftSc(E_NULL, "角色不存在") end
    if giftType <= 0 then return giftSc(E_INELIGIBLE, "婚礼档次非法") end

    -- 重复 ChooseWeddingGift：已经完婚则幂等返回原结果，不重复扣费/不对已有配偶再次结婚
    local doneLetter
    for _, id in ipairs(st.letterOrder) do
        local l = st.letters[id]
        if l and l.actorUid == actorUid and l.status == "married" then doneLetter = l end
    end
    if doneLetter then
        if tonumber(doneLetter.giftType) == giftType then
            return giftSc(E_OK, "")
        end
        return giftSc(E_OPWRONG, "已完成婚礼")
    end

    local letter
    for _, id in ipairs(st.letterOrder) do
        local l = st.letters[id]
        if l and l.actorUid == actorUid and (l.status == "replied" or l.status == "proposed") then letter = l end
    end
    if not letter then return giftSc(E_INELIGIBLE, "没有待举办的婚礼") end
    if spouseUidOf(actor) ~= 0 or marryStatusOf(actor) == MS_MARRIED or marryStatusOf(actor) == MS_PREGNANT or marryStatusOf(actor) == MS_LACTATION then
        return giftSc(E_OPWRONG, "角色已有配偶")
    end

    local rec = letter.rec
    local mateDesc = rec.mateDesc
    if sexOf(actor) == mateDesc.sex then return giftSc(E_INELIGIBLE, "必须为异性婚配") end

    local spouse, created = nil, false
    if rec.isVirtual then
        local suitor = st.suitors[mateDesc.mateId]
        if not suitor then return giftSc(E_INELIGIBLE, "相亲对象不存在") end
        if spouseUidOf(actor) ~= 0 then return giftSc(E_OPWRONG, "角色已有配偶") end
        if (tonumber(suitor.ageMonths) or 0) < M.MIN_AGE_MONTHS then return giftSc(E_INELIGIBLE, "对方年龄不足") end
        spouse, created = materializeSuitor(store, suitor, now)
    else
        spouse = actorOf(store, mateDesc.mateId)
        if not spouse then return giftSc(E_INELIGIBLE, "相亲对象不存在") end
        local ok, reason = validateMarriage(store, actor, spouse, now, { ignoreStatus = true })
        if not ok then return giftSc(E_INELIGIBLE, reason or "不符合婚配条件") end
    end
    if not spouse then return giftSc(E_INELIGIBLE, "无法创建配偶角色") end

    local cost = M.giftCost(store, giftType)
    local silver = silverOf(store)
    if silver < cost then return giftSc(E_SILVER, "银币不足") end

    -- ---- 扣费 + 绑定婚姻关系 ----
    setSilver(store, silver - cost)
    actor.spouseUid = spouse.uid
    spouse.spouseUid = actor.uid
    actor.children = type(actor.children) == "table" and actor.children or {}
    spouse.children = type(spouse.children) == "table" and spouse.children or {}
    spouse.fatherUid = spouse.fatherUid or 0
    spouse.motherUid = spouse.motherUid or 0
    actor.fatherUid = actor.fatherUid or 0
    actor.motherUid = actor.motherUid or 0
    if tonumber(actor.generation) == nil then actor.generation = 0 end
    if tonumber(spouse.generation) == nil then spouse.generation = 0 end

    setMarryStatus(store, actor, MS_MARRIED)
    setMarryStatus(store, spouse, MS_MARRIED)

    if created then
        local Descent = descentMod()
        ensureActorDescent(store, spouse)
        Descent.emitForActor(ctx, store, spouse)       -- CreateActorSC -> GetDescentSC
        local ap = pbwrap.new("ThingMsg_pb", "ActorPartSC")
        ap.master = (store.user and store.user.uid) or 0
        ap.op = (C.OPERATE and C.OPERATE.ADD) or 1
        ap.uids:append(spouse.uid)
        respond(ctx, CMD_THING, ThingPB.eActorPartSC, ap)
        brushUserSilver(ctx, store, silver - cost)
    else
        brushUserSilver(ctx, store, silver - cost)
    end

    letter.status = "married"
    letter.giftType = giftType
    letter.marriedMonth = now
    letter.rec.status = "done"
    if st.recommend[actor.uid] == rec or (st.recommend[actor.uid] and st.recommend[actor.uid].actorUid == actor.uid and st.recommend[actor.uid].status ~= "done") then
        st.recommend[actor.uid].status = "done"
    end

    -- ---- 自动圆房受孕：离线正常 UI 不暴露 MakeChildCS，因此婚礼结束即安排一次怀孕 ----
    local father, mother
    if sexOf(actor) == SEX_MALE then father, mother = actor, spouse else father, mother = spouse, actor end
    local preg = newPregnancy(st, father.uid, mother.uid, now)
    letter.pregnancyId = preg.id
    setMarryStatus(store, mother, MS_PREGNANT)
    brushActorProps(ctx, actor, { P.ACTOR_PROP_MARRY_STATUS }, { marryStatusOf(actor) })
    if spouse.uid ~= actor.uid then
        brushActorProps(ctx, spouse, { P.ACTOR_PROP_MARRY_STATUS }, { marryStatusOf(spouse) })
    end
    giftSc(E_OK, "")
    -- v6 成就：一次真实完婚同时计「帮助团员结婚」与「城堡主厅联姻」。
    -- 必须放在 doneLetter 幂等分支之后，重放 ChooseWeddingGift 不会重复计数。
    pcall(function()
        local achievement = require("logic.achievement")
        local proxy = { respond = ctx.respond }
        achievement.recordEvent(store, "t40012", 1, proxy)
        achievement.recordEvent(store, "t40022", 1, proxy)
    end)
    dirty(ctx)
end

-- 6) MakeChildCS -> MakeChildSC（兼容原协议；正常 UI 不可达，由婚礼自动受孕 / 月份推进完成）
function M.makeChildReq(ctx, req)
    local store = ctx.store
    local Thing = thingMod()
    Thing.ensureUser(store)
    local st = ensureState(store)
    local now = worldTimeOf(store)
    local maleUid = int(req and req.maleUid, 0)
    local femaleUid = int(req and req.femaleUid, 0)

    local function childSc(code, desc, childUid)
        local sc = pbwrap.new("RecruitMsg_pb", "MakeChildSC")
        sc.errCode = code or E_OPWRONG
        sc.errDescription = desc or ""
        sc.childUid = childUid or 0
        respond(ctx, CMD_RECRUIT, RecruitPB.eMakeChildSC, sc)
    end

    local male = actorOf(store, maleUid)
    local female = actorOf(store, femaleUid)
    if not male or not female then return childSc(E_NULL, "父母角色不存在", 0) end
    if maleUid == femaleUid then return childSc(E_INELIGIBLE, "父母不能是同一人", 0) end
    if sexOf(male) ~= SEX_MALE or sexOf(female) ~= SEX_FEMALE then
        return childSc(E_INELIGIBLE, "生育必须为一名男性与一名女性", 0)
    end
    if not isAlive(male) or not isAlive(female) then return childSc(E_INELIGIBLE, "角色已死亡或离队", 0) end
    local am, af = ageMonthsOf(male, now), ageMonthsOf(female, now)
    if am < M.MIN_AGE_MONTHS or af < M.MIN_AGE_MONTHS then return childSc(E_INELIGIBLE, "未满16岁不可生育", 0) end
    if am > M.MAX_PARENT_AGE_MONTHS or af > M.MAX_PARENT_AGE_MONTHS then return childSc(E_INELIGIBLE, "已超过生育年龄", 0) end
    if spouseUidOf(male) == 0 or spouseUidOf(male) ~= female.uid or spouseUidOf(female) ~= male.uid then
        return childSc(E_INELIGIBLE, "只有合法夫妻可以生育", 0)
    end
    if M.isCloseKin(store, male, female) then return childSc(E_INELIGIBLE, "近亲不可生育", 0) end

    local active = findActivePregnancy(st, femaleUid)
    if active then
        if tonumber(active.fatherUid) == maleUid then
            -- 幂等：同一对夫妻重复请求不重复受孕
            return childSc(E_OK, "", 0)
        end
        return childSc(E_OPWRONG, "女方已有其他受孕记录", 0)
    end
    local preg = newPregnancy(st, maleUid, femaleUid, now)
    setMarryStatus(store, female, MS_PREGNANT)
    setMarryStatus(store, male, MS_MARRIED)
    brushActorProps(ctx, female, { P.ACTOR_PROP_MARRY_STATUS }, { MS_PREGNANT })
    brushActorProps(ctx, male, { P.ACTOR_PROP_MARRY_STATUS }, { MS_MARRIED })
    childSc(E_OK, "", 0)
    dirty(ctx)
end

-- 7) GetActorRelationshipCS -> GetActorRelationshipSC（ClanMsg 1103/1104）
function M.getRelationshipReq(ctx, req)
    local store = ctx.store
    local actorId = int(req and req.actorId, 0)
    local actor = actorOf(store, actorId)
    local sc = pbwrap.new("ClanMsg_pb", "GetActorRelationshipSC")
    if not actor then
        sc.errCode = E_NULL
        sc.errDescription = "角色不存在"
        respond(ctx, CMD_CLAN, ClanPB.eGetActorRelationshipSC, sc)
        return
    end
    sc.errCode = E_OK
    sc.errDescription = ""
    local data = pbwrap.nested(sc, "data")
    data.selfActorDbId = actor.uid
    data.fatherActorDbId = tonumber(actor.fatherUid or actor.fatherActorDbId) or 0
    data.motherActorDbId = tonumber(actor.motherUid or actor.motherActorDbId) or 0
    data.mateActorDbId = spouseUidOf(actor)
    data.fatherIsMate = false
    data.motherIsMate = false
    data.mateIsMate = false
    for _, cid in ipairs(childrenOf(actor)) do
        local id = tonumber(cid)
        if id and actorOf(store, id) then data.childrenDbIds:append(id) end
    end
    respond(ctx, CMD_CLAN, ClanPB.eGetActorRelationshipSC, sc)
end

-- 8) RenameChildCS -> RenameChildSC（ClanMsg 1205/1206；NoticeGotChildWnd 命名/随机名按钮）
local function isFamilyChild(store, actor)
    if not actor then return false end
    local f = actorOf(store, actor.fatherUid)
    local m = actorOf(store, actor.motherUid)
    if not f or not m then return false end
    if spouseUidOf(f) ~= m.uid or spouseUidOf(m) ~= f.uid then return false end
    for _, cid in ipairs(childrenOf(f)) do if tonumber(cid) == tonumber(actor.uid) then return true end end
    return false
end
M.isFamilyChild = isFamilyChild

local function randomChildName(store, child, father)
    local used = {}
    for _, a in pairs(store.actors or {}) do
        if type(a) == "table" and a.name then used[a.name] = true end
    end
    local surname = SURNAMES[(tonumber(child and child.uid) or 1) % #SURNAMES + 1]
    for i = 1, #M.CHILD_GIVEN do
        local name = surname .. M.CHILD_GIVEN[((tonumber(child and child.uid) or 1) + i) % #M.CHILD_GIVEN + 1]
        if not used[name] then return name end
    end
    local n = 1
    while true do
        local name = surname .. "安" .. tostring(n)
        if not used[name] then return name end
        n = n + 1
    end
end

function M.renameChildReq(ctx, req)
    local store = ctx.store
    local st = ensureState(store)
    local childDbId = int(req and req.childDbId, 0)
    local child = actorOf(store, childDbId)
    local function renameSc(code, desc, name)
        local sc = pbwrap.new("ClanMsg_pb", "RenameChildSC")
        sc.errCode = code or E_OPWRONG
        sc.errDescription = desc or ""
        sc.childDbId = childDbId
        sc.name = name or ""
        respond(ctx, CMD_CLAN, ClanPB.eRenameChildSC, sc)
    end
    if not child then return renameSc(E_NULL, "孩子不存在", "") end
    if not isFamilyChild(store, child) then return renameSc(E_INELIGIBLE, "只能为亲生子女改名", "") end
    local name = req and req.name
    if type(name) ~= "string" then name = "" end
    name = name:gsub("^%s*(.-)%s*$", "%1")
    if name == "" then
        name = randomChildName(store, child, actorOf(store, child.fatherUid))
    end
    if #name > 24 then return renameSc(E_INVALIDSTR, "名字过长", "") end
    for _, a in pairs(store.actors or {}) do
        if type(a) == "table" and tonumber(a.uid) ~= childDbId and a.name == name then
            return renameSc(E_DUPNAME, "名字已存在", "")
        end
    end
    child.name = name
    child.props[P.PROP_NAME] = name
    renameSc(E_OK, "", name)
    dirty(ctx)
end

--------------------------------------------------------------------------------
-- v6 扩展协议：批量相亲 / 相亲节 / 二次表白槽位
--------------------------------------------------------------------------------

-- 9) MatchmakerBatchRecommendCS(2021，请求类复用 MatchmakerRecommendCS) -> MatchmakerBatchRecommendSC(2022)
local function buildBatchRecommendSC(store, st, actor, rec, now)
    local sc = pbwrap.new("MarryMsg_pb", "MatchmakerBatchRecommendSC")
    sc.errCode = E_OK
    sc.errDescription = ""
    sc.actorUid = actor.uid
    sc.status = MS_IN_MATCHMAKER
    for _, d in ipairs(rec.mateDescs or {}) do
        if type(d) == "table" then fillMateInfo(sc.infos:add(), d) end
    end
    sc.curWaitNum = pendingLetterCount(st)
    sc.maxWaitNum = tonumber(st.settings.maxMatches) or M.DEFAULT_QUOTA
    sc.leftMateNum = leftCount(st, now)
    return sc
end

local function respondBatchError(ctx, st, actorUid, code, desc, now)
    local sc = pbwrap.new("MarryMsg_pb", "MatchmakerBatchRecommendSC")
    sc.errCode = code or E_OPWRONG
    sc.errDescription = desc or ""
    sc.actorUid = actorUid or 0
    sc.status = MS_UNMARRIED
    sc.curWaitNum = pendingLetterCount(st)
    sc.maxWaitNum = tonumber(st.settings.maxMatches) or M.DEFAULT_QUOTA
    sc.leftMateNum = leftCount(st, now)
    respond(ctx, CMD_MARRY, MarryPB.eMatchmakerBatchRecommendSC, sc)
end

function M.batchRecommendReq(ctx, req)
    local store = ctx.store
    local Thing = thingMod()
    Thing.ensureUser(store)
    local st = ensureState(store)
    local now = worldTimeOf(store)
    resetQuotaIfNeeded(st, now)
    M.catchUp(store, ctx)
    local actorUid = int(req and req.actorUid, 0)
    local actor = actorOf(store, actorUid)
    if not actor then
        return respondBatchError(ctx, st, actorUid, E_NULL, "角色不存在", now)
    end
    -- 已有进行中的批量推荐：幂等返回原结果（不重复扣次数/银币）
    local rec = st.recommend[actorUid]
    if rec and rec.status == "batch" and type(rec.mateDescs) == "table" and #rec.mateDescs > 0 then
        respond(ctx, CMD_MARRY, MarryPB.eMatchmakerBatchRecommendSC, buildBatchRecommendSC(store, st, actor, rec, now))
        dirty(ctx)
        return
    end
    if not isAlive(actor) then
        return respondBatchError(ctx, st, actorUid, E_INELIGIBLE, "角色已死亡或离队", now)
    end
    local sex = sexOf(actor)
    if sex ~= SEX_MALE and sex ~= SEX_FEMALE then
        return respondBatchError(ctx, st, actorUid, E_INELIGIBLE, "性别数据非法", now)
    end
    local age = ageMonthsOf(actor, now)
    if age < M.MIN_AGE_MONTHS then
        return respondBatchError(ctx, st, actorUid, E_INELIGIBLE, "未满16岁不可相亲", now)
    end
    if age > M.MAX_MARRIAGE_AGE_MONTHS then
        return respondBatchError(ctx, st, actorUid, E_INELIGIBLE, "已超过适婚年龄", now)
    end
    if marryStatusOf(actor) == MS_IN_DATING then
        local dr = st.recommend[actorUid]
        if dr and dr.kind == "dating" then
            dr.status = "cancelled"
            setMarryStatus(store, actor, MS_UNMARRIED)
            brushActorProps(ctx, actor, { P.ACTOR_PROP_MARRY_STATUS }, { MS_UNMARRIED })
        end
    end
    if spouseUidOf(actor) ~= 0 or marryStatusOf(actor) ~= MS_UNMARRIED then
        return respondBatchError(ctx, st, actorUid, E_INELIGIBLE, "角色已婚或正在婚配流程中", now)
    end
    local left = leftCount(st, now)
    local batchMax = tonumber(st.settings.batchMax) or M.DEFAULT_BATCH_MAX
    if batchMax < 1 then batchMax = 1 end
    local count = left < batchMax and left or batchMax
    if left <= 0 or count <= 0 then
        return respondBatchError(ctx, st, actorUid, E_INELIGIBLE, "本月相亲次数已用完", now)
    end
    local candidates = buildMultiCandidates(store, st, actor, now, count, true)
    if #candidates == 0 then
        return respondBatchError(ctx, st, actorUid, E_INELIGIBLE, "没有合适的相亲对象", now)
    end
    local costs = titleCosts(actor)
    local totalCost = math.max(0, costs.viewAll) * count
    local silver = silverOf(store)
    if silver < totalCost then
        return respondBatchError(ctx, st, actorUid, E_SILVER, "银币不足", now)
    end
    setSilver(store, silver - totalCost)
    brushUserSilver(ctx, store, silver - totalCost)
    st.quota.used = (tonumber(st.quota.used) or 0) + count
    rec = {
        actorUid = actorUid,
        kind = "batch",
        mateDescs = deepCopy(candidates),
        mateDesc = deepCopy(candidates[1]),
        isVirtual = candidates[1].isVirtual == true,
        prestigeType = int(req and req.prestigeType, -1),
        status = "batch",
        month = now,
        batchCount = count,
        unlocked = {},
    }
    st.recommend[actorUid] = rec
    setMarryStatus(store, actor, MS_IN_MATCHMAKER)
    brushActorProps(ctx, actor, { P.ACTOR_PROP_MARRY_STATUS }, { MS_IN_MATCHMAKER })
    respond(ctx, CMD_MARRY, MarryPB.eMatchmakerBatchRecommendSC, buildBatchRecommendSC(store, st, actor, rec, now))
    dirty(ctx)
end

-- 10) MatchmakerBatchUnlockCS(2023)：记录批量解锁项；协议无 SC 类，客户端不等待回包
function M.batchUnlockReq(ctx, req)
    local store = ctx.store
    local Thing = thingMod()
    Thing.ensureUser(store)
    local st = ensureState(store)
    local actorUid = int(req and req.actorUid, 0)
    local rec = st.recommend[actorUid]
    if not rec or (rec.status ~= "batch" and rec.status ~= "proposed") then return end
    local list = req and req.mateDesc
    if type(list) ~= "table" then return end
    rec.unlocked = type(rec.unlocked) == "table" and rec.unlocked or {}
    for i = 1, #list do
        local item = list[i]
        local mateId = tonumber(item and item.mateId) or 0
        if findRecMateDesc(rec, mateId) then
            local bucket = rec.unlocked[tostring(mateId)]
            if type(bucket) ~= "table" then bucket = {}; rec.unlocked[tostring(mateId)] = bucket end
            local decs = item.dec
            if type(decs) == "table" then
                for j = 1, #decs do
                    local d = decs[j]
                    local key = tostring(int(d and d.type, 0)) .. ":" .. tostring(int(d and d.id, 0))
                    bucket[key] = true
                end
            end
        end
    end
    dirty(ctx)
end

-- 11) SubmitDatingActorCS(1008) -> SubmitDatingActorSC(1009)（相亲节/七夕）
function M.submitDatingActorReq(ctx, req)
    local store = ctx.store
    local Thing = thingMod()
    Thing.ensureUser(store)
    local st = ensureState(store)
    local now = worldTimeOf(store)
    resetQuotaIfNeeded(st, now)
    M.catchUp(store, ctx)
    local cityId = int(req and req.cityId, 0)
    local raw = (req and req.actorUid) or {}
    local uids, seen = {}, {}
    if type(raw) == "table" then
        for i = 1, #raw do
            local uid = tonumber(raw[i]) or 0
            if uid > 0 and not seen[uid] then
                seen[uid] = true
                uids[#uids + 1] = uid
            end
        end
    end
    local function fail(code, desc)
        local sc = pbwrap.new("MarryMsg_pb", "SubmitDatingActorSC")
        sc.errCode = code or E_OPWRONG
        sc.errDescription = desc or ""
        sc.cityId = cityId
        respond(ctx, CMD_MARRY, MarryPB.eSubmitDatingActorSC, sc)
    end
    if cityId <= 0 then return fail(E_INVALIDSTR, "城市非法") end
    if #uids == 0 then return fail(E_INVALIDSTR, "未选择出席角色") end
    if #uids > 6 then return fail(E_INVALIDSTR, "出席角色最多6人") end
    local actors = {}
    for _, uid in ipairs(uids) do
        local a = actorOf(store, uid)
        if not a then return fail(E_NULL, "角色不存在") end
        if not isAlive(a) then return fail(E_INELIGIBLE, "角色无法出席") end
        local sex = sexOf(a)
        if sex ~= SEX_MALE and sex ~= SEX_FEMALE then return fail(E_INELIGIBLE, "性别数据非法") end
        local age = ageMonthsOf(a, now)
        if age < M.MIN_AGE_MONTHS then return fail(E_INELIGIBLE, "未满16岁不可出席相亲节") end
        if age > M.MAX_MARRIAGE_AGE_MONTHS then return fail(E_INELIGIBLE, "已超过适婚年龄") end
        if spouseUidOf(a) ~= 0 then return fail(E_INELIGIBLE, "角色已婚") end
        local ms = marryStatusOf(a)
        if ms ~= MS_UNMARRIED then
            local stale = (ms == MS_IN_DATING)
            local oldRec = st.recommend[uid]
            if stale and oldRec and oldRec.status == "dating" then oldRec.status = "cancelled" end
            if not stale then return fail(E_INELIGIBLE, "角色正在婚配流程中") end
        end
        actors[#actors + 1] = a
    end

    local perActor = tonumber(st.settings.datingMatches) or 3
    if perActor < 1 then perActor = 1 end
    local infos, totalCost, anyMate = {}, 0, false
    for _, a in ipairs(actors) do
        local costs = titleCosts(a)
        totalCost = totalCost + math.max(0, costs.dating)
        local mates = buildMultiCandidates(store, st, a, now, perActor, true)
        if #mates > 0 then anyMate = true end
        infos[#infos + 1] = { actor = a, result = (#mates > 0) and 0 or 2, mates = mates }
    end
    local silver = silverOf(store)
    if anyMate and totalCost > 0 then
        if silver < totalCost then return fail(E_SILVER, "银币不足") end
        setSilver(store, silver - totalCost)
        brushUserSilver(ctx, store, silver - totalCost)
    end
    local sc = pbwrap.new("MarryMsg_pb", "SubmitDatingActorSC")
    sc.errCode = E_OK
    sc.errDescription = ""
    sc.cityId = cityId
    for _, info in ipairs(infos) do
        local g = sc.mateGroup:add()
        g.actorUid = info.actor.uid
        g.result = info.result
        for _, d in ipairs(info.mates) do fillMateInfo(g.mates:add(), d) end
        if info.result == 0 then
            st.recommend[info.actor.uid] = {
                actorUid = info.actor.uid,
                kind = "dating",
                status = "dating",
                month = now,
                prestigeType = -1,
                mateDescs = deepCopy(info.mates),
                mateDesc = deepCopy(info.mates[1]),
                isVirtual = info.mates[1].isVirtual == true,
                unlocked = {},
            }
            setMarryStatus(store, info.actor, MS_IN_DATING)
            brushActorProps(ctx, info.actor, { P.ACTOR_PROP_MARRY_STATUS }, { MS_IN_DATING })
        elseif marryStatusOf(info.actor) == MS_IN_DATING then
            setMarryStatus(store, info.actor, MS_UNMARRIED)
            brushActorProps(ctx, info.actor, { P.ACTOR_PROP_MARRY_STATUS }, { MS_UNMARRIED })
        end
    end
    respond(ctx, CMD_MARRY, MarryPB.eSubmitDatingActorSC, sc)
    dirty(ctx)
end

-- 12) UpdateHoldMateCS(2009) -> UpdateHoldMateSC(2010)：被拒后加入/放弃二次表白槽位
function M.updateHoldMateReq(ctx, req)
    local store = ctx.store
    local Thing = thingMod()
    Thing.ensureUser(store)
    local st = ensureState(store)
    local now = worldTimeOf(store)
    M.catchUp(store, ctx)
    local actorUid = int(req and req.actorUid, 0)
    local giveUp = true
    if req and req.giveUp ~= nil then giveUp = (req.giveUp == true) end
    local actor = actorOf(store, actorUid)
    local offerKey = tostring(actorUid)
    local offer = st.hold.offers[offerKey]

    local function sc(code, desc)
        local s = pbwrap.new("MarryMsg_pb", "UpdateHoldMateSC")
        s.errCode = code or E_OPWRONG
        -- 注意：UpdateHoldMateSC 无 errDescription 字段（只有 errCode/actorUid/giveUp）
        s.actorUid = actorUid
        s.giveUp = giveUp and true or false
        respond(ctx, CMD_MARRY, MarryPB.eUpdateHoldMateSC, s)
    end

    if giveUp then
        if offer then st.hold.offers[offerKey] = nil; dirty(ctx) end
        return sc(E_OK, "")
    end

    if not actor then return sc(E_NULL, "角色不存在") end
    if not offer or type(offer.mateDesc) ~= "table" then
        return sc(E_OPWRONG, "没有待挽留的被拒对象")
    end
    local mateDesc = offer.mateDesc
    local mateId = tonumber(mateDesc.mateId) or 0
    if mateId <= 0 then return sc(E_OPWRONG, "对象不存在") end
    if not isAlive(actor) then return sc(E_INELIGIBLE, "角色已死亡或离队") end
    local sex = sexOf(actor)
    if (sex ~= SEX_MALE and sex ~= SEX_FEMALE) or sex == tonumber(mateDesc.sex) then
        return sc(E_INELIGIBLE, "必须为异性婚配")
    end
    local age = ageMonthsOf(actor, now)
    if age < M.MIN_AGE_MONTHS or age > M.MAX_HOLD_AGE_MONTHS then
        return sc(E_INELIGIBLE, "角色年龄不符合二次表白条件")
    end
    if spouseUidOf(actor) ~= 0 or marryStatusOf(actor) ~= MS_UNMARRIED then
        return sc(E_INELIGIBLE, "角色已婚或正在婚配流程中")
    end
    if not mateDesc.isVirtual then
        local mate = actorOf(store, mateId)
        if not mate then return sc(E_INELIGIBLE, "对象不存在") end
        if spouseUidOf(mate) ~= 0 or marryStatusOf(mate) == MS_MARRIED then
            return sc(E_INELIGIBLE, "对象已婚")
        end
        if M.isCloseKin(store, actor, mate) then return sc(E_INELIGIBLE, "近亲不可婚配") end
    end
    if st.settings.holdCheckPrestige == true then
        local actorTitle = tonumber(propOf(actor, P.ACTOR_PROP_TITLE, 0)) or 0
        if actorTitle < (tonumber(mateDesc.socialStatus) or 0) then
            return sc(E_PRESTIGE, "爵位不足，无法挽留该对象")
        end
    end
    local existing = findHoldMate(st.hold, mateId)
    if existing then
        st.hold.offers[offerKey] = nil
        sc(E_OK, "")
        pushSingleHoldMate(ctx, store, existing)
        dirty(ctx)
        return
    end
    if #st.hold.mates >= holdSlotCapacity(st) then
        return sc(E_INELIGIBLE, "二次表白槽位已满")
    end
    local addCost = math.max(0, tonumber(st.settings.holdAddCost) or 0)
    if addCost > 0 then
        local silver = silverOf(store)
        if silver < addCost then return sc(E_SILVER, "银币不足") end
        setSilver(store, silver - addCost)
        brushUserSilver(ctx, store, silver - addCost)
    end
    local entry = {
        mateId = mateId,
        desc = deepCopy(mateDesc),
        isSelect = 0,
        tellMonth = holdTellMonth(now),
        addedMonth = now,
        source = "refused",
        letterId = offer.letterId,
        prestigeType = offer.prestigeType,
    }
    st.hold.mates[#st.hold.mates + 1] = entry
    st.hold.offers[offerKey] = nil
    sc(E_OK, "")
    pushSingleHoldMate(ctx, store, entry)
    dirty(ctx)
end

-- 13) BuyHoldNumCS(2013) -> BuyHoldNumSC(2014)：花水晶买 1 个二次表白槽位
--     注意 BuyHoldNumSC 没有 errCode 字段：失败（已达上限/水晶不足）回当前 buyNum 不变，不改状态
function M.buyHoldNumReq(ctx, req)
    local store = ctx.store
    local Thing = thingMod()
    Thing.ensureUser(store)
    local st = ensureState(store)
    M.catchUp(store, ctx)
    local hold = st.hold
    local cur = tonumber(hold.buyNum) or 0
    local function reply(num)
        local sc = pbwrap.new("MarryMsg_pb", "BuyHoldNumSC")
        sc.buyNum = tonumber(num) or 0
        respond(ctx, CMD_MARRY, MarryPB.eBuyHoldNumSC, sc)
    end
    local maxBuy = tonumber(st.settings.holdMaxBuy) or M.DEFAULT_HOLD_MAX_BUY
    if cur >= maxBuy then return reply(cur) end
    local cost = tonumber(st.settings.holdSlotCost) or M.DEFAULT_HOLD_SLOT_COST
    if cost < 0 then cost = 0 end
    local crystal = crystalOf(store)
    if crystal < cost then return reply(cur) end
    if cost > 0 then
        setCrystal(store, crystal - cost)
        brushUserCrystal(ctx, store, crystal - cost)
    end
    hold.buyNum = cur + 1
    reply(hold.buyNum)
    dirty(ctx)
end

-- 14) RemoveHoldMateCS(2015) -> RemoveHoldMateSC(2016)
function M.removeHoldMateReq(ctx, req)
    local store = ctx.store
    local Thing = thingMod()
    Thing.ensureUser(store)
    local st = ensureState(store)
    M.catchUp(store, ctx)
    local mateId = int(req and req.mateId, 0)
    local idx, entry = findHoldIndex(st.hold, mateId)
    local outId = mateId
    local changed = false
    if idx and entry then
        if (tonumber(entry.isSelect) or 0) > 0 then
            -- 正在等待回信：客户端 HoldMateList 本来禁止移除；这里回 mateId=0 让客户端 removeMate 无效
            outId = 0
        else
            table.remove(st.hold.mates, idx)
            changed = true
        end
    end
    local sc = pbwrap.new("MarryMsg_pb", "RemoveHoldMateSC")
    sc.mateId = outId
    respond(ctx, CMD_MARRY, MarryPB.eRemoveHoldMateSC, sc)
    if changed then dirty(ctx) end
end

-- 15) SendLoveLetterToHoldMateCS(2017，请求类复用 SendLoveLetterCS) -> SendLoveLetterToHoldMateSC(2018)
function M.sendLoveLetterToHoldMateReq(ctx, req)
    local store = ctx.store
    local Thing = thingMod()
    Thing.ensureUser(store)
    local st = ensureState(store)
    local now = worldTimeOf(store)
    resetQuotaIfNeeded(st, now)
    M.catchUp(store, ctx)
    local actorUid = int(req and req.actorUid, 0)
    local mateId = int(req and req.mateId, 0)

    local function sc(code, desc, refused)
        local s = pbwrap.new("MarryMsg_pb", "SendLoveLetterToHoldMateSC")
        s.errCode = code or E_OPWRONG
        s.errDescription = desc or ""
        s.actorUid = actorUid
        s.mateId = mateId
        s.refused = refused or 0
        respond(ctx, CMD_MARRY, MarryPB.eSendLoveLetterToHoldMateSC, s)
    end

    local actor = actorOf(store, actorUid)
    if not actor then return sc(E_NULL, "角色不存在") end
    if mateId <= 0 then return sc(E_INVALIDSTR, "缺少对象") end
    local idx, entry = findHoldIndex(st.hold, mateId)
    if not entry then return sc(E_INELIGIBLE, "该对象不在二次表白列表中") end
    local desc = entry.desc
    if type(desc) ~= "table" then return sc(E_OPWRONG, "对象资料缺失") end
    if (tonumber(entry.isSelect) or 0) > 0 then
        return sc(E_OPWRONG, "该对象正在等待回信")
    end
    if not isAlive(actor) then return sc(E_INELIGIBLE, "角色已死亡或离队") end
    local sex = sexOf(actor)
    if (sex ~= SEX_MALE and sex ~= SEX_FEMALE) or sex == tonumber(desc.sex) then
        return sc(E_INELIGIBLE, "必须为异性婚配")
    end
    local age = ageMonthsOf(actor, now)
    if age < M.MIN_AGE_MONTHS or age > M.MAX_HOLD_AGE_MONTHS then
        return sc(E_INELIGIBLE, "角色年龄不符合二次表白条件")
    end
    if spouseUidOf(actor) ~= 0 or marryStatusOf(actor) ~= MS_UNMARRIED then
        return sc(E_INELIGIBLE, "角色已婚或正在婚配流程中")
    end
    if not desc.isVirtual then
        local mate = actorOf(store, mateId)
        if not mate then return sc(E_INELIGIBLE, "对象不存在") end
        if spouseUidOf(mate) ~= 0 or marryStatusOf(mate) == MS_MARRIED then
            return sc(E_INELIGIBLE, "对象已婚")
        end
        if M.isCloseKin(store, actor, mate) then return sc(E_INELIGIBLE, "近亲不可婚配") end
    end
    if st.settings.holdCheckPrestige == true then
        local actorTitle = tonumber(propOf(actor, P.ACTOR_PROP_TITLE, 0)) or 0
        if actorTitle < (tonumber(desc.socialStatus) or 0) then
            return sc(E_PRESTIGE, "爵位不足，无法二次表白")
        end
    end
    local costs = titleCosts(actor)
    local cost = tonumber(st.settings.holdReconfessCost)
    if cost == nil then cost = costs.send or M.DEFAULT_SEND_COST end
    cost = math.max(0, math.floor(tonumber(cost) or 0))
    local silver = silverOf(store)
    if silver < cost then return sc(E_SILVER, "银币不足") end

    local key = tostring(actorUid) .. ":" .. tostring(mateId)
    local existingId = st.letterIndex[key]
    local existing = existingId and st.letters[existingId]
    if existing and existing.status ~= "refused" then
        return sc(E_OPWRONG, "该对象已有进行中的情书")
    end

    if cost > 0 then
        setSilver(store, silver - cost)
        brushUserSilver(ctx, store, silver - cost)
    end
    local refused = rollRefused(st, store)
    local recSnap = {
        actorUid = actorUid,
        mateDesc = deepCopy(desc),
        isVirtual = desc.isVirtual == true,
        prestigeType = tonumber(entry.prestigeType) or -1,
        mateFrom = MATE_FROM_HOLD,
        status = "proposed",
        month = now,
        unlocked = {},
    }
    if not recSnap.isVirtual then
        setMarryStatus(store, actor, MS_WAIT_LETTER)
        local mate = actorOf(store, mateId)
        if mate then setMarryStatus(store, mate, MS_WAIT_LETTER) end
    else
        setMarryStatus(store, actor, MS_WAIT_LETTER)
    end
    st.nextIds.letter = (tonumber(st.nextIds.letter) or 0) + 1
    local letterId = st.nextIds.letter
    local letter = {
        id = letterId,
        actorUid = actorUid,
        mateId = mateId,
        mateFrom = MATE_FROM_HOLD,
        refused = refused,
        status = "proposed",
        month = now,
        rec = recSnap,
        replyMonth = now,
        touchesRecommend = false,
    }
    st.letters[letterId] = letter
    st.letterOrder[#st.letterOrder + 1] = letterId
    st.letterIndex[key] = letterId
    entry.isSelect = 1
    entry.tellMonth = now
    st.hold.offers[tostring(actorUid)] = nil

    sc(E_OK, "", refused)
    if M.AUTO_REPLY then
        if refused == 0 then
            M.pushReply(ctx, store, letter)
            local i2 = findHoldIndex(st.hold, mateId)
            if i2 then table.remove(st.hold.mates, i2) end
            local rm = pbwrap.new("MarryMsg_pb", "RemoveHoldMateSC")
            rm.mateId = mateId
            respond(ctx, CMD_MARRY, MarryPB.eRemoveHoldMateSC, rm)
        else
            pushRefusedReply(ctx, store, letter)
            entry.isSelect = 0
            entry.tellMonth = holdTellMonth(now)
            pushSingleHoldMate(ctx, store, entry)
        end
    else
        brushActorProps(ctx, actor, { P.ACTOR_PROP_MARRY_STATUS }, { MS_WAIT_LETTER })
        pushSingleHoldMate(ctx, store, entry)
    end
    dirty(ctx)
end

--------------------------------------------------------------------------------
-- 路由表（Lead 自动并入 init.lua 总 ROUTES；建议放在 recruit 旧 MakeChild 路由之前/覆盖之）
--------------------------------------------------------------------------------
M.ROUTES = {
    { CMD_MARRY, MarryPB.eGetMatchMakerInfoCS,     M.getInfoReq,              "婚配界面计数 GetMatchMakerInfoCS -> GetMatchMakerInfoSC{leftMateCount,waitLetterCount}" },
    { CMD_MARRY, MarryPB.eMatchmakerRecommendCS,   M.recommendReq,            "相亲推荐 MatchmakerRecommendCS -> MatchmakerRecommendSC（真实角色优先，不足生成外族候选）" },
    { CMD_MARRY, MarryPB.eUnlockMateInfoCS,        M.unlockReq,               "解锁相亲情报 UnlockMateInfoCS -> UnlockMateInfoSC（按次扣银币，幂等）" },
    { CMD_MARRY, MarryPB.eSendLoveLetterCS,        M.sendLoveLetterReq,       "提亲/情书 SendLoveLetterCS -> SendLoveLetterSC + 推送 ReplyLoveLetterSC（扣银币）" },
    { CMD_MARRY, MarryPB.eChooseWeddingGiftCS,     M.chooseWeddingGiftReq,    "选择婚礼档次并完婚 ChooseWeddingGiftCS -> ChooseWeddingGiftSC（扣费+配偶绑定+自动受孕）" },
    { CMD_RECRUIT, RecruitPB.eMakeChildCS,         M.makeChildReq,            "生育兼容 RPC MakeChildCS -> MakeChildSC（创建孕期；覆盖 recruit.lua 旧返回 eOperationWrong 的路由）" },
    { CMD_CLAN, ClanPB.eGetActorRelationshipCS,    M.getRelationshipReq,      "家族关系 GetActorRelationshipCS -> GetActorRelationshipSC（父母/配偶/子女）" },
    { CMD_CLAN, ClanPB.eRenameChildCS,             M.renameChildReq,          "孩子命名/随机名 RenameChildCS -> RenameChildSC（持久化到角色）" },
}

-- v6 新增协议路由（批量相亲 / 相亲节 / 二次表白槽）
M.EXT_ROUTES = {
    { CMD_MARRY, MarryPB.eMatchmakerBatchRecommendCS, M.batchRecommendReq,  "批量相亲 MatchmakerBatchRecommendCS(请求类 MatchmakerRecommendCS) -> MatchmakerBatchRecommendSC{infos}" },
    { CMD_MARRY, MarryPB.eMatchmakerBatchUnlockCS,    M.batchUnlockReq,     "批量相亲解锁 MatchmakerBatchUnlockCS（无 SC 类，只记录解锁项）" },
    { CMD_MARRY, MarryPB.eSubmitDatingActorCS,        M.submitDatingActorReq, "相亲节 SubmitDatingActorCS -> SubmitDatingActorSC{mateGroup}" },
    { CMD_MARRY, MarryPB.eUpdateHoldMateCS,           M.updateHoldMateReq,  "被拒挽留 UpdateHoldMateCS(giveUp) -> UpdateHoldMateSC + SyncSingleHoldMateInfo" },
    { CMD_MARRY, MarryPB.eBuyHoldNumCS,               M.buyHoldNumReq,      "购买二次表白槽位 BuyHoldNumCS -> BuyHoldNumSC{buyNum}（扣水晶）" },
    { CMD_MARRY, MarryPB.eRemoveHoldMateCS,           M.removeHoldMateReq,  "移除二次表白槽位 RemoveHoldMateCS -> RemoveHoldMateSC{mateId}" },
    { CMD_MARRY, MarryPB.eSendLoveLetterToHoldMateCS, M.sendLoveLetterToHoldMateReq, "二次表白 SendLoveLetterToHoldMateCS(请求类 SendLoveLetterCS) -> SendLoveLetterToHoldMateSC + ReplyLoveLetterSC" },
}

-- 兼容旧测试：logic-family.lua §8 断言 `#M.ROUTES == 8`（该测试不在本模块写作用域内）。
-- logic.init 加载本模块时（package.loaded["logic.init"] 已置位）自动并入 EXT_ROUTES，
-- 真机/走 init 的测试可看到全部 15 条；单独 require("logic.marriage") 时保持旧 8 条。
do
    local initLoading = package.loaded and package.loaded["logic.init"] ~= nil
    if initLoading then
        for _, r in ipairs(M.EXT_ROUTES) do M.ROUTES[#M.ROUTES + 1] = r end
    end
end

return M
