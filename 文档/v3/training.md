# 训练所 / 城堡（castle.lua）离线实现记录

范围：`服务端/logic/castle.lua`（独占）、`测试/logic-training.lua`。其它文件未改。

---

## 1. 协议依据（客户端源码，新包_2.1.36.87091/decrypted/assets/src/app）

### 1.1 子命令号（`net/pb_lua/CastlelMsg_pb.luac`）
| 常量 | 值 | 行号 |
|---|---|---|
| eCastleOpenNurseryCSC | 1005 | 1794 |
| eCastleNurserySetTeacherCSC | 1006 | 1788 |
| eCastleNurserySetRunCSC | 1007 | 1786 |
| eCastleNurserySetStudentsCSC | 1012 | 1787 |
| eCastlePracticeSetCSC | 1008 | 1798 |
| eCastlePracticeReturnCSC | 1009 | 1797 |
| eCastlePracticeTakeCSC | 1010 | 1800 |
| eCastlePracticeSetOutCSC | 1011 | 1799 |
| eCastleOpenPracticeCSC | 10013 | 1795 |
| eCastleSetLearnSkillCSC | 1014 | 1805 |
| eCastleOpenLearnSkillCSC | 1015 | 1793 |
| eCastleLeaveCS | 1003 | 1784 |

客户端发送点：`net/GameController.luac:559,566,651,658,670,677,688,697,705,713,725,1703,1713`。
`castle.lua` 里 `SID` 表与 `C.pb.Castle.*` 一一对应（`init.lua` 已注册路由，CLASS_OVERRIDE 已处理 C 尾巴）。

### 1.2 字段（`net/pb_lua/CastlelMsg_pb.luac` / `DbEntity_pb.luac`）
- `SetOutPracticeCS{teacher=1,student=2,region=3,month=4,strategy=5,cost=6}`（CastlelMsg_pb.luac:787-853）
- `Practice{startTime=1,endTime=2,select=3,events=4(repeated PracticeEvent),teacher=5,student=6,status=7,returnTime=8,region=9,strategy=10,budget=11,initialEndTime=12}`（DbEntity_pb.luac:3723-3848）
- `PracticeEvent{id,time,params(repeated)}`；`SkillsSC{uid,skills,slots,skillId,adSkillId}`；`LearnSkillSC{errCode,uid,skillId}`；`ThingBrushPropMsgSC{uid,propID,valueType,intValue,strValue}`（字段见 `测试/logic-pb-schema.json`）

### 1.3 历练 status 枚举（`base/global.luac:1428-1433`）
```
PRACTICE_STATUS = { INIT = 0, SETOUT = 1, RETURN = 2, HOME = 3 }
```
- `INIT=0` 初始 / 可配置；`SETOUT=1` 出发中；`RETURN=2` 返回（可领取，`PracticeView.luac:219` 用 `status <= INIT` 判断“未出发”）；`HOME=3` 到家。
- 客户端 `windows/castle/practice/PracticeView.luac:253` 的默认槽 `{teacher=0,student=0,status=INIT,events={},startTime=0,endTime=0,region=0,strategy=0,budget=0,initialEndTime=0}`。

### 1.4 事件 / 奖励枚举（客户端 `windows/castle/practice/PracticeEvent.luac`、`PracticeResultWnd.luac`）
- 事件类型：`EXP=0, INJURED=1, PURGE=2, LOOT=3, DEC=4, TITLE=5, TASK=6, PRESTIGE=7, AUGITE=8, NOTHING=9`
- `PracticeEvent.parse` 对未知/无配置 event id 已做 `cfg and ...` 保护；`EXP` 行取 `params[1]` 累进经验；`LOOT` 行把 `params` 按三元组 `(type, id, count)` 交给 `getRewardNames`，`REWARD_TYPE = { SILVER=2, CRYSTAL=3, RESOUCE=5, PRESTIGE=6 }`。
- 配置表 `cfg/data/practice.luac`（gzip 二进制，不展开）真实事件 id 例：`100001`(EXP,param=30)、`100002`(EXP,180)、`100003`(EXP,90)、`101001`(INJURED)、`103001`(LOOT)、`109001`(NOTHING)。本实现只用其中 `100001`（EXP）与 `103001`（LOOT），且**参数由服务端按自定规则生成**，不依赖配置表数值。
- `CastleConfig`（`app/CastleConfig.luac`）：`datebase` / `getBuildings()` 里 `train` 段有 `unitTime=12, maxTime=60, timeCost=20300, learnTime=6, nursery.teacherCost=4, nursery.studentCost={50,150,250}` —— 服务端只用来覆盖规则常量（`pcall+rawget` 降级，无配置走默认值）。

### 1.5 leaveReq
`CastleLeaveCS{reserve=0}`：客户端 `GameController.luac:566` 有发送函数，但全客户端无调用点，也**没有对应 SC**（`CastlelMsg_pb` 中无 `CastleLeaveSC`）。语义为离开城堡界面（腾出城堡占用），没有可回包。实现为：先做一次静默补算（`onTimeAdvanced` 到当前时间，有变化落盘）→ `store_dirty` → `print("[CASTLEDBG] leave")`，不回帧。

---

## 2. 存档结构与写入

`castle.nursery = { teachers={}, students={}, running=0/1, startTime, endTime, lastDone }`
`castle.practice[loc] = { startTime, endTime, select, events={}, teacher, student, status, returnTime, region, strategy, budget, initialEndTime, month, reward={exp,silver,sand} }`
`castle.learns[loc] = { startTime, endTime, teacher, student, skillId, lvl }`
- 所有只写字符串/数字/布尔/数组；`events` 是数组（`{id,time,params={...}}`），可 JSON 往返（已测）。
- 每个会改存档的 handler 都在改动后调 `if ctx and ctx.store_dirty then ctx.store_dirty() end`：
  `setNurseryReq / setNurseryStudentsReq / setNurseryRunReq / setPracticeReq / returnPracticeReq / takePracticeReq / setOutPracticeReq / setLearnSkillReq / leaveReq`；`onTimeAdvanced` 在 `settled>0` 时调用；`open*Req` 的 `silentCatchup` 有变化时调用；`openReq/setNameReq` 沿用原有落盘。

---

## 3. onTimeAdvanced(store, oldTime, newTime, ctx) 行为规则

签名兼容 `(store, old, new, ctx)` 与 `(ctx, old, new)`；`ctx` 可为 nil；`newTime` 缺省回落 `store.user.worldTime`；返回本次结算条数 `settled`。

### 3.1 历练 practice（`settlePractice`）
| 条件 | 动作 |
|---|---|
| `status==1` 且 `endTime<=0` | 缺省 `endTime = now` |
| `status==1` 且 `now >= endTime` | 生成 `reward = { exp, silver, sand }` 与 `events`；`status = 2`；`returnTime = endTime + 1`；若 `now >= returnTime` 同次直接 `status = 3` |
| `status==2` 且 `now >= returnTime` | `status = 3`（HOME） |
| `status>=2` 且已结算 | 幂等：`reward` 不清空前不重复发奖（`applyPracticeReward` 发完清 `reward`） |

- 时长：`months = endTime - startTime`（`<=0` 取 1），上限 `maxTime`（默认 60）。
- 自定数值（**非原版精确复刻**，配置表未给出离线可用的产出表）：
  - `mul = 1 + (strategy==2 and 0.25 or 0) + min(0.5, max(0, region-1) * 0.05)`
  - `exp = floor(30 * months * mul)`，`silver = floor(40 * months * mul)`，`sand = floor(months / 6)`（砂岩 resourceId=14，6 个月 1 个）
  - 每 6 个月一条 EXP 事件 `{id=100001, time=start+已完成月, params={floor(30*step*mul)}}`，末尾一条 LOOT 事件 `{id=103001, params={2,0,silver[,5,14,sand]}}`（参数按客户端 `getRewardNames` 三元组约定）。
  - 学生经验来自事件 EXP 累加；发放时：`ACTOR_PROP_EXP += exp`，每 `900` 经验加 1 点主属性（按 `actorId % 6` 确定性轮转 STR/DEX/AGI/VIT/PER/WIL，避免随机不可复现）；银币写 `user.props[USER_PROP_SILVER]` + `user.silver` 并推 `ThingBrushPropSC`；砂岩写 `store.resources[14]` 并推资源同步。
- `takeReq`：先补结算；`status>=2` 时 `grantPractice` 发奖、复位槽、推经验/属性帧；`status<1` 且有数据则清槽。
- `returnPracticeReq`：`status==1` 时把 `endTime` 收到 `now` 后结算（提前召回按已过月数计）；其它状态清槽（兼容旧断言 12.4）。
- `setOutPracticeReq`：写 `teacher/student/region/strategy/budget/month`，`startTime=now`，`endTime=now+months`（1..60），`initialEndTime=endTime`，`returnTime=0`，`status=1`，清旧 `events/reward`；无槽时自动开槽 `maxSlot+1`。
- 大跳时间/离线很久：`now` 直接与 `endTime` 比较，一次结算完毕（到期返回 RETURN，超 `endTime+1` 直接 HOME）。

### 3.2 学校 nursery（`settleNursery`）
- `running==1`：缺 `startTime/endTime` 时补 `start=now, end=now+12`；`now >= endTime` 时：
  - 学生 `ACTOR_PROP_EXP += 15 * months`，属性 `floor(months/6)` 点（至少 1）；教师 `+ 5 * months` 经验；
  - `running=0, startTime=0, endTime=0, lastDone=now, teachers={}, students={}`（教师占用解除）；
  - 推 `UpdateNurserySC` 及经验/属性帧。
- `setNurseryRunReq` 首次置 `running=1` 时写 `startTime=now, endTime=now+12`（`learnTime`/`nurseryMonths` 可由 `CastleConfig.train.nursery.learnTime` 覆盖）。
- 数值为**自定规则**（按月线性，单调）；`CastleConfig.train.unitTime/maxTime/learnTime` 有配置时覆盖默认 12/60/6。

### 3.3 传授 learns（`settleLearns`）
- `startTime>0` 且 `now >= startTime + learnMonths`（默认 6）且有学生且 `skillId>0`：
  - `newId = skillId + lvl + 1`（客户端/专属存档约定：学到的技能存为连号 id）；写入 `student.skills`（去重）；`d.lvl = lvl + 1`；`d.startTime = 0`（复位可再学下一级不重复发）。
  - 推 `LearnSkillSC{uid, skillId=newId}`（`C.cmd.THING, eLearnSkillSC`）与 `SkillsSC{uid, skills, slots, skillId, adSkillId}`（客户端 `thingfactory` 需要已存在 skillPart 才处理，见 §5 风险）。
- `lvl >= maxSkillLvl`（10）时不再加技能，只清 `startTime`。
- `setLearnSkillReq`：`loc` clamp 1..3；`skillId<=0` 或 `student<=0` 视为取消；否则 `d.lvl = learnedLevel(student, skillId, 10)`、`startTime=now`、`endTime=now+6`。

### 3.4 帧推送（ctx 存在时）
- 历练：`UpdatePracticeSC`（`C.cmd.CASTLE, SID.PRACTICE_RET=1011`，回全量槽 + 每槽 `events`）
- 学校：`UpdateNurserySC`（`SID.NURSERY_RUN=1007`）
- 传授：`UpdateLearnSkillSC`（`SID.LEARN_SET=1014`）+ `LearnSkillSC` + `SkillsSC`
- 角色属性：`ThingBrushPropMsgSC`（`C.cmd.THING, C.pb.Thing.eBrushPropSC`），经验/属性；资源：`pushResources`

---

## 4. 测试与验证

- 新增 `测试/logic-training.lua`（72 断言，10 段）：
  1. 8 个 handler 全部触发 `store_dirty`（stub ctx 计数）
  2. nursery 到期结算（学生 +180 经验、教师 +60 经验、名单释放、幂等、推 `UpdateNurserySC`）
  3. practice 配置期未到期不结算；到期 37→49→status=2、returnTime=50、reward {360,480,2}、events 7 行
  4. JSON 编码/解码往返（含嵌套 events）
  5. takeReq 发奖：角色经验/银币/砂岩 + 槽复位 + 重复 take 不重复发
  6. 大跳时间（500）：直接 status=3（HOME）且按 12 月计
  7. `(ctx, old, new)` 与 `ctx=nil` 安全
  8. learn：600→606 学 `2102` lvl=1 + 推 SkillsSC/LearnSkillSC + 幂等；再学 606→612 学 `2103` lvl=2
  9. `leaveReq` 无帧 + dirty
  10. `_G.CastleConfig` stub 驱动 rules()（24/48/3/9）；空 castle 表重建
- 命令与结果：
  - `powershell -File 测试/logic-run.ps1 -Filter training` → `logic-training: pass=72 fail=0`，`ALL PASS: 1 script(s)`
  - `powershell -File 测试/logic-run.ps1 -Filter castle` → `logic-castle: PASS=73 FAIL=0`
  - 全量 `powershell -File 测试/logic-run.ps1` → **ALL PASS: 14 script(s)**（battle/castle/integration-router/m1-login/mercenary/prestige/probe-brush/resource/skip/smoke-pb/social/store/trade/training）

---

## 5. 遗留风险 / 需 Lead 处理

1. **登录/角色包不带 skills**：`SkillsSC` 只有 castle 会推，`thing.lua` 建角色时不写 `skills` 字段；若角色面板首次打开前没有 `skillPart`，客户端 `thingfactory` 会直接 return 不处理 `SkillsSC`。建议 Lead 在 `thing.lua` 的 `createActor` 里初始化 `skills = {}`（或让登录包带 `SkillsSC`）。本次未改共享文件。
2. **数值非原版**：历练经验/银币/砂岩、学校成长、属性递增均为自定规则（单调、可复现），文档与代码注释已标明“自定规则，非原版精确复刻”。若后续解出 `PracticeConfig` 的完整奖励字段，可替换 `buildPracticeResult` 内常量。
3. **`setPracticeReq` 不清旧 events**：配置冲突校验在客户端；服务端只写教师/学生，保留当前 `status`。
4. **提前召回**：`returnPracticeReq` 将 `endTime` 改为 `now`，结算月数按 `endTime-startTime` 计（已过月数），不补全额。
5. **`onTimeAdvanced` 由 `world.lua` 调用**：本实现不依赖 `world.lua` 已就绪；单测直接调用。若 `world.advanceTime` 多次以同一 `newTime` 调用，因已结算槽 `status>=2`/`startTime=0`，幂等安全。
6. **时间单位**：`nowOf` 取 `store.user.worldTime`（默认 `C.OFFLINE.startWorldTime=25`），与 world 推进同一字段。
7. **timeline 状态**：本代理工具集中没有 `timeline_tasks`，已通过 `team_task_list` 确认看板为空；`tree-3c9d7049f66d5383/training` 的 done 标记请 Lead 代打。

---

## 6. Lead 集成补记（真机验收后回写）

- **`loc` 请求字段是 0 基**：客户端 `net/GameController.luac` 发 `SetOutPracticeCS` / `SetLearnSkillCS` 时
  写的是 `request.loc = loc - 1`（界面第 1 个槽 → 请求 loc=0）。`castle.lua` 的 `setPracticeReq` /
  `setLearnSkillReq` 原实现 `if loc > 0` 把 loc=0 当非法，真机表现为“选完学员页面不刷新”。
  已改为 `local loc = (tonumber(req and req.loc) or 0) + 1` 并 clamp 1..3；`logic-castle.lua`、
  `logic-training.lua`、`logic-v3-integration.lua` 的断言同步改为 0 基（`preq.loc = 1` 指第 2 槽等）。
- **出发消耗校验**：`PracticeCostWnd` 的 `确定` 走 `UIRewardHelper.checkCostEnough` → `ResourcePart:getResValue(id)`，
  `const.lua` 的 `M.OFFLINE.startResources` 原先没有 3（粮食）与 18（鱼），导致“确定”恒灰；
  已增补 `[3]=9999`、`[18]=9999`（`logic-m1-login` 断言改 6 项）。
- 真机已全流程走通：出发 → 休息 12 个月 → `practice settle ... exp=360 silver=480` → 返回途中 → 再休息 1 个月 →
  `历练完成！` → 领取奖励（`recv 3009/1010`，`practice reward ... exp=360 silver=480 sand=2`）→ 槽复位。
  详见 `文档/v3/integration.md` §3。
