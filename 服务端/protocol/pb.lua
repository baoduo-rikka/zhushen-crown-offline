--------------------------------------------------------------------------------
-- protocol/pb.lua —— 客户端 protobuf 模块的协议侧封装
--
-- 【定位】本模块**不自己实现 protobuf**，而是复用客户端自带的两套东西：
--   1. `assets/src/protobuf/*.dec`        —— protoc-gen-lua 纯 Lua 实现
--      （底层 varint 原语 require "pb"，是 C 模块；实证 `luaopen_pb` 是
--        libcocos2dlua.so 的导出符号，即静态链接在原生库里，真机 require 可用；
--        纯 LuaJIT 单测环境用 测试/logic-pbshim.lua 顶替）
--   2. `assets/src/app/net/pb_lua/*.dec`  —— 全部消息描述符（纯 Lua 表）
--   客户端启动时已 addSearchPath("src/protobuf/") 与 ("src/app/net/pb_lua/")。
--
-- 【序列化铁律（logic-dev 实测，勿违）】
--   * 必须用 `SerializePartialToString()`，**不能**用 `SerializeToString()`。
--     protobuf.dec:617-623 的 SerializeToString 会走 IsInitialized
--     → FindInitializationErrors → protobuf.dec:747-752 里写的是
--       `errors.append(field.name)`，而 errors 是普通 Lua 表
--       → 只要有一个 required 字段没赋值就崩（上游 protoc-gen-lua 的 Python 语法残留）。
--     客户端 ParseFromString 不校验 required（protobuf.dec:700-703），所以发 Partial 完全兼容。
--   * 帧长/内容一律取 `#序列化字节`，**不能**用 `msg:ByteSize()`：
--     ByteSize 有缓存且不会因嵌套子消息被修改而失效（实测 #bytes==8 而 ByteSize()==4）。
--
-- 【与 logic/pbwrap.lua 的关系】
--   logic-dev 的 pbwrap 已经解决了上面两条 + 嵌套/repeated 字段赋值规则。
--   本模块**优先委托 pbwrap**，只在它不在 package.path 上时用等价的本地兜底，
--   这样协议层能独立单测，又不重复造轮子。
--
-- 【cmdID ↔ 模块 映射的证据来源】
--   cmdID 常量来自客户端 `GlobalMsgDef_pb`，绑定关系来自**真实调用点**，例如
--     GameController.dec:541  sendMessage(GlobalMsgDef_pb.eCastleMsg, CastlelMsg_pb.eCastleLevelUpCS, ...)
--   => eCastleMsg(3009) 属于 CastlelMsg_pb（注意客户端模块名少一个 e）。
--   名字约定不可靠（Castlel/BeautyContest/Camps/GodBood/Commission/Region 都不按约定），
--   所以这里用显式表 + `pb.verify()` 在运行时拿客户端常量做自校验。
--------------------------------------------------------------------------------

local M = {}

--------------------------------------------------------------------------------
-- 依赖定位：同时兼容两种布局
--   * 入包后：  offline.protocol.pb / offline.logic.pbwrap
--   * 单测：    protocol.pb / logic.pbwrap      （package.path 指向 服务端/）
--------------------------------------------------------------------------------
local function tryRequire(names)
    for _, n in ipairs(names) do
        local ok, mod = pcall(require, n)
        if ok and mod ~= nil then
            return mod, n
        end
    end
    return nil
end

M.tryRequire = tryRequire

-- 客户端 protobuf 实现（真机由 cocos 的 searchPath 命中，单测由 package.path 命中）
local protobuf = tryRequire({ "protobuf" })
M.protobuf = protobuf

-- logic-dev 的封装（可能存在，也可能不在）
local pbwrap = tryRequire({ "logic.pbwrap", "offline.logic.pbwrap" })
M.pbwrap = pbwrap

--------------------------------------------------------------------------------
-- 全部 *_pb 描述符模块（与 assets/src/app/net/pb_lua/ 下 32 个文件一一对应）
--------------------------------------------------------------------------------
M.ALL_MODULES = {
    "AchievementMsg_pb", "BarberMsg_pb", "BattleMsg_pb", "BeautyContestMsg_pb",
    "CampsMsg_pb", "CastlelMsg_pb", "ChargeMsg_pb", "ChatMsg_pb", "ClanMsg_pb",
    "Commission_pb", "DbEntity1_pb", "DbEntity_pb", "ErrCodeDef_pb", "GameMsg_pb",
    "GamePassMsg_pb", "GlobalMsgDef_pb", "GodBoodMsg_pb", "IdxServMsg_pb",
    "LoginMsg_pb", "ManorMsg_pb", "MapMsg_pb", "MapUnlockMsg_pb", "MarryMsg_pb",
    "MercenaryMsg_pb", "PerkMsg_pb", "RecruitMsg_pb", "Region_pb", "ServerMsg_pb",
    "SocialMsg_pb", "TaskMsg_pb", "ThingMsg_pb", "TradeMsg_pb", "WorkSkillMsg_pb",
}

local modCache = {}

--- require 一个 pb 模块并缓存。缺 protobuf 时给出可操作的错误。
function M.load(modName)
    local m = modCache[modName]
    if m ~= nil then
        return m
    end
    if protobuf == nil then
        error("protocol.pb: 无法 require 'protobuf'。" ..
              "真机应由 cocos addSearchPath(\"src/protobuf/\") 命中；" ..
              "单测请先 dofile 测试/logic-env.lua。", 2)
    end
    local ok, mod = pcall(require, modName)
    if not ok then
        error(string.format("protocol.pb: require %q 失败: %s", modName, tostring(mod)), 2)
    end
    modCache[modName] = mod
    return mod
end

--- 批量预载（测试用）。返回 loaded, failed 两个表。
function M.requireAll(list)
    list = list or M.ALL_MODULES
    local loaded, failed = {}, {}
    for _, name in ipairs(list) do
        local ok, mod = pcall(M.load, name)
        if ok then
            loaded[#loaded + 1] = name
        else
            failed[#failed + 1] = { name = name, err = tostring(mod) }
        end
    end
    return loaded, failed
end

--------------------------------------------------------------------------------
-- 消息类判定与构造
--
-- 易踩坑（logic-dev 已踩过）：protobuf.Message(desc) 返回的是**可调用的 table**
--   （protobuf.dec:869-912 `setmetatable({}, _member)` + `_member.__call = _InitMethod`），
-- 不是 function。所以不能只判 type(v)=="function"，否则反向映射表全空。
--------------------------------------------------------------------------------
function M.isMessage(v)
    if type(v) ~= "table" then return false end
    return type(v.SerializePartialToString) == "function"
        or type(v.SerializeToString) == "function"
end

function M.isMessageClass(v)
    if type(v) == "function" then return true end
    if type(v) == "table" and (v.SerializeToString ~= nil or v.SerializePartialToString ~= nil) then
        return true
    end
    return false
end

--- 取消息类（构造函数）。用法：M.class("LoginMsg_pb", "LoginRet")
function M.class(modName, clsName)
    local m = M.load(modName)
    local c = m[clsName]
    if c == nil then
        error(string.format("protocol.pb: %s 里没有消息类 %s", modName, clsName), 2)
    end
    return c
end

--- 新建消息实例
-- 说明：服务端下发的每个 SC 协议几乎都带 `errCode`，客户端 handler 普遍
-- 第一行就是 `if ret.errCode ~= ErrCodeDef_pb.eErrOK then printMsg(...) return end`。
-- lua-protobuf 对"没赋过值"的标量不会写进 wire，解出来就是 nil，于是 nil ~= 0
-- 走进错误分支（甚至像 CreateActorGroupSC 那样直接 `..ret.errCode` 崩掉）。
-- ⚠️ 成功值是 **1**（ErrCodeDef_pb.eErrOK = 1，不是 0）——真机 probe 实测。
--    填 0 会让所有 handler 走错误分支并静默 return（早期"编队帧到了却没生效"
--    就是踩的这个坑）。
-- 这里统一补 1；消息没有 errCode 字段时赋值会抛错，被 pcall 吃掉即可。
function M.new(modName, clsName)
    local msg = M.class(modName, clsName)()
    pcall(function() msg.errCode = M.ERR_OK end)
    return msg
end

--- 协议成功码（对应客户端 ErrCodeDef_pb.eErrOK）
M.ERR_OK = 1

--- 取模块级枚举/常量的值（例如 M.enumValue("LoginMsg_pb", "eLoginReq")）
function M.enumValue(modName, name)
    local m = M.load(modName)
    local v = m[name]
    if v == nil then
        error(string.format("protocol.pb: %s 里没有常量 %s", modName, name), 2)
    end
    return v
end

M.subId = M.enumValue

--------------------------------------------------------------------------------
-- 序列化 / 解析（走安全路径）
--------------------------------------------------------------------------------

--- 序列化为 wire 字节串。
-- 永远用 SerializePartialToString；**返回的是字符串，长度即帧 payload 长度**。
function M.serialize(msg)
    if msg == nil then return "" end
    if type(msg) == "string" then return msg end
    if pbwrap and pbwrap.encode then
        return pbwrap.encode(msg)
    end
    if type(msg.SerializePartialToString) == "function" then
        return msg:SerializePartialToString()
    end
    -- 兜底：某些实现没有 Partial 版本（会走 required 校验，有崩的风险）
    return msg:SerializeToString()
end

--- payload 的真实字节数。**不要用 msg:ByteSize()**（缓存不失效，见文件头）。
function M.size(msg)
    if msg == nil then return 0 end
    if type(msg) == "string" then return #msg end
    return #M.serialize(msg)
end

--- 解析：复用调用方给的实例
function M.parseInto(msg, bytes)
    msg:ParseFromString(bytes or "")
    return msg
end

--- 新建并解析
function M.parse(modName, clsName, bytes)
    return M.parseInto(M.new(modName, clsName), bytes)
end

--------------------------------------------------------------------------------
-- cmdID ↔ 模块 的显式映射（证据见文件头；expect 仅用于自校验）
--------------------------------------------------------------------------------
local CMD_MODULE_EVIDENCE = {
    -- { GlobalMsgDef_pb 里的枚举名, 对应 pb 模块, 期望的 cmdID（自校验用） }
    { "eServerMsg",      "ServerMsg_pb",        1    },
    { "eIdxServMsg",     "IdxServMsg_pb",       1000 },
    { "eLoginMsg",       "LoginMsg_pb",         2000 },
    { "eGameMsg",        "GameMsg_pb",          3000 },
    { "eThingMsg",       "ThingMsg_pb",         3001 },
    { "eBattleMsg",      "BattleMsg_pb",        3002 },
    { "eMapMsg",         "MapMsg_pb",           3003 },
    { "eRecruitMsg",     "RecruitMsg_pb",       3004 },
    { "eTaskMsg",        "TaskMsg_pb",          3005 },
    { "ePerkMsg",        "PerkMsg_pb",          3006 },
    { "eTradeMsg",       "TradeMsg_pb",         3007 },
    { "eMarryMsg",       "MarryMsg_pb",         3008 },
    { "eCastleMsg",      "CastlelMsg_pb",       3009 },  -- 模块名是 Castlel（客户端拼写）
    { "eClanMsg",        "ClanMsg_pb",          3010 },
    { "eWorkSkillMsg",   "WorkSkillMsg_pb",     3011 },
    { "eCommissionMsg",  "Commission_pb",       3012 },  -- 无 Msg 后缀
    { "eGamePassMsg",    "GamePassMsg_pb",      3013 },
    { "eMapUnlockMsg",   "MapUnlockMsg_pb",     3014 },
    { "eManorMsg",       "ManorMsg_pb",         3015 },
    { "eBeautyMsg",      "BeautyContestMsg_pb", 3016 },  -- 名字不一致
    { "eCampMsg",        "CampsMsg_pb",         3017 },  -- 名字不一致
    { "eChatMsg",        "ChatMsg_pb",          3018 },
    { "eGodBloodMsg",    "GodBoodMsg_pb",       3019 },  -- 模块名 GodBood（客户端拼写）
    { "eSocialMsg",      "SocialMsg_pb",        4000 },
    { "eDbeMsg",         "DbEntity_pb",         5000 },  -- 未在调用点实证（实体容器，无 subID 枚举）
    { "eChargeMsg",      "ChargeMsg_pb",        6000 },
    { "eMercenaryMsg",   "MercenaryMsg_pb",     7000 },
    { "eBarberMsg",      "BarberMsg_pb",        7001 },
    { "eAchievementMsg", "AchievementMsg_pb",   7002 },
    { "eRegionMsg",      "Region_pb",           7003 },  -- 无 Msg 后缀
}

M.CMD_MODULE_EVIDENCE = CMD_MODULE_EVIDENCE

M.CMD        = {}     -- [枚举名] = cmdID
M.CMD_NAME   = {}     -- [cmdID]  = 枚举名
M.CMD_MODULE = {}     -- [cmdID]  = pb 模块名
M.buildErrors = {}

--- 建立 cmdID 表。cmdID 的**数值**一律从客户端 GlobalMsgDef_pb 现取，不硬编码；
--  expect 只用来做自校验，不匹配就记进 M.buildErrors（客户端升级后能立刻发现）。
function M.build()
    M.CMD, M.CMD_NAME, M.CMD_MODULE, M.buildErrors = {}, {}, {}, {}
    local g = M.load("GlobalMsgDef_pb")
    for _, row in ipairs(CMD_MODULE_EVIDENCE) do
        local enumName, modName, expect = row[1], row[2], row[3]
        local id = g[enumName]
        if id == nil then
            M.buildErrors[#M.buildErrors + 1] =
                string.format("GlobalMsgDef_pb 里没有 %s", enumName)
        else
            M.CMD[enumName]      = id
            M.CMD_NAME[id]       = enumName
            M.CMD_MODULE[id]     = modName
            if expect ~= nil and id ~= expect then
                M.buildErrors[#M.buildErrors + 1] =
                    string.format("%s = %s，但证据表记为 %s（客户端可能已改协议）",
                        enumName, tostring(id), tostring(expect))
            end
        end
    end
    M.built = true
    return M
end

local function ensureBuilt()
    if not M.built then M.build() end
end

--- 取 cmdID（不硬编码数字）：M.cmdId("eLoginMsg")
function M.cmdId(enumName)
    ensureBuilt()
    local v = M.CMD[enumName]
    if v == nil then
        error("protocol.pb: 未知 cmdID 枚举 " .. tostring(enumName), 2)
    end
    return v
end

--- cmdID -> 模块名
function M.moduleForCmd(cmdID)
    ensureBuilt()
    return M.CMD_MODULE[cmdID]
end

--------------------------------------------------------------------------------
-- （cmdID, subID） -> 消息类名
--
-- 【两条路径，优先权威来源】
--   1. **classmap.lua（权威）**：由 protocol/gen_classmap.py 从客户端真实调用点抽取，
--      例如 GameController.dec:82
--          local request = LoginMsg_pb.LoginReq()
--          self:sendMessage(GlobalMsgDef_pb.eLoginMsg, LoginMsg_pb.eLoginReq, request)
--      => (2000, eLoginReq) 的类就是 LoginMsg_pb.LoginReq。
--      为什么必须这样：客户端 subID 常量名与类名**并不一致**，实测 860 个 e* 常量里
--      有 369 个（43%）按「e + 类名」猜不出来，且猜错**不报错**，只会静默解析出
--      全默认值的消息。反例（均来自 classmap 实证）：
--          eRestCSC(1065)            -> UserRestCSC        （不是 RestCSC）
--          eCreateActorGroupCSC(1020)-> CreateActorGroupCS  （不是 ...CSC）
--          eCreateUserSC(1000)       -> CreateUserMsgSC     （响应方向）
--          eBarberSetDescentCSC(1002)-> SetBarberDescentCS
--          eSubmitResCS(MapMsg,1008) -> GamePassMsg_pb.GamePassSubmitTaskCS
--                                      （客户端跨模块发送，映射必须照抄调用点）
--   2. **命名约定反向扫描（兜底）**：模块表里 `eXxx = N` 且 `mod.Xxx` 是消息类。
--      仅用于 classmap 未覆盖的 (cmdID, subID)（例如客户端新增的消息），
--      命中时会在 M.classNameSource 里标注 "convention"，便于发现偏差。
--------------------------------------------------------------------------------
local classmapRows = nil
local classmapIndex = nil          -- ["cmdEnum/subEnum"] = { mod=, cls=, src= }
local classmapByNum = nil          -- [cmdID] = { [subID] = {mod=,cls=,src=} }

local function loadClassmap()
    if classmapRows ~= nil then return classmapRows end
    local rows = tryRequire({ "protocol.classmap", "offline.protocol.classmap" })
    classmapRows = rows or false
    classmapIndex, classmapByNum = {}, {}
    M.classmapBroken = {}
    if rows then
        for _, r in ipairs(rows) do
            classmapIndex[r.cmd .. "/" .. r.sub] = r
        end
        -- 客户端 bug 导致的不可用发包点（gen_classmap.py 校验时归入 BROKEN）
        if type(rows.BROKEN) == "table" then
            M.classmapBroken = rows.BROKEN
        end
        -- 数字索引要等 build() 之后才能建（需要 GlobalMsgDef_pb 的常量）
    end
    return classmapRows
end

local classmapBuilt = false

-- 【易错点】subID 常量住在**枚举所属模块**，不一定是对象所属模块。
-- 例：eSubmitResCS 定义在 MapMsg_pb（cmdID=eMapMsg 的模块），
--     但它携带的对象是 GamePassMsg_pb.GamePassSubmitTaskCS（客户端跨模块发送）。
-- 所以查常量要用 CMD_MODULE[cmdID]，查类名才用 classmap 行里的 mod。
local function buildClassmapByNum()
    if classmapBuilt then return end
    classmapBuilt = true
    local rows = loadClassmap()
    if not rows then return end
    ensureBuilt()
    for _, r in ipairs(rows) do
        local cmdID = M.CMD[r.cmd]
        if cmdID then
            -- 常量所在模块：优先 cmdID 的归属模块，退回行里记录的模块
            local enumModName = M.CMD_MODULE[cmdID] or r.mod
            local okE, enumMod = pcall(M.load, enumModName)
            local okC, clsMod = pcall(M.load, r.mod)
            if okE and type(enumMod) == "table" then
                local subID = enumMod[r.sub]
                if type(subID) ~= "number" and okC and type(clsMod) == "table" then
                    subID = clsMod[r.sub]      -- 兜底：某些常量也可能定义在对象模块
                end
                if type(subID) == "number" then
                    classmapByNum[cmdID] = classmapByNum[cmdID] or {}
                    if classmapByNum[cmdID][subID] == nil then
                        classmapByNum[cmdID][subID] = {
                            mod = r.mod, cls = r.cls, src = r.src, subConst = r.sub,
                        }
                    elseif classmapByNum[cmdID][subID].cls ~= r.cls then
                        M.classmapWarnings[#M.classmapWarnings + 1] =
                            string.format("同一 (cmd,sub) 抽到两个类名: %s vs %s (%s / %s)",
                                classmapByNum[cmdID][subID].cls, r.cls,
                                classmapByNum[cmdID][subID].src, r.src)
                    end
                else
                    M.classmapWarnings[#M.classmapWarnings + 1] =
                        string.format("classmap: %s 里没有常量 %s (%s)", enumModName, r.sub, r.src)
                end
            else
                M.classmapWarnings[#M.classmapWarnings + 1] =
                    string.format("classmap: 无法加载 %s (%s)", enumModName, r.src)
            end
        end
    end
end

M.classmapWarnings = {}
M.classNameSource = nil            -- 上一次 classNameFor 的来源：classmap | convention

local subMapCache = {}             -- [modName] = { [subID] = className }

local function buildSubMap(modName)
    local rev = {}
    local m = M.load(modName)
    for k, v in pairs(m) do
        if type(k) == "string" and type(v) == "number" and k:sub(1, 1) == "e" then
            local cand = k:sub(2)                      -- eLoginReq -> LoginReq
            if M.isMessageClass(m[cand]) then
                rev[v] = cand
            end
        end
    end
    return rev
end

function M.clearCache()
    subMapCache = {}
    classmapRows, classmapIndex, classmapByNum = nil, nil, nil
    classmapBuilt = false
    M.classmapWarnings = {}
    M.built = false
end

--- classmap 统计（诊断用）
-- @return total(number) 索引条数, byNum(number) 成功解析出数字的条数,
--         warnings(table), broken(table) 客户端 bug 导致的不可用发包点
function M.classmapStats()
    loadClassmap()
    local total = 0
    if classmapRows then total = #classmapRows end
    buildClassmapByNum()
    local byNum = 0
    for _, subs in pairs(classmapByNum or {}) do
        for _ in pairs(subs) do byNum = byNum + 1 end
    end
    return total, byNum, M.classmapWarnings, M.classmapBroken
end

--- 按**名字**查映射（对号段变动免疫）：M.classmapByName("eLoginMsg", "eLoginReq")
-- @return { cmd=, sub=, enumMod=, mod=, cls=, src= } | nil
function M.classmapByName(cmdEnum, subEnum)
    loadClassmap()
    return classmapIndex and classmapIndex[cmdEnum .. "/" .. subEnum] or nil
end

--- @param className string|nil, modName string|nil
function M.classNameFor(cmdID, subID)
    ensureBuilt()

    -- 1) 权威：classmap（来自客户端真实调用点）
    buildClassmapByNum()
    local hit = classmapByNum and classmapByNum[cmdID] and classmapByNum[cmdID][subID]
    if hit then
        M.classNameSource = "classmap"
        return hit.cls, hit.mod
    end

    -- 2) 兜底：命名约定反向扫描
    local modName = M.CMD_MODULE[cmdID]
    if not modName then return nil, nil end
    local rev = subMapCache[modName]
    if rev == nil then
        local ok, r = pcall(buildSubMap, modName)
        rev = ok and r or {}
        subMapCache[modName] = rev
    end
    if rev[subID] then
        M.classNameSource = "convention"
    end
    return rev[subID], modName
end

--- @return 消息类|nil, modName|nil
function M.classFor(cmdID, subID)
    local clsName, modName = M.classNameFor(cmdID, subID)
    if not clsName then return nil, modName end
    local ok, cls = pcall(M.class, modName, clsName)
    if not ok then return nil, modName end
    return cls, modName, clsName
end

--- 解析一帧 payload 成请求/响应消息对象。
-- @return msg|nil, err|nil
function M.parseFrame(cmdID, subID, rawData)
    local cls, modName, clsName = M.classFor(cmdID, subID)
    if not cls then
        return nil, string.format("未知消息 cmd=%s sub=%s (模块 %s)",
            tostring(cmdID), tostring(subID), tostring(modName))
    end
    local ok, msg = pcall(function()
        return M.parseInto(cls(), rawData or "")
    end)
    if not ok then
        return nil, string.format("%s.%s 解析失败: %s", modName, clsName, tostring(msg))
    end
    return msg
end

--------------------------------------------------------------------------------
-- 诊断：检查「e + 类名」这条命名约定在每个模块里是否成立
--
-- 为什么需要它：约定**并非处处成立**。已证实例：
--   ThingMsg_pb 的 subID 常量是 `eCreateUserSC`(=1000)，但消息类叫 `CreateUserMsgSC`
--   → 反向扫描按约定会去找 `CreateUserSC`，找不到。
-- 请求方向约定基本成立（XxxReq/XxxCS/XxxCSC 与类名同形），响应方向有个别不一致。
-- 本函数把全部不一致枚举出来，供 M.CLASS_ALIASES 与回归测试使用。
--
-- @return report { checked=, matched=, mismatches={ {mod=,const=,value=,cand=}, ... } }
--------------------------------------------------------------------------------
function M.diagnoseClassMap()
    local report = { checked = 0, matched = 0, mismatches = {} }
    for _, modName in ipairs(M.ALL_MODULES) do
        local ok, m = pcall(M.load, modName)
        if ok and type(m) == "table" then
            for k, v in pairs(m) do
                if type(k) == "string" and k:sub(1, 1) == "e" and type(v) == "number" then
                    report.checked = report.checked + 1
                    local cand = k:sub(2)
                    if M.isMessageClass(m[cand]) then
                        report.matched = report.matched + 1
                    else
                        report.mismatches[#report.mismatches + 1] = {
                            mod = modName, const = k, value = v, cand = cand,
                        }
                    end
                end
            end
        end
    end
    table.sort(report.mismatches, function(a, b)
        if a.mod ~= b.mod then return a.mod < b.mod end
        return a.const < b.const
    end)
    return report
end

--- 调试用：把 (cmdID, subID) 渲染成可读名
-- 来源标注：classmap=权威（客户端调用点抽取）；convention=命名约定兜底（不可靠，需人工确认）
function M.describe(cmdID, subID)
    local clsName, modName = M.classNameFor(cmdID, subID)
    local src = M.classNameSource
    local cmdName = M.CMD_NAME[cmdID] or ("cmd#" .. tostring(cmdID))
    if clsName then
        local tag = (src == "convention") and "?" or ""
        return string.format("%s.%s%s(%s/%s)", modName, clsName, tag,
            tostring(cmdID), tostring(subID))
    end
    return string.format("%s(%s/%s)<未登记>", cmdName, tostring(cmdID), tostring(subID))
end

--------------------------------------------------------------------------------
-- 自校验：显式映射表 vs 客户端真实常量
-- @return ok boolean, report table { cmdErrors=, missingModules=, checked= }
--------------------------------------------------------------------------------
function M.verify()
    M.build()
    local report = {
        cmdErrors      = M.buildErrors,
        missingModules = {},
        checked        = 0,
    }
    for _, row in ipairs(CMD_MODULE_EVIDENCE) do
        local modName = row[2]
        report.checked = report.checked + 1
        local ok = pcall(M.load, modName)
        if not ok then
            report.missingModules[#report.missingModules + 1] = modName
        end
    end
    local ok = (#report.cmdErrors == 0) and (#report.missingModules == 0)
    return ok, report
end

return M
