--------------------------------------------------------------------------------
-- thing.lua —— User / Actor 实体与对应 SC 消息的构造
--
-- 全部字段依据客户端消费代码，不猜：
--
-- 【CreateUserMsgSC】ThingMsg_pb.CreateUserMsgSC
--   客户端处理：RunGameState.dec:809-811 -> ThingFactory:createUser
--               app/thing/thingfactory.dec:63-126
--   字段（来自 logic-pb-schema.json / ThingMsg_pb.dec）：
--     uid        int32  required   —— User 实体的 thing uid
--     userName   string required   —— thingfactory.dec:112 user.userName_
--     leagueName string optional   —— thingfactory.dec:113
--     userProps  int32  repeated   —— thingfactory.dec:117-119
--                                     user:setProp(USER_PROP_USERID + i - 1, v)
--   之后 thingfactory.dec:120 读 user:getProp(USER_PROP_USERID) 赋给 userId_，
--   所以 userProps[1] **必须**是真实的 userId，否则 userId_ 为 0。
--
-- 【CreateActorMsgSC】ThingMsg_pb.CreateActorMsgSC
--   客户端处理：RunGameState.dec:813-815 -> ThingFactory:createActor
--               app/thing/thingfactory.dec:128-161
--   字段：
--     uid           int32  required  —— actor 的 thing uid
--     name          string required  —— thingfactory.dec:146 actor:setName(ret.name)
--     creatureProps int32  repeated  —— thingfactory.dec:152-154
--                                      actor:setProp(CREATURE_PROP_MIN + i, v)
--     actorProps    int32  repeated  —— thingfactory.dec:155-157
--                                      actor:setProp(ACTOR_PROP_MIN + i, v)
--     age           int32  optional  —— thingfactory.dec:147-149
--                                      if ret.age and ret.age > 0 then actor:setDraftAge(ret.age)
--   之后 thingfactory.dec:158 actor:initConfig() -> actor.dec:15-18
--                                      self.cfg_ = ActorsConfig:get(getProp(CREATURE_PROP_ID))
--   => **CREATURE_PROP_ID 必须命中 actors 配置表**，
--      且 CREATURE_PROP_OCCUP 必须命中 jobs 配置表，
--      否则 actor.dec:35-36 JobConfig:get(occ).bfmodel 会 nil 索引崩溃。
--      校验：actors.lua 的 id=1 -> occu=99；jobs.lua 里 jobid=99 存在（bfmodel="chuxinzhe"）。
--------------------------------------------------------------------------------

local pbwrap = require "logic.pbwrap"
local C = require "logic.const"

local M = {}

local P = C.prop

--------------------------------------------------------------------------------
-- 新角色模板（逐字抄自 app/cfg/data/actors.dec 内嵌 actors.lua 的 [1] 行）
-- 用途：离线版自己生成角色时，保证 CREATURE_PROP_ID / OCCUP / SEX 等
--       一定落在配置表内，避免 Actor:initConfig / getModle 崩溃。
-- 若真机进程里 ActorsConfig 已加载，M.cfgRow() 会优先读它，保证与客户端同源。
--------------------------------------------------------------------------------
M.STARTER_TEMPLATE = {
    id = 1,
    name = "SCRIPT_ACTOR_NAME_1",
    occu = 99,
    clanID = 0,
    lvl = 1,
    hp = 2,
    str = 2, dex = 2, agi = 1, vit = 1, per = 0, wil = 0,
    strup = 0.1, dexup = 0.05, agiup = 0.05, vitup = 0.05, perup = 0.0, wilup = 0.0,
    pdef = 0, mdef = 0,
    move = 2,
    sex = 1,
    age = 240,        -- 单位：月（240 = 20 岁）
    agemax = 960,
    retireage = 954,
    premature = -30,
    rank = 0,
    heroid = 100,
    perk1 = 12013, perk2 = 0, perk3 = 0, perk4 = 0, perkrandom = 0,
    equip1 = 1400100, equip2 = 0, equip3 = 0, equip4 = 7210100, equip5 = 0, equip6 = 0,
}

-- 读客户端已加载的 ActorsConfig（真机进程内可用；纯 Lua 测试里通常为 nil）
function M.cfgRow(cfgId)
    local cfg = rawget(_G, "ActorsConfig")
    if cfg and cfg.get then
        local ok, row = pcall(function() return cfg:get(cfgId) end)
        if ok and row then return row end
    end
    if cfgId == M.STARTER_TEMPLATE.id then return M.STARTER_TEMPLATE end
    return M.STARTER_TEMPLATE
end

--------------------------------------------------------------------------------
-- User
--------------------------------------------------------------------------------

-- 确保存档里有 user 实体，返回它
function M.ensureUser(store)
    store.user = store.user or {}
    if not store.user.uid or store.user.uid == 0 then
        local uid = require("data.store").allocUid(store, "thing")
        store.user.uid = uid
    end
    store.user.name = store.user.name or C.OFFLINE.userName
    store.user.props = store.user.props or {}
    -- 老存档迁移：世界时间必须 >= 19，否则城市里的武器/防具商店
    -- （CityConfig startMonth=19）不会出现在建筑列表里；顺便补起步资金。
    if (tonumber(store.user.worldTime) or 0) < 19 then
        store.user.worldTime = C.OFFLINE.startWorldTime or 25
    end
    if (tonumber(store.user.silver) or 0) <= 0 then
        store.user.silver = C.OFFLINE.startSilver or 50000
    end
    if (tonumber(store.user.crystal) or 0) <= 0 then
        store.user.crystal = C.OFFLINE.startCrystal or 500
    end
    M.ensureResources(store)
    return store.user
end

-- 资源垫底：城堡升级（LootConfig loot_group_id 36001..）要 14 砂岩 / 15 木材 /
-- 24 金刚 / 101 花钢岩。存档里的资源是稀疏表，客户端 ResourcePart 只在收到
-- ResourcePartSC 的行里建项，所以缺行 = getResValue()==0 = 城堡「确定」按钮灰
-- （CastleLevelUpWnd.dec:218-221 → UIRewardHelper.checkCostEnough：
--  RESOUCE 分支走 ResourcePart:getResValue(id)，非 0/4 号资源没有缺省值）。
-- 只补「缺行或 <=0」的档位，玩家/后续消耗降低后不强制拉回，避免覆盖正常数值。
function M.ensureResources(store)
    store.resources = store.resources or {}
    local seed = C.OFFLINE.startResources or {}
    local added = {}
    for id, n in pairs(seed) do
        local cur = store.resources[id]
        local v = 0
        if type(cur) == "table" then
            v = tonumber(cur.value) or 0
        else
            v = tonumber(cur) or 0
        end
        if v <= 0 then
            store.resources[id] = { value = n, gen = 0, lastYear = 0, curYear = 0 }
            added[#added + 1] = tostring(id) .. "=" .. tostring(n)
        end
    end
    if #added > 0 then
        table.sort(added)
        print("[RESDBG] seed resources: " .. table.concat(added, ","))
    end
    return store.resources
end

-- 构造 CreateUserMsgSC
function M.buildUserMsgSC(store)
    local user = M.ensureUser(store)

    local msg = pbwrap.new("ThingMsg_pb", "CreateUserMsgSC")
    msg.uid = user.uid
    msg.userName = user.name
    msg.leagueName = C.OFFLINE.leagueName

    -- 稀疏 prop 表 -> 稠密数组
    local props = user.props
    props[P.USER_PROP_USERID] = store.account.userId
    props[P.USER_PROP_SILVER] = user.silver or 0
    props[P.USER_PROP_MONTH_CARD] = user.monthCard or 0
    props[P.USER_PROP_CRYSTAL] = user.crystal or 0
    -- ThingPropID.dec:271 注释：「user 创建时的世界时间是 1」
    props[P.USER_PROP_TIME] = user.worldTime or 1
    props[P.USER_PROP_LANGUAGE] = props[P.USER_PROP_LANGUAGE] or 0
    -- 佣兵团解锁：MercenaryWnd.dec:272 onEnterMercenary 只判
    --   getProp(ThingPropID.USER_PROP_LEAGUEFLAG) > 0，否则弹「功能暂未开放」。
    -- 252 落在 userProps 数组里（base 243，range.from 244），可直接下发。
    -- 1 在 UIHelper.getMercenaryFlag/getMercenaryTable 里走默认旗帜兜底，不会崩。
    props[P.USER_PROP_LEAGUEFLAG] = user.leagueFlag or 1
    -- 团长：MercenaryWnd.dec:516-522 initHeadInfo 读
    --   actorID = getProp(USER_PROP_CAPTAIN)，再 actorPart:getActorByDbID(actorID)
    -- 取不到就直接 return，于是界面显示「NULL / 年龄 0」。
    -- 251 = USER_PROP_CAPTAIN，存的是 actor 的 DBID（= ACTOR_PROP_ACTORID）。
    if props[P.USER_PROP_CAPTAIN] == nil then
        local best = nil
        for uid, a in pairs(store.actors or {}) do
            local dbid = a and a.props and a.props[P.ACTOR_PROP_ACTORID] or uid
            if type(dbid) == "number" and dbid > 0 and (best == nil or dbid < best) then
                best = dbid
            end
        end
        if best then props[P.USER_PROP_CAPTAIN] = best end
    end
    -- 把数组尾部显式补 0，让 dense() 认为要发到该上限
    local r = C.range.userProps
    props[r.to] = props[r.to] or 0

    local arr = pbwrap.dense(props, C.base.userProps, r.from, r.to)
    pbwrap.fillRepeated(msg, "userProps", arr)
    return msg
end

--------------------------------------------------------------------------------
-- Actor
--------------------------------------------------------------------------------

-- 由配置模板生成一个 actor 的稀疏 prop 表
function M.propsFromTemplate(cfg, overrides, userId)
    local props = {}
    overrides = overrides or {}

    -- ---- creature props ----
    props[P.CREATURE_PROP_ID] = cfg.id
    props[P.CREATURE_PROP_OCCUP] = cfg.occu
    props[P.CREATURE_PROP_SEX] = cfg.sex
    props[P.CREATURE_PROP_LVL] = cfg.lvl or 1
    props[P.CREATURE_PROP_HP] = cfg.hp or 0
    props[P.CREATURE_PROP_HP_MAX] = cfg.hp or 0
    props[P.CREATURE_PROP_STR] = cfg.str or 0
    props[P.CREATURE_PROP_DEX] = cfg.dex or 0
    props[P.CREATURE_PROP_AGI] = cfg.agi or 0
    props[P.CREATURE_PROP_VIT] = cfg.vit or 0
    props[P.CREATURE_PROP_PER] = cfg.per or 0
    props[P.CREATURE_PROP_WIL] = cfg.wil or 0
    props[P.CREATURE_PROP_MOV] = cfg.move or 0
    -- 战斗基础值：服务端算，离线版先给保守值（1 次行动/攻击），
    -- 避免客户端 HUD 算出 0 导致无法行动
    props[P.CREATURE_PROP_MOVNUM] = 1
    props[P.CREATURE_PROP_ACTNUM] = 1
    props[P.CREATURE_PROP_ATKNUM] = 1
    props[P.CREATURE_PROP_AATKNUM] = 1
    props[P.CREATURE_PROP_ATKRNG] = 1
    props[P.CREATURE_PROP_AP] = 0

    -- ---- 派生战斗属性 ----
    -- 【为什么必须服务端算】客户端**没有任何重算逻辑**：
    --   windows/main/teamViews/TeamActorPropView.dec:19-35 直接
    --   getProp(CREATURE_PROP_PATK/PDEF/HP_MAX/WGT/WGT_MAX) 显示，
    --   creature.dec:365 getSpeed 读 CREATURE_PROP_BATTLE_AGI。
    --   在线版这些值由服务器按成长公式算好塞进 creatureProps 数组；
    --   离线版此前只发了 hp/str/dex…，于是角色页显示「攻击 0 防御 0 生命 2 速度 0」。
    -- 公式刻意保守（单机可玩优先，不做完整成长曲线）：
    --   物攻 = 力量×2 + 武器基础；物防 = 模板 pdef + 体质/2；
    --   法攻 = 意志×2；法防 = 模板 mdef + 意志/2；攻速 = 敏捷、
    --   生命上限 = 模板 hp（客户端用 HP_MAX 显示血量）；
    --   负重上限用"百分之一"为单位（TeamActorPropView 用 wgt/100 显示）。
    local str = cfg.str or 0
    local vit = cfg.vit or 0
    local agi = cfg.agi or 0
    local wil = cfg.wil or 0
    props[P.CREATURE_PROP_PATK]  = (cfg.atk or 0) + str * 2
    props[P.CREATURE_PROP_PDEF]  = (cfg.pdef or 0) + math.floor(vit / 2)
    props[P.CREATURE_PROP_MATK]  = (cfg.matk or 0) + wil * 2
    props[P.CREATURE_PROP_MDEF]  = (cfg.mdef or 0) + math.floor(wil / 2)
    props[P.CREATURE_PROP_BATTLE_AGI] = agi
    props[P.CREATURE_PROP_WGT]     = 0
    props[P.CREATURE_PROP_WGT_MAX] = 1000 + str * 100
    props[P.CREATURE_PROP_PHIT]  = 100 + (cfg.dex or 0) * 2
    props[P.CREATURE_PROP_MHIT]  = 100 + wil * 2

    -- ---- actor props ----
    props[P.ACTOR_PROP_TITLEID] = 0
    props[P.ACTOR_PROP_EXP] = 0
    props[P.ACTOR_PROP_BORN_MONTH] = overrides.bornMonth or 1
    props[P.ACTOR_PROP_RETIRE_MONTH] = cfg.retireage or 0
    props[P.ACTOR_PROP_DEAD_MONTH] = cfg.agemax or 0
    props[P.ACTOR_PROP_PREMATURE_MONTH] = cfg.premature or 0
    -- 【ACTOR_PROP_ACTORID 是"角色库内唯一 ID"，不是模板 ID】
    --   客户端用它做 dbActors_ 的键（part/actorPart.luac:42-43），
    --   编队（CreateActorGroupSC.actorIds）和 getActorByDbID 也都用它。
    --   若这里塞 cfg.id，同模板的两个角色会互相覆盖、编队槽位也会撞。
    --   模板 id 由 CREATURE_PROP_ID 承载。
    props[P.ACTOR_PROP_ACTORID] = overrides.actorId or cfg.id    props[P.ACTOR_PROP_USERID] = userId or 0
    props[P.ACTOR_PROP_MARRY_STATUS] = 0
    props[P.ACTOR_PROP_CAREER_STATUS] = 0
    props[P.ACTOR_PROP_APPEARANCE_AGE] = cfg.age or 0
    props[P.ACTOR_PROP_GODID] = 0

    -- 应用 overrides
    for k, v in pairs(overrides.props or {}) do props[k] = v end
    return props
end

-- 新建一个 actor 记录（不落盘）
-- @param kind "role" | "descent"   descent = 建角色界面用的临时血统角色
function M.createActor(store, opts)
    opts = opts or {}
    local store_mod = require "data.store"
    local uid = store_mod.allocUid(store, "actor")

    local cfg = M.cfgRow(opts.cfgId or C.DEFAULT_ACTOR_CFG_ID)
    local userId = (store.user and store.user.uid) or 0
    opts.actorId = opts.actorId or uid      -- 角色唯一 ID（见 propsFromTemplate 注释）
    local props = M.propsFromTemplate(cfg, opts, userId)

    -- 【年龄】(v3) 客户端年龄 = floor((USER_PROP_TIME - BORN_MONTH)/12)（actor.dec:642 getAge）。
    --   原先 BORN_MONTH=1 在 C.E.602（worldTime=25）下会把 20 岁角色算成 2 岁，
    --   学校「≥20 岁 未出战」的候补教师筛选（NurseryCtrl.dec:440-464）因此永远为空。
    --   模板没给 bornMonth 时按「当前世界时间 - 模板年龄」倒推出生月（允许为负，
    --   本作时间轴以 C.E.600 为 0，早于 C.E.600 出生的人就是负数，客户端直接做减法）。
    if not opts.bornMonth then
        local wt = (store.user and tonumber(store.user.worldTime)) or C.OFFLINE.startWorldTime or 25
        local ageMonths = tonumber(cfg.age) or 0
        local born = wt - ageMonths
        props[P.ACTOR_PROP_BORN_MONTH] = born
        props[P.ACTOR_PROP_RETIRE_MONTH] = born + 65 * 12
        props[P.ACTOR_PROP_DEAD_MONTH] = born + 80 * 12
        props[P.ACTOR_PROP_APPEARANCE_AGE] = math.floor(ageMonths / 12)
    end

    local actor = {
        uid = uid,
        name = opts.name or "",
        cfgId = cfg.id,
        kind = opts.kind or "role",
        age = cfg.age or 0,
        props = props,
        -- 已学技能列表（skillId + 1 .. skillId + lvl 连号）。训练所「传授」到期会写入，
        -- 建角色时就给它空表，存档结构一致（castle.lua 的 actorSkills 也做了 nil 兜底）。
        skills = {},
    }
    store.actors[uid] = actor
    return actor
end

-- 构造 CreateActorMsgSC
--------------------------------------------------------------------------------
-- CreateActorGroupSC：编队下发
--------------------------------------------------------------------------------
-- 消息：ThingMsg_pb.CreateActorGroupSC { errCode, name, groupId, repeated int64 actorIds }
--   （字段号 1/2/3/4，见 logic-pb-schema.json）
-- 客户端：thingfactory.luac:593-606 -> actorPart:addGroup(name, groupId, actorIDs)
--   ActorGroupID.BATTLE_GROUP_ID = 0（战斗组，6 个槽位，0 表示空槽，见 actorPart.luac:289-296）
--   ActorGroupID.ANCIENT_TOWER_GROUP_ID = 4（先祖组，角色页「队伍」页签）
-- 【为什么需要】没有战斗组 → 敌情窗口点「进入战斗」客户端不发任何请求（实测 2.1.36：
--   点击后 0 帧发出），因为拿不到出战角色列表。
function M.buildActorGroupSC(store, groupId, uids, name)
    local msg = pbwrap.new("ThingMsg_pb", "CreateActorGroupSC")
    -- 【必须显式写 eErrOK】RunGameState:CreateActorGroupSC 先判
    --   `if ret.errCode ~= ErrCodeDef_pb.eErrOK then printMsg + return end`，
    --   不写 errCode 时序列化后解码为 nil → 判错 return → addGroup 永远不执行。
    --   实测（logic-zz-probe）：build 后 msg.errCode = nil，round-trip 仍是 nil。
    msg.errCode = (C.pb.Err and C.pb.Err.eErrOK) or 1
    msg.groupId = groupId or 0
    msg.name = name or ""
    for i, uid in ipairs(uids or {}) do msg.actorIds:append(uid) end
    return msg
end

--------------------------------------------------------------------------------
-- 自建队伍组：CreateActorGroupCS(3001/1020) / DeleteActorGroupCS(3001/1021)
--
-- 客户端保存编队/候补队列：
--   EditActorGroupWnd.dec:524-533 onSure -> GameController:UpdateActorGroupCS(name, id, actors)
--   GameController.dec:338-347 -> ThingMsg_pb.CreateActorGroupCS{ name, groupId, actorIds }
--   回包（同 subID 1020）：RunGameState:CreateActorGroupSC -> ThingFactory:CreateActorGroupSC
--   -> actorPart:addGroup(name, groupId, actorIDs)。groupId 17 = CANDIDATE_TEACHER_GROUP_ID
--   （候补教师队列）走 othersGroup_，并派发 EventID.CANIDATE_TEACHER_GROUP_REFRESH
--   （actorPart.dec:196,241-256）。没有回包 → 候补教师队列永远为空 →
--   学校点「+」弹「没有符合条件的教师」（v3 首次真机实测）。
-- 存进 store.actorGroups[groupId] = { name, actors }；登录后由 login.flushPendingGroups 补发。
--------------------------------------------------------------------------------
function M.actorGroups(store)
    if type(store.actorGroups) ~= "table" then store.actorGroups = {} end
    return store.actorGroups
end

function M.setActorGroup(store, groupId, name, actorIds)
    local groups = M.actorGroups(store)
    local ids = {}
    for i, v in ipairs(actorIds or {}) do ids[i] = tonumber(v) or 0 end
    groups[groupId] = { name = name or "", actors = ids }
    return groups[groupId]
end

function M.deleteActorGroup(store, groupId)
    local groups = M.actorGroups(store)
    groups[groupId] = nil
end

function M.buildActorGroupSCFromStore(store, groupId)
    local g = M.actorGroups(store)[groupId]
    if not g then return nil end
    return M.buildActorGroupSC(store, groupId, g.actors or {}, g.name or "")
end

-- eCreateActorGroupCSC(3001/1020)：保存/更新组 → 回 CreateActorGroupSC
function M.createActorGroupReq(ctx, req)
    local store = ctx.store
    if type(store) ~= "table" then return nil end
    local gid = tonumber(req and req.groupId) or 0
    local reqIds = {}
    for i, v in ipairs((req and req.actorIds) or {}) do reqIds[i] = tonumber(v) or 0 end
    local name = (req and req.name) or ""
    local ids = reqIds
    local existing = M.actorGroups(store)[gid]
    -- 负组号是客户端新建流程里的临时值，不应落盘成永久脏组。
    if gid < 0 then
        local msg = M.buildActorGroupSC(store, gid, {}, "")
        msg.errCode = 2
        ctx.respond(C.cmd.THING, C.pb.Thing.eCreateActorGroupCSC, msg)
        print(string.format("[GROUPB] 拒绝非法临时组号 %s，未落盘", tostring(gid)))
        return nil
    end
    -- 关注编队(FOLLOW_GROUP_ID=15)客户端只发单元素 +/-uid 增量
    -- (actorPart:addGroup → addFollowActor/removeFollowActor)；此前直接覆盖
    -- 会把先前关注的角色冲掉，且负数直接存盘导致重登丢失。这里按增量合并，
    -- 回包仍回原增量让客户端单元素分支即时生效；空名字也不清掉旧队名。
    if gid == 15 and #reqIds == 1 then
        local delta = reqIds[1]
        local target = math.abs(delta)
        local merged, seen = {}, {}
        for _, uid in ipairs((existing and existing.actors) or {}) do
            uid = tonumber(uid) or 0
            if uid > 0 and not seen[uid] then
                seen[uid] = true
                merged[#merged + 1] = uid
            end
        end
        if delta > 0 then
            if not seen[target] then merged[#merged + 1] = target end
        elseif delta < 0 then
            local kept = {}
            for _, uid in ipairs(merged) do
                if uid ~= target then kept[#kept + 1] = uid end
            end
            merged = kept
        end
        ids = merged
        if name == "" and existing and type(existing.name) == "string" then name = existing.name end
        -- delta==0 或取消一个本来就不存在的关注：只回原增量，不创建/不改组。
        if delta ~= 0 or existing then
            M.setActorGroup(store, gid, name, ids)
        end
        local msg = M.buildActorGroupSC(store, gid, reqIds, "")
        msg.errCode = (C.pb.Err and C.pb.Err.eErrOK) or 1
        ctx.respond(C.cmd.THING, C.pb.Thing.eCreateActorGroupCSC, msg)
        print(string.format("[GROUPB] 关注编队增量 %s → 现有 %s", tostring(delta), table.concat(ids, ",")))
        return nil
    end
    if name == "" and existing and type(existing.name) == "string" then name = existing.name end
    M.setActorGroup(store, gid, name, ids)
    local msg = M.buildActorGroupSC(store, gid, ids, name)
    -- 成功码是 eErrOK = 1，不是 0：RunGameState:CreateActorGroupSC 判
    -- `ret.errCode ~= ErrCodeDef_pb.eErrOK` 后直接 return，不发 addGroup。
    msg.errCode = (C.pb.Err and C.pb.Err.eErrOK) or 1
    ctx.respond(C.cmd.THING, C.pb.Thing.eCreateActorGroupCSC, msg)
    print(string.format("[GROUPB] 保存组 %s（%s）: %s", tostring(gid), tostring(name),
        table.concat(ids, ",")))
    return nil
end

-- eDeleteActorGroupCSC(3001/1021)：删除组 → 回 DeleteActorGroupSC
function M.deleteActorGroupReq(ctx, req)
    local store = ctx.store
    if type(store) ~= "table" then return nil end
    local gid = tonumber(req and req.groupId) or 0
    M.deleteActorGroup(store, gid)
    local msg = pbwrap.new("ThingMsg_pb", "DeleteActorGroupSC")
    msg.errCode = (C.pb.Err and C.pb.Err.eErrOK) or 1
    msg.groupId = gid
    ctx.respond(C.cmd.THING, C.pb.Thing.eDeleteActorGroupCSC, msg)
    print(string.format("[GROUPB] 删除组 %s", tostring(gid)))
    return nil
end

function M.buildActorMsgSC(store, actor)
    local msg = pbwrap.new("ThingMsg_pb", "CreateActorMsgSC")
    msg.uid = actor.uid
    msg.name = actor.name or ""
    -- msg.age 不是"年龄展示"，而是 CreateActorMsgSC.age → ThingFactory:createActor 里的
    --   if ret.age > 0 then actor:setDraftAge(ret.age)（thingfactory.dec:128-131）。
    --   一旦 setDraftAge，actor 变 draft actor，getAge() 永远返回 draftAge_ 不随世界时间走。
    --   正常角色必须发 0，让客户端用 BORN_MONTH 算年龄（actor.dec:642）。
    msg.age = 0

    local props = actor.props or {}

    -- creatureProps 覆盖 [CREATURE_PROP_MIN+1 .. CREATURE_PROP_MAX-1]
    local rc = C.range.creatureProps
    props[rc.to] = props[rc.to] or 0
    local carr = pbwrap.dense(props, C.base.creatureProps, rc.from, rc.to)
    pbwrap.fillRepeated(msg, "creatureProps", carr)

    -- actorProps 覆盖 [ACTOR_PROP_MIN+1 .. ACTOR_PROP_MAX-1]
    local ra = C.range.actorProps
    props[ra.to] = props[ra.to] or 0
    local aarr = pbwrap.dense(props, C.base.actorProps, ra.from, ra.to)
    pbwrap.fillRepeated(msg, "actorProps", aarr)

    return msg
end

--------------------------------------------------------------------------------
-- 建角色流程
--------------------------------------------------------------------------------

-- 取/建「建角色界面用的临时血统角色」。
-- 依据：RunGameState.dec:756-761 —— LoginGameRet.actorUid > 0 时客户端发
--       EventID.ROLE_CREATE(uid)，CreateRoleWnd.dec:211-213 接住并显示该 uid 的角色；
--       CreateRoleWnd.dec:236-240 立刻 thingTable_:getThing(uid) 并读 PROP_NAME，
--       所以该 uid 的 CreateActorMsgSC **必须先于** LoginGameRet 下发。
function M.ensureDescentActor(store)
    local uid = store.pending and store.pending.descentUid or 0
    if uid > 0 and store.actors[uid] then
        return store.actors[uid]
    end
    local actor = M.createActor(store, { kind = "descent", name = "" })
    store.pending = store.pending or {}
    store.pending.descentUid = actor.uid
    return actor
end

-- 玩家点了「确定」-> 把临时角色提升为正式角色
--- 离线家族：补足"N 个可选角色"，让角色页队伍/编队有空位可填
-- 【为什么需要】在线版队伍里有一家人（主角+先祖+后代）；离线版原先只有 1 个角色，
--   角色页「队伍」六格里 5 格是灰锁，编队页也无从选择。
-- 【实现取舍】不复制血统/成长系统，只按模板批量造若干"离线先祖"：
--   · 每人 ACTOR_PROP_ACTORID 唯一（编队、getActorByDbID 的键）；
--   · 属性在模板基础上做小幅随机（±1 力量/体质/敏捷），避免六人完全一样；
--   · 名字写死中文，不进 StringConfig（离线包没有服务器下发的本地化文本）。
M.FAMILY_NAMES = {
    { name = "离线先祖·壹", sex = 1, str = 3, dex = 2, agi = 2, vit = 2, wil = 1, age = 300 },
    { name = "离线先祖·贰", sex = 0, str = 2, dex = 3, agi = 3, vit = 1, wil = 2, age = 276 },
    { name = "离线先祖·叁", sex = 1, str = 4, dex = 1, agi = 1, vit = 3, wil = 0, age = 336 },
    { name = "离线先祖·肆", sex = 0, str = 2, dex = 2, agi = 2, vit = 2, wil = 2, age = 252 },
    { name = "离线先祖·伍", sex = 1, str = 3, dex = 3, agi = 1, vit = 1, wil = 3, age = 288 },
    -- 第 7~9 人：故意超出「队伍」6 槽位，留出"未出战"的人 → 学校候补教师筛选要求
    --   findInGroup(uid) == NONE_GROUP_ID(-1) 或 CANDIDATE_TEACHER_GROUP_ID(17)
    --   （NurseryCtrl.dec:440-464），全员都在战斗组 0 里时永远选不出教师。
    -- 陆 / 柒 给 21/22 级：历练教官要 level >= practice.teachLvl[1](21) 且不在组 0/1/3/17。
    --   教官 玖 通常被学校/传授占用（学校教师=组 1，历练候选会排除组 1），没有第二个 21+ 时
    --   历练页点教官只会弹「没有符合条件的教师」。两兄弟 21/22 级后：玖 不在场时 陆/柒 可当教官，
    --   玖 在组 1 时 陆/柒 仍可当教官；学生侧要求 teacherLevel > lvl + lvlDelta(5)，21 级教官可带 1 级学徒。
    { name = "离线先祖·陆", sex = 0, str = 3, dex = 2, agi = 2, vit = 1, wil = 2, age = 264, lvl = 21 },
    { name = "离线先祖·柒", sex = 1, str = 2, dex = 2, agi = 3, vit = 2, wil = 1, age = 312, lvl = 22 },
    { name = "离线先祖·捌", sex = 0, str = 3, dex = 1, agi = 2, vit = 2, wil = 2, age = 258 },
    -- 第 9 人 = 教官（训练所「历练」「传授」教师）：客户端筛选要求
    --   PracticeView.dec:401-421  level >= practice.teachLvl[1](21) 且 age >= 15；
    --   TeachSkillCtrl.dec:88-139  level >= learn.teachLvl[1](30)、occ ~= 99、技能 > 1 个。
    --   所以给 30 级 / 轻步兵(occ 100) / 两个 slot=129 的主动技能（50204、50402）。
    --   追加在末尾（不动前 8 人）：老存档里前 8 人已按旧模板建好，追加不会改名/覆盖。
    { name = "离线教官·玖", sex = 1, str = 5, dex = 3, agi = 3, vit = 4, wil = 3, age = 360,
      lvl = 30, occ = 100, skills = { 50204, 50402 } },
    -- 第 10 人 = 学徒（学校学生）：getChildActors() 只认 CAREER_STATUS == eUnderage(2)；
    --   学校学生选择要求 age ∈ [5,15) 岁（studentAge={60,180} 月）→ age=120 月 = 10 岁。
    { name = "离线学徒·拾", sex = 0, str = 1, dex = 1, agi = 1, vit = 1, wil = 1, age = 120,
      career = 2 },
}

-- 【性别与爵位修复（v6）】
--   原模板把女性写成 sex=2，但客户端 SEX 只有 FEMALE=0 / MALE=1（global.dec:585）：
--   sex=2 的角色在客户端 getSexModel 里被当成女性画出来，却在 marriage.lua 的
--   sexOf/资格校验里既不是男也不是女 → 无法相亲、无法成为配偶。
--   同一批模板的 ACTOR_PROP_TITLE 全是 0，而 MarryWnd:initData 的候选列表只显示
--   `title > 0 and title <= titleMax` 的角色（MarryWnd.dec:173-183）→ 婚配窗口左列
--   一个可选角色都没有，整个相亲/婚配/怀孕/生育链路点不进去。
--   因此 ensureFamily 兜底：给"模板里的成年未婚先祖"授予骑士爵位（title=1），
--   并把老存档里 sex=2 的模板角色改成 0（女）。只认模板名字，不碰玩家自己生的孩子。
local FAMILY_TEMPLATE_NAMES = {}
for _, tpl in ipairs(M.FAMILY_NAMES) do FAMILY_TEMPLATE_NAMES[tpl.name] = tpl end
M.FAMILY_TEMPLATE_NAMES = FAMILY_TEMPLATE_NAMES

local function seedFamilyMarriageFields(store)
    local familyMeta = {}
    if not (store.familySeed and store.familySeed.templateV) then
        -- 一次性迁移老存档里的模板角色
        for _, actor in pairs(store.actors or {}) do
            if type(actor) == "table" and actor.kind == "family" and FAMILY_TEMPLATE_NAMES[actor.name] then
                actor.props = actor.props or {}
                local tpl = FAMILY_TEMPLATE_NAMES[actor.name]
                if tonumber(actor.props[P.CREATURE_PROP_SEX]) == 2 then
                    actor.props[P.CREATURE_PROP_SEX] = tpl.sex or 0
                    if actor.sex == 2 then actor.sex = tpl.sex or 0 end
                end
                local adult = (tonumber(actor.props[P.ACTOR_PROP_CAREER_STATUS]) or 0) ~= C.CAREER.UNDERAGE
                    and (tonumber(tpl.age) or 0) >= 16 * 12
                if adult and (tonumber(actor.props[P.ACTOR_PROP_TITLE]) or 0) <= 0 then
                    actor.props[P.ACTOR_PROP_TITLE] = 1
                end
                if adult then familyMeta[actor.name] = true end
            end
        end
        store.familySeed = type(store.familySeed) == "table" and store.familySeed or {}
        store.familySeed.templateV = 1
    end
    -- 任一成年先祖持有爵位 1 时，把爵位 1 记入已拥有列表（称号界面/SetTitle 一致）
    if next(familyMeta) ~= nil or (store.familySeed and store.familySeed.templateV) then
        local ts = store.titles
        if type(ts) ~= "table" then
            store.titles = { version = 1, owned = { { id = 0 }, { id = 1 } }, current = 0, purchases = 0, goldSeeded = false }
        elseif type(ts.owned) == "table" then
            local has = false
            for _, e in ipairs(ts.owned) do
                local id = type(e) == "table" and tonumber(e.id) or tonumber(e)
                if id == 1 then has = true end
            end
            if not has then ts.owned[#ts.owned + 1] = { id = 1 } end
        end
    end
end

-- @return 新建的 actor 列表（已存在则不重复建）
function M.ensureFamily(store, count)
    store.actors = store.actors or {}
    local existing = 0
    for _, a in pairs(store.actors) do
        if a.kind == "family" then existing = existing + 1 end
    end
    local out = {}
    local want = count or #M.FAMILY_NAMES
    for i = existing + 1, want do
        local tpl = M.FAMILY_NAMES[i]
        if not tpl then break end
        -- 年龄：born = 当前世界时间 - 模板年龄（月），客户端 getAge = (USER_PROP_TIME - BORN_MONTH)/12
        local wt = (store.user and tonumber(store.user.worldTime)) or C.OFFLINE.startWorldTime or 25
        local ageMonths = tpl.age or 0
        local born = wt - ageMonths
        local props = {
            [P.CREATURE_PROP_STR] = tpl.str,
            [P.CREATURE_PROP_DEX] = tpl.dex,
            [P.CREATURE_PROP_AGI] = tpl.agi,
            [P.CREATURE_PROP_VIT] = tpl.vit,
            [P.CREATURE_PROP_WIL] = tpl.wil,
            [P.CREATURE_PROP_SEX] = tpl.sex,
            [P.CREATURE_PROP_LVL] = tpl.lvl or 1,
            -- 职业状态：0=入队(eInTeam)，2=未成年(eUnderage)。学校学生只认 2
            -- （actorPart.dec:157 getChildActors → actor:isUnderage）。
            [P.ACTOR_PROP_CAREER_STATUS] = tpl.career or 0,
            -- 肖像年龄按「岁」填（月/12），填月份会让客户端去索引不存在的立绘
            [P.ACTOR_PROP_APPEARANCE_AGE] = math.floor(ageMonths / 12),
            [P.ACTOR_PROP_RETIRE_MONTH] = born + 65 * 12,
            [P.ACTOR_PROP_DEAD_MONTH] = born + 80 * 12,
            -- 成年先祖默认骑士爵位：婚配窗口候选列表要求 ACTOR_PROP_TITLE>0
            [P.ACTOR_PROP_TITLE] = ((tpl.career or 0) ~= 2 and ageMonths >= 16 * 12) and 1 or 0,
        }
        -- 模板给了职业时才覆盖（默认走 propsFromTemplate 的 occu=99 新兵）
        if tpl.occ then props[P.CREATURE_PROP_OCCUP] = tpl.occ end
        local actor = M.createActor(store, {
            kind = "family",
            name = tpl.name,
            bornMonth = born,
            props = props,
        })
        -- 年龄是 actor 级字段，overrides.props 只覆盖 prop 表，这里再补字段
        actor.age = ageMonths
        -- 模板自带技能（教官）：SkillsSC 由 login.flushPendingGroups 补发
        if type(tpl.skills) == "table" then
            actor.skills = {}
            for _, sid in ipairs(tpl.skills) do actor.skills[#actor.skills + 1] = sid end
        end
        -- 派生属性基于覆盖后的基础值重算（否则力量改了物攻还是模板值）
        local pr = actor.props
        pr[P.CREATURE_PROP_PATK] = (pr[P.CREATURE_PROP_STR] or 0) * 2
        pr[P.CREATURE_PROP_PDEF] = math.floor((pr[P.CREATURE_PROP_VIT] or 0) / 2)
        pr[P.CREATURE_PROP_MATK] = (pr[P.CREATURE_PROP_WIL] or 0) * 2
        pr[P.CREATURE_PROP_MDEF] = math.floor((pr[P.CREATURE_PROP_WIL] or 0) / 2)
        pr[P.CREATURE_PROP_BATTLE_AGI] = pr[P.CREATURE_PROP_AGI] or 0
        pr[P.CREATURE_PROP_WGT_MAX] = 1000 + (pr[P.CREATURE_PROP_STR] or 0) * 100
        out[#out + 1] = actor
    end
    seedFamilyMarriageFields(store)
    return out
end

function M.commitRole(store, name)    store.pending = store.pending or {}
    local uid = store.pending.descentUid
    local actor = uid > 0 and store.actors[uid] or nil
    if not actor then
        actor = M.createActor(store, { kind = "descent", name = "" })
    end
    actor.kind = "role"
    actor.name = name or actor.name or ""
    actor.props[P.ACTOR_PROP_USERID] = (store.user and store.user.uid) or 0

    store.role = store.role or {}
    store.role.uid = actor.uid
    store.role.created = true
    store.pending.roleName = actor.name
    return actor
end

return M
