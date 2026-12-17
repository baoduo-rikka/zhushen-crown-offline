--------------------------------------------------------------------------------
-- economy.lua —— 年度资源结算（世界时间每跨 12 个月结算一次）
--
-- 【协议/客户端依据】
--   * 世界时间 1 个月 = 1 个 worldTime 单位；年号 = floor((time - 1) / 12)
--     （客户端 Commonfun.monthToYearMonth / MapTimeView 同源，25 = 第 2 年 1 月）
--   * 银币产出 = 城堡建筑等级行的 output（loot_id）→ LootConfig.rewards → 银币/月，×12 = 银币/年
--     客户端 CastleDetailsWnd.luac:474-495 setResDetails：
--       getSilver(CastleConfig:getCastleLevel(castleLevel).output) * 12
--       （取 LootConfig:get(lootid).rewards 里 type==REWARD_TYPE.RESOUCE(5) 且 id==0 的 num）
--     客户端 CastleResList.luac:46-49：银币行 gen 显示 = data.gen + ResourcePart:getResGen(0) * 12
--     ⇒ 银币不写进 store.resources（见下），只写 user.props[USER_PROP_SILVER]；
--       Part:getResGen(0) 永远是 0，银币年产显示由客户端按 CastleConfig 自己算。
--   * 非银币资源行（store.resources[id]）字段语义（客户端 resourcePart.luac:10-25 /
--     HarvestYearGainWnd.luac:55-110 / CastleResList.luac:40-63）：
--       value            当前数量（加成后显示）
--       gen              您/生产者标记（客户端不消费，仅回显）
--       curYear          本年度累计产出（年度结算时清零）
--       lastYear         上一年度产出总量（跨年时写入；丰收节按它展示）
--       curyearBranch[]  本年度分来源分项
--       lastyearBranch[] 上一年度分来源分项，下标 i 对应 ResourceFromType = i - 1
--                        （from=0 为 eDefault，1=eManor，2=eWorkshop，3=eWorkshopRet）
--   * 产出配置：
--       CastleConfig.castle.levels[level]  -> { output = lootID, food = ..., ... }
--       LootConfig[output].rewards        -> { {type=5, num=月产银, id=0}, ... }
--       行结构见 测试\_refcache\castle_cfg\castle.lua 与 测试\_refcache\cfg\loot.lua：
--         castle lvl 1..23: output=36101..36123, 月产银 5,10,20,40,60,100,150,200,225,250,
--                                  275,300,316,333,350,366,383,400,416,433,450,466,483
--   * 无配置（纯 Lua 单测）时用下面的 FALLBACK_SILVER_MONTHLY 快照（与上表一致）。
--   * 除城堡外，其余建筑（市场/铁匠铺/图书馆/训练所/神庙/炼金房/庄园…）配置里都没有
--     output 字段，原版也没有可抄的年产出 → 材料产出为「自定」保守数值（见 CUSTOM_MATERIALS）。
--
-- 所有配置访问都 rawget(_G, name) + pcall；无配置时安全降级。
--------------------------------------------------------------------------------

local pbwrap = require "logic.pbwrap"
local C      = require "logic.const"

local M = {}

local P = C.prop

M.YEAR_MONTHS     = 12
M.BUILDING_CASTLE = 1          -- castle.BUILDING.CASTLE
M.RES_SILVER      = 0          -- ResourceType.RESOURCE_SILVER_TYPE
M.RES_SANDSTONE   = 14
M.RES_WOOD        = 15
M.RES_GOLD        = 24
M.RES_BASALT      = 101

-- 月产银快照（城堡 lvl 1..23，CastleConfig castle 建筑 output 36101..36123 经 LootConfig 解析）
M.FALLBACK_SILVER_MONTHLY = {
    5, 10, 20, 40, 60, 100, 150, 200, 225, 250,
    275, 300, 316, 333, 350, 366, 383, 400, 416, 433,
    450, 466, 483,
}

-- 自定材料年产（无配置可依，按城堡等级 L 线性；annual = floor(L * num / den)，写在 time-core.md）
M.CUSTOM_MATERIALS = {
    { id = 14,  num = 2, den = 1 },   -- 砂岩  2L/年（L=3 → 6）
    { id = 15,  num = 2, den = 1 },   -- 木材  2L/年（L=3 → 6）
    { id = 101, num = 1, den = 2 },   -- 花钢岩 floor(L/2)/年（L=3 → 1）
    { id = 24,  num = 1, den = 3 },   -- 金刚  floor(L/3)/年（L=3 → 1）
}

local REWARD_TYPE_SILVER  = 2      -- REWARD_TYPE.SILVER（促销/银币直给）
local REWARD_TYPE_RESOUCE = 5      -- REWARD_TYPE.RESOUCE

local function globalCfg(name)
    local v = rawget(_G, name)
    if type(v) == "table" then return v end
    return nil
end

function M.yearIndex(time)
    time = tonumber(time) or 1
    if time < 1 then time = 1 end
    return math.floor((time - 1) / M.YEAR_MONTHS)
end

--------------------------------------------------------------------------------
-- 城堡等级
--------------------------------------------------------------------------------

function M.castleLevel(store)
    if type(store) ~= "table" then return 0 end
    local ok, mod = pcall(require, "logic.castle")
    if ok and type(mod) == "table" and type(mod.getLevel) == "function" then
        local ok2, lv = pcall(mod.getLevel, store, M.BUILDING_CASTLE)
        if ok2 and tonumber(lv) then
            lv = math.floor(tonumber(lv))
            if lv >= 0 then return lv end
        end
    end
    local b = store.castle and store.castle.buildings and store.castle.buildings[M.BUILDING_CASTLE]
    if type(b) == "table" then
        local lv = math.floor(tonumber(b.level) or 0)
        if lv > 0 then return lv end
    end
    return 0
end

--------------------------------------------------------------------------------
-- 配置读取：LootConfig → 产出表
--------------------------------------------------------------------------------

local function addReward(out, t, num, id)
    t = tonumber(t) or 0
    num = tonumber(num) or 0
    id = tonumber(id) or 0
    if num <= 0 then return end
    if t == REWARD_TYPE_SILVER then
        out.silver = out.silver + num
    elseif t == REWARD_TYPE_RESOUCE then
        if id == M.RES_SILVER then
            out.silver = out.silver + num
        else
            out.res[id] = (out.res[id] or 0) + num
        end
    end
end

-- 读 LootConfig 一行 → { silver=月产银, res={[id]=月产} }；读不到返回 nil
local function lootRewards(lootId)
    lootId = tonumber(lootId)
    if not lootId or lootId <= 0 then return nil end
    local lc = globalCfg("LootConfig")
    if not lc then return nil end
    local ok, loot = pcall(function()
        if type(lc.get) == "function" then return lc:get(lootId) end
        local db = rawget(lc, "datebase") or rawget(lc, "database")
        return type(db) == "table" and db[lootId] or nil
    end)
    if not ok or type(loot) ~= "table" then return nil end

    local out = { silver = 0, res = {} }
    local rewards = loot.rewards
    if type(rewards) == "table" and #rewards > 0 then
        for _, r in ipairs(rewards) do
            if type(r) == "table" then addReward(out, r.type, r.num, r.id) end
        end
        return out
    end
    -- 配置未 parse（或 stub 只给了原始 lt* 列）时按原始列读
    local any = false
    for i = 1, 20 do
        local t = tonumber(loot["lt" .. i .. "_type"]) or 0
        if t == 0 then break end
        addReward(out, t, loot["lt" .. i .. "_param1"], loot["lt" .. i .. "_param2"])
        any = true
    end
    if any then return out end
    return nil
end

local function castleLevelRow(level)
    local cc = globalCfg("CastleConfig")
    if not cc then return nil end
    local ok, row = pcall(function()
        if type(cc.getCastleLevel) == "function" then return cc:getCastleLevel(level) end
        local tbl = cc.castleLevel
        if type(tbl) ~= "table" then return nil end
        return tbl[level] or tbl[level - 1]     -- 兼容 parse 后的 0-based 表
    end)
    if ok and type(row) == "table" then return row end
    return nil
end

-- 某城堡等级的配置产出：{ silver=月产银, res={[id]=月产} }；无配置返回 nil
local function configOutput(level)
    local row = castleLevelRow(level)
    if not row then return nil end
    local output = tonumber(row.output) or 0
    if output <= 0 then return { silver = 0, res = {} } end
    return lootRewards(output)
end

--------------------------------------------------------------------------------
-- 产出计算
--------------------------------------------------------------------------------

-- 当前城堡的年度产出
-- @return { level=城堡等级, silver=年产银, silverMonthly=月产银, res={[id]=年产量}, source="config"|"fallback" }
function M.production(store)
    local level = M.castleLevel(store)
    local out = { level = level, silver = 0, silverMonthly = 0, res = {}, source = "fallback" }
    if level <= 0 then return out end

    local monthly
    local cfgOut = configOutput(level)
    if cfgOut then
        out.source = "config"
        monthly = math.floor(tonumber(cfgOut.silver) or 0)
        for id, perMonth in pairs(cfgOut.res or {}) do
            local annual = math.floor((tonumber(perMonth) or 0) * M.YEAR_MONTHS)
            if annual > 0 then out.res[id] = annual end
        end
    else
        local tbl = M.FALLBACK_SILVER_MONTHLY
        if level <= #tbl then monthly = tbl[level] else monthly = tbl[#tbl] end
    end
    out.silverMonthly = monthly or 0
    out.silver = out.silverMonthly * M.YEAR_MONTHS

    -- 配置没给到的材料按「自定」保守公式补
    for _, c in ipairs(M.CUSTOM_MATERIALS) do
        if not out.res[c.id] then
            local annual = math.floor(level * c.num / c.den)
            if annual > 0 then out.res[c.id] = annual end
        end
    end
    return out
end

function M.silverPerMonth(level)
    level = math.floor(tonumber(level) or 0)
    if level <= 0 then return 0 end
    local cfgOut = configOutput(level)
    if cfgOut then return math.floor(tonumber(cfgOut.silver) or 0) end
    local tbl = M.FALLBACK_SILVER_MONTHLY
    if level <= #tbl then return tbl[level] end
    return tbl[#tbl]
end

--------------------------------------------------------------------------------
-- 资源行 / 银币读写 / 推送
--------------------------------------------------------------------------------

local function resRow(store, id)
    store.resources = store.resources or {}
    local cur = store.resources[id]
    if type(cur) ~= "table" then
        local v = tonumber(cur) or 0
        cur = { value = v, gen = 0, lastYear = 0, curYear = 0 }
        store.resources[id] = cur
    end
    cur.value    = tonumber(cur.value) or 0
    cur.gen      = tonumber(cur.gen) or 0
    cur.lastYear = tonumber(cur.lastYear) or 0
    cur.curYear  = tonumber(cur.curYear) or 0
    if type(cur.lastyearBranch) ~= "table" then cur.lastyearBranch = {} end
    if type(cur.curyearBranch) ~= "table" then cur.curyearBranch = {} end
    return cur
end

local function silverOf(store)
    local user = (type(store) == "table" and store.user) or {}
    local props = user.props or {}
    local v = tonumber(props[P.USER_PROP_SILVER])
    if v == nil then v = tonumber(user.silver) end
    return v or 0
end

local function setSilver(store, value)
    store.user = store.user or {}
    local user = store.user
    user.props = user.props or {}
    user.props[P.USER_PROP_SILVER] = value
    user.silver = value
end

local function pushSilver(ctx, uid, value)
    if not (ctx and ctx.respond) then return end
    local msg = pbwrap.new("ThingMsg_pb", "ThingBrushPropMsgSC")
    msg.uid = uid or 0
    msg.propID = P.USER_PROP_SILVER
    msg.valueType = 0
    msg.intValue = value
    ctx.respond(C.cmd.THING, C.pb.Thing.eBrushPropSC, msg)
end

local function pushResources(ctx, store)
    if not (ctx and ctx.respond) then return end
    local okP, part = pcall(require, "logic.part")
    if not (okP and type(part) == "table"
        and type(part.buildResourcePartSC) == "function"
        and type(part.resourceEntries) == "function") then
        return
    end
    local okB, sc = pcall(function()
        return part.buildResourcePartSC(part.resourceEntries(store))
    end)
    if okB and sc then
        ctx.respond(C.cmd.THING, C.pb.Thing.eResourceRefreshSC, sc)
    end
end

--------------------------------------------------------------------------------
-- 年度结算
--------------------------------------------------------------------------------

-- 结算 years 个年度（每个年度 = 12 个月）
-- @param store  存档（store.user.worldTime 已是推进后的值）
-- @param years  正整数
-- @param ctx    可选；有 ctx.respond 时推银币 ThingBrushPropMsgSC(251) 与 eResourceRefreshSC
-- @return settledYears, silverGained
function M.settleYears(store, years, ctx)
    if type(store) ~= "table" then return 0, 0 end
    years = math.floor(tonumber(years) or 0)
    if years <= 0 then return 0, 0 end

    local prod = M.production(store)
    local silverPerYear = math.floor(tonumber(prod.silver) or 0)
    local totalSilver = silverPerYear * years
    local silverGained = 0

    if totalSilver > 0 then
        local after = silverOf(store) + totalSilver
        setSilver(store, after)
        silverGained = totalSilver
    end

    local resChanged = false
    store.resources = store.resources or {}
    for id, perYear in pairs(prod.res) do
        perYear = math.floor(tonumber(perYear) or 0)
        if perYear > 0 then
            local r = resRow(store, id)
            local add = perYear * years
            r.value = r.value + add
            r.gen = perYear                     -- 标记/月产映射用：此处存年产量
            r.lastYear = perYear                -- 上一年度产出总量
            r.curYear = 0                       -- 新年度开始，本年度累计归零
            r.lastyearBranch = { perYear }      -- 下标 1 = ResourceFromType.eDefault(0)
            r.curyearBranch = {}
            resChanged = true
        end
    end

    store.economy = store.economy or {}
    local wt = store.user and tonumber(store.user.worldTime)
    if wt and wt > 0 then
        store.economy.lastSettledYear = M.yearIndex(wt)
    end

    if ctx then
        if silverGained > 0 then
            local uid = (store.user and tonumber(store.user.uid)) or 0
            pushSilver(ctx, uid, silverOf(store))
        end
        if resChanged then
            pushResources(ctx, store)
        end
    end
    if ctx and ctx.store_dirty then ctx.store_dirty() end

    print(string.format("[TIMEDBG] settle %.0f year(s): castleLv=%s silver=+%d(source=%s)",
        years, tostring(prod.level), silverGained, tostring(prod.source)))
    return years, silverGained
end

return M
