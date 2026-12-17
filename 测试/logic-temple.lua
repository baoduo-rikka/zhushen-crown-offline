-- logic-temple.lua —— 神殿/先祖/神血离线闭环验收
-- 运行：powershell -NoProfile -ExecutionPolicy Bypass -File 测试/logic-run.ps1 -Filter temple

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")
local ok, eq = env.ok, env.eq

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local Store = require "data.store"
local thing = require "logic.thing"
local castle = require "logic.castle"

local MAP, CASTLE, GODBLOOD = C.cmd.MAP, C.cmd.CASTLE, 3019
local P = C.prop
local OK = (C.pb.Err and C.pb.Err.eErrOK) or 1

--------------------------------------------------------------------------------
-- 配置桩（数值抄自真实 castle/worShip/godBlood/loot 配置）
--------------------------------------------------------------------------------
local templeCfg = {
    name = "temple", ancientLevel = 50, slotCrystal = 72384,
    levels = {
        { lvlup = 0, godNum = 7, godLevel = 5 },
        { lvlup = 33401, godNum = 7, godLevel = 5, defaultGods = { 1, 2 },
          ancient = { slotNum = 6, crystalSlotNum = 1, lootID = 36108, months = { 120 }, perk = { 15901 } } },
        { lvlup = 33402, godNum = 9, godLevel = 5,
          ancient = { slotNum = 8, crystalSlotNum = 1, lootID = 36108, months = { 120 }, perk = { 15901 } } },
    },
}
_G.CastleConfig = {
    getBuilding = function(_, id) if id == 9 then return templeCfg end end,
    getBuildings = function() return { temple = templeCfg } end,
}
_G.WorShip = {
    god = {
        [1] = { id = 1, name = "G1", unlockLoot = 33499, levels = {
            { levelUpLoot = 33501 }, { levelUpLoot = 33502 }, { levelUpLoot = 33503 },
        } },
        [2] = { id = 2, name = "G2", unlockLoot = 33499, levels = {
            { levelUpLoot = 33501 }, { levelUpLoot = 33502 }, { levelUpLoot = 33503 },
        } },
    },
    getGod = function(_, id) return _G.WorShip.god[id] end,
}
_G.GodBloodConfig = {
    get = function(_, id)
        if id == 1 then
            return { godId = 1, consecrateGain = {
                { consecrateLevel = 0, cost = 38601, gain = 38606, godLevelReq = 1 },
                { consecrateLevel = 1, cost = 38602, gain = 38607, godLevelReq = 3 },
            } }
        end
    end,
    getGods = function()
        return { [1] = { godId = 1, consecrateGain = {
            { consecrateLevel = 0, cost = 38601, gain = 38606, godLevelReq = 1 },
        } } }
    end,
}
_G.ConstConfig = { worshipNum = 3 }
local LOOT = {
    [33499] = { { type = 5, num = 30, id = 101 }, { type = 5, num = 20, id = 15 } },
    [33501] = { { type = 5, num = 10, id = 101 } },
    [36108] = { { type = 5, num = 200, id = 0 } },
    [72384] = { { type = 3, num = 100 } },
    [38601] = { { type = 5, num = 1, id = 453 }, { type = 5, num = 4, id = 17 }, { type = 5, num = 3, id = 12 } },
    [38606] = { { type = 15, num = 120, id = 1 } },
}
_G.LootConfig = {
    get = function(_, id)
        local rows = LOOT[id]
        if not rows then return nil end
        local rewards = {}
        for _, r in ipairs(rows) do
            rewards[#rewards + 1] = { type = r.type, num = r.num, id = r.id }
        end
        return { rewards = rewards }
    end,
}

local temple = require "logic.temple"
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
    s.user.silver = 50000
    s.user.crystal = 500
    s.resources = {
        [101] = { value = 9999 }, [15] = { value = 9999 },
        [453] = { value = 9999 }, [17] = { value = 9999 }, [12] = { value = 9999 },
    }
    s.castle = s.castle or {}
    s.castle.buildings = s.castle.buildings or {}
    s.castle.buildings[9] = { level = 1, upStartTime = 0 }
    return s
end

local function send(s, cmd, sub, msg)
    local frames = Logic.handleFrame("game", cmd, sub, pbwrap.encode(msg), { store = s, store_dirty = function() end })
    return frames
end

local function findFrame(frames, cmd, sub)
    for _, f in ipairs(frames or {}) do
        if f.cmdID == cmd and f.subID == sub then return f end
    end
    return nil
end

local function decode(frames, cmd, sub, mod, cls)
    local f = findFrame(frames, cmd, sub)
    return f and pbwrap.decode(mod, cls, f.data) or nil
end

local function buildGod(s, id, photo, desc)
    local req = pbwrap.new("CastlelMsg_pb", "CastleBuildGodCS")
    req.godId = id; req.photoIndex = photo or 0; req.desc = desc or ""
    return send(s, CASTLE, C.pb.Castle.eCastleBuildGodCSC, req)
end

local function res(s, id) return s.resources[id] and s.resources[id].value or 0 end

--------------------------------------------------------------------------------
-- A. 神像建设/删除/突破/换图
--------------------------------------------------------------------------------
env.section("A. 神像建设/删除/突破/换图")
do
    local s = newStore()
    local frames = buildGod(s, 1, 2, "test")
    local sc = decode(frames, CASTLE, C.pb.Castle.eCastleBuildGodCSC, "CastlelMsg_pb", "CastleBuildGodSC")
    eq(sc and sc.errCode, OK, "建神像成功")
    eq(sc and sc.godId, 1, "回显 godId")
    eq(sc and sc.photoIndex, 2, "回显 photoIndex")
    eq(s.temple.gods[1].lvl, 1, "神像 Lv1 落库")
    eq(res(s, 101), 9969, "资源101扣30")
    eq(res(s, 15), 9979, "资源15扣20")
    ok(findFrame(frames, MAP, C.pb.Map.eWishRefreshSC) ~= nil, "推 WishRefreshSC 更新客户端神像")
    ok(findFrame(frames, C.cmd.THING, C.pb.Thing.eResourceRefreshSC) ~= nil, "推 ResourceRefreshSC")

    local dup = buildGod(s, 1)
    eq(decode(dup, CASTLE, C.pb.Castle.eCastleBuildGodCSC, "CastlelMsg_pb", "CastleBuildGodSC").errCode, 12, "重复建设拒绝")
    local bad = buildGod(s, 999)
    eq(decode(bad, CASTLE, C.pb.Castle.eCastleBuildGodCSC, "CastlelMsg_pb", "CastleBuildGodSC").errCode, 4, "不存在神祇拒绝")

    -- 突破：maxLvl==lvl 才可突破
    s.temple.gods[1].maxLvl = 1
    local br = pbwrap.new("MapMsg_pb", "GodBreakCS"); br.godId = 1
    local bf = send(s, MAP, C.pb.Map.eGodBreakCSC, br)
    local bsc = decode(bf, MAP, C.pb.Map.eGodBreakCSC, "MapMsg_pb", "GodBreakSC")
    eq(bsc and bsc.errCode, OK, "神像突破成功")
    eq(s.temple.gods[1].maxLvl, 2, "maxLvl 1→2")
    eq(res(s, 101), 9959, "突破扣资源101×10")

    local ph = pbwrap.new("CastlelMsg_pb", "CastleBuildGodCS")
    ph.godId = 1; ph.photoIndex = 1; ph.desc = "new"
    local pf = send(s, CASTLE, C.pb.Castle.eCastleSetGodPhotoCSC, ph)
    eq(decode(pf, CASTLE, C.pb.Castle.eCastleSetGodPhotoCSC, "CastlelMsg_pb", "CastleBuildGodSC").errCode, OK, "换图成功")
    eq(s.temple.gods[1].photoIndex, 1, "photoIndex 持久化")
    eq(s.temple.gods[1].desc, "new", "desc 持久化")

    local del = pbwrap.new("CastlelMsg_pb", "CastleDeleteGodCS"); del.godId = 1
    local df = send(s, CASTLE, C.pb.Castle.eCastleDeleteGodCSC, del)
    eq(decode(df, CASTLE, C.pb.Castle.eCastleDeleteGodCSC, "CastlelMsg_pb", "CastleDeleteGodSC").errCode, OK, "删除神像成功")
    eq(s.temple.gods[1], nil, "神像从存档移除")
end

--------------------------------------------------------------------------------
-- B. 先祖槽位/绑定/购买
--------------------------------------------------------------------------------
env.section("B. 先祖槽位/绑定/购买")
do
    local s = newStore()
    s.castle.buildings[9].level = 2
    s.actors[100] = { uid = 100, name = "英灵壹", kind = "ancestor", props = {
        [P.ACTOR_PROP_ACTORID] = 100, [P.CREATURE_PROP_LVL] = 50, [P.ACTOR_PROP_CAREER_STATUS] = 15,
    } }
    s.actors[101] = { uid = 101, name = "英灵贰", kind = "ancestor", props = {
        [P.ACTOR_PROP_ACTORID] = 101, [P.CREATURE_PROP_LVL] = 50, [P.ACTOR_PROP_CAREER_STATUS] = 15,
    } }
    s.actors[102] = { uid = 102, name = "孩子", kind = "role", props = {
        [P.ACTOR_PROP_ACTORID] = 102, [P.CREATURE_PROP_LVL] = 1, [P.ACTOR_PROP_CAREER_STATUS] = 2,
    } }

    local op = pbwrap.new("CastlelMsg_pb", "CastleOpenAncientCS")
    local of = send(s, CASTLE, C.pb.Castle.eCastleOpenAcientCSC, op)
    local osc = decode(of, CASTLE, C.pb.Castle.eCastleOpenAcientCSC, "CastlelMsg_pb", "CastleOpenAncientSC")
    eq(osc and #osc.ancientSlots, 8, "Lv2 先祖槽位 = 8免费 + 0购买")
    eq(osc and osc.buySlot, 0, "buySlot=0")

    local add = pbwrap.new("CastlelMsg_pb", "CastleAddAncientCS")
    add.ancientDBId = 100; add.slot = 0
    local af = send(s, CASTLE, C.pb.Castle.eCastleAddAncientCSC, add)
    local asc = decode(af, CASTLE, C.pb.Castle.eCastleAddAncientCSC, "CastlelMsg_pb", "CastleAddAncientSC")
    eq(asc and asc.errCode, OK, "添加先祖成功")
    eq(asc and asc.slot, 0, "回显 0 基槽位")
    eq(s.temple.ancients[1].actorDBId, 100, "先祖写入槽1")
    eq(s.user.silver, 49800, "添加先祖扣200银币")

    local dup = pbwrap.new("CastlelMsg_pb", "CastleAddAncientCS")
    dup.ancientDBId = 101; dup.slot = 0
    local duf = send(s, CASTLE, C.pb.Castle.eCastleAddAncientCSC, dup)
    eq(decode(duf, CASTLE, C.pb.Castle.eCastleAddAncientCSC, "CastlelMsg_pb", "CastleAddAncientSC").errCode, 12, "占用槽位拒绝")

    local bind = pbwrap.new("CastlelMsg_pb", "CastleAncientBindChildCS")
    bind.ancientDBId = 100; bind.childId = 102
    local bdf = send(s, CASTLE, C.pb.Castle.eCastleAncientBindChildCSC, bind)
    eq(decode(bdf, CASTLE, C.pb.Castle.eCastleAncientBindChildCSC, "CastlelMsg_pb", "CastleAncientBindChildSC").errCode, OK, "绑定庇佑孩子成功")
    eq(s.temple.ancients[1].bindChildId, 102, "bindChildId 持久化")

    local rem = pbwrap.new("CastlelMsg_pb", "CastleRemoveAncientCS"); rem.ancientDBId = 100
    local rf = send(s, CASTLE, C.pb.Castle.eCastleRemoveAncientCSC, rem)
    eq(decode(rf, CASTLE, C.pb.Castle.eCastleRemoveAncientCSC, "CastlelMsg_pb", "CastleRemoveAncientSC").errCode, 12, "已绑定孩子的先祖不可移除")

    local buy = pbwrap.new("CastlelMsg_pb", "CastleBuyAncientSoltCS")
    local bf2 = send(s, CASTLE, C.pb.Castle.eCastleBuyAncientSoltCSC, buy)
    eq(decode(bf2, CASTLE, C.pb.Castle.eCastleBuyAncientSoltCSC, "CastlelMsg_pb", "CastleBuyAncientSoltSC").errCode, OK, "购买先祖槽成功")
    eq(s.temple.buySlot, 1, "buySlot=1")
    eq(s.user.crystal, 400, "购买槽扣100水晶")
end

--------------------------------------------------------------------------------
-- C. 神血基础供奉
--------------------------------------------------------------------------------
env.section("C. 神血基础供奉")
do
    local s = newStore()
    buildGod(s, 1)
    local op = pbwrap.new("GodBoodMsg_pb", "OpenGodCS"); op.godId = 1
    local of = send(s, GODBLOOD, C.pb.GodBlood.eOpenGodCSC, op)
    local osc = decode(of, GODBLOOD, C.pb.GodBlood.eOpenGodCSC, "GodBoodMsg_pb", "OpenGodSC")
    eq(osc and osc.errCode, OK, "开启神血成功")
    eq(s.temple.godBlood[1].isOpen, 1, "isOpen 持久化")
    eq(s.temple.godBlood[1].consecrateNum, 3, "开启后供奉次数=3")
    ok(findFrame(of, GODBLOOD, C.pb.GodBlood.eSynSingleGodSC) ~= nil, "推 SynSingleGodSC")

    local lv = pbwrap.new("GodBoodMsg_pb", "SetConsecrateLevelCS")
    lv.consecrateInfo.godId = 1; lv.consecrateInfo.level = 0
    local lf = send(s, GODBLOOD, C.pb.GodBlood.eSetConsecrateLevelCS, lv)
    eq(decode(lf, GODBLOOD, C.pb.GodBlood.eSetConsecrateLevelCS, "GodBoodMsg_pb", "SetConsecrateLevelSC").errCode, OK, "设置自动供奉等级成功")
    eq(s.temple.godBlood[1].autoLevel, 0, "autoLevel=0")

    local dc = pbwrap.new("GodBoodMsg_pb", "DoConsecrateCS")
    dc.consecrateInfo.godId = 1; dc.consecrateInfo.level = 0
    local df = send(s, GODBLOOD, C.pb.GodBlood.eDoConsecrateCSC, dc)
    eq(decode(df, GODBLOOD, C.pb.GodBlood.eDoConsecrateCSC, "GodBoodMsg_pb", "DoConsecrateSC").errCode, OK, "供奉成功")
    eq(s.temple.godBlood[1].godPower, 120, "神力 +120")
    eq(s.temple.godBlood[1].consecrateNum, 2, "供奉次数-1")
    eq(res(s, 453), 9998, "供奉扣资源453")
    eq(res(s, 17), 9995, "供奉扣资源17")
    eq(res(s, 12), 9996, "供奉扣资源12")

    local auto = pbwrap.new("GodBoodMsg_pb", "SetAutoConsecrateCS")
    local ai = auto.autoInfos:add(); ai.godId = 1; ai.isAuto = 1
    local auf = send(s, GODBLOOD, C.pb.GodBlood.eSetAutoConsecrateCS, auto)
    eq(decode(auf, GODBLOOD, C.pb.GodBlood.eSetAutoConsecrateCS, "GodBoodMsg_pb", "SetAutoConsecrateSC").errCode, OK, "自动供奉开关成功")
    eq(s.temple.godBlood[1].isAuto, 1, "isAuto 持久化")
end

--------------------------------------------------------------------------------
-- D. 登录种子/首包/持久化
--------------------------------------------------------------------------------
env.section("D. 登录种子/首包/持久化")
do
    local s = newStore()
    local seeded = temple.seedAncestors(s)
    eq(#seeded, 2, "首次种子两位先祖")
    eq(#temple.seedAncestors(s), 0, "重复登录不重复种子")
    eq(s.actors[seeded[1]].props[P.ACTOR_PROP_CAREER_STATUS], 15, "先祖 career=eDeadAncient")
    eq(s.actors[seeded[1]].props[P.CREATURE_PROP_LVL], 50, "先祖50级")
    s.resources[453] = { value = 0 }
    temple.seedGodBloodResources(s, 9999)
    eq(s.resources[453].value, 9999, "神血供奉材料种子补齐")

    local frames = temple.loginFrames(s)
    eq(#frames, 2, "登录首包 WishPartSC + SynGodListSC")
    for _, f in ipairs(frames) do ok(pbwrap.encode(f.msg) ~= nil, "登录帧可编码") end

    local copy = Store.decode(Store.encode(s))
    local st = temple.ensure(copy)
    eq(#st.ancestorSeedUids, 2, "存档往返保持先祖uid")
end

os.exit(env.finish("神殿/先祖/神血（建神像/突破/先祖槽/基础供奉/持久化）"))
