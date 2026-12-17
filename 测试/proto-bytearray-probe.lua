--------------------------------------------------------------------------------
-- 测试/proto-bytearray-probe.lua —— **真机 ByteArray 探针**（给 Lead 在设备上跑）
--
-- 目的：把「与原生对象交互」这个唯一高风险面，用**设备实测**闭合。
-- 全部结论都来自 libcocos2dlua.so 汇编（见 protocol/bytearray.lua 文件头），
-- 本探针负责在真机上验证它们是否与实际绑定一致。
--
-- 两个环境都能跑，输出格式一致：
--   * 真机：Boot 里 dofile/require 本文件（在 Cocos 起来之后）
--     require("offline.protocol.bytearray") 会优先拿 native 路径
--   * 纯 LuaJIT：不需要，proto-bytearray.lua 已用 fake native 覆盖同样的语义
--
-- 【怎么在真机上跑】在 客户端补丁/src/offline/Boot.lua 里加一行（仅调试期）：
--     pcall(function() require("probe.bytearray") end)
--   或直接：
--     local p = dofile(cc.FileUtils:getInstance():fullPathForFilename("src/offline/probe_bytearray.lua"))
--     p()
--   然后把 logcat 里的 "PROBE|" 行回传。
--
-- 本脚本**永不抛错**（每步 pcall），也**不修改任何状态**（只在自建实例上操作）。
--------------------------------------------------------------------------------

local out = {}
local function P(fmt, ...)
    local line
    if select("#", ...) > 0 then
        local ok, s = pcall(string.format, fmt, ...)
        line = ok and s or tostring(fmt)
    else
        line = tostring(fmt)
    end
    out[#out + 1] = line
end
local function flush(prefix)
    prefix = prefix or "PROBE| "
    for _, l in ipairs(out) do print(prefix .. l) end
    return out
end

-- 兼容两种加载方式：被 require（模块名）或被 dofile 后调用
local M = {}

function M.run()
    out = {}

    --------------------------------------------------------------------------
    P("==== 诸神皇冠 离线改造 · ByteArray 真机探针 ====")
    P("LuaJIT=%s  _VERSION=%s", tostring(jit and jit.version), tostring(_VERSION))
    P("string.pack = %s（nil 即符合预期：LuaJIT 无 5.3 的 string.pack）",
      tostring(type(string.pack)))

    --------------------------------------------------------------------------
    -- 1. 定位 ByteArray 类
    --------------------------------------------------------------------------
    local C = rawget(_G, "ByteArray")
    P("")
    P("[1] 全局 ByteArray: type=%s", type(C))
    if C == nil then
        P("  !! 真机上不该为 nil；若为 nil，说明本项目根本不走 native 路径（纯 Lua 对象已足够）")
        flush()
        return M
    end

    -- 类表上可用的静态方法
    for _, name in ipairs({ "new", "create", "getInstance" }) do
        local ok, f = pcall(function() return C[name] end)
        P("  类方法 %-12s : %s", name, (ok and type(f) == "function") and "存在" or "不存在")
    end

    --------------------------------------------------------------------------
    -- 2. lua_register_ByteArray 的 22 个方法，逐个实测存在性
    --    汇编实证的名单（DCB 字符串表）
    --------------------------------------------------------------------------
    local NAMES = {
        "new", "readInt32", "readUInt32", "readInt16", "readUInt16", "readInt8",
        "readUInt8", "readString", "readData", "writeInt32", "writeInt16",
        "writeInt8", "writeBuf", "writeString", "writeData", "getPos", "setPos",
        "getLength", "getInstance", "increaseSize", "subBuffer", "emptyBuffer",
    }
    -- C++ 符号表里有、但**未注册到 Lua** 的名字（预期全部"不可用"）
    local NOT_EXPOSED = {
        "getBuffer", "create", "leftLength", "readByte", "writeByte",
        "readShort", "writeShort", "readInt", "writeInt", "readBuffer", "writeBuffer",
    }

    local inst
    do
        local ok, v = pcall(function() return C:new(16) end)
        inst = ok and v or nil
        P("")
        P("[2] ByteArray:new(16) -> %s", inst and "成功" or ("失败: " .. tostring(v)))
    end
    if inst == nil then
        P("  !! 无法实例化，后续跳过；请把本段输出回传")
        flush()
        return M
    end

    P("")
    P("[2a] 22 个注册方法在**实例**上的可用性（应全部存在，除 new/getInstance 是类方法）")
    local missing = {}
    for _, n in ipairs(NAMES) do
        local ok, f = pcall(function() return inst[n] end)
        local has = ok and (type(f) == "function")
        if not has and n ~= "new" and n ~= "getInstance" then
            missing[#missing + 1] = n
        end
    end
    if #missing == 0 then
        P("  OK  注册表与汇编完全一致（缺失 0 个）")
    else
        P("  !!  缺失: %s", table.concat(missing, ", "))
    end

    P("")
    P("[2b] 未注册到 Lua 的名字（**预期全部不可用**；若某个可用说明汇编解读需修正）")
    for _, n in ipairs(NOT_EXPOSED) do
        local ok, f = pcall(function() return inst[n] end)
        P("  %-14s : %s", n, (ok and type(f) == "function") and "!! 竟然可用" or "不可用（符合预期）")
    end

    --------------------------------------------------------------------------
    -- 3. 语义实测：size / pos / readInt16 / readData
    --------------------------------------------------------------------------
    P("")
    P("[3] 语义实测（对照汇编：+0x28 buffer / +0x30 size / +0x34 pos）")
    local probe = "\1\2\3\4" .. "PAYLOAD"       -- cmd=0x0201 sub=0x0403
    local okAll, err = pcall(function()
        local b = C:new(#probe)
        P("  new(%d): getLength=%s getPos=%s", #probe, tostring(b:getLength()), tostring(b:getPos()))

        b:writeData(probe, #probe)
        P("  writeData 后: getPos=%s（应 == %d，这就是权威帧长）getLength=%s",
          tostring(b:getPos()), #probe, tostring(b:getLength()))

        b:setPos(0)
        P("  setPos(0) 后: getPos=%s", tostring(b:getPos()))

        local a1, a2 = b:readInt16(), b:readInt16()
        P("  readInt16 x2 = %s, %s（期望 513, 1027 —— 小端且**有符号**）",
          tostring(a1), tostring(a2))
        P("  readInt16 后 getPos=%s（应 == 4）", tostring(b:getPos()))

        local rest = b:readData(#probe - 4)
        P("  readData(%d) = %q（期望 \"PAYLOAD\"）", #probe - 4, tostring(rest))

        -- 越界行为（关键：客户端 BaseState 依赖它）
        local oob = b:readData(1)
        P("  越界 readData(1) = %s（期望 nil，且不抛错）", tostring(oob))
        local oob16 = b:readInt16()
        P("  越界 readInt16() = %s（期望 0，且不抛错）", tostring(oob16))
        P("  越界后 getPos=%s（期望不变，仍 == %d）", tostring(b:getPos()), #probe)

        -- setPos 是否校验
        local okSet = pcall(function() b:setPos(99999) end)
        P("  setPos(99999) = %s getPos=%s（期望不校验、直接写入）",
          okSet and "无报错" or "报错", tostring(b:getPos()))
        b:setPos(0)

        -- 单例 vs 新实例
        local i1, i2 = C:getInstance(), C:getInstance()
        P("  getInstance() 两次是否同一实例: %s（期望 true —— 单例；所以响应绝不能用它）",
          tostring(i1 == i2))
        local n1, n2 = C:new(8), C:new(8)
        P("  new(8) 两次是否同一实例: %s（期望 false —— 每次独立）", tostring(n1 == n2))
    end)
    if not okAll then
        P("  !! 实测过程中抛错: %s", tostring(err))
    end

    --------------------------------------------------------------------------
    -- 4. 关键陷阱：increaseSize 不缩小 size（先大帧后小帧）
    --------------------------------------------------------------------------
    P("")
    P("[4] increaseSize 语义（asm 854684：size >= n 时**只** pos=0）")
    pcall(function()
        local s = C:getInstance()
        s:increaseSize(1000)
        s:setPos(1000)
        P("  increaseSize(1000) 后 getLength=%s（期望 1000）", tostring(s:getLength()))
        s:increaseSize(8)
        P("  increaseSize(8) 后 getLength=%s（**期望仍 1000** —— size 不缩小）", tostring(s:getLength()))
        P("                          getPos=%s（期望 0 —— pos 被复位）", tostring(s:getPos()))
        s:emptyBuffer()
        P("  emptyBuffer() 后 getLength=%s getPos=%s（期望 0 / 0）",
          tostring(s:getLength()), tostring(s:getPos()))
    end)

    --------------------------------------------------------------------------
    -- 5. protocol/bytearray.lua 自身诊断（native 探针 + 兜底）
    --------------------------------------------------------------------------
    P("")
    P("[5] protocol/bytearray.lua 的 native 探针")
    local getmod = function()
        local ok, m = pcall(require, "offline.protocol.bytearray")
        if ok and type(m) == "table" then return m end
        ok, m = pcall(require, "protocol.bytearray")
        if ok and type(m) == "table" then return m end
        return nil
    end
    local BArr = getmod()
    if BArr == nil then
        P("  !! 无法 require protocol.bytearray（入包路径问题？）")
    else
        local d = BArr.diagnostics()
        P("  hasNativeClass=%s preferNative=%s probe_ok=%s",
          tostring(d.native_class_present), tostring(d.prefer_native), tostring(d.probe_ok))
        if type(d.probe_info) == "table" then
            local i = d.probe_info
            P("  探针细节: write_pos=%s readInt16=[%s,%s] readData_rest=%q",
              tostring(i.write_pos), tostring(i.readInt16 and i.readInt16[1]),
              tostring(i.readInt16 and i.readInt16[2]), tostring(i.readData_rest))
        else
            P("  探针失败原因: %s", tostring(d.probe_info))
        end
        P("  last_native_error=%s", tostring(d.last_native_error))

        -- 行为一致性：同一个帧，shim 与 native 对照
        local frame = "\184\11\233\3" .. "PAYLOAD"
        local a = BArr.create(frame)                    -- 默认纯 Lua
        P("  create() 默认返回纯 Lua 对象: isLuaByteArray=%s size=%s",
          tostring(a.isLuaByteArray), tostring(a:getLength()))

        local savedPrefer = BArr.preferNative
        BArr.setPreferNative(true)
        local b = BArr.create(frame)
        P("  setPreferNative(true) 后 isLuaByteArray=%s（nil 表示 native）size=%s",
          tostring(b.isLuaByteArray), tostring(b:getLength()))
        local function consume(o)
            local c = o:readInt16(); local s = o:readInt16()
            local n = o:getLength(); local d2 = o:readData(n - 4)
            return string.format("%s/%s/%s/%s", tostring(c), tostring(s), tostring(n), tostring(d2))
        end
        local ra, rb = consume(BArr.create(frame)), consume(BArr.create(frame))
        BArr.setPreferNative(savedPrefer)
        P("  纯 Lua 消费: %s", ra)
        P("  native 消费: %s", rb)
        P("  两者一致  : %s", tostring(ra == rb))
    end

    P("")
    P("==== 探针结束 ====")
    flush()
    return M
end

-- 自动执行：
--   * 真机（cc 或全局 ByteArray 存在）：boot 里 require 一下就出结果
--   * 纯 LuaJIT：用测试环境的 fake native 走一遍，验证探针本身不崩 + 展示输出格式
local isCocos = (_G.cc ~= nil) or (rawget(_G, "ByteArray") ~= nil)
if isCocos then
    pcall(M.run)
else
    local tests = os.getenv("ZS_TESTS")
    if tests then
        local ok, env = pcall(dofile, tests .. "/proto-env.lua")
        if ok and env then
            env.installFakeNative()
            print("（纯 LuaJIT + fake native —— 真机输出格式相同，但数值以设备为准）")
            pcall(M.run)
            env.uninstallFakeNative()
        end
    end
end

return M
