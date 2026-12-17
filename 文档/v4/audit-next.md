# v4 增量只读审计：仍卡住的玩法、空壳与下一批施工顺序

> 角色：audit-dev（只读审计，不改业务代码）。范围：2026-12-16 当时磁盘上的 `服务端/logic/*.lua` 与解密客户端 `assets/src/app`，并用 `临时/audit/sends.json` 核对实际发送点。  
> 方法：静态交叉核对路由表、发送函数、回包 handler、状态更新/持久化调用；**本轮未操作真机、未改参考树、未运行修改模拟器的命令**。  
> 旧报告 `文档/v4/audit.md` 是最初基线，其中“缺 achievement/称号、邮件空”等有些已经过时；本报告以当前代码为准。当前 `init.lua:366-369` 已注册 `marriage/social/recruit/task/growth/achievement/trade/inventory`，`login.lua:471-497` 已接成就首包，`login.lua:413-421` 已接任务登录帧，旧报告里的“未注册”不要重复派工。

## 0. 结论速览（按实际收益 / 工作量排序）

| 排名 | 问题 | 现状与后果 | 收益 | 量级 | 建议归属 |
|---:|---|---|---|---|---|
| 1 | `task.tick` 从未被心跳调度 | 主线/支线只在打开城市任务栏时最多推进一步，休息/移动/战后不会自然到期、提交、解锁 | 极高：解锁主线卡口 | 小：init 一处 + 回归 | Lead / task-dev 协作 |
| 2 | `UpdateActorGroupCS` 把特别关注增量当全量覆盖 | 关注多个角色后重登丢失旧关注；取消关注还可能留下过期持久化 | 高：婚姻候选、特别关注筛选都会受影响 | 很小：thing 单函数 | thing 维护者 |
| 3 | 成就只有框架，业务事件全未接入 | `recordEvent` 生产调用为 0，多数目标永远 0，达标后也不会自动结算 | 中高：20 个真实目标可逐项点亮 | 小到中：按可发生事件埋点 | battle/trade/growth/task 各自或 achievement 负责人 |
| 4 | 城市竞技场 `EnterArenaCS/JoinArenaCS` 完全没路由 | 点城市竞技场建筑后不发窗口，完全不可玩 | 高：独立可重复玩法 | 中：读配置开窗 + 离线对战/奖励 | 新 `logic/arena.lua` |
| 5 | 城堡炼金 `CastleAlchemyCS` 无路由 | 炼金界面本身可打开、选配方可操作，提交后无结果、无发奖 | 中高：装备打造相关可见闭环 | 中：配置/成功率/消耗产物需细核 | 新 `logic/alchemy.lua` |
| 6 | 城堡工坊 `OpenFormulationBuildingCS` 无路由 | 点工坊无回包；即使只回 OK 打开，后续配方操作仍全是空 | 中高但需整模块 | 中到大：依赖 Formulation/WorkSkill 数据 | 新 `logic/workshop.lua` 或明确暂禁建 |
| 7 | 庄园 `ManorMsg` 七条均无路由、无状态模型 | 城堡可扣资源建出来，点进去无响应；是典型“资源黑洞” | 中：可见但重 | 大：需完整 ManorPart 状态机 | 暂缓；先阻止建了打不开 |
| 8 | 神殿/先祖 `CastleBuildGodCS` 等无路由、无神祇持久化 | 神像/拜祭/先祖界面存在配置，操作无结果 | 中低 | 大：多个 Db part | 暂缓；归入城堡后期设施 |

备选/专项见文末：高阶转职 `ActorSetGrowthPerkCS`、理发师、退休/治疗、威望兑换。商店、装备强化、家族、婚配已有新实现，不在本报告重复列缺。

---

## 1. 【P0，最高优先】任务自动结算调度缺失

### 1.1 已证链路

- 战斗结束时 `服务端/logic/battle.lua:603` 的 `M.tick(ctx)` 结算，并在 `battle.lua:768-770` 只把 `sess.triggerId` 写到 `store.lastBattleTrigger`，随后清临时战斗态。
- `服务端/logic/init.lua:479-516` 的真实心跳入口 `isHeart = (cmdID==GAME and subID==2001)` 内，只调用 `battle.tick(ctx)`、再调用 `marriage.onHeartbeat`；**没有 `task.tick`**。
- `grep '\btask\.tick\b|\bM\.tick\b' 服务端/logic`：`task.tick` 唯一生产调用是 `task.lua:866-870` 的 `M.listAvailableTaskReq`，即客户端请求可接任务列表时才 `pcall(M.tick, ctx)` 一次。唯一其它 `M.tick` 是 battle 自己的。
- `world.advanceTime(store, months, ctx)`（`world.lua:403-455`）负责推进时间、资源年度结算、`castle.onTimeAdvanced`、`marriage.onTimeAdvanced` 并标脏，**不含任务**；`world.lua:613` 注释写着“任务进度由下一拍心跳 task.tick 自然推进”，与实际 `init.lua` 不一致，属错误假设/漏接线，不是设计成必须手动。
- `task.tick` 本身（`task.lua:795-859`）明确设计为心跳自动推进：
  1. 吸收 `store.lastBattleTrigger` → `t.lastTrigger`；
  2. 主线若 `t.trunkId ~= cur` 自动接管当前主线、`respondSync`；`readyReason` 为真时 `completeMainlineTask`（`task.lua:686-751`），一次最多推进一行，完成后 `applyUnlocks`；
  3. 支线 `branchId>0` 到期/到点/触发就 `completeTask`（`task.lua:610-658`），发奖并返回 `SubmitTaskSC`/`SyncTaskDetailSC` 等通知，`auto=true`；
  4. 仅在 `ctx and ctx.respond` 时构造 `ctxObj` 传给完成函数；所以**无 `respond` 的裸 ctx 会导致奖励或 UI 通知帧无法发出**。

### 1.2 玩家可见后果

- 新主线不会自动进入/推进；必须打开任务栏一次才动一行，关闭再开才可能下一步。支线到月、原地完成或战后触发同样不自动提交。
- `world.advanceTime` 的休息/移动跨月只结算训练、年度经济、婚配孕期等，不会推进任务；若刚完成战斗，需要额外进任务栏才结算。
- 依赖 `isEndTask2/主线段 415004/699999` 的后续建筑、入口或成就分支在未完成主线时不会正常解锁。测试/验收不能只调用 `task.listAvailableTaskReq` 证明自动任务可用，那绕过了真实缺口。

### 1.3 最小正确修复（不改 task 状态机，只接线）

`init.lua` 的 `if isHeart then` 块内，在 `battle.tick(ctx)` 之后（可与 marriage 同批、在最终 `return frames` 之前）加入与 marriage 同型的收集式 proxy：

```lua
local okTk, task = pcall(require, "logic.task")
if okTk and type(task) == "table" and type(task.tick) == "function" then
    local proxy = {
        role = "game", store = ctx.store, store_dirty = ctx.store_dirty,
        respond = function(cmd, sub, msg)
            if msg ~= nil then
                frames[#frames + 1] = { cmdID = cmd, subID = sub, data = pbwrap.encode(msg) }
            end
        end,
    }
    local okK, changed = pcall(task.tick, proxy)
    if not okK then print("[TASKDBG] heartbeat tick 失败: " .. tostring(changed)) end
end
```

- 上述片段是施工说明，本审计未改 `init.lua`。关键是传带 `respond` 的代理，且 `task.tick` 自身返回数字 `changed`，不要按数组遍历；`task.tick` 已自行 `store_dirty`。它可能一次发多帧，全部追加到本次心跳返回数组。
- 推荐首版只接心跳：每拍一次，幂等；`battle.tick` 先落 `lastBattleTrigger`，同一拍 task 能吸收。若想休息/移动后即时刷新而不等下一拍，可在 `world.advanceTime` 之后由调用层增加同一 helper，但不要在没有 `respond` 的地方直接调用后丢弃帧。

### 1.4 测试建议

- 纯逻辑：真实 `task` 模块 + 心跳代理调用，构造到期支线、刚胜战斗 `lastBattleTrigger`、主线连续两步；断言第一次 tick 有 `SubmitTaskSC`/`SyncTaskDetailSC` 且奖励只进一次、`store_dirty` 恰好有调用；第二次 tick 不重复发奖。
- wire：真实 `handleFrame("game",3000,2001,"")` 返回 frames 中存在 cmd3005 的任务通知（tick 可能不需客户端 raw），并检查存档 roundtrip；对比未接线时 frames 无任务 SC。若主线每 tick 只推一步，测试不要误要求一次清完整个主线。

---

## 2. 【小改动高收益】特别关注编队 `groupId=15` 增量被覆盖

入口：`ThingMsg` 3001 / `eCreateActorGroupCSC=1020`。客户端 `GameController.dec:338-347 UpdateActorGroupCS` 把 `(name, groupId, actorIds)` 映成 `CreateActorGroupCS`（schema：`name=1 string, groupId=2 int32, actorIds=3 repeated int32`），SC 对应 `errCode=1,name=2,groupId=3,actorIds=4`。

- `Config`/`thing.lua:353-359 setActorGroup` 直接 `groups[groupId] = {name=name or "", actors=ids}`；`thing.lua:373-388 createActorGroupReq` 原样接受 `req.actorIds`，回显同 list，最后 router 自动落盘。
- 客户端 `thing/part/actorPart.dec:198-259 addGroup`：`groupId=0` 是主战组；`groupId=4` 先祖组；**`groupId=15` 是特别关注**。对 15：
  - 回包 `#actorIDs>1` → `setFollowActors(actorIDs)` 当全量；
  - `#==1` → 取绝对值，正数 `addFollowActor`，负数 `removeFollowActor`，只做增量，不清旧列表。
- 客户端 `actorPart.dec:719-779`：每次关注/取消只发单元素 `UpdateActorGroupCS("", 15, {+uid})` / `{-uid}`。服务器恰好把它当全量覆盖，于是：
  - 关注 A 再关注 B：当前会话客户端本地有 A、B，服务器 `groups[15].actors={B}`；重登 `login.flushPendingGroups` 只恢复 B，A 静默丢失。
  - 取消 A 后服务器存 `{-A}`；`login.lua:265-278` 回放时只把正 uid 送入 `any`，整个组被跳过，是否恢复全看之前保存内容，最终集合不可靠。

### 最小修复（仅 `thing.lua` 请求入口 + 回归）

`gid==15` 特判：把已有 `groups[15].actors`（或历史负值取 abs）归一成「正 uid 集合」；对本次单元素操作应用：`v>0` 加入 `v`，`v<0` 删除 `-v`；持久化排序完整正集合。回包**保留客户端原增量列表**（至少单元素情形）以便当前 UI 立即加/减；重登 `buildActorGroupSCFromStore` 回完整正整数列表，客户端按 >1 全量恢复。客户端只有 `#==1` 增量，故发两个以上时须视协议为全量，不参与增量运算。

顺带修普通组名称：`EditActorGroupWnd.dec:524-527` 保存已有组常传 `name=""`，现服务直接覆盖为空并在 `addGroup` 清本地名字。`gid~=15` 时若 `req.name==""` 且已有组，保留旧 `name`；首次建组仍允许空名。不要改 `actorIds` 全量组（0/4/自定义组）的语义。拒绝/忽略 `groupId=-1` 落盘（客户端新建流程若有临时值，服务器不应产生 -1 脏组）；当前静态发送表未发现直接发 -1 的界面调用，可列防御性加固。

测试：真实 `thing.createActorGroupReq` 连发 +A、+B、-A，每次 encode/decode 后断言持久化正集合分别为 `{A}`、`{A,B}`、`{B}`，`flushPendingGroups` 帧含正确完整集合；客户端分支模拟确认负单元素只删对应项。

---

## 3. 成就系统：真实 UI/存档已闭环，业务埋点与自动达标是剩余空档

当前 `achievement.lua` 已具备真实目标定义、PartSC、Start/Take、持久化、奖励与称号购买/装备，文档 `v4/achievement.md` 有全量协议核对。本轮仅报残余：

- 生产 grep `recordEvent`：除 `achievement.lua:224` 定义、注释与 init 注册外**无调用**。
- `measure`（`achievement.lua:210-219`）只对 `maxActorLevel/buildings9/titleAtLeast3/titleAtLeast4/titlePurchases/prestigeMax/building:<id>` 读真实 store；其它所有目标都读 `store.achievement.counters["t<目标ID>"]`，初值 0。
- `refresh`（`:272-293`）只是用当前 counters/派生值重算当前活跃目标，达标时把目标 `status 1→2` 并加入 finishedGoals；不会自动发奖（正确，必须 Take），但若 counter 从未增长，就永远不 FINISHED。`onEnter` 只重算+推送+必要时标脏，不产生事件。
- 因此静态列表可见 20 个真实目标，不等于 60 个明细中的大多数可完成；主要卡在“已完成真实动作没有写入 counters”。已实现战斗/任务/商店/成长/婚配等应该产生进度，不应等未实现的诸神/神器系统才能让全部进度有反应。

### 建议施工

在**实际状态迁移成功后**调用 `achievement.recordEvent(store, "tNNNNN", delta, ctx)`，使用 `achievement.lua:246-258 RECORD_EVENTS` 真实目标：

| 已具备的真实动作 | 可考虑的埋点位置 | 对应目标示例/限制 |
|---|---|---|
| 战斗胜/失败并结束任务 | `battle.tick` 的奖励落盘成功后；或 `task.completeTask` 按任务盾数 | `t10011` 完成4盾及以上、`t10021` 5盾及以上；高盾阈值需真实任务星级，不要把普通离线战斗一律记高盾 |
| 主线/支线提交完成 | `task.completeTask`/`completeMainlineTask` 成功路径，按真实配置归类 | 商会任务 `t30013` 等仅当该任务确属该类；成就事件必须在发奖成功且只触发一次 |
| 打造/强化/洗练装备成功 | `trade` 打造、`inventory` 强化等已有成功分支 | `t20021` 打造装备次数等；仅统计真实完成，关闭/失败/取消不计 |
| 转职成功 | `growth.changeJobReq` 成功处 | 高级职业队员数 `t10013` 需明确高级职业集合，否则只记职业相关真实目标 |
| 建筑升级完成 / 训练时间结算 | `castle.levelUpReq` 扣费成功与 `castle.onTimeAdvanced` 实际发放 | 建筑/训练相关能直接派生时就更新 `measure`，不要重复计数 |
| 婚配/生育/成年 | `marriage` 对应成功事件 | `t40012` 帮助团员结婚、`t40022` 城堡主厅联姻等，注意原版限定条件 |

注意：`recordEvent` 只接受已定义真实数字目标 ID 与正增量；声望“达到某等级的数量”、具体高等级装备件数等派生值建议扩展 `measure` 直接读真实 store，或做幂等里程碑一次性记入，避免每次心跳无限加。未实现的诸神试炼、神器件数、传家宝、炼金等目标保持 0 并透明标注，不能硬凑完成。接线后验证 `recordEvent` 后 `refresh` 状态变化、`Take` 只发一次且编码正常；是否需要在达标瞬间额外推 `AchievementUpdateSC` 由实现者用客户端 handler 再确认。

---

## 4. 城市竞技场：两个入口均未注册，当前完全不可玩

### 4.1 入口与真实协议

- 城市建筑点击 `events/CityHandler.dec:136-138 onArena(cityID)` → `GameController:EnterArenaCS(cityID)`（`GameController.dec:978-982`）→ `MapMsg_pb.EnterArenaCS{cityID=1 int32}`，实际 wire：**cmd=3003，sub=1004 (`eEnterArenaCSC`)**。
- 打开成功与否看 `RunGameState.dec:1664-1669 EnterArenaSC(ret)`：仅当 `ret.open==1 and ret.over==0`，派发 `LEAVE_MAP_CITY`，然后 `WindowManager:setWndVisible(ArenaWnd,true):init(ret)`。
- schema：`EnterArenaSC{cityID=1,open=2,battle=3,prestige=4,over=5,level=6,lastPrestige=7}` 均 int32；服务端 `logic/*.lua` grep `EnterArena` **零命中**，所以当前无回包、无窗口。
- `ArenaWnd.dec:62-94 init(ret)`：用 `ret.cityID` 查 `CityConfig:get`，再按 `CityConfig.city.arena` 的 `startMonth/endMonth` 与 `GameApp.user_:getProp(USER_PROP_TIME)` 选当前 `arenaID`，从 `ArenaConfig:get(arenaID).levels` 遍历生成等级选项；所以回包的 `cityID` 必须是真实城市，且世界月存在对应赛季/等级配置，否则窗口空。`:101-121` 读取每级 `levels[level].silver/name/rank/levelStr/rewardPrestigeStr/rewardSilverStr`；`:141-144` 显示花费并以银币比较置灰。
- 参战：`ArenaWnd.dec:152-183 onSure` 先判 `DataPart:getValue(DataPropID.DATA_DAILY_LEFT_MONTH_U_D)` > 0；`prestiges` 为空走 `ArenaFestivalWnd` 回调后调用，否则选声望后调用 `JoinArenaCS(cityID, prestigeID, level)`。`GameController.dec:984-990` schema：`JoinArenaCS{cityID=1,prestige=2,level=3}` int32，实际 wire：**cmd=3003，sub=1005 (`eJoinArenaCSC`)**。
- `JoinArenaSC{cityID=1,errCode=2}` 在 `RunGameState.dec:1744-1749` **只在失败时打印并清等待；成功分支没有后续动作**。这说明成功参战后的战斗启动/结算必然另有帧或后续协议，施工前必须继续追 Arena 相关推送与战斗入口，不能仅凭 `JoinArenaSC errOK` 就声称可玩。

### 4.2 推荐分阶段实现（新 `logic/arena.lua`，`ROUTES` 注册，再在 `init.lua:366` 模块表加入）

1. **只读真实开窗**：处理 `3003/1004`，校验 `cityID` 真实存在且当前月有 `CityConfig.city.arena` 活动；按真实等级配置/Arena 数据构造 `EnterArenaSC{cityID=有效ID, open=1, over=0, level=已解锁或可挑战等级, battle=今日已战次数, prestige=积分/段位, lastPrestige=上期/历史, ...}`。字段 `open/over/prestige/lastPrestige` 的精确定义需以 ArenaPart 和实际 UI 为准；至少保证 `open=1,over=0,cityID` 有效后真实 `ArenaWnd` 能出真实等级列表。
2. **参战预检 + 离线闭环**：处理 `1005`，校验城市赛季、`level` 范围、玩家阵容/角色、每日体力 `DataProp31`、`levels[level].silver`；扣银币要同步顶栏属性与资源（参考 trade/castle 已有双写）、扣每日次数并推对应 Data/资源/道具刷新帧。然后复用离线 `battle.enter` 或轻量确定性对战脚本，产生胜负、积分/奖励及持久化；同步 `achievement.recordEvent` 成就钩子（如 `t10031` 贵族竞技场胜场）。
3. **不可只空回 OK**：若未查明客户端成功后的战斗帧，不应把未扣次数/无奖励的半成品伪装可玩；可先交开窗+按钮置灰的只读预览，但文档/验收须明确第二阶段未完成。

必要风险：客户端 `ArenaFestivalWnd`、ArenaPart、赛季奖励及每日次数刷新帧都可能依赖 Dynamic UI 配置；真实数据字段 `battle/open/over/prestige` 与 `JoinArenaSC` 成功后的消息路径尚未完整审计，本报告不臆造其含义。

### 4.3 验收

- 进入有赛季的真实城市，日志见 `recv[game] cmd=3003 sub=1004` 后有 `EnterArenaSC`，窗口展示 ArenaConfig 等级列表；无配置城市不返回 `open=1` 假窗。
- 用 wire 测试 `EnterArenaSC` 编码/解码，字段 shape；`JoinArenaSC` 合法/非法/余额不足/体力0/重复冷却；奖励只发一次，余额和次数持久化；真机点击开窗并确认不崩溃为第一阶段门槛。

---

## 5. 城堡炼金：界面本地可开，提交完全没有服务端

- `CastleWnd.dec:588-590 onAlchemy()` 直接本地 `WindowManager:setWndVisible(AlchemyWnd,true,true):initData()`，不先请求服务器；`AlchemyWnd.dec:43-58` 自己读 `CastlePart:getBuildingLv(ALCHEMY)` 与客户端 `CastleConfig.buildings.alchemy.levels[level+1].des`，所以低/高等级都能看到界面。`AlchemyWnd.dec:99-100` `onAlchemyRoom` 开 `AlchemyRoomWnd`；最终 `windows/castle/alchemy/AlchemyCostWnd.dec:225-233` 检查材料足够，点击确定发 `GameApp.controller_:CastleAlchemyCS(recipeId,itemNum,batchNum)` 并立即关窗。
- 真实 wire：`ThingMsg`? 不，是 **CastleMsg cmd=3009, sub=1062 `eCastleAlchemyCS`**；`GameController.dec:1903-1910` schema `CastleAlchemyCS{id=1,num=2,times=3}` int32。`logic/*.lua` grep `CastleAlchemy` 零命中（现 init 中那个 `[CASTLEDBG]` 实现只处理训练/升级，不是炼金）。
- 回包 schema `CastleAlchemySC{result=1 repeated <整数结果码/枚举>, id=2, num=3}`；`RunGameState.dec:3482-3492` 第一件事清除 UI_WAITING，`#ret.result>1` 开 `AlchemyResultsWnd`，`#==1 && result[1]>=0` 开 `AlchemyResultWnd{result=result[1],id=ret.id,num=ret.num}`；空/负结果无展示。故当前发送后只关窗，材料本来不会被真正扣（客户端按钮仅本地预览），**没有产出也没有服务端扣料**。
- 推荐新增 `logic/alchemy.lua`（独立模块，路由注册后加入 init modules），先读客户端 `cfg/data` 下炼金配方/成本/成功率/批量规则与 `AlchemyResultWnd` 对 result 的语义（成功/失败/大成功等）。最小闭环：校验建筑等级解锁、配方 id、单次投入数量 `num`、批次数 `times`、库存/资源、角色/炼金术师门槛 → **真实扣材料**（装备/特殊材料走 inventory/trade 已有库存 API，银币/资源同步余额帧）→ 按配置概率与批次产出 → 发真实物品/资源并推对应 SC → 返回每批结果组成的 `result`、`id`、`num`，持久化并记录成就（`t30052`炼金成功次数、`t30053`炼金术师人数只在真实时计）。随机需可注入种子供测试，非法请求不得扣料；不能固定空 result 或假成功。
- 工作量中：公式/概率/产物配置及装备生成需核对，若配置不足只做有依据的配方，不冒充原版全量。

---

## 6. 城堡工坊（Formulation）与庄园：两条更重的死路

### 6.1 工坊 `OpenFormulationBuildingCS`

- `CastleWnd.dec:592-594 onWorkshop()` → `controller_:OpenFormulationBuildingCS()`；wire **ManorMsg cmd=3015, sub=1012**（`GameController.dec:1888` 发送），schema `OpenFormulationBuildingCS{userId=1}` / `OpenFormulationBuildingSC{errCode=1}`。`RunGameState.dec:3767-3773`：先清等待，`errCode==OK` 后只 `setWndVisible(WorkshopWnd,true,true)`。
- 服务端 `logic` 无任何 `OpenFormulationBuilding` / `SetFormulation` 路由，也没 `workshop.lua`；所以当前点击无回包。注意：**只回一个 OK 就能开窗，但这只是撤遮罩，不代表工坊可玩**；`WorkshopWnd` 后续操作还会发同一模块 `ManorMsg 3007 SpecialProductChange / 1014 SetFormulation` 等，且可能依赖装备打造/附魔 `WorkSkillMsg`。建议派工时先审计 `WorkshopWnd` 全链路和配置，再决定做真实生产/配方还是暂给明确未开放提示；不要把它列为“一行可完成”。

### 6.2 庄园 `ManorMsg(3015)` 整组无实现

当前 `logic` grep `ManorOpen/ManorBuildUpgrade/ManorBuildTP/ManorSetReducePower` 均为零；`sends.json` 列出客户端 7 条：1000 Open、1002 BuildUpgrade、1007 SpecialProductChange、1009 BuildTP、1011 SetReducePower、1012 OpenFormulationBuilding、1014 SetFormulation，全部没有服务端 handler。

- `CastleWnd:355-384 onBuilding` 的规则：若建筑配置有 `levels` 且当前 `buildLevel==0`，先开通用 `BuildingUpgradeCostWnd` 收资源建造；建造完成（CastlePart 更新）后再点时 `BUILDING_TYPE_MANOR` 走 `:378-379 → :584-586 controller_:ManorOpenCS()`。`GameController.dec:1844-1850` 向 **ManorMsg(3015) eManorOpenCS=1000** 发 `{userId}`（客户端取当前用用户）；无 SC。玩家真能花真实资源把庄园从 0 建起来，所以这是高损失死路。
- schema `ManorOpenSC{errCode=1,eventInfo=2 repeated DbEntity_pb.MANOREVENTINFO,battleMapId=3,reduce=4,battlePowerAdd=5,isReducePower=6,isBattleDifficult=7}`；`RunGameState.dec:3719-3729`：`errCode!=OK` 打印返回；成功若客户端有 `ComponentID.ManorPart` 则 `manorPart:init(ret)`。`ManorWnd.dec:381` 的返回走 CastleLeave；`:398 ManorBuildTPCS`、`:413 ManorSetReducePowerCSC(reduceLevel)` 等进一步调用服务器；`RunGameState.dec:3731-3765` 对 Upgrade/SyncBuilding/BuildTP/Reduce、`:3719-3729` Open、`:3767-3774` Formulation 有对应 handler。
- 当前不仅路由缺，服务端也**没有持久化的 ManorPart 初始包/建筑数据模型**（login/parts 未见庄园构造器），要可玩需一并实现 Open 响应、庄园建筑升级消耗与持久化、产出/防守/繁荣度、战斗地图等。建议：短期若不在下一批范围，做“庄园建筑门槛/花费提示或禁止其从0建”的防黑洞兜底需经 Lead 决定（本审计未改）；长期单独立项 `logic/manor.lua`，先核 `MANOREVENTINFO` 和 `ManorPart` 字段再编码，不接受空 OK。

---

## 7. 城堡神殿/先祖：可开本地窗但关键请求均缺

- `CastleWnd:374-375 onTemple()` → `:548? onTemple` 本地打开 `TempleWnd`；该窗大量读客户端 `CastleConfig/GodConfig` 及客户端 Part。实际交互继续：
  - 建神像 `TempleGodWnd.dec:387-405` → `CastleBuildGodCS(godId,index?)` → `GameController.dec:567-574` → **CastleMsg 3009 / `eCastleBuildGodCSC=1021`**，字段 `CastleBuildGodCS{godId=1,photoIndex=2,desc=3}`，回包 `CastleBuildGodSC{errCode=1,godId=2,photoIndex=3,desc=4}`。
  - `TempleWnd` 打开先祖/神像管理还发 `CastleOpenAncientCS` **3009/1023**（实际枚举拼写 `eCastleOpenAcientCSC`），schema/结果对应 `RunGameState.dec:1282-1393` 的 `CastleBuildGodSC/CastleDeleteGodSC/CastleGodBreakSC/CastleOpenAncientSC/CastleAddAncientSC/CastleRemoveAncientSC/CastleAncientBindChildSC/CastleBuyAncientSoltSC/CastleSetGodPhotoSC` 多个 handler。
- `sends.json` Castle 27 条包含 `eCastleBuildGodCSC 1021/eCastleDeleteGodCS 1029?/eCastleSetGodPhotoCSC 1028/eCastleOpenAcientCSC 1023/eCastleAddAncientCSC 1024/eCastleRemoveAncientCSC 1025/eCastleAncientBindChildCSC 1026` 等；`logic/*.lua` 对 `CastleBuildGod/CastleOpenAncient/CastleOpenAcient` 零命中，也无 `god.lua/worship.lua`。
- 这不是缺一条路由：建神像要扣材料、存神像列表、同步 `WishPart/GodBloodPart` 相关状态、解锁/升级先祖槽位。需单独派单新 `logic/temple.lua`（或拆 `ancestor.lua`），从客户端 `TempleWnd/TempleGodWnd` 与 schema 审计开始。中低成本只做“选神→实际建设成功→列表出现”，中高成本才做拜祭加成/产物；不能只回空 GodSC。

---

## 8. 其他已确认缺口（备选，不建议排在 Top 5 前）

- **高阶成长 / 资质天赋**：`growth.lua` 已实现普通职业链及技能，但 `growth.lua:36,75` 自注缺精英配置；客户端 `ThingMsg 3001 / eActorSetGrowthPerkCS=1177（GameController.dec:2351-2357）`、`eActorSetEliteTransCS=1179` 无生产路由，完整精英职阶/额外槽/成长天赋组未实现。可在 UI 点到未支持职业或天赋项，通常错误/无效果。收益偏后期，工作量大，先留缺口透明。
- **理发师外观**：`CityHandler.dec:152-154` 本地开选人窗，之后发 `BarberMsg(7001)` 的 `eBarberUnlockDescentCSC=1001`/`eBarberSetDescentCSC=1002`（`sends.json` 仅 2 条），服务端无 `barber.lua`。纯外观、低优先；若做了需要先持久化 owned/current descent 并回 `BarberPartSC/SetBarberDescentSC/UnlocBarberDescentSC`（客户端 handler RunGameState 3262-3290）。
- **退休/治疗/威望兑换**：Thing 的 `eCureActorCSC=1102`、`eActorApplyForRetireCS=1173`、`eRetireAllActorsOutOfTeamCS=1175`、`ePrestigeRedeemCS=1213` 等无生产路由。`ApplyForRetireWnd:77` 只发全队外退休；治疗入口 `InjuredDetailsWnd:161 CureActorCS(actorID,type)`；威望商店走 `PrestigeShopWnd:671`。这些不是首要可玩入口，若战斗产生受伤/退休需求再处理；先核对应 SC 与奖励，不要裸回 OK。
- **数据/活动类请求（仅登记，不建议做）**：`WorkSkillMsg` 15 条装备强化/附魔仍无 `workskill.lua`（已有装备闭环若不含这些应文档注边界，不要重复开项）；`Commission/GamePass/GodTower/Region/Beauty/Camps/Artifact/Charge/Activity` 等属活动/付费/联盟后期系统，工作巨大且离线次要，本轮不排。

---

## 9. 下一批施工建议（可直接派单）

1. **Lead/接线人（最小改动、先做）**：`init.lua` 心跳接 `task.tick`（本报告 §1），或指派 task-dev 提供 helper 由 Lead 集成；真实 heartbeat wire 测试。
2. **thing 维护者（很小，可并行）**：`createActorGroupReq` 特判 gid15 增量化 + 普通组保留名称（§2），`logic-thing` 回归后再跑全量。
3. **achievement 负责人 + 各已实现模块**：先埋可真实发生的动作（任务/打造/强化/转职/婚配），运行 `logic-achievement` 加事件回归；暂不伪造未实现玩法（§3）。
4. **arena-dev 新模块 `logic/arena.lua`**：按 `3003/1004→EnterArenaSC` 先交真实开窗，再在明确后续战斗入口后完成 `1005→JoinArenaSC` 扣费/胜负闭环（§4）。必须 wire 级测试 + 真机点击确认无崩溃。
5. **elixir/alchemy-dev**：在核对配方、成本、成功率和结果码后新 `logic/alchemy.lua`；先做实际扣料、按成功概率产出真实物品、回 `CastleAlchemySC` 列表；不能空 result（§5）。
6. **暂缓/先防黑洞**：工坊先审计完整链路；庄园/神殿工作量过大，若玩家能通过城堡升级花真材料建出，建议由 Lead 决定短期服务端/配置侧明确阻断或提示，而不是继续留无回包黑洞（§6、§7）。

## 10. 真机验收最小清单（后续实现者用，不修改真机状态）

- **任务**：新/旧档进入后不点任务栏，等待 ≥2 拍心跳并跨一次可接主线；`adb logcat` 过滤服务运行日志 `[TASKDBG]`/任务帧发送记录，核对任务栏节点推进；再做一次战斗后回城不点任务栏，确认支线/主线自动领取，奖励只增加一次。若只能点任务栏才动，即未验收。
- **编队**：角色页连续特别关注 A、B，杀进程重进不点关注，确认 A/B 仍在特别关注筛选；取消 A 后重进仍保持正确集合；自定义队重命名/清人后重进组名不清空。
- **成就**：首次进游戏打开成就窗见真实目标与当前值；完成一个可发生事件后计数增长并 FINISHED，点赞离线后重进仍完成；重复点领奖只发一次，顶栏余额与资源条同步（注意 encode 前后真实 store）。
- **竞技场**：城中点竞技场应看到真实关卡和银币/奖励；点击挑战应有明确预检（体力不足、银币不足、无可战队伍、冷却/次数用尽）及成功后的战斗/结算可见反馈；重启后次数/积分/奖励不重置。若只开窗但点击无结果，验收只能标“阶段1只读”。
- **炼金**：选择真实配方提交后材料应减少、产物/结果公告出现，失败按配置消耗且不产出，伪造/未解锁配方不得扣料；重启库存一致。
- **庄园/工坊/神殿**：当前基线预期无回包或无后续效果，仅作为“仍未实现”的负向验收；完成后按真实 SC shape 与首屏数据重新列点击路径，不能以“窗口打开了”当完成。

