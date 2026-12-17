--------------------------------------------------------------------------------
-- trade.lua —— 商店：打开（ShopOpenCS→ShopOpenSC）与购买（ShopBuyCS→ShopBuySC）
--
-- 【客户端链路（证据）】
--   * 城市杂货铺/市场等资源商店：CityHandler 调 controller_:ShopOpenCS(shopId)
--     → net/GameController.dec: ShopOpenCS{shopId} 发 (eTradeMsg, eShopOpenCS=1001)
--     → net/RunGameState.dec:311 用 ShopOpenSC 接收 → RunGameState:ShopOpenSC
--       (net/RunGameState.dec:2007-2069)：errCode==eErrOK 才按 type 打开窗口；
--       items[i]={id=v.itemId,num=v.num,prize=v.prize,isbuy=(v.isbuy==1),leftTime=v.leftTime}
--     窗口（windows/ShopResBuyWnd.dec）按 ShopConfig:get(itemId).goodsid 查
--     ResouceConfig 过滤/展示，所以 itemId 必须是 ShopConfig 行 id，goods.id 才是资源 id。
--   * 武器/防具商店（ShopWnd，本地窗）：ShopConfig:getShopList(shopId) 取行，
--     购买时 windows/city/ShopWnd.dec:417 调 ShopBuyCS(shopID, shopInfo.id, 1, 角色uid)。
--   * 资源商店购买：windows/ShopResBuySureWnd.dec:153 调 ShopBuyCS(shopID, 商品行id, 购买份数)
--     （num 是资源份数，银币总价 = prize*num；当日限购按份数累计）。
--   * 回包：ShopBuyCS/ShopBuySC 共用 subID 1000（eShopBugCSC），
--     RunGameState:ShopBuySC(net/RunGameState.dec:2114-2138)：
--       #goods<1 直接 return（不弹窗）；
--       ShopConfig:get(itemId).type==GOODS(0) 且 ret.uid>0 → ObtainEquipWnd:init(ret)
--         （windows/notice/ObtainEquipWnd.dec:48-82：ret.uid 是选中的角色 uid，
--           goods[1].uid 才是新装备实例 uid；点确定发 EquipmentCS(角色uid, 装备uid, slot)）；
--       否则 ShopResGainSucWnd 按各 v.type/v.id/v.count 展示奖励（REWARD_TYPE）。
--
-- 【本文件实现】
--   shopOpenReq：用 ShopConfig 真表生成 ShopOpenSC（跳过 goodsid=0/配置缺失的占位行；
--     num 为当日剩余库存，prize 为实际单价（水晶价优先））。
--   shopBuyReq：真机完整配置（ShopConfig+ResouceConfig+EquipmentConfig 全局存在）时：
--     * type=0 GOODS（装备）：校验行/装备配置/数量=1/余额，扣银币或水晶，
--       在 store.things[新uid]={uid,goodsId,count=1,kind="goods"} 建实例，
--       回 ShopBuySC{uid=角色uid, goods={{type=4,id=goodsId,count=1,uid=新uid}}}，
--       随后 CreateGoodsSC(+PackageAddItemSC) 让装备真正入包，并刷货币。
--     * type=1 RESOUCE（资源/药品）：校验商品/数量≤剩余库存/余额，扣款，
--       累加 store.resources[goodsid].value（药水消耗读这里），
--       回 ShopBuySC{goods={{type=5,id=goodsid,count=num}}}，刷货币 + ResourceRefreshSC。
--     * 余额不足/未知商品/非法数量/商店不匹配：回空 goods 的 ShopBuySC（客户端静默返回），
--       不扣款、不发帧、不建实例。
--     * 兼容旧单测：ShopConfig/ResouceConfig/EquipmentConfig 任一缺失（纯 Lua 单测注入
--       假 ShopConfig 的旧路径）→ 走 legacyBuy，保持原 1640/104 购买行为不变。
--
-- 【v6 扩展：资源兑换商店（ShopConfig.type=2 RESOUCE_TRANSFER / 交易节·声望商店）】
--   * ShopOpenSC.type 是 RESOUCE_SHOP_TYPE 而不是 ShopConfig 行 type：
--     1=杂货铺(ShopResBuyWnd) 2=交易节(ShopResTransferWnd) 3=市场 4=声望商店(ShopPrestigeWnd)
--     …… 客户端 RunGameState:ShopOpenSC 用它选窗；旧实现直接回 rows[1].type，
--     声望商店(rows.type=2)会被当成交易节，且 type=2 行以前被当资源行过滤掉 → 窗口打不开。
--   * type=2 行 goodsid 指向 ResourcetransferConfig：
--     消耗 res1..res4 × num1..num4（每份），得到 targetres×targetnum（targetres=0=银币）。
--     买入数量 num 为份数；必须 <= 当日库存(num) 且材料充足；扣料 → 发奖 → 刷银币/资源。
--
-- 【商店状态】store.shops[shopId]={day=worldTime,bought={[itemId]=累计份数}} 随存档保存。
--------------------------------------------------------------------------------
local M = {}

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local SC = require "logic.shopcfg"

local P = C.prop

local REWARD_GOODS   = SC.REWARD_GOODS
local REWARD_RESOUCE = SC.REWARD_RESOUCE

--------------------------------------------------------------------------------
-- 旧路径兼容：ShopConfig 缺失（裸 Lua 单测）或配置不完整时保持原行为
--------------------------------------------------------------------------------
local function legacyShopRow(itemId)
    local cfg = rawget(_G, "ShopConfig")
    if cfg and cfg.get then
        local ok, row = pcall(function() return cfg:get(itemId) end)
        if ok and row then return row end
    end
    return nil
end

local function rewardKindFor(goodsId)
    for _, name in ipairs({ "GoodsConfig", "ItemConfig", "EquipConfig" }) do
        local cfg = rawget(_G, name)
        if cfg and cfg.get then
            local ok, row = pcall(function() return cfg:get(goodsId) end)
            if ok and row then return REWARD_GOODS end
        end
    end
    return REWARD_GOODS
end

local function legacyBrushProp(ctx, uid, propID, value)
    local msg = pbwrap.new("ThingMsg_pb", "ThingBrushPropMsgSC")
    msg.uid = uid
    msg.propID = propID
    msg.valueType = 0
    msg.intValue = value
    ctx.respond(C.cmd.THING, C.pb.Thing.eBrushPropSC, msg)
end

local function legacyBuy(ctx, req, itemId, num)
    local store = ctx.store
    local thing = require "logic.thing"
    local user = thing.ensureUser(store)

    if type(num) ~= "number" or num <= 0 then num = 1 end

    local row = legacyShopRow(itemId)
    local goodsId = (row and row.goodsid) or itemId
    local silverCost = 0
    local crystalCost = 0
    if row then
        local unitCrystal = row.crystal_prize1 or row.crystal_prize or 0
        if unitCrystal and unitCrystal > 0 then
            crystalCost = unitCrystal * num
        else
            silverCost = (row.prize or 0) * num
        end
    end

    local props = user.props
    local silver = props[P.USER_PROP_SILVER] or user.silver or 0
    local crystal = props[P.USER_PROP_CRYSTAL] or user.crystal or 0

    if crystalCost > 0 then
        crystal = crystal - crystalCost
        if crystal < 0 then crystal = 0 end
        props[P.USER_PROP_CRYSTAL] = crystal
        user.crystal = crystal
    end
    if silverCost > 0 then
        silver = silver - silverCost
        if silver < 0 then silver = 0 end
        props[P.USER_PROP_SILVER] = silver
        user.silver = silver
    end

    local sc = pbwrap.new("TradeMsg_pb", "ShopBuySC")
    sc.itemId = itemId
    sc.uid = (store.user and store.user.uid) or 0
    local g = sc.goods:add()
    g.type = rewardKindFor(goodsId)
    g.id = goodsId
    g.count = num
    ctx.respond(C.cmd.TRADE, C.pb.Trade.eShopBugCSC, sc)

    if silverCost > 0 then
        legacyBrushProp(ctx, sc.uid, P.USER_PROP_SILVER, silver)
    end
    if crystalCost > 0 then
        legacyBrushProp(ctx, sc.uid, P.USER_PROP_CRYSTAL, crystal)
    end

    print(string.format("[TRADEDBG] 购买(兼容旧路径) shop=%s item=%s num=%d goods=%d 银币=%d 水晶=%d",
        tostring(req and req.shopId), tostring(itemId), num, goodsId, silver, crystal))
    return nil
end

--------------------------------------------------------------------------------
-- 商店货架读取
--------------------------------------------------------------------------------
local function getShopRows(shopId)
    local cfg = rawget(_G, "ShopConfig")
    if type(cfg) ~= "table" then return nil end
    local rows
    if type(cfg.getShopList) == "function" then
        local ok, r = pcall(function() return cfg:getShopList(shopId) end)
        if ok and type(r) == "table" then rows = r end
    end
    if not rows and type(cfg.datebase) == "table" then
        rows = {}
        for _, r in pairs(cfg.datebase) do
            if type(r) == "table" and tonumber(r.shopid) == tonumber(shopId) then
                rows[#rows + 1] = r
            end
        end
        table.sort(rows, function(a, b) return (tonumber(a.id) or 0) < (tonumber(b.id) or 0) end)
    end
    return rows or {}
end

-- 该行是否是可展示商品
local function rowVisible(row)
    local goodsId = tonumber(row.goodsid) or 0
    if goodsId <= 0 then return false end
    local kind = tonumber(row.type) or 1
    if kind == 0 then
        local ec = SC.cfg("EquipmentConfig")
        if ec == nil then return true end
        return SC.row("EquipmentConfig", goodsId) ~= nil
    end
    if kind == 2 then
        -- 资源兑换行：goodsid 是 ResourcetransferConfig 行 id
        local tc = SC.cfg("ResourcetransferConfig")
        if tc == nil then return false end
        local trow = SC.row("ResourcetransferConfig", goodsId)
        if trow == nil then return false end
        -- 纯掉落/战利品类兑换暂不支持，不展示（避免点了没反应）
        if (tonumber(trow.targetloot) or 0) ~= 0 or (tonumber(trow.loot) or 0) ~= 0 then return false end
        return (tonumber(trow.targetnum) or 0) > 0
    end
    local rc = SC.cfg("ResouceConfig")
    if rc == nil then return kind == 1 end
    return SC.row("ResouceConfig", goodsId) ~= nil
end

-- 把 shopId 归类成 RESOUCE_SHOP_TYPE（客户端 ShopOpenSC 分窗依据）
-- 依据：CityConfig 里 singledayshop (1..9) / prestigeshop (19,29,...) / varietyshop (11,12,...)；
--       声望商店行带 prestige>0 + prestigeLvl；交易节行 type=2 且 prestige=0。
local function shopTypeFor(shopId, rows)
    local sp = rawget(_G, "SpecialShopConfig")
    if type(sp) == "table" then
        local d = sp.dailyShop
        if type(d) == "table" and tonumber(d.shopId) == shopId then return 5 end -- DAILY_SHOP
        local c = sp.chargeShop
        if type(c) == "table" and tonumber(c.shopId) == shopId then return 6 end -- SKU_SHOP
    end
    local first = rows and rows[1]
    if not first then return 0 end
    if (tonumber(first.prestige) or 0) > 0 then return 4 end   -- PRESTIGE_SHOP
    local kind = tonumber(first.type) or 0
    if kind == 1 then return 1 end                              -- VARIETY_SHOP
    if kind == 2 then return 2 end                              -- SINGLEDAY_SHOP（交易节）
    return kind
end

-- 资源/金币读写：金币 id=1 与玩家银币在离线版里互为镜像（见 achievement.lua goldState）
local function ensureRes(store, id)
    store.resources = store.resources or {}
    local r = store.resources[id]
    if type(r) ~= "table" then
        local init = 0
        if id == 1 then
            local u = store.user or {}
            local props = u.props or {}
            init = tonumber(u.silver) or tonumber(props[P.USER_PROP_SILVER]) or 0
        else
            init = tonumber(r) or 0
        end
        r = { value = init, gen = 0, lastYear = 0, curYear = 0 }
        store.resources[id] = r
    end
    r.value = tonumber(r.value) or 0
    return r
end

local function getRes(store, id)
    if id <= 0 then return 0 end
    if id == 1 then return ensureRes(store, 1).value end
    return tonumber(ensureRes(store, id).value) or 0
end

-- 把金币(id=1)变动同步到玩家银币属性（顶栏）
local function syncGoldToSilver(store, user)
    user = user or (store.user or {})
    user.props = user.props or {}
    local g = ensureRes(store, 1).value
    user.silver = g
    user.props[P.USER_PROP_SILVER] = g
    return g
end

--------------------------------------------------------------------------------
-- ShopOpenCS（1001）→ ShopOpenSC（1004）
--------------------------------------------------------------------------------
function M.shopOpenReq(ctx, req)
    local store = ctx.store or {}
    local thing = require "logic.thing"
    local user = thing.ensureUser(store)
    local shopId = tonumber(req and req.shopId) or 0

    local sc = pbwrap.new("TradeMsg_pb", "ShopOpenSC")
    sc.shopId = shopId
    local rows = getShopRows(shopId)
    local shopType = shopTypeFor(shopId, (rows and #rows > 0) and rows or nil)
    sc.type = shopType
    local day = tonumber(user.worldTime) or 1
    sc.day = day

    if not rows or #rows == 0 then
        sc.errCode = SC.err("eErrUnknown", 6666)
        ctx.respond(C.cmd.TRADE, C.pb.Trade.eShopOpenSC or 1004, sc)
        print(string.format("[TRADEDBG] 打开商店失败 shop=%s（ShopConfig 无该商店行）", tostring(shopId)))
        return nil
    end

    local st = SC.shopState(store, shopId, day)
    local count = 0
    for _, row in ipairs(rows) do
        if rowVisible(row) then
            local pr = SC.price(row)
            local has = tonumber(row.has_res_num) or 0
            local id = tonumber(row.id) or 0
            local it = sc.items:add()
            it.itemId = id
            it.num = SC.displayStock(row, st)
            it.prize = (pr.unitCrystal > 0) and pr.unitCrystal or pr.unitSilver
            it.isbuy = (has == 1 and SC.boughtCount(st, id) > 0) and 1 or 0
            it.leftTime = 0
            count = count + 1
        end
    end
    if count == 0 then
        sc.errCode = SC.err("eErrUnknown", 6666)
    else
        sc.errCode = SC.err("eErrOK", 1)
    end
    ctx.respond(C.cmd.TRADE, C.pb.Trade.eShopOpenSC or 1004, sc)
    print(string.format("[TRADEDBG] 打开商店 shop=%s type=%d 商品行=%d day=%s err=%s",
        tostring(shopId), shopType, count, tostring(day), tostring(sc.errCode)))
    return nil
end

--------------------------------------------------------------------------------
-- 背包入库帧（CreateGoodsSC + PackageAddItemSC）
--------------------------------------------------------------------------------
local function emitGoodsFrames(ctx, uid)
    local store = ctx.store
    local t = store.things and store.things[uid]
    if not t then return end
    -- 1) CreateGoodsSC：先在 ThingTable 建立装备实例实体（客户端 GoodsFactory:CreateGoods）
    local sc = pbwrap.new("ThingMsg_pb", "CreateGoodsSC")
    sc.uid = uid
    sc.goodsId = t.goodsId
    sc.num = t.count or 1
    local createSub = (C.pb.Thing and (C.pb.Thing.eCreateGoods or C.pb.Thing.eCreateGoodsSC)) or 1019
    ctx.respond(C.cmd.THING, createSub, sc)
    -- 2) PackageAddItemSC：实体已建好后再加入已初始化的 PackagePart（避免 getThing 为 nil）
    local add = pbwrap.new("ThingMsg_pb", "PackageAddItemSC")
    pbwrap.fillRepeated(add, "items", { uid })
    local addSub = (C.pb.Thing and C.pb.Thing.ePackageAddItemSC) or 1028
    ctx.respond(C.cmd.THING, addSub, add)
end

--------------------------------------------------------------------------------
-- 统一的 ShopBuyCS（1000）处理
--------------------------------------------------------------------------------
function M.shopBuyReq(ctx, req)
    local store = ctx.store or {}
    local thing = require "logic.thing"
    local user = thing.ensureUser(store)

    local itemId = tonumber(req and req.itemId) or 0
    local num = tonumber(req and req.num) or 1
    local reqShop = tonumber(req and req.shopId) or 0
    local reqUid = tonumber(req and req.uid) or 0

    if not SC.fullRuntime() then
        return legacyBuy(ctx, req, itemId, num)
    end

    local row = SC.row("ShopConfig", itemId)
    local function fail(reason)
        SC.respondShopBuy(ctx, itemId, {}, 0)
        print(string.format("[TRADEDBG] 购买拒绝 item=%s num=%s shop=%s 原因=%s",
            tostring(itemId), tostring(num), tostring(reqShop), tostring(reason)))
        return nil
    end
    if not row then return fail("未知商品") end
    if num < 1 or num ~= math.floor(num) then return fail("非法数量") end
    local shopId = tonumber(row.shopid) or reqShop
    if reqShop ~= 0 and reqShop ~= shopId then return fail("商店不匹配") end

    local kind = tonumber(row.type) or 0
    local day = tonumber(user.worldTime) or 1
    local st = SC.shopState(store, shopId, day)
    local pr = SC.price(row)
    local useCrystal = pr.unitCrystal > 0
    local key = SC.boughtKey(itemId)
    local boughtBefore = tonumber(st.bought[key]) or 0
    local base = SC.baseStock(row)
    local has = tonumber(row.has_res_num) or 0

    if kind == 0 then
        -- ===== 装备购买 =====
        local goodsId = tonumber(row.goodsid) or 0
        if goodsId <= 0 or not SC.row("EquipmentConfig", goodsId) then return fail("装备配置不存在") end
        if num ~= 1 then return fail("装备一次只能买 1 件") end
        if has == 1 and base and boughtBefore + 1 > base then return fail("超过限购") end

        if useCrystal then
            local cur = SC.getCrystal(store)
            if cur < pr.unitCrystal then return fail("水晶不足") end
            SC.setCrystal(store, cur - pr.unitCrystal)
        else
            local cur = SC.getSilver(store)
            if cur < pr.unitSilver then return fail("银币不足") end
            SC.setSilver(store, cur - pr.unitSilver)
        end

        local uid = SC.newThingUid(store)
        store.things = store.things or {}
        store.things[uid] = { uid = uid, goodsId = goodsId, count = 1, kind = "goods" }
        st.bought[key] = boughtBefore + 1

        -- 回包：ShopBuySC.uid = 选中的角色 uid；goods[1].uid = 新装备实例 uid
        SC.respondShopBuy(ctx, itemId, {
            { type = REWARD_GOODS, id = goodsId, count = 1, uid = uid },
        }, reqUid)
        if useCrystal then
            SC.brushProp(ctx, user.uid, P.USER_PROP_CRYSTAL, SC.getCrystal(store))
        elseif pr.unitSilver > 0 then
            SC.brushProp(ctx, user.uid, P.USER_PROP_SILVER, SC.getSilver(store))
        end
        emitGoodsFrames(ctx, uid)
        print(string.format("[TRADEDBG] 购买装备 shop=%s item=%d goods=%d 新uid=%d 角色=%d 银币=%d 水晶=%d",
            tostring(shopId), itemId, goodsId, uid, reqUid, SC.getSilver(store), SC.getCrystal(store)))
        return nil
    end

    if kind == 1 then
        -- ===== 资源/药品购买（num = 资源份数） =====
        local goodsId = tonumber(row.goodsid) or 0
        if goodsId <= 0 or not SC.row("ResouceConfig", goodsId) then return fail("资源配置不存在") end
        local cap = base or 9999
        if num > cap then return fail("超过库存/限购") end
        if has == 1 and base and boughtBefore + num > base then return fail("超过限购") end

        if useCrystal then
            local cur = SC.getCrystal(store)
            local cost = pr.unitCrystal * num
            if cur < cost then return fail("水晶不足") end
            SC.setCrystal(store, cur - cost)
        else
            local cur = SC.getSilver(store)
            local cost = pr.unitSilver * num
            if cur < cost then return fail("银币不足") end
            SC.setSilver(store, cur - cost)
        end
        st.bought[key] = boughtBefore + num

        store.resources = store.resources or {}
        local r = store.resources[goodsId]
        if type(r) == "table" then
            r.value = (tonumber(r.value) or 0) + num
        else
            store.resources[goodsId] = { value = (tonumber(r) or 0) + num, gen = 0, lastYear = 0, curYear = 0 }
        end

        SC.respondShopBuy(ctx, itemId, {
            { type = REWARD_RESOUCE, id = goodsId, count = num },
        }, 0)
        if useCrystal then
            SC.brushProp(ctx, user.uid, P.USER_PROP_CRYSTAL, SC.getCrystal(store))
        elseif pr.unitSilver > 0 then
            SC.brushProp(ctx, user.uid, P.USER_PROP_SILVER, SC.getSilver(store))
        end
        -- 资源栏刷新（ResourceRefreshSC）
        local okP, part = pcall(require, "logic.part")
        if okP and type(part) == "table" and type(part.resourceEntries) == "function"
            and type(part.buildResourcePartSC) == "function" then
            local okE, res = pcall(part.resourceEntries, store)
            if okE and res then
                local okM, msg = pcall(part.buildResourcePartSC, res)
                if okM and msg then
                    ctx.respond(C.cmd.THING, C.pb.Thing.eResourceRefreshSC, msg)
                end
            end
        end
        print(string.format("[TRADEDBG] 购买资源 shop=%s item=%d goods=%d num=%d 银币=%d 水晶=%d 资源余量=%s",
            tostring(shopId), itemId, goodsId, num, SC.getSilver(store), SC.getCrystal(store),
            tostring(store.resources[goodsId] and store.resources[goodsId].value)))
        return nil
    end

    if kind == 2 then
        -- ===== 资源兑换（RESOUCE_TRANSFER）：res1..res4 × num1..num4 → targetres × targetnum =====
        local goodsId = tonumber(row.goodsid) or 0
        local tc = SC.row("ResourcetransferConfig", goodsId)
        if not tc then return fail("兑换配置不存在") end
        if (tonumber(tc.targetloot) or 0) ~= 0 or (tonumber(tc.loot) or 0) ~= 0 then
            return fail("暂不支持掉落类兑换")
        end
        local targetRes = tonumber(tc.targetres) or 0
        local targetNum = tonumber(tc.targetnum) or 0
        if targetNum <= 0 then return fail("兑换产出配置为空") end
        local costs = {}
        for i = 1, 4 do
            local rid = tonumber(tc["res" .. i]) or 0
            local rn = tonumber(tc["num" .. i]) or 0
            if rid > 0 and rn > 0 then costs[#costs + 1] = { id = rid, unit = rn } end
        end
        if #costs == 0 then return fail("兑换消耗配置为空") end
        if num < 1 or num ~= math.floor(num) then return fail("非法数量") end
        local stock = base or 9999
        if num > stock then return fail("超过当日库存") end
        if has == 1 and base and boughtBefore + num > base then return fail("超过限购") end
        -- 材料校验（全部满足才扣）
        for _, c in ipairs(costs) do
            local own = getRes(store, c.id)
            if own < c.unit * num then return fail("兑换材料不足 id=" .. tostring(c.id)) end
        end
        local touchedGold = false
        for _, c in ipairs(costs) do
            local r = ensureRes(store, c.id)
            r.value = r.value - c.unit * num
            if c.id == 1 then touchedGold = true end
        end
        st.bought[key] = boughtBefore + num

        local goods
        if targetRes == 0 then
            -- targetres=0 → 银币
            local gain = targetNum * num
            local cur = SC.getSilver(store)
            SC.setSilver(store, cur + gain)
            touchedGold = true
            goods = { { type = SC.REWARD_SILVER, id = 0, count = gain } }
        else
            local r = ensureRes(store, targetRes)
            r.value = r.value + targetNum * num
            goods = { { type = REWARD_RESOUCE, id = targetRes, count = targetNum * num } }
        end

        SC.respondShopBuy(ctx, itemId, goods, 0)
        if touchedGold then
            syncGoldToSilver(store, user)
            SC.brushProp(ctx, user.uid, P.USER_PROP_SILVER, SC.getSilver(store))
        end
        local okP, part = pcall(require, "logic.part")
        if okP and type(part) == "table" and type(part.resourceEntries) == "function"
            and type(part.buildResourcePartSC) == "function" then
            local okE, res = pcall(part.resourceEntries, store)
            if okE and res then
                local okM, msg = pcall(part.buildResourcePartSC, res)
                if okM and msg then
                    ctx.respond(C.cmd.THING, C.pb.Thing.eResourceRefreshSC, msg)
                end
            end
        end
        -- v6 成就埋点：type=2 兑换行 = SINGLEDAY_SHOP(启航节) 交易（global.luac:1143
        -- 注释"SINGLEDAY_SHOP=2 交易节"；String 里 singleDayShop=启航节）。只有材料校验、
        -- 扣料、产出都已成功执行到这里才累计 t30012（真实目标 30012 type19 param189 num2
        -- "参加2次启航节（进行交易）"）。失败分支均已在前面 return，不会记。
        local okA, ach = pcall(require, "logic.achievement")
        if okA and type(ach) == "table" and type(ach.recordEvent) == "function" then
            local proxy = (type(ctx) == "table" and type(ctx.respond) == "function")
                and { respond = ctx.respond } or nil
            pcall(ach.recordEvent, store, "t30012", 1, proxy)
        end
        print(string.format("[TRADEDBG] 兑换 shop=%s item=%d transfer=%d num=%d → res=%d x%d 银币=%d",
            tostring(shopId), itemId, goodsId, num, targetRes, targetNum * num, SC.getSilver(store)))
        return nil
    end

    return fail("暂不支持的商品类型 type=" .. tostring(kind))
end

--------------------------------------------------------------------------------
-- 路由导出：Lead 把 logic.trade 加入 init.lua 的 modules 列表即可自动合入
-- （已存在的 eShopBugCSC 条目会被跳过；eShopOpenCS 为新增）
--------------------------------------------------------------------------------
M.ROUTES = {
    { C.cmd.TRADE, C.pb.Trade.eShopBugCSC, M.shopBuyReq,  "购买商品 ShopBuyCS -> ShopBuySC（1000）" },
    { C.cmd.TRADE, C.pb.Trade.eShopOpenCS, M.shopOpenReq,  "打开资源商店 ShopOpenCS -> ShopOpenSC（1001→1004）" },
}

return M
