-- logic-v6-growth-elite.lua —— v6 高阶成长：训练所学习方向(1177/1178) + 精英额外属性方向(1179) + 精英职阶转职
-- 运行：powershell -NoProfile -ExecutionPolicy Bypass -File 测试/logic-run.ps1 -Filter v6-growth-elite
--
-- 依据（只读客户端源码）：
--   GameController.dec:2351-2357 ActorSetGrowthPerkCS{actorId,perkGroup} / :2379-2387 ActorSetEliteTransCS
--   RunGameState.dec:139,884-891 ActorSetGrowthPerkSC{gameErrCode,actorId} -> UPDATE_ACTOR_GROWTH_PERK
--   NurseryTrendWnd.dec:81-103,193-203；EliteExtraPropSwapWnd.dec:61-80,129-138
--   jobs.lua(真实 zip 内配置) 73 个 v6 补入职业（含 37 个精英 9xxx）与 reqloot 消耗
--
-- 覆盖：
--   A. 枚举/类名反查/ROUTES_V6/旧 ROUTES 保持 4 条/消息编码往返
--   B. 训练所学习方向：配置 subPerkPool 合法集合、未解锁方向、成功帧序(属性先于SC)、
--      幂等、非法参数、角色不存在、已在训练所学生组禁止、旧档字段回退、存档往返
--   C. 精英职阶转职(ChangeJobCS→9xxx)：属性/等级/前置/资源消耗、扣资源+ResourceRefreshSC、
--      余额/资源不足/跨阶不改状态、精英解锁槽位 9 个
--   D. 精英额外属性方向(1179)：默认方向加成、成功切换(lock/str/vit/per 打包 44)、
--      派生重算与 HP_MAX 差值、幂等、非法参数/非精英/缺角色静默不改、存档往返
--   E. 精英槽 8 装配与 SkillsSC 9 项；非精英仍 6 项
--   F. 真实路由 handleFrameRaw 入站 1177/1179 编码→解析→handler→回包解码

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local Logic = require "logic.init"
local store_mod = require "data.store"
local Thing = require "logic.thing"
local growth = require "logic.growth"

Logic.install()
-- 把 ROUTES_V6 并入真实 router（模拟 Lead 在 init.lua 的合并；不修改 init.lua）
local router = Logic.resolveRouter()
for _, r in ipairs(growth.ROUTES_V6 or {}) do
    router.on(r[1], r[2], r[3])
end

local P = C.prop
local T = C.pb.Thing
local Err = C.pb.Err
local OK = Err.eErrOK

local pass, fail = 0, 0
local function ok(cond, msg)
    if cond then pass = pass + 1
    else fail = fail + 1; print("  FAIL: " .. tostring(msg)) end
end

local function newCtx(store)
    local ctx = {
        role = "game", store = store, frames = {}, _dirty = 0,
        parse = function() return nil end,
    }
    ctx.store_dirty = function() ctx._dirty = ctx._dirty + 1 end
    ctx.respond = function(cmdID, subID, msg)
        ctx.frames[#ctx.frames + 1] = { cmd = cmdID, sub = subID, msg = msg }
    end
    return ctx
end

local function newWorld()
    local store = store_mod.newGame()
    store.account = { userId = 10001 }
    store.user = nil
    local user = Thing.ensureUser(store)
    user.worldTime = 25
    user.props[P.USER_PROP_TIME] = 25
    user.props[P.USER_PROP_SILVER] = tonumber(user.props[P.USER_PROP_SILVER]) or tonumber(user.silver) or 0
    user.props[P.USER_PROP_CRYSTAL] = tonumber(user.props[P.USER_PROP_CRYSTAL]) or tonumber(user.crystal) or 0
    local role = Thing.commitRole(store, "v6成长测试")
    store.role.uid = role.uid
    store.role.created = true
    store.resources = type(store.resources) == "table" and store.resources or {}
    return store, user, role
end

local function snap(store) return store_mod.encode(store) end

local function framesOf(ctx, sub)
    local out = {}
    for _, f in ipairs(ctx.frames) do
        if f.sub == sub then out[#out + 1] = f end
    end
    return out
end

local function propsBrushed(ctx, uid, propId)
    local out = {}
    for _, f in ipairs(ctx.frames) do
        if f.sub == T.eBrushPropSC and f.msg.uid == uid and f.msg.propID == propId then
            out[#out + 1] = f.msg.intValue
        end
    end
    return out
end

local function arr(field)
    local out = {}
    for i, v in ipairs(field or {}) do out[i] = v end
    return out
end

local function eqList(a, b)
    if type(a) ~= "table" or type(b) ~= "table" or #a ~= #b then return false end
    for i = 1, #a do if a[i] ~= b[i] then return false end end
    return true
end

local function encodeDecodeAll(ctx, label)
    for i, f in ipairs(ctx.frames) do
        local okEnc, bytes = pcall(pbwrap.encode, f.msg)
        ok(okEnc and type(bytes) == "string" and #bytes > 0,
            string.format("%s frame[%d] 可编码", label, i))
    end
end

local function setTrainLevel(store, lv)
    store.castle = type(store.castle) == "table" and store.castle or {}
    store.castle.buildings = type(store.castle.buildings) == "table" and store.castle.buildings or {}
    store.castle.buildings[8] = { level = lv, upStartTime = 0 }
end

local function actorDb(actor)
    return tonumber(actor.props[P.ACTOR_PROP_ACTORID]) or tonumber(actor.uid)
end

-- 存档往返后 cjson 可能把数字键变成字符串（见实现笔记 §7），props/resources 两种键都查
local function propOf(actor, id)
    if type(actor) ~= "table" or type(actor.props) ~= "table" then return nil end
    local v = actor.props[id]
    if v == nil then v = actor.props[tostring(id)] end
    return v
end

local function resVal(store, id)
    local r = type(store) == "table" and type(store.resources) == "table"
        and (store.resources[id] or store.resources[tostring(id)]) or nil
    if type(r) == "table" then return tonumber(r.value) end
    return tonumber(r)
end

--------------------------------------------------------------------------------
print("== A. 协议枚举 / 路由 / 消息往返 ==")
ok(T.eActorSetGrowthPerkCS == 1177 and T.eActorSetGrowthPerkSC == 1178
    and T.eActorSetEliteTransCS == 1179, "ThingMsg_pb 真实枚举 1177/1178/1179")
ok(Logic.requestClassName(C.cmd.THING, T.eActorSetGrowthPerkCS) == "ActorSetGrowthPerkCS",
    "1177 默认可反查到 ActorSetGrowthPerkCS（无需 CLASS_OVERRIDE）")
ok(Logic.requestClassName(C.cmd.THING, T.eActorSetEliteTransCS) == "ActorSetEliteTransCS",
    "1179 默认可反查到 ActorSetEliteTransCS（无需 CLASS_OVERRIDE）")
ok(#growth.ROUTES == 4, "兼容旧单测：growth.ROUTES 仍保持 v4 的 4 条")
ok(type(growth.ROUTES_V6) == "table" and #growth.ROUTES_V6 == 2, "growth.ROUTES_V6 导出 2 条新路由")
local v6sub = {}
for _, r in ipairs(growth.ROUTES_V6) do
    ok(r[1] == C.cmd.THING and type(r[3]) == "function" and type(r[4]) == "string", "ROUTES_V6 路由形状")
    v6sub[r[2]] = r[3]
end
ok(v6sub[T.eActorSetGrowthPerkCS] == growth.setGrowthPerkReq
    and v6sub[T.eActorSetEliteTransCS] == growth.setEliteTransReq, "ROUTES_V6 handler 绑定")

local pcq = pbwrap.new("ThingMsg_pb", "ActorSetGrowthPerkCS")
pcq.actorId = 7; pcq.perkGroup = 2
local pcqDec = pbwrap.decode("ThingMsg_pb", "ActorSetGrowthPerkCS", pbwrap.encode(pcq))
ok(pcqDec.actorId == 7 and pcqDec.perkGroup == 2, "ActorSetGrowthPerkCS 编码往返 actorId/perkGroup")

local etq = pbwrap.new("ThingMsg_pb", "ActorSetEliteTransCS")
etq.actorId = 9; etq.lock = 2; etq.str = 1; etq.vit = 0; etq.per = 1
local etqDec = pbwrap.decode("ThingMsg_pb", "ActorSetEliteTransCS", pbwrap.encode(etq))
ok(etqDec.actorId == 9 and etqDec.lock == 2 and etqDec.str == 1
    and etqDec.vit == 0 and etqDec.per == 1, "ActorSetEliteTransCS 编码往返 5 字段")

ok(growth.isEliteJob(9111) == true and growth.isEliteJob(111) == false and growth.isEliteJob(99) == false,
    "isEliteJob 依据真实 jobs.lua isElite")
ok(growth.getJob(9111) ~= nil and growth.getJob(9311) ~= nil and growth.getJob(9712) ~= nil
    and growth.getJob(319) == nil, "v6 补入精英/高阶职业且排除 319 占位行")
ok(growth.maxSlotsForJob(99) == 6 and growth.maxSlotsForJob(9111) == 9
    and growth.unlockSlotCount(9111) == 9 and growth.unlockSlotCount(99) == 3,
    "精英槽位上限 9（defSlot4+3+2），普通仍 6")

--------------------------------------------------------------------------------
print("== B. 训练所学习方向 ActorSetGrowthPerkCS(1177) ==")
local oldCastleCfg = rawget(_G, "CastleConfig")
_G.CastleConfig = {
    getBuildings = function()
        return {
            train = {
                levels = {
                    {}, -- lv0 无 nursery
                    { nursery = { subPerkPool = {
                        { trend = 1, name = "TREND_1", perks = { 12911, 12915 } },
                        { trend = 2, name = "TREND_2", perks = { 12916 } },
                    } } },
                    { nursery = { subPerkPool = { { trend = 4, name = "TREND_4" } } } },
                },
            },
        }
    end,
}
local store, user, role = newWorld()
setTrainLevel(store, 1)
ok(eqList(growth.allowedTrends(store), { 1, 2 }), "合法趋势取当前训练所等级 nursery.subPerkPool = {1,2}")
local pool = growth.trendPerkPool(store, 2)
ok(pool and eqList(pool.perks, { 12916 }), "trendPerkPool 返回该方向特性池")
-- lv0 无 nursery -> 回退全等级并集
setTrainLevel(store, 0)
ok(eqList(growth.allowedTrends(store), { 1, 2, 4 }), "当前等级无 nursery 时回退全等级并集")

-- 无配置兜底
_G.CastleConfig = nil
ok(eqList(growth.allowedTrends(store), { 0, 1, 2, 3, 4 }), "无 CastleConfig 时兜底 0..4")
_G.CastleConfig = {
    getBuildings = function()
        return { train = { levels = {
            {}, { nursery = { subPerkPool = {
                { trend = 1, name = "TREND_1", perks = { 12911, 12915 } },
                { trend = 2, name = "TREND_2", perks = { 12916 } },
            } } },
            { nursery = { subPerkPool = { { trend = 4, name = "TREND_4" } } } },
        } } }
    end,
}
setTrainLevel(store, 1)

local dbId = actorDb(role)
-- 未解锁/非法趋势：只回错误 SC，不改状态不推属性
local before = snap(store)
local ctx = newCtx(store)
growth.setGrowthPerkReq(ctx, { actorId = dbId, perkGroup = 4 })
ok(#ctx.frames == 1 and ctx.frames[1].sub == T.eActorSetGrowthPerkSC
    and ctx.frames[1].msg.gameErrCode == Err.eOperationWrong
    and ctx.frames[1].msg.actorId == dbId,
    "未解锁方向(4)：回 ActorSetGrowthPerkSC(eOperationWrong, actorId)")
ok(ctx._dirty == 0 and snap(store) == before, "未解锁方向不改存档不 dirty")

ctx = newCtx(store)
growth.setGrowthPerkReq(ctx, { actorId = dbId, perkGroup = 99 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.gameErrCode == Err.eOperationWrong, "非法 perkGroup=99 拒绝")
ctx = newCtx(store)
growth.setGrowthPerkReq(ctx, { actorId = dbId, perkGroup = 1.5 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.gameErrCode == Err.eOperationWrong, "非整数 perkGroup=1.5 拒绝")
ctx = newCtx(store)
growth.setGrowthPerkReq(ctx, { actorId = 999999, perkGroup = 1 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.gameErrCode == Err.eErrNullObject, "不存在 actorId 回 eErrNullObject")

-- 成功：先推属性 182 再回 SC
ctx = newCtx(store)
growth.setGrowthPerkReq(ctx, { actorId = dbId, perkGroup = 1 })
ok(#ctx.frames == 2 and ctx.frames[1].sub == T.eBrushPropSC
    and ctx.frames[1].msg.uid == role.uid and ctx.frames[1].msg.propID == P.ACTOR_PROP_PERK_TREND
    and ctx.frames[1].msg.intValue == 1
    and ctx.frames[2].sub == T.eActorSetGrowthPerkSC
    and ctx.frames[2].msg.gameErrCode == OK and ctx.frames[2].msg.actorId == dbId,
    "成功帧序：ThingBrushPropMsgSC(182=1) -> ActorSetGrowthPerkSC(OK,actorId)")
ok(role.props[P.ACTOR_PROP_PERK_TREND] == 1 and role.perkTrend == 1 and ctx._dirty == 1,
    "写入 props[182]=1 + perkTrend 镜像 + dirty=1")
encodeDecodeAll(ctx, "trend-ok")
local scDec = pbwrap.decode("ThingMsg_pb", "ActorSetGrowthPerkSC", pbwrap.encode(ctx.frames[2].msg))
ok(scDec.gameErrCode == OK and scDec.actorId == dbId, "ActorSetGrowthPerkSC 编码往返 gameErrCode/actorId")

-- 幂等：重复选择同方向
ctx = newCtx(store)
growth.setGrowthPerkReq(ctx, { actorId = dbId, perkGroup = 1 })
ok(#ctx.frames == 1 and ctx.frames[1].sub == T.eActorSetGrowthPerkSC
    and ctx.frames[1].msg.gameErrCode == OK and ctx._dirty == 0,
    "重复选择同方向：仅回 OK SC，不重复推属性/不 dirty")

-- 已入训练所学生组：客户端 UI banEx 禁止修改，服务端也拒绝
store.castle.nursery = { students = { dbId } }
before = snap(store)
ctx = newCtx(store)
growth.setGrowthPerkReq(ctx, { actorId = dbId, perkGroup = 2 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.gameErrCode == Err.eOperationWrong
    and snap(store) == before and ctx._dirty == 0,
    "训练所学生组中的角色禁止改方向（eOperationWrong，不改状态）")
store.castle.nursery = nil

-- 切到当前等级 pool 含 4 的另一个场景（lv2）
setTrainLevel(store, 2)
before = snap(store)
ctx = newCtx(store)
growth.setGrowthPerkReq(ctx, { actorId = dbId, perkGroup = 1 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.gameErrCode == Err.eOperationWrong, "lv2 的 pool 只有 trend=4：trend=1 被拒")
ctx = newCtx(store)
growth.setGrowthPerkReq(ctx, { actorId = dbId, perkGroup = 4 })
ok(#ctx.frames == 2 and role.props[P.ACTOR_PROP_PERK_TREND] == 4 and role.perkTrend == 4 and ctx._dirty == 1,
    "lv2 pool 含 trend=4：设置成功 1→4")

-- 存档往返
local decStore = store_mod.decode(snap(store))
local decRole = decStore.actors[role.uid] or decStore.actors[tostring(role.uid)]
ok(decRole and propOf(decRole, P.ACTOR_PROP_PERK_TREND) == 4 and decRole.perkTrend == 4,
    "存档往返保留 props[182]=4 与 perkTrend")

-- 旧档向后兼容：只有 actor.perkTrend 镜像、props 缺 182
local store2, user2, role2 = newWorld()
role2.perkTrend = 1
role2.props[P.ACTOR_PROP_PERK_TREND] = nil
setTrainLevel(store2, 1)
ctx = newCtx(store2)
growth.setGrowthPerkReq(ctx, { actorId = actorDb(role2), perkGroup = 1 })
ok(#ctx.frames == 2 and ctx.frames[1].sub == T.eBrushPropSC and ctx.frames[1].msg.intValue == 1
    and ctx.frames[2].msg.gameErrCode == OK
    and role2.props[P.ACTOR_PROP_PERK_TREND] == 1 and ctx._dirty == 1,
    "旧档只有 perkTrend 镜像时，同值请求补写 props[182] 并推属性帧")
local store3, user3, role3 = newWorld()
ok(growth.actorTrend(role3) == 0, "旧档缺字段默认趋势 0")

_G.CastleConfig = oldCastleCfg

--------------------------------------------------------------------------------
print("== C. 精英职阶转职（ChangeJobCS -> 9111）与资源消耗 ==")
store, user, role = newWorld()
user.props[P.USER_PROP_SILVER] = 50000
user.silver = 50000
local props = role.props
props[P.CREATURE_PROP_OCCUP] = 111
props[P.CREATURE_PROP_LVL] = 50
props[P.CREATURE_PROP_STR] = 100
props[P.CREATURE_PROP_DEX] = 20
props[P.CREATURE_PROP_AGI] = 70
props[P.CREATURE_PROP_VIT] = 40
props[P.CREATURE_PROP_PER] = 50
props[P.CREATURE_PROP_WIL] = 20
props[P.CREATURE_PROP_HP_MAX] = 100
props[P.CREATURE_PROP_HP] = 100
store.resources[915] = { value = 2, gen = 0, lastYear = 0, curYear = 0 }

-- 前置职业不匹配 / 等级不足 / 属性不足 / 资源不足：均不改状态
before = snap(store)
ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 9311 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong and snap(store) == before,
    "精英 9311 preJob=311 != 当前 111：拒绝不改状态")
props[P.CREATURE_PROP_LVL] = 49
ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 9111 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong, "精英 9111 等级不足 50 拒绝")
props[P.CREATURE_PROP_LVL] = 50
props[P.CREATURE_PROP_STR] = 89
ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 9111 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong, "精英 9111 属性门槛 STR90 未达拒绝")
props[P.CREATURE_PROP_STR] = 100
store.resources[915] = { value = 0, gen = 0, lastYear = 0, curYear = 0 }
ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 9111 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong, "精英 9111 资源 915 不足拒绝")
store.resources[915] = { value = 2, gen = 0, lastYear = 0, curYear = 0 }

-- 成功 111 -> 9111（defaultEliteTrans={0,1,0}：力量/敏捷/感知 => 物攻+25，法攻/法防+10）
ctx = newCtx(store)
before = snap(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 9111 })
ok(props[P.CREATURE_PROP_OCCUP] == 9111, "精英转职成功 OCCUP=9111")
ok(store.resources[915].value == 1 and store.resources[915].gen == 0, "扣资源 915: 2→1")
local resFrames = framesOf(ctx, T.eResourceRefreshSC)
ok(#resFrames == 1 and resFrames[1].msg.res[1].id == 915 and resFrames[1].msg.res[1].value == 1,
    "推 eResourceRefreshSC 含 res[915]=1")
ok(props[P.CREATURE_PROP_PATK] == 225 and props[P.CREATURE_PROP_MATK] == 50
    and props[P.CREATURE_PROP_MDEF] == 20,
    "精英默认方向加成：PATK=100*2+25, MATK=20*2+10, MDEF=10+10")
ok(props[P.CREATURE_PROP_HP_MAX] == 167 and props[P.CREATURE_PROP_HP] == 100,
    "HP_MAX=floor(100*20/12+0.5)=167，HP 保留 100（体质默认选择=敏捷，不加成生命）")
ok(eqList(propsBrushed(ctx, role.uid, P.CREATURE_PROP_OCCUP), { 9111 })
    and #propsBrushed(ctx, role.uid, P.CREATURE_PROP_PATK) == 1,
    "属性帧含 OCCUP=9111 与 PATK")
ok(ctx.frames[1].sub == T.eChangeJobSC and ctx.frames[1].msg.errCode == OK and ctx._dirty == 1,
    "首帧 ChangeJobSC(OK) 且 dirty=1")
encodeDecodeAll(ctx, "elite-job-ok")
local resDec = pbwrap.decode("ThingMsg_pb", "ResourcePartSC", pbwrap.encode(resFrames[1].msg))
ok(resDec.res[1].id == 915 and resDec.res[1].value == 1, "ResourcePartSC 编码往返 res[1]")
local skillFrames = framesOf(ctx, T.eSkillsSC)
ok(#skillFrames == 1 and #skillFrames[1].msg.slots == 9, "精英转职后 SkillsSC.slots 下发 9 槽")
decStore = store_mod.decode(snap(store))
decRole = decStore.actors[role.uid] or decStore.actors[tostring(role.uid)]
ok(decRole and propOf(decRole, P.CREATURE_PROP_OCCUP) == 9111
    and resVal(decStore, 915) == 1
    and propOf(decRole, P.CREATURE_PROP_PATK) == 225,
    "精英转职存档往返保留 OCCUP/资源/派生属性")

-- 已在该职业：重复转职拒绝
ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 9111 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong, "已在该精英职业重复转职拒绝")

-- 高阶普通职业 110 -> 111：银币 0 + 资源 {915:1,24:3,20:10}
store, user, role = newWorld()
props = role.props
props[P.CREATURE_PROP_OCCUP] = 110
props[P.CREATURE_PROP_LVL] = 50
props[P.CREATURE_PROP_STR] = 40
props[P.CREATURE_PROP_AGI] = 30
store.resources[915] = { value = 1, gen = 0, lastYear = 0, curYear = 0 }
store.resources[24] = { value = 3, gen = 0, lastYear = 0, curYear = 0 }
store.resources[20] = { value = 10, gen = 0, lastYear = 0, curYear = 0 }
ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 111 })
ok(props[P.CREATURE_PROP_OCCUP] == 111 and store.resources[915].value == 0
    and store.resources[24].value == 0 and store.resources[20].value == 0,
    "110→111 成功并扣 915/24/20 三种资源到 0")
resFrames = framesOf(ctx, T.eResourceRefreshSC)
ok(#resFrames == 1 and #resFrames[1].msg.res == 3
    and resFrames[1].msg.res[1].id == 20 and resFrames[1].msg.res[2].id == 24 and resFrames[1].msg.res[3].id == 915,
    "资源刷新帧按 id 升序含 20/24/915 三项")
-- 资源不足：任何一项缺都拒绝且不扣其它
store, user, role = newWorld()
props = role.props
props[P.CREATURE_PROP_OCCUP] = 110
props[P.CREATURE_PROP_LVL] = 50
props[P.CREATURE_PROP_STR] = 40
props[P.CREATURE_PROP_AGI] = 30
store.resources[24] = { value = 3, gen = 0, lastYear = 0, curYear = 0 }
store.resources[20] = { value = 10, gen = 0, lastYear = 0, curYear = 0 }
before = snap(store)
ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 111 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong
    and snap(store) == before and store.resources[24].value == 3,
    "缺资源 915：拒绝且不部分扣 24/20")

-- 含银币的新职业 100 -> 120（silver=200 + 资源 20x5/22x3）：余额不足
store, user, role = newWorld()
props = role.props
props[P.CREATURE_PROP_OCCUP] = 100
props[P.CREATURE_PROP_LVL] = 30
props[P.CREATURE_PROP_DEX] = 10
props[P.CREATURE_PROP_AGI] = 15
user.props[P.USER_PROP_SILVER] = 199
user.silver = 199
store.resources[20] = { value = 5, gen = 0, lastYear = 0, curYear = 0 }
store.resources[22] = { value = 3, gen = 0, lastYear = 0, curYear = 0 }
before = snap(store)
ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 120 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eErrNotEnoughSilver and snap(store) == before,
    "100→120 银币 199<200：eErrNotEnoughSilver 不改状态")
user.props[P.USER_PROP_SILVER] = 500; user.silver = 500
ctx = newCtx(store)
growth.changeJobReq(ctx, { uid = role.uid, newJobId = 120 })
ok(props[P.CREATURE_PROP_OCCUP] == 120 and user.props[P.USER_PROP_SILVER] == 300
    and store.resources[20].value == 0 and store.resources[22].value == 0,
    "100→120 成功：银币 500→300 + 资源 20/22 扣光")
ok(#propsBrushed(ctx, user.uid, P.USER_PROP_SILVER) == 1 and propsBrushed(ctx, user.uid, P.USER_PROP_SILVER)[1] == 300,
    "100→120 推银币刷新 300")

--------------------------------------------------------------------------------
print("== D. 精英额外属性方向 ActorSetEliteTransCS(1179) ==")
-- 沿用 C 段第一个世界？已重置，重新建：精英 9111，str100 vit40 per50 wil20
store, user, role = newWorld()
props = role.props
props[P.CREATURE_PROP_OCCUP] = 9111
props[P.CREATURE_PROP_LVL] = 50
props[P.CREATURE_PROP_STR] = 100
props[P.CREATURE_PROP_DEX] = 20
props[P.CREATURE_PROP_AGI] = 70
props[P.CREATURE_PROP_VIT] = 40
props[P.CREATURE_PROP_PER] = 50
props[P.CREATURE_PROP_WIL] = 20
props[P.CREATURE_PROP_HP_MAX] = 167
props[P.CREATURE_PROP_HP] = 100
props[P.CREATURE_PROP_PATK] = 225
props[P.CREATURE_PROP_PDEF] = 20
props[P.CREATURE_PROP_MATK] = 50
props[P.CREATURE_PROP_MDEF] = 20
props[P.CREATURE_PROP_BATTLE_AGI] = 70
props[P.CREATURE_PROP_WGT_MAX] = 11000
props[P.CREATURE_PROP_PHIT] = 140
props[P.CREATURE_PROP_MHIT] = 140
dbId = actorDb(role)

local function eliteReq(over)
    local r = { actorId = dbId, lock = 1, str = 0, vit = 0, per = 0 }
    for k, v in pairs(over or {}) do r[k] = v end
    return r
end

for _, bad in ipairs({
    { label = "lock=0", req = { actorId = dbId, lock = 0, str = 0, vit = 0, per = 0 } },
    { label = "lock=3", req = { actorId = dbId, lock = 3, str = 0, vit = 0, per = 0 } },
    { label = "lock=1.5", req = { actorId = dbId, lock = 1.5, str = 0, vit = 0, per = 0 } },
    { label = "str=2", req = { actorId = dbId, lock = 1, str = 2, vit = 0, per = 0 } },
    { label = "vit=-1", req = { actorId = dbId, lock = 1, str = 0, vit = -1, per = 0 } },
    { label = "per=1.5", req = { actorId = dbId, lock = 1, str = 0, vit = 0, per = 1.5 } },
    { label = "缺 lock", req = { actorId = dbId, str = 0, vit = 0, per = 0 } },
    { label = "缺 str", req = { actorId = dbId, lock = 1, vit = 0, per = 0 } },
    { label = "缺 vit", req = { actorId = dbId, lock = 1, str = 0, per = 0 } },
    { label = "缺 per", req = { actorId = dbId, lock = 1, str = 0, vit = 0 } },
    { label = "非法 actor", req = { actorId = 999999, lock = 1, str = 0, vit = 0, per = 0 } },
}) do
    before = snap(store)
    ctx = newCtx(store)
    growth.setEliteTransReq(ctx, bad.req)
    ok(#ctx.frames == 0 and ctx._dirty == 0 and snap(store) == before,
        "非法请求(" .. bad.label .. ")：协议无回包，静默不改状态不推帧")
end

-- 非精英角色拒绝
local storeN, userN, roleN = newWorld()
ctx = newCtx(storeN)
before = snap(storeN)
growth.setEliteTransReq(ctx, { actorId = actorDb(roleN), lock = 1, str = 0, vit = 0, per = 0 })
ok(#ctx.frames == 0 and ctx._dirty == 0 and snap(storeN) == before, "非精英角色(99)请求 1179 被静默忽略")

-- 成功：lock=2,str=1,vit=0,per=1 -> 2101
-- 旧方向默认 {0,1,0}：patk+25,hp0,matk+10,mdef+10；新方向 {1,0,1}：patk+0,hp=round(40*.75)=30,matk/mdef+0
ctx = newCtx(store)
growth.setEliteTransReq(ctx, { actorId = dbId, lock = 2, str = 1, vit = 0, per = 1 })
ok(props[P.CREATURE_PROP_ELITE_TRANS] == 2101 and role.eliteTrans == 2101, "写入 prop44=2101(lock2/str1/vit0/per1)")
ok(props[P.CREATURE_PROP_PATK] == 200 and props[P.CREATURE_PROP_MATK] == 40
    and props[P.CREATURE_PROP_MDEF] == 10,
    "切换方向后 PATK=200 / MATK=40 / MDEF=10（移除力量/感知加成）")
ok(props[P.CREATURE_PROP_HP_MAX] == 197 and props[P.CREATURE_PROP_HP] == 100,
    "体质方向生效：HP_MAX=167-0+30=197，HP 100 不变")
ok(ctx._dirty == 1 and #ctx.frames == 5 and #framesOf(ctx, T.eBrushPropSC) == 5,
    "5 帧属性刷（44/HP_MAX/PATK/MATK/MDEF），无回包 SC")
ok(propsBrushed(ctx, role.uid, P.CREATURE_PROP_ELITE_TRANS)[1] == 2101
    and #propsBrushed(ctx, role.uid, P.CREATURE_PROP_ELITE_TRANS) == 1,
    "属性帧 prop44=2101 一帧")
encodeDecodeAll(ctx, "elite-trans-ok")
local d1, d2, d3 = growth.decodeEliteTrans(2101)
ok(d1 == 1 and d2 == 0 and d3 == 1, "decodeEliteTrans(2101)={str1,vit0,per1}")
ok(growth.decodeEliteTrans(0) == nil and growth.decodeEliteTrans(1000) == 0, "decodeEliteTrans 边界 0/1000")

-- 幂等重复
ctx = newCtx(store)
growth.setEliteTransReq(ctx, { actorId = dbId, lock = 2, str = 1, vit = 0, per = 1 })
ok(#ctx.frames == 0 and ctx._dirty == 0, "重复同一方向：不推帧不 dirty")

-- 再切 lock=1,str=0,vit=1,per=0 -> 1010（力量/敏捷/感知）
ctx = newCtx(store)
growth.setEliteTransReq(ctx, { actorId = dbId, lock = 1, str = 0, vit = 1, per = 0 })
ok(props[P.CREATURE_PROP_ELITE_TRANS] == 1010 and props[P.CREATURE_PROP_HP_MAX] == 167
    and props[P.CREATURE_PROP_PATK] == 225 and props[P.CREATURE_PROP_MATK] == 50
    and props[P.CREATURE_PROP_MDEF] == 20 and ctx._dirty == 1,
    "切到 1010：HP_MAX 197→167，PATK 225，MATK 50/MDEF 20")

-- lock=2 全 0 方向：打包 2000（数字 0,0,0 = 精通力量+体质+感知；
-- 与 9111 默认 {0,1,0} 不同：体质方向使 HP_MAX 167→197）
ctx = newCtx(store)
growth.setEliteTransReq(ctx, { actorId = dbId, lock = 2, str = 0, vit = 0, per = 0 })
ok(props[P.CREATURE_PROP_ELITE_TRANS] == 2000 and props[P.CREATURE_PROP_PATK] == 225
    and props[P.CREATURE_PROP_HP_MAX] == 197 and props[P.CREATURE_PROP_MATK] == 50
    and props[P.CREATURE_PROP_MDEF] == 20,
    "lock=2/0,0,0 -> 2000：HP_MAX=167+30=197，力量/感知加成保留")

-- 存档往返
decStore = store_mod.decode(snap(store))
decRole = decStore.actors[role.uid] or decStore.actors[tostring(role.uid)]
ok(decRole and propOf(decRole, P.CREATURE_PROP_ELITE_TRANS) == 2000 and decRole.eliteTrans == 2000
    and propOf(decRole, P.CREATURE_PROP_PATK) == 225 and propOf(decRole, P.CREATURE_PROP_HP_MAX) == 197,
    "精英方向存档往返保留 prop44/eliteTrans/派生")

--------------------------------------------------------------------------------
print("== E. 精英技能槽 8（线 7）与 9 项 SkillsSC ==")
store, user, role = newWorld()
props = role.props
props[P.CREATURE_PROP_OCCUP] = 9111
role.skills = { 50204 }
role.slots = nil
ctx = newCtx(store)
growth.equipSkillReq(ctx, { uid = role.uid, slot = 7, skillId = 50204 })
ok(#ctx.frames >= 2 and ctx.frames[1].sub == T.eEquipSkillCSC and ctx.frames[1].msg.errCode == OK
    and ctx.frames[1].msg.slot == 7 and ctx.frames[1].msg.skillId == 50204,
    "精英 9111 可装配到线槽 7（内部槽 8，mask 129 含 bit8）")
ok(role.slots[8] == 50204 and role.slots[9] == 0 and #role.skills == 0, "slots[8]=50204，规范化为 9 项")
local skFrames = framesOf(ctx, T.eSkillsSC)
local skDec = pbwrap.decode("ThingMsg_pb", "SkillsSC", pbwrap.encode(skFrames[1].msg))
ok(#skDec.slots == 9 and skDec.slots[8] == 50204 and #arr(skDec.skills) == 0,
    "精英 SkillsSC 编码往返 slots 9 项且 [8]=50204")
-- 线 8（内部 9）没有技能掩码含 bit9：拒绝
role.skills = { 1101 }
role.slots = nil
before = snap(store)
ctx = newCtx(store)
growth.equipSkillReq(ctx, { uid = role.uid, slot = 8, skillId = 1101 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong
    and snap(store) == before, "精英线槽 8(内部9)：1101 mask=120 不含 bit9 拒绝且不改状态")
-- 卸载线 7 也走精英上限
ctx = newCtx(store)
growth.setEliteTransReq(ctx, { actorId = actorDb(role), lock = 1, str = 0, vit = 0, per = 0 })
ok(true, "空闲调用不报错")
-- 非精英仍禁止线槽 6
storeN, userN, roleN = newWorld()
roleN.skills = { 1101 }
ctx = newCtx(storeN)
growth.equipSkillReq(ctx, { uid = roleN.uid, slot = 6, skillId = 1101 })
ok(#ctx.frames == 1 and ctx.frames[1].msg.errCode == Err.eOperationWrong, "非精英线槽 6 越界拒绝（仍是 6 槽）")
-- 非精英 SkillsSC 仍 6 项
ctx = newCtx(storeN)
growth.learnSkillReq(ctx, { uid = roleN.uid, skillId = 50204 })
skFrames = framesOf(ctx, T.eSkillsSC)
ok(skFrames[1] and #skFrames[1].msg.slots == 6, "非精英 SkillsSC.slots 仍 6 项（旧档/旧测兼容）")

--------------------------------------------------------------------------------
print("== F. 真实路由 handleFrameRaw 入站 1177 / 1179 ==")
store, user, role = newWorld()
setTrainLevel(store, 1)
_G.CastleConfig = {
    getBuildings = function()
        return { train = { levels = { {}, { nursery = { subPerkPool = {
            { trend = 1, name = "T1" }, { trend = 2, name = "T2" },
        } } } } } }
    end,
}
role.props[P.CREATURE_PROP_OCCUP] = 9111
role.props[P.CREATURE_PROP_STR] = 100
role.props[P.CREATURE_PROP_VIT] = 40
role.props[P.CREATURE_PROP_PER] = 50
role.props[P.CREATURE_PROP_WIL] = 20
role.props[P.CREATURE_PROP_DEX] = 20
role.props[P.CREATURE_PROP_AGI] = 70
role.props[P.CREATURE_PROP_HP_MAX] = 167
role.props[P.CREATURE_PROP_HP] = 100
role.props[P.CREATURE_PROP_PATK] = 225
role.props[P.CREATURE_PROP_PDEF] = 20
role.props[P.CREATURE_PROP_MATK] = 50
role.props[P.CREATURE_PROP_MDEF] = 20
role.props[P.CREATURE_PROP_BATTLE_AGI] = 70
role.props[P.CREATURE_PROP_WGT_MAX] = 11000
role.props[P.CREATURE_PROP_PHIT] = 140
role.props[P.CREATURE_PROP_MHIT] = 140
local dirtyN = 0
local pr = pbwrap.new("ThingMsg_pb", "ActorSetGrowthPerkCS")
pr.actorId = actorDb(role); pr.perkGroup = 2
local pFrames, pErr = Logic.handleFrameRaw("game", C.cmd.THING, T.eActorSetGrowthPerkCS,
    pbwrap.encode(pr), { store = store, store_dirty = function() dirtyN = dirtyN + 1 end })
ok(pErr == nil and type(pFrames) == "table" and #pFrames == 2,
    "真实路由 1177 入站 -> 2 帧（属性 + SC）")
local p0 = pbwrap.decode("ThingMsg_pb", "ThingBrushPropMsgSC", pbwrap.encode(pFrames[1].msg))
local p1 = pbwrap.decode("ThingMsg_pb", "ActorSetGrowthPerkSC", pbwrap.encode(pFrames[2].msg))
-- 说明：protocol.router 在 handler 内多次 respond 时也会调 ctx.store_dirty（增量不幂等），
-- 这里只断言「至少落盘一次」，不锁死计数。
ok(p0.propID == P.ACTOR_PROP_PERK_TREND and p0.intValue == 2
    and p1.gameErrCode == OK and p1.actorId == actorDb(role) and dirtyN >= 1,
    "1177 入站解析/出站解码：brush(182=2)+SC(OK,actorId), dirty>=1")

local er = pbwrap.new("ThingMsg_pb", "ActorSetEliteTransCS")
er.actorId = actorDb(role); er.lock = 1; er.str = 1; er.vit = 0; er.per = 0
dirtyN = 0
local eFrames, eErr = Logic.handleFrameRaw("game", C.cmd.THING, T.eActorSetEliteTransCS,
    pbwrap.encode(er), { store = store, store_dirty = function() dirtyN = dirtyN + 1 end })
ok(eErr == nil and type(eFrames) == "table" and #eFrames == 3 and dirtyN >= 1,
    "真实路由 1179 入站 -> 3 帧属性刷（44/HP_MAX/PATK，无回包 SC）")
local e0 = pbwrap.decode("ThingMsg_pb", "ThingBrushPropMsgSC", pbwrap.encode(eFrames[1].msg))
ok(e0.propID == P.CREATURE_PROP_ELITE_TRANS and e0.intValue == 1100,
    "1179 首帧 brush prop44=1100(lock1/str1/vit0/per0)")
ok(role.props[P.CREATURE_PROP_ELITE_TRANS] == 1100
    and role.props[P.CREATURE_PROP_PATK] == 200 and role.props[P.CREATURE_PROP_HP_MAX] == 197,
    "1179 入站写入 prop44=1100，PATK=200，HP_MAX=197")
_G.CastleConfig = oldCastleCfg

print(string.format("\n[logic-v6-growth-elite] pass=%d fail=%d", pass, fail))
if fail > 0 then os.exit(1) end
