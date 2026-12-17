--------------------------------------------------------------------------------
-- manor.lua —— 庄园/食品加工厂（离线可玩子集）
--
-- 协议：ManorMsg(3015)
--   1000 ManorOpenCS -> ManorOpenSC + SyncBuildingSC
--   1002 ManorBuildUpgradeCS{buildType} -> ManorBuildUpgradeSC + SyncBuildingSC
--   1007 ManorSpecialProductChangeCS{buildType,productId} -> SyncBuildingSC
--   1009 BuildTPCS -> BuildTPSC{result} + DataRefreshSC
--   1011 SetReducePowerCSC{isReduce} -> 同 sub 回显
--   1012 OpenFormulationBuildingCS -> OpenFormulationBuildingSC + SyncBuildingSC
--   1014 SetFormulationCS{slot,buildType,id,num} -> SyncBuildingSC
--
-- 离线规则：
--   * 农场/林场/矿场/石场/牧场/渔港按工人数每月真实扣成本、发产物；
--   * 食品加工厂配方按月推进，一次性配方提交时立即产出；
--   * 海盗战斗/庄园事件未实现，不伪造 battleMapId/eventInfo；
--   * 初始种子农场 Lv1、食品加工厂 Lv1，其余建筑 Lv0，保留建造成长空间。
--------------------------------------------------------------------------------

local M = {}
local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local shopcfg = require "logic.shopcfg"
local P = C.prop
local ManorPB = pbwrap.mod("ManorMsg_pb")
local MANOR_CMD = (C.pb.Global and C.pb.Global.eManorMsg) or 3015

local function err(name, default) return (C.pb.Err and C.pb.Err[name]) or default end
local E_OK = err("eErrOK", 1)
local E_NULL = err("eErrNullObject", 4)
local E_INVALID = err("eInvalidNum", 2)
local E_OPWRONG = err("eOperationWrong", 12)
local E_INELIG = err("eIneligible", 13)
local E_SILVER = err("eErrNotEnoughSilver", 21)
local E_CRYSTAL = err("eErrNotEnoughCrystal", 22)

local function num(v, d) return tonumber(v) or d or 0 end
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
end
local function manorCfg(type) return cfgRow("ManorConfig", type) end
local function kitchenCfg(id) return cfgRow("KitchenConfig", id) end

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
            out[#out + 1] = { type = t, num = num(row["lt" .. i .. "_param1"], 0), id = num(row["lt" .. i .. "_param2"], 0) }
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
    local gen, ly, cy = 0, 0, 0
    if type(cur) == "table" then
        gen = num(cur.gen, 0); ly = num(cur.lastYear, 0); cy = num(cur.curYear, 0)
    end
    store.resources[id] = { value = value, gen = gen, lastYear = ly, curYear = cy }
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
                local id = num(r.id, 0)
                if id == 0 then
                    if shopcfg.getSilver(store) < n then return false end
                elseif resValue(store, id) < n then return false end
            else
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
                touchedRes = true
            elseif r.type == 3 then
                shopcfg.setCrystal(store, shopcfg.getCrystal(store) - n)
                touchedRes = true
            elseif r.type == 5 then
                local id = num(r.id, 0)
                if id == 0 then
                    shopcfg.setSilver(store, shopcfg.getSilver(store) - n)
                else
                    setRes(store, id, resValue(store, id) - n)
                    touchedRes = true
                end
            end
        end
    end
    return touchedRes
end

local function addResourceRecord(list, id, n)
    if n <= 0 then return end
    for _, e in ipairs(list or {}) do
        if e.id == id then e.num = e.num + n; return end
    end
    list = list or {}
    list[#list + 1] = { id = id, num = n }
    return list
end

local function grantRewards(store, rewards, record)
    local touchedRes = false
    for _, r in ipairs(rewards or {}) do
        local n = num(r.num, 0)
        if n > 0 then
            if r.type == 2 then
                shopcfg.setSilver(store, shopcfg.getSilver(store) + n)
                touchedRes = true
            elseif r.type == 3 then
                shopcfg.setCrystal(store, shopcfg.getCrystal(store) + n)
                touchedRes = true
            elseif r.type == 5 then
                local id = num(r.id, 0)
                if id == 0 then
                    shopcfg.setSilver(store, shopcfg.getSilver(store) + n)
                    touchedRes = true
                else
                    setRes(store, id, resValue(store, id) + n)
                    touchedRes = true
                    if record then record = addResourceRecord(record, id, n) end
                end
            end
        end
    end
    return touchedRes, record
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

local function pushDataRefresh(ctx, store)
    local okP, part = pcall(require, "logic.part")
    if okP and type(part.dataEntries) == "function" and type(part.buildDataPartSC) == "function" then
        local okE, entries = pcall(part.dataEntries, store)
        if okE and entries then
            local okM, msg = pcall(part.buildDataPartSC, store, entries)
            if okM and msg then respond(ctx, C.cmd.THING, C.pb.Thing.eDataRefreshSC, msg) end
        end
    end
end

--------------------------------------------------------------------------------
-- 状态/种子
--------------------------------------------------------------------------------
-- ManorWnd 按 1..7 遍历建筑，5（猎场）虽未在 ManorBuildingType 枚举里也必须有空数据
local BUILD_TYPES = { 1, 2, 3, 4, 5, 6, 7, 11, 12, 13, 14 }
local function emptyBuild(type, level)
    return {
        id = type, type = type, status = 0, level = level or 0, time = 0,
        specialProductId = 0, resourceAddition = 0, msgs = {},
        resource = {}, refundRes = {}, harvestRes = {}, formulations = {}, extraSlot = 0,
    }
end

function M.ensure(store)
    store = store or {}
    local st = store.manor
    if type(st) ~= "table" then st = {}; store.manor = st end
    st.version = 1
    st.buildings = type(st.buildings) == "table" and st.buildings or {}
    -- JSON 往返会把数字键变成字符串；在这里归一，兼容直接 Store.decode 的调用方
    local normalized = {}
    for k, v in pairs(st.buildings) do normalized[tonumber(k) or k] = v end
    st.buildings = normalized
    st.events = type(st.events) == "table" and st.events or {}
    for _, bid in ipairs(BUILD_TYPES) do
        if type(st.buildings[bid]) ~= "table" then st.buildings[bid] = emptyBuild(bid, 0) end
    end
    if num(st.seeded, 0) == 0 then
        st.seeded = 1
        if num(st.buildings[1].level, 0) <= 0 then st.buildings[1].level = 1 end
        if num(st.buildings[11].level, 0) <= 0 then st.buildings[11].level = 1 end
    end
    st.reduce = num(st.reduce, 0)
    st.reduceLevel = num(st.reduceLevel, 0)
    st.battlePowerAdd = num(st.battlePowerAdd, 0)
    st.isBattleDifficult = num(st.isBattleDifficult, 0)
    st.battleMapId = num(st.battleMapId, 0)
    return st
end

local GROUP_BY_BUILD = {
    [1] = 6, [2] = 7, [3] = 8, [4] = 9, [6] = 11, [7] = 12,
}
local GROUP_NAMES = {
    [5] = "庄园护卫", [6] = "农场劳工", [7] = "林场劳工", [8] = "矿场劳工",
    [9] = "石场劳工", [11] = "牧场劳工", [12] = "渔港劳工",
}

-- 离线工坊材料种子：只补缺失/耗尽资源，不放进 startResources（避免 ensureResources 无限回填）
function M.seedRecipeResources(store, amount)
    local kc = rawget(_G, "KitchenConfig")
    if type(kc) ~= "table" then return {} end
    local recipes = type(kc.datebase) == "table" and kc.datebase or kc
    store.resources = type(store.resources) == "table" and store.resources or {}
    local changed = {}
    for _, recipe in pairs(recipes) do
        if type(recipe) == "table" and num(recipe.recipeCost, 0) > 0 then
            for _, r in ipairs(lootRewards(recipe.recipeCost)) do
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

function M.seedGroups(store)
    M.ensure(store)
    local thing = require "logic.thing"
    local actors = {}
    for uid, a in pairs(store.actors or {}) do
        if type(a) == "table" and a.kind == "family" and num(a.props and a.props[P.ACTOR_PROP_CAREER_STATUS], 0) ~= 15 then
            actors[#actors + 1] = { uid = uid, dbid = num(a.props and a.props[P.ACTOR_PROP_ACTORID], uid) }
        end
    end
    table.sort(actors, function(a, b) return a.uid < b.uid end)
    local groups = store.actorGroups or {}
    local function put(gid, list)
        if groups[gid] == nil then thing.setActorGroup(store, gid, GROUP_NAMES[gid] or "", list) end
    end
    if #actors >= 2 then put(5, { actors[1].dbid, actors[2].dbid }) else put(5, {}) end
    local idx = 3
    for _, gid in ipairs({ 6, 7, 8, 9, 11, 12 }) do
        if actors[idx] then put(gid, { actors[idx].dbid }); idx = idx + 1 else put(gid, {}) end
    end
end

local function workerCount(store, type)
    local gid = GROUP_BY_BUILD[type]
    if not gid then return 0 end
    local g = store.actorGroups and store.actorGroups[gid]
    if not g then return 0 end
    local n = 0
    for _, dbid in ipairs(g.actors or {}) do
        if num(dbid, 0) > 0 then n = n + 1 end
    end
    return n
end

--------------------------------------------------------------------------------
-- 消息构造
--------------------------------------------------------------------------------
local function fillKeyValues(msg, list)
    for _, e in ipairs(list or {}) do
        if num(e.num, 0) > 0 then
            local kv = msg:add()
            kv.key = num(e.id, 0)
            kv.value = math.floor(num(e.num, 0))
        end
    end
end

local function fillSKeyValues(msg, list)
    for _, e in ipairs(list or {}) do
        if num(e.num, 0) > 0 then
            local kv = msg:add()
            kv.key = num(e.id, 0)
            kv.value = tostring(math.floor(num(e.num, 0)))
        end
    end
end

local function fillFormulation(row, f)
    row.slot = num(f.slot, 0)
    row.recipeId = num(f.recipeId, 0)
    -- FormulationSlotSCEntity 的数量字段在 schema 中是 string（客户端再 tonumber）
    row.num = tostring(num(f.num, 0))
    row.productNum = tostring(num(f.productNum, 0))
    row.totalProductNum = tostring(num(f.totalProductNum, 0))
    row.isPause = num(f.isPause, 0) ~= 0
    row.startMonth = num(f.startMonth, 0)
    row.refundNum = tostring(num(f.refundNum, 0))
end

function M.buildSyncBuildingSC(store, isLevelUp)
    local st = M.ensure(store)
    local msg = pbwrap.new("ManorMsg_pb", "SyncBuildingSC")
    msg.isLevelUp = isLevelUp and 1 or 0
    for _, type in ipairs(BUILD_TYPES) do
        local b = st.buildings[type]
        if type >= 11 then
            local row = msg.formulationBuilding:add()
            row.id = b.id; row.type = b.type; row.status = num(b.status, 0)
            row.level = num(b.level, 0); row.time = num(b.time, 0)
            row.extraSlot = num(b.extraSlot, 0)
            fillSKeyValues(row.resource, b.resource)
            fillSKeyValues(row.refundRes, b.refundRes)
            fillSKeyValues(row.harvestRes, b.harvestRes)
            local slots = {}
            for i in pairs(b.formulations or {}) do slots[#slots + 1] = tonumber(i) or 0 end
            table.sort(slots)
            for _, i in ipairs(slots) do fillFormulation(row.formulations:add(), b.formulations[i]) end
        else
            local row = msg.manorBuild:add()
            row.id = b.id; row.type = b.type; row.status = num(b.status, 0)
            row.level = num(b.level, 0); row.time = num(b.time, 0)
            row.specialProductId = num(b.specialProductId, 0)
            row.resourceAddition = num(b.resourceAddition, 0)
            fillKeyValues(row.resource, b.resource)
        end
    end
    return msg
end

function M.pushSyncBuilding(ctx, store, isLevelUp)
    respond(ctx, MANOR_CMD, ManorPB.eSyncBuildingSC, M.buildSyncBuildingSC(store, isLevelUp))
end

function M.buildOpenSC(store)
    local st = M.ensure(store)
    local msg = pbwrap.new("ManorMsg_pb", "ManorOpenSC")
    msg.errCode = E_OK
    msg.battleMapId = num(st.battleMapId, 0)
    msg.reduce = num(st.reduce, 0)
    msg.battlePowerAdd = num(st.battlePowerAdd, 0)
    msg.isReducePower = num(st.reduceLevel, 0)
    msg.isBattleDifficult = num(st.isBattleDifficult, 0)
    return msg
end

--------------------------------------------------------------------------------
-- 请求
--------------------------------------------------------------------------------
function M.openReq(ctx, req)
    local store = ctx.store
    -- 必须先 SyncBuilding 再 Open：OpenSC 会同步派发 ENTER_MANOR_WND 并立即读 buildData
    M.pushSyncBuilding(ctx, store, false)
    respond(ctx, MANOR_CMD, ManorPB.eManorOpenSC, M.buildOpenSC(store))
    dirty(ctx)
end

local function meetsPrestige(store, req)
    local id = num(req and req.fame, 0)
    if id <= 0 then return true end
    local cfg = cfgRow("PrestigeConfig", id)
    if not cfg or type(cfg.getLevel) ~= "function" then return true end
    local value = store.task and store.task.prestige and store.task.prestige[id] or 0
    local ok, lv = pcall(cfg.getLevel, cfg, value)
    if not ok then return true end
    return num(lv, 0) >= num(req.fameLevel, 0)
end

function M.buildUpgradeReq(ctx, req)
    local store = ctx.store
    local st = M.ensure(store)
    local type = num(req and req.buildType, 0)
    local function sc(code)
        local msg = pbwrap.new("ManorMsg_pb", "ManorBuildUpgradeSC")
        msg.errCode = code
        respond(ctx, MANOR_CMD, ManorPB.eManorBuildUpgradeSC, msg)
    end
    local cfg = manorCfg(type)
    local b = st.buildings[type]
    if not cfg or not b then return sc(E_NULL) end
    if num(b.time, 0) > 0 then return sc(E_OPWRONG) end
    local cur = num(b.level, 0)
    local nextCfg = cfg.levels and cfg.levels[cur + 1]
    if not nextCfg then return sc(E_OPWRONG) end
    -- 客户端 ManorUpgradeCostWnd 读的是「当前等级」levelUpReq（用于升到下一级）
    local reqCfg = (cfg.levels and cfg.levels[cur] and cfg.levels[cur].levelUpReq) or {}
    local castleLv = require("logic.castle").getLevel(store, 1)
    if num(reqCfg.castleLevel, 0) > castleLv then return sc(E_INELIG) end
    if not meetsPrestige(store, reqCfg) then return sc(E_INELIG) end
    local rewards = lootRewards(reqCfg.loot)
    if not canPay(store, rewards) then return sc(E_SILVER) end
    local touchedRes = pay(store, rewards)
    local month = num(reqCfg.month, 0)
    if month > 0 then
        b.status = 1
        b.time = (store.user and num(store.user.worldTime, 0)) or 0
        b.time = b.time + month
    else
        b.level = cur + 1
        b.status = 0
        b.time = 0
    end
    pushCurrency(ctx, store, touchedRes)
    sc(E_OK)
    M.pushSyncBuilding(ctx, store, month <= 0 and 1 or 0)
    dirty(ctx)
    print(string.format("[MANORDBG] 建造/升级 type=%d level=%d->%d month=%d", type, cur, month > 0 and cur or cur + 1, month))
end

function M.specialProductReq(ctx, req)
    local store = ctx.store
    local st = M.ensure(store)
    local type = num(req and req.buildType, 0)
    local productId = num(req and req.productId, 0)
    local b = st.buildings[type]
    local cfg = b and manorCfg(type)
    if not b or not cfg or num(b.level, 0) <= 0 then return end
    local okProduct = false
    for _, p in ipairs(cfg.specialProducts or {}) do
        if num(p.id, 0) == productId and num(p.level, 0) <= num(b.level, 0) then okProduct = true; break end
    end
    if not okProduct then return end
    b.specialProductId = productId
    M.pushSyncBuilding(ctx, store, false)
    dirty(ctx)
end

function M.buildTPReq(ctx, req)
    local store = ctx.store
    M.ensure(store)
    store.datas = type(store.datas) == "table" and store.datas or {}
    if num(store.datas[307], 0) > 0 then
        local msg = pbwrap.new("ManorMsg_pb", "BuildTPSC"); msg.result = 1
        respond(ctx, MANOR_CMD, ManorPB.eBuildTPSC, msg)
        return
    end
    local cfg = rawget(_G, "ManorConfig")
    local lootId = type(cfg) == "table" and type(cfg.getTpLoot) == "function" and cfg:getTpLoot() or 0
    local rewards = lootRewards(lootId)
    if not canPay(store, rewards) then return end
    local touchedRes = pay(store, rewards)
    store.datas[307] = 1
    pushCurrency(ctx, store, touchedRes)
    pushDataRefresh(ctx, store)
    local msg = pbwrap.new("ManorMsg_pb", "BuildTPSC"); msg.result = 1
    respond(ctx, MANOR_CMD, ManorPB.eBuildTPSC, msg)
    dirty(ctx)
end

function M.setReducePowerReq(ctx, req)
    local store = ctx.store
    local st = M.ensure(store)
    local value = num(req and req.isReduce, 0) ~= 0 and 1 or 0
    st.reduceLevel = value
    local msg = pbwrap.new("ManorMsg_pb", "SetReducePowerCSC")
    msg.isReduce = value
    respond(ctx, MANOR_CMD, ManorPB.eSetReducePowerCSC, msg)
    dirty(ctx)
end

function M.openFormulationReq(ctx, req)
    local store = ctx.store
    M.ensure(store)
    local msg = pbwrap.new("ManorMsg_pb", "OpenFormulationBuildingSC")
    msg.errCode = E_OK
    M.pushSyncBuilding(ctx, store, false)
    respond(ctx, MANOR_CMD, ManorPB.eOpenFormulationBuildingSC, msg)
    dirty(ctx)
end

local function recipeAllowed(cfg, levelCfg, recipeId)
    for _, id in ipairs(levelCfg and levelCfg.recipeList or {}) do
        if num(id, 0) == recipeId then return true end
    end
    return false
end

function M.setFormulationReq(ctx, req)
    local store = ctx.store
    local st = M.ensure(store)
    local slot = num(req and req.slot, 0)
    local type = num(req and req.buildType, 0)
    local recipeId = num(req and req.id, 0)
    local amount = num(req and req.num, 0)
    local b = st.buildings[type]
    local cfg = b and manorCfg(type)
    if not b or not cfg or num(b.level, 0) <= 0 then return end
    local levelCfg = cfg.levels and cfg.levels[num(b.level, 0)]
    if not levelCfg or not recipeAllowed(cfg, levelCfg, recipeId) then return end
    local recipe = kitchenCfg(recipeId)
    if not recipe or amount <= 0 then return end
    if num(recipe.buildingLv, 0) > num(b.level, 0) then return end
    local maxList = num(levelCfg.maxList, 0)
    if slot < 0 or slot >= maxList then return end
    local old = b.formulations[slot]
    if old and num(old.num, 0) - num(old.totalProductNum, 0) > 0 then
        local oldCfg = kitchenCfg(old.recipeId)
        if oldCfg and oldCfg.groupId ~= recipe.groupId then return end
        amount = amount + num(old.num, 0)
    end
    if amount > num(recipe.maxNum, 9999) then return end
    local costs = lootRewards(recipe.recipeCost)
    if not canPay(store, costs) then return end
    local touchedRes = pay(store, costs)
    local now = (store.user and num(store.user.worldTime, 0)) or 0
    local f = {
        slot = slot, recipeId = recipeId, num = amount, productNum = 0, totalProductNum = 0,
        isPause = 0, startMonth = now, refundNum = 0,
        dueMonth = now + math.max(1, num(recipe.recipeCd, 1)),
    }
    b.formulations[slot] = f
    if num(recipe.recipetype, 1) == 2 then
        local outputs = lootRewards(recipe.output)
        local tr, rec = grantRewards(store, outputs, b.resource)
        b.resource = rec or b.resource
        touchedRes = tr or touchedRes
        f.totalProductNum = amount
        f.productNum = amount
    end
    pushCurrency(ctx, store, touchedRes)
    M.pushSyncBuilding(ctx, store, false)
    dirty(ctx)
    print(string.format("[MANORDBG] 配方 type=%d slot=%d recipe=%d num=%d", type, slot, recipeId, amount))
end

--------------------------------------------------------------------------------
-- 时间推进：建筑完工 + 庄园月度产出 + 配方月产
--------------------------------------------------------------------------------
local function produceOne(store, b, recipe, f)
    local outputs = lootRewards(recipe.output)
    local touched, rec = grantRewards(store, outputs, b.resource)
    b.resource = rec or b.resource
    f.totalProductNum = num(f.totalProductNum, 0) + 1
    f.productNum = f.totalProductNum
    return touched
end

function M.onTimeAdvanced(store, oldTime, newTime, ctx)
    if type(store) ~= "table" then return end
    local st = M.ensure(store)
    oldTime = num(oldTime, 0); newTime = num(newTime, 0)
    if newTime <= oldTime then return end
    local months = math.min(240, newTime - oldTime)
    local touchedRes = false
    local upgraded = false
    for _, type in ipairs(BUILD_TYPES) do
        local b = st.buildings[type]
        if num(b.time, 0) > 0 and newTime >= num(b.time, 0) then
            b.level = num(b.level, 0) + 1
            b.time = 0; b.status = 0
            upgraded = true
        end
    end
    for _ = 1, months do
        for _, type in ipairs(BUILD_TYPES) do
            local b = st.buildings[type]
            local cfg = manorCfg(type)
            if cfg and num(b.level, 0) > 0 then
                local levelCfg = cfg.levels and cfg.levels[num(b.level, 0)]
                if type >= 11 then
                    for _, f in pairs(b.formulations or {}) do
                        if num(f.isPause, 0) == 0 and num(f.totalProductNum, 0) < num(f.num, 0)
                                and num(f.dueMonth, newTime) <= newTime then
                            local recipe = kitchenCfg(f.recipeId)
                            if recipe then touchedRes = produceOne(store, b, recipe, f) or touchedRes end
                            f.dueMonth = num(f.dueMonth, newTime) + math.max(1, num(recipe and recipe.recipeCd, 1))
                        end
                    end
                else
                    local workers = workerCount(store, type)
                    if workers > 0 and levelCfg then
                        local costs = lootRewards(levelCfg.cost)
                        local scaled = {}
                        for _, r in ipairs(costs) do scaled[#scaled + 1] = { type = r.type, id = r.id, num = r.num * workers } end
                        if canPay(store, scaled) then
                            touchedRes = pay(store, scaled) or touchedRes
                            for _, groupId in ipairs(levelCfg.product or {}) do
                                local rewards = lootRewards(groupId)
                                local out = {}
                                for _, r in ipairs(rewards) do out[#out + 1] = { type = r.type, id = r.id, num = r.num * workers } end
                                local tr, rec = grantRewards(store, out, b.resource)
                                b.resource = rec or b.resource
                                touchedRes = tr or touchedRes
                            end
                        end
                    end
                end
            end
        end
    end
    if ctx and type(ctx.respond) == "function" then
        if touchedRes then pushCurrency(ctx, store, touchedRes) end
        M.pushSyncBuilding(ctx, store, upgraded)
    end
end

M.ROUTES = {
    { MANOR_CMD, ManorPB.eManorOpenCS, M.openReq, "庄园开窗 -> ManorOpenSC + SyncBuildingSC" },
    { MANOR_CMD, ManorPB.eManorBuildUpgradeCS, M.buildUpgradeReq, "庄园建造/升级 -> ManorBuildUpgradeSC + SyncBuildingSC" },
    { MANOR_CMD, ManorPB.eManorSpecialProductChangeCS, M.specialProductReq, "庄园特产切换 -> SyncBuildingSC" },
    { MANOR_CMD, ManorPB.eBuildTPCS, M.buildTPReq, "建传送点 -> BuildTPSC + DataRefreshSC" },
    { MANOR_CMD, ManorPB.eSetReducePowerCSC, M.setReducePowerReq, "减产/海盗难度开关 -> SetReducePowerCSC" },
    { MANOR_CMD, ManorPB.eOpenFormulationBuildingCS, M.openFormulationReq, "工坊开窗 -> OpenFormulationBuildingSC + SyncBuildingSC" },
    { MANOR_CMD, ManorPB.eSetFormulationCS, M.setFormulationReq, "工坊配方 -> SyncBuildingSC" },
}

return M
