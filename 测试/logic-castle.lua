-- logic-castle.lua —— 城堡模块（logic/castle.lua）离线单测
--
-- 覆盖点（对应「点城堡页签弹暂未获得城堡 / 起名窗 / 建筑不显示」）：
--   1. 请求类名：eCastleOpenCS→CastleOpenCS、eCastleSetNameCSC→CastleSetNameCS、
--      eCastleLevelUpCS→CastleLevelUpCS、eCastleLeaveCS→CastleLeaveCS（无 OVERRIDE 也要对）
--   2. 登录补发帧：part.buildCastlePartSC 与 castle.buildPartSC 字节一致（防漂移）
--   3. CastlePartSC 结构：name 非空、buildings 每条三个必填字段齐全、
--      library 必须存在（castlePart:init 里 table.sort(library.storyLogs)）
--   4. 起名：CastleSetNameSC 回 errCode=OK、name 被截到 16 字节内、isChange 原样回显
--   5. 升级：CastleLevelUpCS(building) → eCastleRefreshSC(1001) 且等级 +1、upStartTime 归零
--   6. 重入完整性：init() 后不覆盖已有 building 等级（存档里的进度不被默认表冲掉）

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local C = require "logic.const"
local pbwrap = require "logic.pbwrap"
local Logic = require "logic.init"
local store_mod = require "data.store"
local castle = require "logic.castle"
local part = require "logic.part"

Logic.install()

local pass, fail = 0, 0
local function ok(cond, msg)
    if cond then pass = pass + 1
    else fail = fail + 1; print("  FAIL: " .. msg) end
end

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

local function findFrame(ctx, cmdID, subID)
    for _, f in ipairs(ctx.frames) do
        if f.cmd == cmdID and f.sub == subID then return f end
    end
    return nil
end

local store = store_mod.new and store_mod.new() or store_mod.current()

-- 1) 类名解析
ok(Logic.requestClassName(C.cmd.CASTLE, C.pb.Castle.eCastleOpenCS) == "CastleOpenCS",
    "eCastleOpenCS 必须解析成 CastleOpenCS")
ok(Logic.requestClassName(C.cmd.CASTLE, C.pb.Castle.eCastleSetNameCSC) == "CastleSetNameCS",
    "eCastleSetNameCSC 必须解析成 CastleSetNameCS")
ok(Logic.requestClassName(C.cmd.CASTLE, C.pb.Castle.eCastleLevelUpCS) == "CastleLevelUpCS",
    "eCastleLevelUpCS 必须解析成 CastleLevelUpCS")
ok(Logic.requestClassName(C.cmd.CASTLE, C.pb.Castle.eCastleLeaveCS) == "CastleLeaveCS",
    "eCastleLeaveCS 必须解析成 CastleLeaveCS")

-- 2) 默认存档：城堡 3 级、四座附建 1 级
castle.ensure(store)
ok(castle.getLevel(store, castle.BUILDING.CASTLE) == 3,
    "默认城堡等级应为 3，实际 " .. tostring(castle.getLevel(store, castle.BUILDING.CASTLE)))
ok(castle.getLevel(store, castle.BUILDING.MARKET) == 1, "默认市场 1 级")
ok(castle.getLevel(store, castle.BUILDING.MATCHMAKER) == 0, "媒婆默认未建（留给玩家自建）")

-- 3) CastlePartSC 结构
local openCtx = newCtx(store)
castle.openReq(openCtx)
local openFrame = findFrame(openCtx, C.cmd.CASTLE, C.pb.Castle.eCastlePartSC)
ok(openFrame ~= nil, "开窗必须回 eCastlePartSC(1000)")
if openFrame then
    local m = openFrame.msg
    ok(type(m.name) == "string" and #m.name > 0, "name 不能为空串，实际 " .. tostring(m.name))
    ok(#m.buildings >= 5, "buildings 至少 5 条，实际 " .. #m.buildings)
    local bad = nil
    for _, b in ipairs(m.buildings) do
        if type(b.id) ~= "number" or type(b.level) ~= "number" or type(b.upStartTime) ~= "number" then
            bad = b
        end
    end
    ok(bad == nil, "每条 building 的 id/level/upStartTime 都必须是数值")
    ok(m.library ~= nil, "library 必须存在（castlePart:init 会 table.sort(library.storyLogs)）")
    if m.library then
        ok(#m.library.storyLogs == 0, "library.storyLogs 可为空 repeated")
        ok(m.library.exp == 0 and m.library.lv == 0 and m.library.rewardsLv == 0, "library 三项计数归零")
    end
end

-- 4) 登录补发帧与开窗帧同源
local loginMsg = part.buildCastlePartSC(store)
local rawLogin = pbwrap.encode("CastlelMsg_pb", "CastlePartSC", loginMsg)
local rawOpen = pbwrap.encode("CastlelMsg_pb", "CastlePartSC", openFrame.msg)
ok(rawLogin == rawOpen, "登录补发帧与开窗帧必须字节一致（同一 buildPartSC）")

-- 5) 起名
local nameCtx = newCtx(store)
local nameReq = pbwrap.new("CastlelMsg_pb", "CastleSetNameCS")
nameReq.name = "寒鸦堡"
nameReq.isChange = 0
castle.setNameReq(nameCtx, nameReq)
local nameFrame = findFrame(nameCtx, C.cmd.CASTLE, C.pb.Castle.eCastleSetNameCSC)
ok(nameFrame ~= nil, "起名必须回 eCastleSetNameCSC(1004)")
if nameFrame then
    ok(nameFrame.msg.name == "寒鸦堡", "回包 name 回显，实际 " .. tostring(nameFrame.msg.name))
    ok(nameFrame.msg.isChange == 0, "isChange 原样回显（0 = 首次起名，客户端会关窗再走 ENTER_CASTLE）")
    ok((nameFrame.msg.errCode or 1) == ((C.pb.Err and C.pb.Err.eErrOK) or 1), "errCode 必须是 OK")
end
ok(castle.ensure(store).name == "寒鸦堡", "存档里 castle.name 必须落盘")

-- 超长名按字节截断（客户端按字节限 16）
local longCtx = newCtx(store)
local longReq = pbwrap.new("CastlelMsg_pb", "CastleSetNameCS")
longReq.name = "十二个汉字的城堡名字到底会不会超长"
longReq.isChange = 1
castle.setNameReq(longCtx, longReq)
local longFrame = findFrame(longCtx, C.cmd.CASTLE, C.pb.Castle.eCastleSetNameCSC)
ok(longFrame ~= nil and #longFrame.msg.name <= 16, "超长名截断到 16 字节内")
ok(longFrame and longFrame.msg.isChange == 1, "改名 isChange 回显 1（客户端走 setCastleName 不重开窗）")

-- 6) 升级：现在是真扣费（buildcost.lua 的 36003 = 银币 2780 / 砂岩 140 / 木材 69）
local thing = require "logic.thing"
local user = thing.ensureUser(store)
user.props = user.props or {}
user.props[C.prop.USER_PROP_SILVER] = 50000
user.silver = 50000
store.resources = store.resources or {}
for _, rid in ipairs({ 14, 15, 101 }) do
    store.resources[rid] = { value = 9999, gen = 0, lastYear = 0, curYear = 0 }
end

local upCtx = newCtx(store)
local upReq = pbwrap.new("CastlelMsg_pb", "CastleLevelUpCS")
upReq.building = castle.BUILDING.CASTLE
castle.levelUpReq(upCtx, upReq)
local refreshFrame = findFrame(upCtx, C.cmd.CASTLE, C.pb.Castle.eCastleRefreshSC)
ok(refreshFrame ~= nil, "升级必须回 eCastleRefreshSC(1001)（客户端没有 LevelUpSC handler）")
if refreshFrame then
    ok(#refreshFrame.msg.buildings == 1, "刷新只带被升级的 1 栋（整表重发会让每栋都弹一次成功飘字）")
    local lv = nil
    for _, b in ipairs(refreshFrame.msg.buildings) do
        if b.id == castle.BUILDING.CASTLE then lv = b.level end
        ok(b.upStartTime == 0, "单机版升级必须即时完成（upStartTime=0），否则 update 会 return")
    end
    ok(lv == 4, "城堡 3→4，实际 " .. tostring(lv))
    ok(type(refreshFrame.msg.name) == "string" and #refreshFrame.msg.name > 0,
        "刷新帧也要带 name（update 第一行就 self.name_ = data.name）")
end

-- 6b) 银币必须真扣，且补发顶栏帧（否则界面停在扣钱前）
local silverLeft = user.props[C.prop.USER_PROP_SILVER]
ok(silverLeft == 50000 - 2780, "银币必须扣 2780，实际余 " .. tostring(silverLeft))
ok(user.silver == silverLeft, "user.silver 与 props 必须同步")
local brushFrame = findFrame(upCtx, C.cmd.THING, C.pb.Thing.eBrushPropSC)
ok(brushFrame ~= nil, "扣银币后必须补 ThingBrushPropMsgSC，否则顶栏不刷新")
if brushFrame then
    ok(brushFrame.msg.propID == C.prop.USER_PROP_SILVER, "刷新的属性必须是银币")
    ok(brushFrame.msg.valueType == 0, "银币走 intValue（valueType=0）")
    ok(brushFrame.msg.intValue == silverLeft, "刷新的数值必须是扣后余额")
end

-- 6c) 资源必须真扣，且补发 ResourcePartSC 整表
local resFrame = findFrame(upCtx, C.cmd.THING, C.pb.Thing.eResourcePartSC)
ok(resFrame ~= nil, "扣资源后必须补 ResourcePartSC，否则资源条不刷新")
ok(store.resources[14].value == 9999 - 140, "砂岩必须扣 140，实际 " .. tostring(store.resources[14].value))
ok(store.resources[15].value == 9999 - 69, "木材必须扣 69，实际 " .. tostring(store.resources[15].value))
if resFrame then
    local got = {}
    for _, r in ipairs(resFrame.msg.res) do got[r.id] = r.value end
    ok(got[14] == 9999 - 140 and got[15] == 9999 - 69, "ResourcePartSC 里的数值必须是扣后的")
end

-- 6d) 材料不足：不升级、不扣钱、存档原样
local poorCtx = newCtx(store)
user.props[C.prop.USER_PROP_SILVER] = 0
user.silver = 0
store.resources[15].value = 0
local poorReq = pbwrap.new("CastlelMsg_pb", "CastleLevelUpCS")
poorReq.building = castle.BUILDING.MARKET      -- 市场 1→2 = 33201（silver 0 / 木材 2）
local marketBefore = castle.getLevel(store, castle.BUILDING.MARKET)
castle.levelUpReq(poorCtx, poorReq)
ok(castle.getLevel(store, castle.BUILDING.MARKET) == marketBefore,
    "材料不足时等级不能变（防改包）")
ok(findFrame(poorCtx, C.cmd.CASTLE, C.pb.Castle.eCastleRefreshSC) ~= nil,
    "材料不足也要回一帧当前状态，避免客户端卡在等待")
ok(findFrame(poorCtx, C.cmd.THING, C.pb.Thing.eBrushPropSC) == nil,
    "没扣钱就不该发银币刷新帧")

-- 补回材料，确认正常路径仍能买到
user.props[C.prop.USER_PROP_SILVER] = 100
user.silver = 100
store.resources[15].value = 10
local buyCtx = newCtx(store)
local buyReq = pbwrap.new("CastlelMsg_pb", "CastleLevelUpCS")
buyReq.building = castle.BUILDING.MARKET
castle.levelUpReq(buyCtx, buyReq)
ok(castle.getLevel(store, castle.BUILDING.MARKET) == marketBefore + 1, "市场 1→2 成功")
ok(store.resources[15].value == 8, "市场升级扣木材 2，实际 " .. tostring(store.resources[15].value))

-- 建新建筑：0→1
local bctx = newCtx(store)
local breq = pbwrap.new("CastlelMsg_pb", "CastleLevelUpCS")
breq.building = castle.BUILDING.MATCHMAKER
castle.levelUpReq(bctx, breq)
ok(castle.getLevel(store, castle.BUILDING.MATCHMAKER) == 1, "媒婆 0→1")
local bFrame = findFrame(bctx, C.cmd.CASTLE, C.pb.Castle.eCastleRefreshSC)
ok(bFrame and #bFrame.msg.buildings == 1 and bFrame.msg.buildings[1].id == castle.BUILDING.MATCHMAKER,
    "建新建筑只刷新自己这一栋")

-- 7) 重入：init 不能把玩家升过的等级冲回默认
castle.ensure(store)
ok(castle.getLevel(store, castle.BUILDING.CASTLE) == 4, "ensure 重入后城堡仍是 4 级")
ok(castle.ensure(store).name == longFrame.msg.name, "ensure 重入后名字不被覆盖")

-- 8) 离开城堡：无回包
local leaveCtx = newCtx(store)
local leaveReq = pbwrap.new("CastlelMsg_pb", "CastleLeaveCS")
castle.leaveReq(leaveCtx, leaveReq)
ok(#leaveCtx.frames == 0, "CastleLeaveCS 不应产生任何回包")

-- 9) 训练所三个子页：必须回 eErrOK 的同号 SC，否则客户端全屏遮罩不撤
local function openSub(subEnum, clsName, expectField)
    local c = newCtx(store)
    local req = pbwrap.new("CastlelMsg_pb", clsName)
    local id = C.pb.Castle[subEnum]
    local M2 = package.loaded["logic.init"] and require("logic.init").ROUTES
    -- 直接调 handler（路由表里已注册，这里只验 handler 行为）
    local handler
    local mod = require "logic.castle"
    if subEnum == "eCastleOpenNurseryCSC" then handler = mod.openNurseryReq
    elseif subEnum == "eCastleOpenPracticeCSC" then handler = mod.openPracticeReq
    else handler = mod.openLearnSkillReq end
    handler(c, req)
    local fr = findFrame(c, C.cmd.CASTLE, id)
    ok(fr ~= nil, subEnum .. " 必须有回包（否则页面锁死）")
    if fr then
        ok(fr.msg.errCode == C.pb.Err.eErrOK, subEnum .. " errCode 必须是 eErrOK(1)，实际 " .. tostring(fr.msg.errCode))
        ok(fr.msg[expectField] == nil or #fr.msg[expectField] == 0,
           subEnum .. " 列表应为空 " .. expectField)
    end
end

openSub("eCastleOpenNurseryCSC",    "OpenNurseryCS",    "teachers")
openSub("eCastleOpenPracticeCSC",   "OpenPracticeCS",   "practices")
openSub("eCastleOpenLearnSkillCSC", "OpenLearnSkillCS", "learns")

-- 10) 路由表真的登记了这三条（键存在 + handler 是函数）
local ROUTES = require("logic.init").ROUTES
local function hasRoute(cmd, sub)
    for _, r in ipairs(ROUTES) do
        if r[1] == cmd and r[2] == sub and type(r[3]) == "function" then return true end
    end
    return false
end
ok(hasRoute(C.cmd.CASTLE, C.pb.Castle.eCastleOpenNurseryCSC),    "学校 1005 已注册")
ok(hasRoute(C.cmd.CASTLE, C.pb.Castle.eCastleOpenPracticeCSC),   "历练 10013 已注册")
ok(hasRoute(C.cmd.CASTLE, C.pb.Castle.eCastleOpenLearnSkillCSC), "传授 1015 已注册")

-- 11) 类名覆盖：CSC 枚举必须解析到 CS 类名，否则 req=nil
local init = require("logic.init")
ok(init.requestClassName(C.cmd.CASTLE, C.pb.Castle.eCastleOpenNurseryCSC) == "OpenNurseryCS",
   "OpenNurseryCSC 类名映射")
ok(init.requestClassName(C.cmd.CASTLE, C.pb.Castle.eCastleOpenPracticeCSC) == "OpenPracticeCS",
   "OpenPracticeCSC 类名映射")

--------------------------------------------------------------------------------
-- 12) 训练所设置落盘：写进去 → 再开页读回 → 过一遍 JSON 还原
--    以前 8 条设置是「收到即成功」，回个空表就完事，关窗重开全丢。
--------------------------------------------------------------------------------
local tstore = store_mod.newGame()

-- 12.1 学校教师：整表存（含 0 空位）、整表回
local setCtx = newCtx(tstore)
local treq = pbwrap.new("CastlelMsg_pb", "SetNurseryTeachersCS")
treq.reserve = 0
treq.teachers:append(105)
treq.teachers:append(0)
treq.teachers:append(107)
castle.setNurseryReq(setCtx, treq)

local upd = findFrame(setCtx, C.cmd.CASTLE, C.pb.Castle.eCastleNurserySetTeacherCSC)
ok(upd ~= nil, "1006 必须回同号 UpdateNurserySC")
ok(tstore.castle and tstore.castle.nursery and tstore.castle.nursery.teachers[1] == 105
    and tstore.castle.nursery.teachers[2] == 0
    and tstore.castle.nursery.teachers[3] == 107,
    "教师数组要原样落盘（0 空位也不能被吃掉）")

local nOpen = newCtx(tstore)
castle.openNurseryReq(nOpen)
local nsc = findFrame(nOpen, C.cmd.CASTLE, C.pb.Castle.eCastleOpenNurseryCSC)
ok(nsc and #nsc.msg.teachers == 3 and nsc.msg.teachers[1] == 105 and nsc.msg.teachers[3] == 107,
    "重开学校要读回教师位，实际 " .. tostring(nsc and #nsc.msg.teachers))

-- 12.2 学生
local sCtx = newCtx(tstore)
local sreq = pbwrap.new("CastlelMsg_pb", "SetNurseryStudentsCS")
sreq.students:append(201)
castle.setNurseryStudentsReq(sCtx, sreq)
local sOpen = newCtx(tstore)
castle.openNurseryReq(sOpen)
local ssc = findFrame(sOpen, C.cmd.CASTLE, C.pb.Castle.eCastleOpenNurseryCSC)
ok(ssc and #ssc.msg.students == 1 and ssc.msg.students[1] == 201, "学生位要读回")

-- 12.3 历练第 2 槽：中间空位必须补零行，否则第 2 槽会显示成第 1 槽
local pCtx = newCtx(tstore)
local preq = pbwrap.new("CastlelMsg_pb", "SetPracticeCS")
preq.teacher = 105
preq.student = 0
preq.loc = 1 -- 0 基线上槽位：loc=1 → 第 2 槽
castle.setPracticeReq(pCtx, preq)
ok(tstore.castle.practice[2] and tstore.castle.practice[2].teacher == 105, "历练第 2 槽要落盘")

local pOpen = newCtx(tstore)
castle.openPracticeReq(pOpen)
local psc = findFrame(pOpen, C.cmd.CASTLE, C.pb.Castle.eCastleOpenPracticeCSC)
ok(psc and #psc.msg.practices == 2, "槽位要补到最大下标，实际 " .. tostring(psc and #psc.msg.practices))
ok(psc and psc.msg.practices[1].teacher == 0 and psc.msg.practices[2].teacher == 105,
    "第 1 槽必须是空行、第 2 槽才是 105")

-- 12.4 召回：请求里只有 teacher，要按 teacher 找到槽再清
local rCtx = newCtx(tstore)
local rreq = pbwrap.new("CastlelMsg_pb", "ReturnPracticeCS")
rreq.teacher = 105
rreq.student = 0
castle.returnPracticeReq(rCtx, rreq)
ok(tstore.castle.practice[2].teacher == 0 and tstore.castle.practice[2].status == 0,
    "召回后该槽要清空")

-- 12.5 传授第 3 槽
local lCtx = newCtx(tstore)
local lreq = pbwrap.new("CastlelMsg_pb", "SetLearnSkillCS")
lreq.teacher = 105
lreq.student = 0
lreq.loc = 2 -- 0 基线上槽位：loc=2 → 第 3 槽
lreq.skillId = 2101
castle.setLearnSkillReq(lCtx, lreq)
local lOpen = newCtx(tstore)
castle.openLearnSkillReq(lOpen)
local lsc = findFrame(lOpen, C.cmd.CASTLE, C.pb.Castle.eCastleOpenLearnSkillCSC)
ok(lsc and #lsc.msg.learns == 3 and lsc.msg.learns[3].skillId == 2101,
    "传授第 3 槽 skillId 要读回")

-- 12.6 JSON 往返：numeric key 必须还原，否则重启后 practice[2] 变 practice["2"]
local raw = store_mod.encode(tstore)
local back = store_mod.decode(raw)
store_mod.restoreNumericKeys(back)
ok(back.castle and back.castle.practice and back.castle.practice[2] ~= nil,
    "JSON 往返后 castle.practice[2] 仍要是数字键")
ok(back.castle.learns[3] and back.castle.learns[3].skillId == 2101,
    "JSON 往返后传授第 3 槽仍在")
ok(back.castle.nursery.teachers[1] == 105, "JSON 往返后教师位仍在")

print(string.format("logic-castle: pass=%d fail=%d", pass, fail))
if fail > 0 then os.exit(1) end
