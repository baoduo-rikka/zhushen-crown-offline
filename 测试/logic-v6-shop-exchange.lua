-- logic-v6-shop-exchange.lua —— 资源兑换商店（ShopConfig.type=2 RESOUCE_TRANSFER）与商店分窗类型
--
-- 覆盖：
--   A. ShopOpenSC.type 归类：交易节(2) / 杂货铺(1) / 声望商店(4)
--   B. type=2 行用 ResourcetransferConfig 过滤（缺配置/掉落类隐藏）
--   C. 兑换购买：扣 res1..res4 × num，产 targetres × targetnum；targetres=0 发银币
--   D. 材料不足 / 超库存 / 超限购 / 非法数量 → 空 goods，不扣料
--   E. 金币(id=1) 与银币镜像同步 + 顶栏 brush；ResourceRefreshSC 刷新
--   F. 存档往返后当日限购与库存保持
--
-- 运行：powershell -NoProfile -ExecutionPolicy Bypass -File 测试/logic-run.ps1 -Filter v6-shop

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")
local ok, eq = env.ok, env.eq

local SCR = {
    -- id = { targetres, targetnum, res1..4, num1..4, targetloot=0, loot=0 }
    [130111] = { targetres = 11, targetnum = 3, res1 = 13, num1 = 4 },              -- 13×4 → 11×3
    [70821]  = { targetres = 0,  targetnum = 300, res1 = 82, num1 = 1 },            -- 82×1 → 银币 300
    [9011]   = { targetres = 901, targetnum = 1, res1 = 1, num1 = 10, res2 = 120, num2 = 1 }, -- 金币10+120×1 → 901×1
    [99001]  = { targetres = 11, targetnum = 1, res1 = 13, num1 = 1, targetloot = 5 }, -- 掉落类 → 拒绝
    [99002]  = { targetres = 11, targetnum = 0, res1 = 13, num1 = 1 },               -- 产出为 0 → 非法
}
_G.ResourcetransferConfig = {
    get = function(self, id) return SCR[tonumber(id)] end,
}
local SHOPS = {
    [1] = { -- 交易节：type=2，prestige=0
        { id = 1001, shopid = 1, type = 2, goodsid = 130111, prize = 0, crystal_prize1 = 0, has_res_num = 1, max_num = 2, min_num = 1, prestige = 0, prestigeLvl = 0 },
        { id = 1002, shopid = 1, type = 2, goodsid = 70821,  prize = 0, crystal_prize1 = 0, has_res_num = 0, max_num = 9999, min_num = 1, prestige = 0, prestigeLvl = 0 },
        { id = 1003, shopid = 1, type = 2, goodsid = 99999,  prize = 0, crystal_prize1 = 0, has_res_num = 0, max_num = 9999, prestige = 0, prestigeLvl = 0 }, -- 配置缺失 → 隐藏
        { id = 1004, shopid = 1, type = 2, goodsid = 99001,  prize = 0, crystal_prize1 = 0, has_res_num = 0, max_num = 9999, prestige = 0, prestigeLvl = 0 }, -- 掉落类 → 隐藏
        { id = 1005, shopid = 1, type = 2, goodsid = 99002,  prize = 0, crystal_prize1 = 0, has_res_num = 0, max_num = 9999, prestige = 0, prestigeLvl = 0 }, -- 产出0 → 隐藏
    },
    [19] = { -- 声望商店：行带 prestige=1
        { id = 1901, shopid = 19, type = 2, goodsid = 9011, prize = 0, crystal_prize1 = 0, has_res_num = 1, max_num = 9, prestige = 1, prestigeLvl = 2 },
    },
    [11] = { -- 杂货铺 type=1
        { id = 1115, shopid = 11, type = 1, goodsid = 11, prize = 15, crystal_prize1 = 0, has_res_num = 0, max_num = 9, prestige = 0, prestigeLvl = 0 },
    },
}
local SHOPBYID = {}
for _, rows in pairs(SHOPS) do for _, r in ipairs(rows) do SHOPBYID[r.id] = r end end
_G.ShopConfig = {
    get = function(self, id) return SHOPBYID[tonumber(id)] end,
    getShopList = function(self, shopid) return SHOPS[tonumber(shopid)] or {} end,
    datebase = SHOPBYID,
}
_G.EquipmentConfig = { get = function() return nil end }
_G.ResouceConfig = { get = function(self, id) if tonumber(id) == 11 then return { resourcesID = 11 } end return nil end }

local C = require "logic.const"
local SC = require "logic.shopcfg"
local Store = require "data.store"
local trade = require "logic.trade"
local TRADE = C.cmd.TRADE
local THING = C.cmd.THING
local P = C.prop
local SUB_OPEN_SC, SUB_BUY, SUB_BRUSH, SUB_RES_REFRESH = 1004, 1000, 1005, 1043
local ERR_OK, ERR_UNKNOWN = 1, 6666

local function newStore(silver, res)
    local s = Store.newGame()
    s.user.worldTime = 100
    s.user.props = s.user.props or {}
    s.user.props[P.USER_PROP_TIME] = 100
    SC.setSilver(s, silver or 1000)
    SC.setCrystal(s, 0)
    s.resources = {}
    for id, v in pairs(res or {}) do
        s.resources[id] = { value = v, gen = 0, lastYear = 0, curYear = 0 }
    end
    return s
end

local function newCtx(store)
    local frames = {}
    return {
        role = "game", store = store, frames = frames,
        respond = function(cmd, sub, msg) frames[#frames + 1] = { cmd = cmd, sub = sub, msg = msg } end,
        store_dirty = function() end,
    }
end

local function frameOf(ctx, cmd, sub)
    for _, f in ipairs(ctx.frames) do if f.cmd == cmd and f.sub == sub then return f end end
    return nil
end
local function resOf(s, id) return (s.resources[id] and s.resources[id].value) or 0 end

--------------------------------------------------------------------------------
env.section("A/B. 商店分窗类型与可见商品")
--------------------------------------------------------------------------------
do
    local s = newStore(1000, {})
    local ctx = newCtx(s)
    trade.shopOpenReq(ctx, { shopId = 1 })
    local f = frameOf(ctx, TRADE, SUB_OPEN_SC)
    env.ok(f ~= nil, "交易节回 ShopOpenSC(1004)")
    local m = f.msg
    env.eq(m.errCode, ERR_OK, "交易节 errCode=OK")
    env.eq(m.type, 2, "交易节 type=2（RESOUCE_SHOP_TYPE.SINGLEDAY_SHOP）")
    env.eq(#m.items, 2, "只显示 2 条有效兑换行（缺配置/掉落类/产出0 被隐藏）")
    env.eq(m.items[1].itemId, 1001, "首行 itemId=1001")
    env.eq(m.items[1].num, 2, "首行 num=当日库存 max_num=2")
    env.eq(m.items[1].prize, 0, "兑换行 prize=0")

    local ctx2 = newCtx(s)
    trade.shopOpenReq(ctx2, { shopId = 19 })
    local m2 = frameOf(ctx2, TRADE, SUB_OPEN_SC).msg
    env.eq(m2.type, 4, "声望商店 type=4（PRESTIGE_SHOP）")
    env.eq(#m2.items, 1, "声望商店显示 1 条兑换行")

    local ctx3 = newCtx(s)
    trade.shopOpenReq(ctx3, { shopId = 11 })
    local m3 = frameOf(ctx3, TRADE, SUB_OPEN_SC).msg
    env.eq(m3.type, 1, "杂货铺 type=1（VARIETY_SHOP）")
    env.eq(#m3.items, 1, "杂货铺商品可见")
end

--------------------------------------------------------------------------------
env.section("C/E. 兑换购买：扣料产出 + 资源刷新 + 限购")
--------------------------------------------------------------------------------
do
    local s = newStore(1000, { [13] = 10, [82] = 5 })
    local ctx = newCtx(s)
    trade.shopBuyReq(ctx, { shopId = 1, itemId = 1001, num = 2, uid = 0 })
    local f = frameOf(ctx, TRADE, SUB_BUY)
    env.ok(f ~= nil, "兑换回 ShopBuySC")
    local m = f.msg
    env.ok(m.goods and #m.goods == 1, "ShopBuySC.goods 1 条")
    if m.goods and m.goods[1] then
        env.eq(m.goods[1].type, SC.REWARD_RESOUCE, "产出 type=RESOUCE(5)")
        env.eq(m.goods[1].id, 11, "产出 id=targetres 11")
        env.eq(m.goods[1].count, 6, "产出 count=targetnum*num=3*2=6")
    end
    env.eq(resOf(s, 13), 2, "扣料 13：10-4*2=2")
    env.eq(resOf(s, 11), 6, "入账资源 11：+6")
    env.ok(frameOf(ctx, THING, SUB_RES_REFRESH) ~= nil, "推 ResourceRefreshSC 刷新资源栏")

    -- 已买 2 = max_num 2 → 限购
    local ctx2 = newCtx(s)
    trade.shopBuyReq(ctx2, { shopId = 1, itemId = 1001, num = 1, uid = 0 })
    local m2 = frameOf(ctx2, TRADE, SUB_BUY).msg
    env.eq(#m2.goods, 0, "超过当日限购 → 空 goods")
    env.eq(resOf(s, 13), 2, "限购失败不扣料")

    -- 银币兑出（targetres=0）
    local ctx3 = newCtx(s)
    local before = SC.getSilver(s)
    trade.shopBuyReq(ctx3, { shopId = 1, itemId = 1002, num = 2, uid = 0 })
    local m3 = frameOf(ctx3, TRADE, SUB_BUY).msg
    env.ok(m3.goods and #m3.goods == 1, "银币兑换 goods 1 条")
    if m3.goods and m3.goods[1] then
        env.eq(m3.goods[1].type, SC.REWARD_SILVER, "产出 type=SILVER(2)")
        env.eq(m3.goods[1].id, 0, "银币 id=0")
        env.eq(m3.goods[1].count, 600, "产出 300*2=600 银币")
    end
    env.eq(SC.getSilver(s), before + 600, "银币 +600")
    env.eq(resOf(s, 82), 3, "扣料 82：5-2=3")
    local bf = frameOf(ctx3, THING, SUB_BRUSH)
    env.ok(bf ~= nil and bf.msg.propID == P.USER_PROP_SILVER and bf.msg.intValue == before + 600,
        "顶栏银币 ThingBrushPropMsgSC 同步")
end

--------------------------------------------------------------------------------
env.section("D. 非法请求：材料不足 / 超库存 / 掉落类")
--------------------------------------------------------------------------------
do
    local s = newStore(1000, { [13] = 3, [82] = 1 })
    local ctx = newCtx(s)
    trade.shopBuyReq(ctx, { shopId = 1, itemId = 1001, num = 1, uid = 0 })
    local m = frameOf(ctx, TRADE, SUB_BUY).msg
    env.eq(#m.goods, 0, "材料不足 → 空 goods")
    env.eq(resOf(s, 13), 3, "材料不足不扣料")
    env.eq(resOf(s, 11), 0, "材料不足不产出")

    local ctx2 = newCtx(s)
    trade.shopBuyReq(ctx2, { shopId = 1, itemId = 1002, num = 99999, uid = 0 })
    env.eq(#(frameOf(ctx2, TRADE, SUB_BUY).msg.goods), 0, "超过库存 → 拒绝")

    local ctx3 = newCtx(s)
    trade.shopBuyReq(ctx3, { shopId = 1, itemId = 1004, num = 1, uid = 0 })
    env.eq(#(frameOf(ctx3, TRADE, SUB_BUY).msg.goods), 0, "掉落类兑换 → 拒绝且不扣料")

    local ctx4 = newCtx(s)
    trade.shopBuyReq(ctx4, { shopId = 19, itemId = 1901, num = 1, uid = 0 })
    env.eq(#(frameOf(ctx4, TRADE, SUB_BUY).msg.goods), 0, "商店不匹配 → 拒绝")
end

--------------------------------------------------------------------------------
env.section("E2. 金币(id=1)兑换：与银币镜像同步")
--------------------------------------------------------------------------------
do
    local s = newStore(50000, { [120] = 1 }) -- 未预置 resources[1]，应自动按银币建账
    local ctx = newCtx(s)
    trade.shopBuyReq(ctx, { shopId = 19, itemId = 1901, num = 1, uid = 0 })
    local m = frameOf(ctx, TRADE, SUB_BUY).msg
    env.ok(m.goods and #m.goods == 1 and m.goods[1].id == 901 and m.goods[1].count == 1, "兑换得到 901×1")
    env.eq(resOf(s, 1), 49990, "金币资源 1 扣 10（50000-10）")
    env.eq(SC.getSilver(s), 49990, "玩家银币同步为 49990")
    env.eq(resOf(s, 120), 0, "第二材料 120×1 扣光")
    env.eq(resOf(s, 901), 1, "产出资源 901×1")
    local bf = frameOf(ctx, THING, SUB_BRUSH)
    env.ok(bf ~= nil and bf.msg.intValue == 49990, "顶栏银币同步帧 49990")
end

--------------------------------------------------------------------------------
env.section("F. 存档往返后限购状态保持")
--------------------------------------------------------------------------------
do
    local s = newStore(1000, { [13] = 100 })
    local ctx = newCtx(s)
    trade.shopBuyReq(ctx, { shopId = 1, itemId = 1001, num = 1, uid = 0 })
    env.eq(resOf(s, 11), 3, "第一次兑换成功")
    local text = Store.encode(s)
    local back = Store.restoreNumericKeys(Store.decode(text), 0)
    local ctx2 = newCtx(back)
    trade.shopBuyReq(ctx2, { shopId = 1, itemId = 1001, num = 2, uid = 0 })
    local m = frameOf(ctx2, TRADE, SUB_BUY).msg
    env.eq(#m.goods, 0, "重载后已购 1，再买 2 超限购 → 拒绝")
    local ctx3 = newCtx(back)
    trade.shopBuyReq(ctx3, { shopId = 1, itemId = 1001, num = 1, uid = 0 })
    env.eq(#(frameOf(ctx3, TRADE, SUB_BUY).msg.goods), 1, "重载后买剩余 1 份成功")
end

local code = env.finish("v6 商店：资源兑换/分窗类型/金币镜像")
os.exit(code)
