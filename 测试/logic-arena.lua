-- logic-arena.lua —— 城市竞技场（logic/arena.lua）
--
-- 覆盖：
--   A. 路由导出（MapMsg 3003 / 1004、1005）
--   B. 开窗：真实城市+当季赛季 open=1/over=0；无配置城市/赛季未到/不存在城市 open=0/over=1
--   C. 参战成功：JoinArenaSC OK + 扣银币(属性帧) + 每日次数 + 战斗起始帧 + 持久化
--   D. 三回合连战：BattlePrepareCS→BattleStartSC→心跳结算 isEnd=0→下一回合→最终 ResultSC
--      奖励（银币/声望/资源）只发一次、成就/DataPart/声望刷新帧、active 收尾
--   E. 错误分支：银币不足/每日次数用尽/非法等级/非法城市/声望门槛不足/非法声望/体力 0/无阵容
--   F. 幂等：同请求重放不重复扣费；不同参数进行中拒绝；结束后心跳不再出帧
--   G. 赛季切换归档 lastPrestige；跨月重置每日次数
--   H. 随机种子可注入（同种子结果一致、等级影响胜率）
--
-- 运行：powershell -NoProfile -ExecutionPolicy Bypass -File 测试/logic-run.ps1 -Filter arena

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")
local ok, eq = env.ok, env.eq

--------------------------------------------------------------------------------
-- 假配置（结构照抄 打包/stage/src/app/cfg/data/{city,arena,triggers,monsters,loot,prestige}.luac）
--------------------------------------------------------------------------------
_G.CityConfig = {
    get = function(self, id)
        local idn = tonumber(id)
        if idn == 307 then
            return { cityID = 307, name = "city307", arena = {
                { id = 1, startMonth = 1, endMonth = -1, festType = 4 },
            } }
        elseif idn == 551 then
            return { cityID = 551, name = "city551", arena = {
                { id = 1, startMonth = 1, endMonth = -1, festType = 4 },
            } }
        elseif idn == 552 then
            return { cityID = 552, name = "city552", arena = {
                { id = 1, startMonth = 500, endMonth = -1, festType = 4 },   -- 未到开放月
            } }
        elseif idn == 100 then
            return { cityID = 100, name = "city100" }                         -- 没有 arena 字段
        end
        return nil
    end,
}

local function battleCfg(triggerId, minL, maxL, loots)
    return {
        triggerId = triggerId,
        monsterDeck = 10022,
        lvl = { minL, maxL },
        atk = { 0, 21 },
        def = { 0, 3 },
        loots = loots,
    }
end

local ARENA_CFG = {
    id = 1,
    levels = {
        {   -- level 1：不要求声望；3 回合；loot 52001（银币40 + 声望1..6 各4）
            name = "SCRIPT_CITY_ARENA_NAME_1", levelStr = "SCRIPT_CITY_ARENA_LEVEL_30",
            rank = 1, silver = 50, month = 0,
            rewardPrestigeStr = "24-120", rewardSilverStr = "40-200",
            battles = {
                battleCfg(2000201, 20, 24, { { prestige = -1, loot = 52001 } }),
                battleCfg(2000202, 23, 27, { { prestige = -1, loot = 52001 } }),
                battleCfg(2000203, 26, 30, { { prestige = -1, loot = 52001 } }),
            },
        },
        {   -- level 2：prestiges 含 -1 与 1..6（prestigeLvl=2）；3 回合
            name = "SCRIPT_CITY_ARENA_NAME_2", levelStr = "SCRIPT_CITY_ARENA_LEVEL_50",
            rank = 2, silver = 100, month = 0,
            rewardPrestigeStr = "72-360", rewardSilverStr = "100-500",
            prestiges = {
                { prestige = -1, prestigeLvl = 0 },
                { prestige = 1, prestigeLvl = 2 },
                { prestige = 2, prestigeLvl = 2 },
            },
            battles = {
                battleCfg(2000403, 36, 40, {
                    { prestige = -1, loot = 54003 }, { prestige = 1, loot = 54013 },
                    { prestige = 2, loot = 54023 },
                }),
                battleCfg(2000404, 40, 44, {
                    { prestige = -1, loot = 54003 }, { prestige = 1, loot = 54013 },
                    { prestige = 2, loot = 54023 },
                }),
                battleCfg(2000405, 43, 47, {
                    { prestige = -1, loot = 54003 }, { prestige = 1, loot = 54013 },
                    { prestige = 2, loot = 54023 },
                }),
            },
        },
        {   -- level 3：1 回合，loot 含资源 type=5
            name = "SCRIPT_CITY_ARENA_NAME_3", levelStr = "SCRIPT_CITY_ARENA_LEVEL_70",
            rank = 3, silver = 200, month = 0,
            prestiges = {
                { prestige = -1, prestigeLvl = 0 },
                { prestige = 1, prestigeLvl = 3 },
            },
            battles = {
                battleCfg(2000605, 60, 64, {
                    { prestige = -1, loot = 56005 }, { prestige = 1, loot = 56015 },
                }),
            },
        },
    },
}
_G.ArenaConfig = {
    get = function(self, id)
        if tonumber(id) == 1 then return ARENA_CFG end
        return nil
    end,
}

_G.TriggersConfig = {
    get = function(self, id)
        local idn = tonumber(id) or 0
        if idn >= 2000000 and idn < 2100000 then
            return { id = idn, type = 6, param1 = 202011, is_mainline = 0, result_id = 0 }
        end
        return nil
    end,
}

-- 离线敌方替身候选：必须 lvl 落在 battle.lvl 区间、model==JobConfig[occu].bfmodel、
-- mainhand=0、hp=0、isWall=0（见 arena.lua 文件头）
local MONSTERS = {
    [101] = { id = 101, name = "m101", lvl = 20, model = "lang",  occu = 11, mainhand = 0, hp = 0, isWall = 0, str = 10, vit = 10, atk = 5 },
    [102] = { id = 102, name = "m102", lvl = 22, model = "xiong", occu = 12, mainhand = 0, hp = 0, isWall = 0, str = 12, vit = 12, atk = 6 },
    [103] = { id = 103, name = "m103", lvl = 24, model = "lang",  occu = 11, mainhand = 0, hp = 0, isWall = 0, str = 14, vit = 14, atk = 7 },
    [104] = { id = 104, name = "m104", lvl = 38, model = "lang",  occu = 11, mainhand = 0, hp = 0, isWall = 0, str = 20, vit = 20, atk = 9 },
    [105] = { id = 105, name = "m105", lvl = 62, model = "xiong", occu = 12, mainhand = 0, hp = 0, isWall = 0, str = 30, vit = 30, atk = 12 },
    [106] = { id = 106, name = "m106", lvl = 20, model = "lang",  occu = 99, mainhand = 0, hp = 0, isWall = 0 }, -- 职业模型不匹配 → 排除
    [107] = { id = 107, name = "m107", lvl = 20, model = "lang",  occu = 11, mainhand = 0, hp = 50, isWall = 0 }, -- hp>0（城墙类）→ 排除
}
_G.MonstersConfig = {
    getAll = function(self) return MONSTERS end,
    get = function(self, id) return MONSTERS[tonumber(id)] end,
    datebase = MONSTERS,
}
_G.JobConfig = {
    get = function(self, id)
        local map = { [11] = { bfmodel = "lang" }, [12] = { bfmodel = "xiong" }, [99] = { bfmodel = "chuxinzhe" } }
        return map[tonumber(id)]
    end,
}

-- LootConfig：按 loot_group_id 索引；这里混用 rewards 已解析 与 lt*_ 原始列两种形态
_G.LootConfig = {
    get = function(self, id)
        local idn = tonumber(id)
        if idn == 52001 then
            return { id = 4660, loot_group_id = 52001, rewards = {
                { type = 2, num = 40, id = 0 },
                { type = 6, num = 4, id = 1 }, { type = 6, num = 4, id = 2 },
                { type = 6, num = 4, id = 3 }, { type = 6, num = 4, id = 4 },
                { type = 6, num = 4, id = 5 }, { type = 6, num = 4, id = 6 },
            } }
        elseif idn == 54003 then
            return { id = 4718, loot_group_id = 54003,
                lt1_type = 2, lt1_param1 = 100, lt1_param2 = 0,
                lt2_type = 6, lt2_param1 = 12, lt2_param2 = 1,
                lt3_type = 6, lt3_param1 = 12, lt3_param2 = 2 }
        elseif idn == 54013 then
            return { id = 4733, loot_group_id = 54013, rewards = {
                { type = 2, num = 100, id = 0 },
                { type = 6, num = 72, id = 1 },
            } }
        elseif idn == 54023 then
            return { id = 4734, loot_group_id = 54023, rewards = {
                { type = 2, num = 100, id = 0 },
                { type = 6, num = 72, id = 2 },
            } }
        elseif idn == 56005 then
            return { id = 4804, loot_group_id = 56005, rewards = {
                { type = 2, num = 60, id = 0 },
                { type = 5, num = 1, id = 86 },
                { type = 6, num = 7, id = 1 },
            } }
        elseif idn == 56015 then
            return { id = 4831, loot_group_id = 56015, rewards = {
                { type = 2, num = 60, id = 0 },
                { type = 6, num = 40, id = 1 },
            } }
        end
        return nil
    end,
}

_G.PrestigeConfig = {
    get = function(self, id)
        local idn = tonumber(id) or 0
        if idn >= 1 and idn <= 6 then
            return { id = idn, lv1 = 0, lv2 = 3200, lv3 = 12000, lv4 = 100000, lv5 = 800000, lv6 = 5000000 }
        end
        return nil
    end,
}

--------------------------------------------------------------------------------
-- 模块与测试辅助
--------------------------------------------------------------------------------
local C = require "logic.const"
local Store = require "data.store"
local pbwrap = require "logic.pbwrap"
local Logic = require "logic.init"
local battle = require "logic.battle"
local arena = require "logic.arena"
local P = C.prop

local THING, BATTLE, MAP = C.cmd.THING, C.cmd.BATTLE, C.cmd.MAP
local ThingPB, BattlePB, MapPB = C.pb.Thing, C.pb.Battle, C.pb.Map
local OK = C.pb.Err.eErrOK

-- 把 arena 路由补登到当前 router（Lead 正式集成时会由 init.lua modules 自动合并）
Logic.resolveRouter()
Logic.install()
for _, r in ipairs(arena.ROUTES) do
    Logic.router.on(r[1], r[2], r[3])
end

local function newStore(opts)
    opts = opts or {}
    local s = Store.newGame()
    s.user.worldTime = 100
    s.user.uid = 0
    s.user.silver = opts.silver ~= nil and opts.silver or 1000
    s.user.props = s.user.props or {}
    s.user.props[P.USER_PROP_SILVER] = s.user.silver
    s.user.props[P.USER_PROP_TIME] = 100
    s.datas = s.datas or {}
    s.datas[31] = 999
    s.datas[104] = 0
    s.role.uid = 2
    s.role.created = true
    s.actors = {}
    if opts.noLineup ~= true then
        s.actors[2] = {
            uid = 2, kind = "role", name = "测试主角", cfgId = 1,
            props = {
                [P.CREATURE_PROP_LVL] = opts.actorLvl or 30,
                [P.ACTOR_PROP_EXP] = 0,
            },
        }
    end
    s.arena = opts.arena
    return s
end

-- 走 Logic.handleFrame（wire 级）：返回 frames 与解码助手
local function send(s, cmd, sub, raw, dirty)
    local opts = { store = s, store_dirty = dirty or function() end }
    return Logic.handleFrame("game", cmd, sub, raw, opts)
end

local function encodeReq(mod, cls, fill)
    local m = pbwrap.new(mod, cls)
    if fill then fill(m) end
    return pbwrap.encode(m)
end

local function findFrame(frames, cmd, sub)
    for _, f in ipairs(frames) do
        if f.cmdID == cmd and f.subID == sub then return f end
    end
    return nil
end

local function countFrames(frames, cmd, sub)
    local n = 0
    for _, f in ipairs(frames) do
        if f.cmdID == cmd and (sub == nil or f.subID == sub) then n = n + 1 end
    end
    return n
end

local function decode(frames, cmd, sub, mod, cls)
    local f = findFrame(frames, cmd, sub)
    if not f then return nil end
    return pbwrap.decode(mod, cls, f.data)
end

local function enterArena(s, cityID)
    local raw = encodeReq("MapMsg_pb", "EnterArenaCS", function(m) m.cityID = cityID end)
    local frames = send(s, MAP, MapPB.eEnterArenaCSC, raw)
    return decode(frames, MAP, MapPB.eEnterArenaCSC, "MapMsg_pb", "EnterArenaSC"), frames
end

local function joinArena(s, cityID, prestige, level0, dirty)
    local raw = encodeReq("MapMsg_pb", "JoinArenaCS", function(m)
        m.cityID = cityID; m.prestige = prestige; m.level = level0
    end)
    local frames = send(s, MAP, MapPB.eJoinArenaCSC, raw, dirty)
    return decode(frames, MAP, MapPB.eJoinArenaCSC, "MapMsg_pb", "JoinArenaSC"), frames
end

local function sendPrepare(s, creatures)
    local raw = encodeReq("BattleMsg_pb", "BattlePrepareCS", function(m)
        for _, uid in ipairs(creatures or { 2 }) do m.creatures:append(uid) end
    end)
    return send(s, BATTLE, BattlePB.eBattlePrepareCS, raw)
end

local function heartbeat(s)
    return send(s, C.cmd.GAME, C.pb.Game.eHeartBeat, "")
end

local function findSeed(store, wantWin, sess, bcfg)
    for seed = 1, 800 do
        arena.setSeed(store, seed)
        if arena.rollWin(store, sess, bcfg) == wantWin then return seed end
    end
    return 1
end

local function joinFramesOf(frames)
    -- 参战成功批次里：JoinArenaSC + 银币刷属性 + 怪物 + Init + Prepare
    local init = decode(frames, BATTLE, BattlePB.eBattleInitSC, "BattleMsg_pb", "BattleInitSC")
    local pre = decode(frames, BATTLE, BattlePB.eBattlePrepareSC, "BattleMsg_pb", "BattlePrepareSC")
    local brush = decode(frames, THING, ThingPB.eBrushPropSC, "ThingMsg_pb", "ThingBrushPropMsgSC")
    return init, pre, brush
end

--------------------------------------------------------------------------------
env.section("A. 路由导出 / 枚举")
--------------------------------------------------------------------------------
do
    eq(#arena.ROUTES, 2, "arena.ROUTES 2 条")
    eq(arena.ROUTES[1][1], MAP, "开窗路由 cmd=MAP(3003)")
    eq(arena.ROUTES[1][2], MapPB.eEnterArenaCSC, "开窗路由 sub=eEnterArenaCSC(1004)")
    eq(arena.ROUTES[2][2], MapPB.eJoinArenaCSC, "参战路由 sub=eJoinArenaCSC(1005)")
    eq(MapPB.eEnterArenaCSC, 1004, "eEnterArenaCSC=1004")
    eq(MapPB.eJoinArenaCSC, 1005, "eJoinArenaCSC=1005")
    eq(C.cmd.MAP, 3003, "eMapMsg=3003")
    ok(type(battle.__arenaWrapped) == "boolean", "battle.tick 已被 arena 包装（幂等标记）")
end

--------------------------------------------------------------------------------
env.section("B. 开窗 EnterArenaCS → EnterArenaSC")
--------------------------------------------------------------------------------
do
    local s = newStore()
    local sc = enterArena(s, 307)
    ok(sc ~= nil, "有配置城市 307 回 EnterArenaSC")
    eq(sc.cityID, 307, "cityID 原样回显")
    eq(sc.open, 1, "open=1")
    eq(sc.over, 0, "over=0")
    eq(sc.battle, 0, "battle=今日已战次数 0")
    eq(sc.prestige, 0, "prestige=赛季积分 0")
    eq(sc.level, 0, "level=已通关等级 0")
    eq(sc.lastPrestige, 0, "lastPrestige=0")
    eq(s.arena.seasonKey, "1:1", "赛季 key 记录 arenaID:startMonth")
    eq(s.arena.lastCityID, 307, "记录 lastCityID")

    -- 无 arena 配置的城市
    local s2 = newStore()
    local sc2 = enterArena(s2, 100)
    eq(sc2.open, 0, "城市 100 无 arena 配置 → open=0")
    eq(sc2.over, 1, "城市 100 → over=1")
    eq(sc2.cityID, 100, "cityID 回显 100")

    -- 赛季 startMonth 未到
    local sc3 = enterArena(newStore(), 552)
    eq(sc3.open, 0, "城市 552 赛季 500 月才开（当前 100 月）→ open=0")
    eq(sc3.over, 1, "未开赛季 over=1")

    -- 城市不存在
    local sc4 = enterArena(newStore(), 999)
    eq(sc4.open, 0, "城市 999 不存在 → open=0")
    eq(sc4.over, 1, "不存在城市 over=1")
    eq(sc4.cityID, 999, "cityID 回显 999")
end

--------------------------------------------------------------------------------
env.section("C. 参战成功：扣费 / 次数 / 战斗起始帧 / 持久化")
--------------------------------------------------------------------------------
do
    local s = newStore({ silver = 1000, actorLvl = 60 })
    local dirtyCount = 0
    local sc, frames = joinArena(s, 307, -1, 0, function() dirtyCount = dirtyCount + 1 end)
    ok(sc ~= nil, "回 JoinArenaSC")
    eq(sc.errCode, OK, "errCode=eErrOK(1)")
    eq(sc.cityID, 307, "cityID=307")

    -- 战斗角色回归（真机 P0）：每回合必须先推 CreatePlayerMsgSC，否则第二回合起
    -- Battle:destroy 已把我方从 thingTable_ 清掉，BattlePrepareSC 取不到生物 ⇒ 卡死。
    local player = decode(frames, THING, ThingPB.eCreatePlayerSC, "ThingMsg_pb", "CreatePlayerMsgSC")
    ok(player ~= nil, "推 CreatePlayerMsgSC（我方战斗实体）")
    if player then
        eq(player.uid, 2, "CreatePlayerMsgSC.uid=我方角色 2")
        ok(#player.creaturePublicProps > 10, "creaturePublicProps 稠密数组")
        ok(#player.actorPublicProps > 10, "actorPublicProps 稠密数组")
        ok(#player.battlePublicProps > 10, "battlePublicProps 含战场站位")
    end

    -- 银币
    eq(s.user.props[P.USER_PROP_SILVER], 950, "银币 1000-50=950（user.props）")
    eq(s.user.silver, 950, "银币镜像 user.silver=950")
    local init, pre, brush = joinFramesOf(frames)
    ok(brush ~= nil, "推银币 ThingBrushPropMsgSC")
    if brush then
        eq(brush.uid, s.user.uid, "刷属性 uid=user.uid")
        eq(brush.propID, P.USER_PROP_SILVER, "刷属性 propID=USER_PROP_SILVER")
        eq(brush.valueType, 0, "valueType=0")
        eq(brush.intValue, 950, "intValue=950")
    end

    -- 次数 / 存档
    eq(s.arena.daily.count, 1, "每日次数 +1")
    eq(s.arena.stats.runs, 1, "stats.runs=1")
    eq(s.arena.lastLevel, 1, "lastLevel=1（1 基）")
    eq(s.arena.lastPrestigeId, -1, "lastPrestigeId=-1")
    ok(type(s.arena.active) == "table", "arena.active 建立")
    eq(s.arena.active.levelIndex, 1, "active.levelIndex=1")
    eq(s.arena.active.totalRounds, 3, "active.totalRounds=3")
    eq(s.arena.active.prestige, -1, "active.prestige=-1")
    eq(s.arena.active.battles[1].triggerId, 2000201, "active 保存配置快照 triggerId")
    ok(dirtyCount >= 1, "store_dirty 被调用")

    -- 战斗帧
    ok(init ~= nil, "推 BattleInitSC")
    if init then
        eq(init.levelid, 202011, "BattleInitSC.levelid=202011（trigger.param1）")
        eq(init.triggerId, 2000201, "BattleInitSC.triggerId=2000201")
    end
    ok(pre ~= nil, "推 BattlePrepareSC")
    if pre then
        eq(#pre.creatures, 1, "BattlePrepareSC.creatures 1 个")
        eq(pre.creatures[1], 2, "creatures[1]=我方角色 uid 2")
        eq(pre.finished, 1, "finished=1")
    end
    eq(countFrames(frames, THING, ThingPB.eCreateMonsterSC), 3, "CreateMonsterMsgSC ×3（离线敌方替身）")
    local mon = decode(frames, THING, ThingPB.eCreateMonsterSC, "ThingMsg_pb", "CreateMonsterMsgSC")
    ok(mon ~= nil and mon.uid >= battle.MON_UID_BASE, "怪物 uid 在保留段")
    ok(#mon.creaturePublicProps > 10, "怪物 creaturePublicProps 稠密数组")
    ok(s.battle ~= nil and s.battle.kind == "arena", "store.battle.kind=arena")
    eq(s.battle.round, 1, "store.battle.round=1")
    eq(s.battle.levelId, 202011, "store.battle.levelId=202011")
    eq(s.battle.triggerId, 2000201, "store.battle.triggerId=2000201")

    -- 持久化往返（JSON 编码/解码 + 数字键还原）
    local copy = Store.decode(Store.encode(s))
    Store.restoreNumericKeys(copy)
    eq(copy.arena.daily.count, 1, "存档往返：arena.daily.count=1")
    eq(copy.arena.active.levelIndex, 1, "存档往返：active.levelIndex=1")
    eq(copy.arena.active.battles[1].triggerId, 2000201, "存档往返：battles 快照保留")
    eq(copy.battle.kind, "arena", "存档往返：battle.kind=arena")
end

--------------------------------------------------------------------------------
env.section("D. 三回合连战：BattlePrepareCS → 心跳结算 → 下一回合 → 最终 ResultSC")
--------------------------------------------------------------------------------
do
    local s = newStore({ silver = 1000, actorLvl = 60 })
    local sc, frames = joinArena(s, 307, -1, 0)
    eq(sc.errCode, OK, "参战成功")

    -- 回合 1：布阵完成 → BattleStartSC
    local pf = sendPrepare(s, { 2 })
    local start = decode(pf, BATTLE, BattlePB.eBattleStartSC, "BattleMsg_pb", "BattleStartSC")
    ok(start ~= nil, "BattlePrepareCS → BattleStartSC")
    if start then
        eq(start.levelid, 202011, "BattleStartSC.levelid=202011")
        eq(#start.allys, 1, "allys 1 人")
        eq(start.allys[1], 2, "allys[1]=2")
        eq(#start.enemys, 3, "enemys 3 个（离线替身）")
    end
    ok(s.battle.endPending == true, "battle.prepareReq 已挂起结算")

    -- 心跳结算回合 1（强制胜利种子）
    local seedWin = findSeed(s, true, s.battle, s.arena.active.battles[1])
    arena.setSeed(s, seedWin)
    local hf = heartbeat(s)
    local e1 = decode(hf, BATTLE, BattlePB.eBattleEndSC, "BattleMsg_pb", "BattleEndSC")
    ok(e1 ~= nil, "回合 1 心跳推 BattleEndSC")
    if e1 then eq(e1.isEnd, 0, "回合 1 isEnd=0（弹 ArenaNextWaitWnd）") end
    local init2 = decode(hf, BATTLE, BattlePB.eBattleInitSC, "BattleMsg_pb", "BattleInitSC")
    ok(init2 ~= nil, "同批推下一回合 BattleInitSC")
    if init2 then eq(init2.triggerId, 2000202, "第 2 回合 triggerId=2000202") end
    ok(findFrame(hf, THING, ThingPB.eCreatePlayerSC) ~= nil, "第 2 回合同批重建我方 Player（防重复战斗卡死）")
    eq(s.battle.round, 2, "store.battle.round=2")
    eq(s.arena.active.round, 2, "arena.active.round=2")
    eq(s.arena.points, 1, "赢 1 回合积分 +1")
    eq(s.datas[104], 1, "DataPart[104] 竞技场胜场=1")
    eq(s.user.props[P.USER_PROP_SILVER], 950 + 40, "回合 1 银币奖励 +40 = 990")
    eq(s.task and s.task.prestige and s.task.prestige[1], 804, "声望1 = 种子800 + 4")
    eq(s.task.prestige[6], 804, "声望6 = 种子800 + 4（prestige=-1 给 1..6 各一份）")
    ok(findFrame(hf, THING, ThingPB.ePrestigeRefreshSC) ~= nil, "推 PrestigeRefreshSC")
    ok(findFrame(hf, THING, ThingPB.eDataRefreshSC) ~= nil, "推 DataRefreshSC")
    ok(findFrame(hf, THING, ThingPB.eBrushPropSC) ~= nil, "推银币刷属性帧")
    local ach = s.achievement
    ok(type(ach) == "table" and type(ach.counters) == "table" and (ach.counters.t10031 or 0) == 1,
        "成就埋点 t10031 计数=1")

    -- 回合 2
    sendPrepare(s, { 2 })
    local seedWin2 = findSeed(s, true, s.battle, s.arena.active.battles[2])
    arena.setSeed(s, seedWin2)
    local hf2 = heartbeat(s)
    local e2 = decode(hf2, BATTLE, BattlePB.eBattleEndSC, "BattleMsg_pb", "BattleEndSC")
    eq(e2 and e2.isEnd, 0, "回合 2 isEnd=0")
    local init3 = decode(hf2, BATTLE, BattlePB.eBattleInitSC, "BattleMsg_pb", "BattleInitSC")
    eq(init3 and init3.triggerId, 2000203, "第 3 回合 triggerId=2000203")
    ok(findFrame(hf2, THING, ThingPB.eCreatePlayerSC) ~= nil, "第 3 回合同批重建我方 Player")
    eq(s.battle.round, 3, "store.battle.round=3")

    -- 回合 3（最终）
    sendPrepare(s, { 2 })
    local seedWin3 = findSeed(s, true, s.battle, s.arena.active.battles[3])
    arena.setSeed(s, seedWin3)
    local hf3 = heartbeat(s)
    local e3 = decode(hf3, BATTLE, BattlePB.eBattleEndSC, "BattleMsg_pb", "BattleEndSC")
    eq(e3 and e3.isEnd, 1, "最终回合 isEnd=1")
    local res = decode(hf3, BATTLE, BattlePB.eBattleResultSC, "BattleMsg_pb", "BattleResultSC")
    ok(res ~= nil, "最终回合推 BattleResultSC")
    if res then
        eq(res.win, 0, "win=TEAM.ALLY(0) 胜利")
        eq(res.triggerId, 2000203, "triggerId=最后一回合")
        eq(res.battleIndex, 2, "battleIndex=2（3 连胜）")
        local silverSum, prestigeEntries = 0, 0
        for _, rw in ipairs(res.rewards) do
            if rw.type == 2 then silverSum = silverSum + rw.reward1 end
            if rw.type == 6 then prestigeEntries = prestigeEntries + 1 end
        end
        eq(silverSum, 120, "ResultSC 银币合计 40×3=120")
        eq(prestigeEntries, 6, "ResultSC 声望条目 6 条（id 1..6 合并）")
        eq(#res.mvps, 1, "mvps 1 个")
        eq(res.mvps[1].actorUId, 2, "mvps[1].actorUId=2")
    end
    eq(s.user.props[P.USER_PROP_SILVER], 950 + 120, "三轮后银币 1070")
    eq(s.task.prestige[1], 800 + 12, "声望1 累计 +12 = 812")
    eq(s.datas[104], 3, "竞技场胜场=3")
    eq(s.arena.points, 3, "积分=3")
    eq(s.arena.level, 1, "通关 1 级 → arena.level=1")
    eq(s.arena.stats.wins, 3, "stats.wins=3")
    eq(s.arena.lastPrestige, 3, "lastPrestige 更新为当前积分")
    eq(s.arena.active, nil, "结算后 active 清空")
    eq(s.battle, nil, "结算后 store.battle 清空")
    eq(s.lastBattleTrigger, 2000203, "lastBattleTrigger 记录")

    -- 结束后再心跳：不再出帧
    local hf4 = heartbeat(s)
    eq(#hf4, 0, "结束后心跳无帧（幂等）")

    -- 再次开窗：prestige/level 回显新值
    local scAfter = enterArena(s, 307)
    eq(scAfter.prestige, 3, "EnterArenaSC.prestige=积分 3")
    eq(scAfter.level, 1, "EnterArenaSC.level=1")
    eq(scAfter.battle, 1, "EnterArenaSC.battle=今日已战 1")
end

--------------------------------------------------------------------------------
env.section("D2. 失败回合：立即收尾（isEnd=1，无奖励，lose 计数）")
--------------------------------------------------------------------------------
do
    local s = newStore({ silver = 1000, actorLvl = 1 })
    local sc = joinArena(s, 307, -1, 0)
    eq(sc.errCode, OK, "参战成功（低等级角色）")
    sendPrepare(s, { 2 })
    local seedLose = findSeed(s, false, s.battle, s.arena.active.battles[1])
    arena.setSeed(s, seedLose)
    local hf = heartbeat(s)
    local e = decode(hf, BATTLE, BattlePB.eBattleEndSC, "BattleMsg_pb", "BattleEndSC")
    eq(e and e.isEnd, 1, "失败回合 isEnd=1（不弹等待窗）")
    local res = decode(hf, BATTLE, BattlePB.eBattleResultSC, "BattleMsg_pb", "BattleResultSC")
    eq(res and res.win, 1, "win=TEAM.ENEMY(1)")
    eq(res and #res.rewards, 0, "失败无奖励")
    eq(s.user.props[P.USER_PROP_SILVER], 950, "失败只扣报名费 50，无奖励")
    eq(s.arena.points, 0, "失败积分不变")
    eq(s.arena.active, nil, "失败后 active 清空")
    eq(s.battle, nil, "失败后 store.battle 清空")
    eq(s.arena.stats.loses, 1, "stats.loses=1")
    eq(s.datas[104], 0, "竞技场胜场不变")
end

--------------------------------------------------------------------------------
env.section("D3. 银币恰好花光：结算发奖不被 ensureUser 的 50000 兜底污染")
--------------------------------------------------------------------------------
do
    local s = newStore({ silver = 50, actorLvl = 60 })
    local sc = joinArena(s, 307, -1, 0)
    eq(sc and sc.errCode, OK, "50 银币刚好够报名")
    eq(s.user.props[P.USER_PROP_SILVER], 0, "报名后银币=0")
    eq(s.user.silver, 0, "user.silver=0")
    sendPrepare(s, { 2 })
    local seed = findSeed(s, true, s.battle, s.arena.active.battles[1])
    arena.setSeed(s, seed)
    local hf = heartbeat(s)
    ok(decode(hf, BATTLE, BattlePB.eBattleEndSC, "BattleMsg_pb", "BattleEndSC") ~= nil, "回合结算帧存在")
    eq(s.user.props[P.USER_PROP_SILVER], 40, "0 + 回合奖励 40 = 40（不是 50040）")
    eq(s.user.silver, 40, "user.silver 同步 40")
end

--------------------------------------------------------------------------------
env.section("E. 错误分支：不扣次数不扣钱、不发战斗帧")
--------------------------------------------------------------------------------
local function expectReject(label, s, cityID, prestige, level0, wantErr, wantSilver)
    local beforeDaily = (s.arena and s.arena.daily and s.arena.daily.count) or 0
    local sc, frames = joinArena(s, cityID, prestige, level0)
    eq(sc and sc.errCode, wantErr, label .. " errCode=" .. tostring(wantErr))
    eq(s.user.props[P.USER_PROP_SILVER], wantSilver, label .. " 银币不变")
    eq(s.arena and s.arena.daily and s.arena.daily.count or 0, beforeDaily, label .. " 每日次数不变")
    ok(s.arena == nil or s.arena.active == nil, label .. " 无 active")
    ok(s.battle == nil, label .. " 无 store.battle")
    eq(findFrame(frames, BATTLE, BattlePB.eBattleInitSC), nil, label .. " 不发 BattleInitSC")
    eq(countFrames(frames, THING), 0, label .. " 不发道具/刷属性帧")
end

do
    -- 银币不足（eErrNotEnoughSilver=21）
    local s = newStore({ silver = 10 })
    expectReject("银币不足", s, 307, -1, 0, C.pb.Err.eErrNotEnoughSilver, 10)

    -- 银币为 0：不能被 thing.ensureUser 的「起步资金 50000」兜底骗过
    local s0 = newStore({ silver = 0 })
    expectReject("银币为0", s0, 307, -1, 0, C.pb.Err.eErrNotEnoughSilver, 0)

    -- 每日次数用尽（eIneligible=13）
    local s2 = newStore({ silver = 1000 })
    s2.arena = { daily = { day = 100, count = arena.DAILY_LIMIT } }
    expectReject("每日次数用尽", s2, 307, -1, 0, C.pb.Err.eIneligible, 1000)

    -- 非法等级（level 0 基 9 → 第 10 级不存在）
    local s3 = newStore({ silver = 1000 })
    expectReject("非法等级", s3, 307, -1, 9, C.pb.Err.eErrNullObject, 1000)

    -- 非法城市（无配置）
    local s4 = newStore({ silver = 1000 })
    expectReject("非法城市", s4, 999, -1, 0, C.pb.Err.eErrNullObject, 1000)

    -- 赛季未开城市
    local s4b = newStore({ silver = 1000 })
    expectReject("赛季未开", s4b, 552, -1, 0, C.pb.Err.eErrNullObject, 1000)

    -- 体力 0（DATA_DAILY_LEFT_MONTH_U_D=31）
    local s5 = newStore({ silver = 1000 })
    s5.datas[31] = 0
    expectReject("体力不足", s5, 307, -1, 0, C.pb.Err.eIneligible, 1000)

    -- 无阵容
    local s6 = newStore({ silver = 1000, noLineup = true })
    expectReject("无阵容", s6, 307, -1, 0, C.pb.Err.eIneligible, 1000)

    -- 声望门槛不足：level 2（0 基 1）选 prestige=1，要求 prestigeLvl=2；默认种子值 800 → 1 级
    local s7 = newStore({ silver = 1000 })
    expectReject("声望门槛不足", s7, 307, 1, 1, C.pb.Err.eErrPrestigeLevelInsufficient, 1000)

    -- 非法声望 id（level 2 选 prestige=99）
    local s8 = newStore({ silver = 1000 })
    expectReject("非法声望id", s8, 307, 99, 1, C.pb.Err.eInvalidNum, 1000)

    -- level 1 无 prestiges 字段，却传 prestige=1 → 非法
    local s9 = newStore({ silver = 1000 })
    expectReject("不要求声望的等级传了声望", s9, 307, 1, 0, C.pb.Err.eInvalidNum, 1000)
end

--------------------------------------------------------------------------------
env.section("E2. 声望门槛满足 / 选中声望对应 loot 行")
--------------------------------------------------------------------------------
do
    local s = newStore({ silver = 1000, actorLvl = 60 })
    s.task = { prestige = { [1] = 3200 } }   -- 声望1 达到 lv2
    eq(arena.prestigeLevel(s, 1), 2, "声望1 3200 → 2 级")
    local sc, frames = joinArena(s, 307, 1, 1)   -- level 2（0 基 1），prestige=1
    eq(sc and sc.errCode, OK, "声望门槛满足 → 参战成功")
    eq(s.user.props[P.USER_PROP_SILVER], 900, "level2 报名费 100 → 900")
    eq(s.arena.active.prestige, 1, "active.prestige=1")
    eq(s.arena.active.totalRounds, 3, "level2 共 3 回合")
    eq(arena.pickLootId(s.arena.active.battles[1], 1), 54013, "选中声望1 → loot 54013")
    eq(arena.pickLootId(s.arena.active.battles[1], -1), 54003, "prestige=-1 → loot 54003")

    -- 打完一回合：54013 给银币 100 + 声望1 72
    sendPrepare(s, { 2 })
    local seed = findSeed(s, true, s.battle, s.arena.active.battles[1])
    arena.setSeed(s, seed)
    local hf = heartbeat(s)
    ok(decode(hf, BATTLE, BattlePB.eBattleEndSC, "BattleMsg_pb", "BattleEndSC") ~= nil, "回合结算帧存在")
    eq(s.user.props[P.USER_PROP_SILVER], 1000, "900 + 100 = 1000")
    eq(s.task.prestige[1], 3200 + 72, "声望1 3200 + 72 = 3272")
end

--------------------------------------------------------------------------------
env.section("E3. level 3（1 回合）资源奖励 type=5")
--------------------------------------------------------------------------------
do
    local s = newStore({ silver = 1000, actorLvl = 60 })
    s.task = { prestige = { [1] = 12000 } }
    local sc = joinArena(s, 307, 1, 2)   -- level 3（0 基 2），prestige=1，报名费 200
    eq(sc and sc.errCode, OK, "level3 参战成功")
    eq(s.arena.active.totalRounds, 1, "level3 只有 1 回合")
    eq(s.user.props[P.USER_PROP_SILVER], 800, "level3 报名费 200 → 800")
    sendPrepare(s, { 2 })
    local seed = findSeed(s, true, s.battle, s.arena.active.battles[1])
    arena.setSeed(s, seed)
    local hf = heartbeat(s)
    local res = decode(hf, BATTLE, BattlePB.eBattleResultSC, "BattleMsg_pb", "BattleResultSC")
    eq(res and res.win, 0, "level3 胜利")
    eq(s.user.props[P.USER_PROP_SILVER], 860, "800 + 60 = 860（loot 56015）")
    eq(s.task.prestige[1], 12000 + 40, "声望1 12000 + 40 = 12040")
    eq(s.arena.level, 3, "通关 3 级 → arena.level=3")
    eq(s.arena.active, nil, "1 回合后立即收尾")
end

--------------------------------------------------------------------------------
env.section("F. 幂等 / 防重放 / 进行中参数冲突")
--------------------------------------------------------------------------------
do
    local s = newStore({ silver = 1000, actorLvl = 60 })
    local sc1, f1 = joinArena(s, 307, -1, 0)
    eq(sc1.errCode, OK, "首次参战成功")
    eq(s.user.props[P.USER_PROP_SILVER], 950, "首次扣 50")
    eq(s.arena.daily.count, 1, "首次次数 1")

    -- 同请求重放：不重复扣费/扣次数，重发当前回合起始帧
    local sc2, f2 = joinArena(s, 307, -1, 0)
    eq(sc2.errCode, OK, "重放回 OK")
    eq(s.user.props[P.USER_PROP_SILVER], 950, "重放不重复扣费")
    eq(s.arena.daily.count, 1, "重放不重复扣次数")
    ok(findFrame(f2, BATTLE, BattlePB.eBattleInitSC) ~= nil, "重放补发 BattleInitSC")
    ok(findFrame(f2, BATTLE, BattlePB.eBattlePrepareSC) ~= nil, "重放补发 BattlePrepareSC")
    eq(countFrames(f2, THING, ThingPB.eCreateMonsterSC), 3, "重放补发怪物帧")

    -- 进行中换参数：拒绝（eOperationWrong=12）
    local sc3, f3 = joinArena(s, 307, -1, 1)
    eq(sc3.errCode, C.pb.Err.eOperationWrong, "进行中换等级 → eOperationWrong")
    eq(s.user.props[P.USER_PROP_SILVER], 950, "冲突请求不扣费")
    eq(s.arena.daily.count, 1, "冲突请求不扣次数")
    eq(findFrame(f3, BATTLE, BattlePB.eBattleInitSC), nil, "冲突请求不发战斗帧")

    -- 进入战斗（endPending=true）后再重放：只回 OK，不重发战斗帧
    sendPrepare(s, { 2 })
    ok(s.battle.endPending == true, "已挂起结算")
    local sc4, f4 = joinArena(s, 307, -1, 0)
    eq(sc4.errCode, OK, "endPending 期间重放仍回 OK")
    eq(findFrame(f4, BATTLE, BattlePB.eBattleInitSC), nil, "endPending 期间不重发 Init")
    eq(s.user.props[P.USER_PROP_SILVER], 950, "endPending 重放不扣费")
end

--------------------------------------------------------------------------------
env.section("G. 赛季切换归档 / 跨月重置每日次数")
--------------------------------------------------------------------------------
do
    local s = newStore()
    s.arena = {
        seasonKey = "9:9", seasonId = 9, seasonStart = 9,
        points = 50, level = 2, lastPrestige = 0,
        daily = { day = 100, count = 3 },
    }
    local sc = enterArena(s, 307)
    eq(sc.open, 1, "新赛季开窗成功")
    eq(sc.lastPrestige, 50, "旧赛季积分归档到 lastPrestige=50")
    eq(sc.prestige, 0, "新赛季 points 归零")
    eq(sc.level, 0, "新赛季 level 归零")
    eq(sc.battle, 3, "同一天开窗 daily 仍保留（100 月 count=3）")
    eq(s.arena.seasonKey, "1:1", "seasonKey 切到 1:1")

    -- 跨月：worldTime 100 → 101，每日次数重置
    s.arena.daily = { day = 100, count = arena.DAILY_LIMIT }
    s.user.worldTime = 101
    local sc2, frames = joinArena(s, 307, -1, 0)
    eq(sc2.errCode, OK, "跨月后每日次数重置 → 可参战")
    eq(s.arena.daily.day, 101, "daily.day 更新为 101")
    eq(s.arena.daily.count, 1, "重置后本次计 1")
end

--------------------------------------------------------------------------------
env.section("H. 随机种子可注入 + 等级影响胜率")
--------------------------------------------------------------------------------
do
    local s = newStore({ actorLvl = 60 })
    local sess = { participants = { 2 } }
    local bcfg = ARENA_CFG.levels[1].battles[1]   -- 敌方 lvl 20..24
    arena.setSeed(s, 12345)
    local r1 = arena.rollWin(s, sess, bcfg)
    arena.setSeed(s, 12345)
    local r2 = arena.rollWin(s, sess, bcfg)
    eq(r1, r2, "同种子 → 同结果")

    -- 高等级角色（60 vs 20..24）胜率夹在 0.95：800 个种子里绝大多数赢
    local winHi = 0
    for seed = 1, 800 do
        arena.setSeed(s, seed)
        if arena.rollWin(s, sess, bcfg) then winHi = winHi + 1 end
    end
    ok(winHi > 700, "高等级角色胜率 > 87.5%（实测 " .. winHi .. "/800）")

    -- 低等级角色（1 vs 60..64）胜率夹在 0.10：绝大多数输
    local s2 = newStore({ actorLvl = 1 })
    local sess2 = { participants = { 2 } }
    local bcfg3 = ARENA_CFG.levels[3].battles[1]
    local winLo = 0
    for seed = 1, 800 do
        arena.setSeed(s2, seed)
        if arena.rollWin(s2, sess2, bcfg3) then winLo = winLo + 1 end
    end
    ok(winLo < 200, "低等级角色胜率 < 25%（实测 " .. winLo .. "/800）")

    -- 敌方替身挑选：只选 model 与职业匹配、hp=0、mainwall=0 的行
    local s3 = newStore()
    arena.setSeed(s3, 7)
    local sc, frames = joinArena(s3, 307, -1, 0)
    eq(sc.errCode, OK, "参战成功")
    local seen = {}
    for _, f in ipairs(frames) do
        if f.cmdID == THING and f.subID == ThingPB.eCreateMonsterSC then
            local m = pbwrap.decode("ThingMsg_pb", "CreateMonsterMsgSC", f.data)
            seen[m.uid] = true
        end
    end
    eq(s3.battle.monsterIds and #s3.battle.monsterIds, 3, "敌方替身 3 个")
    for _, mid in ipairs(s3.battle.monsterIds) do
        ok(mid ~= 106 and mid ~= 107, "排除职业模型不匹配/城墙类怪物 id=" .. tostring(mid))
        ok(mid >= 101 and mid <= 105, "候选来自 lvl 区间且配置合法 id=" .. tostring(mid))
    end
end

--------------------------------------------------------------------------------
env.section("I. 请求解码兜底（CLASS_OVERRIDE 已登记；仍验证 ctx.raw 自解码路径）")
--------------------------------------------------------------------------------
do
    -- Lead 集成后 init.lua 已登记这两条枚举的类名映射
    eq(Logic.requestClassName(MAP, MapPB.eEnterArenaCSC), "EnterArenaCS",
        "CLASS_OVERRIDE 登记后开窗请求类为 EnterArenaCS")
    eq(Logic.requestClassName(MAP, MapPB.eJoinArenaCSC), "JoinArenaCS",
        "CLASS_OVERRIDE 登记后参战请求类为 JoinArenaCS")
    -- 临时屏蔽类名反查，模拟未登记环境：即使 parseRequest 返回 nil，
    -- handler 仍应能从 ctx.raw 解码出 cityID（覆盖 文档/v6/arena.md §6.2 的兜底路径）
    local realRequestClassName = Logic.requestClassName
    Logic.requestClassName = function() return nil end
    local s = newStore({ silver = 1000 })
    local sc = enterArena(s, 307)
    eq(sc and sc.cityID, 307, "无类名反查时 EnterArenaSC.cityID=307（raw 兜底）")
    eq(sc and sc.open, 1, "raw 兜底开窗 open=1")
    local jsc = joinArena(s, 307, -1, 0)
    Logic.requestClassName = realRequestClassName
    eq(jsc and jsc.errCode, OK, "无类名反查时 JoinArenaCS 仍能解析并参战")
    eq(s.user.props[P.USER_PROP_SILVER], 950, "raw 兜底参战扣费正确")
end

os.exit(env.finish("logic-arena：城市竞技场（开窗 / 参战 / 三回合离线战斗 / 幂等 / 错误分支）"))
