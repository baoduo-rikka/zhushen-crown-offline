--------------------------------------------------------------------------------
-- logic-json.lua —— 极简 JSON 编解码（仅用于无 cjson 的裸 LuaJIT 单测）
--
-- 生产环境（真机）走客户端自带的 cjson，本文件只在测试环境被 logic-env.lua
-- 通过 package.preload["cjson"] 注入。
--
-- 支持：nil / boolean / number / string / table(数组或对象)
-- 数组判定：table 的 1..n 连续整数键且无其他键。
-- 注意：空表统一编码为 {}（JSON 无法区分空数组/空对象，与 cjson 默认一致）。
--------------------------------------------------------------------------------

local M = {}

local function is_array(t)
    local n = 0
    for k in pairs(t) do
        if type(k) ~= "number" then return false end
        n = n + 1
    end
    if n == 0 then return false end
    for i = 1, n do
        if t[i] == nil then return false end
    end
    return true
end

local escape_map = {
    ['"'] = '\\"', ['\\'] = '\\\\', ['\b'] = '\\b', ['\f'] = '\\f',
    ['\n'] = '\\n', ['\r'] = '\\r', ['\t'] = '\\t',
}

local function esc(s)
    return (s:gsub('[%z\1-\31\\"]', function(c)
        local m = escape_map[c]
        if m then return m end
        return string.format('\\u%04x', c:byte())
    end))
end

local encode_value

local function encode_table(t)
    if is_array(t) then
        local out = {}
        for i = 1, #t do out[i] = encode_value(t[i]) end
        return '[' .. table.concat(out, ',') .. ']'
    end
    local out = {}
    for k, v in pairs(t) do
        if type(k) == "number" then k = tostring(k) end
        if type(k) == "string" then
            out[#out + 1] = '"' .. esc(k) .. '":' .. encode_value(v)
        end
    end
    table.sort(out)  -- 稳定输出，便于 diff
    return '{' .. table.concat(out, ',') .. '}'
end

encode_value = function(v)
    local tv = type(v)
    if v == nil then return "null" end
    if tv == "boolean" then return v and "true" or "false" end
    if tv == "number" then
        if v ~= v or v == math.huge or v == -math.huge then return "null" end
        if v == math.floor(v) and math.abs(v) < 2 ^ 53 then
            return string.format("%d", v)
        end
        return string.format("%.17g", v)
    end
    if tv == "string" then return '"' .. esc(v) .. '"' end
    if tv == "table" then return encode_table(v) end
    error("logic-json: 无法编码类型 " .. tv)
end

function M.encode(v)
    return encode_value(v)
end

-- ---- decoder ----

local function skip_ws(s, i)
    while true do
        local c = s:sub(i, i)
        if c == " " or c == "\t" or c == "\n" or c == "\r" then i = i + 1 else return i end
    end
end

local parse_value

local function parse_string(s, i)
    -- 假定 s:sub(i,i) == '"'
    i = i + 1
    local buf = {}
    while true do
        local c = s:sub(i, i)
        if c == "" then error("logic-json: 字符串未闭合") end
        if c == '"' then return table.concat(buf), i + 1 end
        if c == "\\" then
            local e = s:sub(i + 1, i + 1)
            if e == "u" then
                local hex = s:sub(i + 2, i + 5)
                local code = tonumber(hex, 16)
                -- 只处理 BMP 基本区（够用；中文键/值走 UTF-8 原字节，不会进这里）
                if code and code < 128 then
                    buf[#buf + 1] = string.char(code)
                elseif code and code < 2048 then
                    buf[#buf + 1] = string.char(192 + math.floor(code / 64), 128 + code % 64)
                else
                    buf[#buf + 1] = string.char(224 + math.floor(code / 4096),
                        128 + math.floor(code / 64) % 64, 128 + code % 64)
                end
                i = i + 6
            else
                local m = { b = "\b", f = "\f", n = "\n", r = "\r", t = "\t",
                            ['"'] = '"', ["\\"] = "\\", ["/"] = "/" }
                buf[#buf + 1] = m[e] or e
                i = i + 2
            end
        else
            buf[#buf + 1] = c
            i = i + 1
        end
    end
end

local function parse_number(s, i)
    local j = i
    while true do
        local c = s:sub(j, j)
        if c:match("[%d%.eE%+%-]") then j = j + 1 else break end
    end
    local num = tonumber(s:sub(i, j - 1))
    if not num then error("logic-json: 非法数字 " .. s:sub(i, j - 1)) end
    return num, j
end

local function parse_array(s, i)
    i = i + 1
    local arr = {}
    i = skip_ws(s, i)
    if s:sub(i, i) == "]" then return arr, i + 1 end
    while true do
        local v
        v, i = parse_value(s, skip_ws(s, i))
        arr[#arr + 1] = v
        i = skip_ws(s, i)
        local c = s:sub(i, i)
        if c == "," then i = i + 1
        elseif c == "]" then return arr, i + 1
        else error("logic-json: 数组内期望 , 或 ]，实际 " .. c) end
    end
end

local function parse_object(s, i)
    i = i + 1
    local obj = {}
    i = skip_ws(s, i)
    if s:sub(i, i) == "}" then return obj, i + 1 end
    while true do
        i = skip_ws(s, i)
        if s:sub(i, i) ~= '"' then error("logic-json: 对象键必须是字符串") end
        local k
        k, i = parse_string(s, i)
        i = skip_ws(s, i)
        if s:sub(i, i) ~= ":" then error("logic-json: 期望 :") end
        i = skip_ws(s, i + 1)
        local v
        v, i = parse_value(s, i)
        obj[k] = v
        i = skip_ws(s, i)
        local c = s:sub(i, i)
        if c == "," then i = i + 1
        elseif c == "}" then return obj, i + 1
        else error("logic-json: 对象内期望 , 或 }，实际 " .. c) end
    end
end

parse_value = function(s, i)
    local c = s:sub(i, i)
    if c == "{" then return parse_object(s, i) end
    if c == "[" then return parse_array(s, i) end
    if c == '"' then return parse_string(s, i) end
    if c == "t" then
        if s:sub(i, i + 3) == "true" then return true, i + 4 end
    end
    if c == "f" then
        if s:sub(i, i + 4) == "false" then return false, i + 5 end
    end
    if c == "n" then
        if s:sub(i, i + 3) == "null" then return nil, i + 4 end
    end
    if c:match("[%d%-]") then return parse_number(s, i) end
    error("logic-json: 无法解析的字符 " .. c .. " @ " .. i)
end

function M.decode(s)
    if type(s) ~= "string" then error("logic-json: decode 需要字符串") end
    local v, i = parse_value(s, skip_ws(s, 1))
    i = skip_ws(s, i)
    if i <= #s then error("logic-json: 尾部有多余内容 @" .. i) end
    return v
end

M.null = nil

return M
