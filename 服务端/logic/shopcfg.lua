--------------------------------------------------------------------------------
-- shopcfg.lua —— 商店/背包/道具模块共用的配置读取、货币、背包实例、回包助手
--
-- 说明：本模块只读写 ctx.store 与客户端自带的全局配置表（ShopConfig/ResouceConfig/
-- EquipmentConfig/ConstConfig/StatusConfig/PerkConfig 等，真机运行时由客户端
-- app/cfg/allconfigs.dec 注入 _G）；纯 Lua 单测里没有这些全局表，测试脚本可自行
-- 注入同名假表来验证完整路径。
--------------------------------------------------------------------------------
local M = {}

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local P = C.prop

-- REWARD_TYPE（base/global.dec）
M.REWARD_EXP     = 1
M.REWARD_SILVER  = 2
M.REWARD_CRYSTAL = 3
M.REWARD_GOODS   = 4
M.REWARD_RESOUCE = 5

--------------------------------------------------------------------------------
-- 配置读取
--------------------------------------------------------------------------------
function M.cfg(name)
    return rawget(_G, name)
end

function M.row(name, id)
    local c = rawget(_G, name)
    if type(c) == "table" and type(c.get) == "function" then
        local ok, r = pcall(function() return c:get(id) end)
        if ok then return r end
    end
    return nil
end

-- 完整配置是否齐全（决定商店走严格真实路径还是旧的兼容回落路径）
function M.fullRuntime()
    local s, r, e = rawget(_G, "ShopConfig"), rawget(_G, "ResouceConfig"), rawget(_G, "EquipmentConfig")
    return (type(s) == "table" and type(s.get) == "function"
        and type(r) == "table" and type(r.get) == "function"
        and type(e) == "table" and type(e.get) == "function")
end

function M.err(name, default)
    local ok, m = pcall(pbwrap.mod, "ErrCodeDef_pb")
    if ok and type(m) == "table" and type(m[name]) == "number" then
        return m[name]
    end
    return default
end

function M.enum(mod, name, default)
    local ok, m = pcall(pbwrap.mod, mod)
    if ok and type(m) == "table" and type(m[name]) == "number" then
        return m[name]
    end
    return default
end

--------------------------------------------------------------------------------
-- 货币（银币 / 水晶）：props 为准，同时同步 user.silver / user.crystal 供旧代码使用
--------------------------------------------------------------------------------
local function ensureUser(store)
    return require("logic.thing").ensureUser(store)
end

function M.getSilver(store)
    local u = ensureUser(store)
    local v = u.props and tonumber(u.props[P.USER_PROP_SILVER])
    if v == nil then v = tonumber(u.silver) or 0 end
    return v
end

function M.setSilver(store, value)
    local u = ensureUser(store)
    u.props = u.props or {}
    u.props[P.USER_PROP_SILVER] = value
    u.silver = value
    return value
end

function M.getCrystal(store)
    local u = ensureUser(store)
    local v = u.props and tonumber(u.props[P.USER_PROP_CRYSTAL])
    if v == nil then v = tonumber(u.crystal) or 0 end
    return v
end

function M.setCrystal(store, value)
    local u = ensureUser(store)
    u.props = u.props or {}
    u.props[P.USER_PROP_CRYSTAL] = value
    u.crystal = value
    return value
end

function M.brushProp(ctx, uid, propID, value)
    local msg = pbwrap.new("ThingMsg_pb", "ThingBrushPropMsgSC")
    msg.uid = uid or 0
    msg.propID = propID
    msg.valueType = 0        -- 0 = intValue
    msg.intValue = value
    ctx.respond(C.cmd.THING, C.pb.Thing.eBrushPropSC, msg)
    return msg
end

function M.respondShopBuy(ctx, itemId, goods, uid)
    local sc = pbwrap.new("TradeMsg_pb", "ShopBuySC")
    sc.itemId = itemId or 0
    sc.uid = uid or 0
    for _, g in ipairs(goods or {}) do
        local x = sc.goods:add()
        x.type = g.type
        x.id = g.id
        x.count = g.count
        if g.uid then x.uid = g.uid end
    end
    ctx.respond(C.cmd.TRADE, C.pb.Trade.eShopBugCSC, sc)
    return sc
end

--------------------------------------------------------------------------------
-- 商店状态：store.shops["s"..shopId] = { day = 世界时间, bought = { ["i"..itemId] = 已购份数 } }
-- 键统一带字母前缀，避免 JSON 往返后数字字符串键被还原成数字键导致丢失。
--------------------------------------------------------------------------------
function M.boughtKey(itemId) return "i" .. tostring(itemId) end
function M.shopKey(shopId) return "s" .. tostring(shopId) end

function M.shopState(store, shopId, day)
    store.shops = store.shops or {}
    local k = M.shopKey(shopId)
    local st = store.shops[k]
    if type(st) ~= "table" then
        st = { day = tonumber(day) or 0, bought = {} }
        store.shops[k] = st
    end
    st.bought = st.bought or {}
    st.day = tonumber(st.day) or 0
    if day ~= nil and tonumber(day) ~= st.day then
        st.day = tonumber(day)
        st.bought = {}
    end
    return st
end

function M.boughtCount(st, itemId)
    if type(st) ~= "table" or type(st.bought) ~= "table" then return 0 end
    return tonumber(st.bought[M.boughtKey(itemId)]) or 0
end

function M.price(row)
    local crystal = tonumber(row.crystal_prize1) or 0
    if crystal <= 0 then crystal = tonumber(row.crystal_prize) or 0 end
    local silver = tonumber(row.prize) or 0
    if crystal > 0 then silver = 0 end
    return { unitSilver = silver, unitCrystal = crystal }
end

function M.baseStock(row)
    local b = tonumber(row.max_num) or 0
    if b <= 0 then
        b = ((tonumber(row.has_res_num) or 0) == 1) and 1 or 9999
    end
    return b
end

function M.displayStock(row, st)
    local b = M.baseStock(row)
    if (tonumber(row.has_res_num) or 0) == 1 then
        local left = b - M.boughtCount(st, row.id)
        if left < 0 then left = 0 end
        return left
    end
    return b
end

--------------------------------------------------------------------------------
-- 背包实例 uid 分配（与 actors 共用 thingTable uid 空间，取全局最大值 +1）
--------------------------------------------------------------------------------
function M.newThingUid(store)
    store.things = store.things or {}
    local maxUid = 0
    local function scan(t)
        if type(t) ~= "table" then return end
        for k, v in pairs(t) do
            local n
            if type(v) == "table" and type(v.uid) == "number" then n = v.uid
            elseif type(k) == "number" then n = k end
            if n and n > maxUid then maxUid = n end
        end
    end
    scan(store.things)
    scan(store.actors)
    local nextUid = math.max(tonumber(store.nextThingUid) or 0, maxUid, 100000) + 1
    store.nextThingUid = nextUid
    store.nextUid = store.nextUid or {}
    if (tonumber(store.nextUid.thing) or 0) < nextUid then
        store.nextUid.thing = nextUid
    end
    return nextUid
end

return M
