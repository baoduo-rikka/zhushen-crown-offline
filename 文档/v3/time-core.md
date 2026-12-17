# time-core —— 世界时间推进与年度资源结算

> 改动文件：`服务端/logic/world.lua`、新建 `服务端/logic/economy.lua`、新建 `测试/logic-time.lua`
> 未改任何共享文件（init / login / part / thing / castle / battle / store / const / 测试 helper 均未动）。
> 不新增路由、不登记 `CLASS_OVERRIDE`/cmd：`moveReq` 已挂在既有 `eMoveCSC` 上；新增的 `advanceTime`/`catchUp` 是模块导出函数，由 Lead 在 login/心跳里调用。

---

## 1. 客户端/协议依据（文件:行号）

客户端源码根：`E:\手游解包\诸神\新包_2.1.36.87091\decrypted\assets\src\app\`（`.luac` 为明文 Lua）。

| 结论 | 依据 |
|---|---|
| 世界时间只通过属性 `USER_PROP_TIME(254)` 显示；客户端从不本地改时间 | `windows/MapTimeView.luac`（读 `GameApp.user_:getProp(ThingPropID.USER_PROP_TIME)`）；`events/ThingBrushDataMsgHander.luac:42-44`：`propID == USER_PROP_TIME` → `popQueue_:addMsg(POP_MSG_TIME, body, true)` → `PopTimeMsg:onPop` 发 `USER_PROP_TIME_UPDATE` → MapTimeView 播时钟/跳月；`PopQueue.luac:44-60`、`353-363`（WorldTimeUpdated 入队 `POP_MSG_FESTIVAL`） |
| `ThingBrushPropMsgSC` 字段 | `net/pb_lua/ThingMsg_pb.luac:1299-1347`：`uid(1,int32)`、`propID(2,int32)`、`valueType(3,int32)`、`intValue(4,int32)`、`strValue(5,string)`；`valueType==0` 取 `intValue`（`app/manager/thing/thingfactory.luac:276-309`）。服务端既有写法见 `服务端/logic/trade.lua:66-73`、`castle.lua:260-267`（不填 strValue，真机可用） |
| `ThingBrushPropMsgSC.uid` 语义 = 用户 uid | `thingfactory.luac:276-309` `GameApp.thingTable_:getThing(ret.uid)`；离线版 `store.user.uid` 由 `logic.thing.ensureUser` 的 `store.allocUid("thing")` 分配，`thing.buildUserMsgSC` 以同一 uid 发整包 |
| 1 单位 worldTime = 1 个月；年号 = `floor((time-1)/12)` | 与客户端 `Commonfun.monthToYearMonth`（`floor(t/12)`、`t%12==0→year-1/month=12`）等价：25 = 第 2 年 1 月、36 = 第 2 年 12 月、37 = 第 3 年 1 月 |
| 移动耗时来自 `CountryConfig` 距离，不是客户端上报 | `thing/part/mapPart.luac:165-193`：起点国 = 当前点 `country`、终点国 = 目标点 `country`；同国 `needTime=0`；跨国 `info = CountryConfig:getDistance(lastCountry, mapCfg.country)` → `needTime = info.distance`、`needSilver = info.silver`。`Get/*` 同源：`allconfigs.luac:2997-3050` |
| `MovMapPointCS` 只有 `mapPoint`/`silver` 两个字段，**没有 month** | `net/pb_lua/MapMsg_pb.luac:885-896`；`controller/GameController.luac:955-962`：`request.mapPoint = mapPoint.id; request.silver = silver or 0`（银币直达时传 `1` 是标记，不是价格）；`mapPart.luac:249-306` 弹 `PromptCostMonth*Wnd`，`callback_(1)` → `MovMapPointCS(mapPoint, 1)`，否则 `MovMapPointCS(mapPoint)` |
| 银币直达每月一次 | `windows/general/PromptCostMonthWnd.luac:60-114`：按钮置灰条件含 `isMoved = dataPart:getValue(DataPropID.DATA_SILVER_MOV_MONTH_U_D) == user_:getProp(USER_PROP_TIME)`（`DATA_SILVER_MOV_MONTH_U_D = 50`，`thing/DataPropID.luac:40`）；`ownSilver = props[USER_PROP_SILVER]` 需 `>= data.silver` |
| `MovMapPointSC` 只判 `errCode`，`month` 客户端不读 | `RunGameState.luac:1791-1801`（`errCode ~= eErrOK` 弹 `move_failure` 不移动；否则 `mapWnd:MovMapPointSC(ret)`，注释里写着 `--ret.month` 未用）；`windows/map/MapPointsView.luac:591-608` 用 `ret.mapPoint` 查点后 `popQueue_:pop(function() reqClickMapPoint(mapPoint) end)`；`reqClickMapPoint`（`:610+`）按触发器 type 直接发 `ClickMapCS`（城市 → 服务端 `clickMapReq` 回 `OpenCiytSC`） |
| 银币年产 = 城堡等级行 `output` 经 `LootConfig` 折算 ×12 | `windows/castle/CastleDetailsWnd.luac:474-495`：`getSilver(CastleConfig:getCastleLevel(castleLevel).output) * 12`，取 `LootConfig:get(lootid).rewards` 里 `type==REWARD_TYPE.RESOUCE(5)` 且 `id==0` 的 `num`；`CastleResList.luac:46-49` 银币行 `gen` 显示 `data.gen + getResGen(0)*12`；`CastleWnd.luac:250-291` 同 |
| 资源行 `value/gen/lastYear/curYear/lastyearBranch/curyearBranch` 语义 | `thing/part/resourcePart.luac:10-25`（`addRes` 建 `{id,value,gen,yearNum=lastYear,lastYearBranch=copy(lastyearBranch)}`，`bUpdate` → `EventID.RESOURCE_REFRESH`）；`windows/activity/harvest/HarvestYearGainWnd.luac:55-110`（非 0 资源按 `lastYearBranch[i]` 分来源 `from=i-1`，无分项回退 `eDefault={id,lastYear}`；`ResourceFromType={eDefault=0,eManor=1,eWorkshop=2,eWorkshopRet=3}`，`global.luac:2173-2178`）；`CastleResList.luac:40-63`（显示 `value` 与 `gen`） |
| 银币**不写** `store.resources[0]` | `resourcePart.luac` `getAllRes` 遍历所有资源（排除 id 3），`CastleResList` 对 id 0 另读属性 251；写入会多一行并触发 `EXPEND_FLOAT_MSG` 飘字。`economy.lua` 只写属性 251 / `user.silver`，`Part:getResGen(0)` 恒为 0 → 客户端银币年产显示 = `CastleConfig` 实算值 |
| 配置表形态 | `测试\_refcache\castle_cfg\castle.lua`：`CastleConfig` 顶层建筑键 `castle/matchMaker/mercenary/manor/market/smithy/alchemy/clan/library/train/temple/kitchen`，**只有 `castle` 有 `output`（36101..36123）与 `food`**，其余建筑无产出字段；`测试\_refcache\cfg\loot.lua`：`36101→{type=5,num=5,id=0}`、`36102→10`、`36103→20`、…、`36123→483`；`测试\_refcache\resources_zip\resources.lua`：`[0]` 银币、`14` 砂岩、`15` 木材、`24` 金刚、`101` 花钢岩（均 `food=0`） |
| `WorldTimeUpdated` / 登录帧 | `part.buildWorldTimeUpdated(store)` 默认不启用（`C.FEATURE.worldTimeOnLogin=false`），本模块不依赖它；登录集成由 Lead 决定（见 §5） |

---

## 2. `economy.lua`（新建）

导出：`yearIndex(time)`、`castleLevel(store)`、`production(store)`、`silverPerMonth(level)`、`settleYears(store, years, ctx)`；常量 `YEAR_MONTHS=12`、`FALLBACK_SILVER_MONTHLY`、`CUSTOM_MATERIALS`、`RES_*`。

### 2.1 产出规则（`production(store)`）
1. 城堡等级 `L = castle.getLevel(store, 1)`（`pcall require`；模块不可用/无 `getLevel` 时读 `store.castle.buildings[1].level`）。
2. **银币**（优先配置）：
   - `CastleConfig:getCastleLevel(L).output` → `LootConfig:get(output)` → `rewards`（或未 parse 时的原始 `lt{i}_type/lt{i}_param1/lt{i}_param2` 列）→ 银币/月；
   - 有配置时 `source="config"`，`res` 里除银币外的 `type=5` 资源同样 ×12；
   - 无配置（单测/配置缺失/该等级行无 output）时回退 `FALLBACK_SILVER_MONTHLY[L]`（lvl 1..23 = 5,10,20,40,60,100,150,200,225,250,275,300,316,333,350,366,383,400,416,433,450,466,483；`L>23` 取末值 483）。
3. **材料**：原版配置除城堡外没有产出字段 → 以下为**自定**保守公式，仅在配置没给到该资源 id 时生效（按城堡等级 `L` 线性）：

| id | 资源 | 自定公式（每年） | 默认 L=3 时 |
|---|---|---|---|
| 14 | 砂岩 | `2 * L` | 6 |
| 15 | 木材 | `2 * L` | 6 |
| 101 | 花钢岩 | `floor(L / 2)` | 1 |
| 24 | 金刚 | `floor(L / 3)` | 1 |

> 自定值设计得远低于初始 9999（见 `C.OFFLINE.startResources`）和建筑升级消耗（`buildcost.lua` 如 36003 砂岩 140 / 木材 69），只用于让「资源随时间增长」可见，不冲击升级经济。改数值只需改 `economy.CUSTOM_MATERIALS`。
> 另：`castle.lua` 的 `pay`/发奖会重写 `store.resources[id] = { value, gen=0, lastYear=0, curYear=0 }`（丢 `lastYear/lastyearBranch` 分项，但 `value` 正确）——属 training-dev 范围，本模块不依赖分项存活，已在 §7 记为已知风险。

### 2.2 年度结算（`settleYears(store, years, ctx)`）
- `years = floor`；`<=0` 返回 `0,0` 不动存档。
- `prod = production(store)`；银币 `+ prod.silver * years` → 同时写 `store.user.props[USER_PROP_SILVER]` 与 `store.user.silver`。
- 对 `prod.res` 每项写 `store.resources[id]`（旧存档数字值自动 table 化补字段）：
  - `value += perYear * years`
  - `gen = perYear`（年产量标记，客户端不消费）
  - `lastYear = perYear`（上一年度产出总量）
  - `curYear = 0`（新年度累计清零）
  - `lastyearBranch = { perYear }`（下标 1 ↔ `ResourceFromType.eDefault(0)`）
  - `curyearBranch = {}`
- `store.economy.lastSettledYear = yearIndex(store.user.worldTime)`（结算台账，给 `catchUp` 用）。
- `ctx` 存在时推：
  1. 银币刷新增量：`ThingBrushPropMsgSC{uid=user.uid, propID=251, valueType=0, intValue=新总额}`（仅银币有增量时）；
  2. 资源刷新：`ThingBrushPropMsgSC` 同 cmd `C.cmd.THING` 子 id `C.pb.Thing.eResourceRefreshSC(1043)`，消息体 = `part.buildResourcePartSC(part.resourceEntries(store))`（与 `part.emitPartsRefresh` 完全同构；客户端 `addRes(bUpdate=true)` 会把每行以 `RESOURCE_REFRESH` 事件推出，触发资源条/年产量界面刷新）。
- `ctx.store_dirty`（存在时）；打印 `[TIMEDBG] settle N year(s): castleLv=.. silver=+.. (source=..)`。

---

## 3. `world.lua` 改动

### 3.1 新增导出
- `M.timeYear(t)`：`floor((t-1)/12)`。
- `M.advanceTime(store, months, ctx)`：
  1. `store` 非表 → `nil,nil`；`old = store.user.worldTime`（无效取 `C.OFFLINE.startWorldTime`，缺省 25）；`months` 非数字/`<=0` → `return old, old`（不动存档、不推帧）；`months` 向下取整。
  2. `new = old + months`，写回 `store.user.worldTime`。
  3. 有 `ctx.respond`：推 `ThingBrushPropMsgSC{uid=user.uid, propID=254(USER_PROP_TIME), valueType=0, intValue=new}`（uid 为 0 时先 `pcall thing.ensureUser` 补分配）。
  4. 跨年 `years = timeYear(new) - timeYear(old) > 0` → `pcall economy.settleYears(store, years, ctx)`（跨 1 年一次，跨多年按年数一次算完）。
  5. `local ok,c = pcall(require,"logic.castle"); if ok and type(c)=="table" and c.onTimeAdvanced then pcall(c.onTimeAdvanced, store, old, new, ctx) end`（`ctx` 可为 nil，与 `castle.onTimeAdvanced(store, old, new, ctx)` 契约一致）。
  6. `ctx.store_dirty`（存在时）；`return old, new`。
- `M.catchUp(store, ctx)`：登录/心跳补结算。台账 `store.economy.lastSettledYear` 缺失 → 对齐到当前年号、返回 0（老存档不追补历史，避免一次性 explosions）；`diff = yearIndex(worldTime) - last > 0` → `settleYears(store, diff, ctx)` 返回补结算年数；`diff <= 0` → 只对齐（时间倒退）返回 0。
- `M.moveCost(fromPoint, toPoint)` → `{ months, silver }`：同点/同国/无 `CountryConfig`/未知点 → `0`；跨国 `CountryConfig:getDistance(c1, c2)`（或 `datebase[c1].distance` 列表）→ `distance` 月、`silver` 银币价。

### 3.2 `moveReq` 新流程（协议见 §1）
1. `prevPoint = store.point or START_POINT`；`cost = M.moveCost(prevPoint, req.mapPoint)`。
2. `paidSilver = tonumber(req.silver) > 0`（客户端银币直达固定填 `1`）。
   - 若 `paidSilver` 且 `cost.silver > 0`：
     - 银币不足 → 回 `MovMapPointSC{errCode=eErrNotEnoughSilver(21), mapPoint=prevPoint, month=当前 worldTime}` 直接返回（**不改 `store.point`、不扣银、不推时间帧**；客户端 `RunGameState` 弹 `move_failure`、停在原地）。
     - 足够 → 扣 `cost.silver`，推 `ThingBrushPropMsgSC(251, 余额)`；`DATA_SILVER_MOV_MONTH_U_D(50) = 当前 worldTime`，若值有变推 `DataRefreshSC`；`instant = true`。
   - 若 `paidSilver` 但配置里没有银币价（`cost.silver <= 0`）→ 不视为直达（回退为正常步行耗月，避免「缺配置=免费瞬移」）。
3. `store.point = point` + 原有城市判定（`row.type==0` 或触发器 `type==2` → `store.city = point`），逻辑未动。
4. 非直达且 `cost.months > 0` → `M.advanceTime(store, cost.months, ctx)`。
5. 回 `MovMapPointSC{errCode=eErrOK(1), mapPoint=point, month=推进后的 worldTime（无则 600）}`，cmd `C.cmd.MAP`/sub `C.pb.Map.eMoveCSC`（不变）。

**没有双减**：客户端本地从不改 `USER_PROP_TIME`（只有服务端 `ThingBrushPropMsgSC(254)` 写它，见 §1），`MovMapPointCS` 也没有 month 字段，所以时间推进只由服务端这一次完成。

### 3.3 帧顺序（先推时间，再回到达）
`advanceTime`（推 `ThingBrushPropMsgSC(254)`）→ [跨年：`ThingBrushPropMsgSC(251)` + `eResourceRefreshSC`] → `castle.onTimeAdvanced` 可能产生的帧 → `MovMapPointSC`。
客户端消费链路：`ThingBrushPropMsgSC(254)` → `POP_MSG_TIME` 入 PopQueue 并占用当前弹窗 → `MovMapPointSC` 的 `PopQueue:pop(fun)` 把「到达后自动点开该点」的回调挂起（`PopQueue.luac:378-393`）→ 时钟动画播完/点击后 `PopTimeMsg:onEvent → queue_:nextMsg` → 回调执行 `reqClickMapPoint` → 城市点发 `ClickMapCS` → 服务端 `clickMapReq` 回 `OpenCiytSC` 开城。整体是「先播时钟跳月 → 到达 → 自动开城/进战斗」，不会出现「先开城再跳月」或回调丢失。银币直达不发时间帧，`MovMapPointSC` 立即到达。

---

## 4. 测试（`测试/logic-time.lua`）
- `advanceTime`：25→26、单调、`months=0/-5/nil` 不动、`1.9→1` 取整、无 ctx 跨年不崩、`store` 无 user / nil 不崩。
- 年度结算：跨 1 年（25→37）银币 +240/材料 +6,+6,+1,+1，`lastYear/gen/curYear/lastyearBranch/curyearBranch` 字段；同一年内（25→36）不结算、不推帧；再 +1 到 37 才结算；跨 2 年（25→49）一次结算 +480/+12 且 `lastYear` 仍是单年值。
- 帧：时间帧 `propID=254/uid=user.uid/valueType=0/intValue=new` 为第 1 帧；银币帧 251；`eResourceRefreshSC` 行值正确；三帧都能 `pbwrap.encode`。
- 配置驱动：stub `_G.CastleConfig`/`_G.LootConfig`（`rewards` 形式与 `lt*` 原始列各测一遍）；配置给到的资源不叠加自定值；等级无配置回退 fallback 表。
- `castle.onTimeAdvanced`：stub `package.loaded["logic.castle"]`，断言收到 `(store, old, new, ctx)` 且次数正确，无 ctx 时 `ctx=nil`。
- `catchUp`：无台账对齐不追补、差 2 年补结算 +480、幂等、台账超前对齐不发奖、`worldTime<=0`/nil 安全。
- `moveReq`：跨国步行推进 3 月 + 时间帧先于 `MovMapPointSC` 且 `month=28`；同国不耗月且无时间帧；银币直达扣 120 不推进 + 写 `datas[50]` + 推银币/Data 刷新帧；银币不足回 21 且不移动不扣银；无 `CountryConfig` 不推进不崩；`req=nil` 不崩；跨年移动（36→39）同时结算。
- 运行：`测试\logic-run.ps1 -Filter time` → `logic-time: pass=121 fail=0`；全量结果见 §6。

---

## 5. 给 Lead 的集成清单（不需要改 world.lua/economy.lua）
1. **登录补结算（推荐）**：在 `login.lua` 的登录成功帧序列里（`part.emitPartsInit` 之后）调用：
   ```lua
   local world = require "logic.world"
   world.catchUp(store, ctx)      -- 有 ctx 会当场推银币/资源刷新帧；也可以用 world.catchUp(store, nil) 静默补
   ```
   - 老存档（无 `store.economy.lastSettledYear`）第一次只对齐、不发奖；之后只要 `worldTime` 被别处跳过（如未来主线 freeTime、或回档存档与台账不同步）就能按差额补一次。
   - 登录帧里是否带 `ctx` 取决于客户端 `ResourcePart`/属性是否已就绪：登录批量里 `ResourcePartSC` 由 `emitPartsInit` 已发（客户端会建资源行但不带 `bUpdate`，不触发 `RESOURCE_REFRESH`），所以建议登录时 `world.catchUp(store, nil)` 静默补结算（数值随 `emitPartsInit` 落盘），进游戏后 `emitPartsRefresh` 那批（或心跳首拍）再让客户端刷新。
2. **心跳统一补时间（可选）**：若希望「即使客户端挂着不动也随时间走」，可在心跳 postHook 里每 N 拍（或每次登录/心跳首拍）调 `world.advanceTime(store, 1, ctx)`；`world.advanceTime` 发的是 `ThingBrushPropMsgSC(254)` + 跨年刷新帧，`ctx.respond` 即可。**不改也成立**：玩家每次跨城步行就会推进时间并结算（§3.2）。
3. **不要在 login 里再推 `WorldTimeUpdated`**：`C.FEATURE.worldTimeOnLogin=false` 保持关闭；时间同步统一走 `ThingBrushPropMsgSC(254)`（`advanceTime` 已自带），两套同时开会让客户端播两次动画。
4. **无需新增路由/pending**：`moveReq` 仍在 `M.ROUTES` 既有的 `eMoveCSC` 上；新增帧只在响应现有请求时发出，无跨批 pending。
5. **主线限时点未接**：`mapPart.luac:197-238` 的限时主线点客户端不弹窗直接 `MovMapPointCS`，其 `freedomTime` 推进属于主线模块；若主线需要，调 `world.advanceTime(store, delta, ctx)` 即可。

---

## 6. 测试结果
- `-Filter time`：`logic-time.lua` PASS（pass=121 fail=0）。
- 全量（15 个脚本）：`ALL PASS: 15 script(s)` —— logic-battle / logic-castle / logic-integration-router / logic-m1-login / logic-mercenary / logic-prestige / logic-probe-brush / logic-resource / logic-skip / logic-smoke-pb / logic-social / logic-store / logic-time / logic-trade / logic-training 全部 exit=0。

---

## 7. 遗留风险 / 不确定项
- **自定数值**：材料年产（14/15/101/24）是自定公式，无客户端配置可依；银币 fallback 表是对 `CastleConfig`+`LootConfig` 的快照，若客户端配置表版本改了数值而真机 `CastleConfig`/`LootConfig` 未加载成功，会用到旧快照（真机全局配置已加载，优先走配置）。
- **`castle.lua` pay/发奖重写资源行**会丢 `lastYear/lastyearBranch` 分项（`value` 正确）；年结算会重新写入，仅影响当年丰收节展示的分项，`lastYear` 总量在下次跨年恢复。
- **`CountryConfig:getDistance` 返回值**：真机配置返回 `{countryId, distance, silver}`；若某版本缺 `distance` 或为 0，`moveCost` 返回 0 月 → 移动不耗时（保守降级，不会崩）。
- **`DATA_SILVER_MOV_MONTH_U_D(50)`**：写入 `store.datas[50]` 用 `DataRefreshSC` 推给客户端做银币直达每月一次的限制（服务端 `moveReq` 已扣银并校验余额）；客户端按钮置灰的 `isMoved` 依赖该值，若真机未生效只是按钮不置灰、服务端仍会按 `req.silver` 扣银（不会白嫖）。
- **`store.resources` 数字型旧存档**：`economy.resRow` / `part.resourceEntries` 均可兼容，年结算会把参与产出的资源升级为 table 行。
- **`user.props[USER_PROP_TIME]`**：不写进 `store.user.props`，只发 `ThingBrushPropMsgSC`；`thing.buildUserMsgSC` 登录整包用 `user.worldTime` 写 `props[254]`，两边同源，不会不一致。
