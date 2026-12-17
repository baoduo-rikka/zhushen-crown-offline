--------------------------------------------------------------------------------
-- logic-login-package.lua —— 登录补发背包帧回归
--
-- 真机 bug：login.flushPendingGroups 的 goodsPending 分支只补发
-- CreateGoodsSC + PackageAddItemSC，从未发 PackageSC。客户端
-- PackagePart:init() 只在 PackageSC 里调用；PackageAddItemSC 直接 addItem，
-- 于是 listener(dataarrive) 抛
--   attempt to index field 'equipments_' (a nil value)
-- 并丢失整个背包。
--
-- 本测试钉死三件事：
--   1. 非空背包：先 CreateGoodsSC（按 uid 升序），最后恰好一帧 PackageSC，
--      items 含全部道具，绝不再补 PackageAddItemSC；
--   2. 空背包：同样发一帧 items 为空的 PackageSC（初始化空包，防日后首件道具崩）；
--   3. PackageSC 可被 pbwrap 编码/解码，items 数量保持一致；补发幂等、pending 清掉。
--------------------------------------------------------------------------------

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local Logic = require "logic.init"
local Store = require "data.store"
local C     = require "logic.const"
local pbwrap = require "logic.pbwrap"
local login = require "logic.login"

local Thing = C.pb.Thing
-- ThingMsg_pb 里这个子命令叫 eCreateGoods（不是 eCreateGoodsSC；后者是消息类名）。
local CREATE_GOODS = Thing.eCreateGoods
local function resetPending(store)
    -- newGame 会带一些默认 pending 标记；本用例只测背包分支，清掉其余补发项。
    store.pending = {}
end

local function findFrames(frames, pred)
    local out = {}
    for _, f in ipairs(frames or {}) do
        if pred(f) then out[#out + 1] = f end
    end
    return out
end

env.section("1. 非空背包：CreateGoodsSC × N + PackageSC × 1，无 PackageAddItemSC")
do
    local store = Store.newGame()
    resetPending(store)
    store.things = {
        [9] = { uid = 9, goodsId = 1009, count = 3, kind = "goods" },
        [2] = { uid = 2, goodsId = 1002, count = 1, kind = "goods" },
        [5] = { uid = 5, goodsId = 1005, count = 1 }, -- 旧存档无 kind，也应当作道具补发
        [11] = { uid = 11, name = "非道具角色" },     -- 无 goodsId，不得塞进背包
    }
    store.pending.goodsPending = true

    local frames = login.flushPendingGroups({ store = store, respond = function() end }, store)
    env.ok(type(frames) == "table", "flush 返回帧列表")
    frames = frames or {}

    local creates = findFrames(frames, function(f) return f.cmdID == C.cmd.THING and f.subID == CREATE_GOODS end)
    local pkgs    = findFrames(frames, function(f) return f.cmdID == C.cmd.THING and f.subID == Thing.ePackageSC end)
    local adds    = findFrames(frames, function(f) return f.cmdID == C.cmd.THING and f.subID == Thing.ePackageAddItemSC end)

    env.eq(#creates, 3, "3 件道具各有一帧 CreateGoodsSC（过滤掉无 goodsId 的角色）")
    env.eq(#pkgs, 1, "恰好一帧 PackageSC")
    env.eq(#adds, 0, "不得再发 PackageAddItemSC（它会绕过 PackagePart:init）")
    env.eq(store.pending.goodsPending, nil, "goodsPending 已消费")
    env.eq(login.flushPendingGroups({ store = store, respond = function() end }, store), nil, "第二拍不重复补发")

    -- CreateGoodsSC 必须在 PackageSC 之前，且 uid 升序（2,5,9）。
    local firstPkg, lastCreate = nil, 0
    local createUids = {}
    for i, f in ipairs(frames) do
        if f.cmdID == C.cmd.THING and f.subID == CREATE_GOODS then
            lastCreate = i
            createUids[#createUids + 1] = f.msg.uid or (f.msg.base and f.msg.base.uid)
        elseif f.cmdID == C.cmd.THING and f.subID == Thing.ePackageSC then
            firstPkg = i
        end
    end
    env.ok(firstPkg ~= nil and lastCreate < firstPkg, "所有 CreateGoodsSC 先于 PackageSC")
    env.eq(createUids[1], 2, "uid 升序第 1 件 = 2")
    env.eq(createUids[2], 5, "uid 升序第 2 件 = 5")
    env.eq(createUids[3], 9, "uid 升序第 3 件 = 9")

    local pkg = pkgs[1] and pkgs[1].msg
    env.ok(pkg ~= nil, "PackageSC msg 存在")
    env.eq(#pkg.items, 3, "PackageSC.items 含 3 件道具")
    env.eq(pkg.items[1], 2, "PackageSC.items[1] = 2")
    env.eq(pkg.items[2], 5, "PackageSC.items[2] = 5")
    env.eq(pkg.items[3], 9, "PackageSC.items[3] = 9")

    -- 线编码往返：确认非空 repeated int32 真的写进字节流并解回 3 项。
    local bytes = pbwrap.encode(pkg)
    env.ok(type(bytes) == "string" and #bytes > 0, "PackageSC 可编码")
    local back = pbwrap.decode("ThingMsg_pb", "PackageSC", bytes)
    env.eq(#back.items, 3, "解码后 items 仍为 3 项")
    env.eq(back.items[1], 2, "解码后 items[1] = 2")
    env.eq(back.items[3], 9, "解码后 items[3] = 9")
end

env.section("2. 空背包：仍发一帧空 PackageSC")
do
    local store = Store.newGame()
    resetPending(store)
    store.things = {}
    store.pending.goodsPending = true

    local frames = login.flushPendingGroups({ store = store, respond = function() end }, store) or {}
    local pkgs = findFrames(frames, function(f) return f.cmdID == C.cmd.THING and f.subID == Thing.ePackageSC end)
    local adds = findFrames(frames, function(f) return f.cmdID == C.cmd.THING and f.subID == Thing.ePackageAddItemSC end)
    env.eq(#pkgs, 1, "空背包也发恰好一帧 PackageSC")
    env.eq(#adds, 0, "空背包不发 PackageAddItemSC")
    env.ok(pkgs[1] and pkgs[1].msg and type(pkgs[1].msg.items) == "table" and #pkgs[1].msg.items == 0,
        "空 PackageSC.items 为空表")
    local bytes = pbwrap.encode(pkgs[1].msg)
    env.ok(type(bytes) == "string", "空 PackageSC 可编码")
    local back = pbwrap.decode("ThingMsg_pb", "PackageSC", bytes)
    env.ok(type(back.items) == "table" and #back.items == 0, "空包解码后 items 为空表")
end

os.exit(env.finish("登录补发背包 PackageSC"))
