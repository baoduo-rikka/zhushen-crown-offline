--------------------------------------------------------------------------------
-- logic-battle.lua —— 战斗通道验收测试（离线 v1：自动结算）
--
-- 覆盖：
--   A. 常量：eBattleMsg=3002、各子号、BATTLE_PROP/CREATURE_PROP 编号
--   B. clickMapReq 命中"战斗点" → 服务端连续下发
--      CreateMonsterMsgSC × N + ThingBrushPropsMsgSC + BattleInitSC + BattlePrepareSC
--   C. 客户端回 BattlePrepareCS → BattleStartSC + BattleEndSC + BattleResultSC
--   D. 字段语义：locs 为空（客户端 needPut=false）、win=TEAM.ALLY、uid 数组
--
-- 跑法：powershell -NoProfile -File 测试/logic-run.ps1 battle
--------------------------------------------------------------------------------

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local pbwrap = require "logic.pbwrap"
local Logic  = require "logic.init"
local Store  = require "data.store"
local C      = require "logic.const"

Logic.install()

local store = Store.new and Store.new() or Store.current()

local dirtyCount = 0
local function opts()
    return { store = store, store_dirty = function() dirtyCount = dirtyCount + 1 end }
end

-- 响应消息名反查：只覆盖战斗用例需要的那几个
local MODS = {
    [C.cmd.THING] = { mod = "ThingMsg_pb", rev = {
        [C.pb.Thing.eCreateMonsterSC] = "CreateMonsterMsgSC",
        [C.pb.Thing.eCreatePlayerSC]  = "CreatePlayerMsgSC",
        [C.pb.Thing.eBrushPropsSC]    = "ThingBrushPropsMsgSC",
        [C.pb.Thing.eCreateGoods]           = "CreateGoodsSC",
        [C.pb.Thing.ePackageAddItemSC]      = "PackageAddItemSC",
        [C.pb.Thing.eActorLvlPropIncreasedSC] = "ActorLvlPropIncreasedSC",
    } },
    [C.cmd.MAP] = { mod = "MapMsg_pb", rev = {
        [C.pb.Map.eOpenCitySC] = "OpenCiytSC",
    } },
    [C.cmd.BATTLE] = { mod = "BattleMsg_pb", rev = {
        [C.pb.Battle.eBattleInitSC]    = "BattleInitSC",
        [C.pb.Battle.eBattlePrepareSC] = "BattlePrepareSC",
        [C.pb.Battle.eBattleStartSC]   = "BattleStartSC",
        [C.pb.Battle.eBattleEndSC]     = "BattleEndSC",
        [C.pb.Battle.eBattleResultSC]  = "BattleResultSC",
    } },
}

local function send(role, cmdID, subID, reqMsg)
    local raw = reqMsg and reqMsg:SerializePartialToString() or ""
    local frames = Logic.handleFrame(role, cmdID, subID, raw, opts())
    local out = {}
    for i, f in ipairs(frames or {}) do
        local item = { cmdID = f.cmdID, subID = f.subID }
        local info = MODS[f.cmdID]
        if info and info.rev[f.subID] then
            item.msgName = info.rev[f.subID]
            item.msg = pbwrap.decode(info.mod, item.msgName, f.data)
        end
        out[i] = item
    end
    return out
end

local function findFrame(frames, msgName)
    for _, f in ipairs(frames) do
        if f.msgName == msgName then return f end
    end
    return nil
end

--------------------------------------------------------------------------------
env.section("A. 战斗通道常量（贴源行号）")
--------------------------------------------------------------------------------
env.eq(C.cmd.BATTLE, 3002, "eBattleMsg = 3002（GlobalMsgDef_pb.dec:278）")
env.eq(C.cmd.MAP, 3003, "eMapMsg = 3003（GlobalMsgDef_pb.dec:313）")
env.eq(C.pb.Battle.eBattleStartSC, 1000, "eBattleStartSC")
env.eq(C.pb.Battle.eBattleEndSC, 1007, "eBattleEndSC")
env.eq(C.pb.Battle.eBattleResultSC, 1010, "eBattleResultSC")
env.eq(C.pb.Battle.eBattlePrepareCS, 1024, "eBattlePrepareCS")
env.eq(C.pb.Battle.eBattleInitSC, 1025, "eBattleInitSC")
env.eq(C.pb.Thing.eCreateMonsterSC, 1002, "eCreateMonsterSC")
env.eq(C.pb.Thing.eBrushPropsSC, 1067, "eBrushPropsSC")

env.eq(C.prop.CREATURE_PROP_MIN, 2, "CREATURE_PROP_MIN = 2")
env.eq(C.prop.CREATURE_PROP_HP, 3, "CREATURE_PROP_HP = 3")
env.eq(C.prop.BATTLE_PROP_MIN, 206, "BATTLE_PROP_MIN = 206")
env.eq(C.prop.BATTLE_PROP_TILEX, 207, "BATTLE_PROP_TILEX = 207")
env.eq(C.prop.BATTLE_PROP_TEAM, 209, "BATTLE_PROP_TEAM = 209")
env.eq(C.prop.BATTLE_PROP_AP, 217, "BATTLE_PROP_AP = 217")

--------------------------------------------------------------------------------
env.section("B. 属性数组连续性（ipairs 截断陷阱）")
--------------------------------------------------------------------------------
local battle = require "logic.battle"
do
    local cp = battle._creatureProps({ id = 10100, lvl = 25, hp = 13, move = 0 }, 900001)
    env.ok(#cp >= 30, "生物属性数组长度 >= 30（HP..MHIT 连续填充），实际 " .. #cp)
    env.eq(cp[1], 13, "数组[1] -> CREATURE_PROP_HP = 13")
    env.eq(cp[2], 13, "数组[2] -> CREATURE_PROP_HP_MAX = 13")
    env.eq(cp[3], 25, "数组[3] -> CREATURE_PROP_LVL = 25")
    env.eq(cp[6], 10100, "数组[6] -> CREATURE_PROP_ID = 10100")

    local bp = battle._battleProps(7, 4, 1, 1)
    env.eq(#bp, C.prop.BATTLE_PROP_AP - C.prop.BATTLE_PROP_MIN, "战场属性数组长度 = AP-206")
    env.eq(bp[1], 7, "数组[1] -> BATTLE_PROP_TILEX = 7")
    env.eq(bp[2], 4, "数组[2] -> BATTLE_PROP_TILEY = 4")
    env.eq(bp[3], 1, "数组[3] -> BATTLE_PROP_TEAM = 1(ENEMY)")
    env.eq(bp[#bp], 10, "数组[末] -> BATTLE_PROP_AP = 10")
end

--------------------------------------------------------------------------------
env.section("C. 点战斗地图点 -> Init/Prepare 帧序列")
--------------------------------------------------------------------------------
-- 触发器 101001：type=1(BATTLE_TRIGGER), param1=101, param="10100,10101,10102,10103"
store.role = { uid = 100 }
store.actorUid = 100
store.actors = store.actors or {}
store.actors[100] = {
    uid = 100, name = "测试战斗角色",
    props = {
        [C.prop.CREATURE_PROP_LVL] = 30,
        [C.prop.CREATURE_PROP_HP_MAX] = 500,
        [C.prop.CREATURE_PROP_HP] = 500,
        [C.prop.ACTOR_PROP_TITLE] = 1,
    },
}

-- 纯 Lua 单测里没有客户端配置表 ⇒ 注入触发器桩（与真机 triggers.lua 101001 行一致）
_G.TriggersConfig = {
    getAll = function() return {} end,
    get = function(_, id)
        if id == 101001 then
            return { id = 101001, type = 1, param1 = 101, param = "10100,10101,10102,10103" }
        end
        return nil
    end,
}

local req = C.pb.Map.ClickMapCS()
req.mapPoint = 101001
req.triggerId = 101001
local frames = send("game", C.cmd.MAP, C.pb.Map.eMapClickPointCS, req)

local nMon = 0
for _, f in ipairs(frames) do
    if f.msgName == "CreateMonsterMsgSC" then nMon = nMon + 1 end
end
env.ok(nMon >= 1, "至少造 1 个怪（触发器 param 解析出怪物 id），实际 " .. nMon)
-- 真机 P0 回归：每场战斗必须先重建我方 Player，否则上一场 Battle:destroy 后
-- 第二场 BattlePrepareSC 取不到生物，客户端永远不发 BattlePrepareCS（战斗卡死）。
local allyPlayer = findFrame(frames, "CreatePlayerMsgSC")
env.ok(allyPlayer ~= nil, "下发 CreatePlayerMsgSC（我方战斗实体，防第二场卡死）")
if allyPlayer then
    env.eq(allyPlayer.msg.uid, 100, "CreatePlayerMsgSC.uid=100")
    env.ok(#allyPlayer.msg.creaturePublicProps > 10, "creaturePublicProps 稠密数组")
    env.ok(#allyPlayer.msg.actorPublicProps > 10, "actorPublicProps 稠密数组")
    env.ok(#allyPlayer.msg.battlePublicProps > 10, "battlePublicProps 含战场站位")
end
env.ok(findFrame(frames, "ThingBrushPropsMsgSC") ~= nil, "下发我方战场属性 ThingBrushPropsMsgSC")
env.ok(findFrame(frames, "BattleInitSC") ~= nil, "下发 BattleInitSC")
local prep = findFrame(frames, "BattlePrepareSC")
env.ok(prep ~= nil, "下发 BattlePrepareSC")
if prep then
    local p = prep.msg
    env.eq(#p.locs, 0, "locs 为空 ⇒ 客户端 needPut()=false 自动开打（prepare.dec:21）")
    env.eq(#p.creatures, 1, "creatures 有 1 个我方角色")
    env.eq(p.creatures[1], 100, "creatures[1] = 我方 uid 100")
    env.eq(p.finished, 1, "finished = 1")
end
local init = findFrame(frames, "BattleInitSC")
if init then
    env.eq(init.msg.triggerId, 101001, "BattleInitSC.triggerId = 101001")
    env.eq(init.msg.levelid, 101, "BattleInitSC.levelid = 101（triggers.param1）")
end

--------------------------------------------------------------------------------
env.section("D. 客户端回 BattlePrepareCS -> Start（End/Result 挂到下一拍心跳）")
--------------------------------------------------------------------------------
local pcs = C.pb.Battle.BattlePrepareCS()
pcs.creatures:append(100)
local res = send("game", C.cmd.BATTLE, C.pb.Battle.eBattlePrepareCS, pcs)

local start = findFrame(res, "BattleStartSC")
env.ok(start ~= nil, "下发 BattleStartSC")
if start then
    env.eq(#start.msg.allys, 1, "allys 有 1 个 uid")
    env.eq(start.msg.allys[1], 100, "allys[1] = 100")
    env.ok(#start.msg.enemys >= 1, "enemys 非空（uid 数组，RunGameState 靠它取实例）")
    env.eq(start.msg.levelid, 101, "levelid 与 Init 一致")
end
-- 【结算不再与 Start 同批】同批 Start+End 会让客户端跳过战斗场景直接弹「战斗胜利」
-- （真机实测），所以 End/Result 挂到下一拍心跳上，由 battle.tick 推进。
env.ok(findFrame(res, "BattleEndSC") == nil, "PrepareCS 批次里不带 BattleEndSC（保留战斗场景）")
env.ok(findFrame(res, "BattleResultSC") == nil, "PrepareCS 批次里不带 BattleResultSC")
env.ok(store.battle ~= nil and store.battle.endPending == true, "结算挂起：store.battle.endPending")

local hb = C.pb.Game.HeartBeat()
local silverBefore = store.user.silver or 0
local res2 = send("game", C.cmd.GAME, C.pb.Game.eHeartBeat, hb)

local endl = findFrame(res2, "BattleEndSC")
env.ok(endl ~= nil, "心跳推进后下发 BattleEndSC")
if endl then env.eq(endl.msg.isEnd, 1, "BattleEndSC.isEnd = 1（RunGameState.dec:155-174 走结束分支）") end

local result = findFrame(res2, "BattleResultSC")
env.ok(result ~= nil, "心跳推进后下发 BattleResultSC")
if result then
    env.eq(result.msg.win, 0, "win = TEAM.ALLY(0) ⇒ 客户端判定我方胜利")
    env.eq(result.msg.triggerId, 101001, "result.triggerId 回填")
    -- 战利品 / MVP / 银币入账（tick 返回的第 1 帧是 Result，第 2 帧是刷银币属性）
    env.eq(#result.msg.rewards, 1, "ResultSC.rewards 有 1 条")
    if #result.msg.rewards == 1 then
        local rw = result.msg.rewards[1]
        env.eq(rw.type, 2, "战利品类型 = REWARD_TYPE.SILVER(2)")
        env.eq(rw.reward1, 200, "战利品银币 = 200")
    end
    env.eq(#result.msg.mvps, 1, "ResultSC.mvps 有 1 条")
    if #result.msg.mvps == 1 then
        local mvp = result.msg.mvps[1]
        env.eq(mvp.actorUId, 100, "mvp.actorUId = 我方 uid(100)")
        env.eq(mvp.realAddExp, 60, "mvp.realAddExp = 60")
    end
    env.eq(store.user.silver, silverBefore + 200, "战斗后银币 = 战前 " .. silverBefore .. " + 200")
end
-- 心跳批次含心跳应答，结果帧按 subID 定位而不是按序号
local brushFrame = nil
for _, f in ipairs(res2) do
    if f.subID == C.pb.Thing.eBrushPropsSC then brushFrame = f end
end
env.ok(brushFrame ~= nil, "心跳批次里带 eBrushPropsSC(1067) 刷银币帧")
if brushFrame then
    env.eq(brushFrame.cmdID, C.cmd.THING, "刷银币帧走 THING 通道")
    env.eq(brushFrame.msg.uid, store.user.uid, "刷银币帧 uid = user.uid（不是角色 uid）")
    env.eq(brushFrame.msg.intValue[1], store.user.silver, "刷的银币值 = 入账后余额")
end
env.eq(store.battle, nil, "结算后清空 store.battle")
env.eq(store.lastBattleTrigger, 101001, "记录 lastBattleTrigger")

--------------------------------------------------------------------------------
env.section("E. 无边战斗（PrepareCS 无会话时不应崩）")
--------------------------------------------------------------------------------
local orphan = send("game", C.cmd.BATTLE, C.pb.Battle.eBattlePrepareCS, C.pb.Battle.BattlePrepareCS())
env.eq(#orphan, 0, "无 store.battle 时 PrepareCS 不回帧且不报错")

--------------------------------------------------------------------------------
env.section("F. 奖励规则：LootConfig / MonsterConfig 配置优先 + 保底")
--------------------------------------------------------------------------------
local P = C.prop
local function mkCfg(rows)
    return {
        getAll = function() return {} end,
        get = function(_, id) return rows[id] end,
    }
end
-- 触发器 900001：explore_reward=9001，param 2 只 0 经验怪 + monsterID 101001(exp=40,silver=10)
-- Loot 9001：300 银币 + 1 水晶 + 2 件装备 2302000
_G.TriggersConfig = mkCfg({
    [900001] = { id = 900001, type = 1, param1 = 101, param = "10101,10102",
                 explore_reward = 9001, monsterID = 101001 },
    [900002] = { id = 900002, type = 1, param1 = 101, param = "10101", explore_reward = 0 },
})
_G.MonsterConfig = mkCfg({
    [10101] = { id = 10101, exp = 0, silver = 0 },
    [10102] = { id = 10102, exp = 0, silver = 0 },
    [101001] = { id = 101001, exp = 40, silver = 10 },
})
_G.LootConfig = mkCfg({
    [9001] = { rewards = { { type = 2, num = 300 }, { type = 3, num = 1 },
                           { type = 4, num = 2, id = 2302000 } } },
})
_G.LevelUpConfig = mkCfg({
    [1] = { exp = 20 }, [2] = { exp = 25 }, [3] = { exp = 30 }, [4] = { exp = 35 },
    [5] = { exp = 40 }, [6] = { exp = 50 }, [7] = { exp = 60 }, [8] = { exp = 70 },
    [9] = { exp = 80 }, [10] = { exp = 90 },
})

env.eq(C.pb.Thing.eCreateGoods, 1019, "eCreateGoodsSC = 1019（RunGameState.luac:76）")
env.eq(C.pb.Thing.ePackageAddItemSC, 1028, "ePackageAddItemSC = 1028（RunGameState.luac:84）")
env.eq(C.pb.Thing.eActorLvlPropIncreasedSC, 1033, "eActorLvlPropIncreasedSC = 1033（RunGameState.luac:88）")

local rwCfg = battle.computeRewards({ triggerId = 900001, monsterIds = { 10101, 10102 } })
env.eq(rwCfg.silver, 300, "银币取 LootConfig type=2（300）> 保底 200")
env.eq(rwCfg.crystal, 1, "水晶取 LootConfig type=3（1）")
env.eq(rwCfg.exp, 80, "经验 = 怪物行 exp(40) × 只数(2) = 80 > 保底 60")
env.eq(#rwCfg.drops, 1, "掉落 1 条装备")
if #rwCfg.drops == 1 then
    env.eq(rwCfg.drops[1].id, 2302000, "掉落 id = 2302000（EquipmentConfig）")
    env.eq(rwCfg.drops[1].num, 2, "掉落数量 = 2")
end

local rwMin = battle.computeRewards({ triggerId = 900002, monsterIds = { 10101 } })
env.eq(rwMin.silver, 200, "无配置兜底银币 200（DEFAULT_SILVER）")
env.eq(rwMin.exp, 60, "无配置兜底经验 60（DEFAULT_EXP）")
env.eq(#rwMin.drops, 0, "无配置无掉落")

local testActor = { props = { [P.CREATURE_PROP_LVL] = 1, [P.ACTOR_PROP_EXP] = 0 } }
local lvRet = battle.addActorExp(testActor, 80)
env.eq(lvRet.oldLvl, 1, "addActorExp 旧等级 1")
env.eq(lvRet.newLvl, 4, "80 经验按 LevelUpConfig(20/25/30) 升到 4 级")
env.eq(lvRet.newExp, 5, "4 级余 5 点经验（80-20-25-30）")
env.eq(lvRet.realAdd, 80, "realAdd 等于总发放经验（客户端回推旧经验条用）")

--------------------------------------------------------------------------------
env.section("G. 胜利发奖入档：银币 / 经验升级 / 掉落入包 / 结算帧字段")
--------------------------------------------------------------------------------
store.user.uid = 9001
store.user.silver = 1000
store.user.crystal = 10
store.things = {}
store.role = { uid = 100, created = true }
store.actorUid = 100
store.actors = {}
store.actors[100] = { uid = 100, name = "Hero", isRole = true, props = {
    [P.CREATURE_PROP_LVL] = 1, [P.ACTOR_PROP_EXP] = 0,
    [P.CREATURE_PROP_HP_MAX] = 30, [P.CREATURE_PROP_STR] = 5, [P.CREATURE_PROP_DEX] = 6,
    [P.CREATURE_PROP_AGI] = 7, [P.CREATURE_PROP_VIT] = 8, [P.CREATURE_PROP_PER] = 9,
    [P.CREATURE_PROP_WIL] = 10,
} }

local clickG = C.pb.Map.ClickMapCS()
clickG.mapPoint = 900001
clickG.triggerId = 900001
local enterG = send("game", C.cmd.MAP, C.pb.Map.eMapClickPointCS, clickG)
env.ok(findFrame(enterG, "BattlePrepareSC") ~= nil, "进入 900001 下发 BattlePrepareSC")

local pcsG = C.pb.Battle.BattlePrepareCS()
pcsG.creatures:append(100)
env.ok(findFrame(send("game", C.cmd.BATTLE, C.pb.Battle.eBattlePrepareCS, pcsG), "BattleStartSC") ~= nil,
    "PrepareCS 回 BattleStartSC")
env.ok(store.battle ~= nil and store.battle.endPending == true, "结算挂起 store.battle.endPending")

-- 重复 PrepareCS 不重复回帧（幂等守卫）
local pcsDup = C.pb.Battle.BattlePrepareCS()
pcsDup.creatures:append(100)
env.eq(#send("game", C.cmd.BATTLE, C.pb.Battle.eBattlePrepareCS, pcsDup), 0,
    "重复 PrepareCS 被幂等守卫拦截（0 帧）")

local dirtyBefore = dirtyCount
local resG = send("game", C.cmd.GAME, C.pb.Game.eHeartBeat, hb)
local brushActor, brushUser, lvupFrame, goodsFrame, addFrame, resultG = nil, nil, nil, nil, nil, nil
local idxActor, idxUser = 0, 0
for i, f in ipairs(resG) do
    if f.msgName == "ThingBrushPropsMsgSC" then
        if f.msg.uid == 100 then brushActor = f; idxActor = i
        elseif f.msg.uid == store.user.uid then brushUser = f; idxUser = i end
    elseif f.msgName == "ActorLvlPropIncreasedSC" then lvupFrame = f
    elseif f.msgName == "CreateGoodsSC" then goodsFrame = f
    elseif f.msgName == "PackageAddItemSC" then addFrame = f
    elseif f.msgName == "BattleResultSC" then resultG = f
    end
end

env.ok(resultG ~= nil, "心跳推进下发 BattleResultSC")
if resultG then
    env.eq(resultG.msg.win, 0, "win = TEAM.ALLY(0)")
    env.eq(#resultG.msg.rewards, 3, "rewards = 银币 + 水晶 + 装备 共 3 条")
    if #resultG.msg.rewards == 3 then
        env.eq(resultG.msg.rewards[1].type, 2, "rewards[1] = SILVER(2)")
        env.eq(resultG.msg.rewards[1].reward1, 300, "rewards[1].reward1 = 300 银币")
        env.eq(resultG.msg.rewards[2].type, 3, "rewards[2] = CRYSTAL(3)")
        env.eq(resultG.msg.rewards[2].reward1, 1, "rewards[2].reward1 = 1 水晶")
        env.eq(resultG.msg.rewards[3].type, 4, "rewards[3] = GOODS(4)")
        env.eq(resultG.msg.rewards[3].reward1, 2, "rewards[3].reward1 = 数量 2")
        env.eq(resultG.msg.rewards[3].reward2, 2302000, "rewards[3].reward2 = 装备 id 2302000")
    end
    env.eq(#resultG.msg.mvps, 1, "mvps 1 条")
    if #resultG.msg.mvps == 1 then
        env.eq(resultG.msg.mvps[1].actorUId, 100, "mvp.actorUId = 100")
        env.eq(resultG.msg.mvps[1].exp, 80, "mvp.exp = 80")
        env.eq(resultG.msg.mvps[1].realAddExp, 80, "mvp.realAddExp = 80")
    end
end

-- 角色：经验 / 等级入档
env.eq(store.actors[100].props[P.ACTOR_PROP_EXP], 5, "角色经验入档：4 级余 5")
env.eq(store.actors[100].props[P.CREATURE_PROP_LVL], 4, "角色等级入档：1 → 4")

-- 角色属性刷新帧（客户端结算窗读 actor:getProp(ACTOR_PROP_EXP/LVL)）
env.ok(brushActor ~= nil, "下发角色属性刷新帧 ThingBrushPropsMsgSC(uid=100)")
if brushActor then
    env.eq(brushActor.msg.propID[1], P.ACTOR_PROP_EXP, "brushActor.propID[1] = ACTOR_PROP_EXP")
    env.eq(brushActor.msg.intValue[1], 5, "brushActor.intValue[1] = 新经验 5")
    env.eq(brushActor.msg.propID[2], P.CREATURE_PROP_LVL, "brushActor.propID[2] = CREATURE_PROP_LVL")
    env.eq(brushActor.msg.intValue[2], 4, "brushActor.intValue[2] = 新等级 4")
end

-- 升级详情帧：8 个 propId 必须全在（BattleResultWnd:showLevelUPDetail 直接索引）
env.ok(lvupFrame ~= nil, "升级后下发 ActorLvlPropIncreasedSC")
if lvupFrame then
    local upMsg = lvupFrame.msg
    env.eq(upMsg.uid, 100, "升级帧 uid = 100")
    env.ok(upMsg.isSweep == true or upMsg.isSweep == 1, "isSweep 置位（curBattle_ 销毁后 onLevelUp 仍收）")
    env.eq(#upMsg.props, 8, "升级帧 props 8 项（LVL+7 围属性）")
    local byId = {}
    for _, lp in ipairs(upMsg.props) do byId[lp.propId] = lp end
    local lvProp = byId[P.CREATURE_PROP_LVL]
    env.ok(lvProp ~= nil, "含 CREATURE_PROP_LVL")
    if lvProp then
        env.eq(lvProp.oldVal, 1, "LVL.oldVal = 1")
        env.eq(lvProp.newVla, 4, "LVL.newVla = 4")
    end
    for _, name in ipairs({ "CREATURE_PROP_HP_MAX", "CREATURE_PROP_STR", "CREATURE_PROP_DEX",
                           "CREATURE_PROP_AGI", "CREATURE_PROP_VIT", "CREATURE_PROP_PER",
                           "CREATURE_PROP_WIL" }) do
        env.ok(byId[P[name]] ~= nil, "升级帧含 " .. name)
    end
    local hpProp = byId[P.CREATURE_PROP_HP_MAX]
    if hpProp then env.eq(hpProp.oldVal, 30, "HP_MAX.oldVal = 30（未改属性 old=new）") end
end

-- 掉落：入 store.things + CreateGoodsSC + PackageAddItemSC
local thingCount, thingOne = 0, nil
for _, t in pairs(store.things) do thingCount = thingCount + 1; thingOne = t end
env.eq(thingCount, 1, "掉落 1 件入 store.things")
env.ok(goodsFrame ~= nil, "下发 CreateGoodsSC")
if goodsFrame and thingOne then
    env.eq(goodsFrame.msg.goodsId, 2302000, "CreateGoodsSC.goodsId = 2302000")
    env.eq(goodsFrame.msg.num, 2, "CreateGoodsSC.num = 2")
    env.eq(goodsFrame.msg.uid, thingOne.uid, "CreateGoodsSC.uid = 存档道具 uid")
    env.eq(thingOne.goodsId, 2302000, "store.things[uid].goodsId = 2302000")
    env.eq(thingOne.count, 2, "store.things[uid].count = 2")
end
env.ok(addFrame ~= nil, "下发 PackageAddItemSC")
if addFrame and thingOne then
    env.eq(addFrame.msg.items[1], thingOne.uid, "PackageAddItemSC.items[1] = 道具 uid")
end

-- 银币 / 水晶入账 + 刷 user 属性帧（必须排在角色刷新帧之后）
env.eq(store.user.silver, 1300, "银币入账 1000 + 300 = 1300")
env.eq(store.user.crystal, 11, "水晶入账 10 + 1 = 11")
env.ok(brushUser ~= nil, "下发银币/水晶刷新帧 ThingBrushPropsMsgSC(uid=user.uid)")
if brushUser then
    env.eq(brushUser.msg.uid, 9001, "user 刷新帧 uid = user.uid(9001)")
    env.eq(brushUser.msg.propID[1], P.USER_PROP_SILVER, "propID[1] = USER_PROP_SILVER")
    env.eq(brushUser.msg.intValue[1], 1300, "intValue[1] = 1300")
    env.eq(brushUser.msg.propID[2], P.USER_PROP_CRYSTAL, "propID[2] = USER_PROP_CRYSTAL")
    env.eq(brushUser.msg.intValue[2], 11, "intValue[2] = 11")
    env.ok(idxUser > idxActor, "user 刷新帧排在角色刷新帧之后")
end

-- v3 集成后：心跳里 battle.tick 结算 +1；logic.task.tick（挂在 login.heartBeat）
-- 吸收 store.lastBattleTrigger 时也会 +1 —— 两次都属预期（存档被两处修改）。
env.eq(dirtyCount, dirtyBefore + 2, "结算 + 心跳 task.tick 各调用 store_dirty 一次")
env.eq(store.battle, nil, "结算后清空 store.battle")
env.eq(store.lastBattleTrigger, 900001, "记录 lastBattleTrigger = 900001")

--------------------------------------------------------------------------------
env.section("H. 幂等：重复 tick / 残留会话不重复发奖")
--------------------------------------------------------------------------------
local silverAfterG = store.user.silver
local crystalAfterG = store.user.crystal
local expAfterG = store.actors[100].props[P.ACTOR_PROP_EXP]
local thingsAfterG = 0
for _ in pairs(store.things) do thingsAfterG = thingsAfterG + 1 end

env.eq(battle.tick({ store = store, store_dirty = function() end }), nil,
    "store.battle 已清空，再次 tick 返回 nil")
store.battle = { endPending = true, rewarded = true, triggerId = 900001, ally = 100,
                 participants = { 100 }, monsterIds = { 10101 } }
env.eq(battle.tick({ store = store, store_dirty = function() end }), nil,
    "rewarded 残留会话再次 tick 返回 nil（不双发）")
env.eq(store.battle, nil, "残留会话被清掉")
env.eq(store.user.silver, silverAfterG, "银币不重复入账")
env.eq(store.user.crystal, crystalAfterG, "水晶不重复入账")
env.eq(store.actors[100].props[P.ACTOR_PROP_EXP], expAfterG, "角色经验不重复累加")
local thingsAfterH = 0
for _ in pairs(store.things) do thingsAfterH = thingsAfterH + 1 end
env.eq(thingsAfterH, thingsAfterG, "掉落不重复入包")

--------------------------------------------------------------------------------
env.section("I. 失败（sess.win=false）不给任何奖励")
--------------------------------------------------------------------------------
local silverBeforeI = store.user.silver
local crystalBeforeI = store.user.crystal
local expBeforeI = store.actors[100].props[P.ACTOR_PROP_EXP]
local lvlBeforeI = store.actors[100].props[P.CREATURE_PROP_LVL]
local thingsBeforeI = 0
for _ in pairs(store.things) do thingsBeforeI = thingsBeforeI + 1 end

local clickI = C.pb.Map.ClickMapCS()
clickI.mapPoint = 900001
clickI.triggerId = 900001
send("game", C.cmd.MAP, C.pb.Map.eMapClickPointCS, clickI)
local pcsI = C.pb.Battle.BattlePrepareCS()
pcsI.creatures:append(100)
send("game", C.cmd.BATTLE, C.pb.Battle.eBattlePrepareCS, pcsI)
env.ok(store.battle ~= nil and store.battle.endPending == true, "失败场景会话已挂起")
store.battle.win = false
local resI = send("game", C.cmd.GAME, C.pb.Game.eHeartBeat, hb)
local resultI, hasLvupI, hasGoodsI, hasAddI, actorBrushI = nil, false, false, false, nil
for _, f in ipairs(resI) do
    if f.msgName == "BattleResultSC" then resultI = f
    elseif f.msgName == "ActorLvlPropIncreasedSC" then hasLvupI = true
    elseif f.msgName == "CreateGoodsSC" then hasGoodsI = true
    elseif f.msgName == "PackageAddItemSC" then hasAddI = true
    elseif f.msgName == "ThingBrushPropsMsgSC" and f.msg.uid == 100 then actorBrushI = f
    end
end
env.ok(resultI ~= nil, "失败也下发 BattleResultSC（进结算窗）")
if resultI then
    env.eq(resultI.msg.win, 1, "win = TEAM.ENEMY(1)")
    env.eq(#resultI.msg.rewards, 0, "失败 rewards 为空")
    env.eq(#resultI.msg.mvps, 0, "失败 mvps 为空（不发经验）")
end
env.ok(not hasLvupI, "失败不发 ActorLvlPropIncreasedSC")
env.ok(not hasGoodsI and not hasAddI, "失败不发 CreateGoodsSC / PackageAddItemSC")
env.ok(actorBrushI == nil, "失败不刷角色经验属性")
env.eq(store.user.silver, silverBeforeI, "失败银币不变")
env.eq(store.user.crystal, crystalBeforeI, "失败水晶不变")
env.eq(store.actors[100].props[P.ACTOR_PROP_EXP], expBeforeI, "失败角色经验不变")
env.eq(store.actors[100].props[P.CREATURE_PROP_LVL], lvlBeforeI, "失败角色等级不变")
local thingsAfterI = 0
for _ in pairs(store.things) do thingsAfterI = thingsAfterI + 1 end
env.eq(thingsAfterI, thingsBeforeI, "失败不入包")
env.eq(store.battle, nil, "失败结算后也清空 store.battle")

--------------------------------------------------------------------------------
env.section("J. 收尾链路：BattleSkipCS 回 BattleEndSC 且不卡死")
--------------------------------------------------------------------------------
-- 胜利一局后点确定 → BattleSkipCS：清状态、回 BattleEndSC{resvered=1,isEnd=1}
local clickJ = C.pb.Map.ClickMapCS()
clickJ.mapPoint = 900001
clickJ.triggerId = 900001
send("game", C.cmd.MAP, C.pb.Map.eMapClickPointCS, clickJ)
local pcsJ = C.pb.Battle.BattlePrepareCS()
pcsJ.creatures:append(100)
send("game", C.cmd.BATTLE, C.pb.Battle.eBattlePrepareCS, pcsJ)
send("game", C.cmd.GAME, C.pb.Game.eHeartBeat, hb)
local silverAfterJ = store.user.silver
local skipReq = C.pb.Battle.BattleSkipCS()
skipReq.resvered = 0
local resJ = send("game", C.cmd.BATTLE, C.pb.Battle.eBattleSkipCS, skipReq)
env.eq(#resJ, 1, "BattleSkipCS 回 1 帧")
if #resJ == 1 then
    env.eq(resJ[1].msgName, "BattleEndSC", "回 BattleEndSC")
    env.eq(resJ[1].msg.resvered, 1, "resvered = 1（跳过确认）")
    env.eq(resJ[1].msg.isEnd, 1, "isEnd = 1")
end
env.eq(store.battle, nil, "Skip 后 store.battle 复位")
env.eq(store.user.silver, silverAfterJ, "Skip 不再重复发奖")

os.exit(env.finish("战斗：点战斗点 → Init/Prepare → Start → 心跳推进 End/Result → 发奖/幂等/失败/Skip"))
