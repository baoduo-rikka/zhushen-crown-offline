--------------------------------------------------------------------------------
-- protocol/router.lua —— 消息路由（契约 §4.4）
--
-- 冻结签名：
--   Router.on(cmdID, subID, handler)        handler(ctx, req) -> resp | nil | respArray
--   Router.dispatch(ctx, cmdID, subID, rawData)
--   ctx = { role=, store=, respond=function(cmdID, subID, tbl) end, ... }
--
-- 补充约定（与 logic-dev 的 logic/router_min.lua 行为一致，已对齐）：
--   * **一条请求常常要回多个不同模块的消息**，返回值表达不了，所以以 `ctx.respond` 为准：
--       eLoginGameReq(GameMsg,1003) -> eCreateUserSC(ThingMsg,3001)
--                                   +  eCreateActorSC(ThingMsg,...)
--                                   +  eLoginGameRet(GameMsg,1004)
--     顺序即调用顺序，不可变（RunGameState 依赖 CreateUserSC 先到）。
--   * handler 的**非 nil 返回值**作为「同 cmdID/subID 的响应」简写保留兼容，
--     但只有它**确实是 protobuf 消息对象**时才算响应
--     （否则 handler 顺手 `return store.actors[uid]` 会被拿去序列化而崩）。
--   * 未注册的 (cmdID,subID) **不报错**，返回空响应 + "unhandled"，由调用方决定是否记录。
--     （纯离线环境下，客户端大量 PUSH/SC 消息服务端不需要回，静默忽略是正确行为）
--
-- 本实现额外提供：
--   * Router.dispatchFrames(ctx, encode, cmdID, subID, rawData)
--       契约 §4.1 的 Server.handleFrame / logic.init.handleFrame 要的是**待发帧数组**
--       `{ {cmdID=,subID=,data=<bytes>}, ... }`；这个函数把 dispatch + 序列化一次做完。
--   * Router.stats / Router.dump()：离线调试用（统计每路命中次数、打印路由表）
--------------------------------------------------------------------------------

local M = {}

M.routes = {}          -- routes[cmdID][subID] = handler
M.count  = 0           -- 已注册路由数

--------------------------------------------------------------------------------
-- 注册
--------------------------------------------------------------------------------

function M.on(cmdID, subID, handler)
    if type(cmdID) ~= "number" or type(subID) ~= "number" then
        error(string.format("router.on: cmdID/subID 必须是数字，收到 %s/%s",
            tostring(cmdID), tostring(subID)), 2)
    end
    if type(handler) ~= "function" then
        error("router.on: handler 必须是函数，收到 " .. type(handler), 2)
    end
    M.routes[cmdID] = M.routes[cmdID] or {}
    if M.routes[cmdID][subID] == nil then
        M.count = M.count + 1
    end
    M.routes[cmdID][subID] = handler
    return handler
end

M.add = M.on                  -- 别名
M.register = M.on

function M.get(cmdID, subID)
    local m = M.routes[cmdID]
    return m and m[subID] or nil
end

function M.has(cmdID, subID)
    return M.get(cmdID, subID) ~= nil
end

function M.clear()
    M.routes = {}
    M.count = 0
    M.stats = {}
end

--- 列出全部路由（排序，便于 diff）
function M.list()
    local out = {}
    for cmdID, subs in pairs(M.routes) do
        for subID, h in pairs(subs) do
            out[#out + 1] = { cmdID = cmdID, subID = subID, handler = h }
        end
    end
    table.sort(out, function(a, b)
        if a.cmdID ~= b.cmdID then return a.cmdID < b.cmdID end
        return a.subID < b.subID
    end)
    return out
end

--- 打印路由表（带消息名），离线排查用
function M.dump(printer)
    printer = printer or print
    local ok, pbm = pcall(require, "protocol.pb")
    if not ok then pcall(function() pbm = require("offline.protocol.pb") end) end
    for _, r in ipairs(M.list()) do
        local name = ""
        if ok and pbm and pbm.describe then
            local okd, d = pcall(pbm.describe, r.cmdID, r.subID)
            if okd then name = " " .. tostring(d) end
        end
        printer(string.format("ROUTE cmd=%-6s sub=%-6s%s",
            tostring(r.cmdID), tostring(r.subID), name))
    end
    return M.count
end

--------------------------------------------------------------------------------
-- 分发
--------------------------------------------------------------------------------

M.stats = {}                 -- [cmdID] = { [subID] = 命中次数 }
M.unhandled = {}             -- [cmdID.."/"..subID] = 次数

--- 错误钩子：默认 print；测试可替换成收集器
M.onError = function(where, err)
    print(string.format("ROUTER| %s: %s", where, tostring(err)))
end

local function bumpStats(cmdID, subID)
    local m = M.stats[cmdID]
    if not m then m = {} M.stats[cmdID] = m end
    m[subID] = (m[subID] or 0) + 1
end

--- 判定「是不是可以当响应的 protobuf 消息对象」
-- 客户端 protobuf 的消息类是可调用 table（protobuf.dec:869-912），
-- 所以不能只判 function；同时要排除普通业务表（store.actors[uid] 之类）。
local function isRespMsg(v)
    if type(v) ~= "table" then return false end
    return type(v.SerializePartialToString) == "function"
        or type(v.SerializeToString) == "function"
end
M.isRespMsg = isRespMsg

--- 构造 handler 的 ctx：继承外层 ctx 的字段，再覆盖本次请求相关字段。
-- 回帧即脏：买货扣钱、改名、解锁、战斗结算都在 handler 里改存档，
-- 但持久化只在 server.lua 看到 dirty 时才发生。以前只有 login.lua 手工调
-- store_dirty，结果「改名/消费都成功，重启全丢，files/save/ 还是登录那份」。
-- 统一在回帧处标记，逻辑层不用再记着加。
local function markDirty(ctx)
    if type(ctx) == "table" and ctx.store_dirty then
        local ok = pcall(ctx.store_dirty)
        if not ok then ctx.store_dirty = nil end
    end
end

local function makeChildCtx(ctx, cmdID, subID, rawData, out)
    local child = {}
    if type(ctx) == "table" then
        for k, v in pairs(ctx) do child[k] = v end
    end
    child.cmdID = cmdID
    child.subID = subID
    child.raw   = rawData
    child.respond = function(cmd, sub, msg)
        out[#out + 1] = { cmdID = cmd, subID = sub, msg = msg }
        markDirty(ctx)
        return msg
    end
    -- 便捷：handler 里想直接发字节串时用
    child.respondRaw = function(cmd, sub, bytes)
        out[#out + 1] = { cmdID = cmd, subID = sub, data = bytes }
        markDirty(ctx)
        return bytes
    end
    return child
end

--- 分发一帧。
-- @param ctx     table  见文件头
-- @param cmdID   number
-- @param subID   number
-- @param rawData string|nil  payload（可为空串）
-- @return resps table  { {cmdID=,subID=,msg=<消息对象或 nil>,data=<字节串或 nil>}, ... }
-- @return err   string|nil  未注册返回 "unhandled"，handler 抛错返回错误文本
function M.dispatch(ctx, cmdID, subID, rawData)
    local handler = M.get(cmdID, subID)
    local out = {}

    if not handler then
        local key = tostring(cmdID) .. "/" .. tostring(subID)
        M.unhandled[key] = (M.unhandled[key] or 0) + 1
        return out, "unhandled"
    end

    bumpStats(cmdID, subID)

    local child = makeChildCtx(ctx, cmdID, subID, rawData, out)

    -- 解析请求体（可选；ctx.parse 缺席或解析失败都不致命，req 传 nil）
    local req = nil
    if type(ctx) == "table" and ctx.parse and rawData ~= nil then
        local ok, r = pcall(ctx.parse, cmdID, subID, rawData)
        if ok then
            req = r
        else
            child.parseError = tostring(r)
        end
    end

    local ok, ret = pcall(handler, child, req)
    if not ok then
        M.onError(string.format("handler cmd=%s sub=%s 抛错", tostring(cmdID), tostring(subID)), ret)
        return out, tostring(ret)
    end

    -- 返回值简写：只有确实是 protobuf 消息才算一条同 (cmdID,subID) 的响应
    if ret ~= nil then
        if isRespMsg(ret) then
            out[#out + 1] = { cmdID = cmdID, subID = subID, msg = ret }
        elseif type(ret) == "table" and ret[1] ~= nil then
            -- respArray：容忍数组形式，元素需是消息对象
            for _, one in ipairs(ret) do
                if isRespMsg(one) then
                    out[#out + 1] = { cmdID = cmdID, subID = subID, msg = one }
                end
            end
        end
        -- 其他类型（普通业务表/数字/字符串）**故意忽略**，避免误序列化
    end

    return out
end

--- 分发 + 序列化，产出契约 §4.1 的待发帧数组。
-- @param ctx     table
-- @param encode  function(msg)->bytes   通常传 pbwrap.encode / pb.serialize
-- @param cmdID/subID/rawData 同 dispatch
-- @return frames { {cmdID=,subID=,data=<bytes>}, ... }, err
function M.dispatchFrames(ctx, encode, cmdID, subID, rawData)
    if type(encode) ~= "function" then
        error("router.dispatchFrames: encode 必须是函数", 2)
    end
    local resps, err = M.dispatch(ctx, cmdID, subID, rawData)

    local frames = {}
    for _, r in ipairs(resps) do
        local bytes = r.data
        if bytes == nil and r.msg ~= nil then
            local ok, b = pcall(encode, r.msg)
            if not ok then
                M.onError(string.format("encode cmd=%s sub=%s 抛错",
                    tostring(r.cmdID), tostring(r.subID)), b)
                b = nil
            end
            bytes = b
        end
        if type(bytes) == "string" then
            frames[#frames + 1] = {
                cmdID = r.cmdID,
                subID = r.subID,
                data  = bytes,
                msg   = r.msg,          -- 保留引用，便于单测直接断言字段
            }
        end
    end
    return frames, err
end

--- 分发并**直接产出裸帧字节串数组**（socket 层最省事的入口）
-- @return raws { string, ... }, err
function M.dispatchRawFrames(ctx, encode, cmdID, subID, rawData)
    local okFrame, Frame = pcall(require, "protocol.frame")
    if not okFrame then
        Frame = require("offline.protocol.frame")
    end
    local frames, err = M.dispatchFrames(ctx, encode, cmdID, subID, rawData)
    local raws = {}
    for _, f in ipairs(frames) do
        raws[#raws + 1] = Frame.encode(f.cmdID, f.subID, f.data)
    end
    return raws, err
end

function M.statsReset()
    M.stats = {}
    M.unhandled = {}
end

function M.statsReport()
    local lines = {}
    for _, r in ipairs(M.list()) do
        local m = M.stats[r.cmdID]
        lines[#lines + 1] = string.format("cmd=%-6s sub=%-6s hits=%d",
            tostring(r.cmdID), tostring(r.subID), (m and m[r.subID]) or 0)
    end
    for k, v in pairs(M.unhandled) do
        lines[#lines + 1] = string.format("unhandled %s x%d", k, v)
    end
    table.sort(lines)
    return lines
end

return M
