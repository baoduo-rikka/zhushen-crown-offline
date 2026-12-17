# 角色成长：转职 / 技能学习升级装配（离线版 `logic.growth`）

> 负责范围：角色成长（转职、技能学习/升级/装配）真实状态变化与客户端回包。
> 落盘文件（仅这三份）：
> - `服务端/logic/growth.lua`（新增，独占；未改任何现有 logic 文件、未改 init.lua / const.lua / login.lua / thing.lua / castle.lua）
> - `测试/logic-growth.lua`（新增）
> - `文档/v4/growth.md`（本文件）
>
> **测试状态：已实际跑通 LuaJIT 单测 `[logic-growth] pass=560 fail=0`，`logic-run.ps1 -Filter growth` 退出码 0。**
> （过程中 Lead 03:20 看到的 pass=557/fail=2 是旧版测试的两处断言笔误：① 槽位解锁场景忘了学习 1101 已先扣 30 银币，实际应余 49940；② learnSilverCost=0 场景误用了已装配的 50402 触发“同组已拥有”拒绝，已改用未拥有的 1101。修复后 560/0。）

---

## 1. Lead 集成清单（需要 Lead 操作的只有下面几项）

### 1.1 `init.lua` 的 `modules` 追加一行（必须）
当前（本次工作期间只读确认）为：
```lua
local modules = { "logic.recruit", "logic.task" }
```
改为（如期间已有其它模块加入，则在同一列表里追加 `"logic.growth"` 一项）：
```lua
local modules = { "logic.recruit", "logic.task", "logic.growth" }
```
`growth.lua` 导出 `M.ROUTES = {{cmd, sub, handler, 说明}, ...}`（4 条，全部 `C.cmd.THING`），`init.lua` 的既有合并循环会直接接入，无需其它改动。`init.lua` 和 `const.lua` 均**未被本代理修改**。

### 1.2 `init.lua` 的 `CLASS_OVERRIDE` 手填项（入站 1012 必须）
`ThingMsg_pb` 的请求枚举 `eEquipSkillCSC = 1012` 名字带 `CSC`，`init.lua` 默认类名推导得到 `EquipSkillCSC`，而真实消息类是 `EquipSkillCS`；不补这项时 `parseRequest(3001,1012,raw)` 返回 nil，handler 收到 nil 后回 `eErrNullObject`，客户端点装配会提示失败。请在 `CLASS_OVERRIDE.ThingMsg_pb` 表中加入：
```lua
eEquipSkillCSC = "EquipSkillCS",
```
实测（`logic-growth.lua` 运行时打印）：
```
init.requestClassName(THING,1038/1039/1012/1040) = LearnSkillSC / UpgradeSkillSC / nil / ChangeJobCS
```
即转职 1040 与学习/升级 1038/1039 默认已经能解出请求对象，无需 override；只有 1012 需要。

### 1.3 客户端打包侧补丁提示（不属于本代理可写范围，未改客户端源码/APK）
原客户端 `GameController.dec:372-394` 的 `LearnSkillCS` / `UpgradeSkillCS` 引用了 pb 模块里**不存在**的请求类/常量（`protocol/README.md` 的 BROKEN 段与 `classmap.lua` 也记录了）。协议表 `ThingMsg_pb.dec` 里只有 `eLearnSkillSC=1038` / `eUpgradeSkillSC=1039`，没有 `eLearnSkillCS/eUpgradeSkillCS`，也没有 `LearnSkillCS/UpgradeSkillCS` 类。因此：
- **服务端已按真实 sub 1038/1039 监听**，请求体可直接用 `ThingMsg_pb.LearnSkillSC()` / `UpgradeSkillSC()` 类发送（`uid` 字段号 2、`skillId` 字段号 3，与响应同布局；字段 1 `errCode` 请求时不填）。测试 G 段用真实 protobuf 编码→解码→handler 验证了该路径。
- 真机要点亮“编辑技能”页的学习/升级按钮，需要打包侧在客户端补丁里把这两处改成真实请求对象与枚举（或做等价别名映射），这属于 Lead/客户端补丁负责范围；本模块测试无法替代真机验证。
- 装配 `EquipSkillCS`、转职 `ChangeJobCS` 是原客户端正常可发的请求，配合 1.2 即可收发。

### 1.4 `login.lua` 登录补发条件（重要遗留风险，需 Lead 决定如何处理）
`logic/login.lua` 的 `flushPendingGroups` 目前只对 `#actor.skills > 0` 的角色补发 `SkillsSC`。本模块按客户端 `SkillPart` 语义维护状态：**已装配技能从 `actor.skills` 移除、只留在 `actor.slots`**。因此当角色把学到的技能全部装配后（例如只学 50204 并装到槽 1），`actor.skills` 为空、`actor.slots[1]=50204`：
- 本次在线会话显示正常（本模块每次成功变更都推 `EquipSkillSC + SkillsSC + ActiveSkillSC`）；
- 存档往返也完整保留 `skills/slots`；
- 但**重登/重启后**现有 login 补发条件看不到仅装配的技能，客户端 `SkillPart` 会是空的，需要 Lead 把补发条件放宽为调用 `require("logic.growth").needsSkillsFlush(actor)`（本模块已提供并单测）或等价判断“skills 非空 或 slots 有非 0 或 skillId/adSkillId 非 0”。该文件不在我的可写范围，未修改。

---

## 2. 协议依据（客户端源码 / pb 描述，全部只读核对）

| 消息 | 方向与 sub（`C.pb.Thing` 真实名字） | 字段 | 客户端消费位置 |
|---|---|---|---|
| `ChangeJobCS` | 入站 `eChangeJobCS=1040` | uid=1,newJobId=2 | GameController.dec:387-394 |
| `ChangeJobSC` | 出站 `eChangeJobSC=1041` | errCode=1,uid=2 | RunGameState 映射 `eChangeJobSC`：errCode≠OK 则提示返回；否则 ThingFactory:ChangeJobSC → CHANGE_JOP_SUCCEED(creature)；ChangeJobWnd/SucceedWnd 从 creature 的 props 读 OCCUP 与六维 |
| `LearnSkillCS` | 入站 `eLearnSkillSC=1038`（原客户端缺请求枚举，见 1.3） | uid,skillId | — |
| `LearnSkillSC` | 出站 `eLearnSkillSC=1038` | errCode=1,uid=2,skillId=3 | RunGameState `eLearnSkillSC`：判 errCode；ThingFactory:LearnSkillSC → skillPart:LearnSkill(skillId) → 追加具体新技能 id |
| `UpgradeSkillCS` | 入站 `eUpgradeSkillSC=1039`（同上） | uid,skillId | — |
| `UpgradeSkillSC` | 出站 `eUpgradeSkillSC=1039` | errCode=1,uid=2,skillId=3 | RunGameState `eUpgradeSkillSC`：判 errCode；ThingFactory:UpgradeSkillSC → skillPart:UpgradeSkill(ret.skillId) |
| `EquipSkillCS` | 入站 `eEquipSkillCSC=1012`（请求枚举带 CSC；请求 slot 已是 0 基，见 GameController:363-370 `request.slot = slot - 1`） | uid=1,slot=2,skillId=3 | — |
| `EquipSkillSC` | 出站同 sub `eEquipSkillCSC=1012` | errCode=1,uid=2,slot=3,skillId=4,oldSkillId=5 | RunGameState 映射 `eEquipSkillCSC`：判 errCode；ThingFactory:EquipSkillSC → skillPart:updateSkill(ret.slot+1, ret.skillId, ret.oldSkillId) |
| `SkillsSC` | 出站 `eSkillsSC=1011` | uid=1,skills=2(rep),slots=3(rep),skillId=4,adSkillId=5 | ThingFactory:SkillsSC：clear；逐项 addSkill；`ipairs(ret.slots)` 以 **1 基** setSlot(k,v)；setSkillID/setAdSkillID |
| `ActiveSkillSC` | 出站 `eActiveSkillSC=1032` | uid=1,skillId=2,adSkillId=3 | ThingFactory:ActiveSkillSC → skillPart:activeSkill(skillId, adSkillId) |
| `ThingBrushPropMsgSC` | 出站 `eBrushPropSC=1005` | uid=1,propID=2,valueType=3(=0 整型),intValue=4 | ThingFactory:ThingBrushProp → thing:setProp(propID,newValue,true)；转职后的 OCCUP/属性与学习/升级后的顶栏银币都靠它刷新 |

### 2.1 关键客户端语义与升级 SC 的“旧 id”怪癖
- `skill.dec` `SkillPart:updateSkill(slot_,skillid_,oldSkillid_)`：若 new==old 直接 return；new>0 时从 `skillIds_` 删除第一个等于 new 的项（装配）；old>0 时把 old 加回 `skillIds_`（卸下/被替换回已学列表）；`slots_[slot_] = new`。
- `UpgradeSkill(skillid)`：把参数当**旧技能 id**，取 `SkillsConfig:get(skillid).nextskill` 作为升级后的新 id 去替换槽值、重标 UI 项。因此服务端 `UpgradeSkillSC.skillId` **回显被升级的旧 id**（例如 50204→50205 时回 50204），随后再推一帧权威 `SkillsSC`（其中已是新 id 50205）纠正客户端 `SkillPart:UpgradeSkill` 尾部的已知小毛病（它把旧 id 又 addSkill 回去）。这是按真实客户端消费定的协议语义，文档与测试均固定。
- 同理 `LearnSkillSC.skillId` 是**新学到的具体技能 id**（学习仅接受链首，故等于请求 id；客户端 `LearnSkill` 直接 addSkill(skillId)）。
- `EquipSkillSC.slot` 回显**线槽位 0 基**（客户端加 1 后更新内部槽）；`oldSkillId` 是替换/卸载前该槽的技能 id，空槽为 0；卸载回包 `skillId=0`、`oldSkillId=被卸技能`。客户端对同一技能装配/卸载都会按该对字段更新已学列表。

---

## 3. 状态结构与离线配置

### 3.1 actor 状态（`store.actors[uid]`）
- `actor.props[CREATURE_PROP_*]`：`logic/thing.lua` `propsFromTemplate` 构造。初始模板（初心者 99）：LVL=1、STR=2 DEX=2 AGI=1 VIT=1 PER=0 WIL=0、HP=HP_MAX=2、OCCUP=99、EXP=0（`ACTOR_PROP_EXP`）。
- `actor.skills`：**已学但未装配**的具体技能 id 数组（与 castle.lua / login.lua 约定一致）。
- `actor.slots`：**1 基内部槽位下标 → 具体技能 id**，0 为空；本模块成功变更后规范为 `[1..6]` 六个值。`SkillsSC.slots` 直接发送该数组（客户端 `ipairs` 1..6 调 `setSlot(k,v)`）。线槽位 `wire = 内部下标 - 1`。
- `actor.skillId` / `actor.adSkillId`：主动技能展示位，缺失按 0；`SkillsSC` 与 `ActiveSkillSC` 都携带，模块不会自动改这两个值。
- 持久化：沿用逻辑层约定，成功变更调用 `ctx.store_dirty()`（真实进程里由 core 落盘 `offline_save.json`）；测试用 `data.store.encode/decode` 做全档往返断言 OCCUP、六维、skills、slots 均已可序列化落盘。

### 3.2 内嵌真实配置子集（从客户端 `app/cfg/data/jobs.dec`、`skills.dec` 的 zip 内 lua 文本抽取）
`jobs.lua` 共 110 行、`skills.lua` 4036 条。完整表过大且精英职业/传代/地图点系统未接，`growth.lua` 内嵌以下**真实数据子集**并明确边界：客户端仍用它自己的完整 `JobConfig/SkillsConfig` 显示模型、名称和需求；服务端只对下列职业/技能开放写入。

**职业（10 个，字段名按原表；`silver` 取自 `reqloot` 战利品组首个 `lt1_type=2` 的 `lt1_param1`，`REWARD_TYPE.SILVER=2` 与 castle.lua 一致）**

| jobid | 名称(脚本名) | bfmodel | hp | preJob | reqLvl | reqmappoint | 属性门槛 | reqloot | 银币消耗 | defSlot | 六维基准 str/dex/agi/vit/per/wil |
|---|---|---|---|---|---|---|---|---|---|---|---|
| 99 | SCRIPT_JOB_NAME_99 初心者 | chuxinzhe | 2 | 初始 | 1 | — | — | — | 0 | 0 | 1/1/1/1/0/0 |
| 6 | SCRIPT_JOB_NAME_6 锐格守卫 | ruigeshouwei | 4 | 99 | 1 | 0 | — | — | 0 | 1 | 2.4/2.0/0.8/3.8/0/0 |
| 100 | SCRIPT_JOB_NAME_100 轻步兵 | qingbubing | 4 | 99 | 10 | 106 | — | 20100 | 30 | 1 | 2.6/2.4/3.8/1.2/0/0 |
| 110 | SCRIPT_JOB_NAME_110 狂战士 | fuzhanshi | 8 | 100 | 30 | 350 | str15 agi10 | 20110 | 200 | 2 | 8.8421/1.6842/5.6842/3.7895/0/0 |
| 200 | SCRIPT_JOB_NAME_200 重步兵 | zhongbubing | 4 | 99 | 10 | 106 | — | 20200 | 30 | 1 | 2.6667/2.2222/0.8889/4.2222/0/0 |
| 220 | SCRIPT_JOB_NAME_220 盾卫兵 | dunweibing | 8 | 200 | 30 | 350 | dex10 val15 | 20220 | 200 | 2 | 4.0/5.7778/1.7778/8.4444/0/0 |
| 300 | SCRIPT_JOB_NAME_300 见习骑兵 | jianxiqibing | 4 | 99 | 10 | 106 | — | 20300 | 50 | 1 | 3.5/2.5/1.5/2.5/0/0 |
| 310 | SCRIPT_JOB_NAME_310 轻骑兵 | qingqibing | 8 | 300 | 30 | 350 | str10 dex15 | 20310 | 200 | 2 | 6.0/7.5/2.0/4.5/0/0 |
| 320 | SCRIPT_JOB_NAME_320 中骑兵 | zhongqibing | 8 | 300 | 30 | 553 | str15 val10 | 20320 | 200 | 2 | 7.5/3.5/2.0/7.0/0/0 |
| 500 | SCRIPT_JOB_NAME_500 见习法师 | jianxifashi | 4 | 99 | 10 | 450 | — | 20500 | 10 | 1 | 0/2.0/0.4/0.8/3.4/3.4 |

（中文名称为原版 jobs.lua 中 sv 语言列对应译名；服务端只存脚本名，显示走客户端 `StringConfig`。`reqval` 对应 VIT；原表 `strup…wilup` 成长系数不参与离线转职公式。）

**技能链（4 条共 25 个具体 id；原表无 `groupID` 字段，由客户端 `SkillsConfig:loadEnd` 沿 `nextskill` 递归补成链尾 id；本模块用链首 `baseId` 作 `groupID` 仅做同组相等判断）**

| 链（`nextskill` 依次 +1，末级为 0） | 级数 | slot 位掩码 | eliteType | skillType | ctype | actor_prop_weight | 可装配内部槽 |
|---|---|---|---|---|---|---|---|
| 50204→50205 | 2 | 129 (1+128) | 1 | 1 | 1 | 0 | 1、8（非精英仅槽1） |
| 50402→50403→50404→50405 | 4 | 129 | 2 | 2 | 1 | 0 | 1、8（非精英仅槽1） |
| 1101→…→1112 | 12 | 120 (8+16+32+64) | 0 | 6 | 1 | 1 | 4、5、6、7 |
| 1201→…→1212 | 12 | 120 | 0 | 6 | 1 | 1 | 4、5、6、7 |

---

## 4. 规则（离线规则，均为本模块定义并单测，非原版服务端逐行逻辑）

### 4.1 转职 `ChangeJobCS{uid,newJobId}` → `ChangeJobSC{errCode,uid}`
- 校验顺序（任一失败只回一帧 `ChangeJobSC{errCode,uid}`，**不扣费、不改任何状态、不 dirty、不推属性帧**）：
  1. `uid` 是正整数且在 `store.actors` 中存在 → 否则 `eErrNullObject`；
  2. `newJobId` 为整数且在 `M.JOBS` → 否则 `eOperationWrong`；初始职业 99 不可作为转入目标；当前职业须在内嵌表且不等于目标；目标 `preJob` 必须等于当前职业；
  3. `LVL >= reqLvl`；`STR/DEX/AGI/VIT/PER/WIL` 分别满足 `reqstr/reqdex/reqagi/reqval/reqpre/reqwil` → 否则 `eOperationWrong`；
  4. 银币 >= 目标 `silver`（`reqloot` 银币部分）→ 否则 `eErrNotEnoughSilver`。
  - `reqmappoint` **只记录不校验**（没有离线地图解锁状态机）；这是与原创条件的明确差异，避免误以为校验了地图点。
- 成功（真实状态变化）：
  - 银币从 `store.user.props[USER_PROP_SILVER]`（缺失回退 `user.silver`）扣减并同步 `user.silver`；
  - `props[OCCUP] = newJobId`；
  - 六维按新旧职业配置基准差平移后四舍五入取整：`new = floor(old + newBase - oldBase + 0.5)`（对应客户端 `ChangeJobSucceedWnd` 用新旧 `JobConfig` 的 str…wil 差值展示转职成长；离线属性是整数，不使用客户端的 ×10000 定点展示）。**等级 LVL、经验 ACTOR_PROP_EXP、actor.skills、actor.slots、skillId/adSkillId 全部保留不动**；
  - `HP_MAX = floor(oldHP_MAX * newJob.hp / oldJob.hp + 0.5)`（不小于 1）；`HP = min(oldHP, newHP_MAX)`（不免费回满，只钳制）；
  - 按 `thing.lua propsFromTemplate` 相同离线公式重算派生属性：`PATK=STR*2`（模板 atk 为 0）、`PDEF=floor(VIT/2)`、`MATK=WIL*2`、`MDEF=floor(WIL/2)`、`BATTLE_AGI=AGI`、`WGT_MAX=1000+STR*100`、`PHIT=100+DEX*2`、`MHIT=100+WIL*2`；
  - 帧序：`ChangeJobSC{errCode=eErrOK,uid}` → 每个变化的 prop 一帧 `ThingBrushPropMsgSC{uid,propID,valueType=0,intValue}`（OCCUP、六维、HP_MAX、HP、8 个派生，共 17 项）→ 若 cost>0 一帧银币刷新（`uid=user.uid, propID=USER_PROP_SILVER`）→ 一帧 `SkillsSC`（`defSlot+3` 解锁数变化，保持客户端技能态一致）；
  - `ctx.store_dirty()` 一次。
- 内置可玩链条：初始 99 在 LVL1 即可银币 0 转真实职业 **6 锐格守卫**（preJob99、reqLvl1、无 reqloot，模型/occu/属性全部变化）；升到 LVL10 后 99→100/200/300/500（分别扣 30/30/50/10 银币）；进阶 100→110、200→220、300→310/320 需 LVL30 与属性门槛，各扣 200 银币（测试用注入模拟成长后的 LVL/属性验证）。**其余职业（含全部精英职业、传代、高阶链）未开放，返回 `eOperationWrong`。**

### 4.2 技能学习 `LearnSkillCS`（入站 sub 1038）→ `LearnSkillSC{errCode,uid,skillId}`
- 规则：仅可学习内嵌 4 条链的 1 级（`rank==1`：50204、50402、1101、1201）；高阶 id 直接学拒绝；同一组已拥有任意一级（在已学列表**或**已装配任意槽）再学同组拒绝；不校验职业/技能书/等级前置。消耗离线定价银币 `M.RULES.learnSilverCost`（默认 **30**，可在测试/平衡时调小；`0` 表示免费）。
- 失败：仅回一帧 `LearnSkillSC{errCode=E,uid,skillId(规范化回显)}`：角色不存在 `eErrNullObject`；未知/非根/重复 `eOperationWrong`；余额不足 `eErrNotEnoughSilver`。不改状态、不扣费、不 dirty。
- 成功：扣银币，把请求的具体 id 追加到 `actor.skills` 末尾（`ensureSkillState` 补齐 `actor.slots` 为六个 0）。帧序：`LearnSkillSC{errCode=eErrOK,uid,skillId}` → `SkillsSC` → `ActiveSkillSC` → 若 cost>0 银币刷新帧；`store_dirty()` 一次。返回的 `skillId` 即新学的具体技能 id。

### 4.3 技能升级 `UpgradeSkillCS`（入站 sub 1039）→ `UpgradeSkillSC{errCode,uid,skillId=旧id}`
- 规则：请求 `skillId` 必须是角色**当前实际拥有的这一级**（在已学未装列表或任意槽中）；该级 `nextskill>0` 且在表内；升级后的 newId 尚未被拥有。没有“技能点”系统，消耗离线定价银币 `M.RULES.upgradeSilverCost`（默认 **50**）。
- 失败：仅一帧 `UpgradeSkillSC{errCode,uid,skillId=旧id回显}`：角色不存在 `eErrNullObject`；未知技能/未拥有该级/已是最高级（含请求已是新一级）/下一级已被拥有 `eOperationWrong`；余额不足 `eErrNotEnoughSilver`。不改状态、不扣费、不 dirty。满级（50205、50405、1112、1212）无 nextskill，不可再升。
- 成功：扣银币；把 `actor.skills` 中等于 oldId 的项、`actor.slots[1..6]` 中等于 oldId 的项全部替换为 newId（**已装备的升级后仍占原槽**，已学未装的仍留在已学列表原位置）；银币刷新帧。帧序：`UpgradeSkillSC{errCode=eErrOK,uid,skillId=oldId}` → `SkillsSC`（新 id）→ `ActiveSkillSC` → 银币刷新；`store_dirty()` 一次。连升：50402→50403→50404→50405 可行，每级 50。

### 4.4 技能装配/卸载 `EquipSkillCS{uid,slot,skillId}`
- `slot` 为 **0 基线槽位**，须是整数 `0..5`（内部 `1..6`）；越界/非整数（含字符串、小数、nil）→ `eOperationWrong`，失败回包把不合法 slot/skillId 规范化成 0 再编码，避免回包本身无法序列化。
- 卸载：`skillId==0`；内部槽 2 保留不可卸；槽未解锁或空槽拒绝 `eOperationWrong`；成功清 0 该槽，并把 old 技能加回 `actor.skills`（去重）。
- 装配：`skillId>0`；须在 `M.SKILLS` 且当前已拥有（在已学列表；已装在同槽视为重复拒绝；已装别的槽不允许一技能占两槽）；内部槽 2（线槽位 1）为职业被动专用，**离线一律不开放装配/卸载**；槽位必须已解锁：`内部槽 <= defSlot + 3`（与客户端 `SkillPart:bLockSlot` 一致；精英再 +2，本表无精英职业）——初心者 99 只解锁内部 1..3（线 0..2），轻步兵/重骑兵/骑兵入门/法师/锐格守卫 defSlot=1 解锁内部 1..4（线 0..3），30 级进阶职业 defSlot=2 解锁内部 1..5（线 0..4）；技能 `slot` 位掩码必须含该内部槽位（`slot==0` 通用）。因此 50204/50402 只能装内部槽 1（线 0）；1101..1112/1201..1212 只能装内部槽 4..7（线 3..6），非精英只有转职到 defSlot>=1 后才解锁槽 4。同槽同技能拒绝 `eOperationWrong`。
- 成功：从已学列表移除新技能（首次出现），若原槽有 old 则把 old 加回已学列表，槽写新技能；不扣银币。帧序：`EquipSkillSC{errCode=eErrOK,uid,slot=线槽位,skillId,oldSkillId=原槽值或0}` → `SkillsSC` → `ActiveSkillSC`；`store_dirty()` 一次。替换同槽（old>0）与卸载均按客户端 `updateSkill(new,old)` 的旧技能回列表语义维护，不产生重复/丢失。

### 4.5 帧与编码
- 所有回包经 `pbwrap.new("ThingMsg_pb", <SC 类>)` 构造并经 `ctx.respond(C.cmd.THING, C.pb.Thing.<真实枚举>, msg)` 发出；常量全部直接引用 `C.pb.Thing` / `C.prop` / `C.pb.Err` 名字（`eErrOK=1`、`eOperationWrong`、`eErrNullObject`、`eErrNotEnoughSilver`），除注释/文档外逻辑层不硬编码数字枚举。
- `SkillsSC` 每次成功学习/升级/装配/卸载及转职后都会推；`ActiveSkillSC` 随技能成功变更推送（缺省 `skillId/adSkillId=0`，与 `SkillsSC`、castle/login 的 nil→0 行为一致）。转职不改变 `skillId/adSkillId`，只推 `SkillsSC`。
- 测试对**每一帧**做 `pbwrap.encode` 真实编码并断言字节非空；对 7 类响应/通知 SC 再 `pbwrap.decode` 往返并校验字段（errCode、uid、skillId、oldSkillId、slot、skills[]、slots[] 六个值、银币 intValue 等）。

---

## 5. 未实现 / 明确边界（不注册路由、不回假包）

| 项 | 状态 | 原因 |
|---|---|---|
| `ActorSetGrowthPerkCS{actorId=1,perkGroup=2}`（1177）→ `ActorSetGrowthPerkSC{gameErrCode=1,actorId=2}`（1178） | **未实现** | 字段可读，但客户端 `perks` 配置是巨大特质行表，缺少“成长天赋组选项/每组可选档位/消耗资源或次数/前置解锁”的权威离线规则；不同 perkGroup 的合法取值与差异化效果无法从现有证据确定。按“不确定不做假回包”要求不注册 1177 路由，该请求会被 router 忽略（客户端单通道可能超时/无响应，属已知未覆盖功能）。`ROUTES` 与测试 A 段均断言未注册。 |
| `ActorSetEliteTransCS{actorId=1,lock=2,str=3,vit=4,per=5}`（1179） | **未实现** | 客户端无对应 SC 消息类（单向请求），`lock/str/vit/per` 的锁定语义、重分配点数上限/总量守恒/消耗与精英职业转换流程未确认；不能编造 `ActorSetEliteTransSC` 或假成功事件。不注册。 |
| 精英职业转职/精英额外槽位（内部槽 8、9） | 未开放 | 内嵌 JOBS 仅普通职业（isElite=0）；`unlockSlotCount` 已预留精英 +2 规则但无表项可达。精英转职目标不在 `M.JOBS` → `eOperationWrong`。 |
| 其余职业树（如 120 流氓、111/112/… 高阶、410/420 弓系、510/610 法系、精英 9xxx） | 未开放 | 为控制内嵌数据与测试范围只收录 10 个真实职业；它们是原表真实条目，但未收录目标一律 `eOperationWrong`，不会误写属性。 |
| 转职 `reqmappoint` 地图点解锁校验、战利品里 type=5 等非银币资源消耗 | 未建模 | 离线没有地图点解锁状态机和资源扣除接入；`silver` 只取 `reqloot` 组的银币项（例如 110/220/310/320 的原组还含 type=5 资源，本模块只扣 200 银币）。 |
| 学习前置（技能书/职业/等级/师承）、升级其它资源消耗、技能点 | 未建模 | 原版 `EditSkillWnd` 学习/升级的服务端消耗配置不在解包内；按文档化离线定价（学 30、升 50 银币）闭环，`M.RULES` 可调。装备本身免费。 |
| 属性成长曲线（strup 等）、除上述派生外的战斗属性/模型/兵种移动修正 | 未做 | 转职只影响 OCCUP、六维基准平移、HP_MAX/HP 钳制与 8 个既有派生；其它 props 与等级经验保留原值。 |
| 真机验证 | 未做（本代理禁操作模拟器） | 单测为纯 LuaJIT harness；真机需 Lead 按 §1 接 init + EquipSkillCSC override，并注意 §1.3 客户端学习/升级请求缺陷与 §1.4 重登补发条件。 |

---

## 6. 测试命令与结果

```powershell
Set-Location -LiteralPath 'E:\手游解包\诸神\离线改造'
powershell -NoProfile -ExecutionPolicy Bypass -File '测试\logic-run.ps1' -Filter growth
```
实测末行输出（LuaJIT 2.1.1720049189）：
```
[logic-growth] pass=560 fail=0
PASS  logic-growth.lua  (exit=0)
ALL PASS: 1 script(s)
```
覆盖段落（`测试/logic-growth.lua`）：
- A 路由/枚举（1011/1012/1032/1038/1039/1040/1041/1005）+ `init.requestClassName` 打印 + 成长天赋/精英传代未注册断言 + `needsSkillsFlush` helper；
- B 初始角色（职业 99、skills 空、LVL1、50000 银币、解锁 3 槽）；不存在角色/非法职业/初始职业/等级不足/跨阶均不改状态不扣费；99→6（OCCUP=6、六维 3/3/1/4/0/0、HP_MAX=4 HP=2、8 个派生、17 项属性 brush 帧、SkillsSC、dirty、存档往返 OCCUP=6）；
- C 99→100（扣 30、银币 49970、4/3/4/1、HP_MAX=4 HP=2、保留 LVL10/EXP77/skills/slots、存档往返）；再 100→110（扣 200、余 49770、26/2/14/4、HP_MAX=8 HP=2、派生 PATK52/PDEF2/BATTLE_AGI14/WGT_MAX3600/PHIT104；重复转拒绝）；等级不足、属性门槛不足、余额不足均不改状态；另 99→500（扣 10、含 PER/WIL 基准平移 3/3/3）、99→300→320（扣 50+200）；
- D 学习 50204：4 帧 + 编码往返 + 状态/扣费 30/dirty/存档往返；未知/非根/重复/字符串/缺参/链末级/不存在角色全部拒绝不改状态；余额 10<30 → eErrNotEnoughSilver 且回显 skillId；同组已装配再学拒绝；
- E 升级 50204→50205：4 帧 + 回包 skillId=旧 id 50204 + 权威 SkillsSC 为 50205 + 扣 50（余 49950）+ 存档往返；满级/旧 id 不拥有/未知/缺参均拒绝不改状态；50402→50403→50404 连升各扣 50；余额 20<50 拒绝；**已装备技能升级保槽**（槽1 50204→50205、已学列表空）+ 卸下后回已学列表 {50205}；
- F 学 50204/50402 后装配槽 0（oldSkillId=0、skills 剩 50402、slots[1]=50204、存档往返）；同槽替换 50402（oldSkillId=50204、50204 回已学、SkillsSC 编码往返）；重复装配同技能拒绝且 oldSkillId 仍回显当前值；卸载（oldSkillId=50402、回已学列表）；卸载空槽拒绝；11 组非法装配参数（越界/小数/字符串/缺参/未拥有/未知/槽2保留/掩码不兼容/未解锁）全部不改状态；初心者装被动 1101 到线 0 不兼容、线 3 槽4未解锁均拒绝，转职轻步兵扣 30 后解锁槽 4 装配成功（slots={0,0,0,1101,0,0} 往返）、再卸下回已学；槽2装备/卸载均拒绝；`learnSilverCost=0` 成功且不发银币帧；
- G 真实 protobuf 入站往返：`ChangeJobCS`（编码→解码→handler→真实转职）、`EquipSkillCS`（→真实装配）、`LearnSkillSC`/`UpgradeSkillSC` 布局作为请求体（→真实学习/升级），每段回包全部再编码/解码校验。

（§5 未实现项不参与“官方行为”断言；`ActorSetGrowthPerkCS/EliteTrans` 仅断言未注册路由。）

## 7. 真机回归：actor9 转职成功后角色页仍显示“新兵/旧属性”的排查与客户端补丁

### 7.1 结论（服务端无丢帧，属角色页 UI 选中对象错位 + 局部刷新缺口）

真机复现：转职窗口给 `离线先祖·柒`（actor9，LVL22、OCCUP=99）选轻步兵(100)成功后，弹窗内已是新职业，存档 `actors[9].props[6]=100`、银币 50902→50872；关闭弹窗回到角色页，顶部还是“新兵”，六维仍旧值。逐段核对结果：

- **服务端/协议侧正确**：`changeJobReq` 实测写出 20 帧：`ChangeJobSC{errCode=OK,uid}`(sub 1041) → 17×`ThingBrushPropMsgSC`(1005：OCCUP、六维、HP/HP_MAX、8 个派生) → 银币 brush(1005) → `SkillsSC`(1011)。`ThingFactory:ThingBrushProp(ret)` 已对 actor9 调用 `setProp(...,true)`，客户端 actor9 对象是最新的；`ChangeJobSC` 只有 `errCode/uid` 是协议本身，不含职业字段。
- **角色页显示的不是 actor9**：服务端 `flushPendingGroups` 发出的现役队伍 g0＝battle 队列前 6 人＝actor2..7；`离线先祖·柒`(actor9) 在先祖队伍 g4。`HeroWnd` 的 `teamGroupsView_:initData(groupID)` 只列当前队伍的 uid，`setSelectedFirstItem()` 自动选中第一个头像＝**actor2（LVL3、OCCUP=99）**。截图顶部“1 个等级 3 + 5 个等级 1”、中部新兵/等级 3 正是 actor2，不是 actor9 的旧缓存。新号默认没有其它入口把 actor9 放进当前页。
- **祖先队伍页签被数据开关隐藏**：`TeamButtonsView:checkTeam2Unlocked()` 读 `DataPart:getValue(DataPropID.DATA_FUN_TEMP_U_D)`，该常量=220；`DataPart:getValue` 缺键返回 0。当前存档 `datas={'30':5,'31':999,'42':50}` 没有 220，所以“先祖队伍”页签不可点，无法手动切到含 actor9 的 g4。
- **真实刷新缺口（即使目标正被选中）**：`HeroWnd` 只监听 `CREATURE_PERK_REFRESH / THING_PROPCHANGE_EVENT / EQUIP_PART_REFRESH / SKILL_PART_REFRESH / REFRESH_ACTOR_SHOWFASHION / UPDATE_PHOTO_WITH_FASHION / REFRESH_ACTOR_HIDECHANGEEQUIP / UPDATE_ORNAMENT_SKILL_SLOTS`。其中 `THING_PROPCHANGE_EVENT` 分支只 `teamActorPropView_:updateProps()` + `teamActorSkillView_:updateApView()`，**不重绘** `teamActorInfoView_`（职业名/职业图标/职业小人/等级/经验/头像）与 `actorNameView_`；`TeamActorInfoView` 自身无事件订阅，只在 `setActor(actor,animType)` 调 `UIHelper.setCreatureBasic(...,true)` 全量重绘。`HeroWnd` 未监听 `CHANGE_JOP_SUCCEED`，`ActorPartSC` 对已存在 uid 也不会改 `selectedActor_`。因此纯服务端再补帧无法让角色页切换选中对象，也无法让职业文案随 brush 自动更新。

### 7.2 已在工作区落盘的客户端补丁副本（未改共享 stage/客户端源码/APK）

按 Lead“先在工作区做副本，不直接改共享客户端”的授权，新增了相对 `打包\stage\src\app\` 目录结构的补丁副本，原共享文件未动：

- `文档/v4/growth-patch/app/windows/main/HeroWnd.luac`（基线：打包 stage 明文 `HeroWnd.luac`，306 行）
- `文档/v4/growth-patch/app/windows/city/ChangeJobWnd.luac`（基线：打包 stage 明文 `ChangeJobWnd.luac`，709 行）
- 同名目录 `文档/v4/growth-patch/HeroWnd.diff`、`ChangeJobWnd.diff` 为相对 stage 的统一 diff，可直接审阅。

改动内容（两文件均已 `luajit -b` 编译语法检查，exit 0）：

1. `ChangeJobWnd:onSucceed(creature)` 开头：`if creature then _G.__offlineGrowthFocusActorUID = creature:getUID() end`，记录最近一次成功转职的角色。
2. `HeroWnd:addTouchListener()/removeTouchListener()` 增删 `EventID.CHANGE_JOP_SUCCEED` 订阅；`HeroWnd:onEvent` 增分支：`self.init_ and body and self:isVisible()` 时调用新增 `applyGrowthFocusActor(body)`（角色页仍在转职弹窗背后可见的路径）。
3. `HeroWnd:showUI()` 在 `teamButtonsView_:initData(...)` 之后调用 `applyGrowthFocusActor()` 消费 `_G.__offlineGrowthFocusActorUID`（下次进入角色页的路径，消费后清空）。
4. 新增 `HeroWnd:applyGrowthFocusActor(focusActor)`：
   - 若目标角色 `isAncestor()` 且 `DataPart:getValue(DataPropID.DATA_FUN_TEMP_U_D)>0` 且当前页签不是先祖：先 `teamButtonsView_:onClickCallback(ActorGroupID.ANCIENT_TOWER_GROUP_ID)` 切到 g4；
   - 目标已在当前列表且就是 `selectedActor_`：直接全量重绘 `actorNameView_:setCreature`、`teamActorInfoView_:setActor(actor,self.animType_)`、`teamActorEquipView_:setActor`、`teamActorSkillView_:setActor`、`teamActorPropView_:setActor`，并 `teamGroupsView_:updateItemByData(uid)`；
   - 目标在当前列表但未选中：`teamGroupsView_:setSelectedByData(uid)`（触发框架 `onClickItem→onGroupItemClick→setSelectedActor` 全量渲染）；
   - 目标不在当前列表（如未解锁先祖页签，或 `isAncestor` 判定不成立）：`teamGroupsView_:clearSelectedItem()` 清旧头像高亮，`self.selectedActor_=nil; self:setSelectedActor(actor)` 直接展示其最新详情（头像行不出现高亮，但职业名/图标/小人/等级/六维/技能/装备均为该角色最新值）。

### 7.3 集成与验证边界

- Lead 如需采用：在备份后把上述两个副本覆盖到 `打包\stage\src\app\windows\main\HeroWnd.luac`、`打包\stage\src\app\windows\city\ChangeJobWnd.luac`，按现有流程重打包验证；共享文件或 overlay 由 Lead 决定。若后续重新从 decrypted 反编译覆盖这两个文件，需重新应用 diff。
- 可选服务端配合（本代理未改）：在登录初始化时设 `store.datas[220]=1`（神庙/先祖页签解锁）可让补丁走“切到先祖队伍并正确高亮 actor9”分支；不设该开关时补丁仍会走 fallback 直接显示 actor9 最新详情。该开关属 login/data 初始化，不在 growth.lua 可写范围，需 Lead 决定是否放开。
- 预期（需真机最终确认）：重打补丁包后按原复现路径转职 actor9 → 关闭成功弹窗回角色页，应看到 actor9（离线先祖·柒、LVL22、轻步兵、新六维/负重等）而非 actor2；若 actor2 本身被选中并转职，已选中分支会立即全量重绘其职业名/图标/小人/等级/六维。
- 验证现状：growth.lua 本轮无改动；重跑 `powershell -NoProfile -ExecutionPolicy Bypass -File 测试/logic-run.ps1 -Filter growth` 仍为 `pass=560 fail=0`、ALL PASS。两个补丁副本仅通过 LuaJIT 语法编译校验（exit 0），本代理不操作模拟器/真机，运行效果由 Lead/QA 实测确认。
