# protocol/ —— 离线服务端协议层（proto-dev）

> 本目录的实现都基于 **libcocos2dlua.so 的汇编实证**，不是推断。
> 契约文档 `文档/01-离线架构与接口契约.md` 是上位约束；本文只记本目录的用法与实证结论。

## 文件

| 文件 | 作用 |
|---|---|
| `frame.lua` | 裸帧编解码 `[cmdID:int16 LE][subID:int16 LE][payload]`，**无长度前缀** |
| `bytearray.lua` | 纯 Lua 的 ByteArray 兼容对象 + native 适配（默认走纯 Lua，见下） |
| `pb.lua` | 复用客户端 protobuf：`serialize/parse/new/class` + `(cmd,sub) -> 消息类` 映射 |
| `router.lua` | `on/dispatch/dispatchFrames/dispatchRawFrames`（契约 §4.4 + `ctx.respond`） |
| `classmap.lua` | **自动生成**：277 条已校验的 `(cmd,sub) -> 类` 映射（请求方向） |
| `gen_classmap.py` | 生成 `classmap.lua`；客户端升级后重跑 |

## 跑测试

```
python 测试/proto-run.py            # 推荐（Python 版，避免 PowerShell 5.1 编码坑）
python 测试/proto-run.py frame      # 子串过滤
powershell -File 测试/proto-run.ps1 # 等价（ASCII-only，也已验证）
```
5 个脚本，398 项断言：`proto-frame`(120) `proto-pb-roundtrip`(108) `proto-bytearray`(98) `proto-async`(72) `proto-bytearray-probe`。

## 三条必须记住的实证结论

### 1. 帧长 = `getPos()`，**不是** `getLength()`
* `ByteArray::increaseSize(int)`（asm 854684）：`size >= n` 时**只把 pos 清 0，size 不缩小**。
  客户端 `sendMessage` 用的是 `ByteArray:getInstance()` 单例 + `increaseSize(dataLen+4)`，
  所以**先发大帧再发小帧**时 `getLength()` 会比真实帧长大，按它读会带出陈旧尾巴。
* Lua `Socket:send` 绑定（asm sub_79412C）自己就是把 `[X0+0x34]`（pos）当长度交给底层。
* `pos` = `increaseSize` 归零后 `writeInt16×2 + writeData` 推进的字节数 = **恰好 4 + payloadLen**。

### 2. Lua 可见的 ByteArray 方法**只有 22 个**
`lua_register_ByteArray` 的字符串表（asm 820255-820460）：
```
new readInt32 readUInt32 readInt16 readUInt16 readInt8 readUInt8
readString readData writeInt32 writeInt16 writeInt8 writeBuf writeString
writeData getPos setPos getLength getInstance increaseSize subBuffer emptyBuffer
```
**`getBuffer` / `readByte` / `writeByte` / `create` / `leftLength` 不在 Lua 绑定里**
（它们只在 C++ 符号表里）→ 任何 `ba:getBuffer()` / `ByteArray:create(...)` 在真机上必抛错。
* `readInt16` **存在**（= `readShort` + `SXTH` 符号扩展，返回**有符号**值）。
* `readData(n)` 越界返回 **nil**；`readInt16()` 越界返回 **0**（都不抛错）。
* `ByteArray:new(n)` = `create(NULL, n, true)`，**每次新实例**；`getInstance()` 才是全局单例。

### 3. 响应对象的 `getLength()` 必须**恰好等于帧长**
`BaseState.dec:7-12` 是这么消费的：
```lua
local cmdID = byteArray:readInt16()
local subID = byteArray:readInt16()
local arrLen = byteArray:getLength()      -- 拿它当帧长
local arrData = byteArray:readData(arrLen - 4)
```
size 偏大 → 读到尾部垃圾；size 偏小 → `readData` 返回 nil → 客户端 `ParseFromString(nil)` 崩。
`bytearray.create()` 默认返回**纯 Lua 独立对象**（`size == #frame`、`pos == 0`），天然满足。

## 默认走纯 Lua 对象（这是刻意的）
`onDataArrive` 只调方法、不做类型检查、不交给原生层 ⇒ 纯 Lua 表 100% 兼容。
这消掉了「与原生对象交互」这个唯一高风险面，并让协议层能在无 Cocos 的 LuaJIT 下回归。
native 路径保留为开关：`bytearray.setPreferNative(true)`（带自校验探针 `probeNative()`，
任何一步不符预期就自动退回纯 Lua）。真机探针见 `测试/proto-bytearray-probe.lua`。

## `(cmd, sub) -> 消息类` 必须查 `classmap.lua`
客户端 subID 常量名与消息类名**并不一致**：实测 860 个 `e*` 常量里 **369 个（43%）**
按「e + 类名」猜不出来，**且猜错不报错**，只会静默解析出全默认值的消息。反例：
```
eRestCSC(1065)             -> UserRestCSC
eCreateActorGroupCSC(1020) -> CreateActorGroupCS
eCreateUserSC(1000)        -> CreateUserMsgSC
eSubmitResCS(MapMsg,1008)  -> GamePassMsg_pb.GamePassSubmitTaskCS   ← 跨模块发送
```
```lua
local pb = require("offline.protocol.pb")
local cls, mod, clsName = pb.classFor(cmdID, subID)   -- 优先 classmap，兜底命名约定
local msg, err = pb.parseFrame(cmdID, subID, payload)
pb.describe(cmdID, subID)   -- "LoginMsg_pb.LoginReq(2000/1001)"；兜底路径会打 "?"
```
* `classmap.lua` 只覆盖**请求方向**。响应方向客户端按 cmdID 挂模块函数、再在函数内按
  subID 分支（`RunGameState.dec:46`），源码里没有 `(subID -> 类名)` 的成对写法，
  无法机械抽取 ⇒ **响应类名由 logic 层显式给出**。
* `classmap.lua` 末尾的 `BROKEN` 段记录了 **5 个客户端发包点**引用了不存在的常量与类
  （`eLearnSkillCS` / `eUpgradeSkillCS` / `eSubmitTaskCS` / `eGetBasicInfoCS` / `eSetLeagueCSC`），
  它们在客户端根本发不出去，离线服务端不必实现。
* 客户端升级后重跑：`python 服务端/protocol/gen_classmap.py`（自动定位 decrypted，
  也可 `--decrypted <路径>`）。`pb.buildErrors` / `BROKEN` 会立刻暴露协议漂移。

## 序列化两条铁律
1. **必须用 `SerializePartialToString()`**：`SerializeToString` → `IsInitialized` →
   `FindInitializationErrors`，而 `protobuf.dec:747-752` 写的是 `errors.append(...)`，
   `errors` 是普通 Lua 表 → 只要有 required 字段没赋值就崩。
2. **帧长取 `#序列化字节`，不要用 `msg:ByteSize()`**：ByteSize 有缓存且不因嵌套子消息
   修改而失效（实测 `#bytes == 8` 而 `ByteSize() == 4`）。
   `pb.serialize/pb.size` 和 `logic/pbwrap.lua` 都已封装正确路径。

## 帧长度与入队（曾出过的 bug）
`logic` 层返回的 `f.data` 只是 **payload**，不含 4 字节头。
`core/server.lua` 入队前**必须** `FrameCodec.encode(f.cmdID, f.subID, f.data)`，
否则客户端会把 payload 前 4 字节当成 cmdID/subID 读，所有 SC 帧错位。
（另：payload 允许是**空串** —— 全默认字段的消息序列化后就是 0 字节，判据用 `f.data ~= nil`。）

## LuaJIT 2.1 没有 `string.pack`
实测 `luajit -e "print(type(string.pack))"` → `nil`（那是 Lua 5.3 的）。
所以 int16 一律用 `string.char/byte` + 算术手写小端，**不依赖 `bit` 库**，
保证同一份代码在 LuaJIT / Lua 5.1 / 5.3 下行为一致。
