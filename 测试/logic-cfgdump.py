#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
logic-cfgdump.py -- 读取客户端配置表 assets/src/app/cfg/data/*.dec

重要发现：cfg/data/*.dec **不是** Lua 源码，而是**内嵌 zip 包**，
每个 zip 里有一个同名 .lua（例如 actors.dec -> actors.lua），
内容是 `local Config = { ... }` 形式的 Lua 表。

本工具提供：
  --list                列出所有配置表 + zip 内实体名 + 大小
  --cat NAME            原样打印某张表的 lua 源码（可管道到文件）
  --rows NAME           按顶层条目切分并打印（大表友好）
  --jobs                打印 jobs 表的 jobid 集合
  --actors              打印 actors 表的 id/occu/sex/lvl 摘要
  --field NAME FIELD    抽取某表所有条目的某个字段值集合

用法示例：
  python logic-cfgdump.py --actors
  python logic-cfgdump.py --jobs
  python logic-cfgdump.py --cat const | more
"""
import argparse
import collections
import os
import re
import sys
import zipfile

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
OFFLINE_DIR = os.path.dirname(SCRIPT_DIR)
ROOT_DIR = os.path.dirname(OFFLINE_DIR)


def find_data_dir():
    env = os.environ.get("ZS_CFG_DATA")
    if env and os.path.isdir(env):
        return env
    probe = os.path.join("decrypted", "assets", "src", "app", "cfg", "data")
    cand = os.path.join(ROOT_DIR, probe)
    if os.path.isdir(cand):
        return cand
    for name in os.listdir(ROOT_DIR):
        c = os.path.join(ROOT_DIR, name, probe)
        if os.path.isdir(c):
            return c
    raise SystemExit("找不到 cfg/data 目录（探测 %s 失败）" % probe)


DATA_DIR = find_data_dir()


def read_table(name):
    """返回某配置表的 lua 源码文本。名可不带 .dec。"""
    if name.endswith(".dec"):
        name = name[:-4]
    path = os.path.join(DATA_DIR, name + ".dec")
    if not os.path.isfile(path):
        raise SystemExit("配置表不存在: %s" % path)
    with zipfile.ZipFile(path) as z:
        entry = z.namelist()[0]
        return entry, z.read(entry).decode("utf-8", errors="replace")


def cmd_list():
    for fn in sorted(os.listdir(DATA_DIR)):
        if not fn.endswith(".dec"):
            continue
        path = os.path.join(DATA_DIR, fn)
        try:
            with zipfile.ZipFile(path) as z:
                names = z.namelist()
                info = z.getinfo(names[0])
                print("%-28s %-22s raw=%-9d lua=%-9d" % (fn, names[0], info.compress_size, info.file_size))
        except zipfile.BadZipFile:
            print("%-28s <非 zip>" % fn)


def cmd_cat(name):
    entry, text = read_table(name)
    sys.stdout.write(text)
    return 0


def cmd_rows(name, limit=None, grep=None):
    entry, text = read_table(name)
    # 顶层条目：形如 `\t[123] = {` 或 `\t{`
    starts = [m.start() for m in re.finditer(r"^\t(\[\d+\]\s*=\s*)?\{", text, re.M)]
    print("# %s (%s) 顶层条目 %d 个" % (name, entry, len(starts)))
    shown = 0
    for i, s in enumerate(starts):
        e = starts[i + 1] if i + 1 < len(starts) else len(text)
        block = text[s:e]
        if grep and not re.search(grep, block):
            continue
        print("-" * 70)
        print(block.rstrip())
        shown += 1
        if limit and shown >= limit:
            break
    return 0


def cmd_field(name, field, limit=None):
    entry, text = read_table(name)
    vals = re.findall(r"\b%s\s*=\s*([^,\n}]+)" % re.escape(field), text)
    vals = [v.strip() for v in vals]
    uniq = sorted(set(vals))
    print("# %s.%s  共 %d 处，去重 %d 个" % (name, field, len(vals), len(uniq)))
    for v in (uniq[:limit] if limit else uniq):
        print("  " + v)
    return 0


def cmd_jobs():
    entry, text = read_table("jobs")
    ids = sorted({int(x) for x in re.findall(r"\bjobid\s*=\s*(\d+)", text)})
    print("# jobs: %d 个 jobid" % len(ids))
    print(ids)
    # 打印每个 job 的 jobid/bfmodel/jobtype
    for m in re.finditer(r"\{\s*jobid\s*=\s*(\d+),(.*?)\n\t\}", text, re.S):
        body = m.group(2)
        bf = re.search(r'bfmodel\s*=\s*"([^"]*)"', body)
        jt = re.search(r"jobtype\s*=\s*(\d+)", body)
        print("  jobid=%-5s jobtype=%-3s bfmodel=%s" % (
            m.group(1), jt.group(1) if jt else "?", bf.group(1) if bf else "?"))
    return 0


def cmd_actors(limit=None):
    entry, text = read_table("actors")
    print("# actors (%s)" % entry)
    for m in re.finditer(r"\[(\d+)\]\s*=\s*\{(.*?)\n\t\}", text, re.S):
        aid, body = m.group(1), m.group(2)
        d = dict(re.findall(r"(\w+)\s*=\s*([^,\n]+)", body))
        print("  id=%-5s occu=%-5s sex=%-3s lvl=%-4s hp=%-4s age=%-5s agemax=%-5s str=%s" % (
            aid, d.get("occu", "?"), d.get("sex", "?"), d.get("lvl", "?"),
            d.get("hp", "?"), d.get("age", "?"), d.get("agemax", "?"), d.get("str", "?")))
        if limit and int(aid) >= limit:
            break
    return 0


def cmd_descent(dtype=None, verbose=False):
    """分析 descent 表：part_type 分布 + 每个 descent_type 的部件构成。"""
    entry, text = read_table("descent")
    rows = []
    for m in re.finditer(r"\[(\d+)\]\s*=\s*\{(.*?)\n\t\}", text, re.S):
        pid, body = int(m.group(1)), m.group(2)
        d = dict(re.findall(r"(\w+)\s*=\s*([^,\n]+)", body))
        rows.append({
            "part_id": pid,
            "part_type": (d.get("part_type") or "").strip('"'),
            "descent_type": int(d["descent_type"]) if d.get("descent_type", "").isdigit() else None,
            "give_weights": d.get("give_weights"),
            "male_res": (d.get("male_res") or "").strip('"'),
            "female_res": (d.get("female_res") or "").strip('"'),
            "color_id": d.get("color_id"),
        })
    print("# descent (%s) 共 %d 个部件" % (entry, len(rows)))

    types = collections.Counter(r["part_type"] for r in rows)
    print("\n## part_type 分布（共 %d 种）" % len(types))
    for t, n in sorted(types.items(), key=lambda kv: -kv[1]):
        print("   %-16s %d" % (t, n))

    dts = sorted({r["descent_type"] for r in rows if r["descent_type"] is not None})
    print("\n## descent_type（血统组）共 %d 组: %s" % (len(dts), dts[:40]))

    targets = [dtype] if dtype is not None else dts[:3]
    for t in targets:
        sub = [r for r in rows if r["descent_type"] == t]
        by_type = collections.defaultdict(list)
        for r in sub:
            by_type[r["part_type"]].append(r)
        print("\n## descent_type=%s 共 %d 个部件，按 part_type 分组：" % (t, len(sub)))
        for pt in sorted(by_type):
            lst = by_type[pt]
            print("   %-16s %d 个，首例 part_id=%s male_res=%s" % (
                pt, len(lst), lst[0]["part_id"], lst[0]["male_res"]))
            if verbose:
                for r in lst[:6]:
                    print("        part_id=%-8s give_weights=%-8s male=%s female=%s color=%s" % (
                        r["part_id"], r["give_weights"], r["male_res"], r["female_res"], r["color_id"]))
    return 0


def cmd_descent_lua(dtype):
    """为某个 descent_type 生成「每个 part_type 取首个部件」的 Lua 表字面量。

    用途：离线服务端构造 GetDescentSC 时需要一组合法部件；
    纯 Lua 测试环境读不到客户端已加载的 DescentConfig，所以把这份模板固化下来。
    """
    entry, text = read_table("descent")
    rows = []
    for m in re.finditer(r"\[(\d+)\]\s*=\s*\{(.*?)\n\t\}", text, re.S):
        pid, body = int(m.group(1)), m.group(2)
        d = dict(re.findall(r"(\w+)\s*=\s*([^,\n]+)", body))
        dt = d.get("descent_type", "")
        if not dt.isdigit() or int(dt) != dtype:
            continue
        rows.append({
            "part_id": pid,
            "part_type": (d.get("part_type") or "").strip('"'),
            "give_weights": int(d.get("give_weights", "0") or 0),
            "male_res": (d.get("male_res") or "").strip('"'),
        })
    # 每个 part_type 取 part_id 最小的那个，顺序稳定
    first = {}
    for r in sorted(rows, key=lambda r: r["part_id"]):
        if r["part_type"] not in first:
            first[r["part_type"]] = r
    print("-- descent_type=%d，每个 part_type 取 part_id 最小者（共 %d 类）" % (dtype, len(first)))
    print("-- 由 测试/logic-cfgdump.py --descent-lua %d 生成" % dtype)
    print("M.DEFAULT_PARTS = {")
    for pt in sorted(first):
        r = first[pt]
        print('    { part_type = "%s", part_id = %d, give_weights = %d },%s' % (
            pt, r["part_id"], r["give_weights"],
            ("  -- " + r["male_res"]) if r["male_res"] else ""))
    print("}")
    return 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--list", action="store_true")
    ap.add_argument("--cat")
    ap.add_argument("--rows")
    ap.add_argument("--limit", type=int)
    ap.add_argument("--grep")
    ap.add_argument("--field", nargs=2, metavar=("NAME", "FIELD"))
    ap.add_argument("--jobs", action="store_true")
    ap.add_argument("--actors", action="store_true")
    ap.add_argument("--descent", nargs="?", const=-1, type=int,
                    help="分析血统部件表；可选指定 descent_type")
    ap.add_argument("--descent-lua", type=int, metavar="DTYPE",
                    help="输出该 descent_type 每个 part_type 的首个部件（Lua 表字面量）")
    ap.add_argument("--verbose", action="store_true")
    args = ap.parse_args()

    if args.list:
        cmd_list(); return 0
    if args.cat:
        return cmd_cat(args.cat)
    if args.rows:
        return cmd_rows(args.rows, args.limit, args.grep)
    if args.field:
        return cmd_field(args.field[0], args.field[1], args.limit)
    if args.jobs:
        return cmd_jobs()
    if args.actors:
        return cmd_actors(args.limit)
    if args.descent_lua is not None:
        return cmd_descent_lua(args.descent_lua)
    if args.descent is not None:
        return cmd_descent(None if args.descent == -1 else args.descent, args.verbose)
    ap.print_help()
    return 0


if __name__ == "__main__":
    sys.exit(main())
