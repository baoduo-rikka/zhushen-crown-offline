--------------------------------------------------------------------------------
-- core/server.lua —— 离线服务端总入口 / 契约 §4.1 的实现（Lead 维护）
--
-- 【职责】把「客户端 Socket 协议」与「logic 层帧分发」接起来：
--
--   客户端 Controller.connect
--        └─> Server.newSocket(role, ctrl)       ← 本文件：造一个进程内虚拟 socket
--                sock:send(ByteArray)           ← 客户端发包
--                    └─> 解出裸帧 [cmdID][subID][payload]
--                        └─> Logic.handleFrame(role, cmdID, subID, payload)
--                                └─> 返回待发帧数组
--                                    └─> 存进队列，下一帧异步回调 SOCK_DATAARRIVE
--                                        └─> 客户端 sock:getArriveData() 取走一条
--
-- 【为什么必须异步】Controller:onSocketEvent 在回调里同步调用 getArriveData()。
--   若我们在 send() 的调用栈内直接回调 listener，客户端状态机会在 send 栈里重入。
--   所以响应一律排到「下一帧」再投递。
--
-- 【入包路径】本文件入包为 assets/src/offline/Server.luac（唯一的 offline. 前缀模块），
--   它引用的 logic / data / protocol 三部分挂在 src/ 顶层（require 名为 logic.xxx /
--   data.store / protocol.xxx），与源码里的裸包名 require 一致。
--   详见 打包/build_stage.py 的 copy_server_part 注释。
--------------------------------------------------------------------------------

local Server = {}

-- 入包后各模块的真实 require 名（2026-11-23 真机修正：服务端挂在 src/ 顶层）
local MOD = {
    logic  = "logic.init",
    store  = "data.store",
    router = "protocol.router",
}

--------------------------------------------------------------------------------
-- 依赖定位：允许候选名，便于在无 Cocos 的单测环境里复用
--------------------------------------------------------------------------------
local function tryRequire(names)
    local errs = {}
    for _, n in ipairs(names) do
        local ok, mod = pcall(require, n)
        if ok and mod ~= nil then
            return mod, n
        end
        errs[#errs + 1] = n .. " -> " .. tostring(mod)
    end
    return nil, table.concat(errs, " | ")
end

local function loadLogic()
    if Server.logic_ then return Server.logic_ end
    local mod, err = tryRequire({ "logic.init", "offline.logic.init" })
    if not mod then
        error("无法加载 logic 层: " .. tostring(err))
    end
    Server.logic_ = mod
    return mod
end

local function loadStore()
    if Server.store_ then return Server.store_ end
    local mod, err = tryRequire({ "data.store", "offline.data.store" })
    if not mod then
        error("无法加载存档层: " .. tostring(err))
    end
    Server.store_ = mod
    return mod
end

Server.loadLogic = loadLogic
Server.loadStore = loadStore

--------------------------------------------------------------------------------
-- 调度：优先 Cocos 调度器；无 Cocos 时立即执行（单测）
--------------------------------------------------------------------------------
local function scheduleNextFrame(fn)
    local ok, Offline = pcall(require, "offline.Offline")
    if ok and Offline and Offline.scheduleNextFrame then
        return Offline.scheduleNextFrame(fn)
    end
    -- 退化：无 Cocos/无 Offline 模块时直接执行
    fn()
    return false
end

--------------------------------------------------------------------------------
-- ByteArray 适配
--
-- ⚠️ 早期版本这里用了 getBuffer()/readByte()/ByteArray:create() —— **全是错的**。
-- proto-dev 从 `lua_register_ByteArray` 的字符串表实证：Lua 侧**只有这 22 个方法**：
--   new readInt32 readUInt32 readInt16 readUInt16 readInt8 readUInt8 readString readData
--   writeInt32 writeInt16 writeInt8 writeBuf writeString writeData
--   getPos setPos getLength getInstance increaseSize subBuffer emptyBuffer
-- **没有 getBuffer / readByte / writeByte / create**（那些只是 C++ 符号，没注册到 Lua）。
-- 另两条关键语义（均来自汇编）：
--   · `ByteArray::increaseSize` 只置 pos=0，**不缩小 size** → getLength() 可能是历史最大帧长，
--     所以**权威帧长是 getPos()**（写游标）。Lua `Socket:send` 绑定也正是用 pos(0x34) 当长度。
--   · `getInstance()` 是全局单例；`ByteArray:new(n)` 才是每次新建的独立实例。
--
-- ★ 结论：干脆**不用 native ByteArray**。
--   `BaseSate:onDataArrive` 只调用方法、不做类型检查（BaseState.dec:7-12），
--   所以返回纯 Lua 对象 100% 兼容，而且能在无 Cocos 的 LuaJIT 下单测，
--   把本项目唯一的原生对象交互风险面彻底消除。
--
-- 协议层 `offline.protocol.bytearray`（proto-dev 实现，含 native 兼容与回归测试）
-- 到位则优先使用，否则用下面这个兜底。
--------------------------------------------------------------------------------
local BA = {}

--- 只读帧对象，语义严格对齐 native ByteArray（size=0x30 / pos=0x34）：
---   getLength() = size（必须 == #frame，BaseState:onDataArrive 用它当帧长）
---   getPos()/setPos() 操作游标
---   readInt16/readUInt16 越界返回 0；readData 越界返回 nil（对齐 native）
local Frame = {}
Frame.__index = Frame

function Frame.new(s)
    s = s or ""
    return setmetatable({ s_ = s, size_ = #s, pos_ = 0 }, Frame)
end

function Frame:getLength() return self.size_ end
function Frame:getPos()    return self.pos_ end
function Frame:setPos(p)   self.pos_ = p or 0 end

local function frameReadN(self, n)
    local p = self.pos_
    if p + n > self.size_ then
        return nil
    end
    self.pos_ = p + n
    return self.s_:sub(p + 1, p + n)
end

function Frame:readInt8()
    local b = frameReadN(self, 1)
    if not b then return 0 end
    local v = b:byte(1)
    if v > 127 then v = v - 256 end
    return v
end

function Frame:readUInt8()
    local b = frameReadN(self, 1)
    if not b then return 0 end
    return b:byte(1)
end

--- int16 小端（ARM64 原生；客户端 ByteArray:writeInt16 亦为小端）
function Frame:readInt16()
    local b = frameReadN(self, 2)
    if not b then return 0 end
    local v = b:byte(1) + b:byte(2) * 256
    if v > 32767 then v = v - 65536 end
    return v
end

function Frame:readUInt16()
    local b = frameReadN(self, 2)
    if not b then return 0 end
    return b:byte(1) + b:byte(2) * 256
end

function Frame:readData(n)
    if type(n) ~= "number" or n <= 0 then return nil end
    return frameReadN(self, n)
end

function Frame:readString(n) return self:readData(n) end

BA.Frame = Frame

local function isByteArray(v)
    if type(v) ~= "userdata" and type(v) ~= "table" then
        return false
    end
    return pcall(function() return v.getPos end)
end

BA.isByteArray = isByteArray

--- 取客户端发来的 ByteArray 的原始帧字节串。
--- 权威长度用 getPos()（写游标），不用 getLength()（increaseSize 不缩 size，可能偏大）。
function BA.read(v)
    if type(v) == "string" then
        return v
    end
    if not isByteArray(v) then
        return nil, "不是 ByteArray 也不是 string: " .. type(v)
    end

    local len
    local okPos, p = pcall(function() return v:getPos() end)
    if okPos and type(p) == "number" and p > 0 then
        len = p
    else
        local okLen, l = pcall(function() return v:getLength() end)
        if okLen and type(l) == "number" and l > 0 then
            len = l
        end
    end
    if not len then
        return nil, "既拿不到 getPos 也拿不到 getLength"
    end

    pcall(function() v:setPos(0) end)
    local okRd, raw = pcall(function() return v:readData(len) end)
    pcall(function() v:setPos(len) end)

    if not okRd or type(raw) ~= "string" then
        return nil, "readData(" .. tostring(len) .. ") 失败"
    end
    return raw
end

--- 由原始帧字节串造一个供客户端消费的对象。
--- 返回**独立**对象；绝不用 getInstance() 单例（连续取帧会互相覆盖 → 丢帧）。
--- 并保证 size == #frame，满足 BaseState:onDataArrive 以 getLength() 当帧长的要求。
function BA.create(s)
    if type(s) ~= "string" then
        return nil, "BA.create 需要 string"
    end
    return Frame.new(s)
end

-- 协议层实现优先（含 native 兼容 + 回归测试）；缺失则用上面的兜底。
--
-- ⚠️ 必须把 BA 这个 **local 变量本身** 重绑到选中的实现上：
--   下面 LocalSocket:send / getArriveData 直接引用 upvalue `BA`，
--   只写 Server.ByteArrayAdapter 是没用的（那只是对外暴露的副本）。
do
    local ok, mod = pcall(require, "protocol.bytearray")
    if not ok or type(mod) ~= "table" then
        ok, mod = pcall(require, "offline.protocol.bytearray")
    end
    if ok and type(mod) == "table" and mod.read and mod.create then
        BA = mod
        Server.byteArraySource_ = "protocol.bytearray"
    else
        Server.byteArraySource_ = "core/server.lua 内置纯 Lua 兜底"
    end
    Server.ByteArrayAdapter = BA
    -- 此处 Server.log 尚未定义（在文件末尾），直接 print，避免依赖定义顺序
    print("OFFLINE| ByteArray 适配来源: " .. tostring(Server.byteArraySource_))
end

--------------------------------------------------------------------------------
-- 帧编解码器（protocol/frame.lua）：[cmdID:int16 LE][subID:int16 LE][payload]
--
-- ⚠️ 命名注意：上面的 `Frame` 是 **ByteArray 兼容对象**（客户端消费用），
--    这里的 FrameCodec 是**裸帧编解码**（协议层）。两者不是一回事，勿混。
--
-- 为什么必须在这里做一次 encode：logic 层返回的是
--     { {cmdID=, subID=, data=<payload 字节串>}, ... }
-- 其中 data 只是 **payload**（不含 4 字节头）。而 getArriveData() 必须还回**完整裸帧**
-- （BaseState.dec:7-12 上来就 readInt16 取 cmdID）。早期版本直接把 f.data 入队，
-- 结果客户端把 payload 的前 4 字节当成 cmdID/subID 读，帧全乱。
--------------------------------------------------------------------------------
local FrameCodec
do
    local ok, mod = pcall(require, "protocol.frame")
    if not ok or type(mod) ~= "table" then
        ok, mod = pcall(require, "offline.protocol.frame")
    end
    if ok and type(mod) == "table" and mod.encode then
        FrameCodec = mod
    else
        -- 极小兜底：不依赖任何外部模块也能组帧（LuaJIT 无 string.pack，手写小端）
        local char, floor = string.char, math.floor
        local function pack16(v)
            v = floor(tonumber(v) or 0) % 65536
            return char(v % 256, floor(v / 256))
        end
        FrameCodec = {
            encode = function(c, s, payload)
                return pack16(c) .. pack16(s) .. (payload or "")
            end,
            decode = function(raw)
                if type(raw) ~= "string" or #raw < 4 then return nil, "帧过短", nil end
                local b = { raw:byte(1, 4) }
                local function s16(b1, b2)
                    local v = b1 + b2 * 256
                    if v >= 32768 then v = v - 65536 end
                    return v
                end
                return s16(b[1], b[2]), s16(b[3], b[4]), raw:sub(5)
            end,
            __fallback = true,
        }
    end
    Server.frameCodecSource_ = FrameCodec.__fallback
        and "core/server.lua 内置兜底" or "protocol.frame"
end

--------------------------------------------------------------------------------
-- LocalSocket：实现契约 §4.2 的 Socket 协议
--------------------------------------------------------------------------------
local LocalSocket = {}
LocalSocket.__index = LocalSocket

function LocalSocket.new(role, ctrl)
    return setmetatable({
        role_      = role or "game",
        ctrl_      = ctrl,
        listener_  = nil,
        queue_     = {},     -- 待投递的帧字节串（FIFO）
        closed_    = false,
        connected_ = false,
        pumping_   = false,  -- 防止调度器重入
        stats_     = { sent = 0, recv = 0 },
    }, LocalSocket)
end

function LocalSocket:addListener(fn)
    self.listener_ = fn
end

--- 发起"连接"：不碰网络，下一帧异步通知客户端已连接。
function LocalSocket:connect(url, port)
    Server.log(string.format("LocalSocket[%s] connect(%s, %s) —— 离线接管，不建网络连接",
        tostring(self.role_), tostring(url), tostring(port)))
    self.connected_ = true
    scheduleNextFrame(function()
        if self.closed_ then return end
        self:emit_("connected")
    end)
end

function LocalSocket:isConnect()  return self.connected_ and not self.closed_ end
function LocalSocket:isClosed()   return self.closed_ end

--- 客户端发包。data 通常是 ByteArray（GameController:sendMessage 构造）。
function LocalSocket:send(data)
    if self.closed_ then
        return
    end
    local raw, err = BA.read(data)
    if not raw then
        Server.log("LocalSocket:send 读取失败: " .. tostring(err))
        return
    end
    if #raw < 4 then
        Server.log("LocalSocket:send 帧过短(" .. #raw .. ")，忽略")
        return
    end

    -- 裸帧：[cmdID:int16 LE][subID:int16 LE][payload]
    -- 用 FrameCodec.decode（有符号 int16，与客户端 readInt16 一致）；
    -- 旧版用 raw:byte 手算无符号值，对正数等价，但错误信息不如 codec 清晰。
    local cmdID, subID, payload = FrameCodec.decode(raw)
    if cmdID == nil then
        Server.log("LocalSocket:send 解帧失败: " .. tostring(subID))
        return
    end

    self.stats_.sent = self.stats_.sent + 1
    Server.dispatch(self, cmdID, subID, payload)
end

--- 取一条待投递数据。队列空返回 nil。
--- 返回**新建的 ByteArray**（客户端 BaseState:onDataArrive 用 readInt16/readData 消费它）。
function LocalSocket:getArriveData()
    local frame = table.remove(self.queue_, 1)
    if frame == nil then
        return nil
    end
    local obj, err = BA.create(frame)
    if not obj then
        Server.log("getArriveData 构造 ByteArray 失败: " .. tostring(err))
        return nil
    end
    return obj
end

function LocalSocket:close()
    self.closed_ = true
    self.queue_ = {}
end

--- 触发客户端的事件回调
function LocalSocket:emit_(eventType)
    if self.closed_ or not self.listener_ then
        return
    end
    local ok, err = pcall(self.listener_, eventType, self)
    if not ok then
        Server.log("listener(" .. tostring(eventType) .. ") 抛错: " .. tostring(err))
        if debug and debug.traceback then
            Server.log("traceback: " .. tostring(debug.traceback(tostring(err), 1)))
        end
    end
end

--- 把若干响应帧排入队列，并异步通知客户端来取。
--- 注意：Controller 一次 SOCK_DATAARRIVE 只取一条，所以队列里有 N 条就通知 N 次，
---       但**每次只发生在独立的调度帧**里，绝不与 send() 同栈。
---
--- ⚠️ 这里必须 FrameCodec.encode 组出**完整裸帧**：
---   logic 层给的 f.data 只是 payload（不含 4 字节头），
---   而 getArriveData() 要还回客户端 BaseState 能直接 readInt16 的完整帧。
---   早期版本直接入队 f.data，导致客户端把 payload 前 4 字节当 cmdID/subID（帧全乱）。
---   另外 payload 允许是空串（全默认字段的消息会序列化成 0 字节），
---   所以判据是 `f.data ~= nil` 而不是 `#f.data > 0`。
function LocalSocket:enqueueFrames(frames)
    if self.closed_ or not frames then
        return
    end
    local n = 0
    for _, f in ipairs(frames) do
        if f and f.data ~= nil and f.cmdID ~= nil and f.subID ~= nil then
            if Server.debug_ then
                Server.log(string.format("TX cmd=%d sub=%d len=%d", f.cmdID, f.subID, #f.data))
            end
            self.queue_[#self.queue_ + 1] = FrameCodec.encode(f.cmdID, f.subID, f.data)
            n = n + 1
        end
    end
    if n > 0 then
        self.stats_.recv = self.stats_.recv + n
        self:pump_(n)
    end
end

--- 逐条异步投递：每帧一次 SOCK_DATAARRIVE。
---
--- ⚠️ 必须检测"无进展"，否则会无限自我调度（proto-dev 的 proto-async 第 5 节实证）：
---   `Controller:onSocketEvent` 在 `self.cur_ == nil` 时**直接 return、不调 getArriveData()**，
---   于是队列长度不变，而下面的重排逻辑每帧又排一次 → 永久空转（每帧一个空回调）。
--- 对策：记录本次投递前的队列长度，若 emit 之后没有变小（客户端没取走），
---   连续 STALL_LIMIT 帧则停止重排并告警，避免永久空转。
local STALL_LIMIT = 600   -- 约 10 秒

function LocalSocket:pump_(remaining)
    if self.closed_ or remaining <= 0 or #self.queue_ == 0 then
        return
    end
    scheduleNextFrame(function()
        if self.closed_ or #self.queue_ == 0 then return end
        local before = #self.queue_
        self:emit_("dataarrive")
        local after = #self.queue_
        if after < before then
            -- 有进展：客户端确实取走了帧
            self.stall_ = 0
        else
            -- 无进展：客户端此刻不消费（例如 cur_ 尚未就绪）
            self.stall_ = (self.stall_ or 0) + 1
            if self.stall_ >= STALL_LIMIT then
                Server.log(string.format(
                    "LocalSocket[%s] 队列 %d 帧连续 %d 帧无人消费，停止投递以免空转",
                    tostring(self.role_), after, self.stall_))
                return
            end
        end
        -- 若队列里还有（客户端一次只取一条），排到再下一帧继续
        self:pump_(#self.queue_)
    end)
end

Server.LocalSocket = LocalSocket

--------------------------------------------------------------------------------
-- 分发：把一帧交给 logic 层处理，并把结果排进 socket 队列
--------------------------------------------------------------------------------
function Server.dispatch(sock, cmdID, subID, payload)
    local role = sock.role_

    if Server.debug_ then
        Server.log(string.format("recv[%s] cmd=%d sub=%d len=%d", role, cmdID, subID, #payload))
    end

    local ok, framesOrErr = pcall(function()
        local Logic = loadLogic()
        return Logic.handleFrame(role, cmdID, subID, payload, {
            store_dirty = function() Server.dirty_ = true end,
        })
    end)

    if not ok then
        Server.log(string.format("处理帧失败 cmd=%d sub=%d: %s", cmdID, subID, tostring(framesOrErr)))
        return
    end

    local frames = framesOrErr
    if type(frames) ~= "table" then
        return
    end

    if Server.debug_ then
        Server.log(string.format("  -> 产生 %d 个响应帧", #frames))
    end

    sock:enqueueFrames(frames)

    -- logic 层可能置了 store_dirty，做一次持久化
    if Server.dirty_ then
        Server.dirty_ = false
        pcall(function() Server.save() end)
    end
end

--------------------------------------------------------------------------------
-- 契约 §4.1 的对外接口
--------------------------------------------------------------------------------

--- 创建一条虚拟连接
function Server.newSocket(role, ctrl)
    -- 首次创建时确保路由已注册
    if not Server.inited_ then
        Server.init()
    end
    return LocalSocket.new(role, ctrl)
end

--- 初始化：注册路由 + 载入存档
function Server.init()
    if Server.inited_ then
        return true
    end

    local okLogic, errLogic = pcall(function()
        local Logic = loadLogic()
        if Logic.install then
            Logic.install()
        end
    end)
    if not okLogic then
        Server.log("logic 初始化失败: " .. tostring(errLogic))
    end

    local okStore, errStore = pcall(function()
        local Store = loadStore()
        if Store.load then Store.load() end
    end)
    if not okStore then
        Server.log("存档载入失败: " .. tostring(errStore))
    end

    Server.inited_ = true
    return true
end

function Server.load()
    local Store = loadStore()
    if Store.load then
        return Store.load()
    end
end

function Server.save()
    local Store = loadStore()
    if Store.save then
        -- logic 层用 Store.current() 拿当前存档；commit 负责落盘
        if Store.commit then
            return Store.commit()
        end
        return Store.save(Store.current and Store.current() or nil)
    end
end

function Server.newGame()
    local Store = loadStore()
    if Store.newGame then
        return Store.newGame()
    end
    if Store.createNewGame then
        return Store.createNewGame()
    end
    return nil
end

--------------------------------------------------------------------------------
-- 供单测使用的便捷入口（不经 socket）
-- 入参 frame = { cmdID=, subID=, data= }，返回同形态数组
--------------------------------------------------------------------------------
function Server.handleFrame(role, frame)
    frame = frame or {}
    local Logic = loadLogic()
    local frames = Logic.handleFrame(role, frame.cmdID or 0, frame.subID or 0, frame.data or "", {})
    return frames or {}
end

--------------------------------------------------------------------------------
-- 日志
--------------------------------------------------------------------------------
function Server.log(msg)
    print("OFFLINE| " .. tostring(msg))
end

Server.debug_ = true

return Server
