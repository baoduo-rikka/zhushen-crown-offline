-- logic-shop-inventory.lua —— 商店 / 背包 / 装备穿戴 / 丹药使用 端到端离线单测
--
-- 用假客户端配置表（形状对齐真实 *.dec 解出的 EquipmentConfig / ResouceConfig /
-- ShopConfig）走 trade.lua 的「完整配置真实路径」，覆盖：
--   1. ROUTES 导出（trade/inventory 的 cmdID/subID）
--   2. ShopOpenCS(1001) → 回包 subID 必须是 eShopOpenSC(1004)，列表字段正确、占位行被过滤
--   3. 装备购买：扣银/扣水晶、ShopBuySC、货币帧、CreateGoodsSC(1019)、PackageAddItemSC(1028) 顺序与内容
--   4. 限购/库存、跨天重置、余额不足、未知商品、非法数量、商店不匹配 → 不扣款不建实例
--   5. 资源/丹药购买：扣款、资源累加、ResourceRefreshSC(1043)、限购
--   6. 装备穿戴/替换/卸下/幂等/拒绝：EquipmentSC(1016) 整表快照 + ThingBrushPropMsgSC(1005) 属性帧
--   7. 丹药使用 DrugActorCS(1140)：扣资源、AddStatusSC(1013)、续期 RemoveStatusSC(1015)→AddStatusSC、
--      ResourceRefreshSC、DrugActorSC(1141) 顺序与错码、耗尽、非法数量、非丹药资源
--   8. 存档 JSON 往返（save/load 同语义）后数据完整；buildLoginFrames 重登补发 EquipmentSC / AddStatusSC；
--      重登后卸下装备能按 equipBonus 正确回退属性

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")
local ok, eq = env.ok, env.eq

--------------------------------------------------------------------------------
-- 0) 假配置表（与真实解码表字段同名）
--------------------------------------------------------------------------------
local EQUIP = {
    [1100100] = { id = 1100100, type = 11, atk = 3,  pdef = 0,  hitrate = 900000, blockrate = 0,      blockdef = 0, str = 1, wgt = 10, armor = 0 },
    [1100200] = { id = 1100200, type = 11, atk = 8,  pdef = 0,  hitrate = 900000, blockrate = 0,      blockdef = 0, str = 1, wgt = 12, armor = 0 },
    [7200100] = { id = 7200100, type = 72, atk = 0,  pdef = 12, hitrate = 0,      blockrate = 0,      blockdef = 0, str = 0, wgt = 40, armor = 1 },
    [6100100] = { id = 6100100, type = 61, atk = 0,  pdef = 0,  hitrate = 0,      blockrate = 166660, blockdef = 5, str = 0, wgt = 20, armor = 0 },
    [7400100] = { id = 7400100, type = 74, atk = 0,  pdef = 0,  hitrate = 0,      blockrate = 0,      blockdef = 0, str = 0, wgt = 1,  armor = 0 },
    [9900001] = { id = 9900001, type = 66, atk = 0,  pdef = 0,  hitrate = 0,      blockrate = 0,      blockdef = 0, str = 0, wgt = 0,  armor = 0, isVirtual = 1 },
}
local RES = {
    [1601] = { id = 1601, name = "力量药剂", perkId = 30001, perkGroup = 1, duration = 6,  rare = 3 },
    [1602] = { id = 1602, name = "防护药剂", perkId = 30002, perkGroup = 1, duration = 3,  rare = 2 },
    [1701] = { id = 1701, name = "铁矿石",   perkId = 0,     duration = 0,                 rare = 1 },
    [1801] = { id = 1801, name = "疾行药剂", perkId = 30003, perkGroup = 2, duration = 12, rare = 4 },
}
-- 商店行：type=0 装备（goodsid 查 EquipmentConfig），type=1 资源/丹药（goodsid 查 ResouceConfig）
local SHOPS = {
    [21] = {
        { id = 21001, shopid = 21, type = 0, goodsid = 1100100, prize = 500,  crystal_prize1 = 0,  has_res_num = 1, max_num = 2 },
        { id = 21002, shopid = 21, type = 0, goodsid = 1100200, prize = 1200, crystal_prize1 = 0,  has_res_num = 0, max_num = 9999 },
        { id = 21003, shopid = 21, type = 0, goodsid = 7200100, prize = 0,    crystal_prize1 = 30, has_res_num = 0, max_num = 9999 },
        { id = 21004, shopid = 21, type = 0, goodsid = 6100100, prize = 200,  crystal_prize1 = 0,  has_res_num = 0, max_num = 9999 },
        { id = 21005, shopid = 21, type = 0, goodsid = 7400100, prize = 100,  crystal_prize1 = 0,  has_res_num = 0, max_num = 9999 },
        { id = 21006, shopid = 21, type = 0, goodsid = 9999999, prize = 100,  crystal_prize1 = 0,  has_res_num = 0, max_num = 9999 },
        { id = 21007, shopid = 21, type = 0, goodsid = 0,       prize = 10,   crystal_prize1 = 0,  has_res_num = 0, max_num = 9999 },
    },
    [11] = {
        { id = 1115, shopid = 11, type = 1, goodsid = 1601, prize = 15, crystal_prize1 = 0, has_res_num = 1, max_num = 9 },
        { id = 1116, shopid = 11, type = 1, goodsid = 1602, prize = 20, crystal_prize1 = 0, has_res_num = 0, max_num = 9999 },
        { id = 1117, shopid = 11, type = 1, goodsid = 1701, prize = 10, crystal_prize1 = 0, has_res_num = 0, max_num = 9999 },
        { id = 1118, shopid = 11, type = 1, goodsid = 1801, prize = 0,  crystal_prize1 = 5, has_res_num = 0, max_num = 9999 },
        { id = 1119, shopid = 11, type = 1, goodsid = 9999999, prize = 5, crystal_prize1 = 0, has_res_num = 0, max_num = 9999 },
    },
}
local SHOPBYID = {}
for _, rows in pairs(SHOPS) do
    for _, r in ipairs(rows) do SHOPBYID[r.id] = r end
end
_G.EquipmentConfig = { get = function(self, id) return EQUIP[tonumber(id)] end }
_G.ResouceConfig  = { get = function(self, id) return RES[tonumber(id)] end }
_G.ShopConfig = {
    get = function(self, id) return SHOPBYID[tonumber(id)] end,
    getShopList = function(self, shopid) return SHOPS[tonumber(shopid)] or {} end,
    datebase = SHOPBYID,
}
-- 故意不注入 ConstConfig/JobConfig：职业限制校验走放行分支（避免假表与真表形状不一致）

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local Logic = require "logic.init"
local store_mod = require "data.store"
local trade = require "logic.trade"
local inv = require "logic.inventory"
local SC = require "logic.shopcfg"
Logic.install()

local TRADE = C.cmd.TRADE
local THING = C.cmd.THING
local SUB = {
    buy = 1000, open_req = 1001, list = 1002, refresh = 1003, open_sc = 1004,
    brush = 1005, add_status = 1013, rm_status = 1015, eq_sc = 1016, eq_cs = 1017,
    create = 1019, pkg = 1027, pkg_add = 1028, res_refresh = 1043,
    drug_cs = 1140, drug_sc = 1141,
}
local A1, A2 = 9001, 9002
local PATK, PDEF = 25, 26
local P_SILVER, P_CRYSTAL, P_TIME = 245, 247, 248
local ERR_OK, ERR_INVALID_NUM, ERR_EXCEPTION, ERR_UNKNOWN = 1, 2, 17, 6666

--------------------------------------------------------------------------------
-- 1) 测试辅助
--------------------------------------------------------------------------------
local function newStore(silver, crystal)
    local s
    if store_mod.newGame then s = store_mod.newGame() else s = store_mod.new() end
    s = s or {}
    s.accounts = s.accounts or {}
    s.actors = {}
    s.things = {}
    s.resources = {}
    s.shops = {}
    s.user = s.user or {}
    s.user.uid = 10001
    s.user.props = s.user.props or {}
    s.user.worldTime = 100
    s.user.props[P_TIME] = 10
    SC.setSilver(s, silver or 0)
    SC.setCrystal(s, crystal or 0)
    s.actors[A1] = { uid = A1, name = "甲", props = { [PATK] = 10, [PDEF] = 5, [9] = 20 } }
    s.actors[A2] = { uid = A2, name = "乙", props = { [PATK] = 7, [PDEF] = 2, [9] = 10 } }
    return s
end

local function newCtx(store)
    local frames = {}
    return {
        role = "game", store = store, frames = frames,
        respond = function(cmdID, subID, msg)
            frames[#frames + 1] = { cmd = cmdID, sub = subID, msg = msg }
        end,
        parse = function() return nil end,
        store_dirty = function() end,
    }
end
local function clear(ctx)
    -- 注意：newCtx 的 respond 闭包捕获的是 frames 表本身，这里必须原地清空（不能 ctx.frames = {}）
    local f = ctx.frames
    for i = #f, 1, -1 do f[i] = nil end
end
local function framesOf(ctx, cmd, sub)
    local t = {}
    for _, f in ipairs(ctx.frames) do
        if f.cmd == cmd and (sub == nil or f.sub == sub) then t[#t + 1] = f end
    end
    return t
end
local function subs(ctx)
    local t = {}
    for i, f in ipairs(ctx.frames) do t[i] = f.cmd .. ":" .. tostring(f.sub) end
    return table.concat(t, ",")
end
local function seqIs(ctx, expected, label)
    local got = {}
    for i, f in ipairs(ctx.frames) do got[i] = f.cmd .. ":" .. f.sub end
    local exp = {}
    for i, e in ipairs(expected) do exp[i] = e .. "" end
    return eq(table.concat(got, ","), table.concat(exp, ","), label .. " 帧序列")
end
local function rep(t) return t or {} end
local function val(t, i) local r = rep(t)[i]; return r end
local function arrStr(t)
    local o = {}
    for i, v in ipairs(rep(t)) do o[i] = tostring(v) end
    return table.concat(o, ",")
end
local function countThings(store)
    local n = 0
    for _ in pairs(store.things or {}) do n = n + 1 end
    return n
end
local function lastFrame(ctx)
    return ctx.frames[#ctx.frames]
end
local function roundtrip(store)
    local text = store_mod.encode(store)
    local back = store_mod.decode(text)
    if store_mod.restoreNumericKeys then back = store_mod.restoreNumericKeys(back, 0) end
    return back
end
local TR, TN = TRADE .. ":", THING .. ":"

--------------------------------------------------------------------------------
-- 2) ROUTES 导出
--------------------------------------------------------------------------------
env.section("ROUTES 导出")
do
    local function findRoute(routes, cmd, sub)
        for _, r in ipairs(routes or {}) do
            if r[1] == cmd and r[2] == sub then return r end
        end
    end
    local rBuy = findRoute(trade.ROUTES, TRADE, SUB.buy)
    local rOpen = findRoute(trade.ROUTES, TRADE, SUB.open_req)
    ok(rBuy ~= nil and type(rBuy[3]) == "function", "trade.ROUTES 含 3007/1000 购买路由")
    ok(rOpen ~= nil and type(rOpen[3]) == "function", "trade.ROUTES 含 3007/1001 打开商店路由")
    ok(findRoute(trade.ROUTES, TRADE, SUB.open_sc) == nil, "不应把回包 subID 1004 注册成请求路由")
    local rEq = findRoute(inv.ROUTES, THING, SUB.eq_cs)
    local rDrug = findRoute(inv.ROUTES, THING, SUB.drug_cs)
    ok(rEq ~= nil and type(rEq[3]) == "function", "inventory.ROUTES 含 3001/1017 EquipmentCS 路由")
    ok(rDrug ~= nil and type(rDrug[3]) == "function", "inventory.ROUTES 含 3001/1140 DrugActorCS 路由")
    eq(#inv.ROUTES, 2, "inventory.ROUTES 只有两条")
    eq(C.cmd.THING, 3001, "C.cmd.THING == 3001")
    eq(C.cmd.TRADE, 3007, "C.cmd.TRADE == 3007")
end

--------------------------------------------------------------------------------
-- 3) 打开商店 ShopOpenCS(1001) → ShopOpenSC 回包 subID=1004
--------------------------------------------------------------------------------
env.section("打开商店 ShopOpenCS")
do
    local store = newStore(1000, 100)
    local ctx = newCtx(store)
    trade.shopOpenReq(ctx, { shopId = 11 })
    eq(#ctx.frames, 1, "打开商店只回 1 帧")
    eq(ctx.frames[1].cmd, TRADE, "打开商店回包 cmd=3007")
    eq(ctx.frames[1].sub, SUB.open_sc, "打开商店回包 subID 必须是 eShopOpenSC=1004（不是请求的 1001）")
    ok(ctx.frames[1].sub ~= SUB.open_req, "回包 subID 不能等于 eShopOpenCS=1001")
    local m = ctx.frames[1].msg
    eq(m.errCode, ERR_OK, "打开商店 errCode=eErrOK")
    eq(m.shopId, 11, "回显 shopId")
    eq(m.type, 1, "商店类型来自首行 type=1（杂货/资源商店）")
    eq(m.day, 100, "day=user.worldTime")
    eq(#rep(m.items), 4, "只返回 4 条有效商品（goodsid=0 与配置缺失的占位行被过滤）")
    local it = val(m.items, 1)
    ok(it ~= nil, "items[1] 存在")
    if it then
        eq(it.itemId, 1115, "items[1].itemId=ShopConfig 行 id 1115")
        eq(it.num, 9, "items[1].num=初始库存 max_num=9")
        eq(it.prize, 15, "items[1].prize=银币单价 15")
        eq(it.isbuy, 0, "items[1].isbuy=0")
        eq(it.leftTime, 0, "items[1].leftTime=0")
    end
    local found1118, found1119 = false, false
    for _, x in ipairs(rep(m.items)) do
        if x.itemId == 1118 then found1118 = true; eq(x.prize, 5, "水晶商品 prize 取 crystal_prize1=5") end
        if x.itemId == 1119 then found1119 = true end
    end
    ok(found1118, "1118（水晶计价资源）在列表中")
    ok(not found1119, "1119（ResouceConfig 缺失）被过滤")

    -- 武器/装备商店本地窗口也走同一协议
    clear(ctx)
    trade.shopOpenReq(ctx, { shopId = 21 })
    local m21 = ctx.frames[1] and ctx.frames[1].msg
    ok(m21 ~= nil, "装备商店 21 有回包")
    if m21 then
        eq(m21.errCode, ERR_OK, "装备商店 errCode=OK")
        eq(m21.type, 0, "装备商店 type=0")
        eq(#rep(m21.items), 5, "装备商店只返回 5 条有效商品")
        local first = val(m21.items, 1)
        eq(first.itemId, 21001, "装备商店首行 itemId=21001")
        eq(first.prize, 500, "装备商店首行 prize=500 银币")
        eq(first.num, 2, "装备商店首行库存=2")
        eq(val(m21.items, 3).prize, 30, "21003 水晶价 30")
    end

    -- 未知商店
    clear(ctx)
    trade.shopOpenReq(ctx, { shopId = 999 })
    local mx = ctx.frames[1] and ctx.frames[1].msg
    ok(mx ~= nil, "未知商店有回包")
    if mx then
        eq(mx.errCode, ERR_UNKNOWN, "未知商店 errCode=eErrUnknown")
        eq(#rep(mx.items), 0, "未知商店商品为空")
        eq(ctx.frames[1].sub, SUB.open_sc, "未知商店回包 subID 仍为 1004")
    end
end

--------------------------------------------------------------------------------
-- 4) 购买装备：成功 / 扣款 / 回包字段 / 入库帧顺序
--------------------------------------------------------------------------------
env.section("购买装备（真实配置路径）")
local buyStore = newStore(5000, 100)
local bctx = newCtx(buyStore)
do
    trade.shopBuyReq(bctx, { shopId = 21, itemId = 21001, num = 1, uid = A1 })
    seqIs(bctx, { TR .. SUB.buy, TN .. SUB.brush, TN .. SUB.create, TN .. SUB.pkg_add },
        "购买装备成功")
    local buy = bctx.frames[1] and bctx.frames[1].msg
    ok(buy ~= nil, "有 ShopBuySC")
    if buy then
        eq(buy.itemId, 21001, "ShopBuySC.itemId=21001")
        eq(buy.uid, A1, "ShopBuySC.uid=选中的角色 uid")
        eq(#rep(buy.goods), 1, "goods 恰好 1 条")
        local g = val(buy.goods, 1)
        eq(g.type, 4, "goods.type=REWARD_TYPE.GOODS(4)")
        eq(g.id, 1100100, "goods.id=EquipmentConfig 的 goodsId=1100100（不是 ShopConfig 行 id）")
        eq(g.count, 1, "goods.count=1")
        ok(type(g.uid) == "number" and g.uid >= 100001, "goods.uid=新装备实例 uid（>100000）")
    end
    local brush = bctx.frames[2] and bctx.frames[2].msg
    ok(brush ~= nil, "有货币刷新帧 ThingBrushPropMsgSC")
    if brush then
        eq(brush.uid, 10001, "货币帧 uid=用户 uid")
        eq(brush.propID, P_SILVER, "货币帧 propID=USER_PROP_SILVER(245)")
        eq(brush.intValue, 4500, "银币 5000-500=4500")
    end
    local create = bctx.frames[3] and bctx.frames[3].msg
    ok(create ~= nil, "有 CreateGoodsSC")
    if create then
        eq(create.uid, buy and val(buy.goods, 1).uid or -1, "CreateGoodsSC.uid=新实例 uid")
        eq(create.goodsId, 1100100, "CreateGoodsSC.goodsId=1100100")
        eq(create.num, 1, "CreateGoodsSC.num=1")
    end
    local add = bctx.frames[4] and bctx.frames[4].msg
    ok(add ~= nil, "有 PackageAddItemSC")
    if add then
        eq(#rep(add.items), 1, "PackageAddItemSC.items 长度 1")
        eq(val(add.items, 1), buy and val(buy.goods, 1).uid or -1, "PackageAddItemSC.items[1]=新实例 uid")
    end
    eq(SC.getSilver(buyStore), 4500, "store 银币 4500")
    eq(SC.getCrystal(buyStore), 100, "水晶不变 100")
    eq(countThings(buyStore), 1, "背包 things 新增 1 件")
    local newUid = buy and val(buy.goods, 1).uid
    local t = newUid and buyStore.things[newUid]
    ok(t ~= nil, "store.things[新uid] 存在")
    if t then
        eq(t.goodsId, 1100100, "实例 goodsId=1100100")
        eq(t.count, 1, "实例 count=1")
        eq(t.uid, newUid, "实例 uid 字段与键一致")
    end
    eq(SC.boughtCount(SC.shopState(buyStore, 21, 100), 21001), 1, "当日已购份数=1")
end

env.section("装备限购 / 跨天重置")
do
    clear(bctx)
    trade.shopBuyReq(bctx, { shopId = 21, itemId = 21001, num = 1, uid = A1 })
    eq(#framesOf(bctx, TRADE, SUB.buy), 1, "第二件购买成功回 ShopBuySC")
    eq(SC.getSilver(buyStore), 4000, "银币 4500-500=4000")
    eq(countThings(buyStore), 2, "背包 2 件")
    eq(SC.boughtCount(SC.shopState(buyStore, 21, 100), 21001), 2, "已购=2 达上限")
    local uid1 = val(bctx.frames[1].msg.goods, 1).uid
    ok(uid1 ~= newUid, "第二件实例 uid 不同于第一件")

    clear(bctx)
    trade.shopBuyReq(bctx, { shopId = 21, itemId = 21001, num = 1, uid = A1 })
    eq(#bctx.frames, 1, "超限购只回 1 帧 ShopBuySC")
    eq(#rep(bctx.frames[1] and bctx.frames[1].msg.goods or {}), 0, "超限购 goods 为空（客户端静默返回）")
    eq(SC.getSilver(buyStore), 4000, "超限购不扣款")
    eq(countThings(buyStore), 2, "超限购不新建实例")

    clear(bctx)
    trade.shopOpenReq(bctx, { shopId = 21 })
    local m = bctx.frames[1] and bctx.frames[1].msg
    local row1
    for _, x in ipairs(rep(m and m.items)) do if x.itemId == 21001 then row1 = x end end
    ok(row1 ~= nil, "刷新列表含 21001")
    if row1 then eq(row1.num, 0, "售罄后 num=0"); eq(row1.isbuy, 1, "售罄后 isbuy=1") end

    -- 跨天（世界时间推进）重置当日购买计数与货架
    buyStore.user.worldTime = 101
    clear(bctx)
    trade.shopOpenReq(bctx, { shopId = 21 })
    local m2 = bctx.frames[1] and bctx.frames[1].msg
    local row2
    for _, x in ipairs(rep(m2 and m2.items)) do if x.itemId == 21001 then row2 = x end end
    ok(row2 ~= nil, "新一天列表含 21001")
    if row2 then eq(row2.num, 2, "跨天库存恢复 2"); eq(row2.isbuy, 0, "跨天 isbuy 重置 0") end
    clear(bctx)
    trade.shopBuyReq(bctx, { shopId = 21, itemId = 21001, num = 1, uid = A1 })
    eq(#rep(bctx.frames[1] and bctx.frames[1].msg.goods or {}), 1, "跨天可再次购买")
    eq(SC.getSilver(buyStore), 3500, "跨天购买扣 500 → 3500")
    eq(countThings(buyStore), 3, "背包 3 件")
end

env.section("购买装备：余额不足 / 水晶价 / 非法请求")
do
    -- 余额不足
    local s = newStore(50, 100)
    local ctx = newCtx(s)
    trade.shopBuyReq(ctx, { shopId = 21, itemId = 21002, num = 1, uid = A1 })
    eq(#ctx.frames, 1, "余额不足只回 1 帧")
    eq(#rep(ctx.frames[1] and ctx.frames[1].msg.goods or {}), 0, "余额不足 goods 为空")
    eq(SC.getSilver(s), 50, "余额不足不扣银币")
    eq(countThings(s), 0, "余额不足不建实例")

    -- 水晶不足
    trade.shopBuyReq(ctx, { shopId = 21, itemId = 21003, num = 1, uid = A1 })
    -- 上一条余额不足已产生 1 帧；再清掉重测
    clear(ctx)
    s = newStore(5000, 29)
    ctx = newCtx(s)
    trade.shopBuyReq(ctx, { shopId = 21, itemId = 21003, num = 1, uid = A1 })
    eq(#ctx.frames, 1, "水晶不足只回 1 帧")
    eq(SC.getCrystal(s), 29, "水晶不足不扣水晶")
    eq(SC.getSilver(s), 5000, "水晶商品不足不扣银币")
    eq(countThings(s), 0, "水晶不足不建实例")

    -- 水晶价成功
    s = newStore(5000, 100)
    ctx = newCtx(s)
    trade.shopBuyReq(ctx, { shopId = 21, itemId = 21003, num = 1, uid = A1 })
    seqIs(ctx, { TR .. SUB.buy, TN .. SUB.brush, TN .. SUB.create, TN .. SUB.pkg_add },
        "水晶购买装备成功")
    eq(SC.getCrystal(s), 70, "水晶 100-30=70")
    eq(SC.getSilver(s), 5000, "银币不变 5000")
    local brush = ctx.frames[2] and ctx.frames[2].msg
    ok(brush ~= nil, "水晶扣款有货币帧")
    if brush then eq(brush.propID, P_CRYSTAL, "货币帧 propID=USER_PROP_CRYSTAL(247)"); eq(brush.intValue, 70, "货币帧值 70") end
    local g = ctx.frames[1] and val(ctx.frames[1].msg.goods, 1)
    ok(g ~= nil, "水晶购买有 goods")
    if g then eq(g.id, 7200100, "goods.id=7200100 护甲"); eq(g.type, 4, "type=4") end

    -- 非法请求：未知商品 / 数量 0,-1,2,1.5 / 商店不匹配 / 缺失装备配置
    local bad = {
        { shopId = 21, itemId = 999999, num = 1, uid = A1, why = "未知商品" },
        { shopId = 21, itemId = 21002, num = 0,  uid = A1, why = "num=0" },
        { shopId = 21, itemId = 21002, num = -1, uid = A1, why = "num=-1" },
        { shopId = 21, itemId = 21002, num = 2,  uid = A1, why = "装备 num=2" },
        { shopId = 21, itemId = 21002, num = 1.5, uid = A1, why = "num=1.5" },
        { shopId = 11, itemId = 21002, num = 1, uid = A1, why = "商店不匹配" },
        { shopId = 21, itemId = 21006, num = 1, uid = A1, why = "EquipmentConfig 缺失" },
        { shopId = 21, itemId = 21007, num = 1, uid = A1, why = "goodsid=0 占位行" },
    }
    clear(ctx)
    for _, c in ipairs(bad) do
        trade.shopBuyReq(ctx, c)
    end
    eq(#ctx.frames, #bad, "每个非法请求只回 1 帧 ShopBuySC")
    for i = 1, #bad do
        local f = ctx.frames[i]
        local empty = true
        if f then
            if f.sub ~= SUB.buy or f.cmd ~= TRADE then empty = false end
            if #rep(f.msg and f.msg.goods or {}) ~= 0 then empty = false end
        else empty = false end
        ok(empty, "非法请求[" .. bad[i].why .. "] 回空 goods 的 ShopBuySC")
    end
    eq(SC.getSilver(s), 5000, "非法请求均未扣银币")
    eq(SC.getCrystal(s), 70, "非法请求均未扣水晶")
    eq(countThings(s), 1, "非法请求均未新建实例（只有此前水晶购买那 1 件）")
end

--------------------------------------------------------------------------------
-- 5) 购买资源/丹药
--------------------------------------------------------------------------------
env.section("购买资源/丹药")
do
    local s = newStore(5000, 100)
    local ctx = newCtx(s)
    trade.shopBuyReq(ctx, { shopId = 11, itemId = 1115, num = 2, uid = 0 })
    seqIs(ctx, { TR .. SUB.buy, TN .. SUB.brush, TN .. SUB.res_refresh }, "购买资源成功")
    local buy = ctx.frames[1].msg
    eq(buy.itemId, 1115, "ShopBuySC.itemId=1115")
    local g = val(buy.goods, 1)
    ok(g ~= nil, "资源购买有 goods")
    if g then
        eq(g.type, 5, "goods.type=REWARD_TYPE.RESOUCE(5)")
        eq(g.id, 1601, "goods.id=资源 id 1601")
        eq(g.count, 2, "goods.count=2 份")
    end
    eq(SC.getSilver(s), 4970, "银币 5000-15*2=4970")
    eq(s.resources[1601] and s.resources[1601].value, 2, "资源 1601 数量 +2")
    local rf = ctx.frames[3].msg
    local found
    for _, r in ipairs(rep(rf.res)) do if r.id == 1601 then found = r end end
    ok(found ~= nil, "ResourceRefreshSC 含资源 1601")
    if found then eq(found.value, 2, "ResourceRefreshSC 中 1601 数量=2") end
    eq(SC.boughtCount(SC.shopState(s, 11, 100), 1115), 2, "1115 当日已购 2")

    -- 再买 8 份超过当日上限 9（2+8=10）
    clear(ctx)
    trade.shopBuyReq(ctx, { shopId = 11, itemId = 1115, num = 8, uid = 0 })
    eq(#ctx.frames, 1, "超限购只回 1 帧")
    eq(#rep(ctx.frames[1] and ctx.frames[1].msg.goods or {}), 0, "超限购空 goods")
    eq(SC.getSilver(s), 4970, "超限购不扣款")
    eq(s.resources[1601].value, 2, "超限购不加资源")

    -- 精确买满剩余 7 份
    clear(ctx)
    trade.shopBuyReq(ctx, { shopId = 11, itemId = 1115, num = 7, uid = 0 })
    eq(SC.getSilver(s), 4970 - 105, "买满 7 份扣 105 → 4865")
    eq(s.resources[1601].value, 9, "资源 1601 数量=9")
    -- 售罄后刷列表
    clear(ctx)
    trade.shopOpenReq(ctx, { shopId = 11 })
    local row
    for _, x in ipairs(rep(ctx.frames[1] and ctx.frames[1].msg.items)) do if x.itemId == 1115 then row = x end end
    ok(row ~= nil, "列表含 1115")
    if row then eq(row.num, 0, "1115 售罄 num=0"); eq(row.isbuy, 1, "1115 售罄 isbuy=1") end

    -- 银币不足
    clear(ctx)
    local poor = newStore(10, 100)
    local pctx = newCtx(poor)
    trade.shopBuyReq(pctx, { shopId = 11, itemId = 1115, num = 1, uid = 0 })
    eq(#pctx.frames, 1, "银币不足只回 1 帧")
    eq(#rep(pctx.frames[1] and pctx.frames[1].msg.goods or {}), 0, "银币不足空 goods")
    eq(SC.getSilver(poor), 10, "银币不足不扣款")
    ok(poor.resources[1601] == nil, "银币不足不加资源")

    -- 水晶价资源
    clear(ctx)
    trade.shopBuyReq(ctx, { shopId = 11, itemId = 1118, num = 2, uid = 0 })
    seqIs(ctx, { TR .. SUB.buy, TN .. SUB.brush, TN .. SUB.res_refresh }, "水晶购买资源")
    eq(SC.getCrystal(s), 90, "水晶 100-5*2=90")
    eq(SC.getSilver(s), 4865, "水晶购买不扣银币")
    eq(s.resources[1801] and s.resources[1801].value, 2, "资源 1801 数量=2")
    local br = ctx.frames[2] and ctx.frames[2].msg
    ok(br ~= nil and br.propID == P_CRYSTAL and br.intValue == 90, "水晶货币帧 propID=247 值=90")
    local g8 = val(ctx.frames[1].msg.goods, 1)
    ok(g8 ~= nil and g8.id == 1801 and g8.type == 5 and g8.count == 2, "水晶资源 goods={5,1801,2}")

    -- 非法资源请求
    local bad = {
        { shopId = 11, itemId = 1119, num = 1, why = "ResouceConfig 缺失" },
        { shopId = 11, itemId = 1116, num = 0, why = "num=0" },
        { shopId = 11, itemId = 1116, num = -3, why = "num<0" },
        { shopId = 11, itemId = 1116, num = 100000, why = "超过库存上限" },
        { shopId = 21, itemId = 1116, num = 1, why = "商店不匹配" },
    }
    clear(ctx)
    for _, c in ipairs(bad) do trade.shopBuyReq(ctx, c) end
    eq(#ctx.frames, #bad, "每个非法资源请求只回 1 帧")
    for i = 1, #bad do
        local f = ctx.frames[i]
        ok(f and f.sub == SUB.buy and #rep(f.msg and f.msg.goods or {}) == 0, "非法资源请求[" .. bad[i].why .. "]回空 goods")
    end
    eq(SC.getSilver(s), 4865, "非法资源请求不扣银币")
    eq(SC.getCrystal(s), 90, "非法资源请求不扣水晶")
    ok(s.resources[1602] == nil, "非法资源请求未新增 1602")
end

--------------------------------------------------------------------------------
-- 6) 端到端：用商店买到的装备穿戴 / 替换 / 卸下
--------------------------------------------------------------------------------
env.section("装备穿戴/卸下/替换（端到端用商店购买所得实例）")
local invStore = newStore(50000, 100)
local ictx = newCtx(invStore)
local uid = {}   -- 命名实例 uid
do
    trade.shopBuyReq(ictx, { shopId = 21, itemId = 21001, num = 1, uid = A1 }); uid.sword1 = val(ictx.frames[1].msg.goods, 1).uid
    clear(ictx); trade.shopBuyReq(ictx, { shopId = 21, itemId = 21001, num = 1, uid = A1 }); uid.sword2 = val(ictx.frames[1].msg.goods, 1).uid
    clear(ictx); trade.shopBuyReq(ictx, { shopId = 21, itemId = 21002, num = 1, uid = A1 }); uid.atk8 = val(ictx.frames[1].msg.goods, 1).uid
    clear(ictx); trade.shopBuyReq(ictx, { shopId = 21, itemId = 21003, num = 1, uid = A1 }); uid.armor = val(ictx.frames[1].msg.goods, 1).uid
    clear(ictx); trade.shopBuyReq(ictx, { shopId = 21, itemId = 21004, num = 1, uid = A1 }); uid.shield = val(ictx.frames[1].msg.goods, 1).uid
    clear(ictx); trade.shopBuyReq(ictx, { shopId = 21, itemId = 21005, num = 1, uid = A1 }); uid.ring = val(ictx.frames[1].msg.goods, 1).uid
    eq(SC.getSilver(invStore), 50000 - 500 - 500 - 1200 - 200 - 100, "买 6 件后银币=47500")
    eq(SC.getCrystal(invStore), 70, "买护甲后水晶=70")
    eq(countThings(invStore), 6, "背包 6 件装备实例")
    local seen, dup = {}, false
    for k, u in pairs(uid) do if seen[u] then dup = true end; seen[u] = true end
    ok(not dup, "6 件装备实例 uid 互不相同")

    local function equip(actor, eu, loc, owner)
        clear(ictx)
        inv.equipmentReq(ictx, { uid = actor, equipment = eu, loc = loc, owner = owner or 0 })
    end
    local function eqNames(m)
        return m and arrStr(m.equipments) or "nil"
    end

    -- 未知角色：不回帧不崩
    clear(ictx)
    inv.equipmentReq(ictx, { uid = 424242, equipment = uid.sword1, loc = 0 })
    eq(#ictx.frames, 0, "未知角色请求忽略不回帧")

    -- 未知装备实例：回当前空快照
    equip(A1, 888888, 0)
    seqIs(ictx, { TN .. SUB.eq_sc }, "未知装备实例 → 只回快照")
    eq(eqNames(ictx.frames[1] and ictx.frames[1].msg), "0,0,0,0,0,0,0,0", "空快照为 8 个 0（稠密）")
    eq(invStore.actors[A1].props[PATK], 10, "拒绝不改属性")

    -- 槽位不匹配：护甲（slot4）放主手 loc=0 → 拒绝
    equip(A1, uid.armor, 0)
    seqIs(ictx, { TN .. SUB.eq_sc }, "槽位不匹配 → 只回快照")
    ok(invStore.actors[A1].equip == nil or next(invStore.actors[A1].equip) == nil, "槽位不匹配未写入装备栏")
    eq(invStore.actors[A1].props[PDEF], 5, "槽位不匹配不改 PDEF")

    -- 穿剑到主手 loc=0 → EquipmentSC + BrushProp(PATK 13)
    equip(A1, uid.sword1, 0)
    seqIs(ictx, { TN .. SUB.eq_sc, TN .. SUB.brush }, "穿戴主手武器")
    local sc = ictx.frames[1].msg
    eq(sc.uid, A1, "EquipmentSC.uid=角色 uid")
    eq(#rep(sc.equipments), 8, "EquipmentSC.equipments 长度 8（槽位 1..8）")
    eq(eqNames(sc), tostring(uid.sword1) .. ",0,0,0,0,0,0,0", "装备栏 [1]=sword1 其余 0")
    local br = ictx.frames[2].msg
    eq(br.uid, A1, "属性帧 uid=角色 uid")
    eq(br.propID, PATK, "属性帧 propID=CREATURE_PROP_PATK(25)")
    eq(br.valueType, 0, "属性帧 valueType=0")
    eq(br.intValue, 13, "攻击 10+3=13")
    eq(invStore.actors[A1].props[PATK], 13, "store 角色 PATK=13")
    eq(invStore.actors[A1].equip[1], uid.sword1, "store 装备栏 [1]=sword1")

    -- 穿护甲到身体 loc=3（槽位 4）→ EquipmentSC + BrushProp(PDEF 17)
    equip(A1, uid.armor, 3)
    seqIs(ictx, { TN .. SUB.eq_sc, TN .. SUB.brush }, "穿戴护甲")
    eq(eqNames(ictx.frames[1].msg), tostring(uid.sword1) .. ",0,0," .. tostring(uid.armor) .. ",0,0,0,0", "装备栏 [1]=sword1 [4]=armor")
    br = ictx.frames[2].msg
    eq(br.propID, PDEF, "属性帧 propID=CREATURE_PROP_PDEF(26)")
    eq(br.intValue, 17, "防御 5+12=17")
    eq(invStore.actors[A1].props[PATK], 13, "穿护甲不改 PATK")

    -- 穿盾到副手 loc=1（槽位 2）：无 atk/pdef 加成 → 只回快照
    equip(A1, uid.shield, 1)
    seqIs(ictx, { TN .. SUB.eq_sc }, "穿戴盾牌（无面板属性变化）")
    eq(eqNames(ictx.frames[1].msg),
        tostring(uid.sword1) .. "," .. tostring(uid.shield) .. ",0," .. tostring(uid.armor) .. ",0,0,0,0", "装备栏 [2]=shield")

    -- 穿戒指到饰品 loc=5（槽位 6）：只回快照
    equip(A1, uid.ring, 5)
    seqIs(ictx, { TN .. SUB.eq_sc }, "穿戴饰品（无面板属性变化）")
    eq(eqNames(ictx.frames[1].msg),
        tostring(uid.sword1) .. "," .. tostring(uid.shield) .. ",0," .. tostring(uid.armor) .. ",0," .. tostring(uid.ring) .. ",0,0",
        "装备栏 [6]=ring")

    -- 重复穿同一件：幂等，不回属性帧、不重复加属性
    equip(A1, uid.sword1, 0)
    seqIs(ictx, { TN .. SUB.eq_sc }, "重复穿戴幂等")
    eq(invStore.actors[A1].props[PATK], 13, "幂等不加属性 PATK 仍 13")
    eq(invStore.actors[A1].equip[1], uid.sword1, "幂等槽位不变")

    -- 另一把剑穿到副手（槽位 2，已被盾占用且槽位不匹配）→ 拒绝
    equip(A1, uid.sword2, 1)
    seqIs(ictx, { TN .. SUB.eq_sc }, "剑放副手槽 → 拒绝（槽位不匹配）")
    eq(eqNames(ictx.frames[1].msg),
        tostring(uid.sword1) .. "," .. tostring(uid.shield) .. ",0," .. tostring(uid.armor) .. ",0," .. tostring(uid.ring) .. ",0,0",
        "拒绝后快照保持原装备")

    -- 替换主手：sword1 → atk8（atk 3→8，差值 +5）
    equip(A1, uid.atk8, 0)
    seqIs(ictx, { TN .. SUB.eq_sc, TN .. SUB.brush }, "替换主手武器")
    eq(eqNames(ictx.frames[1].msg),
        tostring(uid.atk8) .. "," .. tostring(uid.shield) .. ",0," .. tostring(uid.armor) .. ",0," .. tostring(uid.ring) .. ",0,0",
        "替换后主手为 atk8")
    br = ictx.frames[2].msg
    eq(br.propID, PATK, "替换属性帧 propID=25")
    eq(br.intValue, 18, "攻击 10+8=18（不是累加两次）")
    eq(invStore.actors[A1].props[PATK], 18, "store PATK=18")

    -- 已被 A1 穿戴的装备不能给 A2 穿
    equip(A2, uid.atk8, 0)
    seqIs(ictx, { TN .. SUB.eq_sc }, "他人物品 → 只回 A2 快照")
    eq(ictx.frames[1].msg.uid, A2, "拒绝帧属于请求者 A2")
    eq(eqNames(ictx.frames[1].msg), "0,0,0,0,0,0,0,0", "A2 仍为空")
    eq(invStore.actors[A1].equip[1], uid.atk8, "A1 主手不受影响")
    eq(invStore.actors[A2].props[PATK], 7, "A2 属性不变")

    -- 卸下未穿戴的 sword1：幂等，只回快照
    equip(A1, uid.sword1, -1)
    seqIs(ictx, { TN .. SUB.eq_sc }, "卸下未穿戴装备幂等")
    eq(eqNames(ictx.frames[1].msg),
        tostring(uid.atk8) .. "," .. tostring(uid.shield) .. ",0," .. tostring(uid.armor) .. ",0," .. tostring(uid.ring) .. ",0,0",
        "卸下未穿戴 → 快照不变")
    eq(invStore.actors[A1].props[PATK], 18, "幂等卸下不改属性")

    -- 卸下主手 atk8 → EquipmentSC + BrushProp(PATK 回 10)
    equip(A1, uid.atk8, -1)
    seqIs(ictx, { TN .. SUB.eq_sc, TN .. SUB.brush }, "卸下主手武器")
    eq(eqNames(ictx.frames[1].msg),
        "0," .. tostring(uid.shield) .. ",0," .. tostring(uid.armor) .. ",0," .. tostring(uid.ring) .. ",0,0",
        "卸下后主手为 0")
    br = ictx.frames[2].msg
    eq(br.propID, PATK, "卸下属性帧 propID=25")
    eq(br.intValue, 10, "攻击回退到 10")
    eq(invStore.actors[A1].props[PATK], 10, "store PATK=10")

    -- 卸下盾（无面板属性）→ 只回快照
    equip(A1, uid.shield, -1)
    seqIs(ictx, { TN .. SUB.eq_sc }, "卸下盾牌只回快照")
    eq(eqNames(ictx.frames[1].msg),
        "0,0,0," .. tostring(uid.armor) .. ",0," .. tostring(uid.ring) .. ",0,0", "副手清空")

    -- 卸下护甲 → 回退 PDEF 17→5
    equip(A1, uid.armor, -1)
    seqIs(ictx, { TN .. SUB.eq_sc, TN .. SUB.brush }, "卸下护甲")
    br = ictx.frames[2].msg
    eq(br.propID, PDEF, "卸甲属性帧 propID=26")
    eq(br.intValue, 5, "防御回退到 5")
    eq(invStore.actors[A1].props[PDEF], 5, "store PDEF=5")

    -- 卸下戒指（无面板属性）→ 只回快照，全 0
    equip(A1, uid.ring, -1)
    seqIs(ictx, { TN .. SUB.eq_sc }, "卸下戒指只回快照")
    eq(eqNames(ictx.frames[1].msg), "0,0,0,0,0,0,0,0", "全部卸下后全 0")
    eq(invStore.actors[A1].props[PATK], 10, "全卸后 PATK=10")
    eq(invStore.actors[A1].props[PDEF], 5, "全卸后 PDEF=5")

    -- equipUid=0 非法
    equip(A1, 0, 0)
    seqIs(ictx, { TN .. SUB.eq_sc }, "equipment=0 非法 → 只回快照")
    ok(invStore.actors[A1].equip == nil or next(invStore.actors[A1].equip) == nil, "非法请求后仍为空")

    -- 虚拟装备不可穿戴
    invStore.things[9900001] = { uid = 9900001, goodsId = 9900001, count = 1, kind = "goods" }
    equip(A1, 9900001, 0)
    seqIs(ictx, { TN .. SUB.eq_sc }, "虚拟装备不可穿戴 → 只回快照")
    eq(ictx.frames[1].msg.uid, A1, "虚拟装备拒绝仍回当前角色快照")
    ok(invStore.actors[A1].equip == nil or next(invStore.actors[A1].equip) == nil, "虚拟装备未入装备栏")
    invStore.things[9900001] = nil
end

--------------------------------------------------------------------------------
-- 7) 丹药使用 DrugActorCS(1140)
--------------------------------------------------------------------------------
env.section("丹药使用 DrugActorCS")
local drugStore = newStore(5000, 100)
local dctx = newCtx(drugStore)
do
    -- 备货：1601×3（银）、1602×1（银）、1701×2（非丹药资源）、1801×2（水晶）
    trade.shopBuyReq(dctx, { shopId = 11, itemId = 1115, num = 3, uid = 0 })
    trade.shopBuyReq(dctx, { shopId = 11, itemId = 1116, num = 1, uid = 0 })
    trade.shopBuyReq(dctx, { shopId = 11, itemId = 1117, num = 2, uid = 0 })
    trade.shopBuyReq(dctx, { shopId = 11, itemId = 1118, num = 2, uid = 0 })
    eq(SC.getSilver(drugStore), 5000 - 45 - 20 - 20, "备货后银币=4915")
    eq(SC.getCrystal(drugStore), 90, "备货后水晶=90")
    eq(drugStore.resources[1601].value, 3, "1601 备货 3")
    eq(drugStore.resources[1602].value, 1, "1602 备货 1")
    eq(drugStore.resources[1701].value, 2, "1701 备货 2")
    eq(drugStore.resources[1801].value, 2, "1801 备货 2")
    drugStore.user.props[P_TIME] = 10   -- 当前月份

    local function use(actorId, resId, n)
        clear(dctx)
        inv.drugActorReq(dctx, { actorId = actorId, resourceId = resId, num = n })
    end
    local function lastDrug(err)
        local f = dctx.frames[#dctx.frames]
        ok(f ~= nil and f.sub == SUB.drug_sc and f.cmd == THING, "末帧为 DrugActorSC(1141)")
        if f then
            eq(f.msg.errCode, err, "DrugActorSC.errCode=" .. tostring(err))
        end
        return f and f.msg
    end

    -- 未知角色
    use(424242, 1601, 1)
    eq(#dctx.frames, 1, "未知角色只回 1 帧 DrugActorSC")
    local dm = lastDrug(ERR_UNKNOWN)
    ok(dm ~= nil, "未知角色有 DrugActorSC")
    if dm then eq(dm.actorId, 424242, "回显 actorId") end
    eq(drugStore.resources[1601].value, 3, "未知角色不扣资源")

    -- 未知资源
    use(A1, 99999, 1)
    eq(#dctx.frames, 1, "未知资源只回 1 帧")
    lastDrug(ERR_UNKNOWN)

    -- 非丹药资源（perkId=0）
    use(A1, 1701, 1)
    eq(#dctx.frames, 1, "非丹药资源只回 1 帧")
    lastDrug(ERR_EXCEPTION)
    eq(drugStore.resources[1701].value, 2, "非丹药资源不扣减")
    ok(inv.findStatus(drugStore.actors[A1], 30001) == nil, "非丹药不产生状态")

    -- 非法数量 0 / 21 / 1.5 / 负数
    local nums = { 0, 21, 1.5, -2 }
    for _, n in ipairs(nums) do
        use(A1, 1601, n)
        eq(#dctx.frames, 1, "非法数量 num=" .. tostring(n) .. " 只回 1 帧")
        lastDrug(ERR_INVALID_NUM)
    end
    eq(drugStore.resources[1601].value, 3, "非法数量不扣资源")

    -- 数量不足：1602 只有 1 个
    use(A1, 1602, 2)
    eq(#dctx.frames, 1, "数量不足只回 1 帧")
    lastDrug(ERR_INVALID_NUM)
    eq(drugStore.resources[1602].value, 1, "数量不足不扣资源")
    ok(inv.findStatus(drugStore.actors[A1], 30002) == nil, "数量不足不产生状态")

    -- 成功：A1 服 1601×2 → AddStatusSC(1013) → ResourceRefreshSC(1043) → DrugActorSC(1141)
    use(A1, 1601, 2)
    seqIs(dctx, { TN .. SUB.add_status, TN .. SUB.res_refresh, TN .. SUB.drug_sc }, "首次服丹药成功")
    local add = dctx.frames[1].msg
    eq(add.uid, A1, "AddStatusSC.uid=角色 uid")
    local si = add.statusInfo
    ok(si ~= nil, "AddStatusSC.statusInfo 存在")
    if si then
        eq(si.statusId, 30001, "statusId=ResouceConfig.perkId 30001")
        eq(si.creator, A1, "creator=角色 uid")
        eq(si.turns, 0, "turns=0")
        eq(si.gotMonth, 22, "gotMonth=当前 10 + duration 6 * 2 = 22")
        eq(si.gotFrom, 0, "gotFrom=0")
        ok((si.id or 0) >= 1, "状态实例 id>=1")
    end
    local rf = dctx.frames[2].msg
    local r1601
    for _, r in ipairs(rep(rf.res)) do if r.id == 1601 then r1601 = r end end
    ok(r1601 ~= nil, "ResourceRefreshSC 含 1601")
    if r1601 then eq(r1601.value, 1, "ResourceRefreshSC 中 1601 余量=1") end
    local dmOk = lastDrug(ERR_OK)
    ok(dmOk ~= nil and dmOk.actorId == A1, "DrugActorSC.actorId=A1")
    eq(drugStore.resources[1601].value, 1, "1601 扣 2 后余 1")
    eq(SC.getSilver(drugStore), 4915, "丹药使用不再扣银币")
    local st1 = inv.findStatus(drugStore.actors[A1], 30001)
    ok(st1 ~= nil, "A1 拥有 statusId=30001 的状态")
    ok(st1 ~= nil and st1.gotMonth == 22, "store 状态 gotMonth=22")
    local oldId = st1 and st1.id

    -- 续期：再服 1601×1（余 1）→ RemoveStatusSC(1015) → AddStatusSC(1013) → ResourceRefreshSC → DrugActorSC
    use(A1, 1601, 1)
    seqIs(dctx, { TN .. SUB.rm_status, TN .. SUB.add_status, TN .. SUB.res_refresh, TN .. SUB.drug_sc },
        "同种丹药续期")
    local rm = dctx.frames[1].msg
    eq(rm.uid, A1, "RemoveStatusSC.uid=A1")
    eq(rm.id, oldId, "RemoveStatusSC.id=旧状态实例 id")
    local add2 = dctx.frames[2].msg
    local si2 = add2.statusInfo
    ok(si2 ~= nil, "续期 AddStatusSC.statusInfo 存在")
    if si2 then
        eq(si2.statusId, 30001, "续期 statusId 仍为 30001")
        eq(si2.gotMonth, 28, "续期 gotMonth=旧到期 22 + 6 = 28")
        ok(si2.id ~= oldId, "续期生成新实例 id")
    end
    local rf2 = dctx.frames[3].msg
    local r2
    for _, r in ipairs(rep(rf2.res)) do if r.id == 1601 then r2 = r end end
    ok(r2 ~= nil and r2.value == 0, "续期后资源刷新 1601 余量=0")
    lastDrug(ERR_OK)
    eq(drugStore.resources[1601].value, 0, "1601 耗尽为 0")
    local cnt30001 = 0
    for _, st in ipairs(rep(drugStore.actors[A1].statuses)) do if st.statusId == 30001 then cnt30001 = cnt30001 + 1 end end
    eq(cnt30001, 1, "续期后同 statusId 状态只有 1 条（旧实例已替换）")
    local st2 = inv.findStatus(drugStore.actors[A1], 30001)
    ok(st2 ~= nil and st2.gotMonth == 28 and st2.id ~= oldId, "续期后状态实例为新的 gotMonth=28")

    -- 耗尽后再服：拒绝且不产生帧副作用、不改变状态
    use(A1, 1601, 1)
    eq(#dctx.frames, 1, "耗尽后只回 1 帧")
    lastDrug(ERR_INVALID_NUM)
    eq(inv.findStatus(drugStore.actors[A1], 30001).gotMonth, 28, "耗尽后状态不变 gotMonth=28")
    eq(drugStore.resources[1601].value, 0, "耗尽后资源仍为 0")

    -- 另一种药：1801（perkId=30003, duration 12）服 2 → A1 获得第二条状态 gotMonth=10+24=34
    use(A1, 1801, 2)
    seqIs(dctx, { TN .. SUB.add_status, TN .. SUB.res_refresh, TN .. SUB.drug_sc }, "服用不同种丹药")
    local si3 = dctx.frames[1].msg.statusInfo
    ok(si3 ~= nil, "1801 AddStatusSC.statusInfo 存在")
    if si3 then eq(si3.statusId, 30003, "1801 statusId=30003"); eq(si3.gotMonth, 34, "gotMonth=10+12*2=34") end
    lastDrug(ERR_OK)
    eq(drugStore.resources[1801].value, 0, "1801 扣尽为 0")
    eq(#rep(drugStore.actors[A1].statuses), 2, "A1 有两条不同状态")
    ok(inv.findStatus(drugStore.actors[A1], 30001) ~= nil, "服用 1801 不影响已有 30001 状态")

    -- 给 A2 服 1602×1：duration 3 → gotMonth=13
    use(A2, 1602, 1)
    seqIs(dctx, { TN .. SUB.add_status, TN .. SUB.res_refresh, TN .. SUB.drug_sc }, "给 A2 服丹药")
    local si4 = dctx.frames[1].msg.statusInfo
    ok(si4 ~= nil, "A2 AddStatusSC.statusInfo 存在")
    if si4 then eq(si4.statusId, 30002, "A2 statusId=30002"); eq(si4.gotMonth, 13, "A2 gotMonth=10+3=13"); eq(si4.creator, A2, "A2 creator=A2") end
    lastDrug(ERR_OK)
    eq(drugStore.resources[1602].value, 0, "1602 扣尽为 0")
    ok(inv.findStatus(drugStore.actors[A2], 30002) ~= nil, "A2 拥有 30002 状态")
    eq(#rep(drugStore.actors[A2].statuses), 1, "A2 只有一条状态")
end

--------------------------------------------------------------------------------
-- 8) 持久化：编码往返后重登补发（buildLoginFrames）与状态恢复
--------------------------------------------------------------------------------
env.section("存档往返 + 重登补发")
do
    -- 8a) 装备：把 atk8 剑与护甲重新穿到 A1，存档往返后重登补发 EquipmentSC，再重登卸下验证属性回退基准
    clear(ictx)
    inv.equipmentReq(ictx, { uid = A1, equipment = uid.atk8, loc = 0 })
    inv.equipmentReq(ictx, { uid = A1, equipment = uid.armor, loc = 3 })
    eq(invStore.actors[A1].props[PATK], 18, "重登前 A1 PATK=18")
    eq(invStore.actors[A1].props[PDEF], 17, "重登前 A1 PDEF=17")

    local back = roundtrip(invStore)
    ok(type(back) == "table", "存档往返得到表")
    local bA1 = back.actors and back.actors[A1]
    ok(bA1 ~= nil, "往返后 actors[9001] 可用（数字键已还原）")
    if bA1 then
        eq(type(bA1.equip), "table", "往返后 equip 为表")
        eq(bA1.equip and bA1.equip[1], uid.atk8, "往返后 equip[1]=atk8")
        eq(bA1.equip and bA1.equip[4], uid.armor, "往返后 equip[4]=armor")
        eq(bA1.props and bA1.props[PATK], 18, "往返后 props[25]=18")
        eq(bA1.props and bA1.props[PDEF], 17, "往返后 props[26]=17")
        eq(bA1.equipBonus and bA1.equipBonus[PATK], 8, "往返后 equipBonus[25]=8")
        eq(bA1.equipBonus and bA1.equipBonus[PDEF], 12, "往返后 equipBonus[26]=12")
    end
    ok(back.things and back.things[uid.atk8] ~= nil, "往返后 things[atk8] 可用（数字键）")
    eq(back.things and back.things[uid.atk8] and back.things[uid.atk8].goodsId, 1100200, "往返后实例 goodsId 保留")
    eq(SC.getSilver(back), 47500, "往返后银币保留 47500")
    eq(SC.getCrystal(back), 70, "往返后水晶保留 70")
    eq(SC.boughtCount(SC.shopState(back, 21, 100), 21001), 2, "往返后商店限购计数保留")

    local lf = inv.buildLoginFrames(back)
    local eqCount, onlyUid = 0, nil
    for _, f in ipairs(lf) do
        if f.cmdID == THING and f.subID == SUB.eq_sc then eqCount = eqCount + 1; onlyUid = f.msg.uid end
    end
    eq(eqCount, 1, "重登补发：只有 A1（有装备）收到 1 条 EquipmentSC")
    eq(onlyUid, A1, "补发 EquipmentSC.uid=A1")
    local mainFrame
    for _, f in ipairs(lf) do if f.subID == SUB.eq_sc then mainFrame = f end end
    ok(mainFrame ~= nil, "找到补发 EquipmentSC 帧")
    if mainFrame then
        eq(#rep(mainFrame.msg.equipments), 8, "补发 equipments 长度 8")
        eq(arrStr(mainFrame.msg.equipments), tostring(uid.atk8) .. ",0,0," .. tostring(uid.armor) .. ",0,0,0,0",
            "补发装备栏与穿戴一致")
    end
    eq(#lf, 1, "无状态时 buildLoginFrames 只返回 1 帧")

    -- 重登后卸下：用 equipBonus 精确回退 +8 / +12
    local rctx = newCtx(back)
    inv.equipmentReq(rctx, { uid = A1, equipment = uid.atk8, loc = -1 })
    seqIs(rctx, { TN .. SUB.eq_sc, TN .. SUB.brush }, "重登后卸下主手")
    local rbr = rctx.frames[2].msg
    ok(rbr ~= nil and rbr.propID == PATK and rbr.intValue == 10, "重登卸下后 PATK 回退 18-8=10")
    inv.equipmentReq(rctx, { uid = A1, equipment = uid.armor, loc = -1 })
    local rbr2 = rctx.frames[#rctx.frames].msg
    ok(rbr2 ~= nil and rbr2.propID == PDEF and rbr2.intValue == 5, "重登卸甲后 PDEF 回退 17-12=5")
    eq(back.actors[A1].props[PATK], 10, "重登存档 PATK=10")
    eq(back.actors[A1].props[PDEF], 5, "重登存档 PDEF=5")

    -- 8b) 丹药状态：store 编码往返后重登补发 AddStatusSC
    local dback = roundtrip(drugStore)
    eq(dback.resources and dback.resources[1601] and dback.resources[1601].value, 0, "往返后资源 1601 余量 0（未丢失为 nil）")
    eq(dback.resources and dback.resources[1801] and dback.resources[1801].value, 0, "往返后资源 1801 余量 0")
    eq(dback.user and dback.user.props and dback.user.props[P_TIME], 10, "往返后 USER_PROP_TIME=10")
    local stA1 = dback.actors[A1] and dback.actors[A1].statuses
    ok(type(stA1) == "table" and #stA1 == 2, "往返后 A1 有 2 条状态数组")
    local stA2 = dback.actors[A2] and dback.actors[A2].statuses
    ok(type(stA2) == "table" and #stA2 == 1, "往返后 A2 有 1 条状态数组")
    local dlf = inv.buildLoginFrames(dback)
    eq(#dlf, 3, "重登补发 3 条 AddStatusSC（A1 两条 + A2 一条），无 EquipmentSC")
    local byActor = {}
    for _, f in ipairs(dlf) do
        eq(f.cmdID, THING, "补发帧 cmd=THING")
        eq(f.subID, SUB.add_status, "补发帧 subID=AddStatusSC(1013)")
        local aid = f.msg.uid
        local sid = f.msg.statusInfo and f.msg.statusInfo.statusId
        byActor[aid] = byActor[aid] or {}
        byActor[aid][sid] = f.msg.statusInfo
    end
    ok(byActor[A1] ~= nil and byActor[A1][30001] ~= nil, "补发 A1 的 30001 状态")
    ok(byActor[A1] ~= nil and byActor[A1][30003] ~= nil, "补发 A1 的 30003 状态")
    ok(byActor[A2] ~= nil and byActor[A2][30002] ~= nil, "补发 A2 的 30002 状态")
    if byActor[A1] and byActor[A1][30001] then
        eq(byActor[A1][30001].gotMonth, 28, "补发 30001 gotMonth=28")
        eq(byActor[A1][30001].creator, A1, "补发 30001 creator=A1")
        eq(byActor[A1][30001].turns, 0, "补发 30001 turns=0")
    end
    if byActor[A1] and byActor[A1][30003] then eq(byActor[A1][30003].gotMonth, 34, "补发 30003 gotMonth=34") end
    if byActor[A2] and byActor[A2][30002] then eq(byActor[A2][30002].gotMonth, 13, "补发 30002 gotMonth=13"); eq(byActor[A2][30002].creator, A2, "补发 30002 creator=A2") end

    -- 重登后继续服用同种丹药：基于存档里的到期月份续期
    local dctx2 = newCtx(dback)
    trade.shopBuyReq(dctx2, { shopId = 11, itemId = 1115, num = 1, uid = 0 })
    eq(dback.resources[1601].value, 1, "重登后新购 1601 一份")
    clear(dctx2)
    inv.drugActorReq(dctx2, { actorId = A1, resourceId = 1601, num = 1 })
    local addAfter = nil
    for _, f in ipairs(dctx2.frames) do if f.sub == SUB.add_status then addAfter = f.msg end end
    ok(addAfter ~= nil and addAfter.statusInfo ~= nil, "重登后续服产生 AddStatusSC")
    if addAfter and addAfter.statusInfo then
        eq(addAfter.statusInfo.gotMonth, 34, "续期以存档旧到期 28 + 6 = 34")
        eq(addAfter.statusInfo.statusId, 30001, "续期 statusId=30001")
    end
    eq(dctx2.frames[#dctx2.frames].sub, SUB.drug_sc, "续期末帧 DrugActorSC")
    eq(dctx2.frames[#dctx2.frames].msg.errCode, ERR_OK, "续期 errCode=OK")
end

--------------------------------------------------------------------------------
-- 9) 职业穿戴限制（真表形状：JobConfig.weapontypes 可能为空表 / armortype=1..4）
--------------------------------------------------------------------------------
env.section("职业穿戴限制（真表形状）")
do
    local jstore = newStore(100000, 100)
    local jctx = newCtx(jstore)
    trade.shopBuyReq(jctx, { shopId = 21, itemId = 21001, num = 1, uid = A1 })
    local sword = val(jctx.frames[1].msg.goods, 1).uid
    clear(jctx)
    trade.shopBuyReq(jctx, { shopId = 21, itemId = 21003, num = 1, uid = A1 })
    local armor = val(jctx.frames[1].msg.goods, 1).uid
    eq(SC.getCrystal(jstore), 70, "职业测试备货：水晶 100-30=70")

    local TYPE_SLOT = { [11] = 1, [12] = 1, [61] = 2, [72] = 4 }
    local JOBS = {
        [1] = { armortype = 1, weapontypes = {} },          -- 真表实测形状：weapontypes 空表 → 武器放行
        [2] = { armortype = 2, weapontypes = {} },          -- 重甲职业：不能穿 armor=1 的轻甲
        [3] = { armortype = 1, weapontypes = { [11] = true } }, -- 空手用剑
        [4] = { armortype = 1, weapontypes = { [12] = true } }, -- 只能用 type=12，不能用 11
    }
    _G.ConstConfig = { getEquipType = function(self, t) local s = TYPE_SLOT[tonumber(t)]; if s then return { slot = s } end end }
    _G.JobConfig = { get = function(self, occ) return JOBS[tonumber(occ)] end }
    local function setOcc(occ) jstore.actors[A1].props[6] = occ end
    local function tryEquip(eu, loc)
        clear(jctx)
        inv.equipmentReq(jctx, { uid = A1, equipment = eu, loc = loc })
    end

    -- occ=2（armortype=2）穿 armor=1 护甲 → 拒绝
    setOcc(2)
    tryEquip(armor, 3)
    seqIs(jctx, { TN .. SUB.eq_sc }, "职业护甲不匹配 → 只回快照")
    ok(jstore.actors[A1].equip == nil or next(jstore.actors[A1].equip) == nil, "护甲不匹配未写入装备栏")

    -- occ=4（weapontypes={[12]=true}）穿 type=11 剑 → 拒绝
    setOcc(4)
    tryEquip(sword, 0)
    seqIs(jctx, { TN .. SUB.eq_sc }, "weapontypes 非空且不含该类型 → 拒绝")
    eq(jctx.frames[1].msg.uid, A1, "拒绝仍回当前角色快照")

    -- occ=1（armortype=1, weapontypes 空表）穿 type=11 剑 → 允许（真表 weapontypes 全空，不能误拒）
    setOcc(1)
    tryEquip(sword, 0)
    seqIs(jctx, { TN .. SUB.eq_sc, TN .. SUB.brush }, "weapontypes 空表（真表形状）→ 不拦截武器")
    eq(jstore.actors[A1].equip and jstore.actors[A1].equip[1], sword, "occ=1 剑已入主手")
    eq(jstore.actors[A1].props[PATK], 13, "occ=1 攻击 10+3=13")

    -- occ=1 穿 armor=1 护甲 → 允许
    tryEquip(armor, 3)
    seqIs(jctx, { TN .. SUB.eq_sc, TN .. SUB.brush }, "occ=1 穿 armor=1 → 允许")
    eq(jstore.actors[A1].props[PDEF], 17, "occ=1 防御 5+12=17")

    -- occ=1 卸下剑 → 允许
    tryEquip(sword, -1)
    seqIs(jctx, { TN .. SUB.eq_sc, TN .. SUB.brush }, "卸下不受职业限制")
    eq(jctx.frames[2].msg.intValue, 10, "卸下后攻击回 10")

    _G.ConstConfig = nil
    _G.JobConfig = nil
end

print("")
os.exit(env.finish("logic-shop-inventory（商店/背包/装备/丹药）"))
