-- logic-time.lua —— 世界时间推进 / 年度资源结算 / 移动耗时（world.lua + economy.lua）离线单测
--
-- 覆盖点：
--   1. advanceTime：世界时间推进、months<=0/nil 不动、无 ctx 不崩、单调递增
--   2. 跨年（1 年 / 多年 / 同一年不结算）年度资源结算：银币（属性 251）与材料（store.resources）
--   3. 有 ctx：先推 ThingBrushPropMsgSC(propID=254) + 银币 251 + eResourceRefreshSC，且帧可编码
--   4. 配置驱动路径（stub _G.CastleConfig/_G.LootConfig，含 rewards 与 lt* 原始列两种）
--   5. castle.onTimeAdvanced 被调用（stub package.loaded["logic.castle"]）
--   6. catchUp：无台账对齐 / 差额补结算 / 幂等 / 倒退对齐
--   7. moveReq：同国不耗月、跨国按 CountryConfig 耗月并回 month=新值、银币直达扣银不耗月、
--      银币不足回错误码不移动、无 CountryConfig 不崩、跨年移动同时结算

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local Logic = require "logic.init"
local store_mod = require "data.store"
local world = require "logic.world"
local castle = require "logic.castle"
local thing = require "logic.thing"
local economy = require "logic.economy"

Logic.install()

local pass, fail = 0, 0
local function ok(cond, msg)
    if cond then pass = pass + 1
    else fail = fail + 1; print("  FAIL: " .. msg) end
end

local function newCtx(store)
    local ctx = {
        role = "game",
        store = store,
        frames = {},
        dirty = 0,
    }
    ctx.respond = function(cmdID, subID, msg)
        ctx.frames[#ctx.frames + 1] = { cmd = cmdID, sub = subID, msg = msg }
    end
    ctx.parse = function() return nil end
    ctx.store_dirty = function() ctx.dirty = ctx.dirty + 1 end
    return ctx
end

local function findFrames(ctx, cmdID, subID, pred)
    local out = {}
    for i, f in ipairs(ctx.frames) do
        if f.cmd == cmdID and f.sub == subID and (not pred or pred(f.msg)) then
            out[#out + 1] = { index = i, msg = f.msg }
        end
    end
    return out
end

local function newStore()
    local s = (store_mod.newGame or store_mod.new)()
    thing.ensureUser(s)
    castle.ensure(s)
    s.user.worldTime = 25            -- 第 2 年 1 月（年号 = floor((25-1)/12) = 2）
    s.user.props = s.user.props or {}
    s.user.props[C.prop.USER_PROP_SILVER] = 50000
    s.user.silver = 50000
    s.resources = s.resources or {}
    for _, rid in ipairs({ 14, 15, 24, 101 }) do
        s.resources[rid] = { value = 9999, gen = 0, lastYear = 0, curYear = 0 }
    end
    s.economy = nil
    return s
end

local function silverOf(store)
    local props = (store.user and store.user.props) or {}
    local v = tonumber(props[C.prop.USER_PROP_SILVER])
    if v == nil then v = tonumber(store.user and store.user.silver) end
    return v or 0
end

local E_OK = (C.pb.Err and C.pb.Err.eErrOK) or 1
local E_SILVER = (C.pb.Err and C.pb.Err.eErrNotEnoughSilver) or 21
local TIME_PROP = C.prop.USER_PROP_TIME
local SILVER_PROP = C.prop.USER_PROP_SILVER

--------------------------------------------------------------------------------
-- 0) 纯函数：年号 / 月产银表
--------------------------------------------------------------------------------
ok(economy.yearIndex(25) == 2, "yearIndex(25)=2")
ok(economy.yearIndex(36) == 2, "yearIndex(36)=2（第 2 年 12 月）")
ok(economy.yearIndex(37) == 3, "yearIndex(37)=3（第 3 年 1 月）")
ok(economy.yearIndex(1) == 0, "yearIndex(1)=0")
ok(world.timeYear(37) == 3, "world.timeYear(37)=3")
ok(economy.silverPerMonth(0) == 0 and economy.silverPerMonth(-1) == 0, "等级<=0 月产银=0")
ok(economy.silverPerMonth(1) == 5 and economy.silverPerMonth(3) == 20, "fallback 月产银 lvl1=5 lvl3=20")
ok(economy.silverPerMonth(23) == 483 and economy.silverPerMonth(30) == 483, "fallback 月产银封顶 483")

local p3 = economy.production(newStore())
ok(p3.level == 3, "默认城堡 3 级")
ok(p3.silverMonthly == 20 and p3.silver == 240, "lvl3 年产银 240（20*12）")
ok(p3.res[14] == 6 and p3.res[15] == 6 and p3.res[101] == 1 and p3.res[24] == 1, "lvl3 自定材料年产 6/6/1/1")
ok(economy.settleYears(newStore(), 0, nil) == 0, "settleYears(0) 不结算")

--------------------------------------------------------------------------------
-- 1) advanceTime 基础
--------------------------------------------------------------------------------
local s1 = newStore()
local o1, n1 = world.advanceTime(s1, 1)
ok(o1 == 25 and n1 == 26, "advanceTime(25, 1) → 25, 26")
ok(s1.user.worldTime == 26, "store.user.worldTime 写回 26")
local o2, n2 = world.advanceTime(s1, 3)
ok(o2 == 26 and n2 == 29 and s1.user.worldTime == 29, "advanceTime 单调递增 → 29")

-- months <= 0 / nil / 非整数
local o3, n3 = world.advanceTime(s1, 0)
ok(o3 == 29 and n3 == 29 and s1.user.worldTime == 29, "months=0 不动")
local o4, n4 = world.advanceTime(s1, -5)
ok(o4 == 29 and n4 == 29 and s1.user.worldTime == 29, "months=-5 不动")
local o5, n5 = world.advanceTime(s1, nil)
ok(o5 == 29 and n5 == 29 and s1.user.worldTime == 29, "months=nil 不动")
local o6, n6 = world.advanceTime(s1, 1.9)
ok(o6 == 29 and n6 == 30, "months=1.9 向下取整 → 30")
ok(silverOf(s1) == 50000, "未跨年不发银币")
ok(s1.resources[14].value == 9999, "未跨年不发材料")

-- 无 ctx / 畸形 store 不崩
local os1, ns1 = world.advanceTime({ user = { worldTime = 25 } }, 12, nil)
ok(os1 == 25 and ns1 == 37, "无 ctx 跨年不崩 → 37")
ok(world.advanceTime({}, 1) ~= nil, "store 无 user 不崩")
local on, nn = world.advanceTime(nil, 1)
ok(on == nil and nn == nil, "store=nil 返回 nil,nil")

--------------------------------------------------------------------------------
-- 2) 跨年（1 年）+ ctx 帧
--------------------------------------------------------------------------------
local s2 = newStore()
local ctx2 = newCtx(s2)
local o, n = world.advanceTime(s2, 12, ctx2)
ok(o == 25 and n == 37, "advanceTime(25, 12) → 37（跨 1 年）")
ok(silverOf(s2) == 50240, "跨 1 年银币 +240，实际 " .. tostring(silverOf(s2)))
ok(silverOf(s2) == s2.user.silver, "user.silver 同步")
ok(s2.resources[14].value == 10005 and s2.resources[15].value == 10005, "砂岩/木材各 +6")
ok(s2.resources[101].value == 10000 and s2.resources[24].value == 10000, "花钢岩/金刚各 +1")
ok(s2.resources[14].lastYear == 6, "lastYear = 上一年产出 6")
ok(s2.resources[14].gen == 6, "gen 标记 = 6")
ok(s2.resources[14].curYear == 0, "新年度 curYear 归零")
ok(type(s2.resources[14].lastyearBranch) == "table" and s2.resources[14].lastyearBranch[1] == 6,
    "lastyearBranch[1] = 6（eDefault 来源）")
ok(type(s2.resources[14].curyearBranch) == "table", "curyearBranch 存在")
ok(s2.resources[0] == nil, "不得往 store.resources 写 id 0（银币只走属性 251）")
ok(ctx2.dirty >= 1, "ctx.store_dirty 被调用")
ok(s2.economy and s2.economy.lastSettledYear == 3, "结算台账 lastSettledYear=3")

local tFrames = findFrames(ctx2, C.cmd.THING, C.pb.Thing.eBrushPropSC, function(m)
    return m.propID == TIME_PROP
end)
ok(#tFrames == 1, "推了 1 帧 ThingBrushPropMsgSC(254)")
if tFrames[1] then
    local m = tFrames[1].msg
    ok(m.intValue == 37 and m.valueType == 0, "时间帧 intValue=37 valueType=0")
    ok(m.uid == s2.user.uid and m.uid > 0, "时间帧 uid=user.uid")
    ok(tFrames[1].index == 1, "时间帧是第一帧（先推时间再结算）")
    local raw = pbwrap.encode("ThingMsg_pb", "ThingBrushPropMsgSC", m)
    ok(type(raw) == "string" and #raw > 0, "时间帧可编码")
end

local sFrames = findFrames(ctx2, C.cmd.THING, C.pb.Thing.eBrushPropSC, function(m)
    return m.propID == SILVER_PROP
end)
ok(#sFrames == 1 and sFrames[1].msg.intValue == 50240, "银币帧 intValue=50240")
ok(#sFrames == 1 and sFrames[1].msg.uid == s2.user.uid, "银币帧 uid=user.uid")

local rFrames = findFrames(ctx2, C.cmd.THING, C.pb.Thing.eResourceRefreshSC)
ok(#rFrames == 1, "推了 1 帧 eResourceRefreshSC")
if rFrames[1] then
    local found = nil
    for _, r in ipairs(rFrames[1].msg.res) do
        if r.id == 14 then found = r end
    end
    ok(found ~= nil and found.value == 10005 and found.lastYear == 6, "刷新帧里资源 14 值/年产量正确")
    local rawR = pbwrap.encode("ThingMsg_pb", "ResourcePartSC", rFrames[1].msg)
    ok(type(rawR) == "string" and #rawR > 0, "资源刷新帧可编码")
end

--------------------------------------------------------------------------------
-- 3) 跨多年一次结算 / 同一年内不结算
--------------------------------------------------------------------------------
local s3 = newStore()
local ctx3 = newCtx(s3)
local o31, n31 = world.advanceTime(s3, 24, ctx3)
ok(o31 == 25 and n31 == 49, "advanceTime(25, 24) → 49（跨 2 年）")
ok(silverOf(s3) == 50000 + 240 * 2, "跨 2 年银币 +480，实际 " .. tostring(silverOf(s3)))
ok(s3.resources[14].value == 9999 + 6 * 2, "跨 2 年砂岩 +12")
ok(s3.resources[14].lastYear == 6, "lastYear 仍是单年产出 6（非累计）")
ok(s3.resources[101].value == 9999 + 1 * 2, "跨 2 年花钢岩 +2")
ok(#findFrames(ctx3, C.cmd.THING, C.pb.Thing.eResourceRefreshSC) == 1, "跨多年只推一次刷新帧")

local s4 = newStore()
local ctx4 = newCtx(s4)
local o41, n41 = world.advanceTime(s4, 11, ctx4)
ok(o41 == 25 and n41 == 36, "advanceTime(25, 11) → 36（仍在同一年的 12 月）")
ok(silverOf(s4) == 50000, "同一年内不结算银币")
ok(s4.resources[14].value == 9999, "同一年内不结算材料")
ok(#findFrames(ctx4, C.cmd.THING, C.pb.Thing.eResourceRefreshSC) == 0, "同一年内不推资源刷新帧")
ok(#findFrames(ctx4, C.cmd.THING, C.pb.Thing.eBrushPropSC, function(m) return m.propID == SILVER_PROP end) == 0,
    "同一年内不推银币帧")
local o42, n42 = world.advanceTime(s4, 1, ctx4)
ok(n42 == 37 and silverOf(s4) == 50240 and s4.resources[14].value == 10005, "36→37 跨年结算")

--------------------------------------------------------------------------------
-- 4) 配置驱动（stub CastleConfig + LootConfig）
--------------------------------------------------------------------------------
_G.CastleConfig = {
    getCastleLevel = function(self, lv)
        if lv == 3 then return { output = 36103, food = 70 } end
        return nil
    end,
}
_G.LootConfig = {
    get = function(self, id)
        if id == 36103 then
            return { rewards = { { type = 5, num = 20, id = 0 }, { type = 5, num = 5, id = 14 } } }
        end
        return nil
    end,
}
local s5 = newStore()
local ctx5 = newCtx(s5)
world.advanceTime(s5, 12, ctx5)
ok(silverOf(s5) == 50000 + 20 * 12, "配置驱动：银币按 LootConfig 产出 20/月 → +240")
ok(s5.resources[14].value == 9999 + 5 * 12, "配置驱动：砂岩按 LootConfig 5/月 → +60（不再叠加自定值）")
ok(s5.resources[14].lastYear == 60, "配置驱动：砂岩 lastYear=60")
ok(s5.resources[15].value == 9999 + 6, "配置没给的木材仍按自定 +6")
ok(economy.production(s5).source == "config", "production.source=config")

-- 原始 lt* 列（LootConfig 未 parse 或 stub 只给原始字段）
_G.LootConfig = {
    get = function(self, id)
        if id == 36103 then return { lt1_type = 5, lt1_param1 = 20, lt1_param2 = 0 } end
        return nil
    end,
}
local s5b = newStore()
world.advanceTime(s5b, 12)
ok(silverOf(s5b) == 50000 + 240, "lt* 原始列也能解析银币产出")

-- 等级无配置行 → 回退 fallback 表
_G.CastleConfig = {
    getCastleLevel = function(self, lv) return nil end,
}
local s5c = newStore()
world.advanceTime(s5c, 12)
ok(silverOf(s5c) == 50240 and economy.production(s5c).source == "fallback", "等级无配置回退 fallback 表")

_G.CastleConfig = nil
_G.LootConfig = nil

--------------------------------------------------------------------------------
-- 5) castle.onTimeAdvanced 被调用
--------------------------------------------------------------------------------
local realCastle = package.loaded["logic.castle"]
local calls = {}
package.loaded["logic.castle"] = {
    onTimeAdvanced = function(store, oldT, newT, ctx)
        calls[#calls + 1] = { store = store, old = oldT, new = newT, ctx = ctx }
    end,
}
local s6 = { user = { worldTime = 25 }, castle = { buildings = { [1] = { level = 1, upStartTime = 0 } } } }
local ctx6 = newCtx(s6)
local o61, n61 = world.advanceTime(s6, 5, ctx6)
ok(o61 == 25 and n61 == 30, "stub castle：advanceTime → 30")
ok(#calls == 1, "onTimeAdvanced 被调用 1 次")
ok(calls[1] and calls[1].store == s6 and calls[1].old == 25 and calls[1].new == 30 and calls[1].ctx == ctx6,
    "onTimeAdvanced 收到 (store, old, new, ctx)")
local o62, n62 = world.advanceTime(s6, 1)
ok(n62 == 31 and #calls == 2 and calls[2].ctx == nil, "无 ctx 时 onTimeAdvanced 仍被调用且 ctx=nil")
package.loaded["logic.castle"] = realCastle

--------------------------------------------------------------------------------
-- 6) catchUp
--------------------------------------------------------------------------------
ok(world.catchUp(nil, nil) == 0, "catchUp(nil) 返回 0")
ok(world.catchUp({}, nil) == 0, "catchUp 无 user 返回 0")

-- 6a 无台账：只对齐，不追补
local s7 = newStore()
local ctx7 = newCtx(s7)
local r70 = world.catchUp(s7, ctx7)
ok(r70 == 0, "无台账 catchUp 返回 0")
ok(s7.economy and s7.economy.lastSettledYear == 2, "无台账对齐到当前年号 2")
ok(silverOf(s7) == 50000, "无台账不补发银币")

-- 6b 差额补结算 + 幂等
s7.user.worldTime = 49           -- 年号 4；台账 2 → 差 2 年
local ctx7b = newCtx(s7)
local r71 = world.catchUp(s7, ctx7b)
ok(r71 == 2, "差额补结算 2 年，实际 " .. tostring(r71))
ok(silverOf(s7) == 50000 + 240 * 2, "catchUp 补发银币 +480")
ok(s7.resources[14].value == 9999 + 6 * 2, "catchUp 补发砂岩 +12")
ok(s7.economy.lastSettledYear == 4, "台账推进到 4")
ok(#findFrames(ctx7b, C.cmd.THING, C.pb.Thing.eResourceRefreshSC) == 1, "catchUp(ctx) 推资源刷新帧")
ok(#findFrames(ctx7b, C.cmd.THING, C.pb.Thing.eBrushPropSC, function(m) return m.propID == SILVER_PROP end) == 1,
    "catchUp(ctx) 推银币帧")
local r72 = world.catchUp(s7, newCtx(s7))
ok(r72 == 0 and silverOf(s7) == 50480, "catchUp 幂等")

-- 6c 台账超前（时间倒退）：对齐、不发奖
local s7c = newStore()
s7c.economy = { lastSettledYear = 5 }
s7c.user.worldTime = 25          -- 年号 2
local r73 = world.catchUp(s7c, nil)
ok(r73 == 0 and s7c.economy.lastSettledYear == 2 and silverOf(s7c) == 50000, "台账超前时对齐且不发奖")

-- 6d worldTime<=0
ok(world.catchUp({ user = { worldTime = 0 } }, nil) == 0, "worldTime=0 catchUp 返回 0")

--------------------------------------------------------------------------------
-- 7) moveReq / moveCost
--------------------------------------------------------------------------------
local mapRows = {
    { point = 100, type = 0, country = 1, view = "map_chengzhen_lv1" },
    { point = 101, type = 0, country = 2, view = "map_chengzhen_lv1" },
    { point = 102, type = 0, country = 1, view = "map_chengzhen_lv2" },
    { point = 200, type = 1, country = 2, view = "map_battle_lv1" },
}
_G.MapConfig = {
    maps = { [1] = { [1] = mapRows[1], [2] = mapRows[2], [3] = mapRows[3], [4] = mapRows[4] } },
    getAll = function(self)
        local out = {}
        for _, r in ipairs(mapRows) do out[#out + 1] = r end
        return out
    end,
}
_G.CountryConfig = {
    getDistance = function(self, c1, c2)
        if (c1 == 1 and c2 == 2) or (c1 == 2 and c2 == 1) then
            return { countryId = c2, distance = 3, silver = 120 }
        end
        return nil
    end,
}

local mc = world.moveCost(100, 101)
ok(mc.months == 3 and mc.silver == 120, "moveCost 跨国 100→101 = 3 月 / 120 银")
ok(world.moveCost(100, 102).months == 0 and world.moveCost(100, 102).silver == 0, "moveCost 同国 = 0")
ok(world.moveCost(100, 100).months == 0, "moveCost 同点 = 0")
ok(world.moveCost(nil, 101).months == 0, "moveCost 空参 = 0")
ok(world.moveCost(100, 9999).months == 0, "moveCost 未知点 = 0")

-- 7a 跨国步行：推进 3 个月，先推时间帧再回 MovMapPointSC
local s8 = newStore()
s8.point = 100
local ctx8 = newCtx(s8)
local req8 = pbwrap.new("MapMsg_pb", "MovMapPointCS")
req8.mapPoint = 101
req8.silver = 0
world.moveReq(ctx8, req8)
ok(s8.point == 101 and s8.city == 101, "走到城市点 101 并标记 city")
ok(s8.user.worldTime == 28, "跨国移动 3 个月 → worldTime 28，实际 " .. tostring(s8.user.worldTime))
ok(silverOf(s8) == 50000, "步行不扣银币")
local mov8 = findFrames(ctx8, C.cmd.MAP, C.pb.Map.eMoveCSC)
ok(#mov8 == 1, "回 1 帧 MovMapPointSC")
ok(mov8[1] and mov8[1].msg.month == 28 and mov8[1].msg.mapPoint == 101 and mov8[1].msg.errCode == E_OK,
    "MovMapPointSC month=28 mapPoint=101 errCode=OK")
local tb8 = findFrames(ctx8, C.cmd.THING, C.pb.Thing.eBrushPropSC, function(m) return m.propID == TIME_PROP end)
ok(#tb8 == 1 and tb8[1].msg.intValue == 28 and tb8[1].msg.uid == s8.user.uid, "推时间帧 intValue=28")
ok(tb8[1] and mov8[1] and tb8[1].index < mov8[1].index, "时间帧先于 MovMapPointSC（客户端先播时钟再到达）")

-- 7b 同国步行：不消耗时间，不推时间帧
local s9 = newStore()
s9.point = 100
local ctx9 = newCtx(s9)
local req9 = pbwrap.new("MapMsg_pb", "MovMapPointCS")
req9.mapPoint = 102
world.moveReq(ctx9, req9)
ok(s9.point == 102 and s9.city == 102, "同国移动到 102")
ok(s9.user.worldTime == 25, "同国移动不耗月")
local mov9 = findFrames(ctx9, C.cmd.MAP, C.pb.Map.eMoveCSC)
ok(#mov9 == 1 and mov9[1].msg.month == 25, "同国 MovMapPointSC month=25")
ok(#findFrames(ctx9, C.cmd.THING, C.pb.Thing.eBrushPropSC, function(m) return m.propID == TIME_PROP end) == 0,
    "同国不推时间帧")

-- 7c 银币直达：扣银不推进时间，写 DATA_SILVER_MOV_MONTH(50)，推银币/Data 刷新帧
local s10 = newStore()
s10.point = 100
local ctx10 = newCtx(s10)
local req10 = pbwrap.new("MapMsg_pb", "MovMapPointCS")
req10.mapPoint = 101
req10.silver = 1
world.moveReq(ctx10, req10)
ok(s10.point == 101 and s10.city == 101, "银币直达到达 101")
ok(s10.user.worldTime == 25, "银币直达不推进时间")
ok(silverOf(s10) == 50000 - 120, "银币直达扣 120 → 49880，实际 " .. tostring(silverOf(s10)))
ok(s10.datas and s10.datas[50] == 25, "DATA_SILVER_MOV_MONTH(50)=25")
local sb10 = findFrames(ctx10, C.cmd.THING, C.pb.Thing.eBrushPropSC, function(m) return m.propID == SILVER_PROP end)
ok(#sb10 == 1 and sb10[1].msg.intValue == 49880 and sb10[1].msg.uid == s10.user.uid, "推银币帧 49880")
ok(#findFrames(ctx10, C.cmd.THING, C.pb.Thing.eBrushPropSC, function(m) return m.propID == TIME_PROP end) == 0,
    "银币直达不推时间帧")
ok(#findFrames(ctx10, C.cmd.THING, C.pb.Thing.eDataRefreshSC) == 1, "推 DataRefreshSC（同步 50 号数据）")
local mov10 = findFrames(ctx10, C.cmd.MAP, C.pb.Map.eMoveCSC)
ok(#mov10 == 1 and mov10[1].msg.month == 25 and mov10[1].msg.errCode == E_OK, "银币直达 MovMapPointSC month=25")

-- 7d 银币不足：回错误码、不移动、不扣银
local s11 = newStore()
s11.point = 100
s11.user.props[SILVER_PROP] = 50
s11.user.silver = 50
local ctx11 = newCtx(s11)
local req11 = pbwrap.new("MapMsg_pb", "MovMapPointCS")
req11.mapPoint = 101
req11.silver = 1
world.moveReq(ctx11, req11)
ok(s11.point == 100, "银币不足不移动（store.point 不变）")
ok(silverOf(s11) == 50, "银币不足不扣银")
ok(s11.user.worldTime == 25, "银币不足不推进时间")
local mov11 = findFrames(ctx11, C.cmd.MAP, C.pb.Map.eMoveCSC)
ok(#mov11 == 1 and mov11[1].msg.errCode == E_SILVER and mov11[1].msg.mapPoint == 100 and mov11[1].msg.month == 25,
    "银币不足回 eErrNotEnoughSilver(21) 且 mapPoint 回原位置")
ok(s11.datas == nil or s11.datas[50] == nil, "银币不足不写 DATA_SILVER_MOV_MONTH")

-- 7e 无 CountryConfig：不推进不崩
_G.CountryConfig = nil
local s12 = newStore()
s12.point = 100
local ctx12 = newCtx(s12)
local req12 = pbwrap.new("MapMsg_pb", "MovMapPointCS")
req12.mapPoint = 101
world.moveReq(ctx12, req12)
ok(s12.point == 101 and s12.user.worldTime == 25, "无 CountryConfig 不推进时间")
local mov12 = findFrames(ctx12, C.cmd.MAP, C.pb.Map.eMoveCSC)
ok(#mov12 == 1 and mov12[1].msg.month == 25, "无 CountryConfig MovMapPointSC month=25")

-- 7f req=nil 不崩
local s13 = newStore()
s13.point = 100
local ctx13 = newCtx(s13)
world.moveReq(ctx13, nil)
ok(s13.point == 100 and #findFrames(ctx13, C.cmd.MAP, C.pb.Map.eMoveCSC) == 1, "moveReq(ctx, nil) 不崩")

-- 7g 跨国移动跨年：同时结算
_G.CountryConfig = {
    getDistance = function(self, c1, c2)
        return { countryId = c2, distance = 3, silver = 120 }
    end,
}
local s14 = newStore()
s14.point = 100
s14.user.worldTime = 36          -- 第 2 年 12 月；+3 → 39（第 3 年 3 月）跨 1 年
local ctx14 = newCtx(s14)
local req14 = pbwrap.new("MapMsg_pb", "MovMapPointCS")
req14.mapPoint = 101
world.moveReq(ctx14, req14)
ok(s14.user.worldTime == 39, "跨年移动 36 → 39")
ok(silverOf(s14) == 50240, "跨年移动同时结算银币 +240")
ok(s14.resources[14].value == 10005, "跨年移动同时结算砂岩 +6")
ok(s14.economy and s14.economy.lastSettledYear == 3, "跨年移动写台账 3")
local mov14 = findFrames(ctx14, C.cmd.MAP, C.pb.Map.eMoveCSC)
ok(#mov14 == 1 and mov14[1].msg.month == 39, "跨年移动 MovMapPointSC month=39")

_G.MapConfig = nil
_G.CountryConfig = nil

print(string.format("logic-time: pass=%d fail=%d", pass, fail))
if fail > 0 then os.exit(1) end
