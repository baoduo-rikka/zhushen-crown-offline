--------------------------------------------------------------------------------
-- logic-integration-router.lua —— logic 层 x proto-dev 协议层的集成测试
--
-- 目的：`logic/init.lua` 的路由解析顺序是
--           显式注入 > protocol.router（proto-dev）> logic.router_min
--       本脚本验证当 proto-dev 的 protocol/router.lua 就位时：
--         1. 能被自动识别（routerName == "protocol.router"）
--         2. 同一套 handler 在**双方各自的 router 下产生完全相同的帧序列**
--            （这是接口契约 §4.4 真正对齐的判据，比「能跑」强得多）
--         3. ctx.respond 的多帧/跨模块语义一致
--
-- 跑法： powershell -NoProfile -ExecutionPolicy Bypass -File 测试/logic-run.ps1 integration
--------------------------------------------------------------------------------

local script_dir = arg[0]:gsub("\\", "/"):match("^(.*)/[^/]*$")
local env = dofile(script_dir .. "/logic-env.lua")

local pbwrap = require "logic.pbwrap"
local Store  = require "data.store"
local C      = require "logic.const"

local LoginMsg = C.pb.Login
local GameMsg  = C.pb.Game

--------------------------------------------------------------------------------
env.section("0. protocol.router 是否就位")
--------------------------------------------------------------------------------
local ok_router, ProtoRouter = pcall(require, "protocol.router")
env.eq(ok_router, true, "require protocol.router 成功")
env.ok(type(ProtoRouter) == "table", "protocol.router 是 table")
env.ok(type(ProtoRouter.on) == "function", "protocol.router.on 存在（契约 §4.4）")
env.ok(type(ProtoRouter.dispatch) == "function", "protocol.router.dispatch 存在")

local ok_pb, ProtoPb = pcall(require, "protocol.pb")
env.eq(ok_pb, true, "require protocol.pb 成功")

--------------------------------------------------------------------------------
env.section("1. logic 层自动选中 protocol.router")
--------------------------------------------------------------------------------
-- 注意：必须在 clean 状态下重新 require logic.init，避免受其它测试影响
package.loaded["logic.init"] = nil
local Logic = require "logic.init"
env.eq(Logic.routerName, "protocol.router",
    "logic.init 自动选中 protocol.router（而不是 router_min）")
env.eq(Logic.router, ProtoRouter, "Logic.router 就是 protocol.router 本体")

--------------------------------------------------------------------------------
env.section("2. 同一套 handler 在两个 router 下产出相同帧序列")
--------------------------------------------------------------------------------
-- 这是契约对齐的核心判据：能跑 ≠ 接口语义一致。
local RouterMin = require "logic.router_min"

local function run_with(router, role, cmdID, subID, reqMsg, store)
    local ctx = Logic.makeCtx(role, store)
    local frames = router.dispatchFrames(ctx, pbwrap.encode, cmdID, subID,
        reqMsg and reqMsg:SerializeToString() or "")
    local sig = {}
    for i, f in ipairs(frames) do
        sig[i] = string.format("%d/%d/%d", f.cmdID, f.subID, #f.data)
    end
    return table.concat(sig, " | "), frames
end

local function fresh_store()
    local s = Store.newGame()
    Store.setCurrent(s)
    return s
end

-- 每个 router 用各自独立的存档，保证可比
local function scenario(router)
    router.clear()
    Logic.install(router)

    local store = fresh_store()
    local out = {}

    -- ① LoginReq
    local req = LoginMsg.LoginReq()
    req.name, req.pass, req.serverId = "t", "p", 1
    req.language, req.deviceId = "cn", "uuid"
    out[#out + 1] = run_with(router, "login", C.cmd.LOGIN, LoginMsg.eLoginReq, req, store)

    -- ② GetServerListReq
    local g = LoginMsg.GetServerListReq()
    g.userToken, g.userId = store.account.token, store.account.userId
    out[#out + 1] = run_with(router, "login", C.cmd.LOGIN, LoginMsg.eGetServerListReq, g, store)

    -- ③ LoginGameReq（跨模块 7 帧）
    local lg = GameMsg.LoginGameReq()
    lg.token, lg.usrId, lg.msgIdx = store.account.token, store.account.userId, 0
    out[#out + 1] = run_with(router, "game", C.cmd.GAME, GameMsg.eLoginGameReq, lg, store)

    -- ④ RoleNameReq
    local rn = GameMsg.RoleNameReq(); rn.reserved = 1
    out[#out + 1] = run_with(router, "game", C.cmd.GAME, GameMsg.eRoleNameReq, rn, store)

    -- ⑤ 心跳（应无帧）
    local hb = GameMsg.HeartBeat(); hb.heart = 1
    out[#out + 1] = run_with(router, "game", C.cmd.GAME, GameMsg.eHeartBeat, hb, store)

    return table.concat(out, "\n")
end

local sig_proto = scenario(ProtoRouter)
local sig_min   = scenario(RouterMin)

env.ok(#sig_proto > 0, "protocol.router 产出非空帧序列")
env.eq(sig_proto, sig_min,
    "两个 router 对同一批请求产出**完全相同的帧序列**（cmdID/subID/字节数 全部一致）")

if sig_proto ~= sig_min then
    print("---- protocol.router ----")
    print(sig_proto)
    print("---- router_min ----")
    print(sig_min)
end

--------------------------------------------------------------------------------
env.section("3. 恢复：logic 层回到 protocol.router 并把存档清干净")
--------------------------------------------------------------------------------
package.loaded["logic.init"] = nil
local Logic2 = require "logic.init"
RouterMin.clear()
local store = fresh_store()
env.eq(Logic2.routerName, "protocol.router", "重新初始化后仍选中 protocol.router")
local frames = Logic2.handleFrame("login", C.cmd.LOGIN, LoginMsg.eLoginReq,
    (function() local r = LoginMsg.LoginReq(); r.name, r.pass = "a", "b"; return r end)():SerializeToString(),
    { store = store })
env.eq(#frames, 1, "经 protocol.router 分发的 LoginReq 回 1 帧")
env.eq(frames[1].subID, LoginMsg.eLoginRet, "响应 subID = eLoginRet")
env.ok(#frames[1].data > 0, "响应字节非空")

os.exit(env.finish("logic × protocol 集成"))
