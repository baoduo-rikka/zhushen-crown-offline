-- logic-trade.lua —— 商店购买（logic/trade.lua）离线单测
--
-- 覆盖点（每一条都对应真机踩过的坑）：
--   1. req 必须是 ShopBuyCS 解析结果；parse 失败时 handler 不能崩（req=nil 分支）
--   2. 回包 subID 与请求同一个（TradeMsg_pb.eShopBugCSC=1000），不是 CS/SC 两个 id
--   3. 扣钱走 User.props（USER_PROP_SILVER），并补发 ThingBrushPropMsgSC
--   4. ShopConfig 缺失时 goodsid 回落到 itemId（不能因为查不到表就买不到东西）

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local Logic = require "logic.init"
local store_mod = require "data.store"
local trade = require "logic.trade"

Logic.install()

local pass, fail = 0, 0
local function ok(cond, msg)
    if cond then pass = pass + 1
    else fail = fail + 1; print("  FAIL: " .. msg) end
end

-- 假 ctx：收集所有 respond 帧
local function newCtx(store)
    local frames = {}
    return {
        role = "game",
        store = store,
        frames = frames,
        respond = function(cmdID, subID, msg)
            frames[#frames + 1] = { cmd = cmdID, sub = subID, msg = msg }
        end,
        parse = function() return nil end,
        store_dirty = function() end,
    }
end

local store = store_mod.new and store_mod.new() or store_mod.current()
store.accounts = {}
store.actors = {}
store.props = store.props or {}
store.account = { userId = 10001 }

local ctx = newCtx(store)

-- 1) ShopConfig 不在（单测环境没有客户端配置表）→ 回落到 itemId，价格 0
trade.shopBuyReq(ctx, { shopId = 21, itemId = 1640, num = 2, uid = 0 })

ok(#ctx.frames >= 1, "至少要回 1 帧")

local buyFrame, brushFrame
for _, f in ipairs(ctx.frames) do
    if f.cmd == C.cmd.TRADE and f.sub == C.pb.Trade.eShopBugCSC then buyFrame = f end
    if f.cmd == C.cmd.THING and f.sub == C.pb.Thing.eBrushPropSC then brushFrame = f end
end

ok(buyFrame ~= nil, "必须回 ShopBuySC（cmd=3007 sub=1000，与请求同 subID）")
ok(buyFrame and buyFrame.msg.itemId == 1640, "ShopBuySC.itemId 要回显请求的 itemId")
ok(buyFrame and #buyFrame.msg.goods == 1, "ShopBuySC.goods 必须有 1 条（空列表客户端直接 return）")
if buyFrame and #buyFrame.msg.goods == 1 then
    local g = buyFrame.msg.goods[1]
    ok(g.id == 1640, "goods.id 回落到 itemId")
    ok(g.count == 2, "goods.count 要等于购买数量")
    ok(g.type == 4, "goods.type 必须是 REWARD_TYPE.GOODS(4)，不是 ShopConfig 的 SHOP_ITEM_TYPE")
end

-- 2) 无价格时不该发银币帧（brushFrame 只在真的扣钱时才发）
ok(brushFrame == nil, "价格 0 时不应补发银币刷新帧")

-- 3) req=nil（解析失败）时不能抛异常
local okCall = pcall(trade.shopBuyReq, ctx, nil)
ok(okCall, "req=nil 时 handler 不能抛异常")

-- 4) 有价格表时按 prize*num 扣银币，并补发刷帧
local fakeShop = {
    [1640] = { id = 1640, shopid = 21, goodsid = 104, type = 1, prize = 170, crystal_prize1 = 0 },
}
_G.ShopConfig = {
    get = function(_, id) return fakeShop[id] end,
}
local ctx2 = newCtx(store)
-- 先把银币写进 props（ensureUser 内部也会补默认值）
local user = require("logic.thing").ensureUser(store)
user.props[C.prop.USER_PROP_SILVER] = 50000
user.silver = 50000

trade.shopBuyReq(ctx2, { shopId = 21, itemId = 1640, num = 3, uid = 0 })

ok(user.props[C.prop.USER_PROP_SILVER] == 50000 - 170 * 3,
    "银币应扣 prize*num = 510，实际 " .. tostring(user.props[C.prop.USER_PROP_SILVER]))

local brushed = false
for _, f in ipairs(ctx2.frames) do
    if f.cmd == C.cmd.THING and f.sub == C.pb.Thing.eBrushPropSC
        and f.msg.propID == C.prop.USER_PROP_SILVER
        and f.msg.intValue == 50000 - 510 then
        brushed = true
    end
end
ok(brushed, "必须补发 ThingBrushPropMsgSC(USER_PROP_SILVER=49490)，否则顶栏银币不刷新")

_G.ShopConfig = nil

print(string.format("logic-trade: PASS=%d FAIL=%d", pass, fail))
os.exit(fail == 0 and 0 or 1)
