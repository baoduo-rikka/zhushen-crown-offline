--------------------------------------------------------------------------------
-- alchemy.lua —— 城堡炼金工坊：配方提交、真实扣料、按配置概率逐批产出
--
-- 【协议依据（客户端反汇编明文）】
--   * 请求：CastleMsg(3009) / eCastleAlchemyCS(1062) → CastleAlchemyCS{id,num,times}
--       net/GameController.dec:1903-1910
--         function GameController:CastleAlchemyCS(id, num, times)
--           local request = CastlelMsg_pb.CastleAlchemyCS()
--           request.id = id; request.num = num; request.times = times
--           self:sendMessage(GlobalMsgDef_pb.eCastleMsg, CastlelMsg_pb.eCastleAlchemyCS, request)
--         end
--       发送点：windows/castle/alchemy/AlchemyCostWnd.dec:230-233
--         onSure() → controller_:CastleAlchemyCS(self.recipeId_, self.itemNum_, self.batchNum_)
--       字段（CastlelMsg_pb.dec:1619-1649，schema 同样为 int32）：
--         id    = RecipeConfig 行 id
--         num   = itemNum_（单批投入份数 1..maxNum_）
--         times = batchNum_（批次数；canBatch==1 时界面隐藏批次栏，恒为 1）
--   * 回包：同模块 eCastleAlchemySC(1063) → CastleAlchemySC{result=1 repeated int32, id=2, num=3}
--       net/RunGameState.dec:346 注册 castleMsg[eCastleAlchemySC]
--       net/RunGameState.dec:3482-3492：
--         ACTION_EVENT_DISPATCHER:sendEvent(EventID.UI_WAITING)
--         local nums = #ret.result
--         if nums > 0 then
--           if nums == 1 and ret.result[1] >= 0 then
--             AlchemyResultWnd:initData({ result = ret.result[1], id = ret.id, num = ret.num })
--           elseif nums > 1 then
--             AlchemyResultsWnd:initData({ result = ret.result, id = ret.id, num = ret.num })
--           end
--         end
--       ⇒ result 是「每批一个整数」：0 = 失败，非 0（=1）= 成功：
--         windows/castle/alchemy/AlchemyResultWnd.dec:43-68
--           data.result == 0 → failedOutput / 失败文案；否则 output / 成功文案；
--           每个产物按 LootConfig:get(...).rewards 的 v.num * data.num 展示
--         windows/castle/alchemy/AlchemyResultsWnd.dec:75-123 逐项同样的 0/非0 判定。
--       ⇒ 空表或单元素负数都**不会开结果窗**；客户端 `result[1] >= 0` 的显式判断
--         就是给「拒绝/非法请求」留的负值通道。本模块用负数表示明确拒绝、不扣料：
--         -1 未知配方 / -2 建筑等级未解锁 / -3 参数非法 / -4 材料不足
--         -5 炼金术师人数不足 / -6 未支持的配置类型 / -7 配置缺失
--
-- 【配置依据（app/cfg/data/*.dec 为明文 zip 内 lua，逻辑层从 _G 读取）】
--   * CastleConfig:getBuilding(BUILDING_TYPE_ALCHEMY=13)（global.dec:1178）
--       app/cfg/allconfigs.dec:2547-2570 通过 BuildingKey[13]='alchemy' 取 self.buildings.alchemy
--       castle.lua 配置：logBase=600；levels[建筑等级+1] 给 basePro（等级概率加成）与 recipe 列表：
--         buildingLv 0 → levels[1] 无配方；
--         buildingLv 1 → levels[2] basePro=0 recipe={10001}
--         buildingLv 2 → levels[3] basePro=100000 recipe={10001}
--         buildingLv 3.. → 逐步解锁 10002/11001/12001/17001 ...（levels[4..12]）
--       AlchemyRoomWnd.dec:104-163 只显示 levels[buildingLv+1] 与 levels[buildingLv+2]
--       （下一级配方显示锁：createItem 的 buildingLv >= needLv 判断，:186-199）
--       ⇒ 服务端校验：配方必须出现在 levels[当前建筑等级+1].recipe 里，否则拒绝。
--   * RecipeConfig:get(id)（recipe.lua，共 89 行）：字段
--       clientType(0/1), actorNum(需要炼金队伍人数 1或2), baseCost/extraCost(LootConfig 组 id),
--       basePro/extraPro(百万分比), output/failedOutput(LootConfig 组 id), canBatch, icon/iconSucc...
--       AlchemyCostWnd.dec:97-131 / :149-198 的成本与概率公式：
--         baseRate      = cfg.basePro / 1000000
--         levelBonus    = levels[buildingLv+1].basePro / 1000000
--         alchemistBonus= math.log(groupNum+1) / math.log(info.logBase)
--         artifactRate  = DataPropID.DATA_ALCHEMY_ADD_RATE_U_D(129) / 1000000
--         basePro_      = baseRate * (1 + levelBonus + alchemistBonus + artifactRate)
--         extraPro_     = cfg.extraPro / 1000000
--         单批成功率    = clamp(basePro_ * (1 + (itemNum-1)*extraPro_), 0, 1)
--         maxNum_       = canBatch==1 → max(1, min floor(have/v.num))（extraCost 材料上限）
--                         否则 → math.ceil((1/basePro_ - 1)/extraPro_) + 1
--         成本          = LootConfig:get(baseCost)  × batchNum(=canBatch==1 ? 1 : times)
--                       + LootConfig:get(extraCost) × itemNum × batchNum
--         AlchemyCostWnd.dec:81 批次 SelectNumBox maxnum=10,minnum=1；
--         :230 请求参数顺序 (recipeId_, itemNum_, batchNum_)。
--   * LootConfig:get(groupId) → { rewards = { {type,num,id}, ... } }
--       app/cfg/allconfigs.dec:1318-1350 由 ltN_type/ltN_param1(num)/ltN_param2(id) 解析；
--       REWARD_TYPE（global.dec:1061）：2=银币 3=水晶 4=装备 5=资源 17=可选箱。
--       真实炼金配置里消耗/产出全部 type=5 资源（少数产出是 type=17 可选箱 1701026），
--       本模块同时支持 type=2/3/4/5/17，其余类型按「未支持配置」拒绝。
--   * OptionalBoxConfig:get(17, boxId)（allconfigs.dec:5160-5190）：
--       box.loot 是可选 LootConfig 组 id 列表；离线规则：炼金产出的可选箱自动开箱，
--       按持久化 rng 从 box.loot 中随机选 1 组发放（原版需玩家另开选箱界面）。
--   * 炼金队伍：ActorGroupID.ALCHEMY_GROUP_ID=13（global.dec:1729）；
--       AlchemyRoomWnd.dec:89-102 从 actorPart:getOtherTeamGroup(13) 取人，
--       :331-335 只有 occ==521 或 9521 的「炼金术士」可加入；:278-284
--       要求 groupNum >= cfg.actorNum，否则确定按钮灰。
--       离线存档里该组就是 store.actorGroups[13] = { name, actors={dbId/uids} }。
--       校验：组内 >0 且能对应到 store.actors 成员的数量 >= cfg.actorNum。
--       （离线版默认没有 521 职业角色，真实可玩需 Lead 按文档集成清单补队伍/职业；
--        本模块提供 M.ensureAlchemistGroup 辅助，不自动改职业。）
--
-- 【存档结构（store，随 data/store.lua JSON 持久化；旧档缺字段自动补）】
--   store.alchemy = { version = 1, rngState = 1..2147483646,
--                     total = 已提交批数, success = 成功批数 }
--   rngState：Park-Miller LCG（16807 * state % 2147483647），每次判定前先推进一次。
--   扣料直接改 store.resources[id].value / user.props[245,247]，发奖直接入账同一份存储；
--   全部校验通过才扣料，非法请求不改存档也不推进 rngState。
--
-- 【帧顺序（成功/已受理路径）】
--   1) CastleAlchemySC{result[], id, num}（客户端清 waiting + 打开结果窗）
--   2) ThingBrushPropMsgSC（银币 245 / 水晶 247 有变化时，顶栏数字）
--   3) ResourceRefreshSC（part.resourceEntries → buildResourcePartSC，资源栏整表）
--   4) CreateGoodsSC(1019) + PackageAddItemSC(1028)（仅当产出含 type=4 装备实例时）
--   最后 ctx.store_dirty() 落盘；成就钩子 pcall achievement.recordEvent：
--     t30052 炼金成功次数（+ 本次成功批数）、t30053 炼金术师人数（只补差额）。
--------------------------------------------------------------------------------
local M = {}

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local SC = require "logic.shopcfg"

local P = C.prop or {}

local CMD_CASTLE = C.cmd.CASTLE
local SUB_CS = (C.pb.Castle and C.pb.Castle.eCastleAlchemyCS) or 1062
local SUB_SC = (C.pb.Castle and C.pb.Castle.eCastleAlchemySC) or 1063
local CMD_THING = C.cmd.THING
local THING = C.pb.Thing or {}

local BUILDING_ALCHEMY = 13       -- BuildingTypeEnum.BUILDING_TYPE_ALCHEMY（global.dec:1178）
local GROUP_ALCHEMY   = 13        -- ActorGroupID.ALCHEMY_GROUP_ID（global.dec:1729）
local MAX_BATCH       = 10        -- AlchemyCostWnd.dec:81 batch SelectNumBox maxnum=10
local RES_SILVER_ID   = 0         -- ResourceType.RESOURCE_SILVER_TYPE
local RES_CRYSTAL_ID  = 4         -- ResourceType.RESOURCE_CRYSTAL_TYPE
local DATA_ALCHEMY_ADD_RATE = 129 -- DataPropID.DATA_ALCHEMY_ADD_RATE_U_D（DataPropID.dec:73）
local ALCHEMIST_OCCS  = { [521] = true, [9521] = true } -- AlchemyRoomWnd.dec:329

M.ALCHEMY_OCCS = ALCHEMIST_OCCS
M.MAX_BATCH = MAX_BATCH

-- 结果码（约定见文件头）
M.RESULT_FAIL    = 0
M.RESULT_SUCCESS = 1
M.ERR = {
    UNKNOWN_RECIPE = -1,
    LOCKED         = -2,
    BAD_PARAM      = -3,
    MATERIALS      = -4,
    ACTORS         = -5,
    UNSUPPORTED    = -6,
    CONFIG         = -7,
}

M.DEFAULT_RNG_STATE = 20261217
local RNG_MOD = 2147483647
local RNG_MUL = 16807

M.DEFAULT_GROUP_NAME = "炼金工坊"

--------------------------------------------------------------------------------
-- 小工具
--------------------------------------------------------------------------------
local function num(v, default)
    local n = tonumber(v)
    if n == nil or n ~= n or n == math.huge or n == -math.huge then return default or 0 end
    return n
end

local function int(v, default)
    local n = num(v, nil)
    if n == nil then return default or 0 end
    return math.floor(n)
end

local function safeInt32(v)
    local n = num(v, 0)
    n = math.floor(n)
    if n > 2147483647 then n = 2147483647 elseif n < -2147483648 then n = -2147483648 end
    return n
end

local function globalCfg(name)
    local c = rawget(_G, name)
    if type(c) == "table" then return c end
    return nil
end

-- 统一配置取值：_G.<Name>:get(id)（pcall 兜底，缺配置返回 nil 不抛错）
local function cfgGet(name, id)
    local c = globalCfg(name)
    if not c or type(c.get) ~= "function" then return nil end
    local ok, row = pcall(function() return c:get(id) end)
    if ok and type(row) == "table" then return row end
    return nil
end

-- 炼金建筑配置：CastleConfig:getBuilding(13) → getBuildings().alchemy → .alchemy
local function alchemyBuildingCfg()
    local c = globalCfg("CastleConfig")
    if not c then return nil end
    if type(c.getBuilding) == "function" then
        local ok, r = pcall(function() return c:getBuilding(BUILDING_ALCHEMY) end)
        if ok and type(r) == "table" then return r end
    end
    if type(c.getBuildings) == "function" then
        local ok, b = pcall(function() return c:getBuildings() end)
        if ok and type(b) == "table" and type(b.alchemy) == "table" then return b.alchemy end
    end
    if type(c.buildings) == "table" and type(c.buildings.alchemy) == "table" then
        return c.buildings.alchemy
    end
    if type(c.alchemy) == "table" then return c.alchemy end
    return nil
end

-- LootConfig 组 → rewards；兼容 rewards 尚未解析时直接读 ltN_* 原行
local function lootRewards(groupId)
    if type(groupId) ~= "number" or groupId <= 0 then return nil end
    local row = cfgGet("LootConfig", groupId)
    if type(row) ~= "table" then return nil end
    local rewards = row.rewards
    if type(rewards) ~= "table" then
        rewards = {}
        for i = 1, 20 do
            local ty = int(row["lt" .. i .. "_type"], 0)
            if ty == 0 then break end
            rewards[#rewards + 1] = {
                type = ty,
                num = int(row["lt" .. i .. "_param1"], 0),
                id = int(row["lt" .. i .. "_param2"], 0),
            }
        end
        if #rewards == 0 then return nil end
    end
    return rewards
end

-- OptionalBoxConfig:get(17, id)（兼容测试 stub 的 get(id) 单参写法）
local function optionalBox(boxId)
    local c = globalCfg("OptionalBoxConfig")
    if not c then return nil end
    if type(c.get) == "function" then
        local ok, r = pcall(function() return c:get(17, boxId) end)
        if ok and type(r) == "table" then return r end
        ok, r = pcall(function() return c:get(boxId) end)
        if ok and type(r) == "table" then return r end
    end
    if type(c.boxs) == "table" and type(c.boxs[17]) == "table" then
        return c.boxs[17][boxId]
    end
    return nil
end

--------------------------------------------------------------------------------
-- 存档状态 & RNG
--------------------------------------------------------------------------------
function M.ensure(store)
    store = store or {}
    local a = store.alchemy
    if type(a) ~= "table" then a = {}; store.alchemy = a end
    a.version = 1
    local s = a.rngState
    if type(s) ~= "number" or s ~= math.floor(s) or s <= 0 or s >= RNG_MOD then
        s = M.DEFAULT_RNG_STATE
    end
    a.rngState = s
    a.total = int(a.total, 0)
    a.success = int(a.success, 0)
    return a
end

function M.getRngState(store)
    return M.ensure(store).rngState
end

function M.setRngState(store, state)
    local a = M.ensure(store)
    local s = int(state, M.DEFAULT_RNG_STATE)
    if s <= 0 or s >= RNG_MOD then s = M.DEFAULT_RNG_STATE end
    a.rngState = s
    return s
end

-- 推进一次并返回 [0,1) 均匀数（Park-Miller LCG；state 恒为 1..MOD-1）
function M.nextRand(store)
    local a = M.ensure(store)
    local s = (a.rngState * RNG_MUL) % RNG_MOD
    if s <= 0 then s = 1 end
    a.rngState = s
    return s / RNG_MOD
end

--------------------------------------------------------------------------------
-- 队伍 / 资源 / 货币
--------------------------------------------------------------------------------
local function actorByAnyId(store, id)
    local actors = store.actors or {}
    local a = actors[id]
    if type(a) == "table" then return a end
    for _, v in pairs(actors) do
        if type(v) == "table" and type(v.props) == "table" then
            local dbid = tonumber(v.props[P.ACTOR_PROP_ACTORID])
            if dbid == id then return v end
        end
    end
    return nil
end

-- 炼金队伍(组13)内有效成员数量（成员须是真实存在的角色）
function M.alchemyGroupCount(store)
    local groups = (store and store.actorGroups) or {}
    local g = groups[GROUP_ALCHEMY]
    if type(g) ~= "table" or type(g.actors) ~= "table" then return 0 end
    local seen, count = {}, 0
    for _, v in ipairs(g.actors) do
        local id = int(v, 0)
        if id > 0 and not seen[id] then
            local a = actorByAnyId(store, id)
            if a then
                seen[id] = true
                count = count + 1
            end
        end
    end
    return count
end

-- 身上/队里真实炼金术士（occ 521/9521）人数，用于成就 t30053
function M.alchemistCount(store)
    local n = 0
    for _, a in pairs((store and store.actors) or {}) do
        if type(a) == "table" and type(a.props) == "table" then
            local occ = tonumber(a.props[P.CREATURE_PROP_OCCUP])
            if occ and ALCHEMIST_OCCS[occ] then n = n + 1 end
        end
    end
    return n
end

local function ensureUser(store)
    local ok, thing = pcall(require, "logic.thing")
    if ok and type(thing) == "table" and type(thing.ensureUser) == "function" then
        local okU, u = pcall(thing.ensureUser, store)
        if okU and type(u) == "table" then return u end
    end
    store.user = store.user or {}
    store.user.props = store.user.props or {}
    return store.user
end

-- 资源/货币当前值（type=5 资源：0=银币、4=水晶，其余 store.resources[id]）
local function resValue(store, id)
    if id == RES_SILVER_ID then return SC.getSilver(store) end
    if id == RES_CRYSTAL_ID then return SC.getCrystal(store) end
    local r = (store.resources or {})[id]
    if type(r) == "table" then return num(r.value, 0) end
    return num(r, 0)
end

local function addRes(store, id, delta)
    if delta == 0 then return end
    if id == RES_SILVER_ID then
        SC.setSilver(store, SC.getSilver(store) + delta)
        return
    end
    if id == RES_CRYSTAL_ID then
        SC.setCrystal(store, SC.getCrystal(store) + delta)
        return
    end
    store.resources = store.resources or {}
    local r = store.resources[id]
    if type(r) == "table" then
        r.value = num(r.value, 0) + delta
    else
        store.resources[id] = {
            value = num(r, 0) + delta,
            gen = 0, lastYear = 0, curYear = 0,
        }
    end
end

local function currentSilver(store) return SC.getSilver(store) end
local function currentCrystal(store) return SC.getCrystal(store) end

--------------------------------------------------------------------------------
-- 建筑等级 / 配方 / 概率 / 上限
--------------------------------------------------------------------------------
function M.buildingLevel(store)
    local c = (store and store.castle) or {}
    local b = (c.buildings or {})[BUILDING_ALCHEMY]
    if type(b) == "table" then return int(b.level, 0) end
    return int(b, 0)
end

local function levelUnlocks(levelCfg, recipeId)
    if type(levelCfg) ~= "table" or type(levelCfg.recipe) ~= "table" then return false end
    for _, v in ipairs(levelCfg.recipe) do
        if int(v, -1) == recipeId then return true end
    end
    return false
end

-- 返回 recipe, levelCfg, alchemyCfg, buildingLv 或 nil + 错误码/原因
function M.resolveRecipe(store, recipeId)
    local recipe = cfgGet("RecipeConfig", recipeId)
    if type(recipe) ~= "table" then
        return nil, M.ERR.UNKNOWN_RECIPE, "RecipeConfig 无此配方"
    end
    local info = alchemyBuildingCfg()
    if type(info) ~= "table" or type(info.levels) ~= "table" then
        return nil, M.ERR.CONFIG, "CastleConfig.alchemy 缺失"
    end
    local lv = M.buildingLevel(store)
    local levelCfg = info.levels[lv + 1]
    if type(levelCfg) ~= "table" then
        return nil, M.ERR.LOCKED, "炼金工坊未建造或等级超出配置 lv=" .. tostring(lv)
    end
    if not levelUnlocks(levelCfg, recipeId) then
        return nil, M.ERR.LOCKED, "配方未在当前建筑等级解锁 lv=" .. tostring(lv)
    end
    return recipe, levelCfg, info, lv
end

-- 单批成功率（与 AlchemyCostWnd.dec:97-131 / :200-203 同公式）
function M.successProb(store, recipe, levelCfg, info, itemNum, groupCount)
    local cfgBase = num(recipe.basePro, 0) / 1000000
    local levelBonus = num(levelCfg and levelCfg.basePro, 0) / 1000000
    local logBase = num(info and info.logBase, 600)
    if logBase <= 1 then logBase = 600 end
    local gc = groupCount or M.alchemyGroupCount(store)
    if gc < 0 then gc = 0 end
    local alchemistBonus = math.log(gc + 1) / math.log(logBase)
    local artifactRate = 0
    local datas = store and store.datas
    if type(datas) == "table" then
        artifactRate = num(datas[DATA_ALCHEMY_ADD_RATE], 0) / 1000000
    end
    local basePro = cfgBase * (1 + levelBonus + alchemistBonus + artifactRate)
    local extraPro = num(recipe.extraPro, 0) / 1000000
    local p = basePro * (1 + (num(itemNum, 1) - 1) * extraPro)
    if p < 0 then p = 0 end
    if p > 1 then p = 1 end
    return p, basePro, extraPro
end

-- 客户端 SelectNumBox 的 maxnum（canBatch==1 看 extraCost 材料上限，否则看 needMax）
function M.maxItemNum(store, recipe, levelCfg, info, groupCount)
    local canBatch = int(recipe.canBatch, 0)
    if canBatch == 1 then
        local rewards = lootRewards(int(recipe.extraCost, 0)) or {}
        local can
        for _, r in ipairs(rewards) do
            local ty = int(r.type, 0)
            local rn = num(r.num, 0)
            if ty == 5 and rn > 0 then
                local have = resValue(store, int(r.id, 0))
                local c = math.floor(have / rn)
                if can == nil or c < can then can = c end
            end
        end
        if can == nil then can = 1 end
        if can < 1 then can = 1 end
        return can
    end
    local _, basePro, extraPro = M.successProb(store, recipe, levelCfg, info, 1, groupCount)
    if basePro <= 0 or extraPro <= 0 then return 1 end
    local needMax = math.ceil((1 / basePro - 1) / extraPro) + 1
    if needMax ~= needMax or needMax < 1 then needMax = 1 end
    if needMax > 99999 then needMax = 99999 end
    return math.floor(needMax)
end

--------------------------------------------------------------------------------
-- 奖励/消耗配置校验与发放
--------------------------------------------------------------------------------
local function checkRewardsConfig(rewards, depth, seenBoxes)
    if type(rewards) ~= "table" then return false, "rewards 不是表" end
    depth = depth or 0
    if depth > 4 then return false, "可选箱嵌套过深" end
    for _, r in ipairs(rewards) do
        local ty = int(r.type, 0)
        local rn = num(r.num, 0)
        if rn <= 0 then return false, "奖励数量非法" end
        if ty == 2 or ty == 3 or ty == 4 or ty == 5 then
            -- ok
        elseif ty == 17 then
            local boxId = int(r.id, 0)
            local box = optionalBox(boxId)
            if type(box) ~= "table" or type(box.loot) ~= "table" or #box.loot == 0 then
                return false, "OptionalBoxConfig 缺少可选箱 " .. tostring(boxId)
            end
            seenBoxes = seenBoxes or {}
            if not seenBoxes[boxId] then
                seenBoxes[boxId] = true
                for _, gid in ipairs(box.loot) do
                    local sub = lootRewards(int(gid, 0))
                    if not sub then return false, "可选箱掉落组缺失 " .. tostring(gid) end
                    local okC, why = checkRewardsConfig(sub, depth + 1, seenBoxes)
                    if not okC then return false, why end
                end
            end
        else
            return false, "未支持的奖励类型 type=" .. tostring(ty)
        end
    end
    return true
end

local function buildCostList(recipe, itemNum, times)
    local list, map = {}, {}
    local function accumulate(rewards, mult)
        for _, r in ipairs(rewards) do
            local ty = int(r.type, 0)
            local rn = num(r.num, 0) * mult
            local id = int(r.id, 0)
            if rn > 0 then
                local key = tostring(ty) .. ":" .. tostring(id)
                local e = map[key]
                if e then
                    e.need = e.need + rn
                else
                    e = { type = ty, id = id, need = rn }
                    map[key] = e
                    list[#list + 1] = e
                end
            end
        end
    end
    local baseId = int(recipe.baseCost, 0)
    if baseId > 0 then
        local rewards = lootRewards(baseId)
        if not rewards then return nil, "baseCost 战利品组缺失 " .. tostring(baseId) end
        accumulate(rewards, times)
    end
    local extraId = int(recipe.extraCost, 0)
    if extraId > 0 then
        local rewards = lootRewards(extraId)
        if not rewards then return nil, "extraCost 战利品组缺失 " .. tostring(extraId) end
        accumulate(rewards, itemNum * times)
    end
    return list
end

local function costSupported(cost)
    local ty = cost.type
    if ty == 2 or ty == 3 then return true end
    if ty == 5 then return true end
    return false
end

local function haveFor(store, c)
    if c.type == 2 then return currentSilver(store) end
    if c.type == 3 then return currentCrystal(store) end
    if c.type == 5 then return resValue(store, c.id) end
    return nil
end

local function deductCost(store, c)
    if c.type == 2 then
        SC.setSilver(store, currentSilver(store) - c.need)
    elseif c.type == 3 then
        SC.setCrystal(store, currentCrystal(store) - c.need)
    elseif c.type == 5 then
        addRes(store, c.id, -c.need)
    end
end

-- 发放奖励（验证已在前置 checkRewardsConfig 做过）；goods 收集新装备实例 uid
local function grantRewards(store, rewards, mult, goods)
    for _, r in ipairs(rewards) do
        local ty = int(r.type, 0)
        local id = int(r.id, 0)
        local total = num(r.num, 0) * mult
        if total > 0 then
            if ty == 2 then
                SC.setSilver(store, currentSilver(store) + total)
            elseif ty == 3 then
                SC.setCrystal(store, currentCrystal(store) + total)
            elseif ty == 5 then
                addRes(store, id, total)
            elseif ty == 4 then
                for _ = 1, total do
                    local uid = SC.newThingUid(store)
                    store.things = store.things or {}
                    store.things[uid] = { uid = uid, goodsId = id, count = 1, kind = "goods" }
                    goods[#goods + 1] = uid
                end
            elseif ty == 17 then
                local box = optionalBox(id)
                local choices = (type(box) == "table" and type(box.loot) == "table") and box.loot or {}
                local n = #choices
                if n > 0 then
                    for _ = 1, total do
                        local pick = math.floor(M.nextRand(store) * n) + 1
                        if pick < 1 then pick = 1 elseif pick > n then pick = n end
                        local sub = lootRewards(int(choices[pick], 0))
                        if sub then grantRewards(store, sub, 1, goods) end
                    end
                end
            end
        end
    end
end

--------------------------------------------------------------------------------
-- 响应帧
--------------------------------------------------------------------------------
local function respondSC(ctx, results, id, numValue)
    local sc = pbwrap.new("CastlelMsg_pb", "CastleAlchemySC")
    for _, v in ipairs(results or {}) do
        sc.result:append(safeInt32(v))
    end
    sc.id = safeInt32(id)
    sc.num = safeInt32(numValue)
    ctx.respond(CMD_CASTLE, SUB_SC, sc)
    return sc
end

local function reject(ctx, id, numValue, times, code, reason)
    respondSC(ctx, { code }, id, numValue)
    print(string.format("[ALCHEMYDBG] 拒绝 配方=%s num=%s times=%s code=%s 原因=%s",
        tostring(id), tostring(numValue), tostring(times), tostring(code), tostring(reason)))
    return nil
end

local function emitResourceRefresh(ctx, store)
    local okP, part = pcall(require, "logic.part")
    if not (okP and type(part) == "table") then return nil end
    if type(part.resourceEntries) ~= "function" or type(part.buildResourcePartSC) ~= "function" then return nil end
    local okE, entries = pcall(part.resourceEntries, store)
    if not (okE and entries) then return nil end
    local okM, msg = pcall(part.buildResourcePartSC, entries)
    if not (okM and msg) then return nil end
    local sub = THING.eResourceRefreshSC or 1043
    ctx.respond(CMD_THING, sub, msg)
    return msg
end

local function emitGoodsFrames(ctx, store, uid)
    local t = store.things and store.things[uid]
    if type(t) ~= "table" then return end
    local sc = pbwrap.new("ThingMsg_pb", "CreateGoodsSC")
    sc.uid = uid
    sc.goodsId = int(t.goodsId, 0)
    sc.num = int(t.count, 1)
    local createSub = THING.eCreateGoods or THING.eCreateGoodsSC or 1019
    ctx.respond(CMD_THING, createSub, sc)
    local add = pbwrap.new("ThingMsg_pb", "PackageAddItemSC")
    pbwrap.fillRepeated(add, "items", { uid })
    local addSub = THING.ePackageAddItemSC or 1028
    ctx.respond(CMD_THING, addSub, add)
end

--------------------------------------------------------------------------------
-- 成就钩子（不直接改 achievement.lua；目标必须真实存在，pcall 自保）
--------------------------------------------------------------------------------
local function recordAchievements(store, successCount, ctx)
    local okA, ach = pcall(require, "logic.achievement")
    if not (okA and type(ach) == "table" and type(ach.recordEvent) == "function") then return end
    if successCount > 0 then
        pcall(ach.recordEvent, store, "t30052", successCount, ctx)
    end
    -- t30053 炼金术师人数：counter 为「历史最大值」语义，只补差额
    local want = M.alchemistCount(store)
    local cur = 0
    if type(store.achievement) == "table" and type(store.achievement.counters) == "table" then
        cur = int(store.achievement.counters.t30053, 0)
    end
    if want > cur then
        pcall(ach.recordEvent, store, "t30053", want - cur, ctx)
    end
end

--------------------------------------------------------------------------------
-- 主处理：CastleAlchemyCS(1062) → CastleAlchemySC(1063)
--------------------------------------------------------------------------------
function M.alchemyReq(ctx, req)
    local store = ctx and ctx.store
    if type(store) ~= "table" then return nil end

    local recipeId = num(req and req.id, 0)
    local itemNum = num(req and req.num, 0)
    local times = num(req and req.times, 0)

    -- 1) 配方存在 + 建筑等级解锁
    local recipe, levelCfg, info, errOrReason = M.resolveRecipe(store, recipeId)
    if not recipe then
        return reject(ctx, recipeId, itemNum, times, levelCfg or M.ERR.UNKNOWN_RECIPE, info)
    end

    -- 2) 参数合法性（整数；canBatch==1 批次数恒为 1；其余 1..10）
    local canBatch = int(recipe.canBatch, 0)
    local function badInt(v) return v ~= math.floor(v) or v ~= v or v == math.huge end
    if badInt(itemNum) or itemNum < 1 then
        return reject(ctx, recipeId, itemNum, times, M.ERR.BAD_PARAM, "num 必须为 >=1 整数")
    end
    if badInt(times) or times < 1 then
        return reject(ctx, recipeId, itemNum, times, M.ERR.BAD_PARAM, "times 必须为 >=1 整数")
    end
    if canBatch == 1 then
        if times ~= 1 then
            return reject(ctx, recipeId, itemNum, times, M.ERR.BAD_PARAM, "canBatch 配方批次数只能为 1")
        end
    elseif times > MAX_BATCH then
        return reject(ctx, recipeId, itemNum, times, M.ERR.BAD_PARAM, "times 超过上限 " .. tostring(MAX_BATCH))
    end

    -- 3) 炼金术师队伍人数
    local groupCount = M.alchemyGroupCount(store)
    local actorNum = int(recipe.actorNum, 0)
    if groupCount < actorNum then
        return reject(ctx, recipeId, itemNum, times, M.ERR.ACTORS,
            string.format("炼金队伍人数不足 需要=%d 实际=%d", actorNum, groupCount))
    end

    -- 4) 单批投入份数上限（与界面 SelectNumBox maxnum 一致）
    local maxNum = M.maxItemNum(store, recipe, levelCfg, info, groupCount)
    if itemNum > maxNum then
        return reject(ctx, recipeId, itemNum, times, M.ERR.BAD_PARAM,
            string.format("num 超过上限 max=%d", maxNum))
    end

    -- 5) 产出配置校验（output / failedOutput 及可选箱掉落）
    local outputId = int(recipe.output, 0)
    local failedId = int(recipe.failedOutput, 0)
    local outputRewards, failedRewards
    if outputId > 0 then
        outputRewards = lootRewards(outputId)
        if not outputRewards then
            return reject(ctx, recipeId, itemNum, times, M.ERR.CONFIG, "output 战利品组缺失 " .. tostring(outputId))
        end
        local okC, why = checkRewardsConfig(outputRewards)
        if not okC then return reject(ctx, recipeId, itemNum, times, M.ERR.UNSUPPORTED, "output " .. tostring(why)) end
    end
    if failedId > 0 then
        failedRewards = lootRewards(failedId)
        if not failedRewards then
            return reject(ctx, recipeId, itemNum, times, M.ERR.CONFIG, "failedOutput 战利品组缺失 " .. tostring(failedId))
        end
        local okC, why = checkRewardsConfig(failedRewards)
        if not okC then return reject(ctx, recipeId, itemNum, times, M.ERR.UNSUPPORTED, "failedOutput " .. tostring(why)) end
    end

    -- 6) 消耗表（baseCost×times + extraCost×num×times）与材料校验
    local costs, whyCost = buildCostList(recipe, itemNum, times)
    if not costs then
        return reject(ctx, recipeId, itemNum, times, M.ERR.CONFIG, whyCost)
    end
    for _, c in ipairs(costs) do
        if not costSupported(c) then
            return reject(ctx, recipeId, itemNum, times, M.ERR.UNSUPPORTED,
                "未支持的消耗类型 type=" .. tostring(c.type))
        end
    end
    for _, c in ipairs(costs) do
        local have = haveFor(store, c)
        if have == nil or have < c.need then
            return reject(ctx, recipeId, itemNum, times, M.ERR.MATERIALS,
                string.format("材料不足 type=%d id=%s 需要=%s 拥有=%s",
                    c.type, tostring(c.id), tostring(c.need), tostring(have)))
        end
    end

    -- 7) 校验全部通过：扣料（原子）
    local user = ensureUser(store)
    local uid = (store.user and store.user.uid) or 0
    local startSilver = currentSilver(store)
    local startCrystal = currentCrystal(store)
    for _, c in ipairs(costs) do deductCost(store, c) end

    -- 8) 逐批判定成功率（每批独立掷骰；持久化 rngState）
    local prob = M.successProb(store, recipe, levelCfg, info, itemNum, groupCount)
    local results, successCount = {}, 0
    for i = 1, times do
        local r = M.nextRand(store)
        local ok = (r < prob)
        results[i] = ok and M.RESULT_SUCCESS or M.RESULT_FAIL
        if ok then successCount = successCount + 1 end
    end

    -- 9) 发奖：成功批 output×num，失败批 failedOutput×num（如配置给出）
    local goods = {}
    for i = 1, times do
        if results[i] == M.RESULT_SUCCESS then
            if outputRewards then grantRewards(store, outputRewards, itemNum, goods) end
        else
            if failedRewards then grantRewards(store, failedRewards, itemNum, goods) end
        end
    end

    -- 统计持久化
    local st = M.ensure(store)
    st.total = st.total + times
    st.success = st.success + successCount

    -- 10) 成就钩子（真实目标 t30052 / t30053）
    recordAchievements(store, successCount, ctx)

    -- 11) 标脏 + 帧
    if ctx.store_dirty then pcall(ctx.store_dirty) end

    respondSC(ctx, results, recipeId, itemNum)

    local endSilver = currentSilver(store)
    local endCrystal = currentCrystal(store)
    if endSilver ~= startSilver then
        SC.brushProp(ctx, uid, P.USER_PROP_SILVER or 245, endSilver)
    end
    if endCrystal ~= startCrystal then
        SC.brushProp(ctx, uid, P.USER_PROP_CRYSTAL or 247, endCrystal)
    end
    emitResourceRefresh(ctx, store)
    for _, guid in ipairs(goods) do
        emitGoodsFrames(ctx, store, guid)
    end

    print(string.format("[ALCHEMYDBG] 炼金 配方=%s num=%s times=%s 成功率=%.4f 结果=%s 成功批=%d 铜钱=%s 资源变动=%d项",
        tostring(recipeId), tostring(itemNum), tostring(times), prob,
        table.concat(results, ","), successCount, tostring(endSilver), #goods))
    return nil
end

--------------------------------------------------------------------------------
-- 离线辅助：确保炼金队(组13)有 n 个成员（供 Lead 在登录/初始化时可选调用）
--   优先使用职业为炼金术士(521/9521)的角色，不足时按 uid 顺序取普通角色；
--   只写 store.actorGroups[13]，不改角色职业。不调用时不影响协议逻辑。
-- ------------------------------------------------------------------------------
function M.ensureAlchemistGroup(store, n)
    if type(store) ~= "table" then return nil end
    n = int(n, 1)
    if n < 1 then n = 1 end
    store.actorGroups = store.actorGroups or {}
    local g = store.actorGroups[GROUP_ALCHEMY]
    if type(g) ~= "table" then
        g = { name = M.DEFAULT_GROUP_NAME, actors = {} }
        store.actorGroups[GROUP_ALCHEMY] = g
    end
    g.actors = type(g.actors) == "table" and g.actors or {}
    local existing = {}
    for _, v in ipairs(g.actors) do
        local id = int(v, 0)
        if id > 0 then existing[id] = true end
    end
    local alch, others = {}, {}
    for uid, a in pairs(store.actors or {}) do
        if type(a) == "table" then
            local id = int((a.props or {})[P.ACTOR_PROP_ACTORID], 0)
            if id <= 0 then id = int(uid, 0) end
            local occ = int((a.props or {})[P.CREATURE_PROP_OCCUP], 0)
            if id > 0 then
                if ALCHEMIST_OCCS[occ] then alch[#alch + 1] = id else others[#others + 1] = id end
            end
        end
    end
    table.sort(alch)
    table.sort(others)
    local function fill(list)
        for _, id in ipairs(list) do
            if M.alchemyGroupCount(store) >= n then return end
            if not existing[id] then
                g.actors[#g.actors + 1] = id
                existing[id] = true
            end
        end
    end
    fill(alch)
    fill(others)
    return g
end

--------------------------------------------------------------------------------
-- 路由导出（Lead 把 "logic.alchemy" 加入 init.lua modules 即可自动合并）
--   请求类解析：CastlelMsg_pb.eCastleAlchemyCS → 去掉 e 得 CastleAlchemyCS，
--   与消息类同名，无需 CLASS_OVERRIDE；cmd 3009 已在 init.lua CMD_MODULE 登记。
--------------------------------------------------------------------------------
M.ROUTES = {
    { CMD_CASTLE, SUB_CS, M.alchemyReq,
      "城堡炼金 CastleAlchemyCS{id,num,times}(1062) -> CastleAlchemySC(1063)+ResourceRefreshSC/ThingBrushPropMsgSC/CreateGoodsSC" },
}

return M
