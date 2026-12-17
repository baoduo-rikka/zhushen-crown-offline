#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
build_stage.py —— 生成"离线改造后的客户端 assets 树"（Lead 维护）

做三件事：
  1. 把已解密的明文 Lua 树（诸神皇冠_反汇编\\decrypted\\assets）克隆到 staging，
     并把 .dec 扩展名还原成 .luac（文件名/路径与 APK 内一致，只换内容）。
     引擎 require 走 luaL_loadbuffer，同时接受源码文本与字节码，所以这一步即可
     让整个客户端以可读源码运行。
  2. 挂接离线服务端：
       - 把 客户端补丁/src/offline/Offline.lua 放进 staging/src/offline/
       - 把 服务端/{protocol,core,logic,data}/**.lua 分别放进 staging/src/offline/<同名>/
       - 在 staging/src/loader/Loader.luac 的 Loader:onEnterGame() 开头注入 install 调用
  3. 产出 stage 目录 + stage_manifest.json，交给打包脚本。

用法：
    python build_stage.py [--clean]

注意：本脚本刻意不修改 诸神皇冠_反汇编/ 下的任何原始文件（只读）。
"""

import argparse
import json
import os
import re
import shutil
import sys
import time

# ---------------------------------------------------------------- 路径常量
HERE = os.path.dirname(os.path.abspath(__file__))          # 离线改造/打包
ROOT = os.path.dirname(HERE)                                # 离线改造
PROJECT = os.path.dirname(ROOT)                             # 诸神

# 解密源码树：优先用新版（2.1.36.87091）的解密树，回退到旧版（83375）。
# 两版的 assets/src/*.luac 都只是 XXTEA（key=wzlgame / 头 bnqstXXX）加密的**明文 Lua**，
# 用 打包/luac_crypto.py 解开即可，不需要反编译。
_DEC_NEW = os.path.join(PROJECT, "新包_2.1.36.87091", "decrypted", "assets")
_DEC_OLD = os.path.join(PROJECT, "诸神皇冠_反汇编", "decrypted", "assets")
USE_NEW = os.path.isdir(_DEC_NEW)
DECRYPTED = _DEC_NEW if USE_NEW else _DEC_OLD
PATCH_DIR = os.path.join(ROOT, "客户端补丁")
SERVER_DIR = os.path.join(ROOT, "服务端")
STAGE = os.path.join(HERE, "stage")

EXPECTED_LUAC = 1076 if USE_NEW else 1013

# 挂到 src/<part>/ 下的服务端部分（core 特殊：只把 server.lua 提到 src/offline/Server.luac）
SERVER_PARTS = ["protocol", "logic", "data"]
# core/ 下的全部文件（目前仅 server.lua）以扁平名提升到 src/offline/Server.luac
CORE_PART = "core"
# 我们自己加进 stage 的模块前缀（自检时要从 1013 的基线里排除）
OUR_PREFIXES = ("src" + os.sep + "offline" + os.sep,
                "src" + os.sep + "protocol" + os.sep,
                "src" + os.sep + "logic" + os.sep,
                "src" + os.sep + "data" + os.sep)

INJECT_LINE = '    pcall(function() require("offline.Offline"):install() end)'

# main.dec 的早期注入：必须早于 PreLoader:start，用来摘掉热更新联网检查。
# 位置在 `local preloader = require("preload.PreLoader")` 之前。
MAIN_ANCHOR = '   local preloader = require("preload.PreLoader")'
MAIN_INJECT = ('   -- [offline] 早期挂接：必须早于 PreLoader:start。\n'
               '   -- 目的：摘掉热更新联网检查（Loader:checkUpdate）。\n'
               '   -- 注意 project.manifest **必须保留**，它会让 IS_PUBLISH=true，\n'
               '   -- 从而 loadJson 走原生 System.loadZipJson（含 bnqstXXX 解密）。\n'
               '   pcall(function() require("offline.Offline"):boot() end)\n')

# ---------------------------------------------------------------- 已知特例
# 经权威比对（用 7z 直接读 APK 得到全部 1013 个 .luac，与解密树逐一对账），
# 解密树恰好少 1 个：assets\src\app\windows\map\MapCtrl.luac
# 该文件在 APK 内只有 12 字节，内容为：
#     62 6E 71 73 74 58 58 58 00 00 00 00     ("bnqstXXX" + 4 个 0)
# 即"只有加密头、没有密文"的空模块；且全项目 Lua 源码中 **无任何** 对 MapCtrl 的引用。
# 这里用等价的明文空模块补齐，保证 .luac 数量与 APK 严格一致（1013）。
#
# ⚠️ key 必须是相对 stage 根的路径。stage 根 == APK 的 assets/，
#    所以是 "src\\app\\..." 而**不是** "assets\\src\\app\\..."（pack-dev 已发现此 bug）。
KNOWN_EMPTY_LUAC = {
    r"src\app\windows\map\MapCtrl.luac": "-- [offline] 原 APK 内为空模块(12B: bnqstXXX+0000)，无任何引用；补齐为等价的明文空模块\nreturn {}\n",
}


def log(msg):
    print(msg, flush=True)


def clone_lua_tree():
    """把 decrypted/assets 克隆到 STAGE，.dec -> .luac。"""
    log("[1/5] 克隆明文 Lua 树并将 .dec 还原为 .luac ...")
    if not os.path.isdir(DECRYPTED):
        raise SystemExit("找不到解密源码树: %s" % DECRYPTED)

    count = 0
    for dirpath, _dirnames, filenames in os.walk(DECRYPTED):
        for fn in filenames:
            low = fn.lower()
            # 旧版解密树是 .dec（反编译产物）；新版解密树直接是 .luac（XXTEA 解开就是明文 Lua）
            if low.endswith(".dec"):
                rel_luac = os.path.splitext(os.path.relpath(os.path.join(dirpath, fn), DECRYPTED))[0] + ".luac"
            elif low.endswith(".luac"):
                rel_luac = os.path.relpath(os.path.join(dirpath, fn), DECRYPTED)
            else:
                continue
            dst = os.path.join(STAGE, rel_luac)
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            shutil.copy2(os.path.join(dirpath, fn), dst)
            count += 1

    log("      已还原 %d 个 .luac（期望 %d）" % (count, EXPECTED_LUAC))

    # 补齐已知的空模块特例
    for rel, content in KNOWN_EMPTY_LUAC.items():
        dst = os.path.join(STAGE, rel)
        if not os.path.isfile(dst):
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            with open(dst, "w", encoding="utf-8", newline="") as f:
                f.write(content)
            log("      已补齐空模块特例: %s" % rel)
            count += 1

    if count != EXPECTED_LUAC:
        log("      [警告] 数量 %d 与期望 %d 不一致，请检查解密树是否完整！" % (count, EXPECTED_LUAC))
    return count


def copy_server_part(part):
    """把 服务端/<part>/**/*.lua 复制到 staging/src/<part>/，保持子目录结构。

    ★ 挂载点必须与源码里的 require 名一致（2026-11-23 真机实测修正）：
      logic/*.lua 里写的是 `require("logic.pbwrap")`、`require("protocol.router")`、
      `require("data.store")` 这些**裸包名**（26 + 1 + 3 处），
      所以服务端各部分必须落在 `src/<part>/`，而不是 `src/offline/<part>/`。
      否则会直接炸：`[string "offline/logic/init.luac"]:17: module 'logic.pbwrap' not found`。
      客户端 src 顶层只有 app / cocos / editor / loader / packages / preload / protobuf，
      logic / protocol / data / core **均不冲突**。
      只有 Lead 自己的两个文件留在 offline/ 下：src/offline/Offline.luac、src/offline/Server.luac。

    ⚠️ 输出一律用 **.luac** 扩展名。
    pack-dev 从 libcocos2dlua.so 反汇编确认：`cocos2dx_lua_loader` → `LuaStack::luaLoadBuffer`
    会把模块名里的所有 `.` 换成 `/`，然后**只按 `.luac` 取文件**（.rodata 里有 ".luac" 字面量，
    原包 1013 个脚本全是 .luac，一个 .lua 都没有）。
    所以 `require("offline.Offline")` → 只会找 `assets/src/offline/Offline.luac`。
    源文件仍写 .lua（便于阅读/工具识别），入包时改名。
    """
    src_root = os.path.join(SERVER_DIR, part)
    dst_root = os.path.join(STAGE, "src", part)

    if not os.path.isdir(src_root):
        log("      [警告] 服务端目录尚不存在（队友可能还在写）: %s" % src_root)
        return 0

    n = 0
    for dirpath, _dirnames, filenames in os.walk(src_root):
        for fn in filenames:
            ext = os.path.splitext(fn)[1].lower()
            if ext not in (".lua", ".dec"):
                continue
            base = os.path.splitext(fn)[0]
            src = os.path.join(dirpath, fn)
            sub = os.path.relpath(dirpath, src_root)
            dst_dir = dst_root if sub == "." else os.path.join(dst_root, sub)
            os.makedirs(dst_dir, exist_ok=True)
            shutil.copy2(src, os.path.join(dst_dir, base + ".luac"))
            n += 1

    log("      已复制 %-9s: %d 个文件（.luac）" % (part, n))
    return n


def install_offline():
    """布置客户端挂接模块与离线服务端。"""
    log("[2/5] 注入离线服务端 ...")
    offline_dir = os.path.join(STAGE, "src", "offline")
    os.makedirs(offline_dir, exist_ok=True)

    # 2a. 客户端挂接模块（同样必须入包为 .luac，理由见 copy_server_part 注释）
    patch_src = os.path.join(PATCH_DIR, "src", "offline")
    if not os.path.isdir(patch_src):
        raise SystemExit("找不到客户端补丁模块: %s" % patch_src)
    n_patch = 0
    for fn in os.listdir(patch_src):
        p = os.path.join(patch_src, fn)
        if not os.path.isfile(p):
            continue
        base = os.path.splitext(fn)[0]
        shutil.copy2(p, os.path.join(offline_dir, base + ".luac"))
        n_patch += 1
    log("      已复制客户端挂接模块 Offline: %d 个文件（.luac）" % n_patch)

    # 2b. 离线服务端各部分
    #
    # ★ 挂载点 = 源码里的 require 名（真机实测修正，见 copy_server_part 注释）。
    #
    #    stage 布局：
    #      src/offline/Offline.luac          ← 客户端挂接（Lead）
    #      src/offline/Server.luac           ← 服务端总入口（Lead，core/server.lua 提升）
    #      src/logic/*.luac                  ← logic 层   → require("logic.xxx")
    #      src/data/*.luac                   ← 存档层     → require("data.store")
    #      src/protocol/*.luac               ← 协议层     → require("protocol.xxx")
    #    core/ 只提升 server.lua 为 src/offline/Server.luac，不落 src/core/（避免两份副本）。
    counts = {}
    for part in SERVER_PARTS:
        counts[part] = copy_server_part(part)

    src_srv = os.path.join(SERVER_DIR, CORE_PART, "server.lua")
    if os.path.isfile(src_srv):
        shutil.copy2(src_srv, os.path.join(offline_dir, "Server.luac"))
        counts[CORE_PART] = 1
        log("      已提升 core/server.lua -> src/offline/Server.luac（契约 §4.1 入口，不落 src/core/）")
    else:
        counts[CORE_PART] = 0
        log("      [警告] 缺少服务端总入口: %s" % src_srv)

    return n_patch, counts


def inject_boot():
    """注入两处钩子：
       ① main.luac   —— 早期 boot（摘掉热更新联网检查），必须早于 PreLoader:start
       ② Loader.luac —— 网络层 install（替换 Controller.connect）
    """
    log("[3/5] 注入 boot 钩子 ...")

    # ---- ① main.luac：早期 boot ----
    main_path = os.path.join(STAGE, "src", "main.luac")
    if not os.path.isfile(main_path):
        raise SystemExit("找不到 main: %s" % main_path)
    with open(main_path, "r", encoding="utf-8", errors="surrogateescape") as f:
        main_text = f.read()

    if 'require("offline.Offline"):boot()' in main_text:
        log("      main 已存在 boot 注入，跳过")
        ok_main = True
    else:
        if MAIN_ANCHOR not in main_text:
            raise SystemExit("无法定位 main 注入锚点: %s" % main_path)
        main_text = main_text.replace(MAIN_ANCHOR, MAIN_INJECT + MAIN_ANCHOR, 1)
        with open(main_path, "w", encoding="utf-8", errors="surrogateescape", newline="") as f:
            f.write(main_text)
        with open(main_path, "r", encoding="utf-8", errors="surrogateescape") as f:
            ok_main = 'require("offline.Offline"):boot()' in f.read()
        log("      main 早期 boot 注入: %s" % ("通过" if ok_main else "失败！"))

    # ---- ② Loader.luac：网络层 install ----
    loader = os.path.join(STAGE, "src", "loader", "Loader.luac")
    if not os.path.isfile(loader):
        raise SystemExit("找不到 Loader: %s" % loader)

    with open(loader, "r", encoding="utf-8", errors="surrogateescape") as f:
        text = f.read()

    # ---- ②a 摘掉热更新：把 Loader:start 里那个"am_ 存在就联网检查更新"的分支
    #         改成无条件直接进游戏。
    #
    # 为什么必须在这里改而不是在 Lua 运行时挂钩子（真机三轮实测的结论）：
    #   · boot() 注入点在 main.dec，此时 PreLoader / Loader 都还不是全局
    #   · Loader 是 main → PreLoader:load → require("loader.Loader") 才加载的
    #   · 而 Loader.luac 文件末尾就执行了 InitTask:start(fun)，其中 InitTask 是
    #     **Loader 文件内的 local**，外部完全够不到；所以无法在"Loader 就绪后、
    #     checkUpdate 之前"抢到执行权。
    #   ⇒ 唯一可靠的做法是直接改这个分支的源码。
    #
    # 注意 project.manifest 必须保留（它让 IS_PUBLISH=true，
    # 从而 loadJson 走原生 System.loadZipJson 做 bnqstXXX 解密）；
    # 这里只是不让它触发联网检查。
    UPDATE_BRANCH_OLD = ("        if self.am_  then\r\n"
                         "            self:checkUpdate()\r\n"
                         "         else \r\n"
                         "            self:onEnterGame()   \r\n"
                         "         end\r\n")
    UPDATE_BRANCH_OLD_LF = UPDATE_BRANCH_OLD.replace("\r\n", "\n")
    UPDATE_BRANCH_NEW_BODY = ("        -- OFFLINE_NO_UPDATE\r\n"
                              "        -- [offline] 原逻辑：if self.am_ then self:checkUpdate() else self:onEnterGame() end\r\n"
                              "        -- 离线版：无条件跳过联网检查更新，直接进游戏。\r\n"
                              "        -- project.manifest 仍保留（它使 IS_PUBLISH=true，\n"
                              "        -- 让 loadJson 走原生 System.loadZipJson 解密 cfg/*.json）。\r\n"
                              "        self:onEnterGame()   \r\n")

    if "OFFLINE_NO_UPDATE" in text:
        log("      Loader 热更新已摘除（跳过）")
    elif UPDATE_BRANCH_OLD in text:
        text = text.replace(UPDATE_BRANCH_OLD, UPDATE_BRANCH_NEW_BODY, 1)
        log("      Loader 热更新分支已替换 (CRLF)")
    elif UPDATE_BRANCH_OLD_LF in text:
        text = text.replace(UPDATE_BRANCH_OLD_LF, UPDATE_BRANCH_NEW_BODY.replace("\r\n", "\n"), 1)
        log("      Loader 热更新分支已替换 (LF)")
    else:
        raise SystemExit("无法定位 Loader:start 的热更新分支，请人工检查: %s" % loader)

    # ---- ②b 网络层 install 钩子 ----
    if 'require("offline.Offline")' not in text:
        m = re.search(r"(function\s+Loader:onEnterGame\s*\(\s*\)\s*)(\r?\n)", text)
        if not m:
            raise SystemExit("无法定位 Loader:onEnterGame() 注入锚点: %s" % loader)
        nl = m.group(2)
        insert = nl + INJECT_LINE + nl
        text = text[:m.end(1)] + insert + text[m.end(2):]

    with open(loader, "w", encoding="utf-8", errors="surrogateescape", newline="") as f:
        f.write(text)

    with open(loader, "r", encoding="utf-8", errors="surrogateescape") as f:
        check = f.read()
    ok_loader = (INJECT_LINE.strip() in check) and ("OFFLINE_NO_UPDATE" in check or "self:onEnterGame()" in check)
    log("      Loader 注入校验: %s" % ("通过" if ok_loader else "失败！"))

    return ok_main and ok_loader


def validate_stage():
    """交付前自检：任何一条失败都会让构建返回非 0，避免把坏 stage 交给打包。"""
    log("[自检] 校验 stage 结构与命名 ...")
    problems = []

    # 1) 基础客户端 .luac 总数必须与 APK 一致
    #    排除我们自己加的全部模块：src/offline/ 与顶层 src/{protocol,logic,data}/
    our_prefixes = OUR_PREFIXES
    luac = []
    luac_offline = []
    for dirpath, _d, files in os.walk(STAGE):
        for fn in files:
            if fn.lower().endswith(".luac"):
                rel = os.path.relpath(os.path.join(dirpath, fn), STAGE)
                if rel.startswith(our_prefixes):
                    luac_offline.append(rel)
                else:
                    luac.append(rel)
    if len(luac) != EXPECTED_LUAC:
        problems.append("基础客户端 .luac 数量 %d != 期望 %d" % (len(luac), EXPECTED_LUAC))

    # 2) 不允许存在游离的 .lua（loader 只认 .luac，会静默找不到模块）
    stray = []
    for dirpath, _d, files in os.walk(STAGE):
        for fn in files:
            if fn.lower().endswith(".lua"):
                stray.append(os.path.relpath(os.path.join(dirpath, fn), STAGE))
    if stray:
        problems.append("存在 %d 个未被 loader 识别的 .lua: %s" % (len(stray), stray[:5]))

    # 3) 不允许出现 assets/assets 这种多一层的错误路径
    if os.path.isdir(os.path.join(STAGE, "assets")):
        problems.append("stage 根下出现了多余的 assets/ 目录（路径层级错误）")

    # 4) 所有 .luac（基础 + 离线模块）都必须是明文，不得残留 bnqstXXX 加密头
    MAGIC = b"\x62\x6E\x71\x73\x74\x58\x58\x58"
    encrypted = []
    for rel in (luac + luac_offline):
        with open(os.path.join(STAGE, rel), "rb") as f:
            head = f.read(8)
        if head == MAGIC:
            encrypted.append(rel)
    if encrypted:
        problems.append("仍有 %d 个 .luac 未解密（残留 bnqstXXX 头），例如 %s"
                        % (len(encrypted), encrypted[:5]))

    # 5) 关键文件必须存在（含顶层挂载点，防止挂错目录再次翻车）
    for rel in ("src/loader/Loader.luac", "src/offline/Offline.luac", "src/offline/Server.luac",
                "src/logic/init.luac", "src/protocol/router.luac", "src/data/store.luac"):
        if not os.path.isfile(os.path.join(STAGE, rel)):
            problems.append("缺少关键文件: %s" % rel)

    if problems:
        log("      [自检失败]")
        for p in problems:
            log("        - " + p)
    else:
        log("      自检通过：基础 %d 个 .luac + 离线模块 %d 个，全部明文，关键文件齐全"
            % (len(luac), len(luac_offline)))
    return problems


def write_manifest(luac_count, n_patch, counts, ok_inject, problems):
    log("[5/5] 生成清单 ...")
    n_offline = 0
    for dirpath, _s, files in os.walk(STAGE):
        for fn in files:
            rel = os.path.relpath(os.path.join(dirpath, fn), STAGE)
            if rel.startswith(OUR_PREFIXES):
                n_offline += 1

    manifest = {
        "generatedAt": time.strftime("%Y-%m-%d %H:%M:%S"),
        "stageRoot": STAGE,
        "luacCount": luac_count,
        "offlineFiles": n_offline,
        "bootInjected": bool(ok_inject),
        "serverParts": counts,
        "selfCheckProblems": problems,
    }
    path = os.path.join(HERE, "stage_manifest.json")
    with open(path, "w", encoding="utf-8") as f:
        json.dump(manifest, f, ensure_ascii=False, indent=2)

    log("")
    log("== 完成 ==")
    log("stage 目录     : %s" % STAGE)
    log(".luac 文件数   : %d" % luac_count)
    log("offline 模块数 : %d" % n_offline)
    log("boot 注入      : %s" % ("OK" if ok_inject else "FAILED"))
    log("自检           : %s" % ("通过" if not problems else "失败(%d)" % len(problems)))
    log("清单           : %s" % path)
    return manifest


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--clean", action="store_true", help="先删除已有 stage 目录")
    args = ap.parse_args()

    log("== 诸神皇冠 离线改造 · 客户端 staging 构建 ==")
    log("解密源码树 : %s" % DECRYPTED)
    log("补丁目录   : %s" % PATCH_DIR)
    log("服务端目录 : %s" % SERVER_DIR)
    log("输出       : %s" % STAGE)
    log("")

    if os.path.isdir(STAGE):
        log("stage 已存在，删除后重建 ...")
        shutil.rmtree(STAGE)
    os.makedirs(STAGE, exist_ok=True)

    luac_count = clone_lua_tree()
    n_patch, counts = install_offline()
    ok_inject = inject_boot()
    problems = validate_stage()
    write_manifest(luac_count, n_patch, counts, ok_inject, problems)

    return 0 if (ok_inject and not problems) else 1


if __name__ == "__main__":
    sys.exit(main())
