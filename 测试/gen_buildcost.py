# -*- coding: utf-8 -*-
"""从客户端配置生成「建造/升级消耗表」服务端模块。

数据来源（都在反汇编产物里，不依赖设备）：
  assets/src/app/cfg/data/castle/castle.lua   —— 每栋建筑 levels[N].lvlup = 战利品组 id
  assets/src/app/cfg/data/loot/loot.lua       —— loot_group_id → lt*_type/param1/param2

语义（对着客户端 CastleLevelUpWnd.dec:192-193 校准过）：
  CastleConfig:getCastleLevel(当前等级).lvlup → LootConfig:get(id).rewards
  getCastleLevel(L) = levels[L+1]（loadEnd 里 `castleLevel[i-1] = level`）
  ⇒ 「从 L 升到 L+1」的价格 = levels[L+1].lvlup，L=0 即建造价。
  实测 L=3 时取到 36003 → 银币 2780 / 砂岩 140 / 木材 69，与游戏内灰按钮一致。

reward.type：2 = SILVER（param1 = 数量）
             5 = RESOUCE（param1 = 数量，param2 = 资源 id）
输出：服务端/logic/buildcost.lua（生成文件，勿手改）
"""

import os
import re

ROOT = r"E:\手游解包\诸神\诸神皇冠_反汇编\decrypted_zip\assets\src\app\cfg\data"
CASTLE = os.path.join(ROOT, "castle", "castle.lua")
LOOT = os.path.join(ROOT, "loot", "loot.lua")
OUT = r"E:\手游解包\诸神\离线改造\服务端\logic\buildcost.lua"

# 配置 key → BuildingTypeEnum（app/base/global.dec:BuildingTypeEnum）
KEY_TO_TYPE = {
    "castle": 1,
    "mercenary": 2,
    "smithy": 3,
    "market": 4,
    "library": 5,
    "matchMaker": 6,
    "train": 8,
    "temple": 9,
    "clan": 10,
    "manor": 12,
    "alchemy": 13,
}

REWARD_SILVER = 2
REWARD_RESOUCE = 5


def read(path):
    raw = open(path, "rb").read()
    for enc in ("utf-8", "gb18030"):
        try:
            return raw.decode(enc)
        except UnicodeDecodeError:
            continue
    return raw.decode("utf-8", "replace")


def parse_buildings(text):
    """{ key: [lootId0, lootId1, ...] }，下标 = 当前等级。"""
    out = {}
    starts = [(m.group(1), m.start()) for m in re.finditer(r"^\t([A-Za-z_][A-Za-z0-9_]*) = \{", text, re.M)]
    for i, (key, pos) in enumerate(starts):
        end = starts[i + 1][1] if i + 1 < len(starts) else len(text)
        block = text[pos:end]
        lv = [int(x) for x in re.findall(r"\blvlup = (\d+)", block)]
        if lv and key in KEY_TO_TYPE:
            out[key] = lv
    return out


def parse_loot(text):
    """{ lootGroupId: {'silver': n, 'res': {id: n}} } —— 只收 lt1..lt4。"""
    out = {}
    for m in re.finditer(r"loot_group_id = (\d+),(.*?)\n\t\}", text, re.S):
        gid = int(m.group(1))
        body = m.group(2)
        silver = 0
        res = {}
        for k in (1, 2, 3, 4):
            tm = re.search(r"lt%d_type = (\d+)" % k, body)
            if not tm:
                continue
            typ = int(tm.group(1))
            p1 = re.search(r"lt%d_param1 = (\d+)" % k, body)
            p2 = re.search(r"lt%d_param2 = (\d+)" % k, body)
            if typ == REWARD_SILVER:
                silver += int(p1.group(1)) if p1 else 0
            elif typ == REWARD_RESOUCE:
                rid = int(p2.group(1)) if p2 else 0
                cnt = int(p1.group(1)) if p1 else 0
                if rid > 0 and cnt > 0:
                    res[rid] = res.get(rid, 0) + cnt
        if silver or res:
            out[gid] = (silver, res)
    return out


def lua_table_res(res):
    if not res:
        return "{}"
    items = ", ".join("[%d] = %d" % (k, res[k]) for k in sorted(res))
    return "{ " + items + " }"


def main():
    buildings = parse_buildings(read(CASTLE))
    loot = parse_loot(read(LOOT))

    need = {}
    for key, levels in buildings.items():
        for lid in levels:
            if lid:
                need[lid] = True

    lines = []
    lines.append("--------------------------------------------------------------------------------")
    lines.append("-- buildcost.lua —— 建造/升级消耗表（自动生成，勿手改）")
    lines.append("--")
    lines.append("-- 生成器：测试\\gen_buildcost.py")
    lines.append("-- 数据源：assets/src/app/cfg/data/castle/castle.lua（levels[N].lvlup）")
    lines.append("--         assets/src/app/cfg/data/loot/loot.lua（loot_group_id → lt*_type/param）")
    lines.append("--")
    lines.append("-- 取价规则（与客户端 CastleLevelUpWnd.dec:192 一致）：")
    lines.append("--   CastleConfig:getCastleLevel(L).lvlup = levels[L+1].lvlup")
    lines.append("--   ⇒ 从 L 级升到 L+1 级的价格 = BUILDING[type][L] 指向的 LOOT 行。")
    lines.append("--   L = 0 表示「从无到有」的建造价。")
    lines.append("--")
    lines.append("-- LOOT[id] = { silver = 银币, res = { [资源id] = 数量 } }")
    lines.append("--   资源 id：14 砂岩 / 15 木材 / 24 金刚 / 101 花钢岩（const.lua:145-148）")
    lines.append("--------------------------------------------------------------------------------")
    lines.append("")
    lines.append("local M = {}")
    lines.append("")
    lines.append("M.LOOT = {")
    for lid in sorted(need):
        if lid in loot:
            silver, res = loot[lid]
            lines.append(
                "    [%d] = { silver = %d, res = %s },"
                % (lid, silver, lua_table_res(res))
            )
        else:
            lines.append("    [%d] = { silver = 0, res = {} },   -- 配置缺行，按免费处理" % lid)
    lines.append("}")
    lines.append("")
    lines.append("-- BUILDING[BuildingTypeEnum][当前等级] = 战利品组 id（下一级的价）")
    lines.append("M.BUILDING = {")
    for key, type_id in sorted(KEY_TO_TYPE.items(), key=lambda kv: kv[1]):
        levels = buildings.get(key)
        if not levels:
            continue
        rows = []
        for cur in range(0, len(levels)):
            lid = levels[cur] if cur < len(levels) else 0
            rows.append("[%d] = %d" % (cur, lid))
        lines.append("    [%d] = { %s },   -- %s" % (type_id, ", ".join(rows), key))
    lines.append("}")
    lines.append("")
    lines.append("-- @return table|nil  { silver = n, res = { [id] = n } }")
    lines.append("function M.cost(typeId, level)")
    lines.append("    local row = M.BUILDING[typeId]")
    lines.append("    if not row then return nil end")
    lines.append("    local lootId = row[level] or 0")
    lines.append("    if lootId == 0 then return nil end")
    lines.append("    return M.LOOT[lootId] or nil")
    lines.append("end")
    lines.append("")
    lines.append("return M")
    lines.append("")

    text = "\n".join(lines)
    os.makedirs(os.path.dirname(OUT), exist_ok=True)
    with open(OUT, "w", encoding="utf-8", newline="\n") as f:
        f.write(text)
    print("wrote", OUT, len(text), "bytes;loot 行数", sum(1 for _ in need if _ in loot))


if __name__ == "__main__":
    main()
