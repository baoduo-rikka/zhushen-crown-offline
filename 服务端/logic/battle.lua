--------------------------------------------------------------------------------
-- battle.lua —— 战斗（离线版 v1：自动结算）
--
-- 【为什么有这一层】
--   本作战斗是**服务端权威**的回合制推演：客户端 battle/*.dec 只负责播放表现，
--   伤害/命中/移动全部由服务端算完，用 BattleMsg(eBattleMsg=3002) 下发的
--   action 流驱动。离线版必须自己扮演"服务端"，先给一条能跑完的通路。
--
-- 【v1 目标：能进、能结算】
--   流程（帧顺序与在线版一致，全部来自客户端 net/RunGameState.dec:155-174）：
--     1) 可选：CreateMonsterMsgSC 造敌人（thingfactory.dec:222 只吃 uid/名字/属性数组）
--     2) 可选：ThingBrushPropsMsgSC 给我方角色补战场属性（tile/team/...）
--     3) BattleInitSC{levelid, triggerId}         -> LevelLoader:loadLevel
--     4) BattlePrepareSC{creatures, locks, locs, finished}
--        注意 locs 只给 0~1 个时客户端走"不需要摆放"分支，自己回 BattlePrepareCS
--        （battle/battleassiststate_prepare.dec:21 needPut）
--     5) 收到 BattlePrepareCS -> BattleStartSC{levelid, allys, enemys, resultId}
--     6) BattleEndSC{isEnd=1} + BattleResultSC{win, triggerId}  —— 自动判胜
--
-- 【v2 待办】真正的回合推演：移动/攻击/技能/命中/伤害/反击/死亡/AI。
--   需要的输入都在配置里（jobs/skills/monsters/levels + res/cfg/levels/*.json 的
--   地图与出生点），但要先把"客户端如何消费 action 帧"逐条对齐，见实现笔记 §13。
--
-- 【硬性规则】不写死任何 cmdID / subID / 属性号，全部走 logic/const.lua 的查表。
--------------------------------------------------------------------------------

local pbwrap = require "logic.pbwrap"
local C      = require "logic.const"

local M = {}

-- 单机固定战利品
M.DEFAULT_SILVER = 200
M.DEFAULT_EXP = 60

--------------------------------------------------------------------------------
-- 常量：全部从客户端 pb / ThingPropID 查表
--------------------------------------------------------------------------------
local BATTLE_CMD = C.cmd.BATTLE

local function bp(name)   -- BATTLE_PROP_xxx
    local id = C.prop[name]
    if not id then error("const: ThingPropID 缺少 " .. name) end
    return id
end

local function cp(name)   -- CREATURE_PROP_xxx
    local id = C.prop[name]
    if not id then error("const: ThingPropID 缺少 " .. name) end
    return id
end

M.BATTLE_PROP_MIN = C.prop.BATTLE_PROP_MIN
M.CREATURE_PROP_MIN = C.prop.CREATURE_PROP_MIN

-- 我方站位（关卡坐标系，tile 索引从 1 开始）
M.ALLY_TILE = { x = 3, y = 3 }
-- 敌人站位：从右往左排，最多 6 个
M.ENEMY_TILES = {
    { x = 7, y = 3 }, { x = 7, y = 4 }, { x = 7, y = 5 },
    { x = 8, y = 3 }, { x = 8, y = 4 }, { x = 8, y = 5 },
}

-- 敌人 uid 基址：避开真实实体 uid（服务端下发的生物 uid 都从 100 起）
M.MON_UID_BASE = 900000

--------------------------------------------------------------------------------
-- 属性数组构造
--
-- thingfactory.dec 的循环是 `for i,v in ipairs(arr) do setProp(BASE + i, v) end`，
-- 所以数组下标 i 对应的 propId = BASE + i；ipairs 遇 nil 截断 ⇒ 必须连续填。
--------------------------------------------------------------------------------

-- @param values table  {[propId] = value}
-- @param from   number 第一个要填的 propId
-- @param to     number 最后一个要填的 propId（含）
local function denseProps(values, from, to)
    local arr = {}
    for propId = from, to do
        arr[#arr + 1] = values[propId] or 0
    end
    return arr
end

-- 生物属性：HP..MHIT 这一段连续填（够客户端建怪与战斗表现使用）
local CREATURE_TO = nil
local function creatureRange()
    if not CREATURE_TO then
        -- 取 MBASE 之后第一个"我方私有"字段前一位，这一段是战斗要用的公有属性
        CREATURE_TO = cp("CREATURE_PROP_MHIT")
    end
    return CREATURE_TO
end

-- 战场属性：TILEX..AP 这一段
local BATTLE_TO = nil
local function battleRange()
    if not BATTLE_TO then
        BATTLE_TO = bp("BATTLE_PROP_AP")
    end
    return BATTLE_TO
end

-- 造一个怪物属性表：怪物配置行是 cfg/data/monsters.lua
--   行字段：{ id, name, occu, model, ai, camp, lvl, hp, str, dex, agi, vit, per, wil,
--            pdef, mdef, atktype, atk, matk, hitrate, move, atkrng, skillid, ... }
local function monsterCreatureProps(row, uid)
    local lv  = tonumber(row.lvl)  or 1
    local hp  = tonumber(row.hp)   or 10
    local atk = tonumber(row.atk)  or 1
    local vals = {
        [cp("CREATURE_PROP_HP")]     = hp,
        [cp("CREATURE_PROP_HP_MAX")] = hp,
        [cp("CREATURE_PROP_LVL")]    = lv,
        [cp("CREATURE_PROP_OCCUP")]  = tonumber(row.occu) or 0,
        [cp("CREATURE_PROP_SEX")]    = tonumber(row.sex)  or 1,
        [cp("CREATURE_PROP_ID")]     = tonumber(row.id)   or 0,
        [cp("CREATURE_PROP_STR")]    = tonumber(row.str)  or 0,
        [cp("CREATURE_PROP_DEX")]    = tonumber(row.dex)  or 0,
        [cp("CREATURE_PROP_AGI")]    = tonumber(row.agi)  or 0,
        [cp("CREATURE_PROP_VIT")]    = tonumber(row.vit)  or 0,
        [cp("CREATURE_PROP_PER")]    = tonumber(row.per)  or 0,
        [cp("CREATURE_PROP_WIL")]    = tonumber(row.wil)  or 0,
        [cp("CREATURE_PROP_MOV")]    = tonumber(row.move)   or 3,
        [cp("CREATURE_PROP_MOVNUM")] = 1,
        [cp("CREATURE_PROP_ACTNUM")] = 1,
        [cp("CREATURE_PROP_ATKRNG")] = tonumber(row.atkrng) or 1,
        [cp("CREATURE_PROP_ATKNUM")] = 1,
        [cp("CREATURE_PROP_AATKNUM")]= 1,
        [cp("CREATURE_PROP_AP")]     = 10,
        [cp("CREATURE_PROP_PATK")]   = atk,
        [cp("CREATURE_PROP_PDEF")]   = tonumber(row.pdef) or 0,
        [cp("CREATURE_PROP_MDEF")]   = tonumber(row.mdef) or 0,
        [cp("CREATURE_PROP_PHIT")]   = 100,
        [cp("CREATURE_PROP_MHIT")]   = 100,
    }
    return denseProps(vals, C.prop.CREATURE_PROP_MIN + 1, creatureRange())
end

-- 战场属性数组（Creature:getProp(BATTLE_PROP_TILEX) 等读取）
local function battleProps(x, y, team, group)
    local vals = {
        [bp("BATTLE_PROP_TILEX")]   = x,
        [bp("BATTLE_PROP_TILEY")]   = y,
        [bp("BATTLE_PROP_TEAM")]    = team,
        [bp("BATTLE_PROP_GROUP")]   = group or 0,
        [bp("BATTLE_PROP_TURN")]    = 0,
        [bp("BATTLE_PROP_MOVNUM")]  = 1,
        [bp("BATTLE_PROP_ACTNUM")]  = 1,
        [bp("BATTLE_PROP_ATKNUM")]  = 1,
        [bp("BATTLE_PROP_AATKNUM")] = 1,
        [bp("BATTLE_PROP_MOV")]     = 3,
        [bp("BATTLE_PROP_AP")]      = 10,
    }
    return denseProps(vals, C.prop.BATTLE_PROP_MIN + 1, battleRange())
end
M._creatureProps = monsterCreatureProps
M._battleProps = battleProps

--------------------------------------------------------------------------------
-- 我方参战角色：CreatePlayerMsgSC（ThingMsg 1003）
--
-- 【真机实测的 P0】Battle:destroy()（app/battle/battle.luac:500-507）会把上一场
-- 所有参战生物（含我方）从 GameApp.thingTable_ 销毁。下一场 BattlePrepareSC 的
-- battleassiststate_prepare.luac:68-72 要用 thingTable_:getThing(uid) 取我方，
-- 取不到就 creature=nil 崩在 :71，客户端永远发不出 BattlePrepareCS ⇒ 只能打一场。
-- 真实服务器每场都会推 CreatePlayerMsgSC：createPlayer → Player:create()，
-- Player:ctor() 带 createView=true 并补 Avatar/Hud，同时解决「生物不存在」与
-- 「登录期 Actor 无 view_ 导致 toMap 崩在 creature.luac:104」两个问题。
--------------------------------------------------------------------------------
local function actorByUid(store, uid)
    local actors = type(store) == "table" and store.actors or nil
    if type(actors) ~= "table" then return nil end
    return actors[uid] or actors[tostring(uid)] or nil
end

function M.buildAllyPlayerMsg(store, uid, tile)
    uid = tonumber(uid) or 0
    tile = tile or M.ALLY_TILE
    local actor = actorByUid(store, uid)
    local src = actor and require("logic.thing").buildActorMsgSC(store, actor) or nil
    local msg = pbwrap.new("ThingMsg_pb", "CreatePlayerMsgSC")
    msg.uid = uid
    msg.name = (src and src.name) or (actor and actor.name) or "战斗角色"
    if src then
        pbwrap.fillRepeated(msg, "creaturePublicProps", src.creatureProps)
        pbwrap.fillRepeated(msg, "actorPublicProps", src.actorProps)
    else
        -- 无存档角色时给一组合法兜底（正常流程 store.actors[ally] 一定存在）
        pbwrap.fillRepeated(msg, "creaturePublicProps",
            monsterCreatureProps({ lvl = 1, hp = 50, atk = 5, occu = 0, sex = 1, id = 0 }, uid))
        pbwrap.fillRepeated(msg, "actorPublicProps", {})
    end
    pbwrap.fillRepeated(msg, "battlePublicProps", battleProps(tile.x, tile.y, 0, 0))
    return msg
end

function M.emitAllyPlayer(ctx, store, uid, tile)
    local msg = M.buildAllyPlayerMsg(store, uid, tile)
    ctx.respond(C.cmd.THING, C.pb.Thing.eCreatePlayerSC, msg)
    print(string.format("[BATTLEDBG] 我方 Player 重建 uid=%d", msg.uid))
    return msg
end

--------------------------------------------------------------------------------
-- 配置读取（真机有客户端全局配置表，单测里没有 ⇒ pcall 降级）
--------------------------------------------------------------------------------
local function cfgGetAll(name)
    local cfg = rawget(_G, name)
    if not cfg or type(cfg.getAll) ~= "function" then return nil end
    local ok, rows = pcall(function() return cfg:getAll() end)
    if ok and type(rows) == "table" then return rows end
    return nil
end

local function cfgGet(name, id)
    local cfg = rawget(_G, name)
    if not cfg or type(cfg.get) ~= "function" then return nil end
    local ok, row = pcall(function() return cfg:get(id) end)
    if ok and type(row) == "table" then return row end
    return nil
end
M.cfgGet = cfgGet

-- 触发器行：cfg/data/triggers.lua（param 是逗号分隔的怪物 id 串）
local function triggerRow(triggerId)
    return cfgGet("TriggersConfig", triggerId)
end

-- 敌人怪物 id 列表
local function monsterIds(row, limit)
    local ids = {}
    local param = row and row.param
    if type(param) == "string" then
        for s in string.gmatch(param, "[^,]+") do
            local n = tonumber(s)
            if n and n > 0 then ids[#ids + 1] = n end
            if limit and #ids >= limit then break end
        end
    elseif type(param) == "table" then
        for i = 1, #param do
            local n = tonumber(param[i])
            if n and n > 0 then ids[#ids + 1] = n end
            if limit and #ids >= limit then break end
        end
    end
    return ids
end
M.monsterIds = monsterIds

-- 关卡 id：触发器 param1（triggers 表里 101001 -> 101，levels.lua 有 101.json）
local function levelIdOf(row)
    if not row then return 101 end
    local lv = tonumber(row.param1)
    if lv and lv > 0 then return lv end
    return 101
end
M.levelIdOf = levelIdOf

--------------------------------------------------------------------------------
-- 帧构造
--------------------------------------------------------------------------------
-- 消息类名 -> 子号 的显式映射
-- 【为什么不能拼 "e"..类名】消息类名与枚举名并非严格同名：
--   类 CreateMonsterMsgSC 对应枚举 eCreateMonsterSC（少了 Msg）
--   类 ThingBrushPropsMsgSC 对应枚举 eBrushPropsSC
--   类 BattlePrepareSC 对应枚举 eBattlePrepareSC（SC/CS 只差一个字母，极易错位）
local BATTLE_SUB = {
    BattleInitSC    = C.pb.Battle.eBattleInitSC,
    BattlePrepareSC = C.pb.Battle.eBattlePrepareSC,
    BattleStartSC   = C.pb.Battle.eBattleStartSC,
    BattleEndSC     = C.pb.Battle.eBattleEndSC,
    BattleResultSC  = C.pb.Battle.eBattleResultSC,
}
local THING_SUB = {
    CreateMonsterMsgSC      = C.pb.Thing.eCreateMonsterSC,
    ThingBrushPropsMsgSC    = C.pb.Thing.eBrushPropsSC,
    CreateGoodsSC           = C.pb.Thing.eCreateGoods,
    PackageAddItemSC        = C.pb.Thing.ePackageAddItemSC,
    ActorLvlPropIncreasedSC = C.pb.Thing.eActorLvlPropIncreasedSC,
}

local function newBattle(subName)
    local sub = BATTLE_SUB[subName]
    if not sub then error("battle: 未登记的 Battle 消息 " .. tostring(subName)) end
    return pbwrap.new("BattleMsg_pb", subName), sub
end

local function newThing(subName)
    local sub = THING_SUB[subName]
    if not sub then error("battle: 未登记的 Thing 消息 " .. tostring(subName)) end
    return pbwrap.new("ThingMsg_pb", subName), sub
end

-- 我方角色主 uid（actor 表里的玩家角色）
local function allyUid(store)
    local role = store and store.role
    if type(role) == "table" and tonumber(role.uid) then return tonumber(role.uid) end
    return tonumber(store and store.actorUid) or 100
end
M.allyUid = allyUid

--------------------------------------------------------------------------------
-- 入口：从地图点进入战斗
--
-- @param ctx      上下文（见 init.lua 的 ctx 契约，必须有 respond）
-- @param point    地图点 id（maps.lua 的 point）
-- @param triggerId 触发器 id（triggers.lua）
-- @return battle 会话表（存进 store.battle，供后续 BattlePrepareCS 用）
--------------------------------------------------------------------------------
function M.enter(ctx, point, triggerId)
    local store = ctx.store or {}
    local row = triggerRow(triggerId)
    local levelId = levelIdOf(row)
    local ally = allyUid(store)
    -- 敌人：触发器 param 里的怪物 id，最多 6 个（站位表长度）
    local ids = monsterIds(row, #M.ENEMY_TILES)
    local monsters = {}
    for i = 1, #ids do monsters[#monsters + 1] = M.MON_UID_BASE + i end

    local sess = {
        point = point,
        triggerId = triggerId,
        levelId = levelId,
        ally = ally,
        monsters = monsters,
        monsterIds = ids,
        turn = 0,
    }
    store.battle = sess

    -- ① 造敌人：客户端 thingfactory.dec:222 createMonster 只吃这三个字段
    for i, mid in ipairs(ids) do
        local mrow = cfgGet("MonsterConfig", mid) or cfgGet("MonstersConfig", mid) or {}
        local sc, sub = newThing("CreateMonsterMsgSC")
        sc.uid  = M.MON_UID_BASE + i
        sc.name = tostring(mrow.name or ("怪物" .. tostring(mid)))
        pbwrap.fillRepeated(sc, "creaturePublicProps", monsterCreatureProps(mrow, sc.uid))
        local tile = M.ENEMY_TILES[i] or M.ENEMY_TILES[#M.ENEMY_TILES]
        -- 敌方 TEAM.ENEMY = 1（base/global.dec:958），组号 1
        pbwrap.fillRepeated(sc, "battlePublicProps", battleProps(tile.x, tile.y, 1, 1))
        ctx.respond(C.cmd.THING, sub, sc)
    end

    -- ①b 我方战斗实体：真实服务器每场推 CreatePlayerMsgSC（Player 带 view/Avatar/Hud）。
    --     必须在 BattleInitSC/BattlePrepareSC 之前，否则第二场起 thingTable_ 里没有我方，
    --     BattlePrepareSC 处理时 creature=nil，客户端发不出 BattlePrepareCS（战斗卡死）。
    M.emitAllyPlayer(ctx, store, ally, M.ALLY_TILE)

    -- ② 我方角色的战场属性：客户端 CreateActorMsgSC 没有 battleProps 字段，
    --    只能用刷属性帧补（ThingMsg_pb.eBrushPropsSC = 1067）
    local brush, bsub = newThing("ThingBrushPropsMsgSC")
    brush.uid = ally
    local ids2, vals = {}, {}
    local function put(propId, v)
        ids2[#ids2 + 1] = propId
        vals[#vals + 1] = v
    end
    -- TEAM.ALLY = 0
    put(bp("BATTLE_PROP_TILEX"), M.ALLY_TILE.x)
    put(bp("BATTLE_PROP_TILEY"), M.ALLY_TILE.y)
    put(bp("BATTLE_PROP_TEAM"), 0)
    put(bp("BATTLE_PROP_GROUP"), 0)
    put(bp("BATTLE_PROP_TURN"), 0)
    put(bp("BATTLE_PROP_MOVNUM"), 1)
    put(bp("BATTLE_PROP_ACTNUM"), 1)
    put(bp("BATTLE_PROP_ATKNUM"), 1)
    put(bp("BATTLE_PROP_AATKNUM"), 1)
    put(bp("BATTLE_PROP_MOV"), 3)
    put(bp("BATTLE_PROP_AP"), 10)
    -- repeated 字段只能 append（protobuf.dec:349-352 禁止整体赋值）
    pbwrap.fillRepeated(brush, "propID", ids2)
    pbwrap.fillRepeated(brush, "intValue", vals)
    ctx.respond(C.cmd.THING, bsub, brush)

    -- ③ 初始化战场
    local init, isub = newBattle("BattleInitSC")
    init.levelid = levelId
    init.triggerId = triggerId
    ctx.respond(BATTLE_CMD, isub, init)

    -- ④ 准备阶段：locs 给空表 ⇒ 客户端 needPut() = false，自己回 BattlePrepareCS
    local pre, psub = newBattle("BattlePrepareSC")
    pbwrap.fillRepeated(pre, "creatures", { ally })
    -- locks / locs 留空（repeated 默认空表），客户端据此走"不需要摆放"分支
    pre.finished = 1
    ctx.respond(BATTLE_CMD, psub, pre)

    return sess
end

--------------------------------------------------------------------------------
-- 收到 BattlePrepareCS：开打 + 立即结算（v1 自动判胜）
--
-- 客户端收到 BattleStartSC 后用 allys/enemys 的 **uid** 去 thingTable_ 取实例
-- （RunGameState.dec startBattle），所以这里必须回 uid 数组而不是生物对象。
--------------------------------------------------------------------------------
M.PREPARE_SUB = C.pb.Battle.eBattlePrepareCS

function M.prepareReq(ctx, req)
    local store = ctx.store or {}
    local sess = store.battle
    if not sess then return nil end
    -- 幂等：重复 PrepareCS（重连/重发）不重发 Start，也不重复挂结算
    if sess.endPending then return nil end

    -- 【坑】我方 uid 必须以客户端为准：客户端 ACTORPART 里的持久角色 uid 是 2 之类的小号，
    -- 而 allyUid() 猜出来的 100 是**战斗内临时 creature** 的 uid。结果 mvps 里带 100，
    -- BattleResultWnd:updateActorItem 用 thingTable_:getThing(100) 取不到 → 崩在
    -- BattleResultWnd.luac:151（actor 为 nil），战利品窗口点「确定」也关不掉。
    -- BattlePrepareCS.creatures 就是客户端实际带进战斗的我方 uid 列表，直接采信。
    -- 多名参战角色全部记进 sess.participants（每人各得一份经验，见 M.settle）。
    if req and req.creatures and #req.creatures > 0 then
        local list = {}
        for i = 1, #req.creatures do
            local uid = tonumber(req.creatures[i])
            if uid and uid > 0 and uid < M.MON_UID_BASE then
                list[#list + 1] = uid
            end
        end
        if #list > 0 then
            sess.participants = list
            if list[1] ~= sess.ally then
                print(string.format("OFFLINE| battle ally uid %s -> %d（采信客户端）",
                    tostring(sess.ally), list[1]))
            end
            sess.ally = list[1]
        end
    end

    local start, ssub = newBattle("BattleStartSC")
    start.levelid = sess.levelId
    pbwrap.fillRepeated(start, "allys", { sess.ally })
    pbwrap.fillRepeated(start, "enemys", sess.monsters or {})
    start.resultId = tonumber(sess.resultId) or 0
    start.enemyIsPlayer = 0
    start.noInjury = 0
    ctx.respond(BATTLE_CMD, ssub, start)

    -- 【不再与 BattleStartSC 同批结算】同一批里 Start+End 会让客户端跳过整个战斗场景，
    -- 直接弹「战斗胜利」（真机实测）。改为：Start 之后把结算挂到下一拍心跳（≈3s），
    -- 这样战斗场景会真的被加载并播放，再由 tick() 收场。
    sess.endPending = true
    sess.endAtTick = (sess.endAtTick or 0) + 1
    return nil
end

--------------------------------------------------------------------------------
-- 心跳推进：把挂起的结算帧发出去
--
-- 由 logic/init.lua 在每拍心跳（cmd=3000/sub=2001）里调用。
-- 只推进一次，发完就清 store.battle。
--------------------------------------------------------------------------------
--------------------------------------------------------------------------------
-- 真实奖励结算（v2）
--
-- 协议依据（全部贴客户端源码，不猜）：
--   BattleResultSC：BattleMsg_pb.BattleResultSC {win, triggerId, rewards, perkRewards,
--     mvps, battleIndex, taskType}；BattleManager.BattleResultSC（battle\BattleManager.luac:292-363）
--     把 rewards 每条转成 {type=v.type, num=v.reward1, id=v.reward2}，
--     把 mvps 每条转成 {uid=v.actorUId, exp=v.realAddExp, mvpFlg=v.mvpFlg}。
--   REWARD_TYPE（base\global.luac:1084-1106）：EXP=1 SILVER=2 CRYSTAL=3 GOODS=4 RESOUCE=5 ...
--   BattleResultRewardWnd:initData（windows\battle\BattleResultRewardWnd.luac:121-134）：
--     type==EXP 跳过；其余走 UIRewardHelper.createRewardItemN(type, id, num)。
--   BattleResultWnd:updateItemExpEffect（BattleResultWnd.luac:244-316）：
--     curExp = actor:getProp(ACTOR_PROP_EXP)；oldExp = curExp - addExp，负值会按
--     LevelUpConfig 逐级回退 —— 所以 realAddExp 必须满足「结算后经验 - realAddExp = 结算前经验」。
--   ActorLvlPropIncreasedSC（ThingMsg_pb / RunGameState.luac:1161-1184）：
--     props × LvlProp{propId, oldVal, newVla}，客户端映射成 {propId, oldVal, newVal}；
--     BattleResultWnd:onLevelUp 只收「GameApp.curBattle_ 存在 或 isSweep」的帧。
--     showLevelUPDetail（BattleResultWnd.luac:381-486）会直接索引
--     LVL / HP_MAX / STR / DEX / AGI / VIT / PER / WIL 这 8 个 propId 的 oldVal/newVal，
--     缺一个就 nil 索引崩溃 ⇒ 这 8 项必须全给。
--   掉落入包：CreateGoodsSC（ThingFactory:CreateGoodsSC thingfactory.luac:391-432）
--     建 Equip 实例；PackageAddItemSC{items=[uid...]}（thingfactory.luac:652-660）进背包。
--------------------------------------------------------------------------------
local REWARD_SILVER   = 2   -- REWARD_TYPE.SILVER
local REWARD_CRYSTAL  = 3   -- REWARD_TYPE.CRYSTAL
local REWARD_GOODS    = 4   -- REWARD_TYPE.GOODS

local function num(v) return tonumber(v) or 0 end

-- LootConfig 组 → rewards 数组 {type, num, id}
-- 真机全局 LootConfig:get(groupId) 已 parseRow 出 .rewards；纯 Lua 单测也可直接 stub
-- {rewards={{type=...,num=...,id=...}}} 或 lt1_type/lt1_param1/lt1_param2 原始列。
function M.lootRewards(groupId)
    groupId = num(groupId)
    if groupId <= 0 then return {} end
    local row = cfgGet("LootConfig", groupId)
    if not row then return {} end
    local out = {}
    if type(row.rewards) == "table" then
        for _, r in ipairs(row.rewards) do
            local t = num(r.type)
            if t > 0 then out[#out + 1] = { type = t, num = num(r.num), id = num(r.id) } end
        end
        return out
    end
    for i = 1, 20 do
        local t = num(row["lt" .. i .. "_type"])
        if t == 0 then break end
        out[#out + 1] = {
            type = t,
            num  = num(row["lt" .. i .. "_param1"]),
            id   = num(row["lt" .. i .. "_param2"]),
        }
    end
    return out
end

local function monsterRowOf(trigger, mid)
    if mid and mid > 0 then
        local r = cfgGet("MonsterConfig", mid) or cfgGet("MonstersConfig", mid)
        if r then return r end
    end
    if trigger then
        local id = num(trigger.monsterID)
        if id > 0 then
            return cfgGet("MonsterConfig", id) or cfgGet("MonstersConfig", id)
        end
    end
    return nil
end

-- 计算本场奖励（纯函数，便于单测）
-- 规则（可复现、配置优先、保底 DEFAULT）：
--   银币 = max(DEFAULT_SILVER, LootConfig 里 type=2 的合计, 怪物行 silver × 怪物只数)
--   经验 = max(DEFAULT_EXP,    怪物行 exp × 怪物只数, param 怪物各自 exp 合计)
--   水晶 = LootConfig 里 type=3 的合计
--   掉落 = LootConfig 里 type=4(GOODS) 的每一项 {id, num}（id 为 EquipmentConfig 装备 id）
--   其余类型（5 资源 / 6 声望 / 9 嵌套组 / 13 附魔…）只进结算窗展示，不入账（见文档限制）
function M.computeRewards(sess, trigger)
    sess = sess or {}
    trigger = trigger or triggerRow(sess.triggerId)
    local count = #(sess.monsterIds or {})
    if count <= 0 and trigger then count = #monsterIds(trigger) end
    if count <= 0 then count = 1 end

    local mrow = monsterRowOf(trigger)
    local mExp = mrow and num(mrow.exp) or 0
    local mSilver = mrow and num(mrow.silver) or 0

    local pExp, pSilver = 0, 0
    for _, mid in ipairs(sess.monsterIds or {}) do
        local r = cfgGet("MonsterConfig", mid) or cfgGet("MonstersConfig", mid)
        if r then
            pExp = pExp + num(r.exp)
            pSilver = pSilver + num(r.silver)
        end
    end

    local loot = M.lootRewards(trigger and trigger.explore_reward)
    local lootSilver, lootCrystal = 0, 0
    local drops, extra = {}, {}
    for _, r in ipairs(loot) do
        if r.type == REWARD_SILVER then
            lootSilver = lootSilver + r.num
        elseif r.type == REWARD_CRYSTAL then
            lootCrystal = lootCrystal + r.num
        elseif r.type == REWARD_GOODS and r.id > 0 and r.num > 0 then
            drops[#drops + 1] = { id = r.id, num = r.num }
        elseif r.type > 0 then
            extra[#extra + 1] = r
        end
    end

    local silver = math.max(M.DEFAULT_SILVER, lootSilver, mSilver * count, pSilver)
    local exp = math.max(M.DEFAULT_EXP, mExp * count, pExp)
    return {
        silver = silver,
        crystal = lootCrystal,
        exp = exp,
        drops = drops,
        extra = extra,
        loot = loot,
    }
end

-- 参战角色 uid 列表（BattlePrepareCS.creatures 采信结果；退回单 ally）
function M.participants(sess)
    local list, seen = {}, {}
    for _, uid in ipairs((sess and sess.participants) or {}) do
        if not seen[uid] then seen[uid] = true; list[#list + 1] = uid end
    end
    if #list == 0 and sess and sess.ally then list[1] = sess.ally end
    return list
end

-- 给单个角色加经验并按 LevelUpConfig 升级
-- @return { oldLvl, newLvl, oldExp, newExp, realAdd, lvlUps }
--   realAdd 满足：newExp - realAdd = oldExp（客户端靠这个反推旧经验条，见文件头）
function M.addActorExp(actor, addExp)
    local props = (actor and actor.props) or {}
    local oldLvl = num(props[cp("CREATURE_PROP_LVL")])
    if oldLvl <= 0 then oldLvl = 1 end
    local oldExp = num(props[cp("ACTOR_PROP_EXP")])
    local newLvl, newExp = oldLvl, oldExp + addExp

    local lvlCfg = cfgGet("LevelUpConfig", oldLvl)
    local consumed = 0
    if lvlCfg and num(lvlCfg.exp) > 0 then
        local curCfg = lvlCfg
        for _ = 1, 500 do
            local need = num(curCfg.exp)
            local nextCfg = cfgGet("LevelUpConfig", newLvl + 1)
            if not nextCfg then
                -- 满级：经验条封顶在 need（不越界）
                if newExp > need then newExp = need end
                break
            end
            if need <= 0 or newExp < need then break end
            newExp = newExp - need
            consumed = consumed + need
            newLvl = newLvl + 1
            curCfg = nextCfg
        end
    end
    local realAdd = consumed + (newExp - oldExp)
    return {
        oldLvl = oldLvl, newLvl = newLvl,
        oldExp = oldExp, newExp = newExp,
        realAdd = realAdd,
        lvlUps = newLvl - oldLvl,
    }
end

-- 构造「掉落道具入包」帧（真机/单测共用）：CreateGoodsSC × N + PackageAddItemSC
-- CreateGoodsSC 的 required 字段：uid / goodsId / num（schema ThingMsg_pb.CreateGoodsSC）
function M.buildGoodsFrames(things)
    local out = {}
    local items = {}
    for _, t in ipairs(things or {}) do
        local sc, sub = newThing("CreateGoodsSC")
        sc.uid = t.uid
        sc.goodsId = t.goodsId
        sc.num = t.count or 1
        sc.heirLoom = 0
        sc.uuid = ""
        sc.illusionId = 0
        sc.godId = 0
        sc.endTimes = 0
        out[#out + 1] = { cmdID = C.cmd.THING, subID = sub, msg = sc }
        items[#items + 1] = t.uid
    end
    if #items > 0 then
        local add, asub = newThing("PackageAddItemSC")
        pbwrap.fillRepeated(add, "items", items)
        out[#out + 1] = { cmdID = C.cmd.THING, subID = asub, msg = add }
    end
    return out
end

function M.tick(ctx)
    local store = ctx.store or {}
    local sess = store.battle
    if not sess or not sess.endPending then return nil end
    -- 幂等：同一会话只结算一次（rewarded 置位 + 清 store.battle 双保险）
    if sess.rewarded then
        store.battle = nil
        return nil
    end
    sess.rewarded = true

    -- 【为什么返回 msgs 而不直接 ctx.respond】tick 在 router.dispatchFrames 之后调用，
    -- 此时 ctx.respond 的收集缓冲区已经关闭；补发帧必须像 flushPendingGroups 那样
    -- 由调用方手工 append（真机/单测都踩过：只在 respond 里发，帧永远到不了 socket）。
    local out = {}
    local win = (sess.win ~= false)   -- 失败（sess.win == false）不给任何奖励

    local silver, crystal, expGain = 0, 0, 0
    local drops = {}
    local rewards = {}

    if win then
        local rw = M.computeRewards(sess)
        silver, crystal, expGain, drops = rw.silver, rw.crystal, rw.exp, rw.drops
        rewards[#rewards + 1] = { type = REWARD_SILVER, num = silver }
        if crystal > 0 then rewards[#rewards + 1] = { type = REWARD_CRYSTAL, num = crystal } end
        for _, d in ipairs(drops) do rewards[#rewards + 1] = { type = REWARD_GOODS, id = d.id, num = d.num } end
        for _, e in ipairs(rw.extra) do rewards[#rewards + 1] = { type = e.type, id = e.id, num = e.num } end
    end

    ----------------------------------------------------------------------------
    -- 1) 参战角色：经验入档 + 升级 + 结算帧（先发升级帧/刷属性帧，再发结算帧）
    ----------------------------------------------------------------------------
    local mvps = {}
    local lvlUps = 0
    local participants = M.participants(sess)
    if win then
        for _, uid in ipairs(participants) do
            local actor = store.actors and store.actors[uid]
            local realAdd = expGain
            if actor and actor.props then
                if expGain > 0 then
                    local r = M.addActorExp(actor, expGain)
                    actor.props[cp("ACTOR_PROP_EXP")] = r.newExp
                    actor.props[cp("CREATURE_PROP_LVL")] = r.newLvl
                    realAdd = r.realAdd
                    -- ① 刷角色属性：客户端 BattleResultWnd 读 actor:getProp(ACTOR_PROP_EXP/LVL)
                    local brush = pbwrap.new("ThingMsg_pb", "ThingBrushPropsMsgSC")
                    brush.uid = uid
                    pbwrap.fillRepeated(brush, "propID", { cp("ACTOR_PROP_EXP"), cp("CREATURE_PROP_LVL") })
                    pbwrap.fillRepeated(brush, "intValue", { r.newExp, r.newLvl })
                    out[#out + 1] = { cmdID = C.cmd.THING, subID = C.pb.Thing.eBrushPropsSC, msg = brush }

                    if r.lvlUps > 0 then
                        lvlUps = lvlUps + 1
                        -- ② 升级详情帧：BattleResultWnd:showLevelUPDetail 需要 8 个 propId 全在
                        local up, usub = newThing("ActorLvlPropIncreasedSC")
                        up.uid = uid
                        up.isSweep = true     -- 让 onLevelUp 在 curBattle_ 已销毁时也收（BattleResultWnd.luac:339）
                        local function addProp(pid, oldV, newV)
                            local p = up.props:add()
                            p.propId = pid
                            p.oldVal = oldV
                            p.newVla = newV
                        end
                        addProp(cp("CREATURE_PROP_LVL"), r.oldLvl, r.newLvl)
                        for _, name in ipairs({ "CREATURE_PROP_HP_MAX", "CREATURE_PROP_STR", "CREATURE_PROP_DEX",
                                               "CREATURE_PROP_AGI", "CREATURE_PROP_VIT", "CREATURE_PROP_PER",
                                               "CREATURE_PROP_WIL" }) do
                            local pid = cp(name)
                            local v = num(actor.props[pid])
                            addProp(pid, v, v)
                        end
                        out[#out + 1] = { cmdID = C.cmd.THING, subID = usub, msg = up }
                        print(string.format("[BATTLEDBG] levelup uid=%d lvl=%d->%d exp=%d->%d",
                            uid, r.oldLvl, r.newLvl, r.oldExp, r.newExp))
                    end
                end
            end
            -- 存档里没有该 uid 的角色（旧单测/临时 creature）：仍回 Mvp 供结算窗显示
            mvps[#mvps + 1] = { uid = uid, exp = expGain, realAdd = realAdd }
        end
    end

    ----------------------------------------------------------------------------
    -- 2) 掉落道具入档 + CreateGoodsSC/PackageAddItemSC 帧
    ----------------------------------------------------------------------------
    local created = {}
    if win and #drops > 0 then
        store.things = store.things or {}
        local StoreMod = require "data.store"
        for _, d in ipairs(drops) do
            local uid = StoreMod.allocUid(store, "thing")
            local thing = {
                uid = uid,
                kind = "goods",
                goodsId = d.id,
                count = d.num,
                params = {},
            }
            store.things[uid] = thing
            created[#created + 1] = thing
        end
        for _, f in ipairs(M.buildGoodsFrames(created)) do out[#out + 1] = f end
    end

    ----------------------------------------------------------------------------
    -- 3) BattleEndSC + BattleResultSC
    ----------------------------------------------------------------------------
    local e, esub = newBattle("BattleEndSC")
    e.resvered = 0
    e.isEnd = 1
    out[#out + 1] = { cmdID = BATTLE_CMD, subID = esub, msg = e }

    local r, rsub = newBattle("BattleResultSC")
    -- win: TEAM.ALLY=0 表示我方赢，TEAM.ENEMY=1 表示失败（base/global.dec:958）
    r.win = win and 0 or 1
    r.triggerId = sess.triggerId
    r.battleIndex = 0
    r.taskType = 0

    -- repeated 的**消息**字段容器是 RepeatedCompositeFieldContainer，只有 add()
    for _, rw in ipairs(rewards) do
        local m = r.rewards:add()
        m.type = rw.type
        m.reward1 = rw.num
        m.reward2 = rw.id or 0
    end
    for _, v in ipairs(mvps) do
        local mvp = r.mvps:add()
        mvp.actorUId = v.uid
        mvp.mvpFlg = 0
        mvp.killCount = sess.killCount or 1
        mvp.exp = v.exp
        mvp.realAddExp = v.realAdd
    end
    out[#out + 1] = { cmdID = BATTLE_CMD, subID = rsub, msg = r }

    ----------------------------------------------------------------------------
    -- 4) 银币/水晶入账 + 刷 user 属性（必须在角色刷属性帧之后：旧单测取最后一个 brush 帧）
    ----------------------------------------------------------------------------
    local user = require("logic.thing").ensureUser(store)
    if win and (silver > 0 or crystal > 0) then
        user.silver = (num(user.silver) + silver)
        user.props = user.props or {}
        user.props[C.prop.USER_PROP_SILVER] = user.silver
        local propIds, vals = { C.prop.USER_PROP_SILVER }, { user.silver }
        if crystal > 0 then
            user.crystal = (num(user.crystal) + crystal)
            user.props[C.prop.USER_PROP_CRYSTAL] = user.crystal
            propIds[#propIds + 1] = C.prop.USER_PROP_CRYSTAL
            vals[#vals + 1] = user.crystal
        end
        -- 【坑】uid 必须填 user.uid：ThingBrushProps 用 uid 去 thingTable_ 找 thing，
        -- 填角色 uid 会静默 return（金币不动）。
        local brush = pbwrap.new("ThingMsg_pb", "ThingBrushPropsMsgSC")
        brush.uid = user.uid
        pbwrap.fillRepeated(brush, "propID", propIds)
        pbwrap.fillRepeated(brush, "intValue", vals)
        out[#out + 1] = { cmdID = C.cmd.THING, subID = C.pb.Thing.eBrushPropsSC, msg = brush }
    end

    -- v6 成就埋点：胜利奖励（经验/升级/银币/掉落）全部入档后，重算派生型目标
    -- （10023/10043/10053 队伍最高等级等 achievement.measure 直接读 store.actors）。
    -- 只在活跃目标可观测进度/状态真实变化时追加一条 AchievementUpdateSC(7002/1003)，
    -- 无活跃目标/失败(win=false)时不产生额外帧。注意：普通战斗胜利本身没有对应
    -- 真实目标；4/5/7/8 盾任务次数在 task 完成路径按 TaskConfig.stars 累计，避免重复。
    if win then
        local okA, ach = pcall(require, "logic.achievement")
        if okA and type(ach) == "table" and type(ach.sync) == "function" then
            local okS, changed, msg = pcall(ach.sync, store, nil)
            if okS and changed and msg then
                out[#out + 1] = {
                    cmdID = ach.CMD or 7002,
                    subID = (ach.SUB and ach.SUB.update) or 1003,
                    msg = msg,
                }
            end
        end
    end

    print(string.format("[BATTLEDBG] reward win=%s trigger=%s silver=%d exp=%d crystal=%d items=%d levelups=%d actors=%d",
        tostring(win), tostring(sess.triggerId), silver, expGain, crystal, #created, lvlUps, #participants))

    store.battle = nil
    store.lastBattleTrigger = sess.triggerId
    if ctx.store_dirty then ctx.store_dirty() end
    return out
end

--------------------------------------------------------------------------------
-- 结算窗「确定」：客户端 GameController:BattleSkipCS() → eBattleSkipCS(3002/1009)
--
-- 【为什么必须回包】客户端 BattleResultWnd:onClose() 先发 BattleSkipCS 再等服务器
--   回 BattleEndSC：RunGameState:BattleEndSC → BattleManager.endBattle 销毁战斗场景、
--   恢复 MainWnd、发 BATTLE_END。不回包则战斗场景永远留着，地图界面被压在下面。
-- 【isEnd 取值】BattleEndSC 里 `if ret.isEnd and ret.isEnd == 0` 会弹竞技场等待窗
--   (ArenaNextWaitWnd)，普通关卡必须给 1，0 只能用于竞技场。
--------------------------------------------------------------------------------
M.SKIP_SUB = C.pb.Battle.eBattleSkipCS

function M.skipReq(ctx)
    local store = ctx.store or {}
    store.battle = nil
    local e, esub = newBattle("BattleEndSC")
    e.resvered = 1
    e.isEnd = 1
    -- MUST use ctx.respond(cmdID, subID, msg): router.dispatch only accepts a single
    -- message object or an array of messages. Returning {cmdID=,subID=,msg=} is
    -- rejected by isRespMsg and silently dropped -> device log shows
    -- "recv[game] cmd=3002 sub=1009" followed by "-> 0 response frames".
    ctx.respond(BATTLE_CMD, esub, e)
    return true
end

return M
