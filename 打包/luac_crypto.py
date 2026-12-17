#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""luac_crypto.py —— 《诸神皇冠》 assets 内 .luac 的 XXTEA 加解密

结论（2026-12-07 实测，新包 2.1.36.87091 与旧包 2.1.36.83375 一致）：

  * 每个 .luac 前 8 字节是固定头 `62 6E 71 73 74 58 58 58` = ASCII "bnqstXXX"
  * 头之后是 **标准 XXTEA** 密文，按 4 字节小端字序列处理
  * 密钥 = "wzlgame" 补零到 16 字节（4 个字）
  * 解密结果就是 **明文 Lua 源码**（不是字节码）—— 所以整条流水线
    根本不需要反编译，解开即可直接当 .lua 读写。

用法：
    python luac_crypto.py dec <in.luac> <out.lua>
    python luac_crypto.py enc <in.lua> <out.luac>

被 build_stage.py / pack_offline_apk.py import 使用。
"""

import os
import struct
import sys

MAGIC = b"bnqstXXX"
KEY = b"wzlgame".ljust(16, b"\0")
DELTA = 0x9E3779B9
MASK = 0xFFFFFFFF


def _key_words(key):
    if len(key) != 16:
        raise ValueError("XXTEA key 必须 16 字节，实际 %d" % len(key))
    return list(struct.unpack("<4I", key))


def _encrypt_words(v, k):
    n = len(v)
    if n < 2:
        return list(v)
    v = list(v)
    rounds = 6 + 52 // n
    total = (rounds * DELTA) & MASK
    s = 0
    y = v[0]
    while True:
        s = (s + DELTA) & MASK
        e = (s >> 2) & 3
        for p in range(n - 1):
            z = v[p + 1]
            v[p] = (v[p] + ((((z >> 5) ^ (y << 2)) + ((y >> 3) ^ (z << 4))) ^ ((s ^ y) + (k[(p & 3) ^ e] ^ z)))) & MASK
            y = v[p]
        z = v[0]
        p = n - 1
        v[p] = (v[p] + ((((z >> 5) ^ (y << 2)) + ((y >> 3) ^ (z << 4))) ^ ((s ^ y) + (k[(p & 3) ^ e] ^ z)))) & MASK
        y = v[p]
        if s == total:
            break
    return v


def _decrypt_words(v, k):
    n = len(v)
    if n < 2:
        return list(v)
    v = list(v)
    rounds = 6 + 52 // n
    s = (rounds * DELTA) & MASK
    y = v[0]
    while s:
        e = (s >> 2) & 3
        for p in range(n - 1, 0, -1):
            z = v[p - 1]
            v[p] = (v[p] - ((((z >> 5) ^ (y << 2)) + ((y >> 3) ^ (z << 4))) ^ ((s ^ y) + (k[(p & 3) ^ e] ^ z)))) & MASK
            y = v[p]
        z = v[n - 1]
        v[0] = (v[0] - ((((z >> 5) ^ (y << 2)) + ((y >> 3) ^ (z << 4))) ^ ((s ^ y) + (k[e] ^ z)))) & MASK
        y = v[0]
        s = (s - DELTA) & MASK
    return v


def decrypt_bytes(data):
    """密文(含 bnqstXXX 头) -> 明文 Lua 源码 bytes

    明文布局（实测）：  [明文源码 L 字节][补零到 4 对齐][uint32 LE = L]
    所以解出 XXTEA 之后必须按尾部的 L 截断，否则末尾的补零 + 长度字段会被
    Lua 当成源码（例如 protobuf.luac 会报 `:923: unexpected symbol`）。
    """
    if not data.startswith(MAGIC):
        return data  # 已经是明文，原样返回
    body = data[len(MAGIC):]
    if len(body) % 4:
        raise ValueError("密文体长度 %d 不是 4 的倍数" % len(body))
    n = len(body) // 4
    words = list(struct.unpack("<%dI" % n, body)) if n else []
    out = _decrypt_words(words, _key_words(KEY))
    raw = struct.pack("<%dI" % n, *out) if n else b""
    if len(raw) < 4:
        return b""
    L = struct.unpack("<I", raw[-4:])[0]
    if 0 <= L <= len(raw) - 4:
        return raw[:L]
    return raw  # 尾部不是长度字段（老包个别文件），原样返回


def encrypt_bytes(data, pad=True):
    """明文 Lua 源码 bytes -> 密文(含 bnqstXXX 头)"""
    body = data
    if len(body) % 4:
        if not pad:
            raise ValueError("明文长度 %d 不是 4 的倍数" % len(body))
        body = body + b"\0" * (4 - len(body) % 4)
    n = len(body) // 4
    words = list(struct.unpack("<%dI" % n, body)) if n else []
    out = _encrypt_words(words, _key_words(KEY))
    return MAGIC + (struct.pack("<%dI" % n, *out) if n else b"")


def decrypt_file(src, dst):
    with open(src, "rb") as f:
        raw = f.read()
    data = decrypt_bytes(raw)
    if os.path.dirname(dst):
        os.makedirs(os.path.dirname(dst), exist_ok=True)
    with open(dst, "wb") as f:
        f.write(data)
    return len(raw), len(data)


def encrypt_file(src, dst):
    with open(src, "rb") as f:
        raw = f.read()
    data = encrypt_bytes(raw)
    d = os.path.dirname(dst)
    if d:
        os.makedirs(d, exist_ok=True)
    with open(dst, "wb") as f:
        f.write(data)
    return len(raw), len(data)


if __name__ == "__main__":
    if len(sys.argv) != 4 or sys.argv[1] not in ("dec", "enc"):
        print(__doc__)
        sys.exit(2)
    fn = decrypt_file if sys.argv[1] == "dec" else encrypt_file
    a, b = fn(sys.argv[2], sys.argv[3])
    print("%s -> %s : %d -> %d bytes" % (sys.argv[2], sys.argv[3], a, b))
