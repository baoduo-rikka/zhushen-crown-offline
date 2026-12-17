-- logic-manor.lua —— 庄园/食品加工厂离线闭环验收
-- 运行：powershell -NoProfile -ExecutionPolicy Bypass -File 测试/logic-run.ps1 -Filter manor

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")
local ok, eq = env.ok, env.eq

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local Store = require "data.store"
local world = require "logic.world"

local MANOR = 3015
local P = C.prop
local OK = (C.pb.Err and C.pb.Err.eErrOK) or 1

--------------------------------------------------------------------------------
-- 配置桩
--------------------------------------------------------------------------------
local function level0(loot, month)
    return { level = 0, cost = 0, productPreview = 0, actorNum = 0, actorNumMax = 0,
             levelUpReq = { fame = 0, fameLevel = 0, castleLevel = 1, loot = loot, month = month or 0 }, maxList = 0 }
end
local function level1()
    return { level = 1, cost = 220000, product = { 200111 }, productPreview = 200110,
             actorNum = 1, actorNumMax = 4,
             levelUpReq = { fame = 0, fameLevel = 0, castleLevel = 5, loot = 230120, month = 2 }, maxList = 0 }
end
local MANOR_CFG = {
    [1] = { id = 1, type = 1, name = "farm", levels = { [0] = level0(230110, 0), [1] = level1(), [2] = level1() }, specialProducts = {} },
    [2] = { id = 2, type = 2, name = "forestry", levels = { [0] = level0(230110, 2), [1] = level1(), [2] = level1() }, specialProducts = { { id = 1, level = 1, consumeLoot = 220130, outputLoot = { 210130 }, outputPreview = 210131 } } },
    [11] = { id = 11, type = 11, name = "kitchen", levels = { [0] = level0(230110, 0), [1] = {
        level = 1, cost = 0, productPreview = 0, actorNum = 0, actorNumMax = 0, maxList = 1,
        levelUpReq = { fame = 0, fameLevel = 0, castleLevel = 5, loot = 230120, month = 2 }, recipeList = { 100801, 100601 },
    }, [2] = { level = 2, maxList = 2, recipeList = { 100801, 100601 } } }, specialProducts = {} },
}
for _, t in ipairs({ 3, 4, 5, 6, 7, 12, 13, 14 }) do
    MANOR_CFG[t] = MANOR_CFG[t] or { id = t, type = t, name = "b" .. t, levels = { [0] = level0(230110, 0), [1] = level1() }, specialProducts = {} }
end
_G.ManorConfig = {
    get = function(_, t) return MANOR_CFG[t] end,
    getSpecialProduct = function(_, t, id)
        local cfg = MANOR_CFG[t]
        for _, p in ipairs(cfg and cfg.specialProducts or {}) do if p.id == id then return p end end
    end,
    getTpLoot = function() return 72384 end,
}
_G.KitchenConfig = {
    [100801] = { id = 100801, groupId = 1, buildingLv = 1, recipeCost = 7001001, output = 7101001, recipeCd = 12, recipetype = 1, maxNum = 10 },
    [100601] = { id = 100601, groupId = 2, buildingLv = 1, recipeCost = 7001002, output = 7101002, recipeCd = 1, recipetype = 2, maxNum = 10 },
    get = function(_, id) return _G.KitchenConfig[id] end,
}
local LOOT = {
    [230110] = { { type = 5, num = 10, id = 14 } },
    [230120] = { { type = 5, num = 20, id = 14 } },
    [220000] = { { type = 5, num = 1, id = 14 } },
    [200111] = { { type = 5, num = 2, id = 101 } },
    [220130] = { { type = 5, num = 1, id = 17 } },
    [210130] = { { type = 5, num = 3, id = 12 } },
    [72384] = { { type = 3, num = 100 } },
    [7001001] = { { type = 5, num = 2, id = 17 } },
    [7101001] = { { type = 5, num = 3, id = 12 } },
    [7001002] = { { type = 5, num = 1, id = 17 } },
    [7101002] = { { type = 5, num = 4, id = 13 } },
}
_G.LootConfig = {
    get = function(_, id)
        local rows = LOOT[id]
        if not rows then return nil end
        local rewards = {}
        for _, r in ipairs(rows) do rewards[#rewards + 1] = { type = r.type, num = r.num, id = r.id } end
        return { rewards = rewards }
    end,
}

local manor = require "logic.manor"
local Logic = require "logic.init"
Logic.install()

--------------------------------------------------------------------------------
-- 夹具
--------------------------------------------------------------------------------
local function newStore()
    local s = Store.newGame()
    s.user.worldTime = 25
    s.user.props = s.user.props or {}
    s.user.props[P.USER_PROP_TIME] = 25
    s.user.props[P.USER_PROP_SILVER] = 50000
    s.user.props[P.USER_PROP_CRYSTAL] = 500
    s.user.silver = 50000; s.user.crystal = 500
    s.resources = {
        [14] = { value = 9999 }, [15] = { value = 9999 }, [17] = { value = 9999 },
        [12] = { value = 9999 }, [13] = { value = 9999 }, [101] = { value = 9999 },
    }
    s.castle = { buildings = { [1] = { level = 3, upStartTime = 0 } } }
    s.actorGroups = { [6] = { name = "farm", actors = { 100 } } }
    s.actors[100] = { uid = 100, name = "worker", kind = "family", props = { [P.ACTOR_PROP_ACTORID] = 100 } }
    return s
end

local function send(s, sub, msg)
    return Logic.handleFrame("game", MANOR, sub, pbwrap.encode(msg), { store = s, store_dirty = function() end })
end
local function findFrame(frames, sub)
    for _, f in ipairs(frames or {}) do if f.cmdID == MANOR and f.subID == sub then return f end end
end
local function decode(frames, sub, cls)
    local f = findFrame(frames, sub)
    return f and pbwrap.decode("ManorMsg_pb", cls, f.data) or nil
end
local function res(s, id) return s.resources[id] and s.resources[id].value or 0 end

--------------------------------------------------------------------------------
-- A. 开窗/建造/升级/传送点/减产
--------------------------------------------------------------------------------
env.section("A. 开窗/建造/升级/传送点/减产")
do
    local s = newStore()
    local st = manor.ensure(s)
    eq(st.buildings[1].level, 1, "初始农场 Lv1")
    eq(st.buildings[11].level, 1, "初始食品加工厂 Lv1")
    eq(st.buildings[2].level, 0, "林场初始 Lv0")

    local op = pbwrap.new("ManorMsg_pb", "ManorOpenCS")
    local of = send(s, C.pb.Manor.eManorOpenCS, op)
    local osc = decode(of, C.pb.Manor.eManorOpenSC, "ManorOpenSC")
    eq(osc and osc.errCode, OK, "庄园开窗成功")
    local sync = decode(of, C.pb.Manor.eSyncBuildingSC, "SyncBuildingSC")
    eq(sync and #sync.manorBuild, 7, "7 个庄园建筑（含猎场空数据）")
    eq(sync and #sync.formulationBuilding, 4, "4 个食品加工厂")

    local up = pbwrap.new("ManorMsg_pb", "ManorBuildUpgradeCS"); up.buildType = 2
    local uf = send(s, C.pb.Manor.eManorBuildUpgradeCS, up)
    eq(decode(uf, C.pb.Manor.eManorBuildUpgradeSC, "ManorBuildUpgradeSC").errCode, OK, "林场建造成功")
    eq(st.buildings[2].time, 27, "林场 2 月后完工")
    eq(res(s, 14), 9989, "建造扣资源14×10")
    world.advanceTime(s, 2)
    eq(st.buildings[2].level, 1, "推进 2 月后林场 Lv1")
    eq(st.buildings[2].time, 0, "完工 time 归零")

    local sp = pbwrap.new("ManorMsg_pb", "ManorSpecialProductChangeCS"); sp.buildType = 2; sp.productId = 1
    local spf = send(s, C.pb.Manor.eManorSpecialProductChangeCS, sp)
    eq(st.buildings[2].specialProductId, 1, "特产切换持久化")
    ok(findFrame(spf, C.pb.Manor.eSyncBuildingSC) ~= nil, "特产切换推 SyncBuildingSC")

    local tp = pbwrap.new("ManorMsg_pb", "BuildTPCS")
    local tpf = send(s, C.pb.Manor.eBuildTPCS, tp)
    eq(decode(tpf, C.pb.Manor.eBuildTPSC, "BuildTPSC").result, 1, "传送点建成")
    eq(s.datas[307], 1, "DataPart[307]=1")
    eq(s.user.crystal, 400, "传送点扣100水晶")

    local rd = pbwrap.new("ManorMsg_pb", "SetReducePowerCSC"); rd.isReduce = 1
    local rdf = send(s, C.pb.Manor.eSetReducePowerCSC, rd)
    eq(decode(rdf, C.pb.Manor.eSetReducePowerCSC, "SetReducePowerCSC").isReduce, 1, "减产开关回显")
    eq(st.reduceLevel, 1, "减产开关持久化")
end

--------------------------------------------------------------------------------
-- B. 庄园月度产出
--------------------------------------------------------------------------------
env.section("B. 庄园月度产出")
do
    local s = newStore()
    local before14, before101 = res(s, 14), res(s, 101)
    world.advanceTime(s, 1)
    eq(res(s, 14), before14 - 1, "农场月耗资源14×1")
    eq(res(s, 101), before101 + 2, "农场月产资源101×2")
    eq(s.manor.buildings[1].resource[1].id, 101, "产出记录写入建筑 resource")
end

--------------------------------------------------------------------------------
-- C. 工坊配方：月产/一次性
--------------------------------------------------------------------------------
env.section("C. 工坊配方：月产/一次性")
do
    local s = newStore()
    local of = pbwrap.new("ManorMsg_pb", "OpenFormulationBuildingCS")
    local off = send(s, C.pb.Manor.eOpenFormulationBuildingCS, of)
    eq(decode(off, C.pb.Manor.eOpenFormulationBuildingSC, "OpenFormulationBuildingSC").errCode, OK, "工坊开窗成功")

    local sf = pbwrap.new("ManorMsg_pb", "SetFormulationCS")
    sf.slot = 0; sf.buildType = 11; sf.id = 100801; sf.num = 2
    local sff = send(s, C.pb.Manor.eSetFormulationCS, sf)
    ok(findFrame(sff, C.pb.Manor.eSyncBuildingSC) ~= nil, "月产配方推 SyncBuildingSC")
    eq(res(s, 17), 9997, "月产配方扣资源17×2")
    eq(s.manor.buildings[11].formulations[0].totalProductNum, 0, "月产配方未立即产出")
    world.advanceTime(s, 12)
    eq(s.manor.buildings[11].formulations[0].totalProductNum, 1, "12 月后产出 1 批")
    eq(res(s, 12), 10002, "月产产物资源12 +3")
    world.advanceTime(s, 12)
    eq(s.manor.buildings[11].formulations[0].totalProductNum, 2, "第 24 月完成第 2 批")

    local once = pbwrap.new("ManorMsg_pb", "SetFormulationCS")
    once.slot = 0; once.buildType = 11; once.id = 100601; once.num = 1
    local onf = send(s, C.pb.Manor.eSetFormulationCS, once)
    ok(findFrame(onf, C.pb.Manor.eSyncBuildingSC) ~= nil, "一次性配方推 SyncBuildingSC")
    eq(res(s, 13), 10003, "一次性配方立即产出资源13 +4")
    eq(s.manor.buildings[11].formulations[0].totalProductNum, 1, "一次性配方完成计数")
end

--------------------------------------------------------------------------------
-- D. 编组/持久化
--------------------------------------------------------------------------------
env.section("D. 编组/持久化")
do
    local s = newStore()
    s.actors[3] = { uid = 3, name = "f3", kind = "family", props = { [P.ACTOR_PROP_ACTORID] = 3, [P.ACTOR_PROP_CAREER_STATUS] = 0 } }
    s.actors[4] = { uid = 4, name = "f4", kind = "family", props = { [P.ACTOR_PROP_ACTORID] = 4, [P.ACTOR_PROP_CAREER_STATUS] = 0 } }
    manor.seedGroups(s)
    ok(s.actorGroups[5] ~= nil, "庄园护卫组已建")
    ok(s.actorGroups[6] ~= nil, "农场劳工组已建")
    local copy = Store.decode(Store.encode(s))
    local st = manor.ensure(copy)
    eq(st.buildings[1].level, 1, "存档往返农场等级")
    eq(st.buildings[11].level, 1, "存档往返工坊等级")
end

os.exit(env.finish("庄园/工坊（开窗/建造/月度产出/配方/传送点/持久化）"))
