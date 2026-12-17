-- logic-workskill.lua —— 铁匠铺/工坊（logic/workskill.lua）离线单测
-- 假配置全部用 pcall/rawget 注入 _G（真机由客户端 allconfigs 注入同名表），
-- 覆盖：强化 / 打造+解锁 / 改造+洗练+回炉+返还 / 分解 / 附魔全子集 / 登录补发 / 存档往返。

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local store_mod = require "data.store"
local THING = require "logic.thing"
local ws = require "logic.workskill"

local pass, fail = 0, 0
local function ok(cond, msg)
    if cond then pass = pass + 1
    else fail = fail + 1; print("  FAIL: " .. tostring(msg)) end
    return cond and true or false
end
local function eq(actual, expected, msg)
    if actual == expected then pass = pass + 1; return true end
    fail = fail + 1
    print(string.format("  FAIL: %s — 期望 %s，实际 %s", tostring(msg), tostring(expected), tostring(actual)))
    return false
end

local WS_CMD = C.pb.Global.eWorkSkillMsg
local SUB = function(name) return require("WorkSkillMsg_pb")[name] end

-- 假 ctx：收集所有 respond 帧
local function newCtx(store)
    local frames = {}
    local dirtyCount = 0
    return {
        role = "game", store = store, frames = frames,
        respond = function(cmdID, subID, msg)
            frames[#frames + 1] = { cmd = cmdID, sub = subID, msg = msg }
        end,
        parse = function() return nil end,
        store_dirty = function() dirtyCount = dirtyCount + 1 end,
        dirtyCount = function() return dirtyCount end,
    }
end
local function findFrame(ctx, sub, pred)
    for _, f in ipairs(ctx.frames) do
        if f.sub == sub and (not pred or pred(f.msg)) then return f end
    end
    return nil
end
local function countFrames(ctx, sub)
    local n = 0
    for _, f in ipairs(ctx.frames) do if f.sub == sub then n = n + 1 end end
    return n
end
local function lastFrame(ctx, sub)
    local r = nil
    for _, f in ipairs(ctx.frames) do if f.sub == sub then r = f end end
    return r
end

--------------------------------------------------------------------------------
-- 假配置
--------------------------------------------------------------------------------
local function fakeCfg(rows, methods)
    local c = { datebase = rows, get = function(_, id) return rows[id] end }
    if methods then for k, v in pairs(methods) do c[k] = v end end
    return c
end

local equipRows = {
    [5000] = { id = 5000, type = 21, slotnum = 2, groupid = 11, rank = 2, name = "测试剑" },
    [5001] = { id = 5001, type = 21, slotnum = 2, groupid = 11, rank = 2, name = "测试剑+1" },
    [5002] = { id = 5002, type = 21, slotnum = 2, groupid = 11, rank = 2, name = "测试剑+2" },
    [5100] = { id = 5100, type = 21, slotnum = 1, groupid = 11, rank = 1, name = "测试匕" },
    [5101] = { id = 5101, type = 22, slotnum = 0, groupid = 0, rank = 1, name = "分解产物" },
    [6000] = { id = 6000, type = 21, slotnum = 0, groupid = 0, rank = 1, name = "打造品" },
}
local fortifyRows = {
    [5000] = { id = 5000, nextid = 5001, pro = 1000000, level = 1, reformrank = 0, heirloomrank = 0,
        res1 = 0, num1 = 10, res2 = 15, num2 = 2, disres1 = 0, disnum1 = 5, disres2 = 15, disnum2 = 1 },
    [5001] = { id = 5001, nextid = 5002, pro = 500000, level = 2, reformrank = 1, heirloomrank = 0,
        res1 = 24, num1 = 1, disres1 = 24, disnum1 = 1 },
}
local function byNextId(id)
    for _, r in pairs(fortifyRows) do
        if r.nextid == id then return r end
    end
    return nil
end
local function rawIdOf(id)
    local cur = id
    for _ = 1, 16 do
        local prev = byNextId(cur)
        if not prev then break end
        cur = prev.id
    end
    return cur
end
_G.FortifyConfig = fakeCfg(fortifyRows, {
    getByNextID = function(_, id) return byNextId(id) end,
    getRawID = function(_, id) return rawIdOf(id) end,
})
_G.EquipmentConfig = fakeCfg(equipRows)

local reformRows = {
    [1] = { id = 1, equipgroup = 11, lvl = 1, groupid = 1, exgroupid = 0, abandon = 0, rank = 5, pro = 0,
        smithlvl = 1, res1 = 15, num1 = 2, disres1 = 15, disnum1 = 1 },
    [2] = { id = 2, equipgroup = 11, lvl = 1, groupid = 1, exgroupid = 0, abandon = 0, rank = 1, pro = 10000,
        smithlvl = 1, res1 = 15, num1 = 2, disres1 = 15, disnum1 = 1 },
    [3] = { id = 3, equipgroup = 11, lvl = 1, groupid = 2, exgroupid = 0, abandon = 0, rank = 3, pro = 10000,
        smithlvl = 1, res1 = 13, num1 = 1, disres1 = 13, disnum1 = 1 },
    [16] = { id = 16, equipgroup = 11, lvl = 2, groupid = 4, exgroupid = 1, abandon = 0, rank = 3, pro = 0,
        smithlvl = 1, res1 = 24, num1 = 1, disres1 = 24, disnum1 = 1 },
    [17] = { id = 17, equipgroup = 11, lvl = 2, groupid = 4, exgroupid = 1, abandon = 0, rank = 1, pro = 10000,
        smithlvl = 1, res1 = 24, num1 = 1, disres1 = 24, disnum1 = 1 },
    [18] = { id = 18, equipgroup = 11, lvl = 2, groupid = 4, exgroupid = 1, abandon = 0, rank = 5, pro = 0,
        smithlvl = 1, res1 = 24, num1 = 1, disres1 = 24, disnum1 = 1 },
    [21] = { id = 21, equipgroup = 11, lvl = 2, groupid = 5, exgroupid = 2, abandon = 0, rank = 1, pro = 10000,
        smithlvl = 1, res1 = 24, num1 = 1, disres1 = 24, disnum1 = 1 },
    [30] = { id = 30, equipgroup = 11, lvl = 1, groupid = 9, exgroupid = 0, abandon = 0, rank = 1, pro = 10000,
        smithlvl = 9, res1 = 15, num1 = 1, disres1 = 15, disnum1 = 1 },
}
_G.ReformConfig = fakeCfg(reformRows)

local dischantRows = {
    [5000] = { id = 5000, split = 0, res1 = 0, num1 = 6.0, res2 = 15, num2 = 0.75 },
    [5100] = { id = 5100, split = 5101, res1 = 0, num1 = 2.0, res2 = 15, num2 = 0 },
    [6000] = { id = 6000, split = 0, res1 = 15, num1 = 1.0 },
}
_G.DischantConfig = fakeCfg(dischantRows)

local formulaRows = {
    [6000] = { id = 6000, name = "打造品", smithylvl = 1, res1 = 0, num1 = 100,
        unlockres1 = 0, unlocknum1 = 10, prestige = -1, prestigeLvl = 0 },
}
_G.FormulaConfig = fakeCfg(formulaRows)

local affixRows = {
    [101] = { id = 101, level = 1, group = 1, rare = 1, equipments = { 1 }, values = { 134, 106, 92 }, randomGroup = 1 },
    [102] = { id = 102, level = 2, group = 1, rare = 1, equipments = { 1 }, values = { 267, 211, 185 }, randomGroup = 1 },
    [201] = { id = 201, level = 1, group = 2, rare = 1, equipments = { 2 }, values = { 134, 106, 92 }, randomGroup = 2 },
    [202] = { id = 202, level = 2, group = 2, rare = 1, equipments = { 2 }, values = { 267, 211, 185 }, randomGroup = 2 },
    [301] = { id = 301, level = 1, group = 3, rare = 2, equipments = { 1 }, values = { 200, 150, 100 }, randomGroup = 3 },
}
_G.AffixesConfig = fakeCfg(affixRows)

local lootRows = {
    [38211] = { rewards = { { type = 5, id = 15, num = 2 }, { type = 2, num = 30 } } },
    [38201] = { rewards = { { type = 5, id = 24, num = 1 } } },
    [38216] = { rewards = { { type = 5, id = 120, num = 5 } } },
    [38312] = { rewards = { { type = 5, id = 15, num = 5 } } },
    [38202] = { rewards = { { type = 5, id = 24, num = 1 } } },
    [38213] = { rewards = { { type = 5, id = 15, num = 1 } } },
    [38203] = { rewards = { { type = 5, id = 24, num = 2 } } },
    [38214] = { rewards = { { type = 5, id = 15, num = 2 } } },
    [38204] = { rewards = { { type = 5, id = 24, num = 1 } } },
    [38215] = { rewards = { { type = 5, id = 15, num = 3 } } },
    [38205] = { rewards = { { type = 5, id = 24, num = 1 } } },
}
_G.LootConfig = fakeCfg(lootRows)

local enchantColor = {
    { id = 1, maxValues = { 0, 0, 0 }, removeLoot = 38211, lockedLoot = 38201 },
    { id = 2, maxValues = { 777, 777, 777 }, removeLoot = 38312, lockedLoot = 38202 },
    { id = 3, maxValues = { 1484, 1484, 1484 }, removeLoot = 38213, lockedLoot = 38203 },
    { id = 4, maxValues = { 2026, 2026, 2026 }, removeLoot = 38214, lockedLoot = 38204 },
    { id = 5, maxValues = { 2522, 2522, 2522 }, removeLoot = 38215, lockedLoot = 38205 },
}
_G.ConstConfig = {
    enchantColor = enchantColor,
    maxMixLock = 38203,
    getEnchantRare = function(_, count, value)
        local rare = enchantColor[1]
        for _, v in ipairs(enchantColor) do
            if v.maxValues[count] >= value then break end
            rare = v
        end
        return rare
    end,
    getReformGuarantee = function(_, idx)
        if idx == 1 then return { slot = 2, exp = 5, maxExp = 600 } end
        if idx == 2 then return { slot = 3, exp = 5, maxExp = 800 } end
        return nil
    end,
}
_G.EnchantLevelUpConfig = fakeCfg({ [1] = { level = 1, lvUpPro = 10000 }, [2] = { level = 2, lvUpPro = 10000 } })
_G.EnchantGroupConfig = fakeCfg({ [1] = { id = 1, minValues = { 134, 106, 92 } } })

--------------------------------------------------------------------------------
-- Store 准备
--------------------------------------------------------------------------------
local store = store_mod.newGame()
THING.ensureUser(store)
local user = store.user
local function setSilver(v) require("logic.shopcfg").setSilver(store, v); user.silver = v end
local function setRes(id, v) store.resources[id] = { value = v, gen = 0, lastYear = 0, curYear = 0 } end
local function resVal(id)
    local r = store.resources[id]
    return type(r) == "table" and r.value or tonumber(r) or 0
end
local function newEquip(goodsId, params, extra)
    local uid = require("logic.shopcfg").newThingUid(store)
    local t = { uid = uid, goodsId = goodsId, itemId = goodsId, count = 1, kind = "goods", params = params or {} }
    if extra then for k, v in pairs(extra) do t[k] = v end end
    store.things[uid] = t
    return t
end
local function countThings()
    local n = 0
    for _ in pairs(store.things or {}) do n = n + 1 end
    return n
end
local function resetMoney()
    setSilver(100000)
    setRes(15, 100)
    setRes(24, 100)
    setRes(13, 100)
    setRes(98, 50)
end

print("== 0) 路由表 / 模块常量")
ok(WS_CMD == 3011, "eWorkSkillMsg 应为 3011")
eq(#ws.ROUTES, 15, "ROUTES 应覆盖 15 条客户端可达协议")
local seen = {}
local allWS = true
for _, r in ipairs(ws.ROUTES) do
    if r[1] ~= WS_CMD then allWS = false end
    if type(r[3]) ~= "function" then allWS = false end
    local key = tostring(r[2])
    if seen[key] then allWS = false end
    seen[key] = true
end
ok(allWS, "全部路由 cmd=3011、handler 为函数、subID 唯一")
ok(seen["1025"] and seen["1131"] and seen["1015"] and seen["1016"], "含错位枚举 1025/1131/1015/1016 路由")

--------------------------------------------------------------------------------
print("== 1) 强化 WorkSkillFortifyCS")
do
    resetMoney()
    local t = newEquip(5000)
    local ctx = newCtx(store)
    ws.setRandom(function() return 0 end)
    local req = { equipUid = t.uid, actorId = 0 }
    ws.fortifyReq(ctx, req)
    local ret = lastFrame(ctx, SUB("eWorkSkillFortifySC"))
    ok(ret ~= nil, "强化必须回 WorkSkillFortifySC(1011)")
    ok(ret and ret.cmd == WS_CMD, "回包 cmd 应为 3011")
    eq(ret and ret.msg.errCode, 1, "强化成功 errCode=eErrOK(1)")
    eq(ret and ret.msg.equipUid, t.uid, "回显 equipUid")
    eq(ret and ret.msg.actorId, 0, "回显 actorId")
    eq(t.goodsId, 5001, "成功后 goodsId 变为 FortifyConfig.nextid")
    local create = findFrame(ctx, C.pb.Thing.eCreateGoods, function(m) return m.uid == t.uid end)
    ok(create ~= nil, "必须先发 CreateGoodsSC 刷新实体")
    eq(create and create.msg.goodsId, 5001, "CreateGoodsSC.goodsId 为新 ID")
    eq(user.props[C.prop.USER_PROP_SILVER], 99990, "银币扣 10")
    eq(resVal(15), 98, "材料 15 扣 2")
    local brush = findFrame(ctx, C.pb.Thing.eBrushPropSC, function(m) return m.propID == C.prop.USER_PROP_SILVER end)
    ok(brush and brush.msg.intValue == 99990, "补发银币刷新帧")
    ok(ctx.dirtyCount() >= 1, "改动后必须 store_dirty")

    -- 下一次强化 5001→5002：pro=500000，rng=0.99 → 失败(19) 但扣材料不改 ID
    t.params = { [0] = 2 }   -- 5001 需要前置改造槽 slot0（reformrank=1）
    ws.setRandom(function() return 0.99 end)
    local ctx2 = newCtx(store)
    ws.fortifyReq(ctx2, { equipUid = t.uid, actorId = 0 })
    local ret2 = lastFrame(ctx2, SUB("eWorkSkillFortifySC"))
    eq(ret2 and ret2.msg.errCode, 19, "概率失败 errCode=eErrForityFailed(19)")
    eq(t.goodsId, 5001, "失败不改变 goodsId")
    eq(resVal(24), 99, "失败仍消耗材料 24×1")
    ok(findFrame(ctx2, C.pb.Thing.eCreateGoods, function(m) return m.uid == t.uid end) == nil,
        "失败不应发 CreateGoodsSC")
    -- 5001 需要前置改造槽 slot0
    ws.setRandom(function() return 0 end)
    local t2 = newEquip(5001, {})
    local ctx3 = newCtx(store)
    ws.fortifyReq(ctx3, { equipUid = t2.uid, actorId = 0 })
    local ret3 = lastFrame(ctx3, SUB("eWorkSkillFortifySC"))
    ok(ret3 and ret3.msg.errCode ~= 1 and ret3.msg.errCode ~= 19, "前置改造未打时拒绝强化")
    eq(t2.goodsId, 5001, "拒绝时 goodsId 不变")

    -- 银币不足
    local t3 = newEquip(5000)
    resetMoney(); setSilver(5)
    local ctx4 = newCtx(store)
    ws.fortifyReq(ctx4, { equipUid = t3.uid, actorId = 0 })
    local ret4 = lastFrame(ctx4, SUB("eWorkSkillFortifySC"))
    eq(ret4 and ret4.msg.errCode, 21, "银币不足返回 eErrNotEnoughSilver(21)")
    eq(t3.goodsId, 5000, "银币不足不改变装备")
    eq(resVal(15), 100, "银币不足不扣材料")

    -- 材料不足
    setSilver(100000); setRes(15, 1)
    local ctx5 = newCtx(store)
    ws.fortifyReq(ctx5, { equipUid = t3.uid, actorId = 0 })
    local ret5 = lastFrame(ctx5, SUB("eWorkSkillFortifySC"))
    eq(ret5 and ret5.msg.errCode, 2, "材料不足返回 eInvalidNum(2)")
    eq(user.props[C.prop.USER_PROP_SILVER], 100000, "材料不足不扣银币")
    eq(t3.goodsId, 5000, "材料不足不改变装备")

    -- 未知装备 / 无 FortifyConfig / req=nil
    local ctx6 = newCtx(store)
    ws.fortifyReq(ctx6, { equipUid = 999999, actorId = 0 })
    eq(lastFrame(ctx6, SUB("eWorkSkillFortifySC")).msg.errCode, 2, "未知装备实例返回 eInvalidNum")
    local tNo = newEquip(5100)
    local ctx7 = newCtx(store)
    ws.fortifyReq(ctx7, { equipUid = tNo.uid, actorId = 0 })
    ok(lastFrame(ctx7, SUB("eWorkSkillFortifySC")).msg.errCode ~= 1, "无 FortifyConfig 的装备不可强化")
    local ctx8 = newCtx(store)
    ok(pcall(ws.fortifyReq, ctx8, nil), "req=nil 不抛异常")
    ws.setRandom(nil)
end

--------------------------------------------------------------------------------
print("== 2) 打造与配方解锁 WorkSkillFormula*")
do
    resetMoney()
    local ctx = newCtx(store)
    ws.formulaReq(ctx, { id = 6000 })
    local r0 = lastFrame(ctx, SUB("eWorkSkillFormulaSC"))
    ok(r0 and r0.msg.errCode ~= 1, "未解锁配方不能打造")
    eq(r0 and r0.msg.equipUid, 0, "失败 equipUid=0")
    eq(user.props[C.prop.USER_PROP_SILVER], 100000, "未解锁不扣钱")
    ok(store.formulas == nil or #store.formulas == 0, "不产生配方记录")

    -- 解锁
    local ctxU = newCtx(store)
    ws.formulaUnlockReq(ctxU, { id = 6000 })
    local ru = lastFrame(ctxU, SUB("eWorkSkillFormulaUnlockSC"))
    eq(ru and ru.msg.errCode, 1, "解锁成功")
    eq(ru and ru.msg.id, 6000, "解锁回显 id")
    eq(user.props[C.prop.USER_PROP_SILVER], 99990, "解锁扣银币 10")
    ok(type(store.formulas) == "table" and store.formulas[1] == 6000, "配方写入 store.formulas")
    -- 重复解锁幂等：不重复扣钱
    local ctxU2 = newCtx(store)
    ws.formulaUnlockReq(ctxU2, { id = 6000 })
    eq(lastFrame(ctxU2, SUB("eWorkSkillFormulaUnlockSC")).msg.errCode, 1, "重复解锁仍返回 OK")
    eq(user.props[C.prop.USER_PROP_SILVER], 99990, "重复解锁不重复扣钱")
    eq(#store.formulas, 1, "配方列表不重复")
    -- 未知配方
    local ctxU3 = newCtx(store)
    ws.formulaUnlockReq(ctxU3, { id = 7777 })
    eq(lastFrame(ctxU3, SUB("eWorkSkillFormulaUnlockSC")).msg.errCode, 6666, "未知配方返回 eErrUnknown")

    -- 解锁了但钱不够
    setSilver(50)
    local ctxF0 = newCtx(store)
    local beforeCraft = countThings()
    ws.formulaReq(ctxF0, { id = 6000 })
    eq(lastFrame(ctxF0, SUB("eWorkSkillFormulaSC")).msg.errCode, 21, "打造银币不足返回 21")
    eq(countThings(), beforeCraft, "打造失败不产出装备")
    ok(findFrame(ctxF0, C.pb.Thing.eCreateGoods) == nil, "打造失败不发 CreateGoodsSC")

    -- 成功打造
    setSilver(1000)
    local before = countThings()
    local ctxF = newCtx(store)
    ws.formulaReq(ctxF, { id = 6000 })
    local rf = lastFrame(ctxF, SUB("eWorkSkillFormulaSC"))
    eq(rf and rf.msg.errCode, 1, "打造成功")
    eq(rf and rf.msg.id, 6000, "回显 id")
    ok(rf and rf.msg.equipUid > 0, "回包 equipUid 为新实例")
    eq(user.props[C.prop.USER_PROP_SILVER], 900, "打造扣 100 银币")
    eq(countThings(), before + 1, "产出 1 件装备")
    local nt = store.things[rf.msg.equipUid]
    ok(nt and nt.goodsId == 6000, "新装备 goodsId=6000")
    local create = findFrame(ctxF, C.pb.Thing.eCreateGoods, function(m) return m.uid == rf.msg.equipUid end)
    ok(create ~= nil, "打造发 CreateGoodsSC")
    local add = findFrame(ctxF, C.pb.Thing.ePackageAddItemSC)
    ok(add and add.msg.items[1] == rf.msg.equipUid, "打造发 PackageAddItemSC 且含新 uid")
    ok(store.achievement and store.achievement.counters and store.achievement.counters.t20021 == 1,
        "打造成功记成就 t20021=1")
    -- 未知配方打造
    local ctxF3 = newCtx(store)
    ws.formulaReq(ctxF3, { id = 9999 })
    ok(lastFrame(ctxF3, SUB("eWorkSkillFormulaSC")).msg.errCode ~= 1, "未知配方不可打造")
end

--------------------------------------------------------------------------------
print("== 3) 改造 / 洗练 / 回炉 / 返还")
do
    resetMoney()
    -- 3.1 改造 slot0 group=1
    local t = newEquip(5000, {})
    local ctx = newCtx(store)
    ws.setRandom(function() return 0 end)
    ws.reformReq(ctx, { equipUid = t.uid, actorId = 0, groupId = 1 })
    local r = lastFrame(ctx, SUB("eWorkSkillReformSC"))
    eq(r and r.msg.errCode, 1, "改造成功")
    eq(r and r.msg.loc, 0, "回传槽位 0")
    eq(t.params[0], 2, "params[0] 写入加权选中的改造行(pro=10000)")
    eq(resVal(15), 98, "改造消耗 res15×2")
    local create = findFrame(ctx, C.pb.Thing.eCreateGoods, function(m) return m.uid == t.uid end)
    ok(create ~= nil, "改造成功发 CreateGoodsSC")
    ok(create and create.msg.params[1] == 2, "CreateGoodsSC.params[1] 对应 params[0]=2（0 基）")
    -- 非法 group
    local ctx2 = newCtx(store)
    local tBad = newEquip(5000, {})
    ws.reformReq(ctx2, { equipUid = tBad.uid, actorId = 0, groupId = 99 })
    ok(lastFrame(ctx2, SUB("eWorkSkillReformSC")).msg.errCode ~= 1, "不存在/不匹配的 groupId 拒绝")
    ok(tBad.params[0] == nil, "拒绝时不写 params")
    -- 材料不足
    local ctx3 = newCtx(store)
    local tPoor = newEquip(5000, {})
    setRes(15, 1)
    ws.reformReq(ctx3, { equipUid = tPoor.uid, actorId = 0, groupId = 1 })
    eq(lastFrame(ctx3, SUB("eWorkSkillReformSC")).msg.errCode, 2, "改造材料不足返回 2")
    ok(tPoor.params[0] == nil, "材料不足不写 params")
    -- 槽位不足（slotnum=1 的 5100 只允许 1 格）
    setRes(15, 100)
    local t1 = newEquip(5100, {})
    local ctx4 = newCtx(store)
    ws.reformReq(ctx4, { equipUid = t1.uid, actorId = 0, groupId = 1 })
    eq(lastFrame(ctx4, SUB("eWorkSkillReformSC")).msg.errCode, 1, "slotnum=1 第一格改造成功")
    local ctx5 = newCtx(store)
    ws.reformReq(ctx5, { equipUid = t1.uid, actorId = 0, groupId = 3 })
    eq(lastFrame(ctx5, SUB("eWorkSkillReformSC")).msg.errCode, 12, "槽位已满返回 eOperationWrong(12)")
    -- 铁匠铺等级不足（smithlvl=9）
    local ctx6 = newCtx(store)
    local tS = newEquip(5000, {})
    ws.reformReq(ctx6, { equipUid = tS.uid, actorId = 0, groupId = 9 })
    eq(lastFrame(ctx6, SUB("eWorkSkillReformSC")).msg.errCode, 13, "铁匠铺等级不足返回 eIneligible(13)")

    -- 3.2 改造第二格：前置 exgroupid 必须来自 slot0 的 groupid(=1)
    local t2 = newEquip(5000, { [0] = 2 })   -- 2 是 lvl1 group1
    local ctxR2 = newCtx(store)
    ws.reformReq(ctxR2, { equipUid = t2.uid, actorId = 0, groupId = 4 })
    local r2 = lastFrame(ctxR2, SUB("eWorkSkillReformSC"))
    eq(r2 and r2.msg.errCode, 1, "第二格改造(前置 ex=1) 成功")
    eq(r2 and r2.msg.loc, 1, "loc=1")
    eq(t2.params[1], 17, "params[1]=17(pro=10000 行)")
    ok(store.achievement and store.achievement.counters and (store.achievement.counters.t20022 or 0) >= 1,
        "填满第二格记录成就 t20022")
    -- 前置不匹配：slot0=3(group2) 却要 group4(ex=1) 应拒绝
    local ctxR3 = newCtx(store)
    local tMis = newEquip(5000, { [0] = 3 })
    ws.reformReq(ctxR3, { equipUid = tMis.uid, actorId = 0, groupId = 4 })
    ok(lastFrame(ctxR3, SUB("eWorkSkillReformSC")).msg.errCode ~= 1, "前置 exgroupid 不匹配拒绝")

    -- 3.3 洗练：loc=1，当前 16(rank3, pro=0)，候选 17(rank1, pro=10000)
    resetMoney()
    local tw = newEquip(5000, { [0] = 2, [1] = 16 })
    local ctxW = newCtx(store)
    ws.setRandom(function() return 0 end)
    ws.reformWashReq(ctxW, { equipUid = tw.uid, actorId = 0, loc = 1, isDouble = 0 })
    local rw = lastFrame(ctxW, SUB("eWorkSkillReformWashSC"))
    eq(rw and rw.msg.errCode, 1, "洗练成功")
    eq(rw and rw.msg.loc, 1, "回显 loc=1")
    eq(rw and rw.msg.reform, 17, "洗练结果 reform=17")
    eq(tw.params[1], 17, "params[1] 更新为 17")
    eq(resVal(98), 49, "REFORMNUM=0 时消耗重塑结晶 98×1")
    eq(resVal(24), 99, "洗练消耗改造行 needRes")
    local rm = findFrame(ctxW, SUB("eWorkSkillReformUpdateRemodelingSC"))
    ok(rm and rm.msg.RemodelingAddValue == 100, "loc>=1 先发 RemodelingSC(add=100)")
    eq(tw.params[4], 100, "保底进度写入 params[4]")
    ok(findFrame(ctxW, C.pb.Thing.eCreateGoods, function(m) return m.uid == tw.uid end) ~= nil,
        "洗练发 CreateGoodsSC 刷新")
    -- 用 REFORMNUM 抵扣 + isDouble
    tw.params[9] = 2
    local ctxW2 = newCtx(store)
    ws.reformWashReq(ctxW2, { equipUid = tw.uid, actorId = 0, loc = 1, isDouble = 1 })
    eq(lastFrame(ctxW2, SUB("eWorkSkillReformWashSC")).msg.errCode, 1, "有 REFORMNUM 时可洗练")
    eq(tw.params[9], 1, "REFORMNUM 扣 1")
    eq(resVal(98), 49, "REFORMNUM>0 不消耗资源 98")
    eq(tw.params[4], 200, "REFORMNUM>0 时本次进度 +100(合计 200)")
    local rm2 = findFrame(ctxW2, SUB("eWorkSkillReformUpdateRemodelingSC"))
    ok(rm2 and rm2.msg.RemodelingAddValue == 100, "本次 RemodelingAddValue=100")
    -- 材料不足
    setRes(98, 0)
    tw.params[9] = 0
    local ctxW3 = newCtx(store)
    ws.reformWashReq(ctxW3, { equipUid = tw.uid, actorId = 0, loc = 1 })
    eq(lastFrame(ctxW3, SUB("eWorkSkillReformWashSC")).msg.errCode, 2, "重塑结晶不足返回 2")
    eq(tw.params[1], 17, "材料不足不改变改造结果")
    -- 满品阶 rank5 不可洗练
    resetMoney()
    local t5 = newEquip(5000, { [0] = 2, [1] = 18 })
    local ctxW4 = newCtx(store)
    ws.reformWashReq(ctxW4, { equipUid = t5.uid, actorId = 0, loc = 1 })
    eq(lastFrame(ctxW4, SUB("eWorkSkillReformWashSC")).msg.errCode, 13, "rank=5 不可洗练(13)")
    -- 保底：进度已满 → 结果品阶不低于当前(rank3)
    local tg = newEquip(5000, { [0] = 2, [1] = 16, [4] = 600 })
    local ctxW5 = newCtx(store)
    ws.setRandom(function() return 0 end)
    ws.reformWashReq(ctxW5, { equipUid = tg.uid, actorId = 0, loc = 1 })
    local rg = lastFrame(ctxW5, SUB("eWorkSkillReformWashSC"))
    eq(rg and rg.msg.errCode, 1, "满保底进度洗练成功")
    ok(tg.params[1] == 16 or tg.params[1] == 18, "保底时不掉到 rank1(17)")
    eq(tg.params[4], 0, "保底触发后进度清零")
    -- 非法槽位
    local ctxW6 = newCtx(store)
    ws.reformWashReq(ctxW6, { equipUid = tg.uid, actorId = 0, loc = 2 })
    ok(lastFrame(ctxW6, SUB("eWorkSkillReformWashSC")).msg.errCode ~= 1, "空槽位洗练拒绝")
    ws.setRandom(nil)

    -- 3.4 回炉：5001(+1) + 改造 [2,17] → 回到 5000，返还 disres
    resetMoney()
    local tc = newEquip(5001, { [0] = 2, [1] = 17 })
    local ctxC = newCtx(store)
    ws.reformClearReq(ctxC, { equipUid = tc.uid, actorId = 0 })
    local rc = lastFrame(ctxC, SUB("eWorkSkillReformClearSC"))
    eq(rc and rc.msg.errCode, 1, "回炉成功")
    eq(tc.goodsId, 5000, "回炉回到 raw ID=5000")
    eq(tc.params[0], 0, "改造槽 0 清空")
    eq(tc.params[1], 0, "改造槽 1 清空")
    -- 返还：改造 [2: 15×1, 17: 24×1] + fortify getByNextID(5001)=row5000 disres 银币5 + 15×1
    eq(resVal(24), 101, "返还 res24×1")
    eq(resVal(15), 102, "返还 res15×1(改造行2)+res15×1(强化行5000)")
    eq(user.props[C.prop.USER_PROP_SILVER], 100005, "返还银币 5")
    local clearCreate = findFrame(ctxC, C.pb.Thing.eCreateGoods, function(m) return m.uid == tc.uid end)
    ok(clearCreate and clearCreate.msg.goodsId == 5000, "回炉发 CreateGoodsSC(rawId)")
    -- 再回炉无内容
    local ctxC2 = newCtx(store)
    ws.reformClearReq(ctxC2, { equipUid = tc.uid, actorId = 0 })
    eq(lastFrame(ctxC2, SUB("eWorkSkillReformClearSC")).msg.errCode, 12, "无可回炉内容返回 12")

    -- 3.5 返还 Com：回包字段 equip + res/resNum
    resetMoney()
    local tcom = newEquip(5001, { [0] = 2 })
    local ctxCom = newCtx(store)
    ws.comReq(ctxCom, { equip = tcom.uid })
    local rcom = lastFrame(ctxCom, SUB("eWorkSkillComCSC"))
    ok(rcom ~= nil, "返还回包 subID=1016(与请求同)")
    eq(rcom and rcom.msg.errCode, 1, "返还成功")
    eq(rcom and rcom.msg.equip, tcom.uid, "WorkSkillComSC.equip 回显")
    eq(tcom.goodsId, 5000, "返还回到 raw ID")
    ok(rcom and #rcom.msg.res >= 1 and #rcom.msg.res == #rcom.msg.resNum, "res/resNum 成对返回")
    -- 非法装备
    local ctxCom2 = newCtx(store)
    ws.comReq(ctxCom2, { equip = 999999 })
    eq(lastFrame(ctxCom2, SUB("eWorkSkillComCSC")).msg.errCode, 2, "返还不存在装备返回 2")
end

--------------------------------------------------------------------------------
print("== 4) 分解 WorkSkillDischantCS")
do
    resetMoney()
    -- rng=0 → 0.75 的小数位判定 < 0.75 成立 → 额外 +1
    ws.setRandom(function() return 0 end)
    local t = newEquip(5000)
    local ctx = newCtx(store)
    ws.dischantReq(ctx, { equip = t.uid })
    local r = lastFrame(ctx, SUB("eWorkSkillDischantCSC"))
    eq(r and r.msg.errCode, 1, "分解成功")
    eq(r and r.msg.equip, t.uid, "回显 equip")
    ok(store.things[t.uid] == nil, "原装备从 store.things 移除")
    local rm = findFrame(ctx, C.pb.Thing.ePackageRemoveItemSC)
    ok(rm and rm.msg.items[1] == t.uid, "发 PackageRemoveItemSC 移除原装备")
    eq(user.props[C.prop.USER_PROP_SILVER], 100006, "res1=0 银币 +6")
    eq(resVal(15), 101, "res15 0.75→1 (rng=0)")
    eq(r.msg.res[1], 0, "res[1]=0(银币)")
    eq(r.msg.resNum[1], 6, "resNum[1]=6")
    eq(r.msg.res[2], 15, "res[2]=15")
    eq(r.msg.resNum[2], 1, "resNum[2]=1")

    -- rng=0.9 → 0.75 小数位不中 → 只得 0
    ws.setRandom(function() return 0.9 end)
    local tb = newEquip(5000)
    local ctxB = newCtx(store)
    ws.dischantReq(ctxB, { equip = tb.uid })
    eq(lastFrame(ctxB, SUB("eWorkSkillDischantCSC")).msg.errCode, 1, "分解成功(小数不中)")
    eq(resVal(15), 101, "小数位未命中时不加 res15")
    eq(user.props[C.prop.USER_PROP_SILVER], 100012, "银币仍 +6")

    -- split>0：额外产出一件 5101
    ws.setRandom(function() return 0 end)
    local ts = newEquip(5100)
    local beforeN = 0; for _ in pairs(store.things) do beforeN = beforeN + 1 end
    local ctxS = newCtx(store)
    ws.dischantReq(ctxS, { equip = ts.uid })
    eq(lastFrame(ctxS, SUB("eWorkSkillDischantCSC")).msg.errCode, 1, "split 装备分解成功")
    local afterN = 0; for _ in pairs(store.things) do afterN = afterN + 1 end
    eq(afterN, beforeN, "移除 1 件 + split 产出 1 件 = 数量不变")
    local add = findFrame(ctxS, C.pb.Thing.ePackageAddItemSC)
    ok(add ~= nil, "split 产出发 PackageAddItemSC")
    local newT = add and store.things[add.msg.items[1]]
    ok(newT and newT.goodsId == 5101, "split 产出 goodsId=5101")
    ok(findFrame(ctxS, C.pb.Thing.eCreateGoods, function(m) return newT and m.uid == newT.uid end) ~= nil,
        "split 产出先发 CreateGoodsSC")

    -- 已穿戴拒绝
    resetMoney()
    local te = newEquip(5000)
    store.actors[888] = { uid = 888, equip = { [1] = te.uid } }
    local ctxE = newCtx(store)
    ws.dischantReq(ctxE, { equip = te.uid })
    eq(lastFrame(ctxE, SUB("eWorkSkillDischantCSC")).msg.errCode, 12, "已穿戴装备不可分解")
    ok(store.things[te.uid] ~= nil, "拒绝时不删除装备")
    store.actors[888] = nil

    -- 无 DischantConfig
    local tn = newEquip(5101)
    local ctxN = newCtx(store)
    ws.dischantReq(ctxN, { equip = tn.uid })
    ok(lastFrame(ctxN, SUB("eWorkSkillDischantCSC")).msg.errCode ~= 1, "无 DischantConfig 不可分解")
    ok(store.things[tn.uid] ~= nil, "不可分解时不删除")
    -- 不存在
    local ctxU = newCtx(store)
    ws.dischantReq(ctxU, { equip = 12345678 })
    eq(lastFrame(ctxU, SUB("eWorkSkillDischantCSC")).msg.errCode, 2, "不存在装备返回 2")
    ws.setRandom(nil)
end

--------------------------------------------------------------------------------
print("== 5) 附魔（同步/锁定/合成/镶嵌/卸下/分解/调试）")
do
    store.enchantments = nil
    store.nextEnchantUid = nil
    resetMoney()

    -- 5.1 同步空
    local ctx = newCtx(store)
    ws.syncEnchantmentReq(ctx, { userId = 1 })
    local sync = lastFrame(ctx, SUB("eWorkSkillSyncEnchantmentSC"))
    ok(sync ~= nil, "同步必须回 WorkSkillSyncEnchantmentSC(1023)")
    eq(#sync.msg.info, 0, "初始无符文")
    eq(sync.msg.isTail, false, "全量同步 isTail=false")

    -- 5.2 调试随机符文 group=1 → 101（等级1，槽位1 兼容）
    local ctxD = newCtx(store)
    ws.setRandom(function() return 0 end)
    ws.randomEnchantmentReq(ctxD, { groupId = 1 })
    local single = lastFrame(ctxD, SUB("eWorkSkillSyncSingleEnchantmentSC"))
    ok(single ~= nil, "调试随机回 eWorkSkillSyncSingleEnchantmentSC(1024)")
    eq(#single.msg.info, 1, "单条同步 1 个符文")
    local uid1 = single.msg.info[1].uid
    ok(uid1 > 0, "新符文 uid>0")
    eq(single.msg.info[1].affixed[1], 101, "随机结果 affix=101")
    eq(store.enchantments[uid1].equipUid, 0, "新符文在库存(equipUid=0)")

    -- 5.3 再生成两个同符文（group=1 → 101），用于合成/分解/锁定测试
    local function addRune(affixed, level, equipUid, locked)
        local uid = (store.nextEnchantUid or uid1) + 1
        store.nextEnchantUid = uid
        store.enchantments[uid] = { uid = uid, level = level or 1, affixed = affixed,
            equipUid = equipUid or 0, isLocked = locked or false }
        return uid
    end
    local uid2 = addRune({ 101 }, 1)
    local uid3 = addRune({ 101 }, 1)
    local uid4 = addRune({ 301 }, 1)   -- rare2, 只兼容槽位1
    local uid5 = addRune({ 201 }, 1)   -- 只兼容槽位2

    -- 5.4 锁定切换
    local ctxL = newCtx(store)
    ws.updateEnchantLockReq(ctxL, { uid = { uid2 }, reserve = 1 })
    local lsc = lastFrame(ctxL, SUB("eWorkSkillUpdateEnchantmentLockSC"))
    ok(lsc and lsc.msg.lock == true, "锁定切换 → lock=true")
    eq(lsc and lsc.msg.uid[1], uid2, "回显生效 uid")
    eq(store.enchantments[uid2].isLocked, true, "存库 isLocked=true")
    local ctxL2 = newCtx(store)
    ws.updateEnchantLockReq(ctxL2, { uid = { uid2 } })
    eq(lastFrame(ctxL2, SUB("eWorkSkillUpdateEnchantmentLockSC")).msg.lock, false, "再次切换 → lock=false")
    eq(store.enchantments[uid2].isLocked, false, "存库 isLocked=false")

    -- 5.5 分解：锁定的拒绝；不存在的拒绝；正常分解得非法返回
    store.enchantments[uid2].isLocked = true
    local ctxDec0 = newCtx(store)
    ws.decomposeEnchantmentReq(ctxDec0, { uid = { uid2 } })
    eq(lastFrame(ctxDec0, SUB("eWorkSkillDecomposeEnchantmentSC")).msg.errCode, 12, "锁定符文不可分解")
    ok(store.enchantments[uid2] ~= nil, "锁定符文不删除")
    store.enchantments[uid2].isLocked = false
    local ctxDec1 = newCtx(store)
    ws.decomposeEnchantmentReq(ctxDec1, { uid = { uid2, 99999 } })
    eq(lastFrame(ctxDec1, SUB("eWorkSkillDecomposeEnchantmentSC")).msg.errCode, 2, "含不存在 uid 整单拒绝")
    ok(store.enchantments[uid2] ~= nil, "整单拒绝不部分删除")

    -- 正常分解 uid4（301, total=200 → rare1 removeLoot=38211: res15×2 + 银币30）
    local woodBefore = resVal(15)
    local silverBefore = user.props[C.prop.USER_PROP_SILVER]
    local ctxDec2 = newCtx(store)
    ws.decomposeEnchantmentReq(ctxDec2, { uid = { uid4 } })
    local dsc = lastFrame(ctxDec2, SUB("eWorkSkillDecomposeEnchantmentSC"))
    eq(dsc and dsc.msg.errCode, 1, "分解符文成功")
    ok(store.enchantments[uid4] == nil, "符文从库存删除")
    eq(dsc.msg.uid[1], uid4, "回包 uid 含已删符文")
    eq(resVal(15), woodBefore + 2, "分解返还 res15×2")
    eq(user.props[C.prop.USER_PROP_SILVER], silverBefore + 30, "分解返还银币 30")
    ok(#dsc.msg.res == 2 and dsc.msg.resNum[1] == 2 and dsc.msg.resNum[2] == 30, "res/resNum 成对回显")
    local wb = findFrame(ctxDec2, C.pb.Thing.eBrushPropSC, function(m) return m.propID == C.prop.USER_PROP_SILVER end)
    ok(wb and wb.msg.intValue == silverBefore + 30, "分解发银币刷新帧")

    -- 5.6 镶嵌：uid5(201 仅槽位2) 不能镶到 5000(槽位1)
    local equip = newEquip(5000)
    local ctxE0 = newCtx(store)
    ws.equipEnchantmentReq(ctxE0, { enchantmentUid = uid5, equipUid = equip.uid })
    eq(lastFrame(ctxE0, SUB("eWorkSkillEquipEnchantmentSC")).msg.errCode, 13, "词条槽位不兼容返回 13")
    ok(equip.affixes == nil, "不兼容不写 affixes")

    local ctxE = newCtx(store)
    ws.equipEnchantmentReq(ctxE, { enchantmentUid = uid1, equipUid = equip.uid })
    eq(lastFrame(ctxE, SUB("eWorkSkillEquipEnchantmentSC")).msg.errCode, 1, "镶嵌成功")
    eq(store.enchantments[uid1].equipUid, equip.uid, "符文 equipUid 指向装备")
    ok(type(equip.affixes) == "table" and equip.affixes[1] == 101, "装备 affixes 写入 101")
    local ec = findFrame(ctxE, C.pb.Thing.eCreateGoods, function(m) return m.uid == equip.uid end)
    ok(ec and ec.msg.affixes[1] == 101, "镶嵌发 CreateGoodsSC 带 affixes")
    local sy = findFrame(ctxE, SUB("eWorkSkillSyncEnchantmentSC"))
    ok(sy ~= nil, "镶嵌后发全量符文同步")
    -- 已镶嵌的符文不能再次镶嵌
    local ctxE2 = newCtx(store)
    ws.equipEnchantmentReq(ctxE2, { enchantmentUid = uid1, equipUid = equip.uid })
    eq(lastFrame(ctxE2, SUB("eWorkSkillEquipEnchantmentSC")).msg.errCode, 12, "已镶嵌符文不可重复镶嵌")

    -- 5.7 卸下：消耗 rare.removeLoot(res15×2 + 银币30)，清理 affixes、退回符文库存
    local woodB2 = resVal(15)
    local ctxR = newCtx(store)
    ws.removeEnchantmentReq(ctxR, { equipUid = equip.uid })
    local rsc = lastFrame(ctxR, SUB("eWorkSkillEquipEnchantmentSC"))
    eq(rsc and rsc.msg.errCode, 1, "卸下成功(用 EquipEnchantmentSC 触发刷新)")
    ok(type(equip.affixes) == "table" and #equip.affixes == 0, "装备 affixes 清空")
    eq(store.enchantments[uid1].equipUid, 0, "符文退回库存")
    eq(resVal(15), woodB2 - 2, "卸下消耗 res15×2")
    ok(findFrame(ctxR, C.pb.Thing.eCreateGoods, function(m) return m.uid == equip.uid end) ~= nil,
        "卸下发 CreateGoodsSC 刷新装备")
    -- 未附魔装备卸下拒绝
    local ctxR2 = newCtx(store)
    ws.removeEnchantmentReq(ctxR2, { equipUid = equip.uid })
    eq(lastFrame(ctxR2, SUB("eWorkSkillEquipEnchantmentSC")).msg.errCode, 12, "未附魔装备卸下拒绝")
    -- 材料不足卸下失败且不改状态
    local eq2 = newEquip(5000)
    store.enchantments[uid1].equipUid = eq2.uid
    eq2.affixes = { 101 }
    -- 用未进入 startResources 的资源 120 构造「材料不足」(15/24 会被 ensureResources 垫底)
    _G.ConstConfig.enchantColor[1].removeLoot = 38216
    setRes(120, 0)
    local ctxR3 = newCtx(store)
    ws.removeEnchantmentReq(ctxR3, { equipUid = eq2.uid })
    eq(lastFrame(ctxR3, SUB("eWorkSkillEquipEnchantmentSC")).msg.errCode, 2, "卸下材料不足返回 2")
    ok(eq2.affixes[1] == 101, "卸下失败不改 affixes")
    eq(store.enchantments[uid1].equipUid, eq2.uid, "卸下失败不改符文状态")
    _G.ConstConfig.enchantColor[1].removeLoot = 38211
    store.enchantments[uid1].equipUid = 0   -- 清理上一步手工构造的临时状态，供合成用例使用
    resetMoney()

    -- 5.8 符文合成：uid1+uid2+uid3 三个 {101} → 1 个升级 {102}
    local uid6 = addRune({ 101 }, 1)
    local uid7 = addRune({ 101 }, 1)
    local ctxCp = newCtx(store)
    ws.setRandom(function() return 0 end)
    ws.enchantmentCompoundReq(ctxCp, { enchantmentUid = { uid1, uid2, uid3 }, uid = 0, affixId = 0, noLock = false })
    local csc = lastFrame(ctxCp, SUB("eWorkSkillEnchantmentCompoundSC"))
    eq(csc and csc.msg.errCode, 1, "三个符文合成成功")
    eq(#csc.msg.enchantmentUid, 1, "3 合 1 产出一个新符文")
    local newUid = csc.msg.enchantmentUid[1]
    local ne = store.enchantments[newUid]
    ok(ne ~= nil, "新符文写入库存")
    eq(ne and ne.affixed[1], 102, "lvUpPro=10000 → 词条升级为 102")
    eq(ne and ne.level, 2, "新符文 level=2")
    ok(store.enchantments[uid1] == nil and store.enchantments[uid2] == nil and store.enchantments[uid3] == nil,
        "输入符文被消耗")
    local synFirst, cpFirst = nil, nil
    for i, f in ipairs(ctxCp.frames) do
        if f.sub == SUB("eWorkSkillSyncEnchantmentSC") and not synFirst then synFirst = i end
        if f.sub == SUB("eWorkSkillEnchantmentCompoundSC") and not cpFirst then cpFirst = i end
    end
    ok(synFirst and cpFirst and synFirst < cpFirst, "合成必须先发 SyncEnchantmentSC，再发 CompoundSC")
    -- 数量不是 3 的倍数
    local ctxCp2 = newCtx(store)
    ws.enchantmentCompoundReq(ctxCp2, { enchantmentUid = { uid6, uid7 } })
    eq(lastFrame(ctxCp2, SUB("eWorkSkillEnchantmentCompoundSC")).msg.errCode, 2, "数量非 3 倍数拒绝")
    ok(store.enchantments[uid6] ~= nil and store.enchantments[uid7] ~= nil, "拒绝不消耗输入")
    -- 锁定符文不可用于合成
    store.enchantments[uid6].isLocked = true
    local ctxCp3 = newCtx(store)
    ws.enchantmentCompoundReq(ctxCp3, { enchantmentUid = { uid6, uid7, newUid } })
    ok(lastFrame(ctxCp3, SUB("eWorkSkillEnchantmentCompoundSC")).msg.errCode ~= 1, "含锁定符文合成拒绝")
    store.enchantments[uid6].isLocked = false
    -- 锁定词条合成：额外消耗 lockedLoot；锁定词条必升级
    local uid8 = addRune({ 101 }, 1)
    local uid9 = addRune({ 101 }, 1)
    local uid10 = addRune({ 101 }, 1)
    setRes(24, 50)
    local ctxCp4 = newCtx(store)
    ws.enchantmentCompoundReq(ctxCp4, { enchantmentUid = { uid8, uid9, uid10 }, uid = uid8, affixId = 101, noLock = false })
    eq(lastFrame(ctxCp4, SUB("eWorkSkillEnchantmentCompoundSC")).msg.errCode, 1, "锁定词条合成成功")
    eq(resVal(24), 49, "锁定词条额外消耗 lockedLoot(res24×1)")
    -- 锁词条不在输入中
    local ctxCp5 = newCtx(store)
    ws.enchantmentCompoundReq(ctxCp5, { enchantmentUid = { uid6, uid7, newUid }, uid = uid6, affixId = 999 })
    eq(lastFrame(ctxCp5, SUB("eWorkSkillEnchantmentCompoundSC")).msg.errCode, 2, "锁定词条不在符文内拒绝")
    ok(store.enchantments[uid6] ~= nil and store.enchantments[uid7] ~= nil, "锁定词条非法不消耗输入")
    ws.setRandom(nil)
end

--------------------------------------------------------------------------------
print("== 6) 登录补发帧 / 存档往返")
do
    resetMoney()
    store.formulas = { 6000 }
    local t = newEquip(5002, { [0] = 2, [1] = 17, [4] = 100 })
    t.affixes = { 101 }
    store.enchantments = {
        [9001] = { uid = 9001, level = 1, affixed = { 101 }, equipUid = 0, isLocked = true },
    }
    local frames = ws.buildLoginFrames(store)
    local partF, goodsF, syncF
    for _, f in ipairs(frames) do
        if f.subID == SUB("eWorkSkillPartSC") then partF = f end
        if f.subID == C.pb.Thing.eCreateGoods and f.msg.uid == t.uid then goodsF = f end
        if f.subID == SUB("eWorkSkillSyncEnchantmentSC") then syncF = f end
    end
    ok(partF and partF.cmdID == WS_CMD, "补发 WorkSkillPartSC 在 3011 通道")
    ok(partF and partF.msg.formulas[1] == 6000, "WorkSkillPartSC.formulas 含已解锁配方")
    ok(goodsF ~= nil, "补发含 params/affixes 的 CreateGoodsSC")
    ok(goodsF and goodsF.msg.params[1] == 2 and goodsF.msg.params[2] == 17, "补发 params 0 基映射正确")
    ok(goodsF and goodsF.msg.affixes[1] == 101, "补发 affixes 保留附魔")
    ok(syncF ~= nil, "补发 SyncEnchantmentSC")
    ok(syncF and #syncF.msg.info == 1 and syncF.msg.info[1].uid == 9001
        and syncF.msg.info[1].isLocked == true and syncF.msg.info[1].affixed[1] == 101,
        "同步帧含符文 uid/词条/锁定状态")

    -- 存档 JSON 往返：params 数字键与 enchantments 数字键恢复
    local encoded = store_mod.encode(store)
    ok(type(encoded) == "string" and #encoded > 0, "store.encode 成功")
    local decoded = store_mod.decode(encoded)
    store_mod.restoreNumericKeys(decoded, 0)
    local dt = decoded.things[t.uid]
    ok(dt ~= nil and dt.params[0] == 2 and dt.params[1] == 17, "往返后 things.params 0 基数值保留")
    ok(decoded.enchantments and decoded.enchantments[9001] and decoded.enchantments[9001].isLocked == true,
        "往返后 enchantments 数值键与锁定状态保留")
    ok(decoded.formulas and decoded.formulas[1] == 6000, "往返后 formulas 保留")
end

-- 清理假全局配置
for _, name in ipairs({ "FortifyConfig", "EquipmentConfig", "ReformConfig", "DischantConfig",
    "FormulaConfig", "AffixesConfig", "LootConfig", "ConstConfig", "EnchantLevelUpConfig",
    "EnchantGroupConfig" }) do
    _G[name] = nil
end

print(string.format("logic-workskill: PASS=%d FAIL=%d", pass, fail))
os.exit(fail == 0 and 0 or 1)
