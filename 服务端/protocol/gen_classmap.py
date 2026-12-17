#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
gen_classmap.py -- 从客户端源码里**抽取并校验**的 (cmdID, subID) -> 消息类 映射。

【为什么必须抽取，不能靠命名约定】
  客户端 subID 常量与消息类的名字**并不一致**，实测 860 个模块级 e* 常量里
  有 369 个（43%）按「e + 类名」的约定猜不出来，且猜错**不报错**，
  只会静默解析出全默认值的消息。实证反例：
      eRestCSC(1065)             -> 类 UserRestCSC            （不是 RestCSC）
      eCreateActorGroupCSC(1020) -> 类 CreateActorGroupCS     （不是 ...CSC）
      eCreateUserSC(1000)        -> 类 CreateUserMsgSC
      eBarberSetDescentCSC(1002) -> 类 SetBarberDescentCS
      eListAvailableTaskCS(1000) -> 类 ListAvailableCommissionCS
  所以映射必须来自真实调用点。

【抽取依据（客户端自己怎么配对，我们就怎么记）】
  GameController.dec 里每个请求都是同一个函数内先造对象、再发包：
      function GameController:LoginReq()
          local request = LoginMsg_pb.LoginReq()          <-- 对象类
          request.name = Account.name
          ...
          self:sendMessage(GlobalMsgDef_pb.eLoginMsg,     <-- cmdID 枚举
                           LoginMsg_pb.eLoginReq,         <-- subID 枚举 + 它的模块
                           request)                       <-- 变量名 = 上面那个
      end
  规则：同一函数体内，取 sendMessage 第三个实参的变量名，回查它的 `= Xxx_pb.Class()` 赋值。

【为什么还要校验（这一步抓到 5 个客户端 bug）】
  抽取只反映"客户端想发什么"，不代表常量/类真的存在。本脚本解析
  pb_lua/*.pb 的描述符，核对：
    * subID 常量在该模块里存在（否则 sendMessage(_, nil, _) 会 tolua_error）
    * 消息类在该模块里存在（否则 `local request = Xxx_pb.Foo()` 直接 attempt to call nil）
  任一不成立就归入 `broken` 段（**不进索引**），并在文件里留下证据。
  实测 282 条里有 5 条属于此类。

【输出】protocol/classmap.lua —— 存**名字**而不是数字，
  数字在运行时由 pb.lua 从 GlobalMsgDef_pb / 各 *_pb 现取并自校验，
  客户端改号段也不会让映射失效。

用法：
    python gen_classmap.py                       # 自动定位 decrypted
    python gen_classmap.py --decrypted <path> --out <classmap.lua>
"""

import argparse
import os
import re
import sys

# ---------------------------------------------------------------- 定位源码

def find_decrypted(explicit=None):
    if explicit:
        return explicit
    env = os.environ.get("ZS_DECRYPTED")
    if env and os.path.isdir(env):
        return env
    here = os.path.dirname(os.path.abspath(__file__))
    root = here
    for _ in range(4):
        root = os.path.dirname(root)
    probe = os.path.join("assets", "src", "protobuf", "protobuf.dec")
    cand = os.path.join(root, "decrypted")
    if os.path.isfile(os.path.join(cand, probe)):
        return cand
    if os.path.isdir(root):
        for name in sorted(os.listdir(root)):
            sub = os.path.join(root, name)
            if os.path.isdir(sub) and os.path.isfile(os.path.join(sub, "decrypted", probe)):
                return os.path.join(sub, "decrypted")
    return None


RE_FUNC = re.compile(r"^function\s+(\w+)[:.](\w+)\s*\(", re.M)
RE_ASSIGN_CALL = re.compile(r"local\s+(\w+)\s*=\s*(\w+_pb)\.(\w+)\s*\(\s*\)")
RE_ASSIGN_CALL2 = re.compile(r"\b(\w+)\s*=\s*(\w+_pb)\.(\w+)\s*\(\s*\)")
RE_SEND = re.compile(
    r"sendMessage\s*\(\s*GlobalMsgDef_pb\.(\w+)\s*,\s*(\w+_pb)\.(e\w+)\s*,\s*([\w\.]+)\s*\)"
)
# 描述符文件里的模块级常量与消息类
RE_CONST = re.compile(r"^(\w+)\s*=\s*(\d+)\s*$", re.M)
RE_CLASS = re.compile(r"^(\w+)\s*=\s*protobuf\.Message\(", re.M)


def split_functions(text):
    marks = []
    for m in RE_FUNC.finditer(text):
        line = text.count("\n", 0, m.start()) + 1
        marks.append((m.group(2), line, m.start()))
    out = []
    for i, (name, line, start) in enumerate(marks):
        end = marks[i + 1][2] if i + 1 < len(marks) else len(text)
        out.append((name, line, text[start:end]))
    return out


def scan_pb_lua(decrypted):
    """解析 pb_lua/*_pb.dec，得到 {mod: {"consts": {...}, "classes": {...}}}"""
    d = os.path.join(decrypted, "assets", "src", "app", "net", "pb_lua")
    info = {}
    if not os.path.isdir(d):
        return info
    for fn in sorted(os.listdir(d)):
        if not fn.endswith(".dec"):
            continue
        mod = fn[:-4]                     # LoginMsg_pb.dec -> LoginMsg_pb
        with open(os.path.join(d, fn), "r", encoding="utf-8", errors="replace") as f:
            text = f.read()
        info[mod] = {
            "consts": {m.group(1): int(m.group(2)) for m in RE_CONST.finditer(text)},
            "classes": set(m.group(1) for m in RE_CLASS.finditer(text)),
        }
    return info


def extract_requests(decrypted, pbinfo):
    path = os.path.join(decrypted, "assets", "src", "app", "net", "GameController.dec")
    if not os.path.isfile(path):
        return [], [], ["找不到 " + path]
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        text = f.read()

    base = os.path.basename(path)
    rows, broken, warns = [], [], []
    for fname, fline, body in split_functions(text):
        if "sendMessage" not in body:
            continue
        var2cls = {}
        for m in RE_ASSIGN_CALL.finditer(body):
            var2cls.setdefault(m.group(1), (m.group(2), m.group(3)))
        for m in RE_ASSIGN_CALL2.finditer(body):
            var2cls.setdefault(m.group(1), (m.group(2), m.group(3)))

        for s in RE_SEND.finditer(body):
            cmd_enum, enum_mod, sub_enum, arg = s.group(1), s.group(2), s.group(3), s.group(4)
            var = arg.split(".")[-1]
            line = fline + body.count("\n", 0, s.start())
            src = "%s:%d" % (base, line)
            hit = var2cls.get(var)
            if hit is None:
                warns.append("  ! %s %s/%s 第三个实参 %r 回查不到 `= Xxx_pb.Class()` 赋值"
                             % (src, cmd_enum, sub_enum, var))
                continue
            obj_mod, cls = hit
            if obj_mod != enum_mod:
                warns.append("  ~ %s %s 的枚举模块 %s 与对象模块 %s 不一致（跨模块发送，按调用点记录）"
                             % (src, sub_enum, enum_mod, obj_mod))

            reasons = []
            ei = pbinfo.get(enum_mod)
            if ei is None:
                reasons.append("模块 %s 不存在" % enum_mod)
            elif sub_enum not in ei["consts"]:
                cand = [k for k in ei["consts"]
                        if k.lower() == sub_enum.lower()
                        or (k.endswith("SC") and sub_enum.endswith("CS")
                            and k[:-2].lower() == sub_enum[:-2].lower())]
                reasons.append("常量 %s 不存在于 %s%s"
                               % (sub_enum, enum_mod,
                                  ("（疑似应为 %s）" % cand[0]) if cand else ""))
            oi = pbinfo.get(obj_mod)
            if oi is None:
                reasons.append("模块 %s 不存在" % obj_mod)
            elif cls not in oi["classes"]:
                cand = [c for c in oi["classes"]
                        if c.lower() == cls.lower()
                        or (c.endswith("SC") and cls.endswith("CS")
                            and c[:-2].lower() == cls[:-2].lower())]
                reasons.append("消息类 %s 不存在于 %s%s"
                               % (cls, obj_mod,
                                  ("（疑似应为 %s）" % cand[0]) if cand else ""))

            row = {"cmd": cmd_enum, "sub": sub_enum, "enumMod": enum_mod,
                   "mod": obj_mod, "cls": cls, "dir": "req", "src": src, "fn": fname}
            if reasons:
                row["why"] = "；".join(reasons)
                broken.append(row)
            else:
                rows.append(row)
    return rows, broken, warns


HEADER = """--------------------------------------------------------------------------------
-- protocol/classmap.lua —— **自动生成，请勿手改**（改 gen_classmap.py 再重新生成）
--
-- 来源：%(srcs)s（经 pb_lua/*_pb 描述符校验）
-- 抽取依据：GameController.dec 里每个请求都在同一函数内
--     local request = LoginMsg_pb.LoginReq()
--     self:sendMessage(GlobalMsgDef_pb.eLoginMsg, LoginMsg_pb.eLoginReq, request)
--   => (cmdID=eLoginMsg, subID=eLoginReq) 的消息类是 LoginMsg_pb.LoginReq
--
-- 【为什么需要它】客户端 subID 常量名与消息类名**并不一致**，实测 860 个 e* 常量里
-- 有 369 个（43%%）按「e + 类名」的约定猜不出来（猜错不报错，只会静默解析出默认值）：
--     eRestCSC(1065)             -> UserRestCSC
--     eCreateActorGroupCSC(1020) -> CreateActorGroupCS
--     eCreateUserSC(1000)        -> CreateUserMsgSC
--     eBarberSetDescentCSC(1002) -> SetBarberDescentCS
-- 表里只放**已校验存在**的映射；校验不过的见文件末尾 BROKEN 段。
--
-- 字段：cmd/sub = 客户端枚举常量**名**（数字运行时现取，避免号段变动失效）
--       enumMod = subID 常量所属模块（跨模块发送时 != mod）
--       mod/cls = 消息类所属模块与类名
--       dir     = req（本表目前只覆盖请求方向，见 BROKEN 段后的说明）
--       src     = 抽取位置，便于回溯
--------------------------------------------------------------------------------

local M = {
%(rows)s}

-- ============================ BROKEN（客户端 bug，勿在此表里用） ============================
-- 这些发包点引用了**不存在的常量或类**，在客户端根本发不出去：
--   sendMessage(_, nil, _) -> ByteArray:writeInt16(nil) -> tolua_error
--   local request = Xxx_pb.Foo()  且 Foo 不存在 -> attempt to call nil
-- 记录在此备查；离线服务端不需要为它们实现 handler。
-- 若将来要支持对应功能，需要先修客户端（Lead / pack-dev 侧）或加别名路由。
M.BROKEN = {
%(broken)s}

-- 【方向说明】本表只覆盖**请求方向**（客户端发、服务端解析）。
-- 响应方向（服务端发、客户端解析）**没有可机械抽取的绑定**：
-- 客户端按 cmdID 挂模块处理函数（RunGameState.dec:46 `self.msg_[GlobalMsgDef_pb.eGameMsg] = gameMsg`），
-- 再在各函数内部按 subID 分支，源码里不存在 (subID 常量 -> 类名) 的成对写法。
-- => 响应类名必须由 logic 层显式给出。

return M
"""


def emit_lua(rows, broken, srcs):
    rl = []
    for r in rows:
        rl.append('    { cmd = "%s", sub = "%s", enumMod = "%s", mod = "%s", cls = "%s", '
                  'dir = "%s", src = "%s" },\n'
                  % (r["cmd"], r["sub"], r["enumMod"], r["mod"], r["cls"], r["dir"], r["src"]))
    bl = []
    for r in broken:
        bl.append('    { cmd = "%s", sub = "%s", enumMod = "%s", mod = "%s", cls = "%s", '
                  'src = "%s", why = "%s" },\n'
                  % (r["cmd"], r["sub"], r["enumMod"], r["mod"], r["cls"], r["src"],
                     r["why"].replace('"', "'")))
    return HEADER % {"rows": "".join(rl), "broken": "".join(bl), "srcs": ", ".join(srcs)}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--decrypted")
    ap.add_argument("--out")
    args = ap.parse_args()

    decrypted = find_decrypted(args.decrypted)
    if not decrypted:
        print("找不到 decrypted 目录，请用 --decrypted 指定或设置 ZS_DECRYPTED", file=sys.stderr)
        return 2

    pbinfo = scan_pb_lua(decrypted)
    if not pbinfo:
        print("解析 pb_lua/*.dec 失败（描述符目录不存在？）", file=sys.stderr)
        return 2

    rows, broken, warns = extract_requests(decrypted, pbinfo)
    if not rows and not broken:
        print("没有抽到任何映射（正则或源码结构变了？）", file=sys.stderr)
        for w in warns:
            print(w, file=sys.stderr)
        return 1

    # 去重
    seen, uniq = {}, []
    for r in rows:
        key = (r["cmd"], r["sub"])
        if key in seen:
            if seen[key]["cls"] != r["cls"]:
                warns.append("  ! %s/%s 抽到两个不同类名: %s vs %s (%s / %s)"
                             % (r["cmd"], r["sub"], seen[key]["cls"], r["cls"],
                                seen[key]["src"], r["src"]))
            continue
        seen[key] = r
        uniq.append(r)
    uniq.sort(key=lambda r: (r["enumMod"], r["sub"]))
    broken.sort(key=lambda r: (r["enumMod"], r["sub"]))

    out = args.out or os.path.join(os.path.dirname(os.path.abspath(__file__)), "classmap.lua")
    with open(out, "w", encoding="utf-8", newline="\n") as f:
        f.write(emit_lua(uniq, broken, ["assets/src/app/net/GameController.dec"]))

    print("校验通过 %d 条 -> 索引；%d 条 BROKEN（客户端 bug）" % (len(uniq), len(broken)))
    print("输出: %s" % out)
    for r in broken:
        print("  BROKEN %s %s/%s: %s" % (r["src"], r["cmd"], r["sub"], r["why"]))
    if warns:
        print("提示 %d 条：" % len(warns))
        for w in warns:
            print(w)
    return 0


if __name__ == "__main__":
    sys.exit(main())
