--------------------------------------------------------------------------------
-- temple.lua —— 神殿/先祖/神血（离线可玩子集）
--
-- 协议依据（只读客户端源码）：
--   CastleMsg(3009)
--     1021 CastleBuildGodCSC   -> CastleBuildGodSC{errCode,godId,photoIndex,desc}
--     1022 CastleDeleteGodCSC  -> CastleDeleteGodSC{errCode,godId}
--     1023 CastleOpenAcientCSC  -> CastleOpenAncientSC{ancientSlots,buySlot}
--     1024 CastleAddAncientCSC  -> CastleAddAncientSC{errCode,ancientDBId,slot,month,errDes}
--     1025 CastleRemoveAncientCSC -> CastleRemoveAncientSC{errCode,ancientDBId,errDes}
--     1026 CastleAncientBindChildCSC -> CastleAncientBindChildSC{errCode,childId}
--     1027 CastleBuyAncientSoltCSC -> CastleBuyAncientSoltSC{errCode,buySlot}
--     1028 CastleSetGodPhotoCSC -> CastleBuildGodSC（请求复用 CastleBuildGodCS）
--   MapMsg(3003)
--     1012 WishPartSC / 1013 WishRefreshSC（WorShipPart 全量初始化）
--     1015 GodRefreshSC（神像全量刷新）
--     1019 GodBreakCSC -> GodBreakSC{errCode,godId}
--   GodBloodMsg(3019)
--     1000 SynGodListSC / 1007 SynSingleGodSC
--     1001 SetAutoConsecrateCS -> SetAutoConsecrateSC
--     1003 SetConsecrateLevelCS -> SetConsecrateLevelSC
--     1005 DoConsecrateCSC -> DoConsecrateSC
--     1006 OpenGodCSC -> OpenGodSC
--
-- 离线边界：
--   * 神像建设/删除/突破/换图、先祖槽位、基础神血供奉已闭环；
--   * 节日 WishCS、神血觉醒/注入/神迹装备等后期协议未实现，保持透明，不伪造进度。
--------------------------------------------------------------------------------

local M = {}

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local shopcfg = require "logic.shopcfg"

local P = C.prop
local CastlePB = C.pb.Castle
local MapPB = C.pb.Map
local GodBloodPB = pbwrap.mod("GodBoodMsg_pb")
local GODBLOOD_CMD = (C.pb.Global and C.pb.Global.eGodBloodMsg) or 3019

local function err(name, default)
    return (C.pb.Err and C.pb.Err[name]) or default
end
local E_OK = err("eErrOK", 1)
local E_NULL = err("eErrNullObject", 4)
local E_INVALID = err("eInvalidNum", 2)
local E_OPWRONG = err("eOperationWrong", 12)
local E_INELIG = err("eIneligible", 13)
local E_SILVER = err("eErrNotEnoughSilver", 21)
local E_CRYSTAL = err("eErrNotEnoughCrystal", 22)

local function num(v, d)
    return tonumber(v) or d or 0
end

local function respond(ctx, cmd, sub, msg)
    if ctx and type(ctx.respond) == "function" then ctx.respond(cmd, sub, msg) end
end

local function dirty(ctx)
    if ctx and type(ctx.store_dirty) == "function" then ctx.store_dirty() end
end

local function cfgRow(name, id)
    local cfg = rawget(_G, name)
    if type(cfg) ~= "table" or type(cfg.get) ~= "function" then return nil end
    local ok, row = pcall(cfg.get, cfg, id)
    if ok then return row end
    return nil
end

local function templeConfig()
    local cfg = rawget(_G, "CastleConfig")
    if type(cfg) ~= "table" then return nil end
    if type(cfg.getBuilding) == "function" then
        local ok, row = pcall(cfg.getBuilding, cfg, 9)
        if ok and type(row) == "table" then return row end
    end
    if type(cfg.getBuildings) == "function" then
        local ok, rows = pcall(cfg.getBuildings, cfg)
        if ok and type(rows) == "table" and type(rows.temple) == "table" then return rows.temple end
    end
    return nil
end

local function levelConfig(store)
    local cfg = templeConfig()
    if not cfg or type(cfg.levels) ~= "table" then return nil end
    local lv = require("logic.castle").getLevel(store, 9)
    return cfg.levels[lv + 1], lv, cfg
end

local function godConfig(id)
    local ws = rawget(_G, "WorShip")
    if type(ws) == "table" and type(ws.getGod) == "function" then
        local ok, row = pcall(ws.getGod, ws, id)
        if ok then return row end
    end
    return nil
end

local function godBloodConfig(id)
    local cfg = rawget(_G, "GodBloodConfig")
    if type(cfg) == "table" and type(cfg.getGod) == "function" then
        local ok, row = pcall(cfg.getGod, cfg, id)
        if ok then return row end
    end
    return cfgRow("GodBloodConfig", id)
end

local function lootRewards(groupId)
    groupId = num(groupId, 0)
    if groupId <= 0 then return {} end
    local row = cfgRow("LootConfig", groupId)
    if type(row) ~= "table" then return {} end
    local out = {}
    if type(row.rewards) == "table" then
        for _, r in ipairs(row.rewards) do
            local t = num(r.type, 0)
            if t > 0 then out[#out + 1] = { type = t, num = num(r.num, 0), id = num(r.id, 0) } end
        end
        return out
    end
    for i = 1, 20 do
        local t = num(row["lt" .. i .. "_type"], 0)
        if t > 0 then
            out[#out + 1] = {
                type = t,
                num = num(row["lt" .. i .. "_param1"], 0),
                id = num(row["lt" .. i .. "_param2"], 0),
            }
        end
    end
    return out
end

local function resValue(store, id)
    local r = store.resources and store.resources[id]
    if type(r) == "table" then return num(r.value, 0) end
    return num(r, 0)
end

local function setRes(store, id, value)
    store.resources = type(store.resources) == "table" and store.resources or {}
    local cur = store.resources[id]
    local gen, lastYear, curYear = 0, 0, 0
    if type(cur) == "table" then
        gen = num(cur.gen, 0); lastYear = num(cur.lastYear, 0); curYear = num(cur.curYear, 0)
    end
    store.resources[id] = { value = value, gen = gen, lastYear = lastYear, curYear = curYear }
end

local function canPay(store, rewards)
    for _, r in ipairs(rewards or {}) do
        local n = num(r.num, 0)
        if n > 0 then
            if r.type == 2 then
                if shopcfg.getSilver(store) < n then return false end
            elseif r.type == 3 then
                if shopcfg.getCrystal(store) < n then return false end
            elseif r.type == 5 then
                local rid = num(r.id, 0)
                if rid == 0 then
                    if shopcfg.getSilver(store) < n then return false end
                elseif resValue(store, rid) < n then
                    return false
                end
            else
                -- 神殿当前真实配置只出现 2/3/5；装备等未支持类型不伪造扣费
                return false
            end
        end
    end
    return true
end

local function pay(store, rewards)
    local touchedRes = false
    for _, r in ipairs(rewards or {}) do
        local n = num(r.num, 0)
        if n > 0 then
            if r.type == 2 then
                shopcfg.setSilver(store, shopcfg.getSilver(store) - n)
            elseif r.type == 3 then
                shopcfg.setCrystal(store, shopcfg.getCrystal(store) - n)
            elseif r.type == 5 then
                local rid = num(r.id, 0)
                if rid == 0 then
                    shopcfg.setSilver(store, shopcfg.getSilver(store) - n)
                else
                    setRes(store, rid, resValue(store, rid) - n)
                    touchedRes = true
                end
            end
        end
    end
    return touchedRes
end

local function pushCurrency(ctx, store, touchedRes)
    local user = require("logic.thing").ensureUser(store)
    if user then
        shopcfg.brushProp(ctx, user.uid, P.USER_PROP_SILVER, shopcfg.getSilver(store))
        shopcfg.brushProp(ctx, user.uid, P.USER_PROP_CRYSTAL, shopcfg.getCrystal(store))
    end
    if touchedRes then
        local okP, part = pcall(require, "logic.part")
        if okP and type(part.resourceEntries) == "function" and type(part.buildResourcePartSC) == "function" then
            local okE, entries = pcall(part.resourceEntries, store)
            if okE and entries then
                local okM, msg = pcall(part.buildResourcePartSC, entries)
                if okM and msg then respond(ctx, C.cmd.THING, C.pb.Thing.eResourceRefreshSC, msg) end
            end
        end
    end
end

local function actorByDbId(store, dbid)
    dbid = num(dbid, 0)
    if dbid <= 0 or type(store.actors) ~= "table" then return nil end
    local fallback
    for uid, actor in pairs(store.actors) do
        if type(actor) == "table" then
            local aid = num(actor.props and actor.props[P.ACTOR_PROP_ACTORID], num(uid, 0))
            if aid == dbid then return actor end
            if num(uid, 0) == dbid then fallback = actor end
        end
    end
    return fallback
end

--------------------------------------------------------------------------------
-- 状态
--------------------------------------------------------------------------------
function M.ensure(store)
    store = store or {}
    local st = store.temple
    if type(st) ~= "table" then st = {}; store.temple = st end
    st.version = 1
    st.gods = type(st.gods) == "table" and st.gods or {}
    st.ancients = type(st.ancients) == "table" and st.ancients or {}
    st.godBlood = type(st.godBlood) == "table" and st.godBlood or {}
    -- JSON 往返数字键变字符串：统一归一，兼容直接 Store.decode 的调用方
    local function normalizeKeys(tbl)
        local out = {}
        for k, v in pairs(tbl) do out[tonumber(k) or k] = v end
        return out
    end
    st.gods = normalizeKeys(st.gods)
    st.ancients = normalizeKeys(st.ancients)
    st.godBlood = normalizeKeys(st.godBlood)
    st.buySlot = num(st.buySlot, 0)
    return st
end

local function ensureGodBlood(st, godId)
    local g = st.godBlood[godId]
    if type(g) ~= "table" then
        g = {
            id = godId, isOpen = 0, godPower = 0, autoLevel = 0,
            isAuto = 0, consecrateNum = 0, godActorID = 0, perkActors = {},
        }
        st.godBlood[godId] = g
    end
    return g
end

--------------------------------------------------------------------------------
-- 消息构造
--------------------------------------------------------------------------------
local function fillGod(row, g)
    row.id = num(g.id, 0)
    row.lvl = num(g.lvl, 1)
    row.exp = num(g.exp, 0)
    row.maxLvl = num(g.maxLvl, 0)
    row.equipUUId = g.equipUUId or ""
    row.photoIndex = num(g.photoIndex, 0)
    row.desc = g.desc or ""
    row.free = num(g.free, 0) ~= 0
end

local function appendGods(msg, st)
    local ids = {}
    for id in pairs(st.gods) do ids[#ids + 1] = id end
    table.sort(ids)
    for _, id in ipairs(ids) do
        local g = st.gods[id]
        if type(g) == "table" and num(g.lvl, 1) > 0 then fillGod(msg.gods:add(), g) end
    end
end

function M.buildWishPartSC(store)
    local st = M.ensure(store)
    local msg = pbwrap.new("MapMsg_pb", "WishPartSC")
    appendGods(msg, st)
    return msg
end

function M.buildGodRefreshSC(store)
    local st = M.ensure(store)
    local msg = pbwrap.new("MapMsg_pb", "GodRefreshSC")
    appendGods(msg, st)
    return msg
end

local function fillGodInfo(row, g)
    row.id = num(g.id, 0)
    row.isOpen = num(g.isOpen, 0) ~= 0
    row.godPower = num(g.godPower, 0)
    row.autoLevel = num(g.autoLevel, 0)
    row.isAuto = num(g.isAuto, 0) ~= 0
    row.consecrateNum = num(g.consecrateNum, 0)
    row.godActorID = num(g.godActorID, 0)
    for _, uid in ipairs(g.perkActors or {}) do row.perkActors:append(uid) end
end

function M.buildGodBloodListSC(store)
    local st = M.ensure(store)
    local msg = pbwrap.new("GodBoodMsg_pb", "SynGodListSC")
    local ids = {}
    for id in pairs(st.godBlood) do ids[#ids + 1] = id end
    table.sort(ids)
    for _, id in ipairs(ids) do fillGodInfo(msg.godInfos:add(), st.godBlood[id]) end
    return msg
end

function M.buildGodBloodSingleSC(store, godId)
    local st = M.ensure(store)
    local msg = pbwrap.new("GodBoodMsg_pb", "SynSingleGodSC")
    fillGodInfo(pbwrap.nested(msg, "godInfo"), ensureGodBlood(st, godId))
    return msg
end

function M.pushWishRefresh(ctx, store)
    respond(ctx, C.cmd.MAP, MapPB.eWishRefreshSC, M.buildWishPartSC(store))
end

function M.loginFrames(store)
    local st = M.ensure(store)
    return {
        { cmdID = C.cmd.MAP, subID = MapPB.eWishPartSC, msg = M.buildWishPartSC(store) },
        { cmdID = GODBLOOD_CMD, subID = GodBloodPB.eSynGodListSC, msg = M.buildGodBloodListSC(store) },
    }
end

--------------------------------------------------------------------------------
-- 登录种子：让先祖界面有真实可选角色（客户端 getAncestor 只认 eDeadAncient=15）
--------------------------------------------------------------------------------
-- 离线神血供奉材料种子：只补缺失/耗尽资源，避免入口因材料缺失永远不可用
function M.seedGodBloodResources(store, amount)
    local cfg = rawget(_G, "GodBloodConfig")
    if type(cfg) ~= "table" or type(cfg.getGods) ~= "function" then return {} end
    store.resources = type(store.resources) == "table" and store.resources or {}
    local changed = {}
    for _, g in pairs(cfg:getGods() or {}) do
        for _, row in ipairs(type(g) == "table" and g.consecrateGain or {}) do
            for _, r in ipairs(lootRewards(row.cost)) do
                local id = num(r.id, 0)
                if r.type == 5 and id > 0 and resValue(store, id) <= 0 then
                    setRes(store, id, num(amount, 9999))
                    changed[#changed + 1] = id
                end
            end
        end
    end
    return changed
end

function M.seedAncestors(store)
    local st = M.ensure(store)
    if type(st.ancestorSeedUids) == "table" and #st.ancestorSeedUids > 0 then return {} end
    local created = {}
    local thing = require "logic.thing"
    local cfgId = C.DEFAULT_ACTOR_CFG_ID or 101
    for i = 1, 2 do
        local ok, actor = pcall(thing.createActor, store, {
            cfgId = cfgId,
            name = i == 1 and "离线先祖·英灵壹" or "离线先祖·英灵贰",
            kind = "ancestor",
            props = {
                [P.CREATURE_PROP_LVL] = 50,
                [P.CREATURE_PROP_SEX] = i == 1 and 1 or 0,
                [P.ACTOR_PROP_CAREER_STATUS] = 15,
                [P.ACTOR_PROP_TITLE] = 1,
                [P.ACTOR_PROP_MARRY_STATUS] = 0,
            },
        })
        if ok and type(actor) == "table" then
            actor.spouseUid = 0
            actor.fatherUid = 0
            actor.motherUid = 0
            actor.generation = 0
            actor.children = {}
            created[#created + 1] = actor.uid
        end
    end
    st.ancestorSeedUids = created
    return created
end

--------------------------------------------------------------------------------
-- 神像
--------------------------------------------------------------------------------
local function godCount(st)
    local n = 0
    for _, g in pairs(st.gods) do if type(g) == "table" and num(g.lvl, 1) > 0 then n = n + 1 end end
    return n
end

function M.buildGodReq(ctx, req)
    local store = ctx.store
    local st = M.ensure(store)
    local godId = num(req and req.godId, 0)
    local photoIndex = num(req and req.photoIndex, 0)
    local desc = req and req.desc or ""
    local function sc(code)
        local msg = pbwrap.new("CastlelMsg_pb", "CastleBuildGodSC")
        msg.errCode = code
        msg.godId = godId
        msg.photoIndex = photoIndex
        msg.desc = desc
        respond(ctx, C.cmd.CASTLE, CastlePB.eCastleBuildGodCSC, msg)
    end
    local cfg = godConfig(godId)
    if not cfg then return sc(E_NULL) end
    local lc, lv = levelConfig(store)
    if not lc or lv < 1 then return sc(E_INELIG) end
    if st.gods[godId] then return sc(E_OPWRONG) end
    if godCount(st) >= num(lc.godNum, 0) then return sc(E_INELIG) end
    -- 特殊神祇的剧情门槛在离线版不伪造地图状态：配置存在时允许直接建设，文档已注明。
    local rewards = lootRewards(cfg.unlockLoot)
    if not canPay(store, rewards) then return sc(E_SILVER) end
    local touchedRes = pay(store, rewards)
    st.gods[godId] = {
        id = godId, lvl = 1, exp = 0,
        maxLvl = type(cfg.levels) == "table" and #cfg.levels or 1,
        equipUUId = "", photoIndex = photoIndex, desc = desc, free = 0,
    }
    ensureGodBlood(st, godId)
    pushCurrency(ctx, store, touchedRes)
    M.pushWishRefresh(ctx, store)
    sc(E_OK)
    dirty(ctx)
    print(string.format("[TEMPLEDBG] 建神像 god=%d photo=%d 花费=%d项", godId, photoIndex, #rewards))
end

function M.deleteGodReq(ctx, req)
    local store = ctx.store
    local st = M.ensure(store)
    local godId = num(req and req.godId, 0)
    local function sc(code)
        local msg = pbwrap.new("CastlelMsg_pb", "CastleDeleteGodSC")
        msg.errCode = code; msg.godId = godId
        respond(ctx, C.cmd.CASTLE, CastlePB.eCastleDeleteGodCSC, msg)
    end
    if not st.gods[godId] then return sc(E_NULL) end
    st.gods[godId] = nil
    M.pushWishRefresh(ctx, store)
    sc(E_OK)
    dirty(ctx)
end

function M.breakGodReq(ctx, req)
    local store = ctx.store
    local st = M.ensure(store)
    local godId = num(req and req.godId, 0)
    local function sc(code)
        local msg = pbwrap.new("MapMsg_pb", "GodBreakSC")
        msg.errCode = code; msg.godId = godId
        respond(ctx, C.cmd.MAP, MapPB.eGodBreakCSC, msg)
    end
    local g = st.gods[godId]
    local cfg = g and godConfig(godId)
    if not g or not cfg then return sc(E_NULL) end
    local maxCfg = type(cfg.levels) == "table" and #cfg.levels or 1
    if num(g.maxLvl, 0) > num(g.lvl, 1) or num(g.maxLvl, 0) >= maxCfg then return sc(E_OPWRONG) end
    local cur = cfg.levels[num(g.lvl, 1)]
    local rewards = lootRewards(cur and cur.levelUpLoot)
    if not canPay(store, rewards) then return sc(E_SILVER) end
    local touchedRes = pay(store, rewards)
    g.maxLvl = num(g.maxLvl, 0) + 1
    pushCurrency(ctx, store, touchedRes)
    M.pushWishRefresh(ctx, store)
    sc(E_OK)
    dirty(ctx)
end

function M.setGodPhotoReq(ctx, req)
    local store = ctx.store
    local st = M.ensure(store)
    local godId = num(req and req.godId, 0)
    local photoIndex = num(req and req.photoIndex, 0)
    local desc = req and req.desc or ""
    local function sc(code)
        local msg = pbwrap.new("CastlelMsg_pb", "CastleBuildGodSC")
        msg.errCode = code; msg.godId = godId; msg.photoIndex = photoIndex; msg.desc = desc
        respond(ctx, C.cmd.CASTLE, CastlePB.eCastleSetGodPhotoCSC, msg)
    end
    local g = st.gods[godId]
    if not g then return sc(E_NULL) end
    g.photoIndex = photoIndex
    g.desc = desc
    M.pushWishRefresh(ctx, store)
    sc(E_OK)
    dirty(ctx)
end

--------------------------------------------------------------------------------
-- 先祖槽位
--------------------------------------------------------------------------------
local function ancientInfo(store)
    local lc = levelConfig(store)
    return lc and lc.ancient or nil, lc
end

local function totalSlots(store)
    local info = ancientInfo(store)
    if not info then return 0 end
    return num(info.slotNum, 0) + M.ensure(store).buySlot
end

local function fillAncient(row, a)
    row.actorDBId = num(a and a.actorDBId, 0)
    row.month = num(a and a.month, 0)
    row.bindChilidId = num(a and a.bindChildId, 0)
end

function M.openAncientReq(ctx, req)
    local store = ctx.store
    local st = M.ensure(store)
    local msg = pbwrap.new("CastlelMsg_pb", "CastleOpenAncientSC")
    local total = totalSlots(store)
    for i = 1, total do fillAncient(msg.ancientSlots:add(), st.ancients[i]) end
    msg.buySlot = st.buySlot
    respond(ctx, C.cmd.CASTLE, CastlePB.eCastleOpenAcientCSC, msg)
    dirty(ctx)
end

function M.addAncientReq(ctx, req)
    local store = ctx.store
    local st = M.ensure(store)
    local dbid = num(req and req.ancientDBId, 0)
    local slot = num(req and req.slot, -1) + 1
    local function sc(code)
        local msg = pbwrap.new("CastlelMsg_pb", "CastleAddAncientSC")
        msg.errCode = code; msg.ancientDBId = dbid; msg.slot = slot - 1
        msg.month = (store.user and num(store.user.worldTime, 0)) or 0
        msg.errDes = ""
        respond(ctx, C.cmd.CASTLE, CastlePB.eCastleAddAncientCSC, msg)
    end
    local info = ancientInfo(store)
    if not info then return sc(E_INELIG) end
    if slot < 1 or slot > totalSlots(store) then return sc(E_INVALID) end
    if st.ancients[slot] and num(st.ancients[slot].actorDBId, 0) > 0 then return sc(E_OPWRONG) end
    local actor = actorByDbId(store, dbid)
    if not actor then return sc(E_NULL) end
    local lc = levelConfig(store)
    local cfg = templeConfig()
    if num(actor.props and actor.props[P.CREATURE_PROP_LVL], 0) < num(cfg and cfg.ancientLevel, 50) then return sc(E_INELIG) end
    for _, a in pairs(st.ancients) do
        if type(a) == "table" and num(a.actorDBId, 0) == dbid then return sc(E_OPWRONG) end
    end
    local rewards = lootRewards(info.lootID)
    if not canPay(store, rewards) then return sc(E_SILVER) end
    local touchedRes = pay(store, rewards)
    st.ancients[slot] = {
        actorDBId = dbid,
        month = (store.user and num(store.user.worldTime, 0)) or 0,
        bindChildId = 0,
    }
    pushCurrency(ctx, store, touchedRes)
    sc(E_OK)
    dirty(ctx)
    print(string.format("[TEMPLEDBG] 添加先祖 db=%d slot=%d", dbid, slot))
end

function M.removeAncientReq(ctx, req)
    local store = ctx.store
    local st = M.ensure(store)
    local dbid = num(req and req.ancientDBId, 0)
    local function sc(code)
        local msg = pbwrap.new("CastlelMsg_pb", "CastleRemoveAncientSC")
        msg.errCode = code; msg.ancientDBId = dbid; msg.errDes = ""
        respond(ctx, C.cmd.CASTLE, CastlePB.eCastleRemoveAncientCSC, msg)
    end
    local found
    for i, a in pairs(st.ancients) do
        if type(a) == "table" and num(a.actorDBId, 0) == dbid then found = i; break end
    end
    if not found then return sc(E_NULL) end
    if num(st.ancients[found].bindChildId, 0) > 0 then return sc(E_OPWRONG) end
    st.ancients[found] = nil
    sc(E_OK)
    dirty(ctx)
end

function M.bindChildReq(ctx, req)
    local store = ctx.store
    local st = M.ensure(store)
    local dbid = num(req and req.ancientDBId, 0)
    local childId = num(req and req.childId, 0)
    local function sc(code)
        local msg = pbwrap.new("CastlelMsg_pb", "CastleAncientBindChildSC")
        msg.errCode = code; msg.childId = childId
        respond(ctx, C.cmd.CASTLE, CastlePB.eCastleAncientBindChildCSC, msg)
    end
    local slot
    for i, a in pairs(st.ancients) do
        if type(a) == "table" and num(a.actorDBId, 0) == dbid then slot = i; break end
    end
    if not slot then return sc(E_NULL) end
    if num(st.ancients[slot].bindChildId, 0) > 0 then return sc(E_OPWRONG) end
    local child = actorByDbId(store, childId)
    if not child then return sc(E_NULL) end
    if num(child.props and child.props[P.ACTOR_PROP_CAREER_STATUS], 0) ~= 2 then return sc(E_INELIG) end
    for _, a in pairs(st.ancients) do
        if type(a) == "table" and num(a.bindChildId, 0) == childId then return sc(E_OPWRONG) end
    end
    st.ancients[slot].bindChildId = childId
    sc(E_OK)
    dirty(ctx)
end

function M.buySlotReq(ctx, req)
    local store = ctx.store
    local st = M.ensure(store)
    local function sc(code)
        local msg = pbwrap.new("CastlelMsg_pb", "CastleBuyAncientSoltSC")
        msg.errCode = code; msg.buySlot = st.buySlot
        respond(ctx, C.cmd.CASTLE, CastlePB.eCastleBuyAncientSoltCSC, msg)
    end
    local info = ancientInfo(store)
    if not info then return sc(E_INELIG) end
    if st.buySlot >= num(info.crystalSlotNum, 0) then return sc(E_OPWRONG) end
    local cfg = templeConfig()
    local rewards = lootRewards(cfg and cfg.slotCrystal)
    if not canPay(store, rewards) then return sc(E_CRYSTAL) end
    local touchedRes = pay(store, rewards)
    st.buySlot = st.buySlot + 1
    pushCurrency(ctx, store, touchedRes)
    sc(E_OK)
    dirty(ctx)
end

--------------------------------------------------------------------------------
-- 神血：基础供奉闭环
--------------------------------------------------------------------------------
local function consecrateRow(godId, level)
    local cfg = godBloodConfig(godId)
    if not cfg or type(cfg.consecrateGain) ~= "table" then return nil end
    for _, row in ipairs(cfg.consecrateGain) do
        if num(row.consecrateLevel, -1) == level then return row end
    end
    return nil
end

function M.openGodReq(ctx, req)
    local store = ctx.store
    local st = M.ensure(store)
    local godId = num(req and req.godId, 0)
    local function sc(code)
        local msg = pbwrap.new("GodBoodMsg_pb", "OpenGodSC")
        msg.errCode = code
        fillGodInfo(pbwrap.nested(msg, "godInfos"), ensureGodBlood(st, godId))
        respond(ctx, GODBLOOD_CMD, GodBloodPB.eOpenGodCSC, msg)
    end
    if not st.gods[godId] then return sc(E_NULL) end
    local g = ensureGodBlood(st, godId)
    if num(g.isOpen, 0) == 0 then
        g.isOpen = 1
        local const = rawget(_G, "ConstConfig")
        local daily = (type(const) == "table" and num(const.worshipNum, 0)) or 3
        g.consecrateNum = math.max(g.consecrateNum, daily)
    end
    respond(ctx, GODBLOOD_CMD, GodBloodPB.eSynSingleGodSC, M.buildGodBloodSingleSC(store, godId))
    sc(E_OK)
    dirty(ctx)
end

function M.setConsecrateLevelReq(ctx, req)
    local store = ctx.store
    local st = M.ensure(store)
    local info = req and req.consecrateInfo
    local godId = num(info and info.godId, 0)
    local level = num(info and info.level, -1)
    local function sc(code)
        local msg = pbwrap.new("GodBoodMsg_pb", "SetConsecrateLevelSC")
        msg.errCode = code
        local row = pbwrap.nested(msg, "consecrateInfo")
        row.godId = godId; row.level = level
        respond(ctx, GODBLOOD_CMD, GodBloodPB.eSetConsecrateLevelCS, msg)
    end
    local g = ensureGodBlood(st, godId)
    if num(g.isOpen, 0) == 0 then return sc(E_INELIG) end
    local row = consecrateRow(godId, level)
    if not row then return sc(E_INVALID) end
    local god = st.gods[godId]
    if not god or num(god.lvl, 1) < num(row.godLevelReq, 1) then return sc(E_INELIG) end
    g.autoLevel = level
    respond(ctx, GODBLOOD_CMD, GodBloodPB.eSynSingleGodSC, M.buildGodBloodSingleSC(store, godId))
    sc(E_OK)
    dirty(ctx)
end

function M.doConsecrateReq(ctx, req)
    local store = ctx.store
    local st = M.ensure(store)
    local info = req and req.consecrateInfo
    local godId = num(info and info.godId, 0)
    local level = num(info and info.level, -1)
    local function sc(code)
        local msg = pbwrap.new("GodBoodMsg_pb", "DoConsecrateSC")
        msg.errCode = code
        local row = pbwrap.nested(msg, "consecrateInfo")
        row.godId = godId; row.level = level
        respond(ctx, GODBLOOD_CMD, GodBloodPB.eDoConsecrateCSC, msg)
    end
    local g = ensureGodBlood(st, godId)
    if num(g.isOpen, 0) == 0 or num(g.consecrateNum, 0) <= 0 then return sc(E_INELIG) end
    local row = consecrateRow(godId, level)
    if not row then return sc(E_INVALID) end
    local god = st.gods[godId]
    if not god or num(god.lvl, 1) < num(row.godLevelReq, 1) then return sc(E_INELIG) end
    local costs = lootRewards(row.cost)
    if not canPay(store, costs) then return sc(E_SILVER) end
    local touchedRes = pay(store, costs)
    local gains = lootRewards(row.gain)
    for _, r in ipairs(gains) do
        if r.type == 15 and num(r.id, 0) == godId then g.godPower = g.godPower + num(r.num, 0) end
    end
    g.consecrateNum = g.consecrateNum - 1
    pushCurrency(ctx, store, touchedRes)
    respond(ctx, GODBLOOD_CMD, GodBloodPB.eSynSingleGodSC, M.buildGodBloodSingleSC(store, godId))
    sc(E_OK)
    dirty(ctx)
    print(string.format("[TEMPLEDBG] 神血供奉 god=%d level=%d power=%d left=%d", godId, level, g.godPower, g.consecrateNum))
end

function M.setAutoConsecrateReq(ctx, req)
    local store = ctx.store
    local st = M.ensure(store)
    local function sc(code)
        local msg = pbwrap.new("GodBoodMsg_pb", "SetAutoConsecrateSC")
        msg.errCode = code
        for _, info in ipairs((req and req.autoInfos) or {}) do
            local row = msg.autoInfos:add()
            row.godId = num(info.godId, 0); row.isAuto = num(info.isAuto, 0)
        end
        respond(ctx, GODBLOOD_CMD, GodBloodPB.eSetAutoConsecrateCS, msg)
    end
    for _, info in ipairs((req and req.autoInfos) or {}) do
        local godId = num(info.godId, 0)
        local g = ensureGodBlood(st, godId)
        if num(g.isOpen, 0) == 0 then return sc(E_INELIG) end
        g.isAuto = num(info.isAuto, 0) ~= 0 and 1 or 0
    end
    respond(ctx, GODBLOOD_CMD, GodBloodPB.eSynGodListSC, M.buildGodBloodListSC(store))
    sc(E_OK)
    dirty(ctx)
end

--------------------------------------------------------------------------------
-- 路由
--------------------------------------------------------------------------------
M.ROUTES = {
    { C.cmd.CASTLE, CastlePB.eCastleBuildGodCSC, M.buildGodReq, "建神像 -> CastleBuildGodSC + WishRefreshSC" },
    { C.cmd.CASTLE, CastlePB.eCastleDeleteGodCSC, M.deleteGodReq, "拆神像 -> CastleDeleteGodSC + WishRefreshSC" },
    { C.cmd.CASTLE, CastlePB.eCastleOpenAcientCSC, M.openAncientReq, "先祖槽位 -> CastleOpenAncientSC" },
    { C.cmd.CASTLE, CastlePB.eCastleAddAncientCSC, M.addAncientReq, "添加先祖 -> CastleAddAncientSC" },
    { C.cmd.CASTLE, CastlePB.eCastleRemoveAncientCSC, M.removeAncientReq, "移除先祖 -> CastleRemoveAncientSC" },
    { C.cmd.CASTLE, CastlePB.eCastleAncientBindChildCSC, M.bindChildReq, "绑定庇佑子 -> CastleAncientBindChildSC" },
    { C.cmd.CASTLE, CastlePB.eCastleBuyAncientSoltCSC, M.buySlotReq, "购买先祖槽 -> CastleBuyAncientSoltSC" },
    { C.cmd.CASTLE, CastlePB.eCastleSetGodPhotoCSC, M.setGodPhotoReq, "神像换图 -> CastleBuildGodSC + WishRefreshSC" },
    { C.cmd.MAP, MapPB.eGodBreakCSC, M.breakGodReq, "神像突破 -> GodBreakSC + WishRefreshSC" },
    { GODBLOOD_CMD, GodBloodPB.eOpenGodCSC, M.openGodReq, "开启神血 -> OpenGodSC + SynSingleGodSC" },
    { GODBLOOD_CMD, GodBloodPB.eSetConsecrateLevelCS, M.setConsecrateLevelReq, "自动供奉等级 -> SetConsecrateLevelSC" },
    { GODBLOOD_CMD, GodBloodPB.eDoConsecrateCSC, M.doConsecrateReq, "供奉 -> DoConsecrateSC + SynSingleGodSC" },
    { GODBLOOD_CMD, GodBloodPB.eSetAutoConsecrateCS, M.setAutoConsecrateReq, "自动供奉开关 -> SetAutoConsecrateSC" },
}

return M
