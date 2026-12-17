--------------------------------------------------------------------------------
-- logic-pbshim.lua —— 纯 Lua 实现的 `pb` C 模块等价物（仅用于离线单测）
--
-- 背景：客户端 decrypted/assets/src/protobuf/*.dec 是 protoc-gen-lua 的纯 Lua
-- 实现，但底层原语 `require "pb"` 走 C 模块。本文件用纯 Lua(+LuaJIT ffi)
-- 复刻这 9 个原语，使离线服务端逻辑能在**不启动 Cocos** 的 LuaJIT 下跑单测。
--
-- 调用点证据（行号来自 诸神皇冠_反汇编/decrypted/assets/src/protobuf/）：
--   encoder.dec:215  local _EncodeVarint = pb.varint_encoder
--   encoder.dec:216  local _EncodeSignedVarint = pb.signed_varint_encoder
--   encoder.dec:302  local struct_pack = pb.struct_pack
--   decoder.dec:30   local _DecodeVarint = pb.varint_decoder
--   decoder.dec:31   local _DecodeSignedVarint = pb.signed_varint_decoder
--   decoder.dec:36   ReadTag = pb.read_tag
--   decoder.dec:109  local struct_unpack = pb.struct_unpack
--   wire_format.dec:48-51  pb.zig_zag_encode32 / decode32 / encode64 / decode64
--
-- 约定（由调用方决定，已核对）：
--   * varint 解码的 `pos` 是 **0-based**，指向待读字节；返回新的 0-based pos。
--     证据 decoder.dec:181-186:
--        size, pos = DecodeVarint(buffer, pos)
--        new_pos = pos + size
--        value = sub(buffer, pos + 1, new_pos)
--   * varint 编码的 `write` 是一个 chunk 接收函数，chunk 可直接被
--     table.concat 拼接。证据 encoder.dec:219-225:
--        local out = {}; local write = function(value) out[#out+1] = value end
--        _EncodeSignedVarint(write, value); return table.concat(out)
--   * struct_pack(write, format, value) —— format 是 string.byte('I'/'Q'/'i'/'q'/'f'/'d')。
--     证据 encoder.dec:302,318-321:
--        local struct_pack = pb.struct_pack   -- (write, format, value)
--        struct_pack(write, format, element)
--   * struct_unpack(format, buffer, pos) —— 0-based pos，返回单个数值。
--     证据 decoder.dec:109-114:
--        local struct_unpack = pb.struct_unpack
--        local result = struct_unpack(format, buffer, pos)
--------------------------------------------------------------------------------

local M = {}

local floor = math.floor
local char = string.char
local byte = string.byte
local sub = string.sub

local TWO32 = 4294967296        -- 2^32
local TWO64 = 18446744073709551616 -- 2^64（double 可精确表示）

--------------------------------------------------------------------------------
-- 64 位拆分工具：Lua number 是 double，>2^53 会丢精度，
-- 因此所有运算是 (lo, hi) 双 32 位字的形式，全程不超过 2^53。
--------------------------------------------------------------------------------

-- 把非负 Lua number 拆成 (lo, hi)
local function split64(v)
    local lo = v % TWO32
    local hi = floor(v / TWO32)
    return lo, hi
end

-- 把负数按 64 位二进制补码拆成 (lo, hi)
local function twos_complement(v)
    local neg = -v                      -- 正数
    local nlo = neg % TWO32
    local nhi = floor(neg / TWO32)
    local lo = (TWO32 - nlo) % TWO32
    local hi = (TWO32 - nhi - (nlo == 0 and 0 or 1)) % TWO32
    return lo, hi
end

-- (lo, hi) / 128 -> (qlo, qhi, remainder)
local function divmod128(lo, hi)
    local qhi = floor(hi / 128)
    local rhi = hi % 128
    local t = rhi * TWO32 + lo           -- <= 127*2^32 + 2^32  < 2^53，精确
    local qlo = floor(t / 128)
    return qlo, qhi, t % 128
end

-- 以最小字节数写出 (lo, hi) 的 base-128 varint
local function emit64(write, lo, hi)
    while true do
        local qlo, qhi, r = divmod128(lo, hi)
        if qlo == 0 and qhi == 0 then
            write(char(r))
            return
        end
        write(char(r + 128))
        lo, hi = qlo, qhi
    end
end

--------------------------------------------------------------------------------
-- varint 编码
--------------------------------------------------------------------------------

-- pb.varint_encoder(write, value) —— 无符号 varint（负值按 64 位补码处理）
function M.varint_encoder(write, value)
    local lo, hi
    if value < 0 then
        lo, hi = twos_complement(value)
    else
        lo, hi = split64(value)
    end
    emit64(write, lo, hi)
end

-- pb.signed_varint_encoder(write, value) —— 有符号 varint。
-- protobuf 规定 int32 负数必须符号扩展到 64 位（10 字节），这与客户端 C 模块一致。
function M.signed_varint_encoder(write, value)
    local lo, hi
    if value < 0 then
        lo, hi = twos_complement(value)
    else
        lo, hi = split64(value)
    end
    emit64(write, lo, hi)
end

--------------------------------------------------------------------------------
-- varint 解码
--------------------------------------------------------------------------------

-- 返回 value, newpos, lo, hi。lo/hi 供有符号解码精确还原负数。
function M.varint_decoder(buffer, pos)
    local lo, hi = 0, 0
    local shift = 0
    while true do
        local b = byte(buffer, pos + 1)
        if not b then
            error("pb.varint_decoder: truncated varint at pos " .. pos)
        end
        pos = pos + 1
        local payload = b % 128
        if shift < 28 then
            lo = lo + payload * 2 ^ shift
        elseif shift == 28 then
            lo = lo + (payload % 16) * 2 ^ 28
            hi = hi + floor(payload / 16)
        else
            hi = hi + payload * 2 ^ (shift - 32)
        end
        if b < 128 then
            break
        end
        shift = shift + 7
        if shift > 63 then
            error("pb.varint_decoder: varint longer than 10 bytes")
        end
    end
    return lo + hi * TWO32, pos, lo, hi
end

-- 有符号 varint 解码：用 lo/hi 做精确的 64 位补码还原
-- （直接对 >2^53 的 double 做减法会得到错误结果，例如 -1 会变成 0）
function M.signed_varint_decoder(buffer, pos)
    local _, newpos, lo, hi = M.varint_decoder(buffer, pos)
    if hi >= 0x80000000 then
        -- 负数：取二进制补码的相反数
        local nlo = (TWO32 - lo) % TWO32
        local borrow = (lo == 0) and 0 or 1
        local nhi = (TWO32 - hi - borrow) % TWO32
        return -(nlo + nhi * TWO32), newpos
    end
    return lo + hi * TWO32, newpos
end

-- pb.read_tag(buffer, pos) -> tag_bytes(string), newpos
--
-- 【关键：返回的是**标签的原始字节串**，不是数字！】
-- 证据链：
--   protobuf.dec:307-308
--       local tag_bytes = encoder.TagBytes(field_descriptor.number, wiretype)
--       message_meta._decoders_by_tag[tag_bytes] = ...
--   protobuf.dec:675-676
--       tag_bytes, new_pos = ReadTag(buffer, pos)
--       field_decoder = decoders_by_tag[tag_bytes]
--   而 decoder.dec:36 `ReadTag = pb.read_tag`。
-- => `_decoders_by_tag` 用的是**字符串键**（TagBytes 的产物），
--    所以 read_tag 必须返回同一个字节串；返回数字会让所有字段都落到
--    SkipField 分支（表现为「解析成功但字段全是默认值」）。
function M.read_tag(buffer, pos)
    local start = pos
    local b
    repeat
        pos = pos + 1
        b = byte(buffer, pos)
        if not b then
            error("pb.read_tag: truncated tag at pos " .. tostring(start))
        end
    until b < 128
    return sub(buffer, start + 1, pos), pos
end

--------------------------------------------------------------------------------
-- zigzag
--------------------------------------------------------------------------------

function M.zig_zag_encode32(n)
    if n >= 0 then return n * 2 end
    return -n * 2 - 1
end

function M.zig_zag_decode32(n)
    if n % 2 == 0 then return n / 2 end
    return -(n + 1) / 2
end

M.zig_zag_encode64 = M.zig_zag_encode32
M.zig_zag_decode64 = M.zig_zag_decode32

--------------------------------------------------------------------------------
-- struct (fixed32/fixed64/float/double)，小端
-- format 码来自 encoder.dec:362-368 的 string.byte('I'|'Q'|'i'|'q'|'f'|'d')
--------------------------------------------------------------------------------

local STRUCT_INFO = {
    [73] = { size = 4, ctype = "uint32_t" }, -- 'I'
    [81] = { size = 8, ctype = "uint64_t" }, -- 'Q'
    [105] = { size = 4, ctype = "int32_t" }, -- 'i'
    [113] = { size = 8, ctype = "int64_t" }, -- 'q'
    [102] = { size = 4, ctype = "float" },   -- 'f'
    [100] = { size = 8, ctype = "double" },  -- 'd'
}

local ffi_ok, ffi = pcall(require, "ffi")
if not ffi_ok then ffi = nil end

local ctype_cache = {}
local function get_ctype(name)
    local t = ctype_cache[name]
    if not t then
        t = ffi.typeof(name .. "[1]")
        ctype_cache[name] = t
    end
    return t
end

-- pb.struct_pack(write, format, value)
function M.struct_pack(write, format, value)
    local info = STRUCT_INFO[format]
    if not info then
        error("pb.struct_pack: unsupported format code " .. tostring(format))
    end
    if not ffi then
        error("pb.struct_pack: 需要 LuaJIT ffi（本机 LuaJIT 已具备）")
    end
    local arr = get_ctype(info.ctype)(value)
    write(ffi.string(arr, info.size))
end

-- pb.struct_unpack(format, buffer, pos) -> value
function M.struct_unpack(format, buffer, pos)
    local info = STRUCT_INFO[format]
    if not info then
        error("pb.struct_unpack: unsupported format code " .. tostring(format))
    end
    if not ffi then
        error("pb.struct_unpack: 需要 LuaJIT ffi（本机 LuaJIT 已具备）")
    end
    local arr = get_ctype(info.ctype)()
    ffi.copy(arr, sub(buffer, pos + 1, pos + info.size), info.size)
    return tonumber(arr[0])
end

return M
