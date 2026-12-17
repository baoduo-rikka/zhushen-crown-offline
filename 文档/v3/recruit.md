# recruit · 酒馆招募 / 水晶招募 / 解雇（离线版 v3）

- 模块文件：`服务端/logic/recruit.lua`（新写，约 21 KB）
- 路由文件：`服务端/logic/init.lua`（`logic.recruit` 经 `M.ROUTES` 自动合并）
- 单测：`测试/logic-recruit.lua`（57 断言，全量 16 脚本 PASS）
- 作者：Lead（原 recruit-dev 未产出，Lead 亲写）

## 1. 协议依托（客户端 `新包_2.1.36.87091\decrypted\assets\src\app\`）

| 协议 | 方向 | 依据 |
|---|---|---|
| `RecruitOpenCS{cityId, update}` → `RecruitOpenSC{errCode, errDescription, cityId, heros[]}` | C→S→C | `net\RunGameState.luac:190,1624-1652`；`net\pb_lua\RecruitMsg_pb.luac` |
| `RecruitSelectCS{useCrystal, idx}` → 先跑 `CreateActorSC` + `GetDescentSC` + `ActorPartSC`，最后 `RecruitSelectSC{errCode, errDescription, uid}` | C→S→C | `net\RunGameState.luac:191,1654-1662`；`windows\city\RecruitWnd.luac`、`windows\city\RecruitSureWnd.luac` |
| `LaidOffActorCS{actorUid}` → `ThingBrushPropsMsgSC`（单 actor 属性） + `ActorPartSC{op=REMOVE}` + `LaidOffActorSC` | C→S→C | `net\RunGameState.luac:193,1675-1682` |
| `MakeChildCS{maleUid, femaleUid}` → `MakeChildSC{errCode, errDescription, childUid}` | C→S→C | `net\RunGameState.luac:192,1663-1672`；离线版不开放，固定回 `eOperationWrong` |

客户端事实（写代码前已核对，**不要凭感觉改**）：

1. `RunGameState.dec:1624-1652` 处理 `RecruitOpenSC` 时把 `RecruitActor.age`（单位 **月**）除以 12 存成年，
   且 **把 `actor.id` 直接取成列表项 `v.idx`** —— 所以 `idx` 必须是 `1..N` 连续小整数，每次列表重排都从 1 编号（`RecruitWnd:updateItem` 里 `sureBtn:setTag(v.id)`）。
2. `RecruitWnd` 只渲染 `canRecruit` 为真的项；`cost` 是银币价，银币不够时按钮置灰（`dataPart` 的 `USER_PROP_SILVER >= v.cost`）。
3. 水晶招募：按钮只看两件事——`dataPart:getValue(42) > 0`（`DataPropID.DATA_CRYSTAL_RECRUIT_NUM_U_D = 42`）
   且 `UIRewardHelper.checkCostEnough(...)`；点击固定发 `RecruitSelectCS{useCrystal=true, idx=0}`。
   改完 `datas[42]` 必须补发 `DataRefreshSC`，否则客户端还拿着旧值。
4. `RecruitSelectSC` 成功后客户端立刻 `GameApp.thingTable_:getThing(ret.uid)` → 打开 `RecruitSureWnd` 读 sex/age/lvl/occup/属性，
   所以**必须先发 `CreateActorSC` + `GetDescentSC`**，再回 `RecruitSelectSC`（顺序不能反）。
5. 解雇：客户端 `LaidOffActorSC` 处理器只把成功分支的注视移除（不删 thing），服务端必须自己补两帧：
   `ActorPartSC{op=REMOVE}` + `ACTOR_PROP_CAREER_STATUS = 8 (eLaidOff)` 的属性刷新（`RecruitSureWnd:onEvent` 收掉后关界面）。
6. 属性刷新走法：单个 actor 的多属性用 `ThingBrushPropsMsgSC{uid, propID[], intValue[]}`；
   User 的单个属性（银币/水晶/时间）用 `ThingBrushPropMsgSC{uid, propID, valueType=0, intValue}`。

## 2. 行为规则

- **英雄池**：`M.HERO_SLOTS = 6`；每次开列表时 `ensureDaily` 检查 `worldTime` 是否换月，
  换月则清空池子并重置每日水晶次数（`datas[42] = 50`）。池子只存**未招募**英雄，`idx` 在 `buildOpenSC` 时按 `1..N` 重排。
- **抽英雄**：Park-Miller LCG，种子 = 账号 uid × 100003 × 世界时间 …（同一账号 + 同一月 + 同一 cityId → 同一批英雄，离线版不持久化随机种子）。
  职业从 `M.JOBS = {30, 33, 100, 200, 300, 400}` 里选，等级/年龄/六维（str/dex/agi/vit/per/wil）在区间内随机，
  血统（`GetDescentSC`）用 `fillDescent` 拼出一个非空 `partId` 的 descent 列表。
- **银币招募**：`cost` 每项 `M.SILVER_BASE = 120` 起，按 level/属性加成；扣 `USER_PROP_SILVER` → 刷属性帧 →
  抽走的项从 `heroes` 移除 → 建角色（在 `store.actors`，`CAREER_STATUS = 4` 可入队，`BORN_MONTH` 记当前 worldTime）→
  帧序 `CreateActorSC → GetDescentSC → ActorPartSC(ADD) → RecruitSelectSC{uid}`。
- **水晶招募**：`useCrystal=true`，`idx` 必须为 0；扣 `M.CRYSTAL_COST = 100` 水晶 + `datas[42] -= 1`（当日限 50）→ 补 `DataRefreshSC` → 复用建角色流程。
- **解雇**：`LaidOffActorCS{actorUid}` → 角色 `CAREER_STATUS` 置 8(eLaidOff) 并从 `store.actors` 移除 →
  推 `ThingBrushPropsMsgSC` + `ActorPartSC(op=2 REMOVE)` + `LaidOffActorSC(eErrOK)`；主角（`store.role.uid`）不能解雇；
  对不存在/已解雇的 uid 回错误码；若该 uid 不在角色表里，不重复扣刷新帧。
- **生育**：`MakeChildCS` 固定回 `MakeChildSC{errCode=eOperationWrong, errDescription="离线版不开放生育", childUid=0}`。

## 3. 存档结构

```lua
store.recruit = {
    cityId = 1,      -- 当前酒馆所在城
    day    = 25,     -- 生成这批英雄时的 worldTime（月）；换月自动重掷
    heroes = { { name, sex, job, level, ageMonths, cost, titleId,
                 stats = {str,dex,agi,vit,per,wil}, partIds = {}, giveWeights = {} }, ... },
}
store.datas[42] = 每日水晶招募剩余次数（上限 50，换月重置）
```

`M.ensure(store)` 对旧存档（无 `store.recruit`）向后兼容，缺字段用默认值补。

## 4. 集成清单（Lead 已做完）

- `const.lua`：`M.pb.Recruit = pbwrap.mod("RecruitMsg_pb")`；`M.cmd.RECRUIT = M.pb.Global.eRecruitMsg` (3004)；
  补 `M.OPERATE = {ADD=1, REMOVE=2, UPDATE=0}`（`app/base/global.dec`）、`M.CAREER = {…}`（`ActorCareerStatus`, `global.dec:1325-1340`）。
- `init.lua:55-57` 登记 `[C.cmd.RECRUIT] = { mod="RecruitMsg_pb", tbl=C.pb.Recruit }`；
  枚举名去 e 后与消息类名一致，**无需 CLASS_OVERRIDE**；
  `init.lua:311-336` 自动合并 `logic.recruit` 与 `logic.task` 的 `M.ROUTES`（pcall 容错，缺模块只打印不崩，重复路由跳过）。
- `login.lua:414-416` 登录后 `pcall(require("logic.world").catchUp(store, nil))` 做离线时间补结算（调用 `castle.onTimeAdvanced`）。
- `login.lua:235-236` 登录后重放 `pending.goodsPending`（战斗掉落入包）。
- 路由表（`recruit.lua` 末尾 `M.ROUTES`）：RecruitOpenCS / RecruitSelectCS / MakeChildCS / LaidOffActorCS 四条，全部由 init 合并。

## 5. 测试

`测试/logic-recruit.lua` 57 断言，覆盖：

1. `RecruitOpenCS → RecruitOpenSC`：cityId 回显、heros 数、idx 连续 `1..N`、age 单位为月、descent.partId 非空、cost > 0；
2. 银币招募：先扣银币 + 刷 `USER_PROP_SILVER`；**帧序必须是 `CreateActorSC → GetDescentSC → ActorPartSC(ADD) → RecruitSelectSC`**；
   新角色进 `store.actors`、`CAREER_STATUS=4`、`BORN_MONTH` 正确、派生属性与六维一致、uid 一致；
3. 抽走的英雄从池里消失，再开列表 idx 重排 `1..N`；
4. 银币不足 → `eErrNotEnoughSilver` 且不建角色不扣钱；idx 越界 → `eErrNullObject`；
5. 水晶招募：扣 100 水晶、`datas[42] - 1`、补 `DataRefreshSC`、成功建角色；次数 0 失败；水晶不足失败；
6. `LaidOffActorCS`：`CAREER_STATUS→8` + 刷属性帧 + `ActorPartSC(op=2)` + `LaidOffActorSC(eErrOK)`；主角不能解雇；重复解雇失败；
7. `MakeChildCS → MakeChildSC(eOperationWrong, childUid=0)`；
8. 路由合并进 `init.ROUTES` 检查；
9. 换月自动重掷 + `datas[42]` 重置。

## 6. 已知限制

- 客户端 `RecruitWnd` 里「招募预览」的具体价格显示取自 `LootConfig`，离线版 `M.CRYSTAL_COST=100` 固定，可能与线上配置不一致（客户端只显示，不校验）。
- 招募出的英雄装备/外观 `partIds` 用简单随机占位，不保证与线上立绘完全一致；后续若要做外观保真，改 `partSet()` 即可。
- `MakeChildCS` 打开（生育/婚姻）未实现，固定报错；主界面家族页签如需可玩，需另起模块。
- 换月重掷只在下一次 `RecruitOpenCS` 时触发（不是月推进时立即刷），客户端此时才打开酒馆窗口，行为一致。
