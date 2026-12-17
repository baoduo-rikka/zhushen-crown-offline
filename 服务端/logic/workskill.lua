--------------------------------------------------------------------------------
-- workskill.lua —— 铁匠铺/工坊：强化 / 改造(洗练/回炉/返还) / 分解 / 打造 / 附魔
-- 协议模块：WorkSkillMsg_pb，cmdID = GlobalMsgDef_pb.eWorkSkillMsg(3011)
--
-- 【客户端链路与依据（只读参考树 decrypted/assets/src/app）】
--   * GameController.dec:1438-1502 (强化/打造/解锁/改造/洗练/回炉/分解/返还)
--     GameController.dec:1751-1810 (附魔系列)
--   * RunGameState.dec:401-420 注册 WorkSkillMsg 消息表；
--     RunGameState.dec:2597-2765 / 3589-3650 消费回包。
--   * 强化 WorkSkillFortifyCS(1002) → WorkSkillFortifySC(1011)
--       windows/castle/EquipFortifyWnd.dec:392-428（成功/失败窗）；
--       EquipReformPunchWnd.dec:124-142。
--       强化=换装备 ID：FortifyConfig:get(当前ID).nextid（EquipFortifyWnd.dec:236-239,
--       goods.dec:167-169 getID）。客户端通过 CreateGoodsSC 覆盖已存在实体
--       （thingfactory.dec:392-432：实体存在时 setID/setParams/setAffixes 原地更新）。
--       失败 errCode=eErrForityFailed(19) 也被放行（RunGameState.dec:2606）。
--       pro 满值 1,000,000（fortify/equip 配置 pro=1000000 → 100%）。
--       reformrank：升到该档前 requires 已打 reformrank 个改造补丁
--       （EquipTreeView.dec:84-152）。heirloomrank 见 EquipTreeView.dec:104-123。
--   * 改造 WorkSkillReformCS(1003) → WorkSkillReformSC(1007)
--       EquipReformPunchWnd.dec:145-180；ReformConfig 行按 equipgroup/lvl/groupid
--       用 pro 加权随机（同组 rank 5/4/3/2/1 权重 249/504/6000/2164/1083）。
--       结果写入 params[空槽位]（GoodsSlot.REFORM0..REFORMMAX=0..2），
--       SC.loc = 槽位号（EquipReformPunchWnd.dec:167 getReform(ret.loc)）。
--   * 洗练 WorkSkillReformWashCS(1004) → WorkSkillReformWashSC(1008)
--       EquipReformPunchWnd.dec:231-273 / EquipReformWashSureWnd.dec:76-230：
--       消耗 = 改造行 needRes + (装备 params[9](REFORMNUM)<=0 时 资源98×1)；
--       REFORMNUM>0 时扣 1 次（UpdateAllGoodsReformSC 补发次数，
--       ThingMsg_pb.eUpdateAllGoodsReformSC=1063）。
--       重洗结果：同 equipgroup/lvl/groupid 按 pro 加权随机；
--       2/3 孔（loc>=1）有保底进度：ConstConfig.reformGuarantee[loc]
--       {slot,exp,maxExp}，进度存 params[4](SLOT2)/params[5](SLOT3)
--       （EquipSlotWashView.dec:41-55）；每次进度 100（isDouble 再+100，
--       EquipSlotWashSureWnd.dec:204-216），满 maxExp 后本次不掉 rank。
--       进度增量通过 WorkSkillReformUpdateRemodelingSC(1017) 先行下发
--       （RunGameState.dec:2763 → 窗口 reformUpdateValue_，EquipReformPunchWnd.dec:102）。
--   * 回炉 WorkSkillReformClearCS(1006) → WorkSkillReformClearSC(1010)
--       EquipReformPunchWnd.dec:182-220 / EquipReformRecastSureWnd.dec:108-165：
--       返还 = 各改造行 disres + FortifyConfig:getByNextID 链上的 disres；
--       装备回到 FortifyConfig:getRawID(当前ID) 并清空改造槽。
--   * 返还 WorkSkillComCS(1016 同 subID 请求/回包) → WorkSkillComSC
--       EquipReformComSureWnd.dec:50-180：ConstConfig.reformCompensation 开关，
--       LootConfig:get(reformCfg.comLoot) 有奖励则用 comLoot，否则回落 disres。
--   * 分解 WorkSkillDischantCS(1015 同 subID 请求/回包) → WorkSkillDischantSC
--       EquipDischantWnd.dec:112-159 / RunGameState.dec:2694-2732：
--       DischantConfig.resources={id,num}；res id=0 是银币
--       （ResouceConfig[0].silver=1，GameController 侧 REWARD_TYPE.SILVER 判定 id==0）。
--       小数 num 按「整数部分必得 + 小数部分概率 +1」结算（rng 可注入）。
--       split>0 时另产出一件 split 装备（RunGameState.dec:2719-2728 客户端只做展示，
--       实际入包由服务端 CreateGoodsSC+PackageAddItemSC 完成）。
--   * 打造 WorkSkillFormulaCS(1001) → WorkSkillFormulaSC(1012)
--       EquipFormulaWnd.dec:124-148 / EquipFormulaSureWnd.dec:115-128：
--       必须已解锁（WorkSkillPart:isUnlock），smithylvl<=铁匠铺等级；
--       消耗 FormulaConfig.needRes（res/num）；成功生成装备实例并回 equipUid。
--       解锁 WorkSkillFormulaUnlockCS(1013) → WorkSkillFormulaUnlockSC(1014)：
--       消耗 unlockNeed（unlockres=0 为银币，EquipFormulaWnd.dec:303-312）；
--       成功后客户端自己 addFormula（RunGameState.dec:2638-2640）。
--       WorkSkillPartSC(1000) 仅登录/补发用：{formulas[]}。
--   * 附魔（WorkSkillMsg_pb 新增段）：
--       EquipEnchantWnd/EquipEnchantChoiceWnd/EquipEnchantSureWnd/EnchantDetachSureWnd/
--       EnchantDischantWnd/EnchantSynthesis*Wnd + thing/part/enchantPart.dec。
--       EnchantPart:update(ret.info, ret.isTail)（SyncEnchantmentSC 1023）；
--       单条新增走 eWorkSkillSyncSingleEnchantmentSC(1024)（RunGameState.dec:3615-3621）。
--       装备上的符文是 equip.affixes（CreateGoodsSC.affixes，
--       thingfactory.dec:415-421 → Equip:getEnchantAffixes）。
--       词条兼容槽位：UIEquipHelper.getEnchantCommonEquipSlots（UIEquipHelper.dec:1735）。
--       稀有度：ConstConfig:getEnchantRare(count,totalValue)（allconfigs.dec:2177）。
--       分解返还：rare.removeLoot → LootConfig.rewards（EnchantDischantWnd.dec:354-378）；
--       卸下消耗：rare.removeLoot（EnchantDetachSureWnd.dec:130-140）。
--   * 名字错位（Lead 需登记 init.lua CLASS_OVERRIDE，见 文档/v6/workskill.md）：
--       eWorkSkillDischantCSC→WorkSkillDischantCS / eWorkSkillComCSC→WorkSkillComCS /
--       eWorkSkillRandomEnchantmentDebugCS→WorkSkillRandomEnchantmentCS
--
-- 【存档结构（store，随 data/store.lua JSON 序列化）】
--   store.things[uid] = { uid, goodsId, count, kind="goods",
--                         params = { [0..9] = int },         -- GoodsSlot 语义
--                         affixes = { affixId, ... } }       -- 已附魔词条
--   store.formulas = { formulaId, ... }                     -- 已解锁打造配方
--   store.enchantments[uid] = { uid, level, affixed={...},
--                               equipUid=0, isLocked=false } -- 符文库存/已镶嵌
--   store.nextEnchantUid = number
--   参数 0 基键（params[0]）JSON 来回由 store.restoreNumericKeys 恢复为数字键。
--
-- 【登录补发】login.flushPendingGroups 在 PackageSC（及 inventory.buildLoginFrames）
--   之后调用 workskill.buildLoginFrames(store)，逐帧 ctx.respond：
--     WorkSkillPartSC + WorkSkillSyncEnchantmentSC + 修正版 CreateGoodsSC（params/affixes）。
--------------------------------------------------------------------------------
local M = {}

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local SC = require "logic.shopcfg"
local THING = require "logic.thing"

local P = C.prop or {}

-- WorkSkill 模块号（const.lua 未收录，按 GlobalMsgDef_pb 取，不写死；兜底 3011）
local GLOBAL = C.pb.Global
local WS_TBL = pbwrap.mod("WorkSkillMsg_pb")
local WS_CMD = (type(GLOBAL) == "table" and type(GLOBAL.eWorkSkillMsg) == "number")
    and GLOBAL.eWorkSkillMsg or 3011

local function subid(name, default)
    if type(WS_TBL) == "table" and type(WS_TBL[name]) == "number" then return WS_TBL[name] end
    return default
end

local function errv(name, default) return SC.err(name, default) end
local E_OK        = errv("eErrOK", 1)
local E_INVALID   = errv("eInvalidNum", 2)
local E_WRONGOP   = errv("eOperationWrong", 12)
local E_INELIG    = errv("eIneligible", 13)
local E_FORTIFY_F = errv("eErrForityFailed", 19)
local E_NO_SILVER = errv("eErrNotEnoughSilver", 21)
local E_UNKNOWN   = errv("eErrUnknown", 6666)

local PROC_REFORM_WASH = 98   -- ResourceType.RESOURCE_REFORM_WASH_TYPE (base/global.dec:1241)
local SMITHY_BUILDING_ID = 3  -- BuildingTypeEnum.BUILDING_TYPE_SMITHY (base/global.dec:1165)

-- 可注入随机源（测试用；真机 math.random）
local rng = function() return math.random() end
function M.setRandom(fn) rng = fn or function() return math.random() end end

local function num(v, d)
    local n = tonumber(v)
    if n == nil then return d or 0 end
    return n
end

local function cfgOf(name) return rawget(_G, name) end
local function row(name, id) return SC.row(name, id) end

local function dirty(ctx)
    if ctx and type(ctx.store_dirty) == "function" then pcall(ctx.store_dirty) end
end

local function recordEvent(store, event, ctx)
    local ok, ach = pcall(require, "logic.achievement")
    if ok and type(ach) == "table" and type(ach.recordEvent) == "function" then
        pcall(ach.recordEvent, store, event, 1, ctx)
    end
end

--------------------------------------------------------------------------------
-- 资源 / 货币
--------------------------------------------------------------------------------
local function ensureResTable(store, id)
    store.resources = store.resources or {}
    local r = store.resources[id]
    if type(r) ~= "table" then
        local v = tonumber(r) or 0
        r = { value = v, gen = 0, lastYear = 0, curYear = 0 }
        store.resources[id] = r
    end
    r.value = tonumber(r.value) or 0
    return r
end

local function getRes(store, id)
    id = tonumber(id) or 0
    if id == 0 then return SC.getSilver(store) end
    if type(store.resources) ~= "table" then return 0 end
    local r = store.resources[id]
    if type(r) == "table" then return tonumber(r.value) or 0 end
    return tonumber(r) or 0
end

local function addRes(store, id, amount)
    id = tonumber(id) or 0
    amount = tonumber(amount) or 0
    if amount == 0 then return end
    if id == 0 then
        SC.setSilver(store, SC.getSilver(store) + amount)
        return
    end
    local r = ensureResTable(store, id)
    r.value = r.value + amount
end

local function snapshotMoney(store)
    return { silver = SC.getSilver(store), crystal = SC.getCrystal(store) }
end

-- 资源刷新帧（与 trade.lua / inventory.lua 同路径）
local function emitResourceRefresh(ctx, store)
    if not ctx then return end
    local okP, part = pcall(require, "logic.part")
    if not (okP and type(part) == "table") then return end
    if type(part.resourceEntries) ~= "function" or type(part.buildResourcePartSC) ~= "function" then return end
    local okE, res = pcall(part.resourceEntries, store)
    if not (okE and res) then return end
    local okM, msg = pcall(part.buildResourcePartSC, res)
    if not (okM and msg) then return end
    ctx.respond(C.cmd.THING, (C.pb.Thing and C.pb.Thing.eResourceRefreshSC) or 1043, msg)
end

-- 应用消耗并刷帧：costs = { {id=resId|0(银币), num=n}, ... }
-- 返回 ok, errCode, reason
local function payCosts(store, costs)
    local merged, order = {}, {}
    for _, c in ipairs(costs or {}) do
        local id, n = tonumber(c.id) or 0, tonumber(c.num) or 0
        if n > 0 then
            if merged[id] == nil then merged[id] = 0; order[#order + 1] = id end
            merged[id] = merged[id] + n
        end
    end
    for _, id in ipairs(order) do
        local need = merged[id]
        if getRes(store, id) < need then
            if id == 0 then return false, E_NO_SILVER, "silver"
            else return false, E_INVALID, "res:" .. tostring(id) end
        end
    end
    for _, id in ipairs(order) do
        addRes(store, id, -merged[id])
    end
    return true
end

-- 扣完/发完后的货币+资源刷新
local function emitMoneyAndRes(ctx, store, before)
    if not ctx then return end
    local uid = (store.user and store.user.uid) or 0
    local after = snapshotMoney(store)
    if after.silver ~= before.silver then
        SC.brushProp(ctx, uid, P.USER_PROP_SILVER, after.silver)
    end
    if after.crystal ~= before.crystal then
        SC.brushProp(ctx, uid, P.USER_PROP_CRYSTAL, after.crystal)
    end
    emitResourceRefresh(ctx, store)
end

--------------------------------------------------------------------------------
-- 配置行 → 消耗/返还列表
--------------------------------------------------------------------------------
-- Fortify/Reform/Formula.needRes：res1..resN / num1..numN（num==0 截止）
local function rowCosts(r, resPrefix, numPrefix, maxN)
    local out = {}
    if type(r) ~= "table" then return out end
    for i = 1, (maxN or 8) do
        local n = tonumber(r[(numPrefix or "num") .. i]) or 0
        if n == 0 then break end
        local id = tonumber(r[(resPrefix or "res") .. i]) or 0
        out[#out + 1] = { id = id, num = n }
    end
    return out
end

local function addCostMap(map, list)
    for _, c in ipairs(list or {}) do
        local id = tonumber(c.id) or 0
        local n = tonumber(c.num) or 0
        if n > 0 then map[id] = (map[id] or 0) + n end
    end
end

local function mapToCostList(map)
    local ids = {}
    for id in pairs(map) do ids[#ids + 1] = id end
    table.sort(ids)
    local out = {}
    for _, id in ipairs(ids) do out[#out + 1] = { id = id, num = map[id] } end
    return out
end

-- 整数部分必得 + 小数部分按概率 +1（DischantConfig 的 0.25/0.75 等）
local function rollAmount(n)
    local base = math.floor(n)
    local frac = n - base
    if frac > 1e-9 and rng() < frac then base = base + 1 end
    return base
end

--------------------------------------------------------------------------------
-- 物品 / 参数
--------------------------------------------------------------------------------
local function getThing(store, uid)
    uid = tonumber(uid) or 0
    if uid <= 0 or type(store) ~= "table" or type(store.things) ~= "table" then return nil end
    local t = store.things[uid]
    if type(t) ~= "table" then return nil end
    return t
end

local function thingGoodsId(t)
    if type(t) ~= "table" then return 0 end
    return num(t.goodsId or t.itemId, 0)
end

local function ensureParams(t)
    if type(t.params) ~= "table" then t.params = {} end
    return t.params
end

local function getParam(t, idx)
    if type(t) ~= "table" or type(t.params) ~= "table" then return 0 end
    return num(t.params[idx], 0)
end

local function setParam(t, idx, v)
    local p = ensureParams(t)
    p[idx] = v
    return p
end

local function getLastReformIndex(t)
    local slot = 0
    for i = 0, 2 do
        if getParam(t, i) > 0 then slot = i else break end
    end
    return slot
end

local function isEquippedBy(store, thingUid)
    for aid, a in pairs(store.actors or {}) do
        if type(a) == "table" and type(a.equip) == "table" then
            for _, u in pairs(a.equip) do
                if num(u, -1) == thingUid then return tonumber(aid) end
            end
        end
    end
    return nil
end

local function smithyLevel(store)
    local ok, castle = pcall(require, "logic.castle")
    if ok and type(castle) == "table" and type(castle.getLevel) == "function" then
        local okL, lv = pcall(castle.getLevel, store, SMITHY_BUILDING_ID)
        if okL then return tonumber(lv) or 0 end
    end
    local c = store.castle and store.castle.buildings and store.castle.buildings[SMITHY_BUILDING_ID]
    return c and tonumber(c.level) or 0
end

--------------------------------------------------------------------------------
-- 配置通用辅助
--------------------------------------------------------------------------------
-- 遍历某配置的所有行（datebase 为 map 或 array）
local function allRows(name)
    local c = cfgOf(name)
    local out = {}
    if type(c) ~= "table" then return out end
    local db = c.datebase
    if type(db) == "table" then
        for _, r in pairs(db) do
            if type(r) == "table" and r.id ~= nil then out[#out + 1] = r end
        end
    elseif type(c) == "table" then
        for _, r in pairs(c) do
            if type(r) == "table" and type(r.id) == "number" then out[#out + 1] = r end
        end
    end
    return out
end

-- FortifyConfig:getByNextID(id) 容错（真机与假配置都支持）
local function fortifyByNext(id)
    local c = cfgOf("FortifyConfig")
    if type(c) ~= "table" then return nil end
    if type(c.getByNextID) == "function" then
        local ok, r = pcall(function() return c:getByNextID(id) end)
        if ok and type(r) == "table" then return r end
        return nil
    end
    for _, r in ipairs(allRows("FortifyConfig")) do
        if tonumber(r.nextid) == tonumber(id) then return r end
    end
    return nil
end

local function fortifyRawId(id)
    local c = cfgOf("FortifyConfig")
    if type(c) == "table" and type(c.getRawID) == "function" then
        local ok, r = pcall(function() return c:getRawID(id) end)
        if ok and r ~= nil then return r end
    end
    local cur, guard = id, 0
    while guard < 64 do
        local prev = fortifyByNext(cur)
        if not prev or prev.id == nil then break end
        cur = tonumber(prev.id) or cur
        guard = guard + 1
    end
    return cur
end

local function formulanSmithyOk(store, r)
    local need = num(r and r.smithylvl or r and r.smithlvl, 0)
    if need <= 0 then return true end
    return smithyLevel(store) >= need
end

--------------------------------------------------------------------------------
-- 改造候选（严格镜像 Equip:getReformGroupList / getGroupReforms）
--------------------------------------------------------------------------------
local function reformRow(id)
    if num(id, 0) <= 0 then return nil end
    return row("ReformConfig", id)
end

-- 返回允许的候选行（equipgroup/lvl/groupid/exgroupid/abandon 都匹配）
local function reformCandidates(equipRow, params, slot, groupId)
    local eqGroup = tonumber(equipRow and equipRow.groupid) or 0
    local level = slot + 1
    if level > 2 then level = 2 end
    -- 前置组 exgroupid
    local exgroupid = 0
    local cur = reformRow(getParam({ params = params }, slot))
    if cur then
        exgroupid = tonumber(cur.exgroupid) or 0
    else
        for i = 0, 2 do
            local rid = num(params and params[i], 0)
            if rid > 0 then
                local c = reformRow(rid)
                if c and tonumber(c.lvl) == (level - 1) then
                    exgroupid = tonumber(c.groupid) or 0
                    break
                end
            end
        end
    end
    -- excludegroups：已在前序槽位用过的同 lvl 组
    local excluded = {}
    for i = 0, slot - 1 do
        local rid = num(params and params[i], 0)
        if rid > 0 then
            local c = reformRow(rid)
            if c and tonumber(c.lvl) == level then excluded[tonumber(c.groupid) or -1] = true end
        end
    end
    local out = {}
    for _, r in ipairs(allRows("ReformConfig")) do
        if tonumber(r.equipgroup) == eqGroup
            and tonumber(r.lvl) == level
            and tonumber(r.abandon or 0) == 0
            and tonumber(r.exgroupid or 0) == exgroupid
            and not excluded[tonumber(r.groupid) or -1] then
            if groupId == nil or tonumber(r.groupid) == tonumber(groupId) then
                out[#out + 1] = r
            end
        end
    end
    if #out == 0 and type(cfgOf("ReformConfig") or nil) == "table" then
        -- 真机配置：若 datebase 不可得，退用客户端自带方法 getEquipGroup/getGroupReforms
        local rc = cfgOf("ReformConfig")
        if type(rc.getGroupReforms) == "function" and groupId ~= nil then
            local ok, list = pcall(function() return rc:getGroupReforms(eqGroup, level, groupId) end)
            if ok and type(list) == "table" then
                for _, r in ipairs(list) do
                    if tonumber(r.exgroupid or 0) == exgroupid and tonumber(r.abandon or 0) == 0 then
                        out[#out + 1] = r
                    end
                end
            end
        end
    end
    return out, level, exgroupid
end

local function weightedPick(rows)
    local total = 0
    for _, r in ipairs(rows) do
        local p = tonumber(r.pro) or 0
        if p > 0 then total = total + p end
    end
    if total <= 0 then
        return rows[math.floor(rng() * #rows) + 1] or rows[1]
    end
    local roll = rng() * total
    local acc = 0
    for _, r in ipairs(rows) do
        local p = tonumber(r.pro) or 0
        if p > 0 then
            acc = acc + p
            if roll < acc then return r end
        end
    end
    return rows[#rows]
end

--------------------------------------------------------------------------------
-- 帧构造
--------------------------------------------------------------------------------
local function thingSub(name, default)
    local t = C.pb and C.pb.Thing
    if type(t) == "table" and type(t[name]) == "number" then return t[name] end
    return default
end

-- CreateGoodsSC 完整版（含 params[0..9] 稠密化 + affixes），
-- 既用于新建装备，也用于对已存在实体原地刷新（thingfactory.dec:392-432）。
function M.buildCreateGoodsSC(t)
    local sc = pbwrap.new("ThingMsg_pb", "CreateGoodsSC")
    sc.uid = num(t.uid, 0)
    sc.goodsId = thingGoodsId(t)
    sc.num = num(t.count, 1)
    sc.heirLoom = num(t.heirLoom, 0)
    sc.uuid = t.uuid or ""
    sc.illusionId = num(t.illusionId, 0)
    sc.godId = num(t.godId, 0)
    sc.endTimes = num(t.endTimes, 0)
    local paramsArr = {}
    local p = t.params
    for i = 0, 9 do
        paramsArr[i + 1] = num(p and p[i], 0)
    end
    pbwrap.fillRepeated(sc, "params", paramsArr)
    local aff = {}
    if type(t.affixes) == "table" then
        for _, id in ipairs(t.affixes) do
            if num(id, 0) > 0 then aff[#aff + 1] = num(id) end
        end
    end
    pbwrap.fillRepeated(sc, "affixes", aff)
    return sc
end

local function emitCreateGoods(ctx, t)
    local sc = M.buildCreateGoodsSC(t)
    ctx.respond(C.cmd.THING, thingSub("eCreateGoods", 1019), sc)
    return sc
end

local function emitPackageAdd(ctx, uids)
    local msg = pbwrap.new("ThingMsg_pb", "PackageAddItemSC")
    pbwrap.fillRepeated(msg, "items", uids or {})
    ctx.respond(C.cmd.THING, thingSub("ePackageAddItemSC", 1028), msg)
    return msg
end

local function emitPackageRemove(ctx, uids)
    local msg = pbwrap.new("ThingMsg_pb", "PackageRemoveItemSC")
    pbwrap.fillRepeated(msg, "items", uids or {})
    ctx.respond(C.cmd.THING, thingSub("ePackageRemoveItemSC", 1029), msg)
    return msg
end

local function wsNew(cls)
    return pbwrap.new("WorkSkillMsg_pb", cls)
end

local function wsRespond(ctx, sub, msg)
    ctx.respond(WS_CMD, sub, msg)
end

local function newThing(store, goodsId)
    local uid = SC.newThingUid(store)
    store.things = store.things or {}
    store.things[uid] = { uid = uid, goodsId = goodsId, itemId = goodsId, count = 1, kind = "goods" }
    return store.things[uid]
end

--------------------------------------------------------------------------------
-- 1) 强化 WorkSkillFortifyCS(1002) → WorkSkillFortifySC(1011)
--------------------------------------------------------------------------------
function M.fortifyReq(ctx, req)
    local store = ctx.store or {}
    THING.ensureUser(store)
    local equipUid = num(req and req.equipUid, 0)
    local actorId = num(req and req.actorId, 0)

    local function reply(err, reason)
        local sc = wsNew("WorkSkillFortifySC")
        sc.errCode = err
        sc.equipUid = equipUid
        sc.actorId = actorId
        wsRespond(ctx, subid("eWorkSkillFortifySC", 1011), sc)
        print(string.format("[WSDBG] 强化%s equip=%d actor=%d err=%s 原因=%s",
            err == E_OK and "成功" or (err == E_FORTIFY_F and "失败(概率)" or "拒绝"),
            equipUid, actorId, tostring(err), tostring(reason or "")))
        return sc
    end

    local t = getThing(store, equipUid)
    if not t then return reply(E_INVALID, "装备实例不存在") end
    local goodsId = thingGoodsId(t)
    local fr = row("FortifyConfig", goodsId)
    if not fr or num(fr.nextid, 0) <= 0 then return reply(E_WRONGOP, "FortifyConfig 无该装备/已满级") end

    -- reformrank：需已打够改造补丁数量
    local needReform = num(fr.reformrank, 0)
    for i = 0, needReform - 1 do
        if getParam(t, i) <= 0 then return reply(E_INELIG, "前置改造槽未打: slot=" .. i) end
    end
    -- heirloomrank
    local needHeir = num(fr.heirloomrank, 0)
    local heirRank = num(t.heirloomRank, 0)
    if needHeir > 0 then
        if heirRank > 0 then
            if heirRank < needHeir then return reply(E_INELIG, "传家宝等级不足") end
        else
            local eqRow = row("EquipmentConfig", goodsId)
            if needHeir > 1 and eqRow and num(eqRow.rank, 0) == 2 then
                return reply(E_INELIG, "需要传家宝才能强化")
            end
        end
    end

    local costs = rowCosts(fr, "res", "num", 8)
    local before = snapshotMoney(store)
    local okPay, perr, why = payCosts(store, costs)
    if not okPay then return reply(perr, why) end

    -- 强化判定：pro ∈ [0, 1000000]
    local pro = num(fr.pro, 1000000)
    local success = (rng() * 1000000) < pro
    if pro >= 1000000 then success = true end

    if success then
        local newId = num(fr.nextid, 0)
        t.goodsId = newId
        if t.itemId ~= nil then t.itemId = newId end
        emitCreateGoods(ctx, t)
    end
    emitMoneyAndRes(ctx, store, before)
    dirty(ctx)

    if success then
        local lv = num(fr.level, 0) + 1
        if lv >= 3 then recordEvent(store, "t20012", ctx) end
        if lv >= 6 then recordEvent(store, "t20042", ctx) end
        return reply(E_OK, "")
    end
    return reply(E_FORTIFY_F, "强化概率失败")
end

--------------------------------------------------------------------------------
-- 2) 打造 WorkSkillFormulaCS(1001) → WorkSkillFormulaSC(1012)
--------------------------------------------------------------------------------
local function formulaUnlocked(store, id)
    local list = store.formulas
    if type(list) ~= "table" then return false end
    for _, v in ipairs(list) do
        if num(v) == num(id) then return true end
    end
    return false
end

local function addFormula(store, id)
    if type(store.formulas) ~= "table" then store.formulas = {} end
    if not formulaUnlocked(store, id) then
        store.formulas[#store.formulas + 1] = num(id)
    end
end

function M.formulaReq(ctx, req)
    local store = ctx.store or {}
    THING.ensureUser(store)
    local id = num(req and req.id, 0)

    local function fail(err, reason)
        local sc = wsNew("WorkSkillFormulaSC")
        sc.errCode = err
        sc.id = id
        sc.equipUid = 0
        wsRespond(ctx, subid("eWorkSkillFormulaSC", 1012), sc)
        print(string.format("[WSDBG] 打造拒绝 id=%s err=%s 原因=%s", tostring(id), tostring(err), tostring(reason)))
        return sc
    end

    local fr = row("FormulaConfig", id)
    local eqRow = row("EquipmentConfig", id)
    if not fr or not eqRow then return fail(E_UNKNOWN, "FormulaConfig/EquipmentConfig 无此配方") end
    if not formulaUnlocked(store, id) then return fail(E_INELIG, "配方未解锁") end
    if not formulanSmithyOk(store, fr) then return fail(E_INELIG, "铁匠铺等级不足") end

    local costs = rowCosts(fr, "res", "num", 8)
    local before = snapshotMoney(store)
    local okPay, perr, why = payCosts(store, costs)
    if not okPay then return fail(perr, why) end

    local t = newThing(store, id)
    emitCreateGoods(ctx, t)
    emitPackageAdd(ctx, { t.uid })
    emitMoneyAndRes(ctx, store, before)
    dirty(ctx)
    recordEvent(store, "t20021", ctx)

    local sc = wsNew("WorkSkillFormulaSC")
    sc.errCode = E_OK
    sc.id = id
    sc.equipUid = t.uid
    wsRespond(ctx, subid("eWorkSkillFormulaSC", 1012), sc)
    print(string.format("[WSDBG] 打造成功 formula=%d equipUid=%d", id, t.uid))
    return sc
end

function M.formulaUnlockReq(ctx, req)
    local store = ctx.store or {}
    THING.ensureUser(store)
    local id = num(req and req.id, 0)

    local function reply(err, reason)
        local sc = wsNew("WorkSkillFormulaUnlockSC")
        sc.errCode = err
        sc.id = id
        wsRespond(ctx, subid("eWorkSkillFormulaUnlockSC", 1014), sc)
        print(string.format("[WSDBG] 配方解锁%s id=%s err=%s 原因=%s",
            err == E_OK and "成功" or "拒绝", tostring(id), tostring(err), tostring(reason or "")))
        return sc
    end

    local fr = row("FormulaConfig", id)
    if not fr then return reply(E_UNKNOWN, "FormulaConfig 无此配方") end
    if formulaUnlocked(store, id) then return reply(E_OK, "已解锁(幂等)") end

    local costs = rowCosts(fr, "unlockres", "unlocknum", 4)
    local before = snapshotMoney(store)
    local okPay, perr, why = payCosts(store, costs)
    if not okPay then return reply(perr, why) end

    addFormula(store, id)
    emitMoneyAndRes(ctx, store, before)
    dirty(ctx)
    return reply(E_OK, "")
end

--------------------------------------------------------------------------------
-- 3) 改造 WorkSkillReformCS(1003) → WorkSkillReformSC(1007)
--------------------------------------------------------------------------------
function M.reformReq(ctx, req)
    local store = ctx.store or {}
    THING.ensureUser(store)
    local equipUid = num(req and req.equipUid, 0)
    local actorId = num(req and req.actorId, 0)
    local groupId = num(req and req.groupId, 0)

    local function reply(err, loc, reason)
        local sc = wsNew("WorkSkillReformSC")
        sc.errCode = err
        sc.equipUid = equipUid
        sc.actorId = actorId
        sc.loc = loc or 0
        wsRespond(ctx, subid("eWorkSkillReformSC", 1007), sc)
        print(string.format("[WSDBG] 改造%s equip=%d group=%s loc=%s err=%s 原因=%s",
            err == E_OK and "成功" or "拒绝", equipUid, tostring(groupId), tostring(loc or 0),
            tostring(err), tostring(reason or "")))
        return sc
    end

    local t = getThing(store, equipUid)
    if not t then return reply(E_INVALID, 0, "装备实例不存在") end
    local goodsId = thingGoodsId(t)
    local eqRow = row("EquipmentConfig", goodsId)
    if not eqRow then return reply(E_UNKNOWN, 0, "EquipmentConfig 无此装备") end

    local params = ensureParams(t)
    local slot = -1
    for i = 0, 2 do
        if num(params[i], 0) <= 0 then slot = i; break end
    end
    if slot < 0 then return reply(E_WRONGOP, 0, "改造槽已满") end
    local slotNum = num(eqRow.slotnum, 3)
    if slotNum <= 0 or slot >= slotNum then return reply(E_WRONGOP, slot, "装备改造槽位数不足") end

    local cands = reformCandidates(eqRow, params, slot, groupId)
    if groupId <= 0 or #cands == 0 then return reply(E_WRONGOP, slot, "该组不可改造(前置/排除/组不匹配)") end

    -- 铁匠铺等级
    local needSmith = 0
    for _, r in ipairs(cands) do
        local s = num(r.smithlvl, 0)
        if s > needSmith then needSmith = s end
    end
    if needSmith > 0 and smithyLevel(store) < needSmith then
        return reply(E_INELIG, slot, "铁匠铺等级不足 need=" .. needSmith)
    end

    local costs = rowCosts(cands[1], "res", "num", 8)
    local before = snapshotMoney(store)
    local okPay, perr, why = payCosts(store, costs)
    if not okPay then return reply(perr, slot, why) end

    local chosen = weightedPick(cands)
    local rid = num(chosen.id, 0)
    params[slot] = rid
    emitCreateGoods(ctx, t)
    emitMoneyAndRes(ctx, store, before)
    dirty(ctx)
    if slot == 1 then recordEvent(store, "t20022", ctx) end
    return reply(E_OK, slot, "")
end

--------------------------------------------------------------------------------
-- 4) 洗练 WorkSkillReformWashCS(1004) → WorkSkillReformWashSC(1008)
--    前置可能先发 WorkSkillReformUpdateRemodelingSC(1017)
--------------------------------------------------------------------------------
local function guaranteeCfg(store, loc)
    local cc = cfgOf("ConstConfig")
    if type(cc) == "table" and type(cc.getReformGuarantee) == "function" then
        local ok, row = pcall(function() return cc:getReformGuarantee(loc) end)
        if ok and type(row) == "table" then return row end
    end
    if loc == 1 then return { slot = 2, exp = 5, maxExp = 600 } end
    if loc == 2 then return { slot = 3, exp = 5, maxExp = 800 } end
    return nil
end

function M.reformWashReq(ctx, req)
    local store = ctx.store or {}
    THING.ensureUser(store)
    local equipUid = num(req and req.equipUid, 0)
    local actorId = num(req and req.actorId, 0)
    local loc = num(req and req.loc, 0)
    local isDouble = num(req and req.isDouble, 0)

    local function reply(err, newId, reason)
        local sc = wsNew("WorkSkillReformWashSC")
        sc.errCode = err
        sc.equipUid = equipUid
        sc.actorId = actorId
        sc.loc = loc
        sc.reform = newId or getParam(getThing(store, equipUid), loc)
        wsRespond(ctx, subid("eWorkSkillReformWashSC", 1008), sc)
        print(string.format("[WSDBG] 洗练%s equip=%d loc=%d double=%d new=%s err=%s 原因=%s",
            err == E_OK and "成功" or "拒绝", equipUid, loc, isDouble,
            tostring(newId or 0), tostring(err), tostring(reason or "")))
        return sc
    end

    local t = getThing(store, equipUid)
    if not t then return reply(E_INVALID, 0, "装备实例不存在") end
    if loc < 0 or loc > 2 then return reply(E_INVALID, 0, "非法槽位") end
    local curId = getParam(t, loc)
    local cur = reformRow(curId)
    if curId <= 0 or not cur then return reply(E_INVALID, 0, "该槽位无改造属性") end
    if num(cur.rank, 0) >= 5 then return reply(E_INELIG, curId, "已是最高品阶，无需洗练") end

    local eqRow = row("EquipmentConfig", thingGoodsId(t))
    local groupId = num(cur.groupid, 0)
    local cands = reformCandidates(eqRow or { groupid = cur.equipgroup }, ensureParams(t), loc, groupId)
    if #cands == 0 then return reply(E_WRONGOP, curId, "无可用洗练结果配置") end

    -- 消耗：REFORMNUM>0 抵扣一次次数，否则 资源98×1；needRes 总是消耗
    local params = ensureParams(t)
    local reformNum = num(params[9], 0)
    local costs = rowCosts(cur, "res", "num", 8)
    if reformNum <= 0 then
        costs[#costs + 1] = { id = PROC_REFORM_WASH, num = 1 }
    end
    local before = snapshotMoney(store)
    local okPay, perr, why = payCosts(store, costs)
    if not okPay then return reply(perr, curId, why) end
    if reformNum > 0 then params[9] = reformNum - 1 end

    -- 保底进度（仅 loc>=1）
    local addValue = 0
    local guaranteed = false
    local progKey = (loc == 1) and 4 or 5
    local gcfg = loc >= 1 and guaranteeCfg(store, loc) or nil
    if gcfg then
        local maxExp = num(gcfg.maxExp, 0)
        local curProg = num(params[progKey], 0)
        if maxExp > 0 and curProg >= maxExp then
            guaranteed = true
            params[progKey] = 0
            curProg = 0
        else
            addValue = ((reformNum <= 0) and 100 or 0) + ((isDouble > 0) and 100 or 0)
            if addValue > 0 then
                params[progKey] = curProg + addValue
            end
        end
    end

    -- 选结果：保底时只在该品阶 >= 当前品阶的候选中抽
    local pool = cands
    if guaranteed then
        local filtered = {}
        for _, r in ipairs(cands) do
            if num(r.rank, 0) >= num(cur.rank, 0) then filtered[#filtered + 1] = r end
        end
        if #filtered > 0 then pool = filtered end
    end
    local chosen = weightedPick(pool)
    local newId = num(chosen.id, 0)
    params[loc] = newId

    if addValue > 0 then
        local rm = wsNew("WorkSkillReformUpdateRemodelingSC")
        rm.RemodelingAddValue = addValue
        wsRespond(ctx, subid("eWorkSkillReformUpdateRemodelingSC", 1017), rm)
    end
    emitCreateGoods(ctx, t)
    emitMoneyAndRes(ctx, store, before)
    dirty(ctx)
    if gcfg and not guaranteed then
        local maxExp = num(gcfg.maxExp, 0)
        if maxExp > 0 and num(params[progKey], 0) >= maxExp then
            -- 只记录达到保底；下一轮自动触发不掉阶
        end
    end
    return reply(E_OK, newId, "")
end

--------------------------------------------------------------------------------
-- 5) 回炉(清除) / 返还：共用「重置到原始装备 + 返还材料」
--------------------------------------------------------------------------------
local function collectReset(store, t, useComLoot)
    local refunds = {}
    local params = ensureParams(t)
    local reformIds = {}
    for i = 0, 2 do
        local id = num(params[i], 0)
        if id > 0 then reformIds[#reformIds + 1] = id end
    end
    -- 改造返还
    for _, id in ipairs(reformIds) do
        local rc = reformRow(id)
        if rc then
            local got = false
            if useComLoot then
                local loot = rc.comLoot and row("LootConfig", rc.comLoot) or nil
                if type(loot) == "table" and type(loot.rewards) == "table" and #loot.rewards > 0 then
                    for _, rw in ipairs(loot.rewards) do
                        local typ, rid, n = tonumber(rw.type) or 5, tonumber(rw.id) or 0, tonumber(rw.num or rw.count) or 0
                        if (typ == 5 or typ == 2) and n > 0 then
                            local resId = (typ == 2) and 0 or rid
                            refunds[resId] = (refunds[resId] or 0) + n
                            got = true
                        end
                    end
                end
            end
            if not got then
                addCostMap(refunds, rowCosts(rc, "disres", "disnum", 4))
            end
        end
    end
    -- 强化返还：FortifyConfig:getByNextID 链上的 disres（同 EquipReformRecastSureWnd.dec:150-165）
    local curId = thingGoodsId(t)
    local rawId = fortifyRawId(curId)
    local guard = 0
    local walk = curId
    while guard < 64 do
        local fc = fortifyByNext(walk)
        if not fc or fc.id == nil then break end
        addCostMap(refunds, rowCosts(fc, "disres", "disnum", 4))
        walk = num(fc.id, 0)
        if walk == 0 then break end
        guard = guard + 1
    end
    return rawId, refunds, reformIds
end

local function applyReset(ctx, store, t, refunds)
    local params = ensureParams(t)
    for _, k in ipairs({ 0, 1, 2, 4, 5, 9 }) do params[k] = 0 end
    -- 返还
    local ids, nums = {}, {}
    local gained = mapToCostList(refunds)
    for _, c in ipairs(gained) do
        addRes(store, c.id, c.num)
        ids[#ids + 1] = c.id
        nums[#nums + 1] = c.num
    end
    return ids, nums
end

function M.reformClearReq(ctx, req)
    local store = ctx.store or {}
    THING.ensureUser(store)
    local equipUid = num(req and req.equipUid, 0)
    local actorId = num(req and req.actorId, 0)

    local function reply(err, reason)
        local sc = wsNew("WorkSkillReformClearSC")
        sc.errCode = err
        sc.equipUid = equipUid
        sc.actorId = actorId
        wsRespond(ctx, subid("eWorkSkillReformClearSC", 1010), sc)
        print(string.format("[WSDBG] 回炉%s equip=%d err=%s 原因=%s",
            err == E_OK and "成功" or "拒绝", equipUid, tostring(err), tostring(reason or "")))
        return sc
    end

    local t = getThing(store, equipUid)
    if not t then return reply(E_INVALID, "装备实例不存在") end
    local curId = thingGoodsId(t)
    local rawId, refunds = collectReset(store, t, false)
    local hasReform = false
    for i = 0, 2 do if getParam(t, i) > 0 then hasReform = true end end
    if curId == rawId and not hasReform then return reply(E_WRONGOP, "无可回炉内容") end

    local before = snapshotMoney(store)
    t.goodsId = rawId
    if t.itemId ~= nil then t.itemId = rawId end
    applyReset(ctx, store, t, refunds)
    emitCreateGoods(ctx, t)
    emitMoneyAndRes(ctx, store, before)
    dirty(ctx)
    return reply(E_OK, "")
end

function M.comReq(ctx, req)
    local store = ctx.store or {}
    THING.ensureUser(store)
    local equipUid = num(req and req.equip, 0)

    local function reply(err, ids, nums, reason)
        local sc = wsNew("WorkSkillComSC")
        sc.errCode = err
        sc.equip = equipUid
        pbwrap.fillRepeated(sc, "res", ids or {})
        pbwrap.fillRepeated(sc, "resNum", nums or {})
        wsRespond(ctx, subid("eWorkSkillComCSC", 1016), sc)
        print(string.format("[WSDBG] 返还%s equip=%d err=%s 原因=%s",
            err == E_OK and "成功" or "拒绝", equipUid, tostring(err), tostring(reason or "")))
        return sc
    end

    local t = getThing(store, equipUid)
    if not t then return reply(E_INVALID, nil, nil, "装备实例不存在") end
    local curId = thingGoodsId(t)
    local rawId, refunds = collectReset(store, t, true)
    local hasReform = false
    for i = 0, 2 do if getParam(t, i) > 0 then hasReform = true end end
    if curId == rawId and not hasReform then return reply(E_WRONGOP, nil, nil, "无可返还内容") end

    local before = snapshotMoney(store)
    t.goodsId = rawId
    if t.itemId ~= nil then t.itemId = rawId end
    local ids, nums = applyReset(ctx, store, t, refunds)
    emitCreateGoods(ctx, t)
    emitMoneyAndRes(ctx, store, before)
    dirty(ctx)
    return reply(E_OK, ids, nums, "")
end

--------------------------------------------------------------------------------
-- 6) 分解 WorkSkillDischantCS(1015 同 subID) → WorkSkillDischantSC
--------------------------------------------------------------------------------
local function dischantGains(dcfg)
    local out = {}
    if type(dcfg) ~= "table" then return out end
    if type(dcfg.resources) == "table" and #dcfg.resources > 0 then
        for _, r in ipairs(dcfg.resources) do
            local n = num(r.num, 0)
            if n > 0 then out[#out + 1] = { id = num(r.id, 0), num = n } end
        end
    else
        for i = 1, 8 do
            local n = num(dcfg["num" .. i], 0)
            if n == 0 then break end
            out[#out + 1] = { id = num(dcfg["res" .. i], 0), num = n }
        end
    end
    return out
end

function M.dischantReq(ctx, req)
    local store = ctx.store or {}
    THING.ensureUser(store)
    local equipUid = num(req and req.equip, 0)

    local function reply(err, ids, nums, reason)
        local sc = wsNew("WorkSkillDischantSC")
        sc.errCode = err
        sc.equip = equipUid
        pbwrap.fillRepeated(sc, "res", ids or {})
        pbwrap.fillRepeated(sc, "resNum", nums or {})
        wsRespond(ctx, subid("eWorkSkillDischantCSC", 1015), sc)
        print(string.format("[WSDBG] 分解%s equip=%d err=%s 原因=%s",
            err == E_OK and "成功" or "拒绝", equipUid, tostring(err), tostring(reason or "")))
        return sc
    end

    local t = getThing(store, equipUid)
    if not t then return reply(E_INVALID, nil, nil, "装备实例不存在") end
    local goodsId = thingGoodsId(t)
    local dcfg = row("DischantConfig", goodsId)
    if not dcfg then return reply(E_WRONGOP, nil, nil, "DischantConfig 无此装备(不可分解)") end
    local owner = isEquippedBy(store, equipUid)
    if owner then return reply(E_WRONGOP, nil, nil, "装备已穿戴 actor=" .. tostring(owner)) end

    local before = snapshotMoney(store)
    local ids, nums = {}, {}
    for _, g in ipairs(dischantGains(dcfg)) do
        local amount = rollAmount(g.num)
        if amount > 0 then
            addRes(store, g.id, amount)
            ids[#ids + 1] = g.id
            nums[#nums + 1] = amount
        end
    end

    -- 移除原装备
    local cnt = num(t.count, 1)
    if cnt > 1 then
        t.count = cnt - 1
        emitCreateGoods(ctx, t)
    else
        store.things[equipUid] = nil
        emitPackageRemove(ctx, { equipUid })
    end

    -- split > 0：额外产出一件 split 装备
    local splitId = num(dcfg.split, 0)
    if splitId > 0 and row("EquipmentConfig", splitId) then
        local nt = newThing(store, splitId)
        emitCreateGoods(ctx, nt)
        emitPackageAdd(ctx, { nt.uid })
    end

    emitMoneyAndRes(ctx, store, before)
    dirty(ctx)
    return reply(E_OK, ids, nums, "")
end

--------------------------------------------------------------------------------
-- 7) 附魔（Enchantment*）
--------------------------------------------------------------------------------
local function enchantTable(store)
    if type(store.enchantments) ~= "table" then store.enchantments = {} end
    return store.enchantments
end

local function enchantGet(store, uid)
    uid = num(uid, 0)
    if uid <= 0 then return nil end
    local tbl = enchantTable(store)
    local e = tbl[uid]
    if type(e) ~= "table" then return nil end
    return e
end

local function nextEnchantUid(store)
    local maxId = num(store.nextEnchantUid, 0)
    for k, e in pairs(enchantTable(store)) do
        local n = num(type(e) == "table" and e.uid or k, 0)
        if n > maxId then maxId = n end
    end
    store.nextEnchantUid = maxId + 1
    return store.nextEnchantUid
end

local function affixCfg(id)
    return row("AffixesConfig", id)
end

local function affixValue(cfg, count)
    if type(cfg) ~= "table" then return 0 end
    local vals = cfg.values
    if type(vals) == "table" then
        local v = vals[count]
        if v == nil then v = vals[#vals] end
        return num(v, 0)
    end
    return num(cfg["value" .. tostring(count)], 0)
end

local function enchantTotal(entry)
    local aff = type(entry) == "table" and entry.affixed or {}
    local count = 0
    for _, id in ipairs(aff) do
        if affixCfg(id) then count = count + 1 end
    end
    if count <= 0 then return 0, 0 end
    local total = 0
    for _, id in ipairs(aff) do
        local c = affixCfg(id)
        if c then total = total + affixValue(c, count) end
    end
    return count, total
end

local function defaultRareTable()
    return {
        { id = 1, maxValues = { 0, 0, 0 }, removeLoot = 38211, lockedLoot = 38201 },
        { id = 2, maxValues = { 777, 777, 777 }, removeLoot = 38312, lockedLoot = 38202 },
        { id = 3, maxValues = { 1484, 1484, 1484 }, removeLoot = 38213, lockedLoot = 38203 },
        { id = 4, maxValues = { 2026, 2026, 2026 }, removeLoot = 38214, lockedLoot = 38204 },
        { id = 5, maxValues = { 2522, 2522, 2522 }, removeLoot = 38215, lockedLoot = 38205 },
    }
end

local function enchantRare(entry)
    local count, total = enchantTotal(entry)
    if count <= 0 then return { id = 1, removeLoot = 38211, lockedLoot = 38201 }, 0, 0 end
    local cc = cfgOf("ConstConfig")
    if type(cc) == "table" and type(cc.getEnchantRare) == "function" then
        local ok, rare = pcall(function() return cc:getEnchantRare(count, total) end)
        if ok and type(rare) == "table" then return rare, count, total end
    end
    local color = (type(cc) == "table" and type(cc.enchantColor) == "table") and cc.enchantColor or defaultRareTable()
    local rare = color[1]
    for _, v in ipairs(color) do
        local mv = type(v.maxValues) == "table" and v.maxValues[count] or 0
        if mv >= total then break end
        rare = v
    end
    return rare or color[1], count, total
end

local function lootRewards(lootId)
    lootId = num(lootId, 0)
    if lootId <= 0 then return nil end
    local loot = row("LootConfig", lootId)
    if type(loot) == "table" and type(loot.rewards) == "table" then return loot.rewards end
    return nil
end

-- 发放 LootConfig 奖励；返回 资源对(ids/nums, 用于回包 res/resNum) 以及是否产生东西帧
local function grantRewards(ctx, store, rewards, ids, nums)
    local changed = false
    for _, rw in ipairs(rewards or {}) do
        local typ = tonumber(rw.type) or 5
        local n = tonumber(rw.num or rw.count) or 0
        local id = tonumber(rw.id) or 0
        if n > 0 then
            if typ == 2 then
                addRes(store, 0, n); changed = true
                ids[#ids + 1] = 0; nums[#nums + 1] = n
            elseif typ == 3 then
                SC.setCrystal(store, SC.getCrystal(store) + n); changed = true
            elseif typ == 5 then
                addRes(store, id, n); changed = true
                ids[#ids + 1] = id; nums[#nums + 1] = n
            elseif typ == 4 then
                local t = newThing(store, id)
                emitCreateGoods(ctx, t)
                emitPackageAdd(ctx, { t.uid })
                changed = true
            end
        end
    end
    return changed
end

local function buildEnchantInfo(e)
    local info = pbwrap.new("WorkSkillMsg_pb", "EnchantmentInfo")
    info.uid = num(e.uid, 0)
    info.level = num(e.level, 1)
    local aff = {}
    for _, id in ipairs(e.affixed or {}) do
        if num(id, 0) > 0 then aff[#aff + 1] = num(id) end
    end
    pbwrap.fillRepeated(info, "affixed", aff)
    info.equipUUID = num(e.equipUid, 0)
    info.isLocked = (e.isLocked == true)
    return info
end

local function sortedEnchantUids(store)
    local out = {}
    for k, e in pairs(enchantTable(store)) do
        if type(e) == "table" then
            out[#out + 1] = num(e.uid or k, 0)
        end
    end
    table.sort(out)
    return out
end

function M.buildSyncEnchantmentSC(store, isTail)
    local sc = wsNew("WorkSkillSyncEnchantmentSC")
    for _, uid in ipairs(sortedEnchantUids(store)) do
        local e = enchantGet(store, uid)
        if e then
            local info = sc.info:add()
            local built = buildEnchantInfo(e)
            info.uid = built.uid
            info.level = built.level
            for _, id in ipairs(built.affixed) do info.affixed:append(id) end
            info.equipUUID = built.equipUUID
            info.isLocked = built.isLocked
        end
    end
    sc.isTail = isTail and true or false
    return sc
end

local function emitSyncEnchantment(ctx, store)
    wsRespond(ctx, subid("eWorkSkillSyncEnchantmentSC", 1023), M.buildSyncEnchantmentSC(store, false))
end

local function equipSlotForThing(store, t)
    local eqRow = row("EquipmentConfig", thingGoodsId(t))
    if not eqRow then return 0 end
    local ok, inv = pcall(require, "logic.inventory")
    if ok and type(inv) == "table" and type(inv.slotOfRow) == "function" then
        local okS, s = pcall(inv.slotOfRow, eqRow)
        if okS and tonumber(s) then return tonumber(s) end
    end
    local typ = num(eqRow.type, 0)
    local cc = cfgOf("ConstConfig")
    if type(cc) == "table" and type(cc.getEquipType) == "function" then
        local okT, et = pcall(function() return cc:getEquipType(typ) end)
        if okT and type(et) == "table" and tonumber(et.slot) then return tonumber(et.slot) end
    end
    if typ >= 1 and typ <= 60 then return 1 end
    if typ >= 61 and typ <= 66 then return 2 end
    local map = { [71] = 3, [72] = 4, [73] = 5, [74] = 6, [91] = 7, [92] = 8, [95] = 8 }
    return map[typ] or 0
end

-- 词条与装备槽位是否兼容（UIEquipHelper.getEnchantCommonEquipSlots，UIEquipHelper.dec:1735-1758）
local function enchantFitsSlot(affixed, slot)
    if slot <= 0 then return true end
    local count = 0
    local slots = {}
    for _, id in ipairs(affixed or {}) do
        local c = affixCfg(id)
        if c then
            if type(c.equipments) ~= "table" then return true end
            count = count + 1
            for _, s in ipairs(c.equipments) do
                slots[tonumber(s)] = (slots[tonumber(s)] or 0) + 1
            end
        end
    end
    if count <= 0 then return false end
    for s, n in pairs(slots) do
        if n >= count and s == slot then return true end
    end
    return false
end

--------------------------------------------------------------------------------
-- 7.1 同步 WorkSkillSyncEnchantmentCS(1022) → SC(1023)
--------------------------------------------------------------------------------
function M.syncEnchantmentReq(ctx, req)
    local store = ctx.store or {}
    emitSyncEnchantment(ctx, store)
    return nil
end

--------------------------------------------------------------------------------
-- 7.2 锁定切换 WorkSkillUpdateEnchantmentLockCS(1026) → SC(1027)
--------------------------------------------------------------------------------
function M.updateEnchantLockReq(ctx, req)
    local store = ctx.store or {}
    local uids = {}
    if req and req.uid then
        for i = 1, #req.uid do uids[#uids + 1] = num(req.uid[i], 0) end
    end
    local applied = {}
    local target = nil
    for _, uid in ipairs(uids) do
        local e = enchantGet(store, uid)
        if e then
            if target == nil then target = not (e.isLocked == true) end
            e.isLocked = target
            applied[#applied + 1] = uid
        end
    end
    local sc = wsNew("WorkSkillUpdateEnchantmentLockSC")
    pbwrap.fillRepeated(sc, "uid", applied)
    sc.lock = target and true or false
    wsRespond(ctx, subid("eWorkSkillUpdateEnchantmentLockSC", 1027), sc)
    if #applied > 0 then dirty(ctx) end
    print(string.format("[WSDBG] 符文锁定 请求=%d 生效=%d lock=%s",
        #uids, #applied, tostring(sc.lock)))
    return sc
end

--------------------------------------------------------------------------------
-- 7.3 分解符文 WorkSkillDecomposeEnchantmentCS(1028) → SC(1029)
--------------------------------------------------------------------------------
function M.decomposeEnchantmentReq(ctx, req)
    local store = ctx.store or {}
    THING.ensureUser(store)
    local uids = {}
    if req and req.uid then
        for i = 1, #req.uid do uids[#uids + 1] = num(req.uid[i], 0) end
    end

    local function reply(err, removed, ids, nums, reason)
        local sc = wsNew("WorkSkillDecomposeEnchantmentSC")
        sc.errCode = err
        pbwrap.fillRepeated(sc, "uid", removed or {})
        pbwrap.fillRepeated(sc, "res", ids or {})
        pbwrap.fillRepeated(sc, "resNum", nums or {})
        wsRespond(ctx, subid("eWorkSkillDecomposeEnchantmentSC", 1029), sc)
        print(string.format("[WSDBG] 分解符文%s n=%d err=%s 原因=%s",
            err == E_OK and "成功" or "拒绝", #(removed or {}), tostring(err), tostring(reason or "")))
        return sc
    end

    if #uids == 0 then return reply(E_INVALID, nil, nil, nil, "uid 列表为空") end
    -- 先整体校验，任意一条非法都不处理（不部分消耗）
    local seen = {}
    for _, uid in ipairs(uids) do
        if seen[uid] then return reply(E_INVALID, nil, nil, nil, "重复 uid=" .. uid) end
        seen[uid] = true
        local e = enchantGet(store, uid)
        if not e then return reply(E_INVALID, nil, nil, nil, "符文不存在 uid=" .. uid) end
        if e.isLocked then return reply(E_WRONGOP, nil, nil, nil, "已锁定 uid=" .. uid) end
        if num(e.equipUid, 0) > 0 then return reply(E_WRONGOP, nil, nil, nil, "已镶嵌 uid=" .. uid) end
    end

    local rewards = {}
    for _, uid in ipairs(uids) do
        local e = enchantGet(store, uid)
        local rare = enchantRare(e)
        local rw = (type(rare) == "table") and lootRewards(rare.removeLoot) or nil
        if rw then
            for _, r in ipairs(rw) do rewards[#rewards + 1] = r end
        end
    end

    local before = snapshotMoney(store)
    local ids, nums = {}, {}
    grantRewards(ctx, store, rewards, ids, nums)
    for _, uid in ipairs(uids) do enchantTable(store)[uid] = nil end
    emitMoneyAndRes(ctx, store, before)
    dirty(ctx)
    return reply(E_OK, uids, ids, nums, "")
end

--------------------------------------------------------------------------------
-- 7.4 镶嵌 WorkSkillEquipEnchantmentCS(1020) → SC(1021)
--------------------------------------------------------------------------------
local function sendEquipEnchantmentSC(ctx, err)
    local sc = wsNew("WorkSkillEquipEnchantmentSC")
    sc.errCode = err
    wsRespond(ctx, subid("eWorkSkillEquipEnchantmentSC", 1021), sc)
    return sc
end

function M.equipEnchantmentReq(ctx, req)
    local store = ctx.store or {}
    local enchantUid = num(req and req.enchantmentUid, 0)
    local equipUid = num(req and req.equipUid, 0)

    local function fail(err, reason)
        print(string.format("[WSDBG] 镶嵌拒绝 enchant=%d equip=%d err=%s 原因=%s",
            enchantUid, equipUid, tostring(err), tostring(reason or "")))
        return sendEquipEnchantmentSC(ctx, err)
    end

    local e = enchantGet(store, enchantUid)
    if not e then return fail(E_INVALID, "符文不存在") end
    local t = getThing(store, equipUid)
    if not t then return fail(E_INVALID, "装备实例不存在") end
    if num(e.equipUid, 0) > 0 then return fail(E_WRONGOP, "符文已被镶嵌") end
    local slot = equipSlotForThing(store, t)
    if not enchantFitsSlot(e.affixed, slot) then return fail(E_INELIG, "词条与装备槽位不匹配 slot=" .. tostring(slot)) end

    -- 原符文退回库存
    for _, other in pairs(enchantTable(store)) do
        if type(other) == "table" and num(other.equipUid, 0) == equipUid then
            other.equipUid = 0
        end
    end
    e.equipUid = equipUid
    local aff = {}
    for _, id in ipairs(e.affixed or {}) do
        if num(id, 0) > 0 then aff[#aff + 1] = num(id) end
    end
    t.affixes = aff

    emitCreateGoods(ctx, t)
    emitSyncEnchantment(ctx, store)
    dirty(ctx)
    local sc = sendEquipEnchantmentSC(ctx, E_OK)
    print(string.format("[WSDBG] 镶嵌成功 enchant=%d equip=%d", enchantUid, equipUid))
    return sc
end

--------------------------------------------------------------------------------
-- 7.5 卸下符文 WorkSkillRemoveEnchantmentCS(1131)（无专属回包）
--     成功后发 CreateGoodsSC + SyncEnchantmentSC + EquipEnchantmentSC(OK) 触发
--     客户端 EQUIP_ENCHANT_RESULT 刷新（EquipEnchantWnd.dec:79,93-97）。
--------------------------------------------------------------------------------
function M.removeEnchantmentReq(ctx, req)
    local store = ctx.store or {}
    THING.ensureUser(store)
    local equipUid = num(req and req.equipUid, 0)

    local function fail(err, reason)
        print(string.format("[WSDBG] 卸下符文拒绝 equip=%d err=%s 原因=%s",
            equipUid, tostring(err), tostring(reason or "")))
        return sendEquipEnchantmentSC(ctx, err)
    end

    local t = getThing(store, equipUid)
    if not t then return fail(E_INVALID, "装备实例不存在") end
    if type(t.affixes) ~= "table" or #t.affixes == 0 then return fail(E_WRONGOP, "装备未附魔") end

    -- 消耗 rare.removeLoot（EnchantDetachSureWnd.dec:130-140）
    local entry = { affixed = t.affixes }
    local rare = enchantRare(entry)
    local costs = {}
    for _, rw in ipairs(lootRewards(rare and rare.removeLoot) or {}) do
        local typ, n, id = tonumber(rw.type) or 5, tonumber(rw.num or rw.count) or 0, tonumber(rw.id) or 0
        if typ == 2 then costs[#costs + 1] = { id = 0, num = n }
        elseif typ == 5 then costs[#costs + 1] = { id = id, num = n } end
    end
    local before = snapshotMoney(store)
    local okPay, perr, why = payCosts(store, costs)
    if not okPay then return fail(perr, why) end

    t.affixes = {}
    for _, other in pairs(enchantTable(store)) do
        if type(other) == "table" and num(other.equipUid, 0) == equipUid then
            other.equipUid = 0
        end
    end
    emitCreateGoods(ctx, t)
    emitSyncEnchantment(ctx, store)
    emitMoneyAndRes(ctx, store, before)
    dirty(ctx)
    local sc = sendEquipEnchantmentSC(ctx, E_OK)
    print(string.format("[WSDBG] 卸下符文成功 equip=%d", equipUid))
    return sc
end

--------------------------------------------------------------------------------
-- 7.6 符文合成 WorkSkillEnchantmentCompoundCS(1018) → SC(1019)
--     输入数量必须为 3 的倍数；每 3 个合成 1 个（取其中价值最高者为底，
--     词条按 EnchantLevelUpConfig.lvUpPro 升级到 getNextAffixe）。
--------------------------------------------------------------------------------
local function levelUpCfg(level)
    local c = cfgOf("EnchantLevelUpConfig")
    if type(c) == "table" then
        if type(c.get) == "function" then
            local ok, r = pcall(function() return c:get(level) end)
            if ok and type(r) == "table" then return r end
        end
        if type(c.datebase) == "table" and type(c.datebase[level]) == "table" then return c.datebase[level] end
    end
    return nil
end

local function nextAffixId(id)
    local c = cfgOf("AffixesConfig")
    if type(c) == "table" and type(c.getNextAffixe) == "function" then
        local ok, r = pcall(function() return c:getNextAffixe(id) end)
        if ok and r ~= nil then return (type(r) == "table") and num(r.id, 0) or num(r, 0) end
    end
    if affixCfg(num(id) + 1) then return num(id) + 1 end
    return 0
end

function M.enchantmentCompoundReq(ctx, req)
    local store = ctx.store or {}
    local uids = {}
    if req and req.enchantmentUid then
        for i = 1, #req.enchantmentUid do uids[#uids + 1] = num(req.enchantmentUid[i], 0) end
    end
    local lockUid = num(req and req.uid, 0)
    local lockAffix = num(req and req.affixId, 0)

    local function reply(err, newUids, reason)
        local sc = wsNew("WorkSkillEnchantmentCompoundSC")
        sc.errCode = err
        pbwrap.fillRepeated(sc, "enchantmentUid", newUids or {})
        wsRespond(ctx, subid("eWorkSkillEnchantmentCompoundSC", 1019), sc)
        print(string.format("[WSDBG] 符文合成%s 输入=%d 产出=%d err=%s 原因=%s",
            err == E_OK and "成功" or "拒绝", #uids, #(newUids or {}), tostring(err), tostring(reason or "")))
        return sc
    end

    if #uids < 3 or (#uids % 3) ~= 0 then return reply(E_INVALID, nil, "数量必须是 3 的倍数") end
    local entries, seen = {}, {}
    for _, uid in ipairs(uids) do
        if seen[uid] then return reply(E_INVALID, nil, "重复 uid=" .. uid) end
        seen[uid] = true
        local e = enchantGet(store, uid)
        if not e then return reply(E_INVALID, nil, "符文不存在 uid=" .. uid) end
        if num(e.equipUid, 0) > 0 then return reply(E_WRONGOP, nil, "已镶嵌 uid=" .. uid) end
        if e.isLocked then return reply(E_WRONGOP, nil, "已锁定 uid=" .. uid) end
        entries[#entries + 1] = e
    end
    local lockEntry = nil
    if lockAffix > 0 and lockUid > 0 then
        lockEntry = enchantGet(store, lockUid)
        if not lockEntry or not seen[lockUid] then return reply(E_INVALID, nil, "锁定词条所属符文不在输入中") end
        local found = false
        for _, id in ipairs(lockEntry.affixed or {}) do
            if num(id) == lockAffix then found = true end
        end
        if not found then return reply(E_INVALID, nil, "锁定词条不在该符文中") end
    end

    -- 锁词条附加消耗（锁定消耗，有 LootConfig 才扣）
    local extraRewards = nil
    if lockAffix > 0 then
        if nextAffixId(lockAffix) > 0 then
            local rare = enchantRare(lockEntry)
            extraRewards = lootRewards(rare and rare.lockedLoot)
        else
            local cc = cfgOf("ConstConfig")
            local lid = (type(cc) == "table" and tonumber(cc.maxMixLock)) or 38203
            extraRewards = lootRewards(lid)
        end
    end
    local before = snapshotMoney(store)
    if extraRewards then
        local costs = {}
        for _, rw in ipairs(extraRewards) do
            local typ, n, id = tonumber(rw.type) or 5, tonumber(rw.num or rw.count) or 0, tonumber(rw.id) or 0
            if typ == 2 then costs[#costs + 1] = { id = 0, num = n }
            elseif typ == 5 then costs[#costs + 1] = { id = id, num = n } end
        end
        local okPay, perr, why = payCosts(store, costs)
        if not okPay then return reply(perr, nil, "锁定合成消耗不足:" .. tostring(why)) end
    end

    local newUids = {}
    for i = 1, #entries, 3 do
        -- 取三个中总价值最高者为底
        local base, baseTotal = entries[i], -1
        for j = i, i + 2 do
            local _, tot = enchantTotal(entries[j])
            if tot > baseTotal then base, baseTotal = entries[j], tot end
        end
        local _, baseTotal2 = enchantTotal(base)
        local _, lv = nil, 1
        local cc = cfgOf("ConstConfig")
        local levelCfg = nil
        -- 等级 = AffixesConfig.level 的最大值
        for _, id in ipairs(base.affixed or {}) do
            local c = affixCfg(id)
            if c and num(c.level, 0) > num(lv, 0) then lv = num(c.level) end
        end
        levelCfg = levelUpCfg(lv)
        local pro = levelCfg and num(levelCfg.lvUpPro, 0) or 10000
        local newAff = {}
        local upgraded = false
        for _, id in ipairs(base.affixed or {}) do
            local nid = num(id)
            local mustUp = (lockAffix > 0 and base.uid == lockUid and nid == lockAffix)
            if mustUp or (pro >= 10000) or (pro > 0 and (rng() * 10000) < pro) then
                local nx = nextAffixId(nid)
                if nx > 0 then nid = nx; upgraded = true end
            end
            newAff[#newAff + 1] = nid
        end
        if #newAff == 0 then newAff = { 101 } end
        local newLevel = lv + (upgraded and 1 or 0)
        local e = {
            uid = nextEnchantUid(store),
            level = newLevel,
            affixed = newAff,
            equipUid = 0,
            isLocked = false,
        }
        enchantTable(store)[e.uid] = e
        newUids[#newUids + 1] = e.uid
    end
    for _, uid in ipairs(uids) do enchantTable(store)[uid] = nil end

    -- 客户端结果窗要按 uid 从 EnchantPart 查新符文：必须先同步再回结果
    emitSyncEnchantment(ctx, store)
    emitMoneyAndRes(ctx, store, before)
    dirty(ctx)
    return reply(E_OK, newUids, "")
end

--------------------------------------------------------------------------------
-- 7.7 调试随机符文 WorkSkillRandomEnchantmentDebugCS(1025)
--     请求类名 WorkSkillRandomEnchantmentCS{groupId}
--     回包：eWorkSkillSyncSingleEnchantmentSC(1024)（客户端 add + ADD_ENCHANT_DATA）
--------------------------------------------------------------------------------
function M.randomEnchantmentReq(ctx, req)
    local store = ctx.store or {}
    local groupId = num(req and req.groupId, 0)
    local pool = {}
    for _, r in ipairs(allRows("AffixesConfig")) do
        if num(r.level, 1) == 1 then
            local match = (num(r.randomGroup, 0) == groupId)
            if not match and type(r.compatibleRandomGroup) == "table" then
                for _, g in ipairs(r.compatibleRandomGroup) do
                    if num(g) == groupId then match = true end
                end
            end
            if match then pool[#pool + 1] = r end
        end
    end
    if #pool == 0 then
        for _, r in ipairs(allRows("AffixesConfig")) do
            if num(r.level, 1) == 1 then pool[#pool + 1] = r end
        end
    end
    if #pool == 0 then
        local sc = pbwrap.new("WorkSkillMsg_pb", "WorkSkillSyncEnchantmentSC")
        sc.isTail = false
        wsRespond(ctx, subid("eWorkSkillSyncSingleEnchantmentSC", 1024), sc)
        print("[WSDBG] 随机符文失败：AffixesConfig 为空 group=" .. tostring(groupId))
        return nil
    end
    local pick = pool[math.floor(rng() * #pool) + 1] or pool[1]
    local e = {
        uid = nextEnchantUid(store),
        level = num(pick.level, 1),
        affixed = { num(pick.id, 0) },
        equipUid = 0,
        isLocked = false,
    }
    enchantTable(store)[e.uid] = e
    dirty(ctx)

    -- 回包类名/枚举：eWorkSkillSyncSingleEnchantmentSC(1024) 的客户端 ret 用
    -- WorkSkillSyncEnchantmentSC 解析（RunGameState.dec:417）
    local sc = pbwrap.new("WorkSkillMsg_pb", "WorkSkillSyncEnchantmentSC")
    local info = sc.info:add()
    local built = buildEnchantInfo(e)
    info.uid = built.uid
    info.level = built.level
    for _, id in ipairs(built.affixed) do info.affixed:append(id) end
    info.equipUUID = built.equipUUID
    info.isLocked = built.isLocked
    sc.isTail = false
    wsRespond(ctx, subid("eWorkSkillSyncSingleEnchantmentSC", 1024), sc)
    print(string.format("[WSDBG] 调试随机符文 group=%s → uid=%d affix=%s", tostring(groupId), e.uid, tostring(e.affixed[1])))
    return sc
end

--------------------------------------------------------------------------------
-- 登录补发帧（Lead 在 login.flushPendingGroups 的 PackageSC 之后调用）
--------------------------------------------------------------------------------
function M.buildLoginFrames(store)
    local frames = {}
    store = store or {}
    -- 1) 已解锁配方
    local formulas = {}
    if type(store.formulas) == "table" then
        for _, id in ipairs(store.formulas) do formulas[#formulas + 1] = num(id) end
        table.sort(formulas)
    end
    local part = wsNew("WorkSkillPartSC")
    pbwrap.fillRepeated(part, "formulas", formulas)
    frames[#frames + 1] = { cmdID = WS_CMD, subID = subid("eWorkSkillPartSC", 1000), msg = part,
        desc = "登录补发已解锁打造配方 WorkSkillPartSC" }

    -- 2) 修正版 CreateGoodsSC（params/affixes）：登录补包阶段的 CreateGoodsSC 不含 params，
    --    重发一次让客户端实体带上改造/强化/附魔状态（thingfactory.dec:392-432 原地覆盖）。
    local uids = {}
    for uid, t in pairs(store.things or {}) do
        if type(t) == "table" and (type(t.params) == "table" or (type(t.affixes) == "table" and #t.affixes > 0)) then
            uids[#uids + 1] = num(t.uid or uid, 0)
        end
    end
    table.sort(uids)
    for _, uid in ipairs(uids) do
        local t = getThing(store, uid)
        if t then
            frames[#frames + 1] = { cmdID = C.cmd.THING, subID = thingSub("eCreateGoods", 1019),
                msg = M.buildCreateGoodsSC(t), desc = "登录补发装备参数/附魔 uid=" .. uid }
        end
    end

    -- 3) 符文库存全量同步
    if next(enchantTable(store)) ~= nil then
        frames[#frames + 1] = { cmdID = WS_CMD, subID = subid("eWorkSkillSyncEnchantmentSC", 1023),
            msg = M.buildSyncEnchantmentSC(store, false), desc = "登录补发符文库存" }
    end
    return frames
end

--------------------------------------------------------------------------------
-- 路由导出（Lead 把 "logic.workskill" 加入 init.lua modules，并登记 CMD_MODULE）
--------------------------------------------------------------------------------
M.ROUTES = {
    { WS_CMD, subid("eWorkSkillFortifyCS", 1002), M.fortifyReq,
      "装备强化 WorkSkillFortifyCS(1002) -> CreateGoodsSC? + WorkSkillFortifySC(1011)" },
    { WS_CMD, subid("eWorkSkillFormulaCS", 1001), M.formulaReq,
      "打造装备 WorkSkillFormulaCS(1001) -> CreateGoodsSC + PackageAddItemSC + WorkSkillFormulaSC(1012)" },
    { WS_CMD, subid("eWorkSkillFormulaUnlockCS", 1013), M.formulaUnlockReq,
      "解锁配方 WorkSkillFormulaUnlockCS(1013) -> WorkSkillFormulaUnlockSC(1014)" },
    { WS_CMD, subid("eWorkSkillReformCS", 1003), M.reformReq,
      "改造 WorkSkillReformCS(1003) -> CreateGoodsSC + WorkSkillReformSC(1007)" },
    { WS_CMD, subid("eWorkSkillReformWashCS", 1004), M.reformWashReq,
      "洗练 WorkSkillReformWashCS(1004) -> [RemodelingSC] + CreateGoodsSC + WorkSkillReformWashSC(1008)" },
    { WS_CMD, subid("eWorkSkillReformClearCS", 1006), M.reformClearReq,
      "回炉 WorkSkillReformClearCS(1006) -> CreateGoodsSC + WorkSkillReformClearSC(1010)" },
    { WS_CMD, subid("eWorkSkillDischantCSC", 1015), M.dischantReq,
      "分解装备 WorkSkillDischantCS(1015) -> PackageRemoveItemSC + CreateGoodsSC? + WorkSkillDischantSC(1015)" },
    { WS_CMD, subid("eWorkSkillComCSC", 1016), M.comReq,
      "返还 WorkSkillComCS(1016) -> CreateGoodsSC + WorkSkillComSC(1016)" },
    { WS_CMD, subid("eWorkSkillEnchantmentCompoundCS", 1018), M.enchantmentCompoundReq,
      "符文合成 WorkSkillEnchantmentCompoundCS(1018) -> SyncEnchantmentSC + WorkSkillEnchantmentCompoundSC(1019)" },
    { WS_CMD, subid("eWorkSkillEquipEnchantmentCS", 1020), M.equipEnchantmentReq,
      "镶嵌符文 WorkSkillEquipEnchantmentCS(1020) -> CreateGoodsSC + SyncEnchantmentSC + WorkSkillEquipEnchantmentSC(1021)" },
    { WS_CMD, subid("eWorkSkillSyncEnchantmentCS", 1022), M.syncEnchantmentReq,
      "同步符文 WorkSkillSyncEnchantmentCS(1022) -> WorkSkillSyncEnchantmentSC(1023)" },
    { WS_CMD, subid("eWorkSkillRandomEnchantmentDebugCS", 1025), M.randomEnchantmentReq,
      "调试随机符文 eWorkSkillRandomEnchantmentDebugCS(1025) -> SyncSingleEnchantmentSC(1024)" },
    { WS_CMD, subid("eWorkSkillUpdateEnchantmentLockCS", 1026), M.updateEnchantLockReq,
      "符文锁定 WorkSkillUpdateEnchantmentLockCS(1026) -> WorkSkillUpdateEnchantmentLockSC(1027)" },
    { WS_CMD, subid("eWorkSkillDecomposeEnchantmentCS", 1028), M.decomposeEnchantmentReq,
      "分解符文 WorkSkillDecomposeEnchantmentCS(1028) -> WorkSkillDecomposeEnchantmentSC(1029)" },
    { WS_CMD, subid("eWorkSkillRemoveEnchantmentCS", 1131), M.removeEnchantmentReq,
      "卸下符文 WorkSkillRemoveEnchantmentCS(1131) -> CreateGoodsSC + SyncEnchantmentSC + WorkSkillEquipEnchantmentSC(1021)" },
}

M.CMD_ID = WS_CMD

return M
