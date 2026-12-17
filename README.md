# 诸神皇冠 · 离线单机化改造

> **非官方项目 · 仅供个人学习研究 · 严禁贩卖 · 严禁搭建私服**

本项目把《诸神皇冠》（Android，`com.lms.knight`，`2.1.36.87091`）的联网服务端逻辑，用**纯 Lua** 在游戏进程内重新实现成一个**离线单机服务端**，并附带客户端补丁、重打包脚本与逆向分析文档。

**本项目与《诸神皇冠》的开发者、发行商、运营方及任何官方渠道没有任何关联，未获其授权、认可或支持。** 游戏本体、美术、音频、文本、配置、商标等全部知识产权归原权利人所有。**本仓库不包含**游戏 APK、解密后的游戏脚本、游戏配置/素材，也不提供任何游戏下载或在线服务。完整声明见 [DISCLAIMER.md](DISCLAIMER.md)，使用许可见 [LICENSE](LICENSE)。

> [!WARNING]
> **使用限制（摘要）**
> 1. 仅限**个人、非商业、离线单机**的学习/研究/保存用途；
> 2. **禁止贩卖**：不得出售、出租、付费分发、付费安装、付费教程、会员群收费或广告变现本项目及其衍生品；
> 3. **禁止私服**：不得把本项目（含衍生品）部署、运营、托管为面向他人的服务器、联机服务或“私服”（公开/半公开、免费/收费、公网/内网均包括）；
> 4. 请自备通过合法渠道取得的游戏安装包与解密环境；因使用本项目产生的一切后果由使用者自行承担；
> 5. 如权利人认为内容不当，请通过 Issue 联系，会立即下架相关内容。

---

## 目录

- [项目是什么](#项目是什么)
- [当前进度（v7 · 2026-12-17）](#当前进度v7--2026-12-17)
- [已实现 / 未实现边界](#已实现--未实现边界)
- [仓库结构](#仓库结构)
- [快速开始（自备游戏包）](#快速开始自备游戏包)
- [技术要点](#技术要点)
- [文档导航](#文档导航)
- [许可与使用限制](#许可与使用限制)

---

## 项目是什么

- **目标版本**：`com.lms.knight`，`versionName 2.1.36.87091` / `versionCode 87091`（旧包 `2.1.36.83375` 也可作为参考/兼容基座）。
- **方案**：**进程内本地服务端**，不是本地 TCP 端口、更不是在线的私服。
  - 客户端补丁 `Offline.lua` 在 `Loader:onEnterGame()` 前后做唯一挂接，替换 `Controller.connect` 为 `LocalSocket`。
  - 客户端的 `GameController:sendMessage` 发出的 `[cmdID:int16 LE][subID:int16 LE][protobuf]` 裸帧直接交给同进程的 `offline.Server`，经 `protocol/router` 分发到 `logic/*` 处理器。
  - 服务端直接复用客户端的 protobuf 描述符与编解码模块、以及客户端配置表；状态写在 `offline_save.json`。
- **为什么用纯 Lua**：游戏运行时是 LuaJIT 2.1，客户端脚本是明文 Lua（自定义头 `bnqstXXX` + XXTEA 加密，解密后是源码不是字节码）。`luaL_loadbuffer` 同时接受源码与字节码，并专门处理 UTF-8 BOM，因此可以用明文 `.lua` 覆盖 `.luac`，不需要改 `.so`。
- **打包**：`打包/build_stage.py` 生成 staging，`打包/pack_offline_apk.py` 对原 APK 做 **zip 级外科手术**（只替换 Lua、注入离线模块与 boot 钩子、删旧签名并重签；其余条目逐字节直拷），不重新编码 `resources.arsc`/`AndroidManifest.xml`。

---

## 当前进度（v7 · 2026-12-17）

**一句话：离线可玩的闭环已经基本跑通 —— 从登录建角进入主界面，到主线、训练所、战斗、成长、商店、铁匠铺、婚配生育、成就、炼金、竞技场、神殿、庄园都已实现并可玩；纯在线玩法与少数边缘系统保持未实现。**

| 指标 | 当前值 |
|---|---|
| 全量测试 | `测试/logic-run.ps1` → **37 个脚本 ALL PASS**（4000+ 条断言，0 FAIL） |
| 服务端规模 | 29 个 logic 模块 + `protocol`(5) + `data`(1) + `core`(1)，共 36 个 Lua 文件、约 2.5 万行 |
| 本轮新增（v6/v7） | `arena` `alchemy` `workskill` `services` `temple` `manor` 等模块；婚配扩展、成长精英、成就埋点、生育与商店修复 |
| 最新本地构建 APK（**不在仓库内**） | 1,054,284,781 字节，SHA-256 `ef949b00745312db32caa79cb3a9f66509ef7203c6b231de4f641c317ea2a2de`，23 项打包校验 + 2 项预检 PASS |
| 真机验证 | 作者本地 MuMu 安卓模拟器手工走通主要闭环（登录、主线、训练所、战斗/竞技场、婚配生育、成就、商店兑换、炼金、工坊、神殿、庄园等）；**没有 CI**，各模块文档分别注明了验证范围 |

> 最新构建的 APK 只存在于作者本地，**仓库不提供 APK 下载**；如需可按照 [打包说明](打包/打包说明.md) 用你自己的正版包自行构建。

### 里程碑时间线

| 时间 | 里程碑 | 内容 |
|---|---|---|
| 2026-10-08 | M1 登录 | 登录握手 → 服务器列表 → 登录游戏服 → 建角色 → 复登 → 心跳；纯 LuaJIT 单测环境与 `pb` C 模块纯 Lua shim（216 断言） |
| 2026-12-10 前后 | 主界面/地图/任务/邮件/商店/背包/训练所 | 主线任务与章节解锁、地图移动/休息、训练所三页、商店/背包/装备、邮件、世界时间与年度结算 |
| 2026-12-15 | v3 可玩闭环 | 时间推进/年度结算、训练所结算、战斗真实奖励、酒馆招募/解雇、主线任务；18 个测试脚本 ALL PASS |
| 2026-12-16 | v4 模块化 | 成就/爵位、婚配/生育/血统继承、角色成长（转职/技能）、邮件系统、商店/背包/装备、`audit` 审计报告；固定「协议依据 / 未实现边界」文档 |
| 2026-12-17 | v6 | 竞技场、炼金、铁匠铺（强化/改造/打造/附魔/符文）、角色服务（理发/治疗/退休）、成就业务埋点、高阶成长与精英职阶、婚配扩展（批量相亲/七夕/挽留槽）；生育与商店兑换修复 |
| 2026-12-17 | v7 | 神殿/先祖/神血（基础子集）、庄园/食品加工厂/工坊配方；37 个测试脚本 ALL PASS；最新 APK 25 项校验 PASS |

更细的逐版本记录、字段依据与踩坑见 [服务端/logic/实现笔记.md](服务端/logic/实现笔记.md) 与 [STATUS.md](STATUS.md)。

---

## 已实现 / 未实现边界

### 已实现（按玩法域）

| 领域 | 相关模块 | 状态 | 说明 |
|---|---|---|---|
| 登录 / 建角 / 存档 / 世界时间 | `login` `thing` `part` `world` `economy` `data/store` | ✅ | 登录握手、随机角色、血统、复登、心跳、JSON 存档、按月推进时间与年度结算 |
| 主线任务 / 章节解锁 | `task` `world` | ✅ | 接取 / 提交 / 放弃 / 详情槽位、章节解锁、任务推进 |
| 训练所 / 学校 / 历练 / 传授 | `castle` `economy` | ✅ | 教师/学生编组、历练出发与到期结算、跨年结算、三页数据推送 |
| 战斗 | `battle` | ◐ | **v1 自动判定 + 真实结算**：奖励按配置优先 + 保底，经验/升级/掉落入包、幂等；尚未实现逐回合移动/技能/AI 推演 |
| 角色成长 | `growth` | ✅ | 转职（含 73 个 v6 职业与精英 `9xxx`）、技能学习/升级/装配、训练倾向、精英额外属性方向 |
| 背包 / 装备 / 丹药 | `inventory` `shopcfg` | ✅ | 装备实例、穿戴/替换/卸下、属性刷新、丹药消耗与状态续期 |
| 商店 | `trade` `shopcfg` | ◐ | 打开/购买：`type=0` 装备、`type=1` 资源/丹药、`type=2` 资源兑换；`type=3..7`（SKU/活动等）不支持并拒绝 |
| 铁匠铺 | `workskill` | ◐ | 强化、改造、洗练、回炉、返还、分解、打造、附魔/符文、解锁/配方；**符文合成升级规则为离线近似** |
| 酒馆招募 / 解雇 | `recruit` | ✅ | 银币/水晶招募、候选、解雇 |
| 婚配 / 生育 / 家族 | `marriage` | ✅ | 相亲 → 情书 → 婚礼 → 怀孕 → 生产 → 继承/改名/关系；批量相亲、七夕/相亲节、被拒挽留、槽位；**领养/离婚/逃婚/宴会未实现** |
| 邮件 / 社交 | `social` | ◐ | 邮件列表/领取（**仅银币、水晶附件**）、排行榜、服务器时间 |
| 成就 / 爵位 | `achievement` | ✅ | 20 项成就 / 60 个明细目标，已接任务、建筑升级、历练、战斗、兑换、完婚、高级职业等埋点；未实现玩法对应的目标保持 0 |
| 炼金 | `alchemy` | ✅ | 配方提交、真实扣料、按配置概率逐批产出/失败、可选箱；带种子 |
| 竞技场 | `arena` | ✅（离线） | 城市竞技场开窗、等级/声望、报名扣费、**3 回合离线战斗**、奖励与积分持久化；无在线匹配/排行/赛季结算 |
| 角色服务 | `services` | ✅ | 理发师换装/解锁、治疗、退休 |
| 神殿 / 先祖 / 神血 | `temple` | ◐ | 神像建设/删除/突破/换图、先祖槽位/添加/移除/庇佑绑定、基础神血开启/自动等级/供奉/自动开关；**节日祈愿、神血觉醒/注入/神迹装备未实现** |
| 庄园 / 食品加工厂 | `manor` | ✅ | 开窗、建造/升级、特产切换、传送点、减产、工人编组、月度产出、工坊配方（月产/一次性） |
| 佣兵团 | `mercenary` | ✅ | 改名 / 换旗 / 解锁 |

### 尚未实现 / 已知边界（如实列出）

- **在线玩法类**：在线 PVP 匹配、排行榜/赛季结算发奖、公会、好友/聊天、充值/SKU/活动商店（`type=3..7`）、抽卡等 —— 单机离线定位，不做。
- **普通战斗**：`battle.lua` 仍是 v1「自动判定 + 结算」；完整的逐回合移动/攻击/技能/命中/伤害/反击/死亡/AI 未实现（施工图见实现笔记 §13）。竞技场是独立的 3 回合简化离线战斗。
- **婚配**：领养、离婚、逃婚、宴会相亲 `Banquet*`、`TeachSelectMate`、`ChildJoinTeam`、`GotChildSC` 未实现；情书失败/被拒默认可选开启（默认固定成功）。
- **神血**：神血觉醒/注入/神迹装备、节日 `WishCS` 未实现；特殊神祇剧情门槛不伪造。
- **邮件**：仅支持 `rewardType=2` 银币、`rewardType=3` 水晶附件；带 `loots`（物品）或其它类型的邮件整批拒绝领取。
- **成就**：未实现玩法（神像/竞技/诸神试炼/炼金之外的若干后续目标等）对应的明细目标保持 0，不伪造进度；`20041` 的客户端 `targetLib.num=10` 与文案「12 个」冲突时按文案 12 保留。
- **商店**：声望商店等级门槛、`type=3..7` 商店等未完整支持（见 [生育与商店修复](文档/v6/生育与商店修复.md)）；部分商品类型拒绝时回空 `goods`。
- **离线近似**：部分数值/概率/结算规则为离线重定（如附魔/符文合成升级、训练所加成、战斗奖励保底等），各模块文档标有「近似」字样；不保证与原版服务端逐位一致。
- **未做真机验收的项**：部分 v4 文档写明只做过源码核对 + 纯 LuaJIT 单测；后续版本已逐步在作者本地模拟器验证，但仓库没有自动化真机测试。
- **表现层噪音**：真机日志仍有 `SkeletonRenderer` 无效 cobj 等渲染警告（被 `pcall` 吞掉），不影响离线自动结算。
- **历史文档**：`文档/v4/audit*.md` 是当时的只读审计快照，其中很多「未实现」已在 v6/v7 补齐；**最新状态以本 README 与 [实现笔记](服务端/logic/实现笔记.md) §15–18 为准**。

---

## 仓库结构

```text
.
├─ README.md                     # 本文件
├─ STATUS.md                     # 进度快照与验证记录
├─ DISCLAIMER.md                 # 叠甲 / 免责声明（完整版）
├─ LICENSE                       # 非商业 + 禁止私服许可
├─ 服务端/                       # 离线服务端（纯 Lua）
│  ├─ core/server.lua            #  进程内 LocalSocket 适配与入口
│  ├─ protocol/                  #  组帧 / ByteArray / protobuf 封装 / router / classmap
│  ├─ logic/                     #  29 个业务模块 + 实现笔记.md
│  └─ data/store.lua             #  JSON 存档与迁移
├─ 客户端补丁/src/offline/Offline.lua   # 客户端唯一挂接点补丁（boot / connect / 兼容修复）
├─ 文档/                         # 架构契约、v3/v4/v6 设计与协议依据
├─ 测试/                         # 37 个 LuaJIT 脚本 + runner + pb schema + 工具
├─ 打包/                         # build_stage.py / pack_offline_apk.py / build_dev_apk.py
│                                #  + luac_crypto.py / prepare_new_version.py / 打包说明.md
└─ .gitignore
```

> **不在仓库内**（按 [LICENSE](LICENSE) 与 [DISCLAIMER.md](DISCLAIMER.md) 明确排除）：游戏 APK 与任何解密/原版游戏脚本、`assets` 资源、配置表、`stage/`、`work/`、打包产物、日志、截图、QA 存档、签名 keystore、一次性本地分析脚本。

---

## 快速开始（自备游戏包）

> 需要自己拥有一份通过合法渠道获得的《诸神皇冠》Android 安装包；仓库**不提供**游戏包、解密树或任何游戏素材。

### 0. 前置依赖

- Windows 10/11 + PowerShell 5.1（现有 runner / 打包脚本按 Windows 编写）
- Python 3.10+
- LuaJIT 2.1（加入 PATH，或设置环境变量 `ZS_LUAJIT` 指向 `luajit.exe`）
- JDK（`keytool` / `apksigner`；设置 `JAVA_HOME`）
- Android build-tools（`zipalign` / `apksigner` / `aapt2`；把所在目录设为 `ANDROID_BUILD_TOOLS`，默认按 `打包/tools/buildtools/extracted/android-13` 找）
- 自己的正版 APK 与解密后的明文 Lua 树

### 1. 推荐目录布局

脚本按相对位置探测目录；把本仓库与你的解密树放在同一个 `<WORKSPACE>` 下即可：

```text
<WORKSPACE>/
├─ zhushen-crown-offline/          # 本仓库（目录名随意）
└─ 新包_2.1.36.87091/
   ├─ base.apk                     # 你自己的正版安装包（不入库）
   └─ decrypted/
      └─ assets/                   # 明文 Lua 树（不入库）
         ├─ src/protobuf/protobuf.dec
         ├─ src/app/net/pb_lua/*.dec
         └─ ...
```

> 旧包 `2.1.36.83375` 的目录名是 `诸神皇冠_反汇编/decrypted/assets`，脚本同样会探测。  
> 解密可用 `打包/luac_crypto.py`（XXTEA：`wzlgame` 补零到 16 字节，头 `bnqstXXX`）写的小工具，或 `打包/prepare_new_version.py` 从自己的 APK 生成明文树；**不要在公开仓库提交解密树**（`.gitignore` 已忽略 `decrypted/` 与 `*.luac`）。

### 2. 跑测试

```powershell
cd zhushen-crown-offline
powershell -NoProfile -ExecutionPolicy Bypass -File 测试\logic-run.ps1
powershell -NoProfile -ExecutionPolicy Bypass -File 测试\logic-run.ps1 -Filter arena   # 只跑名字含 arena 的
powershell -NoProfile -ExecutionPolicy Bypass -File 测试\logic-run.ps1 -List
```

预期结果：`ALL PASS: 37 script(s)`（`exit=0`）。

> runner 需要能找到 `decrypted/assets/src/protobuf/protobuf.dec`（在 `<WORKSPACE>` 或它的一级子目录里）；找不到会报 `Cannot find decrypted sources`。  
> 单测是纯 LuaJIT 环境，不启动 Cocos；`测试/logic-pbshim.lua` 用纯 Lua 复刻了客户端的 `pb` C 模块（9 个原语）。

### 3. 构建 stage 与 APK

```powershell
# 先配置：JAVA_HOME / ANDROID_BUILD_TOOLS / ZS_LUAJIT 等
python 打包\build_stage.py --clean     # 明文 Lua 树 → staging（注入离线模块与 boot 钩子）
python 打包\pack_offline_apk.py        # 打包 → zipalign → 生成/复用 keystore → 签名 → 校验
```

产物默认在 `打包/诸神皇冠_离线版.apk`（**构建产物不入库**）。`pack_offline_apk.py` 在缺少 `打包/offline.keystore` 时会用 `keytool` 自动生成一把**仅供本地测试的签名**（alias `offline`，默认口令 `offline123`，可用 `ZS_KS_PASS` / `ZS_KS_ALIAS` 覆盖）。不要把它当作正式签名，也不要公开你的私钥。

可用的环境变量：

| 变量 | 作用 |
|---|---|
| `ZS_LUAJIT` | `luajit.exe` 的路径（测试 runner、打包前语法预检） |
| `JAVA_HOME` | JDK 根目录（`keytool`、`apksigner` 的 `JAVA_HOME`） |
| `ANDROID_BUILD_TOOLS` | 含 `zipalign.exe` / `apksigner.bat` / `aapt2.exe` 的目录 |
| `ZS_KS_PASS` / `ZS_KS_ALIAS` | 测试签名 keystore 的口令 / 别名（默认 `offline123` / `offline`） |

更详细的管线说明（线格式、为什么能明文覆盖 `.luac`、zip 直拷、校验清单等）见 [打包/打包说明.md](打包/打包说明.md)。该文写于 2026-12-10，部分数字是旧版快照，文首已加说明。

---

## 技术要点

- **线格式**：原生 socket 的 2 字节小端长度头只在真 socket 层；`LocalSocket` 直接交换内存中的 `[cmdID][subID][protobuf]` 裸帧，因此离线路径不涉及长度头与 snappy 压缩。
- **protobuf**：复用了客户端自带的 `protobuf/encoder/decoder` 与 `pb_lua/*.dec` 描述符表。踩坑与规则（`SerializePartialToString`、composite/repeated 不能整体赋值、`ByteSize` 缓存不可信等）见实现笔记 §2。
- **帧顺序即契约**：`StoryPartSC/DataPartSC/ResourcePartSC` 必须在触发 `ENTER_GAME` 的帧之前；Bot 的七帧顺序、`LoginGameRet` 后的 Refresh 组、`ManorOpenSC` 前先 `SyncBuildingSC` 等，都是真机踩出来的硬约束。
- **存档**：`data/store.lua` 以 JSON 持久化到 `offline_save.json`（真机为应用可写目录）；纯 Lua 测试使用 `测试/_sandbox/`（不入库）。
- **客户端补丁**：`Offline.lua` 负责 `boot()` 摘掉热更新联网检查、`install()` 替换 `Controller.connect`、以及若干真机兼容修复（如每场战斗重建我方 `Player`、求爱信回包补 `PopQueue`）。
- **打包**：`RawZipWriter` 保持未改动条目 local header + 压缩字节逐字节不变；`zipalign -f -p 4`；`apksigner` v1+v2+v3；校验（23 项打包校验 + 2 项预检）覆盖 zip CRC、明文检查、条目一致、对齐、签名与 badging。

---

## 文档导航

- [STATUS.md](STATUS.md) —— 当前进度快照与验证记录
- [DISCLAIMER.md](DISCLAIMER.md) —— 叠甲 / 免责声明
- [LICENSE](LICENSE) —— 非商业 + 禁止私服许可
- [文档/01-离线架构与接口契约.md](文档/01-离线架构与接口契约.md) —— 架构冻结、线格式、挂接点、运行时契约
- [服务端/logic/实现笔记.md](服务端/logic/实现笔记.md) —— 每个消息的字段依据、踩坑、v3–v7 进度（**最权威的实现记录**）
- [打包/打包说明.md](打包/打包说明.md) —— 打包管线、zip 直拷、签名与校验
- v3：[时间核心](文档/v3/time-core.md) · [训练所结算](文档/v3/training.md) · [战斗奖励](文档/v3/battle-rewards.md) · [酒馆招募](文档/v3/recruit.md) · [主线任务](文档/v3/task-mainline.md) · [集成验证](文档/v3/integration.md)
- v4：[成就与爵位](文档/v4/achievement.md) · [婚配生育](文档/v4/family.md) · [角色成长](文档/v4/growth.md) · [邮件](文档/v4/mail.md) · [商店/背包](文档/v4/shop.md) · [审计报告](文档/v4/audit.md) · [增量审计](文档/v4/audit-next.md)
- v6：[成就埋点](文档/v6/achievement-hooks.md) · [炼金](文档/v6/alchemy.md) · [竞技场](文档/v6/arena.md) · [高阶成长](文档/v6/growth-elite.md) · [婚配扩展](文档/v6/marriage-ext.md) · [角色服务](文档/v6/services.md) · [铁匠铺](文档/v6/workskill.md) · [生育与商店修复](文档/v6/生育与商店修复.md)

---

## 许可与使用限制

本项目采用**源码公开的「非商业 + 禁止私服」许可**（见 [LICENSE](LICENSE)，SPDX 标识：`LicenseRef-ZS-Offline-1.0`）。这**不是**一个允许商用的 OSI 开源许可证；请以 [LICENSE](LICENSE) 原文为准。摘要：

- ✅ 允许：个人非商业的学习、研究、离线单机使用；复制、修改；在保留许可与声明的前提下向他人非商业分享。
- ❌ 禁止：**贩卖**（出售、出租、付费分发、付费安装/教程、会员收费、广告变现等任何商业化）；**搭建私服**（把本项目或其衍生品部署为面向他人的服务器/联机服务/“私服”，公开或半公开、免费或收费、公网或内网均包括）。
- ❌ 禁止：移除或修改许可与免责声明；绕过正版验证或用于违法用途。
- 游戏相关全部知识产权归原权利人；本项目不包含游戏素材，与官方无关联；按“现状”提供，不附带任何担保。

> 如果您不同意 [DISCLAIMER.md](DISCLAIMER.md) 或 [LICENSE](LICENSE) 的任何条款，请立即停止使用并删除本项目及相关文件。

---

*README 最后更新：2026-12-17*
