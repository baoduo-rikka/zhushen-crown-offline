--------------------------------------------------------------------------------
-- pbwrap.lua —— protobuf 消息构造/序列化薄封装（logic 层专用）
--
-- 为什么不让逻辑层直接写 `LoginMsg_pb.LoginRet()`：
--   1. **必须用 SerializePartialToString，不能用 SerializeToString。**
--      客户端自带的 protobuf.dec 有个上游 bug：
--        protobuf.dec:748-752  FindInitializationErrors 里写的是
--            errors.append(field.name)          -- errors 是 `local errors = {}`
--        普通 Lua 表没有 append 方法 → 只要有任何 required 字段没赋值，
--        SerializeToString 就会 `attempt to call field 'append' (a nil value)` 崩掉。
--        （证据链：protobuf.dec:617-623 SerializeToString → IsInitialized(618)
--          → FindInitializationErrors(620) → 748-752 errors.append）
--      而 protobuf.dec:661 的 SerializePartialToString 不做 required 校验，是安全路径。
--      **客户端解析（ParseFromString）不做 required 校验**（protobuf.dec:700-703
--      只是 Clear + merge），所以服务端用 Partial 序列化，客户端照样能正确解析。
--   2. 集中处理嵌套消息字段的构造（见 M.nested）。
--   3. 集中处理 repeated **稠密数组**要求（见 M.dense）。
--
-- 注意：本模块不依赖 proto-dev 的 protocol/pb.lua，直接复用客户端
-- protobuf + pb_lua 描述符表，因此在协议层未就绪时也能独立单测。
--------------------------------------------------------------------------------

local M = {}

local protobuf = require "protobuf"

--------------------------------------------------------------------------------
-- 模块缓存
--------------------------------------------------------------------------------
local mod_cache = {}

-- 取 `XxxMsg_pb` 模块表（里面有消息类 + eXxxReq/subID 常量 + 枚举）
-- @param name string  例如 "LoginMsg_pb"
function M.mod(name)
    local cached = mod_cache[name]
    if cached == nil then
        cached = require(name)
        mod_cache[name] = cached
    end
    return cached
end

-- 取消息类（构造函数）
-- @param modName string  "LoginMsg_pb"
-- @param clsName string  "LoginRet"
function M.cls(modName, clsName)
    local m = M.mod(modName)
    local c = m[clsName]
    if c == nil then
        error(string.format("pbwrap: %s 里没有消息类 %s", modName, clsName))
    end
    return c
end

-- 新建消息实例
function M.new(modName, clsName)
    return M.cls(modName, clsName)()
end

--------------------------------------------------------------------------------
-- 序列化
--------------------------------------------------------------------------------

-- 序列化为 wire 字节串。**永远走 SerializePartialToString**（见文件头说明）。
function M.encode(msg)
    if msg == nil then return "" end
    if type(msg) == "string" then return msg end
    if msg.SerializePartialToString then
        return msg:SerializePartialToString()
    end
    -- 兜底：某些实现没有 Partial 版本，退化为 SerializeToString 并显式报告
    return msg:SerializeToString()
end

-- 从字节串解析（复用调用方给的实例，避免重复 new）
function M.decodeInto(msg, bytes)
    msg:ParseFromString(bytes or "")
    return msg
end

-- 新建并解析
function M.decode(modName, clsName, bytes)
    local msg = M.new(modName, clsName)
    return M.decodeInto(msg, bytes)
end

-- 字节长度（走 ByteSize，避免再序列化一次）
function M.size(msg)
    if msg == nil then return 0 end
    return msg:ByteSize()
end

--------------------------------------------------------------------------------
-- 赋值助手
--------------------------------------------------------------------------------

-- 给消息的多个字段赋值：M.set(msg, { errCode = 1, errDescription = "" })
-- 值里出现 nil 的键会被跳过。
function M.set(msg, tbl)
    for k, v in pairs(tbl or {}) do
        if v ~= nil then msg[k] = v end
    end
    return msg
end

-- 取嵌套消息字段（只能这样取，不能整体赋值）。
--
-- 【硬性规则，已在客户端 protobuf 实现里核实】
--   * 非 repeated 的 composite(message) 字段：
--       getter 懒创建子消息（protobuf.dec:354-365）
--       setter **恒定报错**：protobuf.dec:367-370
--           error('Assignment not allowed to composite field' .. name .. '...')
--       => 正确写法只有一种：`local qi = ret.qInfo; qi.userId = 1`
--          写成 `ret.qInfo = QueueInfo()` 会直接抛错。
--   * repeated 字段：
--       setter **恒定报错**：protobuf.dec:349-352
--           error('Assignment not allowed to repeated field "' .. name .. '"...')
--       => 只能 `obj.field:append(v)` / `obj.field:remove(i)`
--          写成 `obj.field = {1,2}` 会直接抛错。
--   * 只有非 repeated 的标量字段可以赋值（protobuf.dec:373-390，带 type_checker 校验）。
function M.nested(parent, fieldName)
    local child = parent[fieldName]
    if child == nil then
        error("pbwrap.nested: 字段 " .. tostring(fieldName) ..
              " 不是消息字段（getter 未返回消息对象）")
    end
    return child
end

-- repeated scalar 字段：把 lua 数组整体赋进去。
-- protoc-gen-lua 的 repeated 字段是 RepeatedScalarFieldContainer，支持
-- `obj:append(v)`（containers.dec:47-53）与 `#obj`；**不支持整体赋值**，
-- 所以这里逐个 append。
-- 证据：containers.dec:47 `append = function(self, value) ... end`
function M.fillRepeated(msg, fieldName, values)
    local container = msg[fieldName]
    if container == nil then
        error("pbwrap.fillRepeated: 字段不是 repeated: " .. tostring(fieldName))
    end
    -- 先清空（容器有 remove，但反复 remove(1) 是 O(n^2)；这里直接逐个覆盖）
    for i = #container, 1, -1 do container:remove(i) end
    for _, v in ipairs(values or {}) do
        container:append(v)
    end
    return container
end

--------------------------------------------------------------------------------
-- 稠密数组：把 [propId] = value 稀疏表压成 repeated 能用的稠密数组
--------------------------------------------------------------------------------
-- createUser / createActor 的 repeated 字段是**按下标隐式映射到 propId** 的：
--   thingfactory.dec:117-119  for i, v in ipairs(ret.userProps) do
--                                 user:setProp(ThingPropID.USER_PROP_USERID + i - 1, v)
--   thingfactory.dec:152-154  for i, v in ipairs(ret.creatureProps) do
--                                 actor:setProp(ThingPropID.CREATURE_PROP_MIN + i, v)
--   thingfactory.dec:155-157  for i, v in ipairs(ret.actorProps) do
--                                 actor:setProp(ThingPropID.ACTOR_PROP_MIN + i, v)
-- 而且用的是 `ipairs` —— **遇到第一个 nil 就停**，所以数组必须从 1 连续到最高位。
--
-- @param sparse table   [propId] = value
-- @param base   number  映射基准：index = propId - base
-- @param minProp number 起始 propId（含）
-- @param maxProp number 结束 propId（含）；只发到「已出现的最大 propId」
-- @return array 稠密数组，array[propId - base] = value
function M.dense(sparse, base, minProp, maxProp)
    sparse = sparse or {}
    -- 找出需要发送到的最高 propId
    local hi = minProp - 1
    for id, v in pairs(sparse) do
        if type(id) == "number" and id >= minProp and v ~= nil then
            if id > hi then hi = id end
        end
    end
    if maxProp and hi > maxProp then hi = maxProp end
    local out = {}
    for id = minProp, hi do
        out[id - base] = sparse[id] or 0
    end
    return out
end

--------------------------------------------------------------------------------
-- 便捷：取枚举值（不硬编码数字）
--------------------------------------------------------------------------------
-- @param modName string  "ErrCodeDef_pb"
-- @param enumName string "eErrOK"   —— 模块级枚举常量
function M.enumValue(modName, enumName)
    local m = M.mod(modName)
    local v = m[enumName]
    if v == nil then
        error(string.format("pbwrap: %s 里没有枚举常量 %s", modName, enumName))
    end
    return v
end

-- 取 subID 常量
M.subId = M.enumValue

return M
