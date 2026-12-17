#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
pb_fields.py —— 从客户端 `app/net/pb_lua/*.luac`（明文 Lua 描述符表）里离线导出
protobuf 消息结构，用来给离线服务端拼帧时查字段。

为什么需要：离线服务端要发几十种 *PartSC，每一种都得知道字段号/类型/嵌套消息。
客户端的 pb_lua 目录本身就是描述符的 Lua 源码（不是二进制），直接正则解析即可，
不必起 python protobuf。

用法：
    # 列出某模块里所有消息名
    python pb_fields.py --src <decrypted>/assets/src/app/net/pb_lua --list ThingMsg_pb

    # 看某消息的字段（自动展开一层嵌套消息的类型名）
    python pb_fields.py --src ... --msg CastlelMsg_pb CastlePartSC

    # 反查：某子消息被哪些消息引用
    python pb_fields.py --src ... --refs DbEntity_pb LIBRARY

字段三元组来源（pb_lua 里每条字段固定这么写）：
    pb_table.<MSG>_<FIELD>_FIELD.name/number/label/type[/message_type]
其中 label: 1=optional 2=required 3=repeated
     type : 1=double 2=float 3=int64 5=int32 8=bool 9=string 11=message 13=uint32 14=enum
"""
import argparse
import os
import re
import sys

FIELD_RE = re.compile(r'pb_table\.([A-Z0-9_]+?)_FIELD\.(name|number|label|type|message_type)\s*=\s*(.+?)\s*$', re.M)
# 客户端写法带分号：`pb_table.X = protobuf.Descriptor();`
# 注意两种写法并存：
#   pb_table.SUBCASTLEMSGID = protobuf.EnumDescriptor();   ← 带 pb_table 前缀
#   CASTLEPARTSC = protobuf.Descriptor();                  ← 消息体不带前缀
DESC_RE = re.compile(r'(?:pb_table\.)?([A-Z0-9_]+)\s*=\s*protobuf\.(?:Enum)?Descriptor\(\);?')

TYPE_NAMES = {
    1: "double", 2: "float", 3: "int64", 4: "uint64", 5: "int32", 6: "fixed64",
    7: "fixed32", 8: "bool", 9: "string", 10: "group", 11: "message", 12: "bytes",
    13: "uint32", 14: "enum", 15: "sfixed32", 16: "sfixed64", 17: "sint32", 18: "sint64",
}
LABEL_NAMES = {1: "optional", 2: "required", 3: "repeated"}


def parse_module(path):
    """解析单个 *_pb.luac，返回 {MSG: {field: {...}}} 以及全文字符串（供 refs 用）"""
    with open(path, "r", encoding="utf-8", errors="replace") as fh:
        text = fh.read()
    fields = {}
    for m in FIELD_RE.finditer(text):
        owner, key, raw = m.group(1), m.group(2), m.group(3)
        val = raw.strip()
        if key == "name":
            val = val.strip('"')
        elif key == "message_type":
            val = val.strip('"')
        else:
            try:
                val = int(val)
            except ValueError:
                continue
        fields.setdefault(owner, {})[key] = val
    return fields, text


def split_owner(owner, known_msgs):
    """把 CASTLEPARTSC_LIBRARY 切成 (CASTLEPARTSC, LIBRARY)，靠消息名集合消歧"""
    for msg in sorted(known_msgs, key=len, reverse=True):
        if owner.startswith(msg + "_"):
            return msg, owner[len(msg) + 1:]
    return owner, ""


def load(src, mod):
    path = os.path.join(src, mod + ".luac")
    if not os.path.exists(path):
        sys.exit("找不到模块: " + path)
    return parse_module(path)


def cmd_list(src, mod):
    fields, text = load(src, mod)
    msgs = sorted(set(DESC_RE.findall(text)))
    print("模块 %s 共 %d 个消息/枚举描述符：" % (mod, len(msgs)))
    for m in msgs:
        n = len(fields.get(m, {}))
        print("  %-42s %s" % (m, ("%d 个字段" % n) if n else "(无字段/枚举)"))


def cmd_msg(src, mod, targets):
    fields, text = load(src, mod)
    # 只用正牌消息名消歧：把字段 owner 也算进候选会把 CASTLEPARTSC_NAME 误当成消息名
    known = set(DESC_RE.findall(text))
    for target in targets:
        target = target.upper()
        rows = []
        for owner, f in fields.items():
            msg, fname = split_owner(owner, known)
            if msg == target and fname:
                rows.append((f.get("number", 999), fname.lower(), f))
        if not rows:
            print("!! %s 在 %s 里没有字段（可能只是枚举）" % (target, mod))
            continue
        print("== %s.%s ==" % (mod, target))
        for num, fname, f in sorted(rows):
            t = f.get("type", -1)
            tname = TYPE_NAMES.get(t, "?%s" % t)
            if t == 11:
                tname = "message<%s>" % f.get("message_type", "?")
            elif t == 14:
                tname = "enum"
            print("  %2d  %-11s %-32s %s" % (num, LABEL_NAMES.get(f.get("label", 0), "?"), fname, tname))
        print()


def cmd_refs(src, mod, target):
    target = target.upper()
    hits = []
    for name in sorted(os.listdir(src)):
        if not name.endswith(".luac"):
            continue
        fields, text = load(src, name[:-5])
        if ("message_type = %s.%s" % (mod, target)) in text or ('"%s.%s"' % (mod, target)) in text:
            hits.append(name[:-5])
    print("引用 %s.%s 的模块：%s" % (mod, target, ", ".join(hits) or "（无）"))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--src", required=True, help="pb_lua 目录")
    ap.add_argument("--list", metavar="MOD")
    ap.add_argument("--msg", nargs=2, metavar=("MOD", "MSG"), action="append")
    ap.add_argument("--refs", nargs=2, metavar=("MOD", "MSG"))
    args = ap.parse_args()
    if args.list:
        cmd_list(args.src, args.list)
    for mod, msg in (args.msg or []):
        cmd_msg(args.src, mod, [msg])
    if args.refs:
        cmd_refs(args.src, args.refs[0], args.refs[1])
    if not (args.list or args.msg or args.refs):
        ap.print_help()


if __name__ == "__main__":
    main()
