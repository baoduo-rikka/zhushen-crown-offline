--------------------------------------------------------------------------------
-- store.lua —— 离线存档读写（契约 §4.3）
--
-- 落盘：FileSystem.saveDir .. "offline_save.json"
-- 序列化：优先 cjson（真机客户端自带），测试环境由 logic-env.lua 注入等价实现。
--
-- 契约要求的最小 API：
--   Store.load()      -> table    从磁盘读入；不存在则返回新档
--   Store.save(tbl)   -> bool     写盘
--   Store.path()      -> string   存档绝对路径
--
-- 附加 API（方便逻辑层）：
--   Store.newGame()   -> table    全新存档（不落盘）
--   Store.current()   -> table    进程内当前存档（懒加载）
--   Store.commit()    -> bool     把 current() 落盘
--   Store.reset()                丢弃内存存档
--------------------------------------------------------------------------------

local M = {}

M.VERSION = 1
M.FILENAME = "offline_save.json"

--------------------------------------------------------------------------------
-- JSON 适配：兼容 cjson 的两种用法（encode/decode 与 模块可调用）
--------------------------------------------------------------------------------
local json_ok, json = pcall(require, "cjson")
if not json_ok or type(json) ~= "table" then
    local ok2, json2 = pcall(require, "json")
    if ok2 then json = json2 end
end

local function json_encode(t)
    if type(json) == "table" and json.encode then
        local ok, s = pcall(json.encode, t)
        if ok and type(s) == "string" then return s end
        -- 稀疏表就是走这条：cjson 抛错后回落纯 Lua 编码器，别再静默吞掉
        print("[STOREDBG] cjson 编码失败，回落纯 Lua 编码器: " .. tostring(s))
    end
    return M.encode(t)
end

local function json_decode(s)
    if type(json) == "table" and json.decode then return json.decode(s) end
    error("store: 找不到可用的 JSON 解码器（cjson/json）")
end

--------------------------------------------------------------------------------
-- 纯 Lua JSON 编码（cjson 的兜底）
--
-- 真机 cjson 对稀疏数组直接抛错：`Cannot serialise table: excessively sparse array`。
-- 而我们的存档天生稀疏 —— datas[31]=999、props[242]=...、actors[uid]=... 全是稀疏表，
-- 于是每次落盘都在 pcall 里静默失败：表现是「改名/买货都正常，重启全丢，
-- files/save/ 空着」，日志里还看不到任何报错。这个编码器只依赖标准库：
-- 连续整数键（从 1 开始、不缺项）才编成数组，其余一律编成对象、
-- 键写成字符串，load 时由 restoreNumericKeys 再转回数字。
--------------------------------------------------------------------------------
local function json_escape(s)
    return (s:gsub('[%c"\\]', function(c)
        if c == '"' then return '\\"' end
        if c == '\\' then return '\\\\' end
        if c == '\n' then return '\\n' end
        if c == '\r' then return '\\r' end
        if c == '\t' then return '\\t' end
        return string.format('\\u%04x', c:byte())
    end))
end

local function is_dense_array(t)
    local n = 0
    for k in pairs(t) do
        if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then return false end
        n = n + 1
    end
    for i = 1, n do
        if t[i] == nil then return false end
    end
    return true, n
end

local encode_value
local function encode_table(t, out)
    -- 空表一律当对象：Lua 里 {} 既可能是空数组也可能是空 map，
    -- 编码成 {} 解码回来还是空表，语义无损；编码成 [] 反而会让
    -- 「空道具表」「空佣兵表」在下游误判成数组。
    if next(t) == nil then
        out[#out + 1] = "{}"
        return
    end
    local dense, n = is_dense_array(t)
    if dense then
        out[#out + 1] = "["
        for i = 1, n do
            if i > 1 then out[#out + 1] = "," end
            encode_value(t[i], out)
        end
        out[#out + 1] = "]"
        return
    end
    local keys = {}
    for k in pairs(t) do keys[#keys + 1] = k end
    table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
    out[#out + 1] = "{"
    local first = true
    for _, k in ipairs(keys) do
        local v = t[k]
        if v ~= nil then
            if not first then out[#out + 1] = "," end
            first = false
            out[#out + 1] = '"' .. json_escape(tostring(k)) .. '":'
            encode_value(v, out)
        end
    end
    out[#out + 1] = "}"
end

encode_value = function(v, out)
    local tv = type(v)
    if v == nil then
        out[#out + 1] = "null"
    elseif tv == "boolean" then
        out[#out + 1] = v and "true" or "false"
    elseif tv == "number" then
        if v ~= v or v == math.huge or v == -math.huge then
            out[#out + 1] = "null"
        elseif v == math.floor(v) and math.abs(v) < 9e15 then
            out[#out + 1] = string.format("%d", v)
        else
            out[#out + 1] = string.format("%.14g", v)
        end
    elseif tv == "string" then
        out[#out + 1] = '"' .. json_escape(v) .. '"'
    elseif tv == "table" then
        encode_table(v, out)
    else
        out[#out + 1] = "null"
    end
end

function M.encode(t)
    local out = {}
    encode_value(t, out)
    return table.concat(out)
end

function M.decode(s)
    return json_decode(s)
end

--------------------------------------------------------------------------------
-- 路径
--------------------------------------------------------------------------------

-- FileSystem 在真机由 loader/FileSystem 提供；测试环境由 logic-env.lua 提供桩。
local function save_dir()
    local fs = rawget(_G, "FileSystem")
    if fs then
        local d = fs.saveDir or fs.writablePath
        if not d and fs.getWritablePath then d = fs.getWritablePath() end
        if d then return d end
    end
    local cc = rawget(_G, "cc")
    if cc and cc.FileUtils then
        local ok, utils = pcall(function() return cc.FileUtils:getInstance() end)
        if ok and utils and utils.getWritablePath then return utils:getWritablePath() end
    end
    -- 兜底：当前目录（测试环境）
    return "./"
end

local function join(dir, name)
    if dir:sub(-1) == "/" or dir:sub(-1) == "\\" then return dir .. name end
    return dir .. "/" .. name
end

function M.path()
    return join(save_dir(), M.FILENAME)
end

--------------------------------------------------------------------------------
-- 底层文件 IO：真机上 FileSystem 可能只有 writeFile/readFile；
-- 纯 Lua 环境下用 io。两条路都试，谁成谁赢。
--------------------------------------------------------------------------------

local function write_file(path, data)
    local fs = rawget(_G, "FileSystem")
    if fs and fs.writeFile then
        local ok = pcall(fs.writeFile, path, data)
        if ok then return true end
    end
    local f = io.open(path, "wb")
    if not f then return false end
    f:write(data)
    f:close()
    return true
end

local function read_file(path)
    local fs = rawget(_G, "FileSystem")
    if fs and fs.readFile then
        local ok, data = pcall(fs.readFile, path)
        if ok and data then return data end
    end
    local f = io.open(path, "rb")
    if not f then return nil end
    local data = f:read("*a")
    f:close()
    return data
end

local function file_exists(path)
    local fs = rawget(_G, "FileSystem")
    if fs and fs.isFileExist then
        local ok, v = pcall(fs.isFileExist, path)
        if ok and v then return true end
    end
    local f = io.open(path, "rb")
    if f then f:close() return true end
    return false
end

--------------------------------------------------------------------------------
-- 新档
--------------------------------------------------------------------------------

-- 契约 §4.3 的结构。可扩展，但保留这些键。
function M.newGame()
    return {
        version = M.VERSION,
        -- 账号：LoginRet.qInfo 用
        account = {
            userId = 1,
            token = "offline",
            name = "player",
            serverId = 1,
        },
        -- 顶层玩家资源（User 实体的道具镜像，propId -> value）
        user = {
            uid = 0,          -- User 实体 uid（存档里 0 表示尚未分配）
            silver = 50000,   -- 离线版起步资金：酒馆雇人、商店买东西都要钱，
                              -- 原版靠新手礼包/任务奖励发放，离线补齐
            crystal = 500,
            level = 1,
            monthCard = 0,
            worldTime = 25,   -- 见 ThingPropID.USER_PROP_TIME=248；
                              -- 【必须 >= 19】CityConfig 里武器商店/防具商店的
                              -- startMonth 是 19（如布克城 weaponshop startMonth=19），
                              -- worldTime=1 时 getCurEntry() 全部命中不到 ⇒ 城市里
                              -- 只剩酒馆/转职两个按钮（真机实测）。月数在 world.lua
                              -- 里随推演增长，25 是"已经开服两年多"的正常状态。
            name = "player",
            props = {},       -- [ThingPropID] = value，权威副本
        },
        actors = {},          -- [uid] = { uid, name, cfgId, props={}, isRole=bool }
        -- 玩家自建队伍组（logic.thing.setActorGroup 写入，登录后补发 CreateActorGroupSC）
        --   [groupId] = { name = "", actors = { uid, ... } }
        --   groupId 17 = 候补教师队列（学校/历练选教师用；空则弹「没有符合条件的教师」）
        actorGroups = {},
        things = {},          -- [uid] = { ... }  物品/装备实例
        maps = {},
        tasks = {},
        -- DataPart 的键值（key = DataPropID，见 app/thing/DataPropID.luac）
        --   31 DATA_DAILY_LEFT_MONTH_U_D：今天还能推进的游戏内月份
        --      ⇒ 客户端 MapPart:canMove 用它判断体力：<=0 就弹
        --        「今日可推进的月份数到达上限，暂时无法进入战斗」，地图点了没反应。
        --   30 DATA_DAILY_TIME_U_D：日常刷新时间（凌晨 5 点口径，这里给固定值）
        --   注意 43 DATA_TIME_MAP_ID_U_D 是「时空之门所在地图点」，不是 mapId！
        --   发 1 会让 dataPart:getTimeMapId 去 MapConfig:getByPoint(1) 拿到 nil 然后崩：
        --   [string "app/thing/part/dataPart.luac"]:78: attempt to index local 'mapCfg'
        --   （崩在 listener(dataarrive) 里，会连带掐断整条收包链，地图就停在加载转圈）
        datas = {
            [30] = 5,
            [31] = 999,
        },
        -- 建角色流程中的“临时血统角色”：roledescent 返回 uid，玩家点确定后才落成正式角色
        pending = {
            descentUid = 0,   -- 最近一次 eDescentRet 返回的 uid（>0 时 LoginGameRet.actorUid 用它）
            roleName = "",
        },
        role = {
            uid = 0,          -- 正式角色 uid；0 = 还没建角色
            created = false,
        },
        nextUid = {
            actor = 1,
            thing = 1,
            -- 注意：0 保留为“无”，分配器从 1 开始
        },
        -- 资源（key = resourcesID）：{ [14] = { value=, gen=, lastYear=, curYear= } }
        -- 具体数值由 logic/thing.lua 的 ensureResources 按 const.OFFLINE.startResources 垫底，
        -- 这里只建表，保证 ResourcePartSC 一定有一张可遍历的表。
        resources = {},
    }
end

--------------------------------------------------------------------------------
-- 分配 uid
--------------------------------------------------------------------------------

-- 全实体共用**同一条 uid 序列**（user / actor / thing 都进一个 uid 空间）。
--
-- 为什么要共用：客户端 ThingTable 只有一张表 things_[uid]，见
--   app/thing/thing.dec:20 function ThingTable:getThing(uid) return self.things_[uid] end
--   app/thing/thing.dec:25 function ThingTable:addThing(t) self.things_[t.uid_] = t end
-- 而 ThingFactory:createActor(ret) 的第一步就是
--   app/thing/thingfactory.dec:130 local actor = GameApp.thingTable_:getThing(ret.uid)
-- 如果 user.uid == actor.uid（曾经 user=1、actor=1 撞车），createActor 会拿到
-- **User 对象**，随后 :146 actor:setName(...) / CreateRoleWnd:237
-- actor:getPhotoRetain() 全部 nil 报错。
function M.allocUid(store, kind)
    store.nextUid = store.nextUid or {}
    local actors = store.actors or {}
    local things = store.things or {}
    local userUid = (store.user and store.user.uid) or 0
    local n = store.nextUid.thing or 1
    -- 跳过已占用（防止旧存档或手填 uid 撞车）
    while actors[n] or things[n] or n == userUid or n == 0 do n = n + 1 end
    store.nextUid.thing = n + 1
    -- 兼容旧字段：actor 只是别名，不再独立计数
    store.nextUid.actor = store.nextUid.thing
    return n
end

--------------------------------------------------------------------------------
-- JSON 数字键还原
--
-- 坑：存档里 actors / things / props 都是**数字键的稀疏表**（[uid]=..., [propId]=...）。
-- JSON 的对象键只能是字符串，所以 cjson.encode({[7]={...}}) 产出 {"7":{...}}，
-- decode 回来键变成字符串 "7"，于是 store.actors[7] 取不到（nil）。
-- 既然后果是静默丢档，这里在 load 时统一把「纯数字字符串键」还原成数字键。
-- 在线的真实存档结构里没有「合法且必须保持字符串的全数字键」，所以这个还原是安全的。
--------------------------------------------------------------------------------
local function restoreNumericKeys(tbl, depth)
    if type(tbl) ~= "table" then return tbl end
    depth = (depth or 0) + 1
    if depth > 16 then return tbl end        -- 防御异常深的嵌套
    local fixes = nil
    for k, v in pairs(tbl) do
        if type(k) == "string" and k:match("^%d+$") then
            fixes = fixes or {}
            fixes[#fixes + 1] = k
        end
        if type(v) == "table" then
            restoreNumericKeys(v, depth)
        end
    end
    if fixes then
        for _, k in ipairs(fixes) do
            tbl[tonumber(k)] = tbl[k]
            tbl[k] = nil
        end
    end
    return tbl
end

M.restoreNumericKeys = restoreNumericKeys

--------------------------------------------------------------------------------
-- load / save
--------------------------------------------------------------------------------

function M.load()
    local p = M.path()
    if not file_exists(p) then
        return M.newGame()
    end
    local data = read_file(p)
    if not data or data == "" then
        return M.newGame()
    end
    local ok, tbl = pcall(json_decode, data)
    if not ok or type(tbl) ~= "table" then
        -- 存档损坏：不静默吞掉，返回新档但记录原因
        if _G.print then print("[store] 存档解析失败，改用新档: " .. tostring(tbl)) end
        return M.newGame()
    end
    restoreNumericKeys(tbl, 0)
    tbl = M.migrate(tbl)
    return tbl
end

function M.save(tbl)
    if type(tbl) ~= "table" then
        print("[STOREDBG] save 收到非表参数: " .. type(tbl))
        return false
    end
    local okE, data = pcall(json_encode, tbl)
    if not okE then
        print("[STOREDBG] 存档编码失败: " .. tostring(data))
        return false
    end
    local okW = write_file(M.path(), data)
    if not okW then
        print("[STOREDBG] 存档写入失败: " .. M.path())
    end
    return okW
end

-- 版本迁移钩子（当前只有 v1）
function M.migrate(tbl)
    tbl.version = tbl.version or M.VERSION
    if not tbl.nextUid then tbl.nextUid = { actor = 1, thing = 1 } end
    if not tbl.actors then tbl.actors = {} end
    if type(tbl.actorGroups) ~= "table" then tbl.actorGroups = {} end
    if not tbl.things then tbl.things = {} end
    if not tbl.pending then tbl.pending = { descentUid = 0, roleName = "" } end
    if not tbl.role then tbl.role = { uid = 0, created = false } end
    if not tbl.user then tbl.user = {} end
    if not tbl.account then tbl.account = { userId = 1, token = "offline" } end
    -- 旧存档补 DataPart 基准值：没有 key31（每日剩余月份）时地图点了会弹「月份上限」
    if type(tbl.datas) ~= "table" then tbl.datas = {} end
    if (tbl.datas[31] or 0) <= 0 then tbl.datas[31] = 999 end
    -- 老存档里可能残留 43=1（曾误当 mapId 用），必须清掉否则开图崩
    tbl.datas[43] = nil
    -- 老存档没有资源表：补空表，数值由 logic/thing.lua 的 ensureResources 垫底
    if type(tbl.resources) ~= "table" then tbl.resources = {} end
    -- 角色补 ACTOR_PROP_ACTORID(140) = uid。
    -- 【为什么】客户端凡是「按 actorId 索引」的地方都吃这个属性：
    --   · 训练所选人：PracticeView.dec:401 过滤后把 actorId 塞进列表，
    --     NurseryCtrl.dec:410 存进 teacherListData_ 发给服务端；
    --   · 教师格子回显：NurseryCtrl.dec:25 getActorByDbID(value)；
    --   · 编队格子 UnitActorPageView / 头像缓存 ActorPhotoCache.dec:118。
    -- 老存档里这个属性是空的（早期建档没写），于是选人列表点谁都是 0，
    -- 服务端按 0 当「清空」处理 —— 表现为「选了人但格子不显示」。
    for uid, a in pairs(tbl.actors or {}) do
        if type(a) == "table" then
            a.props = a.props or {}
            local dbid = tonumber(a.props[140]) or 0
            if dbid <= 0 then a.props[140] = tonumber(uid) or uid end
        end
    end
    return tbl
end

--------------------------------------------------------------------------------
-- 进程内当前存档
--------------------------------------------------------------------------------

local current_ = nil

function M.current()
    if not current_ then current_ = M.load() end
    return current_
end

function M.setCurrent(tbl)
    current_ = tbl
    return current_
end

function M.commit()
    return M.save(M.current())
end

function M.reset()
    current_ = nil
end

-- 开新档并落盘
function M.createNewGame()
    current_ = M.newGame()
    M.save(current_)
    return current_
end

return M
