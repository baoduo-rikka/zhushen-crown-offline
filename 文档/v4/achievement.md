# 成就（7002）+ 爵位称号 离线闭环交付说明

> 负责：audit-dev　范围：只新增本模块、测试与本文档；未修改 `init.lua`、`login.lua`、`store.lua`、其他代理的 logic/测试/真机状态。
>
> 交付文件：`服务端/logic/achievement.lua`（657 行）、`测试/logic-achievement.lua`（471 行）、本文件。
>
> **一句话结论**：成就 20 项的真实配置 ID/分类/奖励组 + 离线目标评估器、Start/Take 状态机、幂等发奖和存档已完成并通过 557 项断言；爵位 `BuyTitleCS→BuyTitleSC` 真实扣费并修改角色 `ACTOR_PROP_TITLE(155)` 已完成；`SetTitleCS→SynTitleSC(1161)` 经复核是客户端**已屏蔽的佣兵团称号旧通道**，本模块只提供后端状态/测试，不能视为已实现可见的“装备/卸下”，风险见 §5。

## 1. 客户端协议真值与消费点

以下行号取自只读参考树 `E:\手游解包\诸神\诸神皇冠_反汇编\decrypted\assets\src\app`；并用 `新包_2.1.36.87091\decrypted\assets\src\app` 的明文 `.luac` 字节复核了关键屏蔽项。字段以 `测试/logic-pb-schema.json` 持久化真值为准。

### 1.1 成就（GlobalMsgID 7002，`AchievementMsg_pb`）

| 方向 | 子命令 | 线类 | 实际字段 | 客户端/服务端消费 |
|---|---|---|---|---|
| S→C | 1000 | `AchievementPartSC` | 必填嵌套 `achievement: AchievementPartDBEntity` | `RunGameState.dec:446,3292`；首次/重登全量初始化 |
| C→S | 1001 | `AchievementTakeCS` | `goal:int32` | `GameController.dec:1575-1579` 发 `eAchievementTakeCSC` |
| S→C | 1001（同号） | `AchievementTakeSC` | `goal:int32`；**无 errCode** | `RunGameState.dec:448,3310-3314` → `AchievementWnd:AchievementTakeSC` |
| C→S | 1002 | `AchievementStartCS` | `goal:int32` | `GameController.dec:1582-1586` 发 `eAchievementStartCSC` |
| S→C | 1002（同号） | `AchievementStartSC` | `goal:int32, errCode:enum` | `RunGameState.dec:449,3317-3323`；errCode!=1 只打日志并返回 |
| S→C | 1003 | `AchievementUpdateSC` | 线上实际由 `AchievementMsg_pb.AchievementPartSC()` 解码（`RunGameState.dec:449`），即与 PartSC 相同嵌套结构 | `RunGameState.dec:3300-3308`，刷新已有 AchievementPart |

重要细节：
- `AchievementPartSC.achievement` 是**必填单条消息**，不是 repeated。`DbEntity_pb.AchievementPartDBEntity` 至少含 `goals(repeated key-value){key,value}`、`curGoal`、`curGoalMonth`、`curTargets{id,status,value,targetValue}`、`goalPoint`、`finishedGoals(repeated int32)`。本模块 `buildPartSC:311-326` 逐字段构造，不直接给 composite 赋值。
- 成就状态值：`0 NONE / 1 START / 2 FINISHED / 3 RECEIVED`；`AchievementWnd.dec:330,341,384-390` 分别触发 Take/Start 和按状态绘制按钮。`2` 才可领，`3` 已领必须无按钮。
- **StartSC 没有进度/列表字段**；成功后必须另推 `AchievementUpdateSC(1003)` 才能看到状态变化。
- **TakeSC 没有错误码**：非法领取绝不能回 TakeSC 或改状态/发奖，只能回当前快照；成功顺序是 TakeSC 后 UpdateSC，再发钱/货帧。
- `eAchievementStartCSC/eAchievementTakeCSC` 是 C→S 枚举名，对应线类无 `C` 尾：`AchievementStartCS/AchievementTakeCS`。

### 1.2 爵位购买（GlobalMsgID 3007，`TradeMsg_pb`）

| 方向 | 枚举 | 值 | 字段 |
|---|---|---|---|
| C→S | `eBuyTitleCSC`（`GameController:BuyTitleCS`，`GameController.dec:840-844`） | 1005 | `BuyTitleCS{actorUid:int32,title:int32}` |
| S→C | `eBuyTitleCSC`（同号，线类 `BuyTitleSC`） | 1005 | `{errCode:enum, actorUid:int32, title:int32}` |

客户端实际消费：
- `RunGameState.dec:314,2140-2149`：先派发 `UI_WAITING`；`errCode==eErrOK` 才派发 `TITLE_BUY_SUC(ret)`，否则日志 return，不发成功事件。
- `TitleBuySureWnd.dec:64-69`：收 `TITLE_BUY_SUC` 用 `ret.title` 查 `ConstConfig:getTitle(...).name` 并关闭确认窗/选人窗。
- `TitleBuySureWnd.dec:90-97`：购买前读目标角色 `ACTOR_PROP_TITLE` 作为旧爵位、`data.title` 为新爵位；`TitleChoiceWnd.dec:62-76` 只列出 `title>=neededTitle(title-1) 且 title<data.title` 的角色，即整数爵位的**逐级升爵**。
- `TitleBuyWnd.dec:81-86` 金币显示来自 `ResourcePart:getResValue(RESOURCE_GOLD_TYPE)`；`TitleBuySureWnd.dec:99` 费用条与 `:111-116` 都消费 `data.price`。故服务端必须真实扣款并同时刷 ResourcePart 与 User 银币属性，不能只回成功。

### 1.3 `SetTitleCS` 的复核（重要限制）

- 客户端发送函数在 `GameController.dec:507-512`，真名是 `SetMercenaryTitleCS(titleId)`，发 `ThingMsg_pb.eSetTitleCS(1160)`；不是爵位装备函数。旧 `.dec` 全树未发现调用点；新 2.1.36 `.luac` 中名字仅出现在该函数定义。
- `ThingMsg_pb.SynTitleSC{titles: repeated int32}` 的消费映射 `RunGameState.dec:120` 明确被注释：`-- thingMsg[ThingMsg_pb.eSynTitleSC] = {... fun = self.SynMercenaryTitleSC} -- 暂时屏蔽`。新 2.1.36 `RunGameState.luac` 原始字节同样保留该注释（偏移约 9492）。
- `TitlePart.dec:5-31` 属于 `ComponentID.TitlePart=57`（`base/global.dec:925` 注释“佣兵团称号”），内容是从 `SynMercenaryTitleSC` 收到的 `titles`；`MercenaryWnd.dec:449-459` 显示 `getCurrTitle()`。它与读角色 `ACTOR_PROP_TITLE` 的爵位展示不是同一系统。
- 结论：**`SetTitleCS→SynTitleSC` 在现有 2.1.36 客户端是死通道，发送不会产生可见效果。** 本模块保留了后端校验/持久化和帧编码用于测试与将来版本，但这不是已验收的可见“装备/卸下”；Lead 若坚持“不支持的协议不要假回包”，应从 `M.ROUTES` 去掉最后一条并删对应假回包测试，或者明确标为实验性后端兼容。真实可玩的爵位闭环是 §2.2 的 BuyTitle。

## 2. 实现说明

### 2.1 成就

**真实配置子集**（`achievement.lua:66-123`）
- `GOALS` 20 项：分类 `1战斗 1001..1005 / 2装备 2001..2005 / 3内政 3001..3005 / 4外交 4001..4005`；每项三个真实目标 ID、展示阈值、对应 `loot` 组 `91001..94005`。`type/time/loot` 与目标 ID 来自客户端 2.1.36 `cfg/data/goal.luac` 对应表；`REWARDS` 来自 `loot.luac` 对应真实组（银币、水晶、道具 ID×数量）。
- 初始没有任何目标被标为完成/已领：`ensure(store)` 对缺失存档生成 20 项 `status=0`，不造奖励；进度由 `refresh(store)` 从当前 store 现算。

**离线进度评估器**（`:169-293`）
- 可直接由存档真值计算的键：`maxActorLevel`（角色 `CREATURE_PROP_LVL(5)`）、`building:id`（`castle.buildings[id].level`）、`buildings9`（≥9 级建筑数）、`titleAtLeast3/4`（角色爵位属性达标人数）、`titlePurchases`（成功的 BuyTitle 次数）、`prestigeMax`（`store.prestige` 最大值）。
- 其余联网玩法埋点用 `st.counters["t<真实目标ID>"]`。`M.recordEvent(store,event,delta,ctx)` 只接受这 61 个目标里的合法 ID、正整增量（`nil` 视作 1；0、负数、小数、NaN、inf 均拒绝且不改状态），递增后 `refresh`，传 `ctx` 时落脏。`M.RECORD_EVENTS` 是目标 ID→中文口径表。
- **未做自动埋点接线**：本模块不修改其他 logic；目前只有上述直接可读键和 `titlePurchases` 会随真实存档变化，`t*` 计数在没人调用 `recordEvent` 时为 0。这是透明离线规则，不是原版服务端埋点精确复刻；不能宣称“打一场仗就自动涨进度”。后续收益最高是各模块在成功事件处调用 `recordEvent`（一次事件一个或批量整数），无需改本模块状态结构。
- 规则：当前类别的下一项只有在前一项 `status>=2`（已完成或已领）才可 Start；全局同时只允许一个 `curGoal`。`refresh` 若发现活跃项三目标全达标，则 `1→2`、清 `curGoal`、追加 `finishedGoals`；奖励不会自动发，必须 Take。目标值封顶在展示 `targetValue`，进度不会超过 100% 配置值。

**请求处理与帧序**
- `achStartReq:422-459`：仅当 `req.goal` 是真实整数 ID、当前无活跃项、该项为 NONE、前序已达标才合法。合法时先置 START、`curGoal=id`、`curGoalMonth=当前世界月`、按当前 store 算 curTargets，再 `refresh`（可立刻变 FINISHED），落脏，回 `StartSC{errCode=1,goal=id}`，最后回 `UpdateSC`。非法回 `StartSC{errCode=2,goal=请求值或0}`，**不改任何持久状态**（未同步时仅先补全量 PartSC）。
- `achTakeReq:461-483`：只有 `status==2` 且在 `finishedGoals` 才合法；先 `2→3`、移出 finishedGoals、`goalPoint += 10`（透明离线分值，不参与发奖门槛）、落脏，回 `TakeSC{goal=id}`、`UpdateSC`、再发奖励。重复 Take/越序 Take/他人的 goal 都只回当前快照；因为状态已 3 且 finishedGoals 已清，双重请求第二次不再发奖。
- `grantRewards:371-412`：银/水晶写入 `user.silver/user.crystal` 和 `user.props[245/247]`，发 `ThingBrushPropsSC`（Thing 3001/sub1067，uid=user.uid，propID/intValue 等长数组）；道具为每个条目分配新 thing uid，存 `{uid,kind="goods",goodsId,count,params={}}`，调用既有 `logic.battle.buildGoodsFrames(created)` 产出真实 `CreateGoodsSC` + `PackageAddItemSC`；不猜枚举号。
- 首次相关请求（或 `onEnter` 前）`st.synced=false`：Start 合法时帧序 `PartSC(1000) → StartSC(1002,OK) → UpdateSC(1003)`；非法时 `PartSC → StartSC(err)`。已 synced 的合法 Start 仅 `StartSC → UpdateSC`。Take 合法通常 `TakeSC → UpdateSC → [ThingBrushPropsSC] → [goods帧…]`。
- 所有结构由 `logic.pbwrap` 生成并编码；测试对所有请求的每个成功/失败帧调用 encode/decode 检查。

**持久化**：`store.achievement = {version=1,goals[{id,status}×20],curGoal,curGoalMonth,curTargets,goalPoint,finishedGoals,counters,synced}`。`onEnter:337-366` 首次物化或状态/活跃项确实变化时 `store_dirty()`；重复快照不落脏。奖货物进入既有 `store.things`，重载后计数与奖励均保留。

### 2.2 爵位购买/角色头衔（真实可见路径）

- 价格 `TITLE_PRICES = {[1]=2,[2]=16,[3]=120,[4]=1000}`（离线积分，不是人民币），来源为客户端 city titleshop 配置提取；爵位名由客户端 `ConstConfig:getTitle` 查表，服务端不造文本。
- `store.titles = {version=1, owned={{id=0},{已购id...}}, current, purchases, goldSeeded}`。`owned` 是账号买过的爵位集合；`current` 是离线缓存（首个爵位成交且 current==0 时设为该爵位）；`actor.props[155]` 才是客户端爵位展示的权威值。每次新购给指定角色升到目标 title 并记 purchases。
- 金币双写：`BuyTitleWnd` 看资源 id=1；离线起始 `store.resources[1]` 不存在，首次购买由 `user.silver` 镜像建立（默认 50000），以后每次从银币余额和资源 id=1 **同时**扣 price；二者任一不足即拒绝。银币同步写 `user.props[245]`。若旧存档两者已不一致，以两者都足够为条件并保持各自减 price，不擅自覆盖旧余额。
- `buyTitleReq:574-630` 合法性：`req.actorUid` 必须是 `store.actors` 里真实存在的角色；`title∈{1,2,3,4}` 整数；该角色当前 `ACTOR_PROP_TITLE == title-1`（客户端筛选镜像）；银币与资源1≥price。任何非法（缺 actor、bad title、跳级/降级/重复购买、余额不足）回 `BuyTitleSC{errCode=2,actorUid=请求值或0,title=请求值或0}`，**不扣费、不改角色/拥有表、不发成功事件**。
- 成功帧序（`:616-629`）：
  1. `Trade 3007/1005 BuyTitleSC{errCode=1,actorUid,title}`（首帧，触发 `TITLE_BUY_SUC` 关闭弹窗/提示）；
  2. `Thing 3001/eBrushPropSC(1005) ThingBrushPropMsgSC{uid=actorUid,propID=155,valueType=0,intValue=title}`（角色爵位/外观权威属性即时更新）；
  3. `Thing 3001/eBrushPropsSC(1067) ThingBrushPropsMsgSC{uid=user.uid,propID={245},intValue={新余额}}`（顶栏银币）；
  4. 若既有 `logic.part.resourceEntries/buildResourcePartSC` 可调用，`Thing/eResourcePartSC(1042)` 整表资源条（含金币 id1 与经验等），与 `TitleBuyWnd:updateGold` 对应；
  5. **实验性/当前客户端忽略**：`Thing 3001/eSynTitleSC(1161) SynTitleSC{titles={current或空}}`，仅服务端缓存编码，不应当作为可见性证据。
- 写入 `store.titles`、角色 props、银币/资源、`achievement`（titlePurchases/titleAtLeast* 进度），成功后 `markDirty(ctx)`。`refresh` 可能把活跃外交成就直接变待领。
- 客户端外观边界：可验证的是角色属性/升爵弹窗/成功提示所需字段；爵位图标在角色模型上的即时重绘依赖 `ThingFactory:ThingBrushProp` 既有逻辑，未做真机确认。`SynTitleSC` 被屏蔽，不得声称佣兵团称号或“装备/卸下”可见。

### 2.3 `SetTitleCS` 后端实验接口（不作为可见功能验收）

- `setTitleReq:632-648` 解码 `ThingMsg_pb.SetTitleCS{titleId}`；合法域 `0..4` 整数，0=卸下，1..4 必须已在 `store.titles.owned`。合法变化才改 `store.titles.current`、`refresh`、落脏；非法不改。始终（包括非法）只回 `Thing 3001/1161 SynTitleSC{titles={current>0 then current else 空}}`，没有 errCode；这是协议原样，所以非法请求只能从“状态未变+当前快照”观察。
- 该接口语义是**账号内爵位展示缓存**的离线模拟，不是客户端原设计的佣兵团称号字符串列表；当前 2.1.36 不消费该帧。不具备 buy→equip→unequip 的客户端可见闭环；若要严格禁用死协议，Lead 删除 `M.ROUTES` 第4条即可，BuyTitle 与成就均不依赖它。

## 3. 集成接线（Lead 实施）

### 3.1 已就位/无需再补

- 当前 `服务端/logic/init.lua:364-367` 已列 `"logic.achievement"`；真实 `require("logic.init")` 测试打印 `[ROUTES] 已合并 logic.achievement 路由 4 条`。注册入口是 `achievement.lua:650-655 M.ROUTES`：成就 7002/1002 Start、7002/1001 Take、Trade3007/1005 BuyTitle、Thing3001/1160 SetTitle。
- `decodeOwnReq:565-572` 已做真实路由容错：`protocol.router` 对未登记的请求枚举可能传 `req=nil`，但 `ctx.raw` 是原始 bytes；仅当 handler 入参非 table 时按确知类名 `pbwrap.decode(ctx.raw)`。所以当前即使不改 init，真实 wire 的 Start、BuyTitle、SetTitle 均解码成功；[11] 断言通过。建议仍在 init 的 `CLASS_OVERRIDE` 登记（若尚未有）：
  `TradeMsg_pb.eBuyTitleCSC = "BuyTitleCS"`；`ThingMsg_pb.eSetTitleCS = "SetTitleCS"`。这只是移除兼容兜底触发，不改变协议。

### 3.2 进游戏后推进 Progression（尚未接线，仅惰性请求可用）

成就窗口打开只读 Part；如需“一进游戏成就页就有真实目标列表”，Lead 在 `init.lua` 的 `handleFrame` 中新增调用。不要挂在首帧/首拍心跳（`init.lua:464-476` 已注明会丢帧）；用已有可靠条件 `isMap or 第二拍起心跳`。另须每次**新登录**都重推，不能只判持久化 `st.synced`（它会随存档 true）。

最小推荐补丁（示意，两处都在 init/login，audit-dev 未改）：
```lua
-- login.lua loginGameReq，现有 ctx.store.pending.loginInFlight = true 之后
ctx.store.pending.achPushed = nil           -- 新会话重新允许可靠时机推一次

-- init.lua handleFrame，现有 isHeart 推进块结束之后、第515行 wantFlush 附近
local wantFlushAch = isMap or (p and isHeart and (p.heartbeats or 0) >= 2)
if wantFlushAch and ctx.store and not (ctx.store.pending and ctx.store.pending.achPushed) then
    local okA, ach = pcall(require, "logic.achievement")
    if okA and type(ach) == "table" and type(ach.onEnter) == "function" then
        local proxy = { role="game", store=ctx.store, store_dirty=ctx.store_dirty,
            respond=function(cmd, sub, msg)
                if msg ~= nil then frames[#frames+1] = { cmdID=cmd, subID=sub, data=pbwrap.encode(msg) } end
            end }
        local okE, err = pcall(ach.onEnter, proxy, ctx.store)
        if okE then
            ctx.store.pending = ctx.store.pending or {}; ctx.store.pending.achPushed = true
            if ctx.store_dirty then ctx.store_dirty() end
        else print("[ACHDBG] onEnter 失败: " .. tostring(err)) end
    end
end
```
- `onEnter(ctx,store)` 接受带 respond/store_dirty 的 proxy 或只传 store 做纯重算；首次物化/真实状态变化才碰 store_dirty；帧为 `AchievementPartSC 7002/1000`，opcode 与登录批次已错开。`handleFrame` 返回前会统一编码所有 `frames`。
- 若想不新增 `achPushed` 会话字段，也可每拍重推 PartSC（幂等但费流量）；不推荐。不要采用“只在首帧调用一次”或把 pending 标在磁盘里永不复位。
- 即使不接此钩子：首次点 Start/Take 的 handler 会先补 PartSC；但**只打开成就窗不发 CS 的客户端不会拿到 PartDB**，所以真机完整体验仍建议接 3.2。

## 4. 验证记录

环境：Windows PowerShell，仓库已有 `测试/logic-run.ps1`，LuaJIT 2.1；未操作模拟器/在线服务/git。

本模块命令：
```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File 'E:\手游解包\诸神\离线改造\测试\logic-run.ps1' -Filter achievement
```
实测末行：`logic-achievement: 557 passed, 0 failed`，`PASS logic-achievement.lua (exit=0)`，`ALL PASS: 1 script(s)`；真实路由输出 `[ROUTES] 已合并 logic.achievement 路由 4 条`。

覆盖分节：
1. 首次 PartSC/UpdateSC shape：必填嵌套/20项/目标数组、初始无完成无奖励、惰性 ensure、全帧可 encode；
2. Start 合法/非法与首请求先补 PartSC 的帧序、错误码、不伪造奖励；
3. 直接真值进度与 recordEvent 更新、达标 `START→FINISHED`、curTargets/finishedGoals、奖励不自动发、存档重载；
4. Take 非法不帧不改；合法一次成功；重复/伪造请求不再发奖；银/水晶扣加与道具入库、幂等、所有 SC encode；
5. 全部 20 项配置/奖励组质量、三目标、类型/阈值/展示值、Part/Update/Start/Take 全部编解码；
6. 真实 BuyTitle 1..4 价格、角色存在/逐级、银币镜像与资源1同时扣、成功通知首帧、角色 prop155、银币 brush、资源整表、仅当前实验称号缓存；
7. actor 不存在、title=0/5/小数、跳级、余额或资源不足、重购均不改任何状态且仅回错误 SC；
8. SetTitleCS 后端 0..4、未拥有/非法 id/小数不改状态、幂等装配/卸下、SynTitleSC shape；**此节只证明服务端与编码，不证明客户端显示**；
9. 路由元数据/真实枚举/已合并；不把旧盾牌外部称号当本协议；
10. onEnter 首次脏、重复不脏、进度跨状态脏、recordEvent 非正/非整数拒绝、持久化恢复；
11. 真实 `logic.init.handleFrameRaw` 原始 bytes 分发 Start / BuyTitle / SetTitle，核对解码后产出帧与真值。

全量回归：`powershell ... -File '...\测试\logic-run.ps1'` 当时结果 **23 PASS / 1 FAIL**；本模块 PASS。唯一 FAIL 是其他代理的 `测试/logic-v4-wire.lua:61-70`：
- 该测试 `store_mod.newGame()` 后直接请求 `BuyTitleCS{actorUid=101,title=1}` 并期望 ≥5 帧；但 `服务端/data/store.lua:227-254` 的 `newGame()` 明确 `actors={}`、默认起步银币 50000；没有 uid101 角色。
- 本模块因此按契约回 `BuyTitleSC{errCode=2}` 一帧且不扣费（正是非法参数保护）；不是路由未解码/回包缺失。测试诊断 `bf=table n=1` 即此失败帧。
- 修复应属于测试夹具：在调用前种入 `s.actors[101]={uid=101,props={[155]=0}}`（并让 user/resource1≥价格，例如 `require("logic.thing").ensureUser(s)`；若需 starter 可复用本测试 `newStore()` 的初始角色），不能为过测试放宽不存在角色仍发奖。本模块未修改该测试。
- 同一测试此前暴露的真实路由 `req=nil` 问题已由 `decodeOwnReq` 修复；本模块自己的 [11] 已验证真实原始帧。

## 5. 已发现风险、限制与未完成项（请 Lead 决策）

1. **最高协议风险 — `SetTitleCS/SynTitleSC` 在 2.1.36 被客户端屏蔽**（证据 §1.3）。当前模块会发该帧，测试也只验证编码/后端。若真机目标是“称号页可见装备/卸下”，这部分**未达成**；建议明确从玩法验收剔除或停用该死路由，不要把本模块现有 `SynTitleCS` 测试算作真机功能。真正可见的完成项是成就列表/领奖 + BuyTitle 真实升爵及角色属性更新。
2. **成就进度大多需埋点接线**：只有角色等级/建筑等级/9级建筑数/爵位购买次数/角色爵位人数/声望最大值的部分目标自动读取真实存档；其余 `t*` 计数需其他模块调用 `recordEvent`，否则始终 0，用户会看到“目标未涨”。这是可接受透明的离线规则，但不是原版全自动。`recordEvent` 目前为公共函数无并发/重复请求去重保护，调用方须只在真实成功事件记一次；负数/0拒绝。
3. **离线规则非原版数值**：目标中文口径/阈值/奖励组来自真实表；完成条件的具体事件定义、`goalPoint += 10`、爵位以银币镜像“金币”、爵位价格表均是离线约定；原版服务端埋点与货币经济不在解包中，不能称逐字节复刻。
4. **金币双账**：`store.resources[1]` 与 `user.silver` 同加同减；若旧存档资源1存在且与银币不同，校验要求两者都够并各自扣 price。其他系统若只改银币不刷资源1会造成余额显示不同步；建议后续统一一个金币账户入口或确保所有货币发放同时维护二者。ResourcePart 推送依赖既有 `part.resourceEntries/buildResourcePartSC`，若运行时它们改签名则会被 pcall 跳过（银币 brush 仍在，金币图标可能不刷新）。
5. **`st.synced` 持久化**：被存进成就 DB，重登后仍 true；`onEnter` 自己总是会重推 PartSC，但若 Lead 仅在 `not st.synced` 条件调用就会漏推新会话首帧，客户端成就窗可能读不到 Part。必须按 §3.2 每会话可靠时机调用或另在登录重置 synced。若首拍心跳发送被丢，惰性请求可能相信 synced 而不补 Part；故必须用 `heartbeats>=2 或 isMap`，不能用首帧。
6. **奖励落库与帧生成**：奖励道具在调用 `buildGoodsFrames` 前已写入 `store.things`；若该函数运行时报错或返回不完整，存档已有货而客户端可能没收到对应创建帧，重登登录补发是否覆盖这些道具取决于现有 login/thing 的同步策略，本次未做真机/全链路重登验证。现金 brush 的 `user.uid` 若未分配可能为0；正常登录 `thing.ensureUser` 已分配，单测 fixture 也覆盖。发奖无独立幂等键，靠存档 `status=3`；如果在 markDirty 之后发奖前崩溃，奖励表为全有/全无需事务性考虑（当前纯 Lua 单线程顺序执行，正常路径一致）。
7. **未做真机验收/未操作模拟器**：客户端字段消费仅源码核对 + pb 编解码 + 真实 logic router 单测；没有真机截图、adb 点击日志、打包。建议 Lead 打真机确认：成就窗首次打开有 20 项；Start 后 UpdateSC 出现进行/可领；Take 后只领一次且道具包/顶栏金币变化；爵位页选角色购买后属性 prop155 与资源条更新；以及明确观察 SynTitleSC 是否被忽略以验证风险1。
8. **`RECORD_EVENTS` 标签是离线口径**：目标 ID 与阈值/奖励真实，但中文标签为人工归纳，可用于文档/后续埋点，不保证与原客户端任务字符串逐字一致。

## 6. 给 Lead 的收尾清单

- 保留并集成：`服务端/logic/achievement.lua`（已在 init modules，4 条路由已自动合并）、`测试/logic-achievement.lua`（557 pass）。
- 做：在 `init.lua` 可靠补发时机接 `achievement.onEnter`（§3.2）；可选 `CLASS_OVERRIDE` 两项。
- 修其他测试夹具：`测试/logic-v4-wire.lua` 的 `newGame()` 无 actor101，种入角色/余额后再断言成功 ≥5 帧；这不是业务代码缺陷。
- 决策：是否保留 `SetTitleCS` 实验后端路由；若保留，文档/真机验收不得宣称称号装备可见。若要求“不支持的协议不要假回包”，去掉 `M.ROUTES` 该项及自己测试的 [8]/[11] SetTitle 部分即可，不影响成就与爵位购买。
- 后续收益排序：各真实成功事件调用 `recordEvent` → 真机验收成就/爵位 → 再评估是否重做可见的爵位换装（客户端没有可用 `SetTitleCS` 通道，可能需要真实 UI 里其他已启用协议，不能凭旧枚举猜）。
