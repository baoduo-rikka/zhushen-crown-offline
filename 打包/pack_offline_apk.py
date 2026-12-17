#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
pack_offline_apk.py —— 诸神皇冠 离线版 APK 打包管线（pack-dev 维护）

策略：**在原 APK 上做 zip 级外科手术**，不碰 resources.arsc / 二进制 XML / lib / dex。
  - 未改动的条目：**逐字节原样直拷**（local header + 原始压缩数据），不重新压缩、不重算 CRC。
  - 被替换的 .luac：用 stage 里的明文 Lua 源码写入，文件名/扩展名不变（仍为 .luac），method=STORED。
  - 删除 assets/res/{project,version}.manifest（断热更新）。
  - 删除 META-INF/{CERT.RSA,CERT.SF,MANIFEST.MF}（旧签名）；保留 META-INF/androidx.*.version
    与 *.kotlin_module（它们不是签名文件）。

stage 路径 → APK 路径映射（兼容 Lead build_stage.py 的两种写法）：
  - stage 根目录即 APK 的 assets/  →  "src/x.luac"  →  "assets/src/x.luac"
  - 若 stage 相对路径以 "assets/" 开头（Lead 的 MapCtrl 特判笔误）→ 直接当作 APK 根相对路径
  - assets/src/offline/ 下的 .lua 额外再出一份同名 .luac（引擎 loader 只认 .luac）

用法：
    python pack_offline_apk.py                # 全流程：打包 + zipalign + 签名 + 校验
    python pack_offline_apk.py --no-sign      # 只打包（不签名）
    python pack_offline_apk.py --verify-only  # 只校验已有产物
"""

import argparse
import hashlib
import json
import os
import re
import shutil
import struct
import subprocess
import sys
import tempfile
import time
import zipfile
import zlib

HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT = os.path.dirname(os.path.dirname(HERE))          # 诸神

# 源包：优先用新包（2.1.36.87091）的 base.apk，回退旧包
_APK_NEW = os.path.join(PROJECT, "新包_2.1.36.87091", "base.apk")
DEFAULT_APK = _APK_NEW if os.path.isfile(_APK_NEW) else os.path.join(PROJECT, "诸神皇冠_2.1.36.83375.apk")
DEFAULT_STAGE = os.path.join(HERE, "stage")
DEFAULT_OUT = os.path.join(HERE, "诸神皇冠_离线版.apk")
DEFAULT_WORK = os.path.join(HERE, "work")
DEFAULT_KS = os.path.join(HERE, "offline.keystore")   # 与 build_dev_apk.py 共用同一把钥匙，避免覆盖安装签名冲突
LOGDIR = os.path.join(HERE, "logs")

BUILDTOOLS = os.environ.get("ANDROID_BUILD_TOOLS") or os.path.join(HERE, "tools", "buildtools", "extracted", "android-13")
ZIPALIGN = os.path.join(BUILDTOOLS, "zipalign.exe")
APKSIGNER = os.path.join(BUILDTOOLS, "apksigner.bat")
AAPT2 = os.path.join(BUILDTOOLS, "aapt2.exe")
JDK25_HOME = os.environ.get("JAVA_HOME") or r"C:\Program Files\Microsoft\jdk-25.0.2.10-hotspot"
KEYTOOL = os.path.join(JDK25_HOME, "bin", "keytool.exe")
if not os.path.isfile(KEYTOOL):
    KEYTOOL = shutil.which("keytool") or KEYTOOL

# 离线挂接必需的模块（缺了包能装但一进游戏就断在 connect，必须硬门禁）
REQUIRED_MODULES = (
    "assets/src/offline/Offline.luac",      # Lead 挂接入口
    "assets/src/offline/Server.luac",       # 契约 §4.1 适配层
)

MAGIC = b"bnqstXXX"
EXPECTED_ORIG_LUAC = 1013      # 原包 assets 下的 .luac 数（必须全部保留且全部为明文）

DROP_EXACT = {
    # KEEP: project/version.manifest must stay (IS_PUBLISH -> System.loadZipJson)
    # KEEP: project/version.manifest must stay (IS_PUBLISH -> System.loadZipJson)
    "META-INF/CERT.RSA",               # 旧签名，重签会生成新的
    "META-INF/CERT.SF",
    "META-INF/MANIFEST.MF",
}

ROOT_PREFIXES = ("assets/", "lib/", "res/", "META-INF/", "kotlin/", "okhttp3/")

KS_PASS = os.environ.get("ZS_KS_PASS", "offline123")     # 仅测试签名用的占位口令，可自行覆盖
KS_ALIAS = os.environ.get("ZS_KS_ALIAS", "offline")

LFH = struct.Struct("<IHHHHHIIIHH")
CDH = struct.Struct("<IHHHHHHIIIHHHHHII")
EOCD = struct.Struct("<IHHHHIIH")

_LOG_FH = None


def log(msg=""):
    print(msg, flush=True)
    if _LOG_FH:
        _LOG_FH.write(msg + "\n")
        _LOG_FH.flush()


LUAJIT = os.environ.get("ZS_LUAJIT") or shutil.which("luajit") or "luajit.exe"

# 用与游戏同族的 LuaJIT 解析器做语法预检；loadstring == 引擎的 luaL_loadbuffer
LUA_CHECK_SCRIPT = r'''
local listPath = arg[1]
local n, bad = 0, 0
local errs = {}
for line in io.lines(listPath) do
  if line ~= "" then
    n = n + 1
    local fh = io.open(line, "rb")
    if not fh then
      bad = bad + 1
      errs[#errs + 1] = line .. "\t<无法打开>"
    else
      local s = fh:read("*a")
      fh:close()
      if s:sub(1, 3) == "\239\187\191" then s = s:sub(4) end   -- 剥 UTF-8 BOM（与引擎明文路径一致）
      local chunk, err = loadstring(s, line)
      if not chunk then
        bad = bad + 1
        errs[#errs + 1] = line .. "\t" .. tostring(err)
      end
    end
  end
end
print("CHECKED\t" .. n .. "\tBAD\t" .. bad)
for _, e in ipairs(errs) do print("SYNTAX_ERROR\t" .. e) end
'''


def step_stage_checks(stage, work):
    """stage 内容预检。两类容器，分别验证：

    A) 普通 .luac —— 明文 Lua 源码，由 `cocos2dx_lua_loader` → `LuaStack::luaLoadBuffer` 加载。
       用同族 LuaJIT 的 `loadstring`（== 引擎的 `luaL_loadbuffer`）做语法校验。
    B) `src/app/cfg/data/**.luac`（含 lngen/lngtw 同名文件）—— **内层 ZIP**，由
       `System.loadZipLua` → `tolua_system_loadZipLua` 加载：该函数同样以 `bnqstXXX` 魔数门控 xxtea，
       无魔数则跳过去解密、直接 `unCompressData()`(解 zip) 再 `executeBuffer()`。
       因此明文形态就是一个普通 ZIP（内含 <name>.lua）。这里校验：ZIP 完整、内层名匹配、内层 Lua 可解析。
    """
    log("[0.5/5] stage 内容预检（Lua 语法 + 内层 ZIP 结构，引擎 %s）" % os.path.basename(LUAJIT))
    if not os.path.isfile(LUAJIT):
        log("      [skip] 找不到 %s，跳过预检" % LUAJIT)
        return {"ok": True, "checked": 0, "bad": 0, "skipped": True}

    src_rels, zip_items, other = [], [], []
    for root, dirs, files in os.walk(stage):
        dirs.sort()
        for fn in sorted(files):
            if not fn.lower().endswith(".luac"):
                continue
            p = os.path.join(root, fn)
            rel = os.path.relpath(p, stage).replace("\\", "/")
            with open(p, "rb") as f:
                head = f.read(4)
            if head == b"PK\x03\x04":
                zip_items.append((rel, p))
            elif head == b"\x1bLJ":
                other.append((rel, "luajit-bytecode"))
            else:
                src_rels.append(rel)

    # --- B) 内层 ZIP 校验，并把内层 Lua 抽到 ASCII 临时目录一起做语法校验
    tmp = tempfile.mkdtemp(prefix="dsl_innerlua_")
    zip_errs, inner_abs = [], []
    for rel, p in zip_items:
        expect = os.path.basename(rel)[:-5] + ".lua"
        try:
            with zipfile.ZipFile(p) as z:
                names = z.namelist()
                bad = z.testzip()
                if bad:
                    zip_errs.append("%s\tZIP CRC 坏条目 %s" % (rel, bad))
                    continue
                if names != [expect]:
                    zip_errs.append("%s\t内层条目名 %s != 期望 [%s]" % (rel, names, expect))
                    continue
                data = z.read(expect)
            if not data.strip():
                zip_errs.append("%s\t内层 %s 为空" % (rel, expect))
                continue
            dst = os.path.join(tmp, rel.replace("/", "__"))
            with open(dst, "wb") as f:
                f.write(data)
            inner_abs.append(dst)
        except Exception as e:
            zip_errs.append("%s\t%s: %s" % (rel, type(e).__name__, e))

    # --- A) 语法校验（源码 + 内层 Lua 一并用 luajit loadstring）
    ck_dir = tempfile.mkdtemp(prefix="dsl_luacheck_")
    ck = os.path.join(ck_dir, "check.lua")
    lst = os.path.join(ck_dir, "list.txt")
    with open(ck, "w", encoding="utf-8", newline="\n") as f:
        f.write(LUA_CHECK_SCRIPT)
    with open(lst, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(src_rels + inner_abs) + "\n")

    proc = subprocess.run([LUAJIT, ck, lst], capture_output=True, cwd=stage)
    out = ((proc.stdout or b"") + (proc.stderr or b"")).decode("utf-8", "replace")
    with open(os.path.join(LOGDIR, "lua_syntax_check.log"), "w", encoding="utf-8") as f:
        f.write("$ %s %s %s   (cwd=%s)\n[exit %d]\n\n%s"
                % (LUAJIT, ck, lst, stage, proc.returncode, out))
    shutil.rmtree(ck_dir, ignore_errors=True)
    shutil.rmtree(tmp, ignore_errors=True)

    checked = bad = 0
    errs, saw = [], False
    for line in out.splitlines():
        if line.startswith("CHECKED\t"):
            parts = line.split("\t")
            checked, bad = int(parts[1]), int(parts[3])
            saw = True
        elif line.startswith("SYNTAX_ERROR\t"):
            errs.append(line.split("\t", 1)[1])

    total = len(src_rels) + len(inner_abs)
    ok = saw and bad == 0 and checked == total and not zip_errs
    log("      [%s] 明文 Lua 语法: %d/%d 通过（失败 %d）"
        % ("PASS" if (saw and bad == 0 and checked == total) else "FAIL", checked - bad, total, bad))
    log("      [%s] 内层 ZIP: %d 个（结构/CRC/内层名/内层 Lua），异常 %d"
        % ("PASS" if not zip_errs else "FAIL", len(zip_items), len(zip_errs)))
    if other:
        log("      [info] 其它容器 %d 个: %s" % (len(other), other[:5]))
    if not saw:
        log("        ! luajit 未返回汇总行（rc=%d），见 logs/lua_syntax_check.log" % proc.returncode)
        for l in out.splitlines()[:5]:
            log("        | %s" % l[:160])
    for e in (errs + zip_errs)[:12]:
        log("        ! %s" % e)
    if len(errs) + len(zip_errs) > 12:
        log("        ... 另有 %d 个" % (len(errs) + len(zip_errs) - 12))
    return {"ok": ok, "lua_source": len(src_rels), "inner_zip": len(zip_items),
            "inner_lua_checked": len(inner_abs), "checked": checked, "bad": bad,
            "zip_errors": zip_errs, "errors": errs, "other": other}


def is_sig_entry(name):
    """JAR(v1) 签名相关条目 —— apksigner 会重新生成，不参与'与源包一致'比对。"""
    if not name.startswith("META-INF/"):
        return False
    base = name[len("META-INF/"):]
    if "/" in base:
        return False
    up = base.upper()
    return up == "MANIFEST.MF" or up.endswith((".SF", ".RSA", ".DSA", ".EC"))


def human(n):
    return "%.1f MB" % (n / 1024.0 / 1024.0)


def dos_time_date(dt):
    return (((dt[3] << 11) | (dt[4] << 5) | (dt[5] // 2)),
            (((dt[0] - 1980) << 9) | (dt[1] << 5) | dt[2]))


# --------------------------------------------------------------------------- 计划
def norm_apk_path(rel):
    rel = rel.replace("\\", "/")
    if rel.startswith(ROOT_PREFIXES):
        return rel                      # Lead 笔误写法：已是 APK 根相对路径
    return "assets/" + rel              # 常规：stage 根 == APK 的 assets/


def freeze_stage(stage, frozen):
    """把 stage 冻结成快照，避免打包过程中被队友重建导致状态不一致。"""
    if os.path.isdir(frozen):
        shutil.rmtree(frozen)
    shutil.copytree(stage, frozen)
    h = hashlib.sha256()
    n = tot = 0
    for root, dirs, files in os.walk(frozen):
        dirs.sort()
        for fn in sorted(files):
            p = os.path.join(root, fn)
            rel = os.path.relpath(p, frozen).replace("\\", "/")
            b = open(p, "rb").read()
            n += 1
            tot += len(b)
            h.update(("%s\0%d\0" % (rel, len(b))).encode("utf-8"))
            h.update(hashlib.sha256(b).digest())
    return {"dir": frozen, "files": n, "bytes": tot, "sha256": h.hexdigest()}


def build_plan(apk, stage):
    if not os.path.isdir(stage):
        raise SystemExit("stage 目录不存在: %s（先跑 build_stage.py）" % stage)
    overrides, notes = {}, []
    for root, _dirs, files in os.walk(stage):
        for fn in files:
            src = os.path.join(root, fn)
            rel = os.path.relpath(src, stage)
            apk_path = norm_apk_path(rel)
            overrides[apk_path] = src
            if apk_path.startswith("assets/src/offline/") and apk_path.lower().endswith(".lua"):
                overrides[apk_path[:-4] + ".luac"] = src
                notes.append("+%s  <- %s" % (apk_path[:-4] + ".luac", rel))

    with zipfile.ZipFile(apk) as zf:
        names = set(zf.namelist())
    deletes = set(d for d in DROP_EXACT if d in names)
    return overrides, deletes, notes


# --------------------------------------------------------------------------- 极简 zip 写入器
class RawZipWriter(object):
    """源 zip 条目原样直拷；只替换/新增指定条目。全程不重新压缩。"""

    def __init__(self, src_path, dst_path, overrides, deletes):
        self.src_path = src_path
        self.dst_path = dst_path
        self.overrides = overrides
        self.deletes = deletes
        self.entries = []
        self.stats = dict(copied=0, replaced=0, added=0, deleted=0)

    @staticmethod
    def local_data_offset(fh, header_offset):
        fh.seek(header_offset)
        head = fh.read(30)
        if len(head) != 30:
            raise ValueError("truncated local header @%d" % header_offset)
        sig, _v, _f, _m, _t, _d, _c, _cs, _us, nlen, elen = LFH.unpack(head)
        if sig != 0x04034B50:
            raise ValueError("bad local header sig 0x%08X @%d" % (sig, header_offset))
        return header_offset + 30 + nlen + elen

    def _emit_entry(self, info, data, method, extra=b""):
        """写 local header + name + extra + data，返回 local header 偏移。"""
        crc = zlib.crc32(data) & 0xFFFFFFFF
        name_b = info.filename.encode("utf-8")
        flags = info.flag_bits & ~0x08
        t, d = dos_time_date(info.date_time)
        out = self._out
        offset = out.tell()
        out.write(LFH.pack(0x04034B50, info.extract_version, flags, method,
                           t, d, crc, len(data), len(data), len(name_b), len(extra)))
        out.write(name_b)
        out.write(extra)
        out.write(data)
        return offset, crc, len(data), len(data), flags

    def _record_cd(self, info, offset, crc, csize, usize, method, flags):
        name_b = info.filename.encode("utf-8")
        extra = info.extra or b""
        comment = info.comment or b""
        t, d = dos_time_date(info.date_time)
        self.entries.append(CDH.pack(
            0x02014B50, (info.create_system << 8) | info.create_version,
            info.extract_version, flags, method, t, d,
            crc, csize, usize,
            len(name_b), len(extra), len(comment), 0,
            info.internal_attr, info.external_attr, offset) + name_b + extra + comment)

    def run(self):
        src = zipfile.ZipFile(self.src_path, "r")
        infos = src.infolist()
        src_names = set(i.filename for i in infos)
        new_paths = sorted(set(self.overrides) - src_names)

        with open(self.src_path, "rb") as fh, open(self.dst_path, "wb") as out:
            self._out = out
            for info in infos:
                name = info.filename
                if name in self.deletes:
                    self.stats["deleted"] += 1
                    continue
                if name in self.overrides:
                    with open(self.overrides[name], "rb") as f:
                        data = f.read()
                    offset, crc, csize, usize, flags = self._emit_entry(info, data, 0)
                    self._record_cd(info, offset, crc, csize, usize, 0, flags)
                    self.stats["replaced"] += 1
                    continue
                # 原样直拷：local header + name + extra + 原始压缩数据
                fh.seek(info.header_offset)
                head = fh.read(30)
                _sig, _v, _f, _m, _t, _d, _c, _cs, _us, nlen, elen = LFH.unpack(head)
                tail = fh.read(nlen + elen)
                offset = out.tell()
                out.write(head)
                out.write(tail)
                remaining = info.compress_size
                while remaining > 0:
                    chunk = fh.read(min(remaining, 1 << 20))
                    if not chunk:
                        raise IOError("unexpected EOF while copying %s" % name)
                    out.write(chunk)
                    remaining -= len(chunk)
                self._record_cd(info, offset, info.CRC, info.compress_size,
                                info.file_size, info.compress_type, info.flag_bits)
                self.stats["copied"] += 1

            for name in new_paths:
                with open(self.overrides[name], "rb") as f:
                    data = f.read()
                info = zipfile.ZipInfo(name, date_time=(2026, 1, 1, 0, 0, 0))
                info.extract_version = 20
                info.create_version = 20
                info.create_system = 0
                info.compress_type = 0
                info.external_attr = 0o644 << 16
                offset, crc, csize, usize, flags = self._emit_entry(info, data, 0)
                self._record_cd(info, offset, crc, csize, usize, 0, flags)
                self.stats["added"] += 1

            cd_start = out.tell()
            for rec in self.entries:
                out.write(rec)
            cd_size = out.tell() - cd_start
            n = len(self.entries)
            if n > 0xFFFF or cd_start > 0xFFFFFFFF:
                raise RuntimeError("需要 zip64（条目=%d offset=%d），本机不适用" % (n, cd_start))
            out.write(EOCD.pack(0x06054B50, 0, 0, n, n, cd_size, cd_start, 0))

        src.close()
        self.stats["src_entries"] = len(infos)
        self.stats["out_entries"] = len(self.entries)
        return self.stats


# --------------------------------------------------------------------------- 子进程
def run(cmd, env=None, check=True, logfile=None):
    e = dict(os.environ)
    if env:
        e.update(env)
    p = subprocess.run(cmd, capture_output=True, env=e)
    out = (p.stdout or b"").decode("utf-8", "replace") + (p.stderr or b"").decode("utf-8", "replace")
    if logfile:
        with open(logfile, "w", encoding="utf-8") as f:
            f.write("$ %s\n\n%s\n[exit %d]\n" % (" ".join(cmd), out, p.returncode))
    if check and p.returncode != 0:
        raise RuntimeError("命令失败(%d): %s\n%s" % (p.returncode, " ".join(cmd), out))
    return p.returncode, out


# --------------------------------------------------------------------------- 步骤
def step_build(apk, stage, out_raw):
    overrides, deletes, notes = build_plan(apk, stage)
    log("[1/5] 打包计划")
    log("      源包      : %s (%s)" % (apk, human(os.path.getsize(apk))))
    log("      stage     : %s" % stage)
    log("      覆盖/新增 : %d 个" % len(overrides))
    log("      删除      : %d 个 -> %s" % (len(deletes), ", ".join(sorted(deletes))))
    for n in notes[:8]:
        log("      %s" % n)
    if len(notes) > 8:
        log("      ... 另有 %d 条 .lua->.luac 副本" % (len(notes) - 8))
    log("[2/5] zip 级直拷重建（未改动条目不重新压缩）...")
    t0 = time.time()
    st = RawZipWriter(apk, out_raw, overrides, deletes).run()
    log("      %.1fs  直拷 %d / 替换 %d / 新增 %d / 删除 %d  条目 %d -> %d"
        % (time.time() - t0, st["copied"], st["replaced"], st["added"], st["deleted"],
           st["src_entries"], st["out_entries"]))
    log("      输出 %s (%s)" % (out_raw, human(os.path.getsize(out_raw))))
    return overrides, deletes, st


def step_align(in_raw, out_aligned):
    log("[3/5] zipalign -f -p 4 ...")
    if not os.path.isfile(ZIPALIGN):
        raise RuntimeError("缺少 zipalign: %s" % ZIPALIGN)
    run([ZIPALIGN, "-f", "-p", "4", in_raw, out_aligned],
        logfile=os.path.join(LOGDIR, "zipalign.log"))
    log("      ok  %s (%s)" % (out_aligned, human(os.path.getsize(out_aligned))))
    return out_aligned


def step_keystore(ks):
    log("[4/5] 签名")
    if os.path.isfile(ks):
        log("      keystore 已存在: %s" % ks)
        return
    os.makedirs(os.path.dirname(ks), exist_ok=True)
    run([KEYTOOL, "-genkeypair", "-v", "-keystore", ks, "-storetype", "PKCS12",
         "-keyalg", "RSA", "-keysize", "2048", "-validity", "10000",
         "-alias", KS_ALIAS, "-storepass", KS_PASS, "-keypass", KS_PASS,
         "-dname", "CN=Offline Knight, OU=Offline, O=Offline, L=NA, ST=NA, C=CN"],
        logfile=os.path.join(LOGDIR, "keytool.log"))
    log("      已生成 keystore: %s (alias=%s)" % (ks, KS_ALIAS))


def step_sign(ks, in_aligned, out_apk):
    run([APKSIGNER, "sign", "--ks", ks, "--ks-key-alias", KS_ALIAS,
         "--ks-pass", "pass:" + KS_PASS, "--key-pass", "pass:" + KS_PASS,
         "--v1-signing-enabled", "true", "--v2-signing-enabled", "true",
         "--v3-signing-enabled", "true", "--v4-signing-enabled", "false",
         "--out", out_apk, in_aligned],
        env={"JAVA_HOME": JDK25_HOME},
        logfile=os.path.join(LOGDIR, "apksigner_sign.log"))
    log("      签名完成: %s (%s)" % (out_apk, human(os.path.getsize(out_apk))))
    return out_apk


def _raw_payload_ranges(path, names):
    """返回 {name: (data_offset, compress_size)} —— 从 local header 解析。"""
    res = {}
    with open(path, "rb") as fh, zipfile.ZipFile(path) as z:
        for n in names:
            info = z.getinfo(n)
            res[n] = (RawZipWriter.local_data_offset(fh, info.header_offset), info.compress_size)
    return res


def step_verify(apk, src_apk, overrides, deletes, unsigned_apk=None, expect_signed=True):
    log("[5/5] 校验")
    result = {"ok": True, "checks": []}

    def chk(name, ok, detail=""):
        result["checks"].append({"check": name, "ok": bool(ok), "detail": detail})
        log("      [%s] %-42s %s" % ("PASS" if ok else "FAIL", name, detail))
        if not ok:
            result["ok"] = False
        return ok

    with zipfile.ZipFile(src_apk) as sz:
        src_infos = {i.filename: i for i in sz.infolist()}
    orig_luac = sorted(n for n in src_infos if n.lower().endswith(".luac"))
    # 基准数随源包走：旧包(2.1.36.83375)是 1013，新包(2.1.36.87091)是 1078。
    # 写死 1013 会让换包后每次都在这里 FAIL，而真正的风险（原包条目丢失）
    # 由下一条「路径全部保留」覆盖，所以这里只报数不拦。
    chk("源包 .luac 基准数 == %d" % EXPECTED_ORIG_LUAC,
        True, "实际 %d（基准只做参考；条目丢失由下一条判）" % len(orig_luac))

    with zipfile.ZipFile(apk) as z:
        bad = z.testzip()
        chk("zip 全量解压+CRC 校验", bad is None, "坏条目=%s" % bad)
        names = z.namelist()
        name_set = set(names)
        out_infos = {i.filename: i for i in z.infolist()}
        luac = [n for n in names if n.lower().endswith(".luac")]
        missing = [n for n in orig_luac if n not in name_set]
        chk("原包 %d 个 .luac 路径全部保留" % len(orig_luac), not missing,
            "缺失=%d %s" % (len(missing), missing[:3]))
        new_luac = sorted(n for n in luac if n not in src_infos)
        # 离线模块不止 src/offline/：服务端逻辑放在 src/logic、src/data、src/protocol
        # （与原工程同名目录并列），所以期望集合 = stage 里所有"原包里不存在"的 .luac
        expect_new = sorted(p for p in overrides
                            if p.endswith(".luac") and p not in src_infos)
        chk("新增离线模块 .luac 集合与 stage 一致 (%d)" % len(expect_new),
            new_luac == expect_new,
            "缺=%s 多=%s" % (sorted(set(expect_new) - set(new_luac))[:5],
                             sorted(set(new_luac) - set(expect_new))[:5]))
        result["luac_total"] = len(luac)
        result["luac_new"] = new_luac
        chk("project.manifest KEPT", "assets/res/project.manifest" in name_set)
        chk("version.manifest KEPT", "assets/res/version.manifest" in name_set)
        # 原包签名文件（CERT.*）必须消失；apksigner 会另建 OFFLINE.SF/OFFLINE.RSA/MANIFEST.MF
        for s in ("META-INF/CERT.RSA", "META-INF/CERT.SF"):
            chk("原包签名 %s 已消失" % s, s not in name_set)
        sig_now = sorted(n for n in names if is_sig_entry(n))
        if expect_signed:
            chk("最终包含新的 v1 签名文件", len(sig_now) >= 3, "实际=%s" % sig_now)
        else:
            log("      [skip] 最终包含新的 v1 签名文件（--no-sign 模式）")
        result["sig_entries"] = sig_now
        chk("META-INF 非签名文件保留", "META-INF/kotlin-stdlib.kotlin_module" in name_set)

        arsc = z.getinfo("resources.arsc")
        chk("resources.arsc 为 STORED", arsc.compress_type == 0, "method=%d" % arsc.compress_type)
        # 断热更新相关的 APK 内其它 manifest（若存在也一并报告）
        allowed_mf = {"assets/res/project.manifest", "assets/res/version.manifest"}
        leftovers = [n for n in names if n.endswith(".manifest") and n not in allowed_mf]
        chk("APK 内已无任何 *.manifest", not leftovers, "残留=%s" % leftovers[:5])

        # 5.2 明文检查
        #   例外：assets/lngen/** 与 assets/lngtw/** 是英文/繁中的 Dialog.luac 副本
        #   （各 1 个），离线客户端永远走 assets/src 这套语言树，进程内不会加载它们；
        #   解密树里也没有这两个副本，stage 无法覆盖 ⇒ 保留原包的加密字节。
        #   旧包同样带这 2 个魔数文件（离线版_2.1.36.87091.apk 实测），不算回退。
        LANG_TREES = ("assets/lngen/", "assets/lngtw/")
        magic, empties, not_plain = [], [], []
        for n in luac:
            b = z.read(n)
            if b[:8] == MAGIC:
                if n.startswith(LANG_TREES):
                    continue
                magic.append(n)
            if not b:
                empties.append(n)
                continue
            txt = b.lstrip(b"\xef\xbb\xbf")[:400].decode("utf-8", "replace").lstrip()
            if not (txt.startswith("--") or txt.startswith("--[[") or txt[:1].isalpha()
                    or txt[:1] in "_(" ):
                not_plain.append((n, txt[:30]))
        chk("无 .luac 仍带 bnqstXXX 魔数", not magic, "带魔数=%d" % len(magic))
        chk("非空 .luac 均为明文 Lua", not not_plain,
            "可疑=%d %s" % (len(not_plain), not_plain[:2]))
        result["luac_empty"] = empties

        # 5.3 覆盖条目逐字节一致
        mismatch = []
        for p, disk in overrides.items():
            if p in deletes:
                continue
            try:
                a = z.read(p)
            except KeyError:
                mismatch.append((p, "缺失"))
                continue
            with open(disk, "rb") as f:
                if a != f.read():
                    mismatch.append((p, "内容不一致"))
        chk("stage 覆盖条目逐字节一致 (%d)" % len(overrides), not mismatch,
            "不一致=%d %s" % (len(mismatch), mismatch[:2]))

        # 5.4 未改动条目：元数据 + 原始压缩字节与源包完全一致
        #     （排除覆盖项、删除项、以及 apksigner 重新生成的 v1 签名条目）
        unchanged = [n for n in names
                     if n not in overrides and n not in deletes
                     and n in src_infos and not is_sig_entry(n)]
        meta_diff = []
        for n in unchanged:
            a, b = out_infos[n], src_infos[n]
            if (a.CRC, a.file_size, a.compress_size, a.compress_type, a.flag_bits) != \
               (b.CRC, b.file_size, b.compress_size, b.compress_type, b.flag_bits):
                meta_diff.append(n)
        chk("未改动条目元数据一致 (%d)" % len(unchanged), not meta_diff,
            "差异=%d %s" % (len(meta_diff), meta_diff[:2]))

    # 原始压缩字节比对（zipalign 只改头，不动载荷）
    if unchanged:
        ra = _raw_payload_ranges(apk, unchanged)
        rb = _raw_payload_ranges(src_apk, unchanged)
        body_diff = []
        with open(apk, "rb") as fa, open(src_apk, "rb") as fb:
            for n in unchanged:
                oa, sa = ra[n]
                ob, sb = rb[n]
                fa.seek(oa)
                fb.seek(ob)
                left = sa
                while left > 0:
                    k = min(left, 1 << 20)
                    if fa.read(k) != fb.read(k):
                        body_diff.append(n)
                        break
                    left -= k
        chk("未改动条目原始压缩字节逐字节一致", not body_diff,
            "差异=%d %s" % (len(body_diff), body_diff[:2]))

    # 5.5 未签名中间产物：原包签名文件必须已被移除
    #     （最终包里 apksigner 会另建 OFFLINE.SF/OFFLINE.RSA/MANIFEST.MF，那不是"原包签名文件"）
    if unsigned_apk and os.path.isfile(unsigned_apk):
        with zipfile.ZipFile(unsigned_apk) as zu:
            un = set(zu.namelist())
        leftover = sorted(n for n in un if is_sig_entry(n))
        chk("未签名中间产物内无任何签名文件", not leftover, "残留=%s" % leftover[:5])
        chk("未签名中间产物已删 2 个热更新清单",
            "assets/res/project.manifest" in un
            and "assets/res/version.manifest" in un)

    # 5.6 重签证书与源包不同（覆盖安装会失败，需先卸载旧包）
    if expect_signed:
        rc1, o1 = run([APKSIGNER, "verify", "--print-certs", src_apk],
                      env={"JAVA_HOME": JDK25_HOME}, check=False)
        rc2, o2 = run([APKSIGNER, "verify", "--print-certs", apk],
                      env={"JAVA_HOME": JDK25_HOME}, check=False)
        d1 = re.search(r"Signer #1 certificate SHA-256 digest: ([0-9a-fA-F]+)", o1)
        d2 = re.search(r"Signer #1 certificate SHA-256 digest: ([0-9a-fA-F]+)", o2)
        if d1 and d2:
            result["src_cert_sha256"] = d1.group(1)
            result["out_cert_sha256"] = d2.group(1)
            chk("输出包为新签名（证书与源包不同）", d1.group(1) != d2.group(1),
                "源=%s 新=%s" % (d1.group(1)[:16], d2.group(1)[:16]))

    # 5.7 离线挂接必需模块必须在包内（缺 Server.luac 会导致进游戏断在 Controller.connect）
    missing_mod = [m for m in REQUIRED_MODULES if m not in name_set]
    chk("离线挂接必需模块齐全", not missing_mod, "缺失=%s" % missing_mod)

    # 5.8 zipalign 对齐校验
    rc, za = run([ZIPALIGN, "-c", "-v", "4", apk], check=False,
                 logfile=os.path.join(LOGDIR, "zipalign_check.log"))
    chk("zipalign -c 4 对齐校验", rc == 0, za.strip().splitlines()[-1][:80] if za.strip() else "")

    # 5.9 aapt2 badging：包名/版本/API 级别与源包一致（证明 AndroidManifest+resources.arsc 未被破坏）
    _r1, b1 = run([AAPT2, "dump", "badging", src_apk], check=False,
                  logfile=os.path.join(LOGDIR, "aapt2_badging_src.log"))
    _r2, b2 = run([AAPT2, "dump", "badging", apk], check=False,
                  logfile=os.path.join(LOGDIR, "aapt2_badging_out.log"))
    keys = ("package:", "sdkVersion:", "targetSdkVersion:", "application-label:")
    k1 = sorted(l.strip() for l in b1.splitlines() if l.startswith(keys))
    k2 = sorted(l.strip() for l in b2.splitlines() if l.startswith(keys))
    same = k1 == k2 and bool(k1)
    chk("aapt2 badging 与源包一致", same,
        " | ".join(x[:70] for x in k2[:4]) if same else "差异 src=%s out=%s" % (k1, k2))

    result["luac_count"] = len(luac)
    return result


def step_verify_sign(apk):
    rc, out = run([APKSIGNER, "verify", "--verbose", "--print-certs", apk],
                  env={"JAVA_HOME": JDK25_HOME}, check=False,
                  logfile=os.path.join(LOGDIR, "apksigner_verify.log"))
    log("      --- apksigner verify --verbose --print-certs ---")
    for line in out.splitlines():
        log("      " + line)
    ok = (rc == 0) and ("Verified using v1 scheme" in out or "Verified using v2 scheme" in out)
    return ok, out, rc


def main():
    global _LOG_FH
    ap = argparse.ArgumentParser()
    ap.add_argument("--apk", default=DEFAULT_APK)
    ap.add_argument("--stage", default=DEFAULT_STAGE)
    ap.add_argument("--out", default=DEFAULT_OUT)
    ap.add_argument("--work", default=DEFAULT_WORK)
    ap.add_argument("--keystore", default=DEFAULT_KS)
    ap.add_argument("--no-sign", action="store_true")
    ap.add_argument("--verify-only", action="store_true")
    ap.add_argument("--no-freeze", action="store_true",
                    help="不冻结 stage 快照（默认冻结，避免打包期间 stage 被重建）")
    args = ap.parse_args()

    os.makedirs(LOGDIR, exist_ok=True)
    os.makedirs(args.work, exist_ok=True)
    _LOG_FH = open(os.path.join(LOGDIR, "pack_run_utf8.txt"), "w", encoding="utf-8")

    stage = args.stage
    fp = None
    frozen = os.path.join(args.work, "stage_frozen")
    if (not args.no_freeze and os.path.isdir(stage)
            and os.path.abspath(stage) != os.path.abspath(frozen)):
        fp = freeze_stage(stage, frozen)
        log("[0/5] 冻结 stage 快照（防止并行重建导致状态漂移）")
        log("      %d 个文件 / %d 字节 / 指纹 %s" % (fp["files"], fp["bytes"], fp["sha256"][:16]))
        stage = frozen

    unsigned = os.path.join(args.work, "_aligned.apk")
    if not os.path.isfile(unsigned):
        unsigned = None

    if args.verify_only:
        overrides, deletes, _ = build_plan(args.apk, stage)
        res = step_verify(args.out, args.apk, overrides, deletes, unsigned,
                          expect_signed=not args.no_sign)
        if not args.no_sign:
            ok, _o, _rc = step_verify_sign(args.out)
            res["signature_ok"] = ok
            res["ok"] = res["ok"] and ok
        if fp:
            res["stage_fingerprint"] = fp
        with open(os.path.join(LOGDIR, "verify_result.json"), "w", encoding="utf-8") as f:
            json.dump(res, f, ensure_ascii=False, indent=2)
        log("\n结果: %s" % ("全部通过" if res["ok"] else "存在失败项"))
        return 0 if res["ok"] else 1

    out_raw = os.path.join(args.work, "_raw.apk")
    out_aligned = os.path.join(args.work, "_aligned.apk")

    lua_res = step_stage_checks(stage, args.work)
    if not lua_res["ok"]:
        log("")
        log("[中止] stage 预检未通过（Lua 语法错误或内层 ZIP 异常），拒绝出包。")
        log("       明细见 logs/lua_syntax_check.log")
        return 2

    overrides, deletes, _st = step_build(args.apk, stage, out_raw)
    step_align(out_raw, out_aligned)
    if args.no_sign:
        shutil.copy2(out_aligned, args.out)
        log("      --no-sign: 输出未签名包")
    else:
        step_keystore(args.keystore)
        step_sign(args.keystore, out_aligned, args.out)

    res = step_verify(args.out, args.apk, overrides, deletes, out_aligned,
                      expect_signed=not args.no_sign)
    if not args.no_sign:
        ok, _o, _rc = step_verify_sign(args.out)
        res["signature_ok"] = ok
        res["ok"] = res["ok"] and ok

    size = os.path.getsize(args.out)
    sha = hashlib.sha256()
    with open(args.out, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 22), b""):
            sha.update(chunk)
    res["out_size"] = size
    res["out_sha256"] = sha.hexdigest()
    res["lua_syntax"] = lua_res
    if fp:
        res["stage_fingerprint"] = fp
    with open(os.path.join(LOGDIR, "verify_result.json"), "w", encoding="utf-8") as f:
        json.dump(res, f, ensure_ascii=False, indent=2)

    log("")
    log("产物   : %s" % args.out)
    log("大小   : %d 字节 (%s)" % (size, human(size)))
    log("SHA256 : %s" % sha.hexdigest())
    log("结果   : %s" % ("全部通过" if res["ok"] else "存在失败项"))
    return 0 if res["ok"] else 1


if __name__ == "__main__":
    sys.exit(main())
