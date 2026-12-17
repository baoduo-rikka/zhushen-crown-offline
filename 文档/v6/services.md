# v6 · 角色服务类协议（理发师 / 治疗 / 退休）实现说明

> 负责：services-dev。代码：`服务端/logic/services.lua`；测试：`测试/logic-services.lua`（242 断言）。
> 只读依据：`E:\手游解包\诸神\诸神皇冠_反汇编\decrypted\assets\src\app`（下称 `app/`）与
> `测试/logic-pb-schema.json`、`打包/stage/src/app/cfg/data/*.luac`（zip 明文配置）。
> 未改动任何共享文件（init/login/const/thing/part/... 均未写）。

## 0. 总表

| # | 协议（cmd/sub） | 状态 | 一句话 |
|---|---|---|---|
| 1 | BarberMsg `eBarberPartSC`(7001/1000，推送) | ✅ 实现（**待 Lead 接登录补发**） | 登录进游戏后补发 `store.barber.unlocked` |
| 2 | BarberMsg `eBarberUnlockDescentCSC`(7001/1001) | ✅ 已实现 | 解锁收费外观：按 `unLockCost`（30053）扣 25 水晶 + 写 owned + 回 `UnlocBarberDescentSC` |
| 3 | BarberMsg `eBarberSetDescentCSC`(7001/1002) | ✅ 已实现 | 校验配置/解锁/声望/银币 → 扣银币 → 改 `actor.descent` → `GetDescentSC` → `SetBarberDescentSC` |
| 4 | ThingMsg `eCureActorCSC`(3001/1102) | ✅ 协议实现；⚠️ 离线正常流程无伤可治 | 真实伤情=StatusPart 状态；无匹配永久伤→诚实回错不扣药；有伤时扣 9001/9002 + 移除状态 |
| 5 | ThingMsg `eActorApplyForRetireCS`(3001/1173→1174) | ✅ 协议实现；⚠️ 离线默认无年龄特性来源 | 校验在队+年龄特性(50/65/80/95)+银币够退休金 → 扣银币 + CAREER_STATUS=7 + 刷属性 + 摘编组 |
| 6 | ThingMsg `eRetireAllActorsOutOfTeamCS`(3001/1175→1176) | ✅ 协议实现；⚠️ 同上 | 退休 career=4 且带年龄特性且未被特别关注的角色，转 7 + 刷属性 + 摘组 |
| 7 | `ePrestigeRedeemCS`(1213)/`ePrestigeDonateCS`(1211) 等 | ❌ 暂缓（仅评估） | 见 §6 |

测试：`测试/logic-services.lua` PASS 242 项断言；全量 `logic-run.ps1` → **ALL PASS: 35 script(s)**。

---

## 1. 理发师（BarberMsg，cmd=7001 `GlobalMsgDef_pb.eBarberMsg`）

### 1.1 客户端依据

| 事实 | 位置 |
|---|---|
| 请求发送：`SetBarberDescentCS(actorDBId, desents[])` 填字段 `actorDBId` / `desent[]` | `app/net/GameController.dec:1555-1566` |
| 请求发送：`UnlockBarberDescentCS(desent)` 填字段 `desent` | `app/net/GameController.dec:1568-1575` |
| 回包注册表（BarberMsg 表，**回包与请求同 subID**）：`eBarberPartSC→BarberPartSC`、`eBarberSetDescentCSC→SetBarberDescentSC`、`eBarberUnlockDescentCSC→UnlocBarberDescentSC` | `app/net/RunGameState.dec:437-441` |
| `SetBarberDescentSC`：先清 UI_WAITING；`errCode~=eErrOK` 只 printMsg；成功调 `BarberWnd:SetBarberDescentSC()` | `app/net/RunGameState.dec:3269-3276` |
| `BarberWnd:SetBarberDescentSC()` → `self:init(actorid, barberid)` 重新读 `actor:getCom(DESCENT):getPartIDs()` 与 `descentParts_` | `app/windows/city/BarberWnd.dec:392-394`、`:80-116` |
| `UnlocBarberDescentSC`：失败 printMsg；成功 `BarberPart:update(ret)`（把 `ret.desent` insert 进解锁表）+ `BarberWnd:UnlocBarberDescentSC()` 刷新按钮 | `app/net/RunGameState.dec:3278-3289`、`app/thing/part/barberPart.dec:16-20`、`app/windows/city/BarberWnd.dec:396-411` |
| `BarberPartSC`：`BarberPart:init(ret)` 遍历 `data.barber.descents` 重建解锁表；`BarberPart` 只在 `createUser` 时创建 | `app/net/RunGameState.dec:3262-3267`、`app/thing/part/barberPart.dec:10-15`、`app/thing/thingfactory.dec:90` |
| 入口：城中理发师 → `CityHandler:onBarber` 开 `BarberSelectActorWnd`；选人窗发的是角色 `ACTOR_PROP_ACTORID` 作为 actorDBId | `app/events/CityHandler.dec:152-154`、`app/windows/city/BarberSelectActorWnd.dec:96-106` |
| 切换部位发送：收集 `changePart_`（只含与当前不同的部位）的 `descentID`，并显示 `silver` 合计 | `app/windows/city/BarberWnd.dec:267-281`、`:368-387` |
| 解锁按钮/花费：`cfg.unLockCost` 存在且未 `BarberPart:isUnlock(cfg.descentID)`；花费取 `LootConfig:get(cfg.unLockCost).rewards` | `app/windows/city/BarberWnd.dec:283-287`、`:303-309`、`:347-367` |
| 声望门槛：`PrestigePart:getLevel(cfg.needPrestigeType) >= cfg.needPrestigeLv`，不足按钮置灰 | `app/windows/city/BarberWnd.dec:262-278` |
| 配置结构：`BarberConfig = { barbers[155] = { id, part = { hair/beard/tattoo = { {descentID,name,needPrestigeType,needPrestigeLv,silver[,unLockCost]} } } } }`；`getPartName(part)` | `app/cfg/allconfigs.dec:4115-4136` + `cfg/data/barber.dec`（zip 内 `barber.lua`：只有 id=155，共 68 个可用条目，11 个 needPrestige=(0,0)，16 个 `unLockCost=30053`） |
| 解锁消耗：`LootConfig` 30053：`lt1_type=3(CRYSTAL)`、`lt1_param1=25`；`LootConfig:parseRow` 把 `lt*` 转 `rewards={{type,num,id}}` | `cfg/data/loot.dec` 行 `loot_group_id=30053`；`app/cfg/allconfigs.dec` LootConfig loadEnd/parseRow |
| 换装后的部件类型/素材：`DescentConfig.part_type`（hair/beard/tattoo）与 `give_weights` | `cfg/data/descent.dec`，如 `[1113001] haircitizen…`、`[1101901]` |

### 1.2 消息字段（pb schema 核对）

- `SetBarberDescentCS`：`actorDBId` int32 REQ =1，`desent` repeated int32 =2。
- `SetBarberDescentSC`：`errCode` enum(GAMEERRCODE) REQ =1，`actorDBId` int32 REQ =2，`desent` repeated int32 =3。
- `UnlockBarberDescentCS`：`desent` int32 REQ =1。
- `UnlocBarberDescentSC`：`errCode` enum REQ =1，`desent` int32 REQ =2。
- `BarberPartSC`：`barber` message REQ =1（`DbEntity_pb.BARBERDBENTITY{ descents repeated int32 =1 }`）。

回包 subID：`SetBarberDescentSC` 用 **1002**；`UnlocBarberDescentSC` 用 **1001**（都与请求枚举同值，客户端按同 subID 查表）。

### 1.3 存档结构

```lua
store.barber = {
    version = 1,
    unlocked = { [descentID] = true },   -- 已花水晶解锁的外观（只记 unLockCost 类）
}
```
- **当前外观** = `actor.descent.partIds[i]`（既有字段，`logic/descent.lua` 管；换装直接替换对应 `part_type` 的一格，部件数量/顺序不变；`giveWeights` 同步为 `DescentConfig.give_weights`，通常 0）。
- 旧档兼容：`store.barber` 缺失自动补 `{version=1,unlocked={}}`；`unlocked` 若为数组 `{1101901,1301017}` 自动归一成 map；字符串数字键（JSON 往返）自动还原。`M.ensureBarber(store)` 可单独调用。

### 1.4 行为规则

**UnlockBarberDescentCS(desent)**
1. 校验 `desent>0` 且在 `BarberConfig` 索引里，否则 `eErrNullObject(4)`；无 `unLockCost` → `eOperationWrong(12)`；已解锁 → `eOperationWrong(12)`（幂等，不重复扣）。
2. 声望门槛（`needPrestigeLv>0` 时）：与客户端收到的 `PrestigePartSC` 同源算等级（`store.task.prestige[type]` 覆盖；否则 `lv2/4` ⇒ 1 级），不足 → `eIneligible(13)`。
3. 花费：`LootConfig:get(unLockCost).rewards`（支持 CRYSTAL/SILVER/RESOUCE；30053 = 水晶×25；配置缺失时对 30053 兜底 25 水晶）。不足 → `eIneligible(13)`，**不扣任何费用、不写 owned、不标脏**。
4. 成功：扣费 → 推 `ThingBrushPropMsgSC`（水晶/银币，`eBrushPropSC=1005`；若有资源则另推 `ResourceRefreshSC`）→ 写 `store.barber.unlocked[desent]=true` → `UnlocBarberDescentSC{errCode=eErrOK, desent}` → `ctx.store_dirty()`。

**SetBarberDescentCS(actorDBId, desent[])**
1. 按 `ACTOR_PROP_ACTORID == actorDBId` 找角色（找不到回退 uid），无 → `eErrNullObject(4)`；空列表 → `eInvalidNum(2)`。
2. 每个 `descentID` 必须在 `BarberConfig`（任一 barber 的 hair/beard/tattoo 池）内，否则 `eErrNullObject(4)`；同一部位重复 → `eInvalidNum(2)`。
3. 与当前 `part_type` 相同的项**跳过不计费**；全部相同 → `eOperationWrong(12)`（幂等，不扣费）。
4. 对每个变更项：若配置了 `unLockCost` 且未解锁 → `eIneligible(13)`；声望等级不足 → `eIneligible(13)`。
5. 合计 `silver`（只算变更项）；银币不足 → `eErrNotEnoughSilver(21)`，不改状态、不扣费。
6. 成功帧序（不可颠倒）：
   1) `ThingBrushPropMsgSC`（银币，若有扣费）
   2) `ThingMsg.eGetDescentCSC`(1026) —— 必须先把新部件写进客户端 `DescentPart`，否则 `BarberWnd:SetBarberDescentSC→init` 读到的还是旧发型
   3) `SetBarberDescentSC{errCode=eErrOK, actorDBId, desent=本次变更列表}`(7001/1002)
   然后 `ctx.store_dirty()`。
7. 所有失败回 `SetBarberDescentSC{errCode, actorDBId, desent=请求原样}`（客户端错误分支只 printMsg，不刷新）。

**BarberPartSC 登录补发**
- `M.buildBarberPartSC(store)`：`unlocked` 升序填 `barber.descents`。
- **坑（已实测）**：当解锁列表为空时**不要**提前 `msg.barber` 懒创建空子消息——protoc-gen-lua/测试 shim 序列化「已存在但全空的 composite」会死循环不返回。不发该字段即可：客户端 getter 会懒创建空消息，`BarberPart:init` 的 `ipairs(data.barber.descents)` 仍是空表。
- `M.loginFrames(store)` 每个进程会话只返回一次 `{cmdID=7001, subID=1000, msg=BarberPartSC}`；`M.onLoginGame(store)` 重置该会话标记（Lead 在 `loginGameReq` 里调用）。
- ⚠️ 不补发时客户端 `BarberPart` 是 ctor 的空表 → 已解锁外观仍显示「未解锁」且 `isUnlock` 为假（功能表现错误，不崩）。

### 1.5 限制
- 只认 `BarberConfig` 中实际存在的三部位（hair/beard/tattoo）外观；不校验性别（`male_res/female_res` 过滤在客户端 `BarberWnd:init` 做，服务端对任意提交仅按池校验；如需严格可再加性别校验，目前未做）。
- 声望等级只读 `store.task.prestige` 覆盖 + `PrestigePartSC` 种子；离线没有提升普通声望的完整产出链（除主线写入的 21），所以"高等级声望才解锁/佩戴"的外观在离线默认档下会被诚实拒绝（与客户端 UI 置灰一致）。
- 收费外观解锁消耗只实现了 CRYSTAL/SILVER/RESOUCE 三类奖励；其它奖励类型会回 `eOperationWrong`（当前配置只有 30053=水晶 25）。

---

## 2. 治疗（ThingMsg `eCureActorCSC` 3001/1102）

### 2.1 客户端依据

| 事实 | 位置 |
|---|---|
| 入口/构造参数：`InjuredDetailsWnd` 永久肉体伤按钮 → `onCure(0)`；永久精神伤按钮 → `onCure(1)` | `app/windows/InjuredDetailsWnd.dec:30-42` |
| 花费展示：`type=0 → REWARD_TYPE.RESOUCE id=9001 num=1`；`type=1 → id=9002 num=1` | `app/windows/InjuredDetailsWnd.dec:147-163` |
| 确认后：`GameApp.controller_:CureActorCS(ACTOR_PROP_ACTORID, type)` | `app/windows/InjuredDetailsWnd.dec:158-161` |
| 请求字段：`CureActorCS{actorId=ACTOR_PROP_ACTORID, cureType}`；发 `eCureActorCSC(1102)` | `app/net/GameController.dec:490-496` |
| 回包：`thingMsg[eCureActorCSC]` → `CureActorSC`（**同 subID 1102**）；`errCode~=eErrOK` printMsg 返回；成功 `InjuredDetailsWnd:CureActorSC(ret)` 重读伤情列表 | `app/net/RunGameState.dec:116`、`:2866-2875`、`app/windows/InjuredDetailsWnd.dec:189-195` |
| 伤情模型：`StatusPart:getInjured()` 只收 `ConstConfig:isPerksInjured(PerkConfig:get(statusId).gotType)` 的 PERK 状态 | `app/thing/part/status.dec:627-642`、`cfg/data/const.dec` `perksInjuredFilter = {2,5,6,8}`（`app/cfg/allconfigs.dec:2155-2162`） |
| 分类：`perkInfo.duration>0` → 临时伤；`duration==0 && woundType==1` → 永久肉体伤；`duration==0 && 其它` → 永久精神伤 | `app/windows/InjuredDetailsWnd.dec:85-103` |
| 状态增删：`RemoveStatusSC{uid, id=实例id}` → `StatusPart:removeStatus`；`AddStatusSC{uid, statusInfo}` | `app/thing/thingfactory.dec:548-590`、`app/thing/part/status.dec:336-360` |
| 资源定义：9001=生命灵药（item_icon_shengminglingyao.png）、9002=月之灵药（item_icon_yuezhilingyao.png） | `cfg/data/resources.dec [9001]/[9002]` |
| 资源刷新：`eResourceRefreshSC(1043)` 复用 `ResourcePartSC` 布局（同 `logic/inventory.lua`） | `app/net/RunGameState.dec` thingMsg 表 + `logic/inventory.lua:384-400` |

schema：`CureActorCS{actorId int32 REQ=1, cureType int32 REQ=2}`；`CureActorSC{errCode enum REQ=1, actorId int32 REQ=2}`。

### 2.2 存档结构
沿用现有字段，无新增顶层结构：
```lua
store.actors[uid].statuses = { { id=<实例id>, statusId=<PerkConfig id>, creator, turns, gotMonth, gotFrom }, ... }
store.resources[9001|9002] = { value=数量, gen=0, lastYear=0, curYear=0 }
```
注意：离线服务端里角色**没有** health/injury 字段，受伤 = `StatusPart` 的 PERK 状态（与 `logic/inventory.lua` 的丹药状态共用 `actor.statuses`）。

### 2.3 行为规则
1. `cureType` 必须为 0 或 1，否则 `eInvalidNum(2)`；`actorId<=0`/角色不存在 → `eErrNullObject(4)`。
2. 从 `actor.statuses` 筛出：`gotType ∈ perksInjuredFilter {2,5,6,8}` 且 `PerkConfig.duration==0` 且（`cureType=0 → woundType==1`；`cureType=1 → woundType~=1`）。**临时伤（duration>0）不治**。
3. 匹配数 0 → `eOperationWrong(12)`（"无伤可治"），**不扣药、不改状态、不标脏**。
4. 对应灵药（type0→9001，type1→9002）`store.resources[id].value < 1` → `eInvalidNum(2)`，不删状态。
5. 成功：扣 1 个灵药 → 从 `actor.statuses` 移除匹配状态（保留其它状态）→ 逐条推 `RemoveStatusSC{uid=actor.uid, id=状态实例id}` → 推 `eResourceRefreshSC(1043)` → 回 `CureActorSC{errCode=eErrOK, actorId}`（3001/1102）→ `ctx.store_dirty()`。
6. 可重复调用：伤情移除后再次治疗同一类型因无匹配而拒绝（幂等，不重复扣药）。

### 2.4 限制（诚实标注）
- 离线战斗/时间推进**不产生伤情状态**（`battle.lua`/`world.lua` 均不写 `statuses`）；正常离线存档里没有可治的永久伤，玩家在受伤详情里看到的为空（入口也难以打开），即使直接发协议也会得到 `eOperationWrong` 拒绝且不扣任何资源。
- 我们**没有**伪造受伤或伪造扣费；若将来某模块（如战斗负伤）往 `actor.statuses` 写入符合上述条件的伤情，本协议即按真实规则生效（单测已用状态 501/502 覆盖）。
- 未处理「临时伤自然到期」的服务端到期逻辑（本协议只在客户端点治疗时结算）。

---

## 3. 退休（ThingMsg 3001）

### 3.1 客户端依据

| 事实 | 位置 |
|---|---|
| 入口：角色详情/队伍角色信息 `TeamActorInfoView:onRetire()`：`actor:canRetire()` 为真才开 `ApplyForRetireWnd` | `app/windows/main/teamViews/TeamActorInfoView.dec:161-169` |
| `ApplyForRetireWnd:onSure` → `controller_:ActorApplyForRetireCS(ACTOR_PROP_ACTORID)` | `app/windows/notice/ApplyForRetireWnd.dec:62-67` |
| `onAllRetire` → `controller_:RetireAllActorsOutOfTeamCS()` | `app/windows/notice/ApplyForRetireWnd.dec:70-84` |
| 请求函数：`ActorApplyForRetireCS{actorId}` 发 `eActorApplyForRetireCS(1173)`；`RetireAllActorsOutOfTeamCS{userId=User:getUserID()}` 发 `eRetireAllActorsOutOfTeamCS(1175)` | `app/net/GameController.dec:2259-2272` |
| 回包注册：`thingMsg[eActorApplyForRetireSC(1174)]`、`thingMsg[eRetireAllActorsOutOfTeamSC(1176)]`（**与请求 subID 不同**） | `app/net/RunGameState.dec:129-130` |
| 处理：`gameErrCode~=eErrOK` 只 printMsg 返回；Apply 成功派发 `EventID.REMOVE_TEAM_ACTOR(ret.actorId)`（全工程无其他订阅者）；RetireAll 成功无后续动作 | `app/net/RunGameState.dec:4270-4286`、`app/base/events.dec:129` |
| 退休资格 `Actor:canRetire()`：`ACTOR_PROP_CAREER_STATUS == eInTeam(0)` 且 `StatusPart:isExistAgePerk()` | `app/thing/actor.dec:1292-1305` |
| 年龄特性：`AGE_PERKS = {[50]=true,[65]=true,[80]=true,[95]=true}`（衰老/年迈/垂暮/风烛） | `app/thing/part/status.dec:574-590` |
| 一键退休资格 `ActorPart:haveRetireActor()`：`career==eWaitJoinTeam(4)` 且带年龄特性且未被特别关注（组 15） | `app/thing/part/actorPart.dec:98-112` |
| 退休金展示：`actor:getPension()`，按钮灰条件 `USER_PROP_SILVER >= silver` | `app/windows/notice/ApplyForRetireWnd.dec:54-58` |
| 退休金公式：`floor(LevelUpConfig:get(lvl).pensionRate/10000 * lvl * min(floor((USER_PROP_TIME - ACTOR_PROP_JOIN_TEAM_MONTH)/36), 20))` | `app/thing/actor.dec:1070-1078`、`cfg/data/levelup.dec` `pensionRate` |
| 退休后客户端刷新靠 `ACTOR_PROP_CAREER_STATUS` 属性变化（TeamWnd/CreatureDetailsWnd/MarryWnd 监听） | `app/windows/main/TeamWnd.dec:95`、`app/windows/CreatureDetailsWnd.dec:244`、`app/windows/marry/MarryWnd.dec:120` |
| 组数据结构/特别关注组 15 的增量语义：`actorPart:addGroup` 组 15 单元素 `<0` 表示从特别关注移除 | `app/thing/part/actorPart.dec:198-259` |
| 生涯状态枚举：`eInTeam=0, eWaitJoinTeam=4, eRetirement=7, ...` | `app/base/global.dec` ActorCareerStatus |

schema：
- `ActorApplyForRetireCS{actorId int32 REQ=1}`；`ActorApplyForRetireSC{gameErrCode enum REQ=1, actorId int32 REQ=2}`。
- `RetireAllActorsOutOfTeamCS{userId int32 REQ=1}`；`RetireAllActorsOutOfTeamSC{gameErrCode enum REQ=1, actorIds repeated int32 =2}`。
- 回包 subID：`eActorApplyForRetireSC=1174`、`eRetireAllActorsOutOfTeamSC=1176`。

### 3.2 存档结构
无新顶层结构，仅在既有 actor 上：
```lua
actor.props[ACTOR_PROP_CAREER_STATUS] = 7          -- eRetirement
actor.retiredAt   = <USER_PROP_TIME 月>            -- 留档（GET 无客户端消费）
actor.retirePension = <实际扣的退休金>              -- 留档（一键退休为 0）
store.actorGroups[gid].actors                      -- 移除退休者的 ACTOR_PROP_ACTORID
```
旧档无需迁移（字段缺失按 0/无处理）。

### 3.3 行为规则

**ActorApplyForRetireCS(actorId)**
1. 校验 `actorId>0` 且在 `store.actors` 中（按 `ACTOR_PROP_ACTORID`，找不到回退 uid）→ 否则 `eErrNullObject(4)`。
2. `CAREER_STATUS` 必须为 `eInTeam(0)` → 否则 `eOperationWrong(12)`（已退休/候补/在野等）。
3. 必须有年龄特性 50/65/80/95 → 否则 `eIneligible(13)`（与客户端 `canRetire` 一致）。
4. 退休金 `computePension`（同客户端公式；`LevelUpConfig` 缺失或等级行缺失时返回 0，不抛错）。银币不足 → `eErrNotEnoughSilver(21)`，不改状态、不扣费。
5. 成功帧序：
   1) 若退休金 > 0：扣银币（同步 `user.silver` 与 `user.props[USER_PROP_SILVER]`）并推 `ThingBrushPropMsgSC`(1005, propID=USER_PROP_SILVER=245)
   2) 改 `CAREER_STATUS=7`，写 `retiredAt/retirePension`，推 `ThingBrushPropsMsgSC{uid=actor.uid, propID={ACTOR_PROP_CAREER_STATUS}, intValue={7}}`(1067)
   3) 从所有 `store.actorGroups` 移除该 dbId：普通组（0/4/17/...）推 `CreateActorGroupSC`(3001/1020) 全量剩余列表；组 15（特别关注）则推 `actorIds={-dbId}` 单元素负增量（客户端走 `removeFollowActor`）
   4) 回 `ActorApplyForRetireSC{gameErrCode=eErrOK, actorId}`（3001/1174）
   5) `ctx.store_dirty()`
6. 重复申请：状态已不是 0 → `eOperationWrong`，不重复扣退休金。

**RetireAllActorsOutOfTeamCS(userId)**
1. `req.userId>0` 且与当前账号 `USER_PROP_USERID`（缺省取 `store.account.userId`）不一致 → `eOperationWrong(12)`，不改任何角色。
2. 候选：`store.actors` 中 `CAREER_STATUS == eWaitJoinTeam(4)`、带年龄特性（50/65/80/95）、且不在特别关注组 15 的角色；按 dbId/uid 升序。
3. 每个候选：`CAREER_STATUS=7`、写 `retiredAt`、`retirePension=0`、推 `ThingBrushPropsMsgSC(CAREER_STATUS, 7)`、从编组移除并推组帧。
4. 回 `RetireAllActorsOutOfTeamSC{gameErrCode=eErrOK, actorIds=[各候选 dbId]}`（3001/1176）；**0 候选也回 OK 空表**（客户端只判错误码，不展示列表）。
5. 幂等：候选已退休后再次调用自然为 0 候选，不推属性帧、不标脏。

### 3.4 限制与说明（诚实标注）
- 退休是**玩家向被退休角色支付退休金（银币）**，不是奖励；客户端回包只有 `gameErrCode/actorId`，没有退休奖励/战绩/上墙字段与消费点（全工程 grep 无对应 handler），因此**不发放任何奖励**，只把 `retiredAt/retirePension` 记录在 actor 上。
- **可达性现状**：客户端按钮是否可点取决于 `StatusPart` 里是否有年龄特性 50/65/80/95；离线角色/成长/世界时间推进目前**不会生成年龄特性状态**（`logic/` 无写入），`JOIN_TEAM_MONTH` 也未设置 ⇒ 默认档里 `canRetire()` 为假、`haveRetireActor()` 也为假，退休窗口通常不可达。本协议已按客户端规则实现并通过带状态夹具的测试；要让真机玩家点到，需后续在年龄推进里补发年龄特性（属 `world/thing` 维护范围，本模块未越界写入）。
- 因 `JOIN_TEAM_MONTH` 默认 0、世界时间较小，默认退休金常为 0（`floor(joinMonths/36)=0`）；与服务端同公式，客户端显示也为 0。
- 未做「剧情角色不可退休」（客户端 `getRetireDes` 的 `isStoryRole` 提示是 UI 层；直接发包给剧情角色仍按本规则处理）。未处理先祖/配偶等特殊身份的额外限制（客户端 `canRetire` 本身只判 career+年龄特性）。

---

## 4. 路由与集成清单（给 Lead）

`services.lua` 导出 `M.ROUTES`（5 条）| handler |

| cmdID | subID | handler | 说明 |
|---|---|---|---|
| 7001 (`GlobalMsgDef_pb.eBarberMsg`) | 1001 (`BarberMsg_pb.eBarberUnlockDescentCSC`) | `M.unlockBarberDescentReq` | UnlockBarberDescentCS → UnlocBarberDescentSC |
| 7001 | 1002 (`BarberMsg_pb.eBarberSetDescentCSC`) | `M.setBarberDescentReq` | SetBarberDescentCS → GetDescentSC + SetBarberDescentSC |
| 3001 (`eThingMsg`) | 1102 (`ThingMsg_pb.eCureActorCSC`) | `M.cureActorReq` | CureActorCS → CureActorSC（同 subID 1102） |
| 3001 | 1173 (`ThingMsg_pb.eActorApplyForRetireCS`) | `M.applyForRetireReq` | → ActorApplyForRetireSC（发出 subID 1174） |
| 3001 | 1175 (`ThingMsg_pb.eRetireAllActorsOutOfTeamCS`) | `M.retireAllOutOfTeamReq` | → RetireAllActorsOutOfTeamSC（发出 subID 1176） |

需要 Lead 在共享文件里做的（子代理不可改）：

1. **init.lua `modules`**：加入 `"logic.services"`（自动合并 `M.ROUTES`，无重复键）。
2. **const.lua**：
   ```lua
   -- M.pb
   Barber = pbwrap.mod("BarberMsg_pb"),
   -- M.cmd
   BARBER = M.pb.Global.eBarberMsg,   -- 7001
   ```
3. **init.lua `CMD_MODULE`**（否则 barber 请求 `req=nil`）：
   ```lua
   [C.cmd.BARBER] = { mod = "BarberMsg_pb", tbl = C.pb.Barber },   -- 7001
   ```
4. **init.lua `CLASS_OVERRIDE`**（命名约定反查不到的请求）：
   ```lua
   ThingMsg_pb = {
       ...,
       eCureActorCSC = "CureActorCS",          -- 枚举多 C 尾巴，类名 CureActorCS
   },
   BarberMsg_pb = {
       eBarberSetDescentCSC    = "SetBarberDescentCS",      -- 类名把 Barber 挪后
       eBarberUnlockDescentCSC = "UnlockBarberDescentCS",
   },
   ```
   `eActorApplyForRetireCS` / `eRetireAllActorsOutOfTeamCS` 去 e 后与类名一致，自动反查即可。
5. **login.lua 登录补发 BarberPartSC**（BarberPartSC 只在 RunGameState 的 BarberMsg 表注册，登录响应里发会被 LoginGameState 丢弃）：
   - `loginGameReq` 内（与 `ctx.store.pending.achPushed = nil` 同处）加一句：
     ```lua
     pcall(function() require("logic.services").onLoginGame(store) end)
     ```
     （重置会话级补发标记；也可改成你自己在 flush 里放 `store.pending.barberPushed=nil`，两者二选一即可，但**必须每次登录重置一次**，否则同进程重登不会再发。）
   - `flushPendingGroups` 末尾 `return frames` 之前追加：
     ```lua
     local okSv, sv = pcall(require, "logic.services")
     if okSv and type(sv) == "table" and type(sv.loginFrames) == "function" then
         local okF, sf = pcall(sv.loginFrames, store)
         if okF and type(sf) == "table" then
             for _, f in ipairs(sf) do
                 frames[#frames + 1] = { cmdID = f.cmdID, subID = f.subID, msg = f.msg }
             end
         elseif not okF then
             print("[SERVICEDBG] loginFrames 失败: " .. tostring(sf))
         end
     end
     ```
     `loginFrames` 自己保证每会话只回一帧（空解锁表只发空 `BarberPartSC`，不带 `barber` 子消息）。
6. 无需改 `login.lua` 的心跳/其它模块；不需要额外 `CLASS_OVERRIDE` 的响应（服务端用 `pbwrap.new` 直接按类名编码）。
7. 可选：如果将来战斗/时间推进要产生伤情或年龄特性，只需往 `actor.statuses` 追加 `{id, statusId}`（年龄特性 50/65/80/95；伤情按 PerkConfig gotType∈{2,5,6,8}、duration=0、woundType=1/2），本模块即可直接生效，无需再改服务端代码。

## 5. 测试与验证

- `测试/logic-services.lua`：**242** 项断言全 PASS。
  - A 路由/pb 枚举值核对（含回包 subID 差异 1173/1174、1175/1176 与 1102 同 subID）；
  - B `BarberPartSC` 登录补发、每会话一次、`onLoginGame` 重置、旧档数组归一、空表 wire 往返；
  - C `UnlockBarberDescentCS`：成功扣 25 水晶+刷新帧+回包；未知/免费/声望不足/已解锁（幂等不重复扣）/水晶不足；
  - D `SetBarberDescentCS`：成功帧序（银币刷新 → GetDescentSC → SetBarberDescentSC）、双部位同时换、wire 往返；角色不存在/空列表/未知外观/同部位重复/未解锁/声望不足/银币不足/无变化幂等；
  - E 存档往返（unlocked + 当前 `actor.descent` + 无 `store.barber` 旧档）；
  - F 治疗：肉体/精神永久伤分别移除、临时伤与非伤滤表 perk 保留、灵药 9001/9002 扣减、RemoveStatusSC→CureActorSC、ResourceRefreshSC、无伤拒绝（幂等）、灵药不足拒绝、非法 cureType/角色不存在、存档往返；
  - G 申请退休：退休金 240 精确值、CAREER_STATUS=7、银币/属性/组帧（组 0/4 全量，组 15 负增量）、1174 回包、重复申请幂等、角色不存在、无年龄特性、非入队、银币不足、存档往返；
  - H 一键退休：只退候补+有年龄特性+未关注者（A/B/F），跳过年轻/在队/被关注；组 17 更新、组 15 不动；幂等空表；userId 不匹配拒绝；存档往返；req=nil 不抛错。
- 命令：`powershell -NoProfile -ExecutionPolicy Bypass -File "E:\手游解包\诸神\离线改造\测试\logic-run.ps1" -Filter services`
- 全量：`ALL PASS: 35 script(s)`（含本脚本）。

## 6. 可选协议评估（未实现，不做）

- `ePrestigeRedeemCS`(3001/1213)/`ePrestigeDonateCS`(3001/1211)/`ePrestigeRedeemMateCS`(1215)/`ePrestigeRewardCS`(1219) 等：
  - 回包需要 `PrestigeShopItem`（`DbEntity1_pb.PRESTIGESHOPITEM`）、`KEYVALUE getPrestiges` 与声望商店库存/每日次数状态（`SynPrestigeShopSC` 对应 `PRESTIGESHOPDBENTITY`），
  - 现有离线服务端只有 `PrestigePartSC` 的展示态（`part.lua` 固定种子 + `store.task.prestige` 对 21 的单点覆盖），**没有可消费/可产出的完整声望账本**，也没有声望商店/点金/捐声望的配置核对与库存模型。
  - 本次任务标为可选；评估结论：**暂缓（❌ 未实现）**，若要做得单独立项（先核 `prestige.dec`/`PrestigeShop` 配置、`store.prestige` 账本与每日次数，再补 `SynPrestigeShopSC` 登录帧）。`logic.prestige` 相关现有实现（`测试/logic-prestige.lua`）不在本模块范围。

## 7. 踩坑记录

1. **空 composite 序列化卡死**：`BarberPartSC` 的 `barber` 子消息若被懒创建但没有任何字段，`SerializePartialToString()` 在客户端 protobuf/shim 上不返回（实测超时）。`buildBarberPartSC` 在 `unlocked` 为空时**不触碰** `msg.barber`；测试也必须在访问 `msg.barber` 之前完成 encode。
2. **理发师回包 subID**：`SetBarberDescentSC`/`UnlocBarberDescentSC` 在客户端按请求枚举（1002/1001）注册，不是独立的 SC 枚举；而退休的 ThingMsg 回包用独立枚举 1174/1176，治疗则复用 1102。写错 subID 客户端会静默丢弃。
3. **SetBarberDescentSC 前必须补 GetDescentSC**：`BarberWnd:SetBarberDescentSC()` 会立刻 `init()` 重读 `actor:getCom(DESCENT):getPartIDs()`；只回 Set 不回 Get 会看到旧发型。
4. **旧档 `store.barber.unlocked` 的形态**：JSON 往返后字符串键会由 `data.store.restoreNumericKeys` 还原；但手工/历史数组形式 `{1101901,...}` 仍可能混入，`ensureBarber` 统一成 `[id]=true`。
5. **退役`ACTOR_PROP_ACTORID` 是请求里的角色 id**：理发/治疗/退休的请求参数都是 `ACTOR_PROP_ACTORID`（默认=uid，但不等同于 `store.actors` 的 uid 索引），一律通过 `actorByDbId` 反查。
6. **退休回包成功码字段名不同**：`ActorApplyForRetireSC.gameErrCode`、`RetireAllActorsOutOfTeamSC.gameErrCode`（不是 `errCode`），而理发/治疗是 `errCode`；schema 已逐字段核对。
7. **`CureActorSC` 的 `cureType` 请求里没有自动校验**：非法值先于角色存在性判断，回 `eInvalidNum`（测试已固化该顺序）。
