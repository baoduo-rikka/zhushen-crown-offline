# v3 集成与真机验收记录（Lead）

> 范围：time-core / training / battle-rewards / recruit / task-mainline 五个模块并入 `init.lua` 后的集成修复、打包、真机闭环验收。
> 真机：MuMu 模拟器 `emulator-5554`，720x1280，包名 `com.lms.knight`；截图目录 `E:\手游解包\诸神\离线改造\打包\qa\`。

## 1. v3 APK

| 项 | 值 |
|---|---|
| 打包命令 | `python 打包\build_stage.py --clean` → `python 打包\pack_offline_apk.py` |
| 产物 | `E:\手游解包\诸神\离线改造\打包\诸神皇冠_离线版.apk` |
| 大小 | 1053665456 字节 |
| SHA256 | `319ab87766060d809067138c63f1b6f250ae5bef6a667779446477b63e15b8ec` |
| 安装 | `adb -s emulator-5554 install -r 打包\诸神皇冠_离线版.apk`（必须看到 `streamed 1053665456 bytes` 才算替换成功） |

> 坑：`adb install -r` 打印 `Success` 但没有 `streamed N bytes` 那一行时，设备上还是旧包。用
> `adb shell su -c 'ls -la /data/app/*/com.lms.knight-*/base.apk'` 核对字节数。

## 2. 本轮集成期修复（Lead 维护的共享文件）

1. **成功码 `eErrOK = 1`**：`thing.lua` 的 `createActorGroupReq` / `deleteActorGroupReq` 原先把 `errCode` 写成 0。
   客户端 `RunGameState:CreateActorGroupSC` 判 `ret.errCode ~= ErrCodeDef_pb.eErrOK` 就直接 `printMsg` 并 return，导致
   选候补教师/编辑队伍“点了没反应”。改为 `(C.pb.Err and C.pb.Err.eErrOK) or 1`。
   - 依据：`net/pb_lua/ErrCodeDef_pb.luac`（eErrOK=1）、`net/RunGameState.luac`。
2. **候补教师队列（组 17）与教师栏位互斥**：`ActorPart:getActors()` + 学校页 `onChoiceTeacher`
   用 `isInAllTeam(v)` 排除已在任意编组里的角色，而组 17（`ActorGroupID.CANDIDATE_TEACHER`）也计入。
   所以流程是「编辑队伍 → 取消候补教师 → 确定清空组 17 → 再点教师栏位 + 选人」。
3. **`loc` 是 0 基**：客户端 `GameController.luac` 发 `SetOutPracticeCS`/`SetLearnSkillCS` 时 `request.loc = loc - 1`。
   服务端 `castle.lua` 的 `setPracticeReq` / `setLearnSkillReq` 原先 `if loc > 0` 把 `loc=0`（第 1 个槽）当非法丢弃，
   真机表现为“选完学员页面不刷新”。改为 `local loc = (tonumber(req and req.loc) or 0) + 1`，clamp 1..3；
   测试 `logic-castle` / `logic-training` / `logic-v3-integration` 同步改 0 基。
4. **历练出发消耗校验**：`PracticeCostWnd.onSure` → `UIRewardHelper.checkCostEnough(costList, true)` 走
   `ResourcePart:getResValue(id)`，资源表缺行即 0。`const.lua` 的 `M.OFFLINE.startResources` 增补
   `[3]=9999`（粮食，`RESOURCE_FOOD_TYPE`）与 `[18]=9999`（鱼）；`logic-m1-login` 断言改 6 项。
5. **角色出生月与年龄**：`thing.lua` 的 `createActor` 用 `born = worldTime - tpl.age` 写
   `ACTOR_PROP_BORN_MONTH / RETIRE / DEAD / APPEARANCE_AGE`；`buildActorMsgSC` 下发 `msg.age = 0`（客户端按
   `(USER_PROP_TIME - BORN_MONTH) / 12` 算年龄）。
6. **家族**：`ensureFamily(store, 8)`（8 个 `FAMILY_NAMES`），`login.lua` 登录调用改为 8；`teamSlots = 6`。
7. **登录补发编组**：`login.flushPendingGroups` 发组 0 / 4 / 17，并打 `[GROUPB] 登录补发组 17`。

## 3. 真机验收路径（训练所闭环）

前置：杀进程 → `su -c 'rm -f /data/data/com.lms.knight/files/save/offline_save.json'` → 清 logcat → 启动。
日志确认 `[RESDBG] seed resources: 101=9999,14=9999,15=9999,18=9999,24=9999,3=9999`、`[GROUPB] 登录补发训练所编组 1/3/2`。

| 步骤 | 操作（坐标 720x1280） | 日志 / 画面证据 | 截图 |
|---|---|---|---|
| 建训练所 | 地图 城堡(515,1240) → 训练所(430,1160) → 确定(490,945) | `[CASTLEDBG] LevelUp building=8 0->1 花费 silver=0 res=yes 余 silver=50000`；toast「训练所建造成功」 | v3_u2 |
| 学校设教师 | 回列表 → 训练所(360,1170) → 学校(360,570) → 教师 +（85,597）→ 确定(510,1200) | `recv 3009/1006`；教师栏位 1：离线教官·玖 等级30 年龄31 维护费4，本月维护费 5 | v3_u5、v3_u17 |
| 历练编队 | 返回 → 历练(360,443) → 教官 +（83,485）→ 确定(360,1205) → 学员 +（90,605）→ 确定(360,1205) | 柒 等级22 / 捌 等级1；总消耗 银币50 粮食130 鱼2；出发按钮亮 | v3_u7 |
| 出发 | 出发(625,630) → 确定(465,1060) | `recv 3009/1011`；`[CASTLEDBG] practice out teacher=9 student=10 region=0 strategy=1 months=12 25->37`；画面「历练中…… C.E.602.1 剩余：12个月」 | v3_u8、v3_u9 |
| 推进时间 | 回地图 → 沙漏(80,150) → 确定(462,730)，重复 12 次 | `[RESTDBG] 休息：worldTime 25→37`；第 37 月：`[TIMEDBG] settle 1 year(s): castleLv=3 silver=+240(source=config)`、`[CASTLEDBG] practice settle teacher=9 student=10 endTime=37 now=37 -> status=2 exp=360 silver=480`；画面进入 C.E.603、资源 +木材/花岗岩/精钢、银币 50240 | v3_u16 |
| 返回途中 | 训练所 → 历练 | 画面「返回途中（需要1个月）」+ 4 条历练事件 | v3_u19 |
| 历练完成 | 再休息 1 次（37→38）→ 训练所 → 历练 | 画面「历练完成！」+ 领取奖励按钮（`[CASTLEDBG] practice home teacher=9 student=10 at 38`） | v3_u22 |
| 领取奖励 | 领取奖励(625,625) → 总结弹窗 → 领取奖励(360,1096) | 总结：经验 +360（x200% x150%）、等级1 进度 48%、战利品 银币x480 砂岩x2；`recv 3009/1010`；`[CASTLEDBG] practice reward teacher=9 student=10 exp=360 silver=480 sand=2`；组 2 清空（`GROUPSC groupId=2 ids=0`） | v3_u23、v3_u24、v3_u25 |

同一次验收里还看到主线随月份推进：`[TASKDBG] mainline advance task=105004 -> 106001 -> 106002 -> 107001`，任务栏从
「第一章[1/24]-遇难」走到「第一章[11/24]-多多益善」。

## 4. 明确未真机覆盖（建筑等级门槛）

| 功能 | 门槛 | 状态 |
|---|---|---|
| 学校「重点培养」学生栏 | 训练所 6 / 8 / 9 级 | 页面正常显示锁定提示；逻辑由 `logic-training.lua` 覆盖 |
| 传授 | 训练所 5 / 7 / 9 级 | 同上（`1014/1015` 回包与 `logic-training.lua` 第 8 段断言） |
| 历练第 2 / 3 队 | 训练所 2 / 5 级 | 同上（`1008~1011` 多槽逻辑有单测） |

真机上训练所 1 级 → 2 级要 砂岩2+木材7，5 级要 花岗岩10+102 资源18（`buildcost.lua` LOOT[33304]），
初始资源种子不含 102，故未在真机继续升级验证。

## 5. 单元测试

```
powershell -NoProfile -ExecutionPolicy Bypass -File "E:\手游解包\诸神\离线改造\测试\logic-run.ps1"
→ ALL PASS: 18 script(s)
```

18 个脚本：battle、castle、integration-router、m1-login、mercenary、prestige、probe-brush、recruit、resource、
skip、smoke-pb、social、store、task、time、trade、training、v3-integration。
