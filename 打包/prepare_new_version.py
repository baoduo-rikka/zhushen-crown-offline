#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""prepare_new_version.py —— 把新的 base.apk 变成"可直接参与离线流水线"的明文树

做三件事：
  1. base.apk 解到 <ver>/unpacked/（完整，作为打包时的底包）
  2. assets/src/**/*.luac 逐个 XXTEA 解密 → <ver>/decrypted/assets/src/
     （解密结果就是明文 Lua 源码，已是 .luac 后缀命名，用于 build_stage）
  3. 打印 main / Loader 的关键锚点，便于核对注入点是否漂移

用法：
    python 打包/prepare_new_version.py                 # 默认处理 新包_2.1.36.87091
    python 打包/prepare_new_version.py <apk> <outdir>
"""

import os
import re
import sys
import time
import zipfile

HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, HERE)
import luac_crypto as LC  # noqa: E402

ROOT = os.path.dirname(HERE)                       # 诸神/
DEFAULT_APK = os.path.join(ROOT, "新包_2.1.36.87091", "base.apk")
DEFAULT_OUT = os.path.join(ROOT, "新包_2.1.36.87091")


def extract_all(apk, unpacked):
    os.makedirs(unpacked, exist_ok=True)
    n = 0
    with zipfile.ZipFile(apk) as z:
        for info in z.infolist():
            if info.is_dir():
                continue
            dst = os.path.join(unpacked, info.filename.replace("/", os.sep))
            if os.path.exists(dst) and os.path.getsize(dst) == info.file_size:
                continue
            d = os.path.dirname(dst)
            if d:
                os.makedirs(d, exist_ok=True)
            with z.open(info) as src, open(dst, "wb") as out:
                while True:
                    buf = src.read(1 << 20)
                    if not buf:
                        break
                    out.write(buf)
            n += 1
    return n


def decrypt_tree(apk, decrypted):
    src_root = os.path.join(decrypted, "assets", "src")
    os.makedirs(src_root, exist_ok=True)
    done = 0
    plain = 0
    with zipfile.ZipFile(apk) as z:
        names = [n for n in z.namelist() if n.startswith("assets/src/") and n.endswith(".luac")]
        for name in names:
            raw = z.read(name)
            rel = name[len("assets/src/"):].replace("/", os.sep)
            dst = os.path.join(src_root, rel)
            d = os.path.dirname(dst)
            if d:
                os.makedirs(d, exist_ok=True)
            if raw.startswith(LC.MAGIC):
                data = LC.decrypt_bytes(raw)
            else:
                data = raw
                plain += 1
            with open(dst, "wb") as f:
                f.write(data)
            done += 1
    return done, plain


def _read_text(path):
    with open(path, "rb") as f:
        return f.read().decode("utf-8", "replace")


def report_anchors(decrypted):
    src = os.path.join(decrypted, "assets", "src")
    main = os.path.join(src, "main.luac")
    loader = os.path.join(src, "loader", "Loader.luac")
    print("\n== main.luac ==")
    txt = _read_text(main)
    for i, line in enumerate(txt.splitlines(), 1):
        if "preload" in line.lower() or "PreLoader" in line:
            print("  %4d: %s" % (i, line))
    print("\n== Loader.luac 中的热更新分支 ==")
    txt = _read_text(loader)
    for i, line in enumerate(txt.splitlines(), 1):
        if re.search(r"checkUpdate|onEnterGame|am_\b|self\.am_", line):
            print("  %4d: %s" % (i, line))
    print("\n== Loader.luac 里 InitTask/start 收尾 ==")
    lines = txt.splitlines()
    for i, line in enumerate(lines, 1):
        if re.search(r"InitTask|:start\(", line):
            print("  %4d: %s" % (i, line))


def main():
    apk = sys.argv[1] if len(sys.argv) > 1 else DEFAULT_APK
    out = sys.argv[2] if len(sys.argv) > 2 else DEFAULT_OUT
    if not os.path.exists(apk):
        print("找不到 apk: %s" % apk)
        return 2
    t0 = time.time()
    print("apk   : %s (%.1f MB)" % (apk, os.path.getsize(apk) / 1048576.0))
    print("out   : %s" % out)

    unpacked = os.path.join(out, "unpacked")
    n = extract_all(apk, unpacked)
    print("解包  : %d 个新文件 -> %s (%.1fs)" % (n, unpacked, time.time() - t0))

    decrypted = os.path.join(out, "decrypted")
    done, plain = decrypt_tree(apk, decrypted)
    print("解密  : %d 个 .luac -> %s（其中原本就非密文 %d）" % (done, decrypted, plain))
    report_anchors(decrypted)
    print("\n总耗时 %.1fs" % (time.time() - t0))
    return 0


if __name__ == "__main__":
    sys.exit(main())
