#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
logic-pbdump.py -- 把客户端 pb_lua/*.dec 的 protobuf 描述符表导出成一份可查询的 JSON schema。

为什么需要它：
  pb_lua/*.dec 是 protoc-gen-lua 生成的**纯 Lua 表**形式的描述符（不是 .proto 文本）。
  逐个人肉 grep 又慢又容易猜错字段号/类型/label。本工具把它们机械解析成结构化 JSON，
  之后所有字段名/字段号/label(是否 required)/type 都以这份 JSON 为唯一事实来源。

解析对象（每种赋值的行样式都已核对）：
  NAME = protobuf.Descriptor();                     -> 消息
  pb_table.NAME_FIELD_FIELD = protobuf.FieldDescriptor();  -> 字段占位
  pb_table.X.name = "..."  / .number = N / .label = N / .type = N
  pb_table.X.default_value = ...  / .type_name = "..." / .enum_type = ENUMVAR
  NAME.name = "MsgName" / NAME.fields = {pb_table.A, pb_table.B}
  pb_table.ENUM_ENUMVAL_ENUM.name = "..." / .number = N
  ENUM.name = "EnumName" / ENUM.values = {...}
  行尾的 `eLoginReq = 1001` 之类 -> 模块级 subID 常量

用法：
  python logic-pbdump.py                       # 导出全部到 JSON
  python logic-pbdump.py --out schema.json
  python logic-pbdump.py --msg LoginGameReq    # 直接打印某消息的字段
  python logic-pbdump.py --module LoginMsg_pb  # 打印某个模块的所有消息
  python logic-pbdump.py --subids GameMsg_pb   # 打印模块的 subID 常量
"""
import argparse
import json
import os
import re
import sys

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))
OFFLINE_DIR = os.path.dirname(SCRIPT_DIR)
ROOT_DIR = os.path.dirname(OFFLINE_DIR)

# 通过探针文件发现 decrypted 目录（不硬编码中文目录名）
def find_pb_lua_dir():
    env = os.environ.get("ZS_PB_LUA")
    if env and os.path.isdir(env):
        return env
    probe = os.path.join("decrypted", "assets", "src", "app", "net", "pb_lua")
    if os.path.isdir(os.path.join(ROOT_DIR, probe)):
        return os.path.join(ROOT_DIR, probe)
    for name in os.listdir(ROOT_DIR):
        cand = os.path.join(ROOT_DIR, name, probe)
        if os.path.isdir(cand):
            return cand
    raise SystemExit("找不到 pb_lua 目录（探测 %s 失败）" % probe)


RE_DESCRIPTOR = re.compile(r'^(\w+)\s*=\s*protobuf\.Descriptor\(\);')
# 注意：字段/枚举值的键必须用**完整变量名**（含 _FIELD / _ENUM 后缀），
# 因为消息的 fields = {pb_table.XXX_FIELD, ...} 里写的就是完整名。
RE_FIELDDESC = re.compile(r'^pb_table\.(\w+)\s*=\s*protobuf\.FieldDescriptor\(\);')
RE_ENUMDESC = re.compile(r'^pb_table\.(\w+)\s*=\s*protobuf\.EnumDescriptor\(\);')
RE_ENUMVAL = re.compile(r'^pb_table\.(\w+)\s*=\s*protobuf\.EnumValueDescriptor\(\);')
RE_ASSIGN = re.compile(r'^(pb_table\.)?(\w+)\.(\w+)\s*=\s*(.*?)\s*$')
RE_SUBID = re.compile(r'^(\w+)\s*=\s*(\d+)\s*$')
RE_MESSAGECLASS = re.compile(r'^(\w+)\s*=\s*protobuf\.Message\((\w+)\)\s*$')


def unquote(v):
    v = v.strip()
    if v.startswith('"') and v.endswith('"') and len(v) >= 2:
        return v[1:-1]
    if v == "nil":
        return None
    if v == "true":
        return True
    if v == "false":
        return False
    if re.fullmatch(r'-?\d+', v):
        return int(v)
    if re.fullmatch(r'-?\d+\.\d+', v):
        return float(v)
    if v == "{}":
        return {}
    return v  # 变量引用（如 enum_type = GAMEERRCODE）


def parse_module(path):
    """解析一个 _pb.dec 文件，返回 (name, dict)"""
    modname = os.path.basename(path)
    if modname.endswith(".dec"):
        modname = modname[:-4]

    text = open(path, "r", encoding="utf-8", errors="replace").read()
    lines = text.split("\n")

    messages = {}     # var -> attrs
    fields = {}       # var -> attrs
    enums = {}        # var -> attrs
    enumvals = {}     # var -> attrs
    subids = {}
    lua_class = {}    # MSGVAR -> Lua 类名

    for raw in lines:
        line = raw.strip()
        if not line or line.startswith("--"):
            continue

        m = RE_DESCRIPTOR.match(line)
        if m:
            messages[m.group(1)] = {"fields": []}
            continue
        m = RE_FIELDDESC.match(line)
        if m:
            fields[m.group(1)] = {}
            continue
        m = RE_ENUMDESC.match(line)
        if m:
            enums[m.group(1)] = {"values": []}
            continue
        m = RE_ENUMVAL.match(line)
        if m:
            enumvals[m.group(1)] = {}
            continue
        m = RE_MESSAGECLASS.match(line)
        if m:
            lua_class[m.group(2)] = m.group(1)
            continue

        m = RE_ASSIGN.match(line)
        if m:
            is_pbtable, obj, attr, val = m.groups()
            if is_pbtable:
                if obj in fields:
                    fields[obj][attr] = unquote(val)
                elif obj in enums:
                    if attr == "values":
                        enums[obj]["values"] = re.findall(r'pb_table\.(\w+)', val)
                    else:
                        enums[obj][attr] = unquote(val)
                elif obj in enumvals:
                    enumvals[obj][attr] = unquote(val)
                elif obj in messages:
                    if attr == "fields":
                        messages[obj]["fields"] = re.findall(r'pb_table\.(\w+)', val)
                    else:
                        messages[obj][attr] = unquote(val)
                continue
            else:
                if obj in messages:
                    if attr == "fields":
                        messages[obj]["fields"] = re.findall(r'pb_table\.(\w+)', val)
                    else:
                        messages[obj][attr] = unquote(val)
                elif obj in enums:
                    if attr == "values":
                        enums[obj]["values"] = re.findall(r'pb_table\.(\w+)', val)
                    else:
                        enums[obj][attr] = unquote(val)
                continue

        m = RE_SUBID.match(line)
        if m and not line.startswith("local"):
            subids[m.group(1)] = int(m.group(2))
            continue

    # 把 enum 变量名回填成 enum 名（字段的 enum_type 记的是变量名）
    enum_var_to_name = {v: a.get("name", v) for v, a in enums.items()}
    # 消息型字段用 .message_type = <Descriptor 变量>，回填成消息名
    msg_var_to_name = {v: a.get("name", v) for v, a in messages.items()}

    msg_list = []
    for var, attrs in messages.items():
        flist = []
        for fvar in attrs.get("fields", []):
            fa = fields.get(fvar)
            if fa is None:
                flist.append({"var": fvar, "_missing": True})
                continue
            et = fa.get("enum_type")
            mt = fa.get("message_type")
            flist.append({
                "var": fvar,
                "name": fa.get("name"),
                "number": fa.get("number"),
                "label": fa.get("label"),      # 1=optional 2=required 3=repeated
                "type": fa.get("type"),
                "cpp_type": fa.get("cpp_type"),
                "type_name": fa.get("type_name"),
                "message_type": msg_var_to_name.get(mt, mt),
                "enum_type": enum_var_to_name.get(et, et),
                "default_value": fa.get("default_value"),
                "has_default_value": fa.get("has_default_value"),
            })
        msg_list.append({
            "var": var,
            "lua_class": lua_class.get(var),
            "name": attrs.get("name"),
            "full_name": attrs.get("full_name"),
            "fields": flist,
        })

    enum_list = []
    for var, attrs in enums.items():
        vals = []
        for vvar in attrs.get("values", []):
            va = enumvals.get(vvar, {})
            vals.append({"name": va.get("name"), "number": va.get("number")})
        enum_list.append({"var": var, "name": attrs.get("name"), "values": vals})

    return modname, {
        "module": modname,
        "messages": msg_list,
        "enums": enum_list,
        "subids": subids,
    }


def build_schema(pb_dir):
    schema = {}
    for fn in sorted(os.listdir(pb_dir)):
        if not fn.endswith("_pb.dec"):
            continue
        mod, data = parse_module(os.path.join(pb_dir, fn))
        schema[mod] = data
    return schema


def dump_message(schema, msg_name):
    found = []
    for mod, data in schema.items():
        for m in data["messages"]:
            if m["name"] == msg_name or m["var"] == msg_name or m["lua_class"] == msg_name:
                found.append((mod, m))
    if not found:
        print("未找到消息 %s" % msg_name, file=sys.stderr)
        return 1
    for mod, m in found:
        print("=" * 78)
        print("module   : %s" % mod)
        print("message  : %s   (Lua 类名 %s, 变量 %s)" % (m["name"], m["lua_class"], m["var"]))
        print("full_name: %s" % m["full_name"])
        print("-" * 78)
        print("%-4s %-26s %-4s %-3s %-5s %-9s %-6s %s" % ("#", "name", "type", "lbl", "cpp", "msg/type", "req?", "extra"))
        for f in m["fields"]:
            if f.get("_missing"):
                print("  ?? %s (字段属性缺失)" % f["var"])
                continue
            extra = []
            if f.get("type_name"):
                extra.append("type_name=%s" % f["type_name"])
            if f.get("enum_type"):
                extra.append("enum=%s" % f["enum_type"])
            if f.get("has_default_value"):
                extra.append("default=%r" % (f["default_value"],))
            label = f["label"]
            req = {1: "-", 2: "REQ", 3: "REP"}.get(label, str(label))
            print("%-4s %-26s %-4s %-3s %-5s %-9s %-6s %s" % (
                f["number"], f["name"], f["type"], label, f["cpp_type"],
                f.get("message_type") or "", req, " ".join(extra)))
        print()
    return 0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=os.path.join(SCRIPT_DIR, "logic-pb-schema.json"))
    ap.add_argument("--msg", help="打印指定消息的字段")
    ap.add_argument("--module", help="打印指定模块的所有消息")
    ap.add_argument("--subids", help="打印指定模块的 subID 常量")
    ap.add_argument("--enum", help="打印指定枚举")
    args = ap.parse_args()

    pb_dir = find_pb_lua_dir()
    schema = build_schema(pb_dir)

    if args.msg:
        return dump_message(schema, args.msg)

    if args.module:
        data = schema.get(args.module)
        if not data:
            print("未知模块 %s；可用：%s" % (args.module, ", ".join(sorted(schema))), file=sys.stderr)
            return 1
        for m in data["messages"]:
            print("%-34s <- Lua 类 %-30s %d 字段" % (m["name"], m["lua_class"], len(m["fields"])))
        return 0

    if args.subids:
        data = schema.get(args.subids)
        if not data:
            print("未知模块 %s" % args.subids, file=sys.stderr)
            return 1
        for k, v in sorted(data["subids"].items(), key=lambda kv: kv[1]):
            print("%-34s %d" % (k, v))
        return 0

    if args.enum:
        for mod, data in schema.items():
            for e in data["enums"]:
                if e["name"] == args.enum or e["var"] == args.enum:
                    print("enum %s (module %s)" % (e["name"], mod))
                    for v in e["values"]:
                        print("  %-40s %s" % (v["name"], v["number"]))
        return 0

    with open(args.out, "w", encoding="utf-8") as fh:
        json.dump(schema, fh, ensure_ascii=False, indent=1, sort_keys=True)
    nmsg = sum(len(d["messages"]) for d in schema.values())
    nfld = sum(len(m["fields"]) for d in schema.values() for m in d["messages"])
    print("已导出 %d 个模块 / %d 个消息 / %d 个字段 -> %s" % (len(schema), nmsg, nfld, args.out))
    return 0


if __name__ == "__main__":
    sys.exit(main())
