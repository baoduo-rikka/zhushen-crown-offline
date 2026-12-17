--------------------------------------------------------------------------------
-- router_min.lua —— 契约 §4.4 的最小参考实现（logic 层自测用）
--
-- 【定位】正式路由由队友 proto-dev 提供（服务端/protocol/router.lua）。
-- 本文件是**同一契约的参考实现**，用途：
--   1. 让 logic 层在协议层未就绪时就能纯 Lua 独立单测；
--   2. 给 protocol/router.lua 一个可对照的行为基准（尤其 ctx.respond 语义）。
-- logic/init.lua 的解析顺序是：显式注入 > protocol.router > 本文件。
--
-- 契约（冻结，§4.4）：
--   Router.on(cmdID, subID, handler)          handler(ctx, req) -> resp | nil | respArray
--   Router.dispatch(ctx, cmdID, subID, rawData)
--   ctx = { role=, store=, respond=function(cmdID, subID, tbl) end, ... }
--
-- 本实现的补充约定（已与契约协调一致）：
--   * handler 通过 `ctx.respond(cmdID, subID, msg)` 下发**任意条**响应。
--     之所以需要它：一条请求常常要回多个模块的消息，例如
--       eLoginGameReq(GameMsg,1003) -> eCreateUserSC(ThingMsg,3001)
--                                   +  eCreateActorSC(ThingMsg,3002?)
--                                   +  eLoginGameRet(GameMsg,1004)
--     返回值无法表达不同 cmdID/subID，所以以 ctx.respond 为准。
--   * handler 的返回值 `resp` 作为**同模块同 subID 的简写**保留兼容：
--     非 nil 时会被视作 `{cmdID=入参 cmdID, subID=入参 subID, msg=resp}`。
--     但 logic 层目前一律用 ctx.respond，避免歧义。
--------------------------------------------------------------------------------

local M = {}

M.routes = {}          -- routes[cmdID][subID] = handler
M.count = 0

function M.on(cmdID, subID, handler)
    if type(cmdID) ~= "number" or type(subID) ~= "number" then
        error(string.format("router_min.on: cmdID/subID 必须是数字，收到 %s/%s",
            tostring(cmdID), tostring(subID)))
    end
    if type(handler) ~= "function" then
        error("router_min.on: handler 必须是函数")
    end
    M.routes[cmdID] = M.routes[cmdID] or {}
    if M.routes[cmdID][subID] == nil then M.count = M.count + 1 end
    M.routes[cmdID][subID] = handler
    return handler
end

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
end

-- 列出所有已注册路由，供文档/自检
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

--------------------------------------------------------------------------------
-- 分发
--------------------------------------------------------------------------------
-- @param ctx table  { role=, store=, parse=function(cmdID,subID,raw)->req,
--                     store_dirty=function() end, ... }
-- @return array of { cmdID=, subID=, msg=<protobuf 消息对象> }
function M.dispatch(ctx, cmdID, subID, rawData)
    local handler = M.get(cmdID, subID)
    local out = {}

    local child = {
        role = ctx.role,
        store = ctx.store,
        store_dirty = ctx.store_dirty,
        -- 额外的透传字段，方便将来扩展
        raw = rawData,
        cmdID = cmdID,
        subID = subID,
    }
    child.respond = function(cmd, sub, msg)
        out[#out + 1] = { cmdID = cmd, subID = sub, msg = msg }
        -- 一旦回了帧，几乎必然改过存档（买货扣钱、改名、解锁、战斗结算……）。
        -- 早期只在 login.lua 里手工调 store_dirty，结果「改名/买东西重启就丢」：
        -- 只有登录那一刻写过盘，中间所有改动全在内存里。默认按「回帧即脏」处理，
        -- 让持久化不依赖每个 handler 记得加一行；reads-only 的 handler 多写一次
        -- 几百字节的 JSON，代价可以忽略。
        if ctx.store_dirty then
            local okDirty = pcall(ctx.store_dirty)
            if not okDirty then ctx.store_dirty = nil end
        end
    end

    if not handler then
        -- 未注册的请求：不崩，返回空响应并附带原因（由调用方决定是否记录）
        child.unhandled = true
        return out, "unhandled"
    end

    -- 解析请求体（可选；解析失败不致命，req 传 nil）
    local req = nil
    if ctx.parse and rawData ~= nil then
        local ok, r = pcall(ctx.parse, cmdID, subID, rawData)
        if ok then req = r end
    end

    local ok, ret = pcall(handler, child, req)
    if not ok then
        return out, ret
    end

    -- 兼容返回值简写：只有**确实是 protobuf 消息对象**才当作一条响应，
    -- 否则（例如 handler 顺手 return store 里的表）会被误当响应去序列化。
    if ret ~= nil and type(ret) == "table"
        and (type(ret.SerializePartialToString) == "function"
             or type(ret.SerializeToString) == "function") then
        out[#out + 1] = { cmdID = cmdID, subID = subID, msg = ret }
    end

    -- 【后置钩子】让 logic 层在 handler 跑完之后还能补帧（例如进游戏后补发地图点）。
    -- 钩子拿到的是同一个 ctx，所以 ctx.respond 追加的帧会进入同一批响应。
    if M.postHook then
        pcall(M.postHook, ctx, cmdID, subID, req)
    end

    return out
end

--------------------------------------------------------------------------------
-- 便捷：把 dispatch 结果序列化成帧
--------------------------------------------------------------------------------
-- @param encode function(msg)->bytes  通常传 pbwrap.encode
-- @return array of { cmdID=, subID=, data=<bytes> }
function M.dispatchFrames(ctx, encode, cmdID, subID, rawData)
    local resps = M.dispatch(ctx, cmdID, subID, rawData)
    local frames = {}
    for _, r in ipairs(resps) do
        if r.msg ~= nil then
            frames[#frames + 1] = {
                cmdID = r.cmdID,
                subID = r.subID,
                data = encode(r.msg),
            }
        end
    end
    return frames
end

return M
