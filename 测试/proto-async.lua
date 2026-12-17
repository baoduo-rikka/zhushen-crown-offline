--------------------------------------------------------------------------------
-- 测试/proto-async.lua —— LocalSocket 异步语义 + 端到端集成（纯 LuaJIT）
--
-- 验收点（契约 §4.2 / task-1）：
--   1. **绝不同步回调**：Controller:onSocketEvent 会在 listener 里同步调
--      self.sock:getArriveData()，若我们也在 send() 的调用栈里回调 listener，
--      客户端状态机就会在 send 栈里重入。本测试用一个 inSend 标志断言"回调不在 send 栈内"。
--   2. **一次事件一条帧**：每次 SOCK_DATAARRIVE 只能取走一条，队列空时 getArriveData() 返回 nil。
--   3. connect() 也必须异步（下一帧才 SOCK_CONNECTED）。
--   4. 端到端：真实 core/server.lua + logic 层 + protocol.router + protocol.bytearray
--      串起来，用客户端真实 pb 模块编解码。
--
-- 说明：本测试把 core/server.lua 内联的 ByteArrayAdapter 换成
--       protocol/bytearray.lua（Lead 已确认会这样接线），从而验证正确实现下的行为。
--------------------------------------------------------------------------------

local env = dofile((os.getenv("ZS_TESTS") or ".") .. "/proto-env.lua")
local eq, ok = env.eq, env.ok

local Frame = env.req("protocol.frame")
local BArr  = env.req("protocol.bytearray")
local pb    = env.req("protocol.pb")
local Fake  = env.FakeNativeByteArray

-- 客户端 SOCK_* 事件常量是**字符串**（app/base/global.dec:16-19）
local SOCK_CONNECTED, SOCK_CLOSED, SOCK_DATAARRIVE, SOCK_CONNECTERROR =
    "connected", "closed", "dataarrive", "connecterror"

--------------------------------------------------------------------------------
env.section("0. 接线：core/server.lua + protocol/bytearray + protocol.frame + protocol.router")
do
    local Server = env.req("core.server")
    ok(type(Server) == "table", "core/server.lua 可加载")
    ok(type(Server.newSocket) == "function", "Server.newSocket 存在")

    eq(SOCK_DATAARRIVE, "dataarrive", "SOCK_DATAARRIVE 是字符串（与 global.dec 一致）")

    -- 服务端应优先用 protocol/bytearray 与 protocol/frame（而不是内置兜底）
    eq(Server.byteArraySource_, "protocol.bytearray", "ByteArray 适配来源 = protocol.bytearray")
    eq(Server.frameCodecSource_, "protocol.frame", "帧编解码来源 = protocol.frame")
    eq(Server.ByteArrayAdapter, BArr, "Server.ByteArrayAdapter 就是 protocol.bytearray")

    -- 路由来源：logic.init 应优先解析到我们的 protocol.router
    local Logic = Server.loadLogic()
    local router = Logic.resolveRouter()
    eq(Logic.routerName, "protocol.router", "logic 层解析到 protocol.router（不是 router_min 兜底）")
    ok(router.dispatchFrames ~= nil, "protocol.router 提供 dispatchFrames")
    ok(router.on ~= nil and router.dispatch ~= nil, "protocol.router 满足 §4.4 签名")
end

local function makeController()
    local ctrl = {
        sock = nil,
        events = {},          -- 事件序列，用于断言
        frames = {},          -- 取到的每一帧（BaseState 风格解析结果）
        cur_ = nil,
        dataArriveCalls = 0,
    }

    -- 对应 LoginNetState:onConnected / BaseState:onDataArrive
    ctrl.cur_ = {
        onConnected = function(self, sock)
            ctrl.events[#ctrl.events + 1] = "connected"
        end,
        onConnectError = function(self, sock)
            ctrl.events[#ctrl.events + 1] = "connecterror"
        end,
        onConnectClosed = function(self, sock)
            ctrl.events[#ctrl.events + 1] = "closed"
        end,
        -- BaseState.dec:7-12 的逐行等价实现
        onDataArrive = function(self, byteArray)
            ctrl.dataArriveCalls = ctrl.dataArriveCalls + 1
            if byteArray == nil then
                ctrl.events[#ctrl.events + 1] = "dataarrive(nil)"
                return
            end
            local cmdID = byteArray:readInt16()
            local subID = byteArray:readInt16()
            local arrLen = byteArray:getLength()
            local arrData = byteArray:readData(arrLen - 4)
            ctrl.frames[#ctrl.frames + 1] = {
                cmdID = cmdID, subID = subID, data = arrData, len = arrLen,
            }
            ctrl.events[#ctrl.events + 1] = "dataarrive"
        end,
    }

    -- controller.dec:45-76
    function ctrl:onSocketEvent(eventType, sock)
        if self.cur_ == nil then return end
        if eventType == SOCK_DATAARRIVE then
            self.cur_:onDataArrive(self.sock:getArriveData())
            return
        end
        if eventType == SOCK_CONNECTED then
            self.cur_:onConnected(self.sock)
            return
        end
        if eventType == SOCK_CLOSED then
            local s = self.sock; self.sock = nil
            self.cur_:onConnectClosed(s)
            return
        end
        if eventType == SOCK_CONNECTERROR then
            local s = self.sock; self.sock = nil
            self.cur_:onConnectError(s)
            return
        end
    end

    return ctrl
end

--- 忠实复刻 GameController:sendMessage（GameController.dec:41-54）
--- 用 fake native ByteArray 走**单例 + increaseSize + writeInt16/Data** 的真实路径
local function clientSendMessage(sock, cls, cmdID, subID)
    local msg = cls()
    if cls == pb.class("LoginMsg_pb", "LoginReq") then
        msg.name = "offline_tester"
        msg.pass = "pw123"
        msg.serverId = 1
        msg.language = "lngcn"
        msg.platform = ""
        msg.deviceId = "dev-1"
        msg.channel = 1001
        msg.clientVersion = "2.1.36"
    elseif cls == pb.class("GameMsg_pb", "LoginGameReq") then
        msg.token = "offline-token"
        msg.usrId = 10086
        msg.msgIdx = 0
        msg.language = "lngcn"
        msg.clientVer = "2.1.36"
        msg.deviceId = "dev-1"
    end
    local data = msg:SerializePartialToString()
    local dataLen = #data                    -- 服务端一律用 #bytes（不用 ByteSize）
    local buffer = Fake.getInstance()        -- 客户端用的是单例！
    buffer:increaseSize(dataLen + 4)
    buffer:writeInt16(cmdID)
    buffer:writeInt16(subID)
    buffer:writeData(data, dataLen)
    sock:send(buffer)
    return buffer
end

--------------------------------------------------------------------------------
env.section("1. connect() 必须异步（下一帧才 SOCK_CONNECTED）")
do
    local Server = env.req("core.server")
    local ctrl = makeController()
    local sock = Server.newSocket("login", ctrl)
    ctrl.sock = sock
    sock:addListener(function(eventType, s) ctrl:onSocketEvent(eventType, s) end)

    local reentered = false
    local origOnSocketEvent = ctrl.onSocketEvent
    function ctrl:onSocketEvent(et, s)
        -- connect/send 栈内被回调 => 重入
        if self.inStack then reentered = true end
        return origOnSocketEvent(self, et, s)
    end

    ctrl.inStack = true
    sock:connect("127.0.0.1", 9999)
    ctrl.inStack = false

    ok(not reentered, "connect() 调用栈内**没有**同步回调 listener")
    eq(#ctrl.events, 0, "connect() 之后事件数为 0（还没到下一帧）")
    ok(env.pendingCount() > 0, "调度队列里有待执行的下一帧回调")

    env.pump(1)
    eq(#ctrl.events, 1, "推进一帧后收到 1 个事件")
    eq(ctrl.events[1], "connected", "事件是 connected")
end

--------------------------------------------------------------------------------
env.section("2. send() 必须异步 + 一次事件只取一条帧")
do
    local Server = env.req("core.server")
    local ctrl = makeController()
    local sock = Server.newSocket("login", ctrl)
    ctrl.sock = sock
    sock:addListener(function(eventType, s) ctrl:onSocketEvent(eventType, s) end)

    sock:connect("127.0.0.1", 9999)
    env.pump(1)                                    -- 消化 connected
    eq(ctrl.events[1], "connected", "先 connected")

    local LoginMsg_pb = pb.load("LoginMsg_pb")
    local reentered = false
    local orig = ctrl.onSocketEvent
    function ctrl:onSocketEvent(et, s)
        if self.inStack then reentered = true end
        return orig(self, et, s)
    end

    ctrl.inStack = true
    clientSendMessage(sock, LoginMsg_pb.LoginReq, pb.cmdId("eLoginMsg"), LoginMsg_pb.eLoginReq)
    ctrl.inStack = false

    ok(not reentered, "send() 调用栈内**没有**同步回调 listener（关键：否则状态机重入）")
    eq(ctrl.dataArriveCalls, 0, "send() 之后一次 onDataArrive 都没发生")
    eq(#ctrl.frames, 0, "队列里的帧还没被取走")

    -- 下一帧才投递
    env.pump(1)
    eq(ctrl.dataArriveCalls, 1, "推进一帧后恰好 1 次 onDataArrive")
    eq(#ctrl.frames, 1, "恰好取到 1 条帧")

    local f = ctrl.frames[1]
    eq(f.cmdID, 2000, "响应 cmdID = eLoginMsg")
    eq(f.subID, LoginMsg_pb.eLoginRet, "响应 subID = eLoginRet")
    eq(f.len, 4 + #f.data, "arrLen == 帧长")

    -- 解析响应（LoginNetState:LoginRet 的做法）
    local ret = LoginMsg_pb.LoginRet()
    ret:ParseFromString(f.data)
    eq(ret.errCode, pb.enumValue("ErrCodeDef_pb", "eErrOK"), "离线服务端返回 eErrOK")
    ok(ret.qInfo.userId > 0, "返回了 qInfo.userId = " .. tostring(ret.qInfo.userId))
    ok(#ret.qInfo.userToken > 0, "返回了 qInfo.userToken")

    -- 队列已空 -> getArriveData() 返回 nil
    eq(sock:getArriveData(), nil, "队列空时 getArriveData() 返回 nil")
    eq(ctrl.dataArriveCalls, 1, "空队列不会再触发 onDataArrive（没人通知）")
end

--------------------------------------------------------------------------------
env.section("3. 多帧响应：一帧一次事件，绝不一次性倒出")
do
    local Server = env.req("core.server")
    local ctrl = makeController()
    local sock = Server.newSocket("game", ctrl)
    ctrl.sock = sock
    sock:addListener(function(eventType, s) ctrl:onSocketEvent(eventType, s) end)
    sock:connect("127.0.0.1", 9999)
    env.pump(1)

    local GameMsg_pb = pb.load("GameMsg_pb")
    local before = #ctrl.frames
    clientSendMessage(sock, GameMsg_pb.LoginGameReq, pb.cmdId("eGameMsg"), GameMsg_pb.eLoginGameReq)

    eq(#ctrl.frames, before, "send() 后没有帧被交付")

    -- eLoginGameReq 应产生多帧（logic 层：CreateUserMsgSC + ... + LoginGameRet）
    local delivered = {}
    for i = 1, 32 do
        if env.pendingCount() == 0 then break end
        env.pump(1)
        local n = #ctrl.frames
        if n > before then
            delivered[#delivered + 1] = ctrl.frames[n]
            before = n
        end
    end
    ok(#delivered >= 3, "多帧响应：逐帧交付了 " .. #delivered .. " 条")

    -- 每一帧的头部必须合法、长度自洽
    -- 注意：payload 允许为 0 字节（全默认字段的消息序列化后就是空串），
    -- 所以断言的是 len >= 4 且 len == 4 + #data，而不是 payload 非空。
    for i, f in ipairs(delivered) do
        ok(f.cmdID > 0 and f.subID > 0,
           string.format("第 %d 帧 cmd=%s sub=%s", i, tostring(f.cmdID), tostring(f.subID)))
        eq(f.len, 4 + #f.data, "第 " .. i .. " 帧长度自洽")
        ok(f.len >= 4, "第 " .. i .. " 帧至少 4 字节")
    end

    -- 最后一次投递后队列必须能取空
    local extra = 0
    while sock:getArriveData() ~= nil do extra = extra + 1 end
    eq(extra, 0, "所有帧都已在 pump 过程中被取走（无残留）")
end

--------------------------------------------------------------------------------
env.section("4. 大帧后跟小帧：客户端单例 size 不缩小，服务端仍要读对（回归我发现的 bug）")
do
    local Server = env.req("core.server")
    local ctrl = makeController()
    local sock = Server.newSocket("login", ctrl)
    ctrl.sock = sock
    sock:addListener(function(eventType, s) ctrl:onSocketEvent(eventType, s) end)
    sock:connect("127.0.0.1", 9999)
    env.pump(1)

    local LoginMsg_pb = pb.load("LoginMsg_pb")
    local cmdID, subID = pb.cmdId("eLoginMsg"), LoginMsg_pb.eLoginReq

    -- 先手工往**同一个单例**里塞一个很大的帧（模拟之前发过大消息）
    local big = Fake.getInstance()
    local bigPayload = string.rep("Z", 4000)
    big:increaseSize(4 + #bigPayload)
    big:writeInt16(2000); big:writeInt16(1); big:writeData(bigPayload, #bigPayload)
    eq(big:getPos(), 4004, "大帧写完后 pos = 4004")
    eq(big:getLength(), 4004, "size = 4004")

    -- 再发真正的登录请求（客户端同一单例 + increaseSize：size 不会缩小）
    local buf = clientSendMessage(sock, LoginMsg_pb.LoginReq, cmdID, subID)
    eq(buf:getLength(), 4004, "size 仍是 4004（increaseSize 不缩小）—— 这就是陷阱")
    ok(buf:getPos() < 4004, "但 pos 已复位并写入真实帧，pos = " .. buf:getPos())

    local pending = env.pendingCount()
    ok(pending > 0, "请求被接受并排入了响应")

    env.pump(1)
    eq(#ctrl.frames, 1, "取到 1 条响应（若服务端按 getLength 读，就会读到 4004 字节脏数据而解析失败）")
    local f = ctrl.frames[1]
    local ret = LoginMsg_pb.LoginRet()
    ret:ParseFromString(f.data)
    eq(ret.errCode, pb.enumValue("ErrCodeDef_pb", "eErrOK"),
       "登录请求在「大帧后小帧」场景下依然被正确解析")
end

--------------------------------------------------------------------------------
env.section("5. 已知边界：cur_ == nil 时帧不被消费，pump_ 会一直自我重排")
do
    -- 这不是本层能修的（core/server.lua 归 Lead）。这里把它固化成可观测事实，
    -- 便于 Lead 决定是否加"无进展则停止重排"的保护。
    local Server = env.req("core.server")
    local ctrl = makeController()
    local sock = Server.newSocket("login", ctrl)
    ctrl.sock = sock
    sock:addListener(function(eventType, s) ctrl:onSocketEvent(eventType, s) end)
    sock:connect("127.0.0.1", 9999)
    env.pump(1)

    local LoginMsg_pb = pb.load("LoginMsg_pb")
    clientSendMessage(sock, LoginMsg_pb.LoginReq, pb.cmdId("eLoginMsg"), LoginMsg_pb.eLoginReq)
    local before5 = env.pendingCount()
    ok(before5 > 0, "有响应排入")

    -- 模拟"状态机还没就绪"：Controller:onSocketEvent 在 cur_ == nil 时直接 return，
    -- **不会**调 getArriveData()，于是队列长度不变，pump_ 继续排下一帧……
    local savedCur = ctrl.cur_          -- 必须保存**同一个** cur_（其闭包绑定原 ctrl）
    ctrl.cur_ = nil
    env.pump(5)
    ok(env.pendingCount() > 0,
       "cur_ == nil 时 5 帧后仍有待执行回调（pump_ 无进展重排）—— 见测试输出说明")
    eq(#ctrl.frames, 0, "期间没有任何帧被交付（正确：客户端没准备好）")
    ctrl.cur_ = savedCur
    -- 恢复后仍能正常取帧，且队列内容没丢
    env.pump(1)
    eq(#ctrl.frames, 1, "恢复 cur_ 后帧仍可取（内容没丢）")
end

io.write("\n")
os.exit(env.finish("proto-async: LocalSocket 异步语义与端到端集成"))
