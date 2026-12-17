-- logic-alchemy.lua —— 城堡炼金（CastleAlchemyCS 3009/1062 → CastleAlchemySC 1063）
--
-- 覆盖：
--   A. 单批成功：真实扣料、产出入库、ResourceRefreshSC、成就 t30052/t30053、标脏、rng 持久化
--   B. 概率边界：注入种子命中失败 → 0 + failedOutput 回料、无 output
--   C. 多批次 + 多份投入：成本 base×times + extra×num×times、逐批独立判定、结果列表/产出/回料精确
--   D. num 上限（needMax / canBatch 材料上限）与 100% 饱和
--   E. 可选箱产出（type=17 自动选箱，离线规则）
--   F. 非法请求：未知/未解锁/参数/人数/材料/配置缺失/不支持类型 → 负数结果且零改动
--   G. 全失败批次 + 重放（材料耗尽后重复请求不重复发奖）
--   H. 银币顶栏刷新帧、装备产出帧 CreateGoodsSC+PackageAddItemSC
--   I. 存档往返 & 旧档缺 store.alchemy 兼容
--
-- 运行：powershell -NoProfile -ExecutionPolicy Bypass -File 测试/logic-run.ps1 -Filter alchemy

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")
local ok, eq = env.ok, env.eq

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local Store = require "data.store"
local Thing = require "logic.thing"
local alchemy = require "logic.alchemy"

local P = C.prop
local CMD_CASTLE = C.cmd.CASTLE
local CMD_THING = C.cmd.THING
local SUB_CS = C.pb.Castle.eCastleAlchemyCS
local SUB_SC = C.pb.Castle.eCastleAlchemySC
local SUB_BRUSH = C.pb.Thing.eBrushPropSC
local SUB_RES_REFRESH = C.pb.Thing.eResourceRefreshSC
local SUB_CREATE_GOODS = C.pb.Thing.eCreateGoods or 1019
local SUB_PACKAGE_ADD = C.pb.Thing.ePackageAddItemSC
local ERR = alchemy.ERR

--------------------------------------------------------------------------------
-- 配置桩（字段/数值取自解密配置 recipe.lua / loot.lua / castle.lua，
--          19001/19002/19003 为覆盖银币/装备/不支持类型分支的合成夹具）
--------------------------------------------------------------------------------
local RECIPES = {
    [10001] = { id = 10001, clientType = 0, actorNum = 1, baseCost = 301001, basePro = 360000,
                extraCost = 310001, extraPro = 500000, output = 300001, failedOutput = 320001, canBatch = 0 },
    [10002] = { id = 10002, clientType = 0, actorNum = 1, baseCost = 301001, basePro = 360000,
                extraCost = 310002, extraPro = 560000, output = 300001, failedOutput = 320002, canBatch = 0 },
    [15001] = { id = 15001, clientType = 0, actorNum = 2, baseCost = 301003, basePro = 200000,
                extraCost = 315001, extraPro = 500000, output = 300006, failedOutput = 325001, canBatch = 0 },
    [18101] = { id = 18101, clientType = 0, actorNum = 1, baseCost = 0, basePro = 1000000,
                extraCost = 318101, extraPro = 0, output = 300801, failedOutput = 0, canBatch = 1 },
    [18104] = { id = 18104, clientType = 0, actorNum = 1, baseCost = 0, basePro = 1000000,
                extraCost = 318104, extraPro = 0, output = 300804, failedOutput = 0, canBatch = 1 },
    [19001] = { id = 19001, clientType = 1, actorNum = 1, baseCost = 302001, basePro = 1000000,
                extraCost = 0, extraPro = 0, output = 303001, failedOutput = 0, canBatch = 0 },
    [19002] = { id = 19002, clientType = 1, actorNum = 1, baseCost = 302002, basePro = 1000000,
                extraCost = 0, extraPro = 0, output = 707001, failedOutput = 0, canBatch = 0 },
    [19003] = { id = 19003, clientType = 1, actorNum = 1, baseCost = 302002, basePro = 1000000,
                extraCost = 0, extraPro = 0, output = 707003, failedOutput = 0, canBatch = 0 },
}

local LOOT = {
    [301001] = { { type = 5, num = 1, id = 87 } },
    [301002] = { { type = 5, num = 1, id = 88 } },
    [301003] = { { type = 5, num = 1, id = 89 } },
    [310001] = { { type = 5, num = 18, id = 24 }, { type = 5, num = 27, id = 107 },
                 { type = 5, num = 45, id = 110 }, { type = 5, num = 4, id = 123 } },
    [310002] = { { type = 5, num = 17, id = 24 }, { type = 5, num = 25, id = 107 },
                 { type = 5, num = 41, id = 110 }, { type = 5, num = 3, id = 123 } },
    [315001] = { { type = 5, num = 1, id = 24 }, { type = 5, num = 1, id = 107 } },
    [302001] = { { type = 2, num = 100, id = 0 } },
    [302002] = { { type = 5, num = 1, id = 87 } },
    [300001] = { { type = 5, num = 1, id = 98 } },
    [300006] = { { type = 5, num = 1, id = 9003 } },
    [320001] = { { type = 5, num = 4, id = 24 }, { type = 5, num = 6, id = 107 },
                 { type = 5, num = 11, id = 110 }, { type = 5, num = 1, id = 123 } },
    [320002] = { { type = 5, num = 1, id = 24 } },
    [325001] = { { type = 5, num = 1, id = 24 } },
    [318101] = { { type = 5, num = 1, id = 91 }, { type = 5, num = 1, id = 123 } },
    [318104] = { { type = 5, num = 1, id = 453 }, { type = 5, num = 3, id = 123 } },
    [300801] = { { type = 5, num = 1, id = 92 } },
    [300804] = { { type = 17, num = 1, id = 1701026 } },
    [303001] = { { type = 2, num = 50, id = 0 } },
    [707001] = { { type = 4, num = 1, id = 14001 } },
    [707003] = { { type = 8, num = 1, id = 12345 } },
    [63020] = { { type = 5, num = 1, id = 453 } },
    [63021] = { { type = 5, num = 1, id = 455 } },
}
local LOOT_BY_ID = {}
for id, rewards in pairs(LOOT) do LOOT_BY_ID[id] = { id = id, rewards = rewards } end

local ALCHEMY_CFG = {
    logBase = 600,
    levels = {
        [1] = { lvlup = 33500 },                                             -- buildingLv 0 未建
        [2] = { lvlup = 33501, castleLvl = 2, basePro = 0,      recipe = { 10001 } }, -- buildingLv 1
        [3] = { lvlup = 33502, castleLvl = 3, basePro = 100000, recipe = { 10001, 19001, 19002, 19003 } }, -- lv2
        [4] = { lvlup = 33503, castleLvl = 4, basePro = 100000, recipe = { 10002, 15001, 18101, 18104 } }, -- lv3
        [5] = { lvlup = 33504, castleLvl = 5, basePro = 200000, recipe = { 10002, 15001, 18101, 18104 } }, -- lv4
    },
}

_G.RecipeConfig = {
    get = function(self, id) return RECIPES[tonumber(id)] end,
}
_G.LootConfig = {
    get = function(self, id) return LOOT_BY_ID[tonumber(id)] end,
}
_G.CastleConfig = {
    getBuilding = function(self, id)
        if tonumber(id) == 13 then return ALCHEMY_CFG end
        return nil
    end,
    getBuildings = function(self) return { alchemy = ALCHEMY_CFG } end,
}
local BOXES = {
    [1701026] = { id = 1701026, loot = { 63020, 63021 } },
}
_G.OptionalBoxConfig = {
    get = function(self, a, b)
        local id = tonumber(b or a)
        return BOXES[id]
    end,
    boxs = { [17] = BOXES },
}

--------------------------------------------------------------------------------
-- 测试助手
--------------------------------------------------------------------------------
local RNG_MOD, RNG_MUL = 2147483647, 16807
local function lcg(s) return (s * RNG_MUL) % RNG_MOD end
local function randOf(seed) return lcg(seed) / RNG_MOD end
local function findSeed(pred)
    for s = 1, 200000 do
        if pred(s, randOf(s)) then return s end
    end
    error("findSeed: no seed found")
end
local function seqOf(seed, n)
    local t, x = {}, seed
    for i = 1, n do
        x = lcg(x)
        t[i] = x / RNG_MOD
    end
    return t
end
local function makeActor(store, name, occ)
    local a = Thing.createActor(store, {
        kind = "role", name = name,
        props = { [P.CREATURE_PROP_OCCUP] = occ or 521 },
    })
    return a
end

local function newStore(level, opts)
    opts = opts or {}
    local s = Store.newGame()
    s.castle = { name = "寒鸦堡", buildings = { [13] = { level = level or 1, upStartTime = 0 } } }
    s.actorGroups = {}
    Thing.ensureUser(s)
    s.resources = {
        [87] = 10, [88] = 10, [89] = 10,
        [24] = 1000, [107] = 1000, [110] = 1000, [123] = 1000,
        [91] = 100, [92] = 0, [453] = 10, [455] = 5, [98] = 0, [9003] = 0,
    }
    for k, v in pairs(opts.res or {}) do s.resources[k] = v end
    require("logic.shopcfg").setSilver(s, opts.silver or 1000)
    require("logic.shopcfg").setCrystal(s, opts.crystal or 500)
    local a = makeActor(s, "炼金术士甲", 521)
    s.actorGroups[13] = { name = "炼金工坊", actors = { a.props[P.ACTOR_PROP_ACTORID] } }
    s.alchemy = { version = 1, rngState = opts.seed or alchemy.DEFAULT_RNG_STATE }
    s.user.worldTime = 25
    s.user.props[P.USER_PROP_TIME] = 25
    return s, a
end

local function newCtx(store)
    local ctx = { role = "game", store = store, frames = {}, dirty = 0 }
    ctx.respond = function(cmd, sub, msg)
        ctx.frames[#ctx.frames + 1] = { cmd = cmd, sub = sub, msg = msg }
    end
    ctx.store_dirty = function() ctx.dirty = ctx.dirty + 1 end
    return ctx
end

local function framesOf(ctx, cmd, sub)
    local out = {}
    for _, f in ipairs(ctx.frames) do
        if f.cmd == cmd and (sub == nil or f.sub == sub) then out[#out + 1] = f end
    end
    return out
end
local function frameOf(ctx, cmd, sub)
    return framesOf(ctx, cmd, sub)[1]
end
local function resOf(s, id)
    local r = s.resources[id]
    if type(r) == "table" then return r.value or 0 end
    return r or 0
end

--------------------------------------------------------------------------------
env.section("0. 协议：路由/字段/编解码（CastleMsg 3009 / 1062→1063）")
--------------------------------------------------------------------------------
do
    env.eq(CMD_CASTLE, 3009, "cmd=eCastleMsg=3009")
    env.eq(SUB_CS, 1062, "请求 sub=eCastleAlchemyCS=1062")
    env.eq(SUB_SC, 1063, "回包 sub=eCastleAlchemySC=1063")
    env.eq(#alchemy.ROUTES, 1, "M.ROUTES 导出 1 条路由")
    env.eq(alchemy.ROUTES[1][1], CMD_CASTLE, "路由 cmd 正确")
    env.eq(alchemy.ROUTES[1][2], SUB_CS, "路由 sub 正确")
    env.eq(alchemy.ROUTES[1][3], alchemy.alchemyReq, "路由 handler 正确")

    local Logic = require "logic.init"
    env.eq(Logic.requestClassName(CMD_CASTLE, SUB_CS), "CastleAlchemyCS",
        "请求类反查 CastleAlchemyCS（无需 CLASS_OVERRIDE）")

    local sc = pbwrap.new("CastlelMsg_pb", "CastleAlchemySC")
    sc.result:append(1)
    sc.result:append(0)
    sc.result:append(-3)
    sc.id = 10001
    sc.num = 2
    local back = pbwrap.decode("CastlelMsg_pb", "CastleAlchemySC", pbwrap.encode(sc))
    env.eq(#back.result, 3, "repeated result 编解码保留 3 项")
    env.eq(back.result[1], 1, "result[1]=1")
    env.eq(back.result[2], 0, "result[2]=0")
    env.eq(back.result[3], -3, "result[3]=-3（负数拒绝码）")
    env.eq(back.id, 10001, "id 回显")
    env.eq(back.num, 2, "num 回显")
end

--------------------------------------------------------------------------------
env.section("A. 单批成功：扣料 / 产出 / 帧 / 成就 / rng 持久化")
--------------------------------------------------------------------------------
do
    local seed = findSeed(function(_, r) return r < 0.2 end)
    local s = newStore(1, { seed = seed })
    local ctx = newCtx(s)
    alchemy.alchemyReq(ctx, { id = 10001, num = 1, times = 1 })

    local f = frameOf(ctx, CMD_CASTLE, SUB_SC)
    env.ok(f ~= nil, "回 CastleAlchemySC 帧")
    env.eq(f.msg.id, 10001, "SC.id=10001")
    env.eq(f.msg.num, 1, "SC.num=1")
    env.eq(#f.msg.result, 1, "单批 result 长度 1")
    env.eq(f.msg.result[1], 1, "命中成功种子 → result[1]=1")

    env.eq(resOf(s, 87), 9, "扣 baseCost：资源87 10→9")
    env.eq(resOf(s, 24), 982, "扣 extraCost：资源24 1000-18=982")
    env.eq(resOf(s, 107), 973, "扣 extraCost：资源107 1000-27=973")
    env.eq(resOf(s, 110), 955, "扣 extraCost：资源110 1000-45=955")
    env.eq(resOf(s, 123), 996, "扣 extraCost：资源123 1000-4=996")
    env.eq(resOf(s, 98), 1, "产出：资源98 +1")
    env.eq(require("logic.shopcfg").getSilver(s), 1000, "银币不变")

    env.ok(ctx.dirty >= 1, "ctx.store_dirty 被调用（含成就 recordEvent 的 markDirty）")
    env.ok(frameOf(ctx, CMD_THING, SUB_RES_REFRESH) ~= nil, "推 ResourceRefreshSC 刷新资源栏")
    env.ok(frameOf(ctx, CMD_THING, SUB_BRUSH) == nil, "银币/水晶未变不发 brush 帧")
    env.eq(frameOf(ctx, CMD_THING, SUB_RES_REFRESH).msg.res ~= nil, true, "ResourceRefreshSC.res 存在")

    local rf = frameOf(ctx, CMD_THING, SUB_RES_REFRESH).msg
    local got98 = false
    for _, r in ipairs(rf.res) do if r.id == 98 and r.value == 1 then got98 = true end end
    env.ok(got98, "ResourceRefreshSC 中资源98=1")

    env.eq(s.alchemy.rngState, lcg(seed), "rngState 推进并持久化到 store")
    env.eq(s.alchemy.total, 1, "alchemy.total 累计 1 批")
    env.eq(s.alchemy.success, 1, "alchemy.success 累计 1 批")
    env.eq(s.achievement and s.achievement.counters and s.achievement.counters.t30052, 1,
        "成就 t30052 炼金成功次数 +1")
    env.eq(s.achievement and s.achievement.counters and s.achievement.counters.t30053, 1,
        "成就 t30053 炼金术师人数（occ=521）计 1")

    -- 真实帧可编码
    local okEnc = pcall(pbwrap.encode, f.msg)
    env.ok(okEnc, "CastleAlchemySC 可被 pbwrap.encode 序列化")
end

--------------------------------------------------------------------------------
env.section("B. 概率边界：注入失败种子 → result=0 + failedOutput 回料")
--------------------------------------------------------------------------------
do
    local seed = findSeed(function(_, r) return r > 0.8 end)
    local s = newStore(1, { seed = seed })
    local ctx = newCtx(s)
    alchemy.alchemyReq(ctx, { id = 10001, num = 1, times = 1 })

    local m = frameOf(ctx, CMD_CASTLE, SUB_SC).msg
    env.eq(#m.result, 1, "失败单批 result 长度 1")
    env.eq(m.result[1], 0, "未命中概率 → result[1]=0（失败）")
    env.eq(resOf(s, 98), 0, "失败不产出 output 资源98")
    env.eq(resOf(s, 87), 9, "失败仍扣 baseCost 87：10→9")
    env.eq(resOf(s, 24), 1000 - 18 + 4, "失败返还 failedOutput：24 -18+4")
    env.eq(resOf(s, 107), 1000 - 27 + 6, "失败返还 failedOutput：107 -27+6")
    env.eq(resOf(s, 110), 1000 - 45 + 11, "失败返还 failedOutput：110 -45+11")
    env.eq(resOf(s, 123), 1000 - 4 + 1, "失败返还 failedOutput：123 -4+1")
    env.ok(frameOf(ctx, CMD_THING, SUB_RES_REFRESH) ~= nil, "失败也推资源刷新")
    env.eq(s.achievement and s.achievement.counters and s.achievement.counters.t30052 or 0, 0,
        "失败批不计入成就 t30052")
    env.eq(s.alchemy.success, 0, "alchemy.success 不增加")
end

--------------------------------------------------------------------------------
env.section("C. 多批次 + 多份投入：逐批独立判定 / 成本与产出精确")
--------------------------------------------------------------------------------
do
    local s = newStore(1, { res = { [87] = 100, [24] = 5000, [107] = 5000, [110] = 5000, [123] = 5000 } })
    -- 先算 p，并找一个 3 批里既有成功又有失败的确定种子
    local p = alchemy.successProb(s, RECIPES[10001], ALCHEMY_CFG.levels[2], ALCHEMY_CFG, 2, 1)
    env.ok(p > 0.55 and p < 0.65, string.format("itemNum=2 成功率约 0.598，实际 %.4f", p))
    local seed, seq, k0
    for cand = 1, 200000 do
        local t = seqOf(cand, 3)
        local k = 0
        for i = 1, 3 do if t[i] < p then k = k + 1 end end
        if k == 1 or k == 2 then seed, seq, k0 = cand, t, k break end
    end
    env.ok(seed ~= nil, "找到 3 批中 1~2 次成功的确定种子")
    s.alchemy.rngState = seed
    local ctx = newCtx(s)
    alchemy.alchemyReq(ctx, { id = 10001, num = 2, times = 3 })

    local m = frameOf(ctx, CMD_CASTLE, SUB_SC).msg
    env.eq(#m.result, 3, "3 批 → result 长度 3")
    local k = 0
    for i = 1, 3 do
        local exp = seq[i] < p and 1 or 0
        env.eq(m.result[i], exp, "第 " .. i .. " 批结果与种子推演一致")
        if exp == 1 then k = k + 1 end
    end
    env.eq(k, k0, "成功批计数一致")
    env.eq(m.num, 2, "SC.num 回显 itemNum=2")
    env.eq(resOf(s, 87), 100 - 3, "baseCost×times：87 100-3=97")
    env.eq(resOf(s, 24), 5000 - 18 * 2 * 3 + 4 * 2 * (3 - k), "24 成本×num×times + 失败回料×num")
    env.eq(resOf(s, 107), 5000 - 27 * 2 * 3 + 6 * 2 * (3 - k), "107 成本/回料精确")
    env.eq(resOf(s, 110), 5000 - 45 * 2 * 3 + 11 * 2 * (3 - k), "110 成本/回料精确")
    env.eq(resOf(s, 123), 5000 - 4 * 2 * 3 + 1 * 2 * (3 - k), "123 成本/回料精确")
    env.eq(resOf(s, 98), 2 * k, "成功批 output×num：98 = 2×成功批数")
    env.eq(s.alchemy.rngState, lcg(lcg(lcg(seed))), "rngState 推进 3 次")
    env.eq(s.alchemy.total, 3, "alchemy.total += 3")
    env.eq(s.alchemy.success, k, "alchemy.success += 成功批数")
    env.eq(s.achievement.counters.t30052, k, "成就 t30052 += 成功批数")
end

--------------------------------------------------------------------------------
env.section("D. num 上限 / 100% 饱和 / canBatch 规则")
--------------------------------------------------------------------------------
do
    -- 10001 在 lvl1 groupCount=1：basePro≈0.399, extraPro=0.5 → needMax=5
    local s = newStore(1, { res = { [87] = 50, [24] = 5000, [107] = 5000, [110] = 5000, [123] = 5000 } })
    local maxn = alchemy.maxItemNum(s, RECIPES[10001], ALCHEMY_CFG.levels[2], ALCHEMY_CFG, 1)
    env.eq(maxn, 5, "10001 最大投入份数 needMax=5")

    local rngBefore = alchemy.getRngState(s)
    local ctx1 = newCtx(s)
    alchemy.alchemyReq(ctx1, { id = 10001, num = 6, times = 1 })
    local m1 = frameOf(ctx1, CMD_CASTLE, SUB_SC).msg
    env.eq(m1.result[1], ERR.BAD_PARAM, "num=6 超上限 → BAD_PARAM(-3)")
    env.eq(resOf(s, 87), 50, "超上限不扣料")
    env.eq(alchemy.getRngState(s), rngBefore, "超上限不推进 rng")
    env.eq(ctx1.dirty, 0, "超上限不标脏")

    -- num=5 时 p>1 → 必定成功
    s.alchemy.rngState = findSeed(function(_, r) return r > 0.95 end) -- 极差种子也应成功
    local ctx2 = newCtx(s)
    alchemy.alchemyReq(ctx2, { id = 10001, num = 5, times = 1 })
    local m2 = frameOf(ctx2, CMD_CASTLE, SUB_SC).msg
    env.eq(m2.result[1], 1, "num=5 概率饱和到 100% → 必成功")
    env.eq(resOf(s, 98), 5, "成功产出 98×num=5")
    env.eq(resOf(s, 87), 49, "baseCost 仍只×1 批")
    env.eq(resOf(s, 24), 5000 - 18 * 5, "extraCost×num：24 5000-90=4910")

    -- canBatch=1 的 18101：批次数只能 1，num 上限受 extraCost 材料限制
    local s2 = newStore(3, { res = { [91] = 3, [123] = 100, [92] = 0 } })
    local max2 = alchemy.maxItemNum(s2, RECIPES[18101], ALCHEMY_CFG.levels[4], ALCHEMY_CFG, 1)
    env.eq(max2, 3, "18101 canBatch 上限由 extraCost 材料决定 =3")

    local rBefore2 = alchemy.getRngState(s2)
    local c1 = newCtx(s2)
    alchemy.alchemyReq(c1, { id = 18101, num = 1, times = 2 })
    env.eq(frameOf(c1, CMD_CASTLE, SUB_SC).msg.result[1], ERR.BAD_PARAM, "canBatch 配方 times=2 拒绝")
    env.eq(resOf(s2, 91), 3, "拒绝不扣料")
    env.eq(alchemy.getRngState(s2), rBefore2, "拒绝不推进 rng")

    local c2 = newCtx(s2)
    alchemy.alchemyReq(c2, { id = 18101, num = 4, times = 1 })
    env.eq(frameOf(c2, CMD_CASTLE, SUB_SC).msg.result[1], ERR.BAD_PARAM, "num=4 超 canBatch 材料上限 =3 拒绝")
    env.eq(resOf(s2, 91), 3, "超上限不扣料")

    local c3 = newCtx(s2)
    alchemy.alchemyReq(c3, { id = 18101, num = 3, times = 1 })
    local m3 = frameOf(c3, CMD_CASTLE, SUB_SC).msg
    env.eq(m3.result[1], 1, "18101 num=3 必成功")
    env.eq(resOf(s2, 91), 0, "扣 91×3 → 0")
    env.eq(resOf(s2, 123), 100 - 3, "扣 123×3 → 97")
    env.eq(resOf(s2, 92), 3, "产出 300801 资源92 × num=3")
end

--------------------------------------------------------------------------------
env.section("E. 可选箱产出（type=17）：离线自动选箱")
--------------------------------------------------------------------------------
do
    local seed = findSeed(function(_, r) return r < 0.2 end) -- 选第一个选项 63020(453)
    local s = newStore(3, { seed = seed, res = { [91] = 100, [123] = 1000, [453] = 10, [455] = 5 } })
    local beforeSum = resOf(s, 453) + resOf(s, 455)
    local ctx = newCtx(s)
    alchemy.alchemyReq(ctx, { id = 18104, num = 1, times = 1 })
    local m = frameOf(ctx, CMD_CASTLE, SUB_SC).msg
    env.eq(m.result[1], 1, "18104 必成功")
    env.eq(resOf(s, 453) + resOf(s, 455), beforeSum, "扣 extraCost 453×1 + 开箱得 1 件：453+455 总和不变(=15)")
    env.eq(resOf(s, 453), 10, "小随机数选首项 63020：扣453×1 再得453×1 → 仍为10")
    env.eq(resOf(s, 455), 5, "未选中的 455 不变")
    env.eq(resOf(s, 123), 1000 - 3, "扣 extraCost 123×3")
    env.ok(frameOf(ctx, CMD_THING, SUB_RES_REFRESH) ~= nil, "可选箱产出后推资源刷新")
end

--------------------------------------------------------------------------------
env.section("F. 非法请求：负结果码 + 零改动")
--------------------------------------------------------------------------------
do
    local s = newStore(1)
    local function snapshot()
        return { r87 = resOf(s, 87), r24 = resOf(s, 24), r98 = resOf(s, 98),
                 silver = require("logic.shopcfg").getSilver(s),
                 rng = alchemy.getRngState(s) }
    end
    local function unchanged(snap, msg)
        env.eq(resOf(s, 87), snap.r87, msg .. "：资源87不变")
        env.eq(resOf(s, 24), snap.r24, msg .. "：资源24不变")
        env.eq(resOf(s, 98), snap.r98, msg .. "：资源98不变")
        env.eq(require("logic.shopcfg").getSilver(s), snap.silver, msg .. "：银币不变")
        env.eq(alchemy.getRngState(s), snap.rng, msg .. "：rngState不变")
    end
    local function call(req)
        local snap = snapshot()
        local ctx = newCtx(s)
        alchemy.alchemyReq(ctx, req)
        local m = frameOf(ctx, CMD_CASTLE, SUB_SC).msg
        return m, ctx, snap
    end

    local m, ctx, snap = call({ id = 99999, num = 1, times = 1 })
    env.eq(m.result[1], ERR.UNKNOWN_RECIPE, "未知配方 → -1")
    env.eq(ctx.dirty, 0, "未知配方不标脏")
    env.ok(frameOf(ctx, CMD_THING, SUB_RES_REFRESH) == nil, "拒绝不发资源刷新帧")
    unchanged(snap, "未知配方")

    m, ctx, snap = call({ id = 18101, num = 1, times = 1 })
    env.eq(m.result[1], ERR.LOCKED, "lvl1 未解锁的 18101 → -2")
    unchanged(snap, "未解锁")

    -- 未建炼金工坊（buildingLv=0）
    s.castle.buildings[13] = { level = 0, upStartTime = 0 }
    m, ctx, snap = call({ id = 10001, num = 1, times = 1 })
    env.eq(m.result[1], ERR.LOCKED, "建筑 lv0 → -2 未解锁")
    unchanged(snap, "建筑 lv0")
    s.castle.buildings[13] = { level = 1, upStartTime = 0 }

    -- 参数非法
    for _, case in ipairs({
        { req = { id = 10001, num = 0, times = 1 }, name = "num=0" },
        { req = { id = 10001, num = -1, times = 1 }, name = "num=-1" },
        { req = { id = 10001, num = 1.5, times = 1 }, name = "num=1.5" },
        { req = { id = 10001, num = 1, times = 0 }, name = "times=0" },
        { req = { id = 10001, num = 1, times = 11 }, name = "times=11" },
        { req = { id = 10001, num = 1, times = 1.5 }, name = "times=1.5" },
    }) do
        m, ctx, snap = call(case.req)
        env.eq(m.result[1], ERR.BAD_PARAM, case.name .. " → -3")
        unchanged(snap, case.name)
    end

    -- 炼金队伍人数不足
    s.actorGroups[13] = { name = "空", actors = { 0, 0 } }
    m, ctx, snap = call({ id = 10001, num = 1, times = 1 })
    env.eq(m.result[1], ERR.ACTORS, "炼金队伍 0 人 → -5")
    unchanged(snap, "人数不足")

    -- actorNum=2 的 15001：1 人拒绝，2 人通过
    local s3 = newStore(3, { res = { [89] = 5, [24] = 100, [107] = 100, [9003] = 0 } })
    local c3 = newCtx(s3)
    alchemy.alchemyReq(c3, { id = 15001, num = 1, times = 1 })
    env.eq(frameOf(c3, CMD_CASTLE, SUB_SC).msg.result[1], ERR.ACTORS, "15001 需要 2 人，只有 1 人 → -5")
    env.eq(resOf(s3, 89), 5, "人数不足不扣料")
    local a2 = makeActor(s3, "炼金术士乙", 9521)
    local g3 = s3.actorGroups[13]
    g3.actors[#g3.actors + 1] = a2.props[P.ACTOR_PROP_ACTORID]
    env.eq(alchemy.alchemyGroupCount(s3), 2, "队伍加入第 2 人后 groupCount=2")
    s3.alchemy.rngState = findSeed(function(_, r) return r < 0.2 end)
    local c4 = newCtx(s3)
    alchemy.alchemyReq(c4, { id = 15001, num = 1, times = 1 })
    local m4 = frameOf(c4, CMD_CASTLE, SUB_SC).msg
    env.eq(m4.result[1], 1, "2 人满足 actorNum=2 → 成功")
    env.eq(resOf(s3, 89), 4, "成功扣 89×1")
    env.eq(resOf(s3, 9003), 1, "产出资源 9003×1")

    -- 材料不足：base 不足 / extra 不足，都不扣任何料
    local s4 = newStore(1, { res = { [87] = 0 } })
    local c5 = newCtx(s4)
    alchemy.alchemyReq(c5, { id = 10001, num = 1, times = 1 })
    env.eq(frameOf(c5, CMD_CASTLE, SUB_SC).msg.result[1], ERR.MATERIALS, "87=0 → -4 材料不足")
    env.eq(resOf(s4, 24), 1000, "材料不足不扣 extra 材料")
    env.eq(resOf(s4, 98), 0, "材料不足不产出")
    env.eq(c5.dirty, 0, "材料不足不标脏")

    local s5 = newStore(1, { res = { [24] = 5 } })
    local c6 = newCtx(s5)
    alchemy.alchemyReq(c6, { id = 10001, num = 1, times = 1 })
    env.eq(frameOf(c6, CMD_CASTLE, SUB_SC).msg.result[1], ERR.MATERIALS, "24=5<18 → -4 材料不足")
    env.eq(resOf(s5, 87), 10, "材料不足不部分扣 base 材料")
    env.eq(resOf(s5, 107), 1000, "材料不足不部分扣其他 extra 材料")

    -- 配置缺失：先恢复合法炼金队伍，不抛错、拒绝、不扣料
    local fixA = makeActor(s, "修复队员", 521)
    s.actorGroups[13] = { name = "炼金工坊", actors = { fixA.props[P.ACTOR_PROP_ACTORID] } }
    local savedLoot = _G.LootConfig
    _G.LootConfig = nil
    local c7 = newCtx(s)
    local okP = pcall(alchemy.alchemyReq, c7, { id = 10001, num = 1, times = 1 })
    env.ok(okP, "LootConfig 缺失不抛错")
    env.eq(frameOf(c7, CMD_CASTLE, SUB_SC).msg.result[1], ERR.CONFIG, "LootConfig 缺失 → -7")
    unchanged(snapshot(), "LootConfig缺失")
    _G.LootConfig = savedLoot

    local savedRecipe = _G.RecipeConfig
    _G.RecipeConfig = nil
    local c8 = newCtx(s)
    local okP2 = pcall(alchemy.alchemyReq, c8, { id = 10001, num = 1, times = 1 })
    env.ok(okP2, "RecipeConfig 缺失不抛错")
    env.eq(frameOf(c8, CMD_CASTLE, SUB_SC).msg.result[1], ERR.UNKNOWN_RECIPE, "RecipeConfig 缺失 → -1")
    _G.RecipeConfig = savedRecipe

    -- 不支持的奖励类型 type=8
    local s6 = newStore(2)
    local c9 = newCtx(s6)
    alchemy.alchemyReq(c9, { id = 19003, num = 1, times = 1 })
    env.eq(frameOf(c9, CMD_CASTLE, SUB_SC).msg.result[1], ERR.UNSUPPORTED, "type=8 奖励不支持 → -6")
    env.eq(resOf(s6, 87), 10, "不支持的奖励类型不扣料")
end

--------------------------------------------------------------------------------
env.section("G. 全失败批次 + 重放幂等（不重复发奖）")
--------------------------------------------------------------------------------
do
    -- 找 2 次都失败的种子（p≈0.399）
    local seed
    for cand = 1, 200000 do
        local t = seqOf(cand, 2)
        if t[1] > 0.8 and t[2] > 0.8 then seed = cand break end
    end
    env.ok(seed ~= nil, "找到连续两次失败的种子")
    local s = newStore(1, { seed = seed, res = { [87] = 2 } })
    local ctx = newCtx(s)
    alchemy.alchemyReq(ctx, { id = 10001, num = 1, times = 2 })

    local m = frameOf(ctx, CMD_CASTLE, SUB_SC).msg
    env.eq(#m.result, 2, "全失败 2 批 result 长度 2")
    env.eq(m.result[1], 0, "第 1 批失败 =0")
    env.eq(m.result[2], 0, "第 2 批失败 =0")
    env.eq(resOf(s, 87), 0, "baseCost×2：87 2→0")
    env.eq(resOf(s, 98), 0, "无任何 output 产出")
    env.eq(resOf(s, 24), 1000 - 18 * 2 + 4 * 2, "失败回料按批×num 累计：24 -36+8=972")
    env.eq(resOf(s, 107), 1000 - 27 * 2 + 6 * 2, "107 -54+12=958")
    env.eq(s.achievement and s.achievement.counters and s.achievement.counters.t30052 or 0, 0,
        "全失败不计 t30052")
    local rngAfter = alchemy.getRngState(s)
    local dirtyAfter = ctx.dirty

    local ctx2 = newCtx(s)
    alchemy.alchemyReq(ctx2, { id = 10001, num = 1, times = 2 })
    local m2 = frameOf(ctx2, CMD_CASTLE, SUB_SC).msg
    env.eq(m2.result[1], ERR.MATERIALS, "材料耗尽后重放同一请求 → -4")
    env.eq(resOf(s, 87), 0, "重放不扣料（仍为 0）")
    env.eq(resOf(s, 98), 0, "重放不重复发奖")
    env.eq(resOf(s, 24), 1000 - 18 * 2 + 4 * 2, "重放不重复返 failedOutput")
    env.eq(alchemy.getRngState(s), rngAfter, "重放拒绝不推进 rng")
    env.eq(ctx2.dirty, 0, "重放拒绝不标脏（总脏计数仍为 " .. tostring(dirtyAfter) .. "）")
    env.eq(#framesOf(ctx2, CMD_CASTLE, SUB_SC), 1, "重放只回 1 帧错误结果")
    env.ok(#framesOf(ctx2, CMD_THING) == 0, "重放拒绝不发任何 Thing 刷新帧")
end

--------------------------------------------------------------------------------
env.section("H. 银币顶栏刷新帧 & 装备产出帧")
--------------------------------------------------------------------------------
do
    local s = newStore(2, { silver = 1000, seed = findSeed(function(_, r) return r < 0.2 end) })
    local ctx = newCtx(s)
    alchemy.alchemyReq(ctx, { id = 19001, num = 1, times = 1 })
    local m = frameOf(ctx, CMD_CASTLE, SUB_SC).msg
    env.eq(m.result[1], 1, "19001 银币配方成功")
    env.eq(require("logic.shopcfg").getSilver(s), 1000 - 100 + 50, "银币 -100 +50 = 950")
    local bf = frameOf(ctx, CMD_THING, SUB_BRUSH)
    env.ok(bf ~= nil, "银币变动推 ThingBrushPropMsgSC")
    env.eq(bf.msg.propID, P.USER_PROP_SILVER, "brush propID=USER_PROP_SILVER(245)")
    env.eq(bf.msg.valueType, 0, "brush valueType=0(int)")
    env.eq(bf.msg.intValue, 950, "brush intValue=950 与最终银币一致")
    env.ok(frameOf(ctx, CMD_THING, SUB_RES_REFRESH) ~= nil, "银币配方仍推资源刷新")

    -- type=4 装备产出：store.things 实例 + CreateGoodsSC(1019) + PackageAddItemSC(1028)
    local s2 = newStore(2, { seed = findSeed(function(_, r) return r < 0.2 end) })
    local beforeThings = 0
    for _ in pairs(s2.things or {}) do beforeThings = beforeThings + 1 end
    local c2 = newCtx(s2)
    alchemy.alchemyReq(c2, { id = 19002, num = 1, times = 1 })
    local m2 = frameOf(c2, CMD_CASTLE, SUB_SC).msg
    env.eq(m2.result[1], 1, "19002 装备产出配方成功")
    local afterThings, newUid = 0, nil
    for uid, t in pairs(s2.things or {}) do
        afterThings = afterThings + 1
        if type(t) == "table" and t.goodsId == 14001 then newUid = uid end
    end
    env.eq(afterThings, beforeThings + 1, "store.things 新增 1 个装备实例")
    env.ok(newUid ~= nil, "新装备 goodsId=14001")
    env.eq(s2.things[newUid].kind, "goods", "实例 kind=goods")
    env.eq(s2.things[newUid].count, 1, "实例 count=1")
    local cg = frameOf(c2, CMD_THING, SUB_CREATE_GOODS)
    env.ok(cg ~= nil, "推 CreateGoodsSC(1019)")
    env.eq(cg.msg.uid, newUid, "CreateGoodsSC.uid=新实例 uid")
    env.eq(cg.msg.goodsId, 14001, "CreateGoodsSC.goodsId=14001")
    env.eq(cg.msg.num, 1, "CreateGoodsSC.num=1")
    local pa = frameOf(c2, CMD_THING, SUB_PACKAGE_ADD)
    env.ok(pa ~= nil, "推 PackageAddItemSC(1028)")
    env.eq(pa.msg.items[1], newUid, "PackageAddItemSC.items[1]=新实例 uid")
end

--------------------------------------------------------------------------------
env.section("I. 存档往返 / 旧档兼容 / ensureAlchemistGroup 辅助")
--------------------------------------------------------------------------------
do
    local seed = findSeed(function(_, r) return r < 0.2 end)
    local s = newStore(1, { seed = seed })
    local ctx = newCtx(s)
    alchemy.alchemyReq(ctx, { id = 10001, num = 1, times = 1 })
    local rngAfter = alchemy.getRngState(s)
    local text = Store.encode(s)
    local back = Store.restoreNumericKeys(Store.decode(text), 0)
    env.eq(back.alchemy.rngState, rngAfter, "存档往返保留 alchemy.rngState")
    env.eq(back.alchemy.total, 1, "存档往返保留 total")
    env.eq(resOf(back, 98), 1, "存档往返保留产出资源98")
    env.eq(resOf(back, 87), 9, "存档往返保留扣料结果")
    env.eq(back.achievement.counters.t30052, 1, "存档往返保留成就计数")

    -- 旧档（无 store.alchemy / achievement）：自动补默认 rngState，不抛错
    local old = newStore(1, { res = { [87] = 10, [24] = 1000, [107] = 1000, [110] = 1000, [123] = 1000, [98] = 0 } })
    old.alchemy = nil
    old.achievement = nil
    env.eq(alchemy.getRngState(old), alchemy.DEFAULT_RNG_STATE, "旧档无 alchemy → 默认 rngState")
    local cOld = newCtx(old)
    alchemy.alchemyReq(cOld, { id = 10001, num = 1, times = 1 })
    env.ok(type(old.alchemy) == "table" and old.alchemy.rngState ~= alchemy.DEFAULT_RNG_STATE,
        "旧档首次请求后持久化新 rngState")
    env.eq(old.alchemy.total, 1, "旧档首次请求累计 total=1")

    -- ensureAlchemistGroup：空队伍时补入 1 名角色（仅写 actorGroups[13]）
    local s2 = Store.newGame()
    Thing.ensureUser(s2)
    local a = makeActor(s2, "角色甲", 99)
    local g = alchemy.ensureAlchemistGroup(s2, 1)
    env.eq(alchemy.alchemyGroupCount(s2), 1, "ensureAlchemistGroup 补足 1 人")
    env.eq(g.actors[1], a.props[P.ACTOR_PROP_ACTORID], "成员为 ACTOR_PROP_ACTORID")
    env.eq(s2.actorGroups[13].name, alchemy.DEFAULT_GROUP_NAME, "组名=炼金工坊")
end

local code = env.finish("v6 炼金：CastleAlchemyCS 扣料/概率逐批/产出/帧/持久化")
os.exit(code)
