# TODO

**更新时间**：2026-12-21
**状态**：**1.1.7 已出正式市场包**（`releases/1.1.7/奁-1.1.7.app`，commit
`134a675`，`gitDirty: false`）；Android 1.1.5 已归档并发布到 Codeberg release
`v1.1.5` 与 F-Droid 仓库（commit `5a017f7`，线上 `latest.json` 已验证）。修复
`ShimInjector` 注入主题色时 `lastIndexOf('</head>')` 被脚本字符串里的同名
字面量带偏、导致应用空壳无记录的问题；模拟器实测通过，`hilog` 无脚本报错。
商店文案与审核信息已更新到 1.1.7。剩 AGC 提审。见下面 1.1.7 一节。

**1.1.6 —— 已出正式市场包**：`releases/1.1.6/奁-1.1.6.app`（commit
`e5442aa`，`gitDirty: false`）。删除应用自建的首启隐私弹窗和「隐私政策更新」
屏，首启隐私声明与同意只由应用市场的标准化隐私声明托管服务展示；模拟器上
全新安装和 1.1.5 覆盖安装都直接进首页，`store-check` 无硬伤。

**1.1.5 —— 已出正式市场包**：APP 备案号 `京ICP备2026072169号-3A`
已回填（「设置 → 关于」「设置 → 隐私」自动带出），`--require-beian` 闸门
放行；隐私政策补上 1.1.4 新增的「检查更新」联网路径，政策版本升到
`2026-11-25-capsule-update`。提审后被打回「应用出现两个隐私弹窗」，
由 1.1.6 修复。见下面 1.1.5 一节。

**1.1.0 —— 市场版转联网**：把可选的网盘同步放回市场版，按「联网应用（含
用户自配 WebDAV）」申报 APP 备案；代码、隐私重同意、出包闸门先落地，等
备案号回填。1.0.5 的纯本地 `harmony-market` 线退役。

**1.0.5 —— 回应「单机APP」审核反馈：拆成 harmony / harmony-market 两条分支，市场版变成纯本地单机（无网盘、无 INTERNET、无随包示例），数据搬家用新增的导出/导入。模拟器实测（含真飞行模式断网走一遍导出导入）、归档、隐私页发布都已完成；备份格式按跨应用标准 STD-001 贯标到底（R8 分档、R10 透传、样例 12 份逐档实测），包按终版代码重出重归档；「应用含有测试数据」那条打回也现场复核过（装 1.0.4 复现 → 盖装 1.0.5 清退干净），商店截图整套按「一个应用都不出现」重拍。`store-check` 没有硬伤，只剩 AGC 提审。** 见下面 1.0.5 一节（历史存档）。

恢复步骤见 `HANDOFF.md` 第一节。

---

## 〇、1.1.7：修复主题色注入误伤脚本（2026-12-21）

### 为什么这一版

在鸿蒙模拟器上测周报应用（`周报进度汇总.capsule`，82 条记录）时发现：
奁导入成功、首页显示「带 82 条记录」，打开后却看不到任何记录（空壳）。
`hilog` 显示 `Uncaught SyntaxError: Invalid or unexpected token`。

真因是宿主 `ShimInjector.insertBeforeHeadEnd` 用
`html.toLowerCase().lastIndexOf('</head>')` 找主题色 `<style>` 的插入点：
应用导出模板的脚本字符串里含有字面量 `</head>`，插入的 `<style>` 落进了
`<script>` 的字符串中间，整段脚本语法错误、没有执行。详见 `NOTES.md`
四之五第三节。

### 落了什么

| 位置 | 改动 |
|---|---|
| `entry/src/main/ets/web/ShimInjector.ets` | `findHeadEnd` 按 HTML 词法扫描（跳过注释、raw text/RCDATA 元素、引号属性），不再用 `lastIndexOf` |
| `android/app/src/main/java/com/songwupei/lian/android/web/ShimInjector.kt` | 同一套扫描逻辑，与鸿蒙端对齐 |
| `AppScope/app.json5` | 1.1.7 / 1010007 |
| `android/app/build.gradle.kts` | 1.1.5 / 1010005（安卓同步补丁版） |
| `desktop/README.md`、`android/README.md` | 同步平台版本号 |
| `NOTES.md` | 记录根因、修法与回归口径 |

桌面端不动（`inject.rs` 没有主题色注入逻辑，仍是 1.2.0）。

### 验证

- [x] 扫描算法 16 项边界用例全过：脚本字符串含 `</head>`、注释、`<header>`、
      `style`/`title` 内的假标签、大小写、属性值含 `>`、无 `head` 等
- [x] 鸿蒙 `tools/build-and-sign.sh --unsigned` → **BUILD SUCCESSFUL**（1.1.7 / 1010007）
- [x] 鸿蒙 `tools/build-and-sign.sh --release --require-beian` →
      **BUILD SUCCESSFUL**，HAP 与 `.app` 验签 `verify-app success`
- [x] 模拟器 `lian_test`（HarmonyOS 7.0.0 / API 26）：覆盖安装 1.1.7 release 包
      成功（versionCode 1010007）；导入「脚本字符串里含字面量 `</head>`」的
      回归测试应用，打开后界面、主题色（#2B6FFF）、5 期周报与任务正常渲染，
      `hilog` 无脚本报错；导入时自动种子 82 条记录也正常
- [x] 安卓 `./build.sh release` → **BUILD SUCCESSFUL**，产物 1.1.5 / 1010005，
      签名证书与 F-Droid 一致，非 debuggable 包
- [x] 归档：`releases/1.1.7/`（鸿蒙）与 `releases/1.1.5-android/`（安卓）
- [x] Android 发布：Codeberg release
      <https://codeberg.org/songwupei/lian-harmony/releases/tag/v1.1.5>
      与 F-Droid 仓库推送 `5a017f7`，线上 `latest.json` / `index-v2.json`
      均显示 1.1.5（1010005）
- [x] 提审材料更新到 1.1.7：`store/listing.md`、
      `应用审核信息.md`（`store-check` 无硬伤、无提醒）
- [ ] AGC 上传 1.1.7 提审（versionCode 1010007 > 1010006）

### 出包与归档

- 鸿蒙 `apps/app-publish/bin/release.sh lian market --note …`（2026-12-21 17:58）
  → `releases/1.1.7/`：
  - `奁-1.1.7.hap` 1,406,614 字节，sha256 `9c4d1f3b1e9d…`
  - `奁-1.1.7.app` 899,752 字节，sha256 `dca8c58840c4…`
  - `BUILD.json`：commit `134a675`、`gitDirty: false`、buildMode `release`；
    HAP 与 `.app` 均 `verify-app success`，含 INTERNET、无 `rawfile/samples/`
- 安卓 `releases/1.1.5-android/`：
  - `奁-1.1.5-android.apk` 15,520,420 字节，sha256 `838bbb7523aa…`
  - `BUILD-android.json`、`SHA256SUMS`、`README.md`；commit `134a675`；
    签名证书 `ade679…`
- Android 发布（2026-12-21 19:43）：
  - Codeberg release `v1.1.5`，资产 `Lian-1.1.5-android.apk` + `SHA256SUMS`
  - F-Droid 仓库：`com.songwupei.lian.android_1010005.apk` 入库，保留最近
    2 版（1010004 / 1010005），`CurrentVersionCode: 1010005`，推送 `pages`
    分支提交 `5a017f7`
  - 线上清单 <https://songwupei.codeberg.page/fdroid/latest.json> 已显示
    1.1.5（sha256 `838bbb7523aa…`）

---

## 〇、1.1.6：删除自建隐私弹窗（2026-11-26 审核修复）

### 为什么这一版

2026-11-26 审核打回，问题 1：「应用出现两个隐私弹窗，影响用户体验」。
修改建议：已接入平台隐私托管服务，删除自行构建的隐私声明弹窗，防止首次
打开时多次弹出。

真因是两条并存的隐私路径：

1. 应用市场侧已接入**标准化隐私声明托管服务**，首次启动会弹一次系统弹窗；
2. 应用自己在 1.0.1 加的首启隐私门槛（`services/Privacy.ets` +
   `pages/Index` 的 `privacyGate()`）又弹一次；1.1.0 起的「隐私政策更新」屏
   还会在老用户升级时再拦一次。

FAQ（`agc-help-privacy-policy-faq-0000002342315628`）的要求是删除自建弹窗
相关代码，同意/拒绝/重新签署都交给托管服务。照咿呀毅芽 1.4.2 的同款修复做。

### 落了什么

| 位置 | 改动 |
|---|---|
| `AppScope/app.json5` | 1.1.6 / 1010006 |
| `services/Privacy.ets` | **删除**：同意状态、政策版本、preferences 落盘 |
| `services/PrivacyMeta.ets` | **删除**：`PRIVACY_VERSION` / `PRIVACY_UPDATED_AT` |
| `pages/Index.ets` | 删除 `privacyGate()` / `privacyUpdate()` / `chooseLocalOnly()` / `readPrivacy()` 与四个隐私状态；`build()` 直接渲染 `home()` |
| `pages/Settings.ets` | 不动 —— 「隐私」节是用户主动查看的摘要，不是弹窗 |
| `store/listing.md` / `应用审核信息.md` | 版本与审核备注改为「系统托管、应用内不再弹」 |
| `store/screenshots/lian-05-隐私政策更新.jpeg` | **删除**：该屏已不存在（剩手机 4 张，仍 ≥ 3 张下限） |
| `store/screenshots/lian-02` / `lian-04` | 按 1.1.6 clean 构建重拍（深色，1080×1920） |
| `README.md` / `UPGRADE.md` / `NOTES.md` | 同步口径与升级自检步骤 |

保留：`store/privacy.md` 的政策正文（只把第十一节「政策变更」里的征求同意
方式改成托管服务，线上页待重跑 `build-pages.sh lian` 发布）；`lian-settings`
里遗留的 `privacy.agreed` / `privacy.version` 键不再读写，留着无害。

### 验证

- [x] `./tools/build-and-sign.sh --unsigned` → **BUILD SUCCESSFUL**（1.1.6 / 1010006）
- [x] 解包产物 `ets/modules.abc` 搜不到「隐私政策提示」「隐私政策更新」
      「同意并继续」「不同意」；「阅读完整版隐私政策」「隐私」仍在（设置页）
- [x] **模拟器 `lian_test`（1320×2232，HarmonyOS 7.0.0 / API 26）全新安装**：
      干净设备上装 1.1.6 release 包（提交前的开发构建 `65a0665+`，只验行为），
      启动后**直接进首页**（空盒子），没有应用自建的隐私页/弹窗。
- [x] **模拟器覆盖安装（1.1.5 → clean 1.1.6 `82a47d7`）**：盖装 clean release
      包（BUILD_STAMP `2026-11-26 19:06`）后启动同样直接进首页，**没有**旧版
      的「隐私政策更新」屏；首页仍是空盒子，数据路径没动。截图另用归档包
      `e5442aa` 重装后重拍（见下）。
- [x] 设置 →「关于」当时显示 `1.1.6（1010006）`、构建
      `2026-11-26 19:06 · 82a47d7`；归档包重装后为
      `2026-11-27 08:56 · e5442aa`，备案号 `京ICP备2026072169号-3A` 不变；
      「设置 → 隐私」入口仍在（不是弹窗）。
- [x] 商店截图 02 / 04 重拍（1080×1920，深色，归档包 `e5442aa` /
      `2026-11-27 08:56`，构建戳与本包一致）；05（隐私政策更新屏）删除，
      手机槽剩 4 张（≥3 张下限）。证据：`store/evidence/1.1.6-模拟器-*.jpeg`。
- [x] 出包 `releases/1.1.6/`（2026-11-27 08:57，见下）
- [ ] 重跑 `apps/app-publish/bin/build-pages.sh lian` 发布隐私页（第十一节文案已改）
- [ ] AGC 提审（versionCode 1010006 > 1010005）

### 出包（2026-11-27 已完成）

- `apps/app-publish/bin/release.sh lian market --note "…"` 出包并归档到
  `releases/1.1.6/`：
  - `奁-1.1.6.hap` 1,401,097 字节，sha256 `146119ab722f…`
  - `奁-1.1.6.app` 898,324 字节，sha256 `bad2b921f5a7…`
  - `BUILD.json`：commit `e5442aa`、`gitDirty: false`、buildMode `release`
- 发布签名、HAP 与 `.app` 各自 `verify-app success`；包内
  `1.1.6 / 1010006 / release / 仅 INTERNET / 无 rawfile/samples/`
- `store-check.sh lian` → **没有硬伤**（4 张手机 + 3 张大屏 + `.app` 归档）
- 商店截图 02/04 已用归档包重装后重拍，构建戳 `2026-11-27 08:56 · e5442aa`
  与本包一致。

> 模拟器截图这次用的是 `hdc shell snapshot_display -f …` + `hdc file recv`，
> 抓到的是 guest 原生 1320×2232，没出现「操作备忘」里说的纯色。
> 商店图再统一 `magick -resize 1080x -extent 1080x1920`。

> 如果这一轮还有问题 2、问题 3，一并进 1.1.6，不单独再升版本。

---

## 〇、1.1.5：备案号回填，首个带号的市场包（2026-11-25）

### 为什么这一版

APP 备案下来了（`京ICP备2026072169号-3A`，APP 名「奁 lián」；备案信息原文
在仓库外的 `apps/lian/ICP备案信息`）。1.1.0–1.1.4 一直卡在 `--require-beian`
那一行空串上，从没出过正式市场包 —— 1.1.5 是第一个能提审的版本。

### 落了什么

| 位置 | 改动 |
|---|---|
| `AppScope/app.json5` | 1.1.5 / 1010005 |
| `services/Beian.ets` | `BEIAN_NO = '京ICP备2026072169号-3A'`（只改这一处） |
| `services/PrivacyMeta.ets` | 政策版本 `2026-11-25-capsule-update`、更新日期 `2026-11-25` |
| `pages/Index.ets` | 隐私更新屏补「检查更新」这条联网路径，权限清单由三处改四处 |
| `pages/Settings.ets` | 隐私节同步补一行「检查更新」；默认本地那句加上它 |
| `store/privacy.md` | 新增 §三.3「检查更新」；权限表、外部服务表、§十备案号回填 |
| `store/listing.md` | 版本/日期、更新说明重写、审核备注补 AGC 备案信息填法 |

### 为什么隐私版本要升

「检查更新」（1.1.4 落地）是**新的出网去向**：按应用自己声明的 `updateUrl`
下载清单和新版本。政策原文只列了网盘同步、bento 运行时、应用联网三条 ——
一条与实现不符的政策比没有更糟。升版本会让 1.1.x 老用户在升级后看一次
「隐私政策更新」屏，这是有意的。

### 出包（2026-11-25 已完成）

- [x] `bin/release.sh lian market` 出包并归档到 `releases/1.1.5/`：
      `奁-1.1.5.app` / `.hap` / `BUILD.json`（commit `b60627c`，
      `gitDirty: false`；`.app` 2bf5c621…、`.hap` d36bcc10…）
- [x] `--require-beian` 闸门放行；HAP 与 `.app` 各自 `verify-app success`；
      `module.json` 里 1.1.5 / 1010005 / release / 仅 INTERNET / 无随包示例；
      `modules.abc` 里能搜到备案号
- [x] `store-check.sh lian` → **没有硬伤**
- [x] 发隐私页：`apps/app-publish/bin/build-pages.sh lian`（pages 推到
      `d65c492`，线上有备案号和「检查更新」一节）
- [x] 打 tag `v1.1.5`（指到 `b60627c`）
- 顺手修了 `build-and-sign.sh` 的验签误报（`grep -q` + `pipefail` 的
  SIGPIPE；包本身一直是过的）

### 还没做

- [x] 商店截图重拍（2026-11-26，模拟器 `lian_test` / `zimiao_pad`，装的
      就是 `releases/1.1.5/奁-1.1.5.hap`）：手机槽 5 张 1080×1920 ——
      01 首页（空盒子）、02 设置（版本 1.1.5 / 构建 2026-11-25 14:38 ·
      b60627c）、03 设置-隐私（四条联网路径）、04 设置-关于（备案号
      `京ICP备2026072169号-3A`）、05 隐私政策更新屏；大屏槽 3 张
      1920×1280 —— 20 首页、21 设置限宽居中（含备案号）、22 隐私-备案号。
      旧图（1.0.5 口径）挪到 `store/evidence/旧截图-…` 留对照；
      `store-check.sh lian` → **没有硬伤**（5 张 + 大屏 3 张）
- [ ] `store/listing.md` §八 填**一组专用坚果云测试账号**（审核结束后撤销）
- [x] 真机实测（2026-11-25，Mate 60 Pro，调试签名 @ 192.168.15.73）：盖装
      1.1.5 → 出现一次隐私政策更新（日期 2026-11-25、带「检查更新」）；首页
      3 个应用数据原样；设置 → 关于显示 `1.1.5（1010005）` 和备案号一行
      （单行不折行），点开进工信部备案系统。截图在 `store/evidence/1.1.5-*.jpeg`
- [ ] AGC 提审：按**联网应用**填核准（备案）信息（大陆 +
      `京ICP备2026072169号-3A`），**不要勾「APP为单机APP」**

---

## 〇、1.1.0：市场版转联网，可选网盘同步（2026-11-10）

### 为什么现在做

1.0.4 被打回的原话是"应用在不联网状态下无法使用，不属于单机，但勾选了
'APP为单机APP'" —— **问题在申报口径，不在网盘功能本身**。1.0.5 选择了
"把市场版做成纯本地"，代价是市场版没有网盘。咿呀毅芽 1.1.0 走了另一条
并已过审：如实申报联网应用 + APP 备案 + 默认本地、用户主动开启。奁 1.1.0
照同一套把网盘同步放回市场版。

自用版从 2026-10-08 起就有完整的 WebDAV 同步（`services/sync/` +
`shared/lian-sync/`，真机验证过），这次**不是重写同步**，是把这条已有的路
按市场版的要求接上：申报口径、隐私重同意、备案号、出包闸门。

### 落了什么

| 位置 | 改动 |
|---|---|
| `AppScope/app.json5` | 1.1.0 / 1010000 |
| `services/Cap.ets` | 注释改为「1.1.0 起市场版 = ONLINE true」；`harmony-market` 标为已退役回退线 |
| `services/Beian.ets`（新） | `BEIAN_NO` 先留空；填了之后关于页/隐私节自动显示，并链到工信部备案系统 |
| `services/PrivacyMeta.ets`（新） | 政策版本 `2026-11-10-online`；与 `privacy.agreed` 分开记 |
| `services/Privacy.ets` | 多记 `privacy.version`；`needsUpdate()` 判断老用户是否需要重看 |
| `pages/Index.ets` | 新增 `privacyUpdate()` 全屏：同意并继续 / 仅使用本地功能 / 退出；「仅本地」清本机网盘配置（云端不动），失败不记同意 |
| `pages/Settings.ets` | 关于页备案号行（填了才显示）+ 隐私节 1.1.0 口径 |
| `tools/build-and-sign.sh` | 闸门反转：`ONLINE` 必须 true；产物必须有 INTERNET；新增 `--require-beian`；仍查 `rawfile/samples/` 不得入包 |
| `app.conf` | `CMD_MARKET` 加 `--require-beian`（备案号空串时正式出包会被拒） |
| `store/privacy.md` / `listing.md` / `index.md` | 1.1.0 联网版口径、测试账号位、更新说明 |
| `README.md` / `UPGRADE.md` / `HANDOFF.md` | 分支与出包说明改为「市场版从 harmony 出」 |

### 跑过的回归

- `node tools/verify-sql-design.mjs` → **35 通过 0 失败**
- `node tools/verify-sync-merge.mjs` → **65 通过 0 失败**
- `./tools/build-and-sign.sh --unsigned` → **BUILD SUCCESSFUL**（1.1.0 / 1010000）

### 还没做（按顺序）

- [x] **APP 备案号下来了（2026-11-25）**：`京ICP备2026072169号-3A` 已填进
      `services/Beian.ets`；1.1.5 用 `--release --require-beian` 出正式包
      （见下面的 1.1.5 一节）
- [ ] 发隐私页：`bin/build-pages.sh lian`（**会推到 Codeberg Pages**，
      改完 `store/privacy.md` 必须同步，否则网页和 Markdown 漂移）
- [ ] 商店截图重拍：设置页现在显示「网盘同步」而不是「数据备份」；
      隐私重同意屏、关于页备案号（填了之后）各要一张；大屏槽同样要重拍
- [ ] `store/listing.md` §八 填**一组专用坚果云测试账号**（服务器/账号/
      应用密码/目录），审核结束后撤销那条应用密码
- [ ] 真机/模拟器实测：
  - 全新安装 → 首启隐私门槛 → 同意 → 首页为空盒子
  - 装 1.0.5 再盖装 1.1.0 → 首启出现一次「隐私政策更新」→ 同意后不再出现
  - 断网（飞行模式）→ 导入/打开/数据备份全可用；网盘同步测试连接失败
    属预期（审核备注里要写清）
  - 联网 → 填测试账号 → 测试连接三项通过 → 立即同步完成
  - 设置 → 关于：版本 1.1.0（1010000）；备案号填了才出现
- [ ] 归档 `bin/release.sh lian market --note "..."`、写 BUILD.json、
      `bin/store-check.sh lian` 全绿
- [ ] AGC 提审：按**联网应用**填核准（备案）信息，**不要勾「APP为单机APP」**
- [ ] 打 tag `v1.1.0`（指到 BUILD.json 里那次提交）
- [ ] （防呆）`harmony-market` 分支上的旧 `build-and-sign.sh` 仍允许出
      「纯本地」市场包，而工作区 `bin/release.sh` 不检查当前分支。修法二选一：
      在该分支把 `--release` 改成直接拒绝（并留一句指向 harmony），或按
      咿呀毅芽的做法打 tag `harmony-market-1.0.5-final` 后删分支。
      **在那之前，不要 checkout 到 harmony-market 跑 `bin/release.sh lian market`。**

---

## 〇、1.0.5：两分支，市场版纯本地单机（2026-10-14）

### 审核说了什么

1.0.4 提审被打回（原文在 `replay/1.0.4.md`）：

> 应用在不联网状态下无法使用，不属于单机，但勾选了"APP为单机APP"选项……
> 测试步骤：不联网状态下，点击设置-网盘同步设置-测试连接模块，无法使用。

也就是说：**审核员断网点「网盘同步 → 测试连接」，看到失败，据此判定"不是单机
却按单机申报"。** 不是功能坏了 —— 断网连不上网盘本来就是对的 —— 是"一个声明
为单机的应用里存在一个需要联网的入口"这件事本身不成立。

两条路可选：按联网应用如实备案，或者把市场版做成**真的单机**。选后者。
（开发者的自用版继续走网盘 —— 家里那两台设备的需求没变。）

### 两条分支，一个常量

和咿呀毅芽同一套（`apps/yiyayiya/app.conf` 的注释里那段）：

| 分支 | 是什么 | 代码差异 |
|---|---|---|
| `harmony` | 自用主线（= 从前的 `main`，`main` 原地不动） | `ONLINE = true` |
| `harmony-market` | 提审分支，**纯本地单机** | `ONLINE = false` + `module.json5` 去掉 INTERNET |

长期差异**只有 `services/Cap.ets` 一个常量**（外加 module.json5 的权限声明，
它没有"按常量出两份"的办法）。提审前在 market 分支 `git merge harmony`，
冲突只该出现在 Cap.ets —— 那就是这套结构在防的事。

名字不是 `NETDISK`（咿呀毅芽的叫法）：那边这个位只管网盘；奁这里它管
**全部联网能力** —— 网盘同步、bento 运行时更新、按应用的联网开关、INTERNET
权限本身。叫 NETDISK 会漏掉后面三项。

### 市场版（ONLINE=false）里什么变了

| 位置 | 自用版 | 市场版 |
|---|---|---|
| 设置页那一节 | 「网盘同步 → 同步设置」 | **「数据备份 → 导出 / 导入」** |
| 同步设置页（pages/SyncPage） | 服务器/账号/立即同步/历史版本/诊断 | **只剩「本机数据备份」一屏**，标题也改叫「数据备份」 |
| 首页打开时 | 后台自动拉一次网盘 | 不拉（`maybeAutoSync` 直接返回） |
| 长按 bento 文档 | 多一项「更新运行时」 | 整项不出现 |
| 长按 → 权限 | 「访问网络」可开关 | 显示「容器提供不了」（和 ai 同形制） |
| `module.json5` | `ohos.permission.INTERNET` | **不声明任何权限** |
| DavProbe 诊断页 | 从同步页底部进 | 入口没了；页面留注册，进去会被立刻弹回 |

**「更新运行时」一起下掉是连带的**：它要从 bento.page 下载约 700KB，没有
INTERNET 权限就是一个点了必然失败的按钮 —— 那正是审核这次挑的东西，
不能再送一条。

### 数据搬迁：`services/DataExport.ets`（新）

市场版没有网盘之后，"换设备"这件事没有出路了，所以新增了这个模块：
**一个 JSON 文件装下全部应用**（每个应用的代码 + 记录 + meta + 附件字节），
导出/导入全程不经过网络。

设计上刻意贴住已有的东西，不放一条新路：

- **每个应用的那一段就是网盘同步用的规范文本**（`SyncMerge.canonical()`），
  解析/合并走同一批函数（`parseSnapshot` / `mergeSnapshot`）。真机验过的
  那条路，不是一条只在这里用的新路。
- **导入是合并，不是覆盖** —— 复用 `(本机, 远端)` 那个纯函数：按
  (collection, _id) 求并集、时间戳新的赢、删除靠墓碑传播。所以它**幂等**
  （导两次不会重复）、**可中断**（断在哪都不留坏数据，重导收敛）。
  覆盖式导入做不到这两条。
- **附件字节 base64 进 JSON**，导入时**先落字节、再写行**（和网盘同步同一条
  不变式：有行没字节 = 点开读不到，比"还没同步"严重）。
- **应用本体只在"本机没装这个应用"时铺** —— 本机已有的代码一个字节不动
  （备份可能是旧的，代码只会在它之后更新）。
- 两个分支都有（自用版也能拿它做离线备份）；`LocalStore` 实例和同步引擎
  **共用同一份**（两边对"一行算不算变了"的判断必须一致）。

### 「删除所有内置文件」

`rawfile/samples/` 整个目录退出随包（三个示例共 808KB）：

| 文件 | 应用名 | 退出前随过哪些版本 |
|---|---|---|
| `demo-todo.capsule` | Todo List | 1.0.2–1.0.4 |
| `demo-bento.bento.html` | 奁 · 三种格式 | 1.0.0–1.0.4 |
| `demo-html.html` | 随手记 · .html 示例 | 1.0.0–1.0.4 |

**移出包 ≠ 从设备上消失**（升级不清沙箱，这是 1.0.1 被打回学到的），所以
三个 appId 都进了 `RetiredSamples`：

```
capsule.app-60dc56f7  Todo List
bento.app-411ab964    奁 · 三种格式
html.app-14768324     随手记 · .html 示例
```

appId 是**算出来的**，不是抄日志：三个导入器各自那套 djb2，名字取自
capsule 的 `app_meta.app_name`、bento 文档 `#bento-doc` 的 `title`、html 的
`<title>`。`RetiredSamples.RETIRED` 的 `name` 是护栏，必须逐字一致 ——
所以「奁 · 三种格式」中间是间隔号，不是冒号。

示例的**源**留在 `sample-src/`、`dev-samples/`（那份 README 已改：注明
1.0.5 起不随包、要重新随包该改哪两处）。

### 出包闸门（`tools/build-and-sign.sh --release`）

三道，全在这一个入口里：

1. **源码闸门**：Cap.ets 的 `ONLINE` 不是 false → 拒绝。自用分支上出提审包
   会被直接拦掉（这次这条审核意见就是这么来的，不能靠人记得切分支）。
2. **产物闸门**：打出来的 hap 里不能有 `ohos.permission.INTERNET`。
3. **产物闸门**：hap 里不能有 `rawfile/samples/`。

2 和 3 查的是**产物**不是源码 —— 源码对、产物不对是可能的（module.json5
改了没提交、构建缓存拿旧模块描述），而这两种错误不会让任何一步失败。
`app.conf` 里另有 `FORBIDDEN_IN_PACKAGE=(resources/rawfile/samples/)`，
`bin/release.sh` 归档时再兜一遍。

### 文案（同一件事的另一半）

隐私声明和实现不一致本身就是审核问题，所以文案按能力出两份：

- 应用内三处：首启隐私门槛（Index）、设置页的「数据备份」节与隐私节、
  按应用权限页的开头（AppPermissions）。
- 线上/材料三处：`store/privacy.md`（**已改成描述市场版**：不联网、零权限）、
  `store/listing.md`（详细介绍、权限说明、更新说明、§八 改成审核备注 ——
  那组坚果云测试账号不再需要，**要记得去坚果云撤销应用密码**）、
  `store/index.md`（落地页）。
- 线上隐私页由 `bin/build-pages.sh` 从 `store/privacy.md` 生成后推 pages 分支，
  **改了 md 要重跑**，否则网页和 Markdown 漂移。
- 有意的残留：`rawfile/v1/capsule-shim.js` 里有一句注释提到"坚果云"（说明
  同步是宿主级的事）。它是**注释**、不构成功能路径，改成两版要多一个文件差异，
  没改。要清的话记得它是共享资产，自用版也在用。

### 本机验证（2026-10-14）

- `tools/build-and-sign.sh --unsigned` → **BUILD SUCCESSFUL，0 error**。
  warning 19 → 20：多的一条是新加的 DavProbe 兜底里的 `router.back()`
  （`'back' has been deprecated`）—— 和这个工程里已有的十来处同一条，
  没有引入新类别的告警。
- 市场分支 `tools/build-and-sign.sh --release` → 成功：release 编译 +
  发布签名，hap 631K、`.app` **283K**，两份都过了 `verify-app`；产物自查
  两条全 ✓（无 INTERNET、无 samples）。在 `harmony` 上跑同一条命令会被
  源码闸门拒绝（exit 1）—— 两道都实测过。
- 产物自查：`unzip -l` 里 `rawfile/samples/` 命中 **0**；hap 从 2.1MB 降到
  **1.30MB**（差的正是那三个示例）。
- 还没做（要真机/模拟器）：
  - [x] **升级路径（模拟器 `lian_test`，2026-10-14）**：装 `releases/1.0.4/
        奁-1.0.4.hap`（release 真包）→ 首页三个示例齐全（「3 件」）→ 覆盖装
        1.0.5 市场包 → 首启 hilog 三条
        `RetiredSamples: 已清退旧随包示例「Todo List」/「奁 · 三种格式」/
        「随手记 · .html 示例」`，首页变空态「盒子里还是空的」。
        **1.0.4 与 1.0.5 都是发布签名，升级路径没有换签名。**
  - [x] **市场版逐页（模拟器）**：设置页那节叫「数据备份」、入口「导出 /
        导入」；长按 bento 文档的菜单是 取消 / 导出 / 权限 / 移除 ——
        **没有「更新运行时」**，提示语里也只剩"导出会存成一份 .bento.html"；
        按应用权限页里 network 与 ai 都是「容器提供不了」，开头那句是
        "这个版本是纯本地单机：容器不带网络能力"；首启隐私门槛的摘要也是
        市场版那份（"这个应用不联网…用「数据备份」导出成一个文件带走"）。
  - [x] **导出 / 导入闭环（模拟器，最强的那条路）**：导入一个带记录的
        `.capsule`（Todo List，4 条）→ 数据备份 → 导出到文件（写进 Download）
        → **`hdc uninstall` 清空整个沙箱** → 重装 1.0.5 → 从文件导入：
        提示「已导入：3 个应用有变化 · 21 行记录 · 2 个附件」，首页回来
        两个应用都在、Todo List 卡片「带 4 条记录」；拉 `lian.db` 核对
        `doc_records` 21 行、`lian_assets` 2 条都对。**同一份再导一次** →
        「没有新数据（这份备份本机都已经有了）」—— 合并语义与幂等都实测到了。
        （那份备份里的第三个应用是"代码早没了、数据还在"的那种，
        2 个附件也是它的 —— 导出规则里"有数据就算数"那条顺带验了。）
  - [x] **断网实测（模拟器 `zimiao_pad`，2026-10-15）—— 用系统自己的飞行模式**：
        下拉控制中心 → 「Airplane mode」。开完在设备里核对过是**真断网**：
        `netstat -rn` **路由表全空**、`eth0` / `wifi_eth` **都没有 IP**
        （只剩 lo）。在这个状态下把市场包走了一遍：
        · 冷启动 → 首页正常（2 件），打开 Todo List 正常
        · 设置 →「数据备份」：**导出到文件**（系统保存面板 → Downloads）→
          「已导出 3 个应用（2 个附件）」，落盘 `奁-备份-2026-10-15.json`
          **2,734,049 字节，与联网那次导出逐字节同尺寸**
        · 紧接着**从文件导入**同一份 → 「没有新数据（这份备份本机都已经有了）」
        · 权限页仍是「容器提供不了」那一版
        证据：`store/evidence/1.0.5-断网-导出成功.png`（状态栏 ✈ + 导出成功）、
        `1.0.5-断网-导入幂等.png`。**这条把审核员关心的场景在模拟器上走通了**；
        真机上再补一次只是双保险，不是必须。
        （方法：`svc wifi disable` 掐不断 —— 模拟器的网走 eth0，得用控制中心
        的飞行模式；之后 `su`/`ifconfig down` 都是 Permission denied。）
  - [x] **手机槽截图重拍（模拟器 `lian_test`，2026-10-14）**：
        **01 首页**（示例没了，现在是导入的两个应用 + 「2 件」）、
        **03 长按菜单**（取消 / 导出 / 权限 / 移除，没有「更新运行时」）、
        **04 设置**、**05 设置-隐私**、**06 权限**（network 与 ai 都是
        「容器提供不了」）、**07 数据备份**（原「网盘同步」那张 —— 整页
        市场版已经不存在，旧图挪到 `store/evidence/1.0.4-网盘同步页-1.0.5起
        市场版已移除.jpeg`）。六张都 1080×1920、深色、与现有那批同版式；
        `store-check.sh lian` 过（8 张 + 大屏 3 张）。
        04/05/06 也重拍是因为那一版文案全改了（数据备份那一节、
        隐私那节、权限页开头），留着就是图文不符。
  - [x] **大屏槽两张也重拍了（模拟器 `zimiao_pad`，2880×1920 → 1920×1280）**：
        `20-平板横屏-首页多列.jpeg`（两列、两个应用 —— 新装是空的，
        所以先推备份文件进 Download 再导入，首页才有卡片可看多列）、
        `22-平板横屏-设置限宽居中.jpeg`（设置页顶部；下一节标题现在是
        「数据备份」）。`21-平板横屏-应用吃满画布.jpeg` 不受影响，没动。
        平板上顺带把"导入 → 首页刷新"又验了一遍（同一份备份，
        「3 个应用有变化 · 21 行记录 · 2 个附件」）。
  - [x] **2026-10-15：截图按「一个应用都不出现」重拍** —— 起因是审核
        问题 1「应用含有测试数据」（举证图 `replay/1.0.4-1.png` 上有
        Todo List / 奁 · 三种格式 / 随手记 · .html 示例 三张卡片）。
        旧图里 01/03/06/20/21 五张都带着遗留示例，**它们本身就是这条打回的
        证据**，不能当商店图。做法：
        · 卸干净 → 装终版 → 首启同意门槛 → 就在这个**空盒子**状态上拍
          （手机 `lian_test` 1080×1920 深色、平板 `zimiao_pad` 1920×1280 浅色，
          和原来那批的主题一致）
        · 手机留 4 张：01 首页（「盒子里还是空的」，连「N 件」角标都没有）、
          04 设置（已装应用 0 件）、05 设置-隐私、07 数据备份
        · 大屏留 3 张：20 首页（空）、21 **数据备份**（新拍的，替掉原
          「应用吃满画布」）、22 设置（0 件）
        · 需要应用在屏上的 02 应用运行 / 03 长按菜单 / 06 权限 /
          21 应用吃满画布 / 20 首页多列 —— 一律挪进 `store/evidence/`
          改名为 `旧截图-…-画面是遗留示例….jpeg`（**没删**，留着对照）
        · `store-check.sh lian` → 没有硬伤（4 张 + 大屏 3 张）
        风险自认：商店图看不到"应用跑起来"的样子了。要补的话只有一条路 ——
        用一个用户自己的应用拍（**绝不能**再用随包示例），得你点头。
  - [x] `node tools/verify-sql-design.mjs` 35 项 + `verify-sync-merge.mjs`
        65 项全绿（不依赖设备）
  - [x] **隐私政策已重新发布**：`bin/build-pages.sh lian` → pages 分支
        `7a7e5b5..8443452` 已推（Codeberg Pages 前面有 CDN，3–5 分钟生效）。
        线上现在就是市场版口径。
  - [x] **出包归档（2026-10-14 21:00；2026-10-15 12:02 按终版重出）**：
        初版在 `54c216b` 上出过一包（hap 644987 字节 / app 289315 字节），
        但那天下午又并进了 STD-001 贯标那批改动，**归档跟着重出了一次** ——
        `releases/1.0.5/奁-1.0.5.app`（293112 字节，sha256 `891b875f2b38…`）、
        `奁-1.0.5.hap`（654285 字节，`af7213be06e1…`）、`BUILD.json`
        （commit `d790859`、`gitDirty: false`；note 里写明初版已被本次取代）。
        命令就是 `bin/release.sh lian market --force`（在 `harmony-market` 上跑，
        构建脚本自己验 `ONLINE = false`、无 INTERNET、无 `rawfile/samples/`）。
        **包内构建戳 = `2026-10-15 12:01 · d790859`，与 BUILD.json 一致**；
        04 / 07 / 22 三张截图里能看到的就是这个戳（换装重拍的，见下）。
        `store-check.sh lian` → **没有硬伤**（整包按新尺寸 293112 字节认）。
  - [ ] **提审（等做）**：AGC 上传 `releases/1.0.5/奁-1.0.5.app`
        （versionCode 1000005 > 1000004 ✓），审核备注用 `store/listing.md`
        §八 那段（本版不需要测试账号）；提审后按老规矩补 tag `v1.0.5`
        指向 `d790859`（**不是**文档或标准那几次提交）。
  - [ ] 真机补一次**飞行模式**实测（可选 —— 模拟器上已经用系统飞行模式走通了
        导出/导入那条链，见上面那条）。

### 审核问题 1「应用含有测试数据」（2026-10-15 复核）

打回原文：*应用含有测试数据，影响用户体验。修改建议：请提交正式版本。
测试步骤：首次进入，有非示例的数据记录。* 举证图是首启首页那张
（`replay/1.0.4-1.png`，三张卡片：Todo List / 奁 · 三种格式 / 随手记 · .html 示例）。

**1.0.5 已经堵住了，两条路各堵一半** —— 但当时只是"推论，没现场验过"，
这次在模拟器上把两条路都走了一遍：

| 路 | 现象 | 结论 |
|---|---|---|
| **全新安装 1.0.4** | 首启首页 3 件：Todo List「Capsule 应用」/ 奁 · 三种格式「714 KB」/ 随手记 · .html 示例 | **逐项复现了审核举证图**（名字、标签、体积都一样）—— 这条打回属实 |
| **盖装 1.0.5**（升级、不清沙箱） | 首页变「盒子里还是空的」；hilog 三条 `RetiredSamples: 已清退旧随包示例「…」（数据保留）` | 清退在首页 `scan()` 之前跑，卡片根本没画出来 |
| **全新安装 1.0.5** | 首启即空，「N 件」角标都不显示；hilog 里「已清退」计数 = 0 | 包里本来就没有示例（`rawfile/samples/` 整个目录退出随包） |

- 机制见 `services/RetiredSamples.ets`：名单六条（曾随过**已提交市场**的构建的示例），
  每条一个旗标（`retired.cleaned.<appId>`），**只删代码目录、数据不动**，
  `name` 当护栏（id 撞上但名字对不上 = 用户自己导入的，跳过）。
- 证据打包在 `store/evidence/1.0.5-升级清退示例-hilog.txt`（含上面三段实测原话、
  hilog 原文、复现步骤）；`listing.md` §八 的审核备注加了「首次进入是空的盒子」
  这一条，供审核员照着验。
- **附带动作**：商店截图按空状态整套重拍 —— 见上面「截图按一个应用都不出现重拍」
  那一条。审核员举证用的那张图，和我们旧商店图里 01/03/06/20/21 五张，
  画的是**同一个东西**；不换掉，等于自己再交一次证据。

> 还有一处潜在隐患记下来：清退旗标是**按设备**记的。如果将来要改清退名单
> （比如某个示例的 appId 写错了），已经扫过的设备不会重扫 —— 除非把
> `retired.cleaned.<appId>` 这个键删掉。改名单时记得连着改键名。

### 备份格式贯标 STD-001（2026-10-15）

起因：导出/导入这套东西要跨应用通用（奁 + 咿呀毅芽 + 将来的字苗），标准正本落在
`~/harmony/standards/`（STD-000 应用身份 / STD-001 备份文件格式，wire 1），
各仓库只放 `docs/standards/`（副本 + 贯标声明）。**奁的贯标声明
`docs/standards/implementation.md` 是这一节的正文**，这里只记结论和坑。

- [x] **R8 2c 拆三档**（原来是"一句 `undefined` 检查兜所有"）：
      缺 `apps` 键 / `apps` 不是数组 / 数组里有非对象 → 「备份文件不完整或已损坏（…）」；
      `apps: []` → **报成功**「这份备份里没有应用」（合法空备份，不是损坏）；
      单条 `snapshot` 解不开 → **只废这一条**，其余照导，结束语点名
      「N 个应用没导成：<appId>：<原因>」。
      ⚠️ 收紧前最坏的一种是 `apps: 42` → `for (i < undefined)` 一圈不跑 →
      **静默报成功**「没有新数据（这份备份本机都已经有了）」，用户以为导进去了。
- [x] **R10 未知字段两级透传**：payload 顶层（`harvestPayload`）+ 条目级
      （`harvestEntry`），存独立的 `lian-import-keep` preferences（key `keep`），
      导出时先铺存量未知键。**收割时机踩过一次真 bug**：早退分支（`apps: []`）
      在收割之前 return，`futureThing`/`note` 会被吃掉 —— 修完的顺序是
      **校验完就收 payload、循环里收条目**。往返实测：导入带未知键的样例 → 再导出，
      `payload` 键 = `['apps','futureThing','note']`、条目带 `futureEntry`。
- [x] **R1 文件名**：`fileName()` 走 `new Date()` 的本机年月日，**不从 `exportedAt`
      反推**（东八区凌晨 0–8 点导出时两者差一天）。现场真件 `奁-备份-2026-10-15.json`
      与信封里的 `2026-10-15T03:42:56.648Z`（本机 11:42）各按各的来。
- [x] **「不半量导入」按「应该」项登记偏离**：标准原话是 SHOULD，奁选整份不预检、
      坏条目逐条失败。理由写在偏差表：预检中止会让一条坏数据废掉整份备份。
- [x] **样例扩到 12 份**（`docs/standards/samples/`）：新增 `empty-apps` /
      `mixed-one-broken` / `r10-unknown` / `r10-entry` + **裁剪版真件 `real-export.json`**
      （信封与 payload 键序逐字保留，1.9MB 附件 base64 与 752KB bundle 正文换占位；
      原件 sha256 前 16 位 `52ddd6d2f2b69b6c`）。R6 三方核对在原件上验过：
      两个附件的 base64 长度 × 3/4 都等于 `bytes`。
      12 档在平板模拟器上逐档导入，原话记在 `samples/README.md` 的「实测」列。
- [x] 标准看板：奁 STD-001 **部分符合 → 符合**；
      `tools/sync-standards.sh --check` 三个仓库副本零漂移。

**还没做的**：`real-export-2.json`（同一天再导一次，验 `(1)` 序号）；
可跑的验证脚本（现在还是人工逐档导入）。

### 模拟器实测挖出来的两个 bug（都已修，2026-10-14）

**一、`SELECT changes()` 在真机上恒返回 0。**

全新沙箱里导入 7 行 todo：**数据一条不少地落库了，计数却是 0** ——
导出的提示写着「0 行记录」，翻库（`hdc file recv lian.db`）才确认数据是好的。
真因：`WriteBatcher.readChanges()` 用 `await store.querySql('SELECT changes()')`
取值，而 RDB 的读走连接池里**另一条连接**；`changes()` 是按连接计的。

后果不只是"数字难看"：`SyncEngine.syncOne` 用
`report.rowsApplied > rowsBefore` 判断这一轮动没动数据 —— 恒 0 会让它永远
判"没动"，界面上「N 个应用有变化」跟着失真。

修法：同步与备份这条线上不再读 `changes()`，直接返回"提交了多少行"
（调用方传进来的本来就是先和本机比对过、确实要写的行）。
`WriteBatcher` 保留原样但加了警告注释 —— `CollectionApi.update/remove`
还在把它的返回值回给 H5 应用，那两处的口径（**匹配行数 vs 实际改动行数**）
要单独定，别顺手改。

**二、从「数据备份」导入完回到首页，首页还写着「盒子里还是空的」。**

应用本体和数据都进沙箱了（日志、库里都对），只是没人叫首页重扫 ——
用户看到的就是"导入没生效"，多半会再导一次。修法：`Index.onPageShow()`
里补一次 `refresh()`（`scan()` 只列目录，很便宜；和分享面板那条
`onReloadApps` 同一个做法）。

### 模拟器操作备忘（这次踩到的，下次直接照做）

**抓图**（这一段最费时间，全是踩出来的）：

- `hdc shell snapshot_display` 在模拟器上抓回来**是一整块纯色**（黑或灰），
  别用它。改用模拟器自带的：`Emulator -instance lian_test -screenshot
  -screenshotPath /tmp/lian-shots`（`~/harmony/command-line-tools-26.0.0/
  emulator/Emulator`）—— 存成 `Screenshot_<时间戳>.png`，1320×2232。
  **同一帧要连拍两次**：第一次常常返回上一帧（像是要先触发一次重绘）。
- **热启动快照会把渲染带坏**：症状是"文字全部渲染成实心黑块、还带红色
  细线"，`-bootmode snapshot` 起来的那些次全是这样。修法 = 冷启动：
  停掉模拟器 → 把 `~/.Huawei/Emulator/deployed/lian_test/ram.bin` 挪开
  → 再 `-start`（**userdata.img.qcow2 保留，装的应用和数据都在**）。
  冷启动约 100 秒。ram.bin 大小不定（2026-10-15 那次 192KB，热启动那次 4GB）。
- **停模拟器用 `Emulator -stop <名字>`**，别 `pkill` —— 干净停机才收得回
  qcow2 覆盖层。**两个实例同时开着会互相挤**：2026-10-15 平板（zimiao_pad）
  占着 hdc 时，手机（lian_test）跑了整整一小时都没挂上端口，界面停在启动器 ——
  `-stop` 平板 + 冷启动手机，50 秒就 `127.0.0.1:5555` 了。
- 认实例：`Emulator -list -details`（JSON）里有 `isRunning` / `isHotBoot` /
  分辨率，比猜端口可靠（`hw.hdc.port` 是 `notset`，端口由先来后到决定）。
- 模拟器窗口被别的窗口压住时 guest 不出帧（抓回来纯色）—— 先把它切到
  前台。这台机器是 Hyprland + Lua 配置，切工作区要写
  `hyprctl dispatch "hl.dsp.focus({ workspace = 3 })"`（`hl.dsp.workspace`
  是表、不能直接调用；`hyprctl dispatch workspace 3` 会静默失败）。
- **别用 `hl.dsp.window.float()/resize()` 瞎试** —— 无参调用作用于"当前
  焦点窗口"，会把别的窗口改掉（这次把模拟器窗口从 581 宽改成 281）。
- 屏幕 30 秒无输入进 DIM，抓到的图偏暗；抓之前发一次
  `uinput -T -c 660 1900` 唤醒。
- 后期（与现有那批同版式）：`magick raw.png -resize 1080x -background black
  -gravity center -extent 1080x1920 -quality 90 out.jpeg`。
  大屏槽是 `-resize 1920x` 之后 `-extent 1920x1280`（3:2）。
  这条不是猜的：拿新图和 store 里现成的那张比过
  （`magick compare -metric RMSE`，0.4% —— 就是 JPEG 重编的噪声）。
- **截图里的构建戳**：设置页「关于」的「构建」行、数据备份页标题下那行
  都印着 `<时间> · <commit>`，**重出包就得重拍**（04 / 07 / 22 三张）。
  比时间的办法是先 `devecocli ui layout` 读出来，比如今天读到的
  `2026-10-15 12:01 · d790859`，与 `releases/1.0.5/BUILD.json` 的
  `gitCommit` 对着核。

**操界面**：

- 抓界面别只靠截图：**`devecocli ui layout` 能直接把屏幕上的文字和
  坐标 dump 出来**（`--all-windows` 连弹窗一起，`--mode full` 才不会漏掉
  纯图标按钮 —— 保存对话框那个"确认"就是被 simplified 模式藏掉的）。
  点击/长按/滑动分别是 `devecocli ui click|longclick|swipe`。
- 传送测试文件：`hdc file send` **写不进**应用沙箱，但能写进
  `/storage/media/100/local/files/Docs/Download/` —— 系统文件选择器看得到，
  「打开文件」/「从文件导入」就能选它。
- 沙箱只读可看：`/data/app/el2/100/base/<bundle>/haps/entry/files/`（apps、
  assets）与 `/data/app/el2/100/database/<bundle>/entry/rdb/lian.db`。
- 文件选择器里进 Download：`Browse` → `My phone` → `Download` → 点文件
  （`.capsule`/`.json` 都在筛选器里；点一下就直接选完返回）。
- **断网（飞行模式）**：`svc wifi disable` **掐不断** —— 模拟器的网走
  `eth0`（slirp NAT），而 shell 用户 `ifconfig down` / `su` 都是
  Permission denied。走界面：右上角下拉出控制中心 → 点 **Airplane mode**
  （平板 2880×1920 上它在 `QuickToggleRow_5` 的第三格；面板本身可能要先
  在其中滚一下才露出来）。开完照着核：`netstat -rn` **只剩表头**、
  `ifconfig | grep 'inet addr'` **只剩 lo**。ping 在这台模拟器上两个状态
  都是 100% 丢包（ICMP 被 NAT 挡），**别拿 ping 当断网判据**。

### 还没定的

- [ ] `store/listing.md` §八 里那组坚果云账号的应用密码：**审核结束/不再需要
      之后去坚果云「账户信息 → 安全选项」撤销**（1.0.4 的 TODO 就有一条，
      这次彻底用不到了）
- [ ] 备案信息：市场版是纯本地单机，勾"单机APP"这次与实现相符；自用版不是，
      但它不提交市场
- [ ] 版本号 1.0.5 / 1000005 已改（`AppScope/app.json5`）
- [x] 商店截图**定稿**（2026-10-15）：不再补拍「应用运行 / 长按菜单 / 权限」
      那几张 —— 它们天生要有一个应用在屏上，而图里一旦出现应用，审核就分不清
      是用户装的还是随包的。四个手机槽 + 三个大屏槽，全部是空盒子状态。
      （原来那五张带遗留示例的图在 `store/evidence/旧截图-…`。）

---

## 〇、1.0.6（未开工）：从模板新建

**2026-10-15 商定，等 1.0.5 审核结果出来再开工。** 这一节是当时谈定的全部内容，
别重新推一遍。

### 要做什么

首页空态现在只有「＋ 打开文件」—— 新用户得先有一个 `.capsule`/`.html` 文件才能
用起来。「从模板新建」补的就是这一步：点一下，当场生成一个能用的应用。

三个决定（都谈定了，别再问）：

| 决定 | 选了什么 | 为什么 |
|---|---|---|
| 模板放哪 | **随包** `rawfile/templates/*.html` | 市场版没有网络，模板下不来；包里看得见、如实写进口径，好过藏进代码字符串 |
| 生成的应用是什么格式 | **HTML** | 最轻（一段 HTML 就是模板）；数据落在容器里、跟 appId 走。代价：单独导出应用文件时数据不跟着走（HTML 徽章已经这么提示），换设备走「数据备份」 |
| 第一批做哪几个 | **待办清单 + 笔记** | 两种信息结构（一条一件事 / 一大篇），都天然用得上 `window.capsule` 的持久化 |

### 怎么实现

- **落盘路径全是现成的**：`HtmlImporter.install(html, fallbackName)`
  （`apps/lian/entry/src/main/ets/services/HtmlImporter.ets:104`）—— 写
  `index.html` + `manifest.json`、算 `appId = html.app-<名字 djb2>`。
  **模板只是把「HTML 从哪来」从用户选的文件换成 `rawfile/templates/*.html`。**
  不动格式、不动数据库、不动同步与备份（新建出来的应用和导入的在数据模型上
  完全一样，`数据备份` 导出时一样进 `apps[]`）。
- **入口**：首页「＋ 打开文件」旁加「＋ 新建」；点开列模板（名字 + 一句话）；
  空态（`pages/Index.ets:693` 的 `emptyState()`）补一句「或者用「新建」从一个
  模板开始」。
- **重名**：同名再建自动叫「待办 2」。现有机制是同名 = 同 appId = 同一个应用
  （导入器的幂等就是这么来的），但用户想建第二份待办会困惑，所以要加序号。

### 两条红线

1. **首启绝不落卡片** —— 模板只活在"用户点了新建"之后。1.0.5 刚把首页清空
   （见上面「审核问题 1」），模板要是开机就躺在盒子里，等于把那条打回请回来。
2. **模板名不许和清退名单重名** —— 避开 `services/RetiredSamples.ets:76-78`
   那三个（Todo List / 奁 · 三种格式 / 随手记 · .html 示例）。审核一眼就认得
   这几个词。

### 开工时要一起改的口径

- `store/listing.md` 更新说明与 §八 审核备注：从「不含任何内置文件」改成
  「不含任何内置**示例与数据**（模板零数据、需主动新建）」。
- `tools/build-and-sign.sh` 的产物自查、`app.conf` 的 `FORBIDDEN_IN_PACKAGE`
  一并核对（现在查的是 `rawfile/samples/`，新增 `rawfile/templates/` 是**允许**的）。
- 若保留「更新运行时」之类的自查项，注意市场版本来就不带。

### 届时还要重走的成本

模拟器实测 → **7 张商店截图重拍**（首页会多一个按钮，现在这套又作废）→
重新归档（`bin/release.sh lian market --force`）→ 改描述与审核备注。

### 开工前还要定的

- 模板的**视觉质量**：待办 / 笔记要不要先出一版设计稿（模板好坏就是用户第一印象）。
- **商店截图里要不要出现模板生成的应用**：审核可能分不清"用户新建的"和
  "内置的" —— 我倾向**不出现**，还用空盒子那套。

---

## 〇、1.0.4：平板与折叠屏适配（2026-10-13）

`module.json5` 里 `deviceTypes: ["phone","tablet"]` 早就写着，但代码里**一行
响应式都没有** —— 首页单列横铺、设置页正文拉到 1400vp、`AppRunner`
**强制竖屏**（`aboutToDisappear` 调 `setPreferredOrientation(PORTRAIT)`）。

### 承重墙：`Web.metaViewport(true)`

**平板 UA 里没有 `"Mobile"`，ArkWeb 因此默认不解析 viewport meta**
（`component/web.d.ts:6902`；默认值行为见华为 FAQ `faqs-arkweb-191`）。

不打开这条，"应用吃满画布"就是空话：应用自己声明的 `width=device-width`
被**静默忽略**，页面按默认布局宽度排版再缩放，多出来的宽度只是留白。
**页面上看不出任何错误。** 手机上行为不变（UA 含 Mobile，本来就解析）。

已验证：随包 Todo List 自己声明 `max-width: 550px`，平板上量出来
**547vp**（1 CSS px = 1 vp）→ 确实按设备宽度排的版。更直观的是 bento 文档，
在平板上完整渲染成**三栏桌面布局**（左缩略图栏 / 中画布 / 右属性栏）。

### 新增 `services/Breakpoints.ets`

挂在 `EntryAbility.onWindowStageCreate`，用 `getMainWindowSync()` 在
`loadContent` **之前**广播 —— 晚一步首页会先按窄屏画一帧再抖回去。

| 键 | 判定 | 谁用 |
|---|---|---|
| `lianLayoutWide` | `w ≥ 600 && h ≥ 600` | 版式 |
| `lianDeviceWide` | **`min(w,h) ≥ 600`** | **朝向**：要不要收回竖屏 |
| `lianWindowVpWidth` | `w` | 版心居中算留白 |

**`lianDeviceWide` 用短边是刻意的**：手机在应用里横过来时窗口是宽的，但那台
设备的短边还是 360vp。拿 `lianLayoutWide` 判断朝向，手机横屏退出应用就会
**留在横屏** —— 正好把 AppRunner 里防的那个 bug 放回来。

三处踩过的坑，都记在文件注释里：

- **不用 `mediaquery`**：字苗实测 `matchMediaSync('(min-width: 600vp)')`
  在平板上恒为 false（五种写法全试过）—— `matches` 是注册那一刻的快照，
  而那时 UI 还没排布、量到 0×0。
- **不用全局 `px2vp()`**：它在 API 18 已废弃（正好是本工程的
  compatibleSdkVersion），替换在 `UIContext` 上。
- **但只走 `UIContext` 又不行**：attach 发生在 `loadContent` 之前，那个时刻
  `getUIContext()` **必抛 1300002**（实测），首次广播一定失败 —— 等于提前
  attach 没有任何意义。所以加了退路：`display.getDefaultDisplaySync().densityPixels`
  自己换算。两条路都没有才按窄屏处理（**不猜密度** —— 猜大了会把手机判成宽屏）。

折叠状态（`display.isFoldable/getFoldStatus/on('foldStatusChange')`，**不需要
权限**）**只打日志**：展开/合上/转屏/分屏拖拽全都表现为 `windowSizeChange`，
布局只走这一条。两个真值来源迟早打架。

### 各页改法

- **`Index` 首页**：`.lanes({minLength:260, maxLength:420}, 12)` —— 列数由 List
  自己的交叉轴宽度算，**不经过断点**，所以折叠展开/转屏/分屏拖拽自动跟上。
  `space` 是主轴（行距）、`gutter` 是交叉轴（列距），两者正交。
  **根节点的 width/padding 一个字没动** —— 手机几何就是那四个数决定的，
  多列完全发生在 `lanes` 里，这样"手机零变化"是**可证明的**。
  `LANE_MIN = 260` 也是算出来的：最窄在售手机 320vp − 2×20 = 280 > 260，
  保证手机上列数恒为 1。
- **`privacyGate`**：`.constraintSize({maxWidth: CONTENT_MAX})` +
  `.alignItems(HorizontalAlign.Center)`。注意原来的 `justifyContent(FlexAlign.Center)`
  是**竖直**居中，不管左右。
- **`Settings`/`AppPermissions`/`SyncPage`/`DavProbe`**：只改**根节点 padding**
  （`sidePad()`），不加包裹层 —— 零结构改动、表头顺带限宽、背景仍满出血、
  手机上算术上与原版逐字相同。
- **`AppRunner`**：`.metaViewport(true)` + 朝向分支（大屏交还系统用
  `AUTO_ROTATION_RESTRICTED`，手机照旧 `PORTRAIT`）。
- **`ShimInjector`**：应用没声明 viewport 时补一条。检测**先把 HTML 注释抠掉**
  （`<!-- <meta name="viewport" ...> -->` 会被当成"已经有了"，注入被跳过而
  页面毫无变化，极难查）；**不匹配 content 里的 `width=device-width`** ——
  只声明了 `initial-scale=1` 的页面也是有 viewport，再加一条就是两条。

### 实测（2026-10-13，全部真机/模拟器）

| 设备 | 窗口实测 | 判定 | 首页 |
|---|---|---|---|
| `lian_test` 手机 | 440×744vp | 窄屏/小屏 | **1 列**，卡片 400vp + 左右 20vp —— **与改动前逐像素相同** |
| `zimiao_pad` 平板 | 1440×960vp | 宽屏/大屏 | 5 条道；门槛与设置页**正好 720vp 居中** |
| `zimiao_fold` 展开 | 712×799vp | 宽屏/大屏 | **2 列**（列宽 330vp）|
| `zimiao_fold` 合上 | 346×801vp | 窄屏/小屏 | **1 列**（手机版式）|

折叠屏是**同一个进程现场重排**的（PID 7706 没变），合上→展开→合上：

```
17:12:33  断点：窗口 712×799vp → 版式宽屏 / 设备大屏     ← 启动（展开态）
17:13:04  折叠状态变化：3 → 2                            ← 合上（只打日志）
17:13:07  断点：窗口 346×801vp → 版式窄屏 / 设备小屏     ← 布局真的跟着变了
17:13:18  折叠状态变化：3 → 1                            ← 展开
17:13:21  断点：窗口 712×799vp → 版式宽屏 / 设备大屏
```

列数模型量了三档，全对（列数 = ⌊可用宽 / 260⌋，可用宽 = 窗口 − 2×20）：
400vp→1 ✓ / 672vp→2 ✓ / 1400vp→5 ✓。**`maxLength` 确实不起作用**
（设计时就没依赖它）。

回归：`node tools/verify-sql-design.mjs` → **35 通过 0 失败**；编译 0 error，
19 条 warning 全是改动前就有的，新代码没有新增。

**没验到的一条**：手机横屏。模拟器没有 `settings` 命令、`-rotation` 仿真
不生效（自动旋转默认关），转不动。按上面的公式，手机横屏（744×440vp）会是
**2 列** —— 这是本次**唯一会改变手机观感的状态**。

### 顺带发现

`main_pages.json` 里**仍然注册着 `pages/DavProbe`**，与上面 1.0.0 那节
「不注册进 main_pages.json，所以既打不开也编不进包」对不上。真因是后来做
网盘同步时从 SyncPage 链回去、**有意重新注册**的 —— 那节注释是旧的。
（`DavProbe` 也加了限宽。）

### 1.0.4 出包（2026-10-13 已完成）

- [x] 大屏槽截图 3 张，**正好 1920×1280（3:2）** 放 `store/screenshots/大屏/`
      （首页多列 / 应用吃满画布 / 设置限宽居中）；折叠屏合上一张进手机槽
      （`lian-08-折叠屏合上.jpeg`）。拍法：
      `$CLT -start zimiao_pad` / `$CLT -instance zimiao_fold -foldedState open|close`
- [x] 截图 04 重拍（旧图停在 1.0.3/9325b66）：现在显示
      1.0.4 (1000004) + `b5ac222`，无 `+`
- [x] 补 tag `v1.0.1`–`v1.0.3` + `v1.0.4`。
      **注意指到哪个提交**：不是"改号那次提交"，是 `BUILD.json` 里记的
      **出包那一刻**的 commit（和 v1.0.0 指 f6d8dad 同一条规矩）——
      v1.0.1→24a6ca5、v1.0.2→918142f、v1.0.3→9325b66、v1.0.4→b5ac222
- [x] 终版：`releases/1.0.4/奁-1.0.4.app`（872558 字节，sha256 `c5291ff2…`，
      commit `c39343d`，`gitDirty: false`）；`store-check.sh lian` → **没有硬伤**
      （含大屏槽 3 张「正好 1920×1280，3:2」）。
      **重出过一次**：先在 `b5ac222` 上打的（873818 字节 / `00228e3d…`），
      之后修掉 `readManifest` 那处误报日志并在 `c39343d` 重出、tag 跟着移 ——
      1.0.4 当时还没提到 AGC，所以这条规矩没破（包的 commit 与 tag 仍然一致）
- [x] 真机 ALN-AL10 覆盖安装 1.0.4（debug），数据全在
- [x] AGC 上传 `奁-1.0.4.app` 提审（versionCode 1000004 > 1000003 ✓），
      2026-10-13 已提交。
      ⚠️ **要核对传的是哪一份** —— 1.0.4 重出过一次，两个包的 versionCode 都是
      1000004，AGC 上只能靠**字节数**分辨：
        · 终版（要传的）：872558 字节，sha256 `c5291ff2…`，commit `c39343d`
        · 废弃（重出前）：873818 字节，sha256 `00228e3d…`，commit `b5ac222`
      传错的那份只差一处 hilog（用户看不到），功能完全一样 —— **不值得为此
      重来一轮审核**。但要心里有数：真机上若还看到 16 条
      「缺少 manifest.json，跳过」，那份就是旧的。
- [ ] 提审时把 `store/listing.md` §八 的**同步测试账号**填进 AGC 的
      「审核备注 / 测试信息」—— 上一轮审核机器复现过"升级不清沙箱"，这次
      声明了 tablet，商店可能会弹**大屏槽**（材料已备好）
- [ ] 审核结束后：在坚果云端**撤销** §八 那条应用密码

### 1.0.4 里值得单独记的两笔

**一、首页列数改过一次（看完真机才改对）。** 第一版 `LANE_MIN = 260`，
理由是"保证手机上恒为 1 列"—— 那个理由没错，但 1440vp 的平板会排 5 列、
每列 270vp，**比任何手机上的卡片都窄**。平板该显示更多或更大的内容，
不该把同一个卡片压小。现在 `LANE_MIN = 320`（卡片钉在手机的量级），
并且**窄屏显式写 1 列**而不让它算 —— 让 `lanes` 自己算的话，**横过来的
手机**也算得出 2 列，手机横屏就成了一次没验过的改版。见 `Tokens.ets` 注释。

**二、`metaViewport` 是这件事的承重墙，不是可选优化。** 平板 UA 里没有
`"Mobile"`，ArkWeb 默认不解析 viewport meta —— 应用声明的
`width=device-width` 被静默忽略，页面按默认布局宽度排版再缩放。
**页面上看不出任何错误**，而"应用吃满画布"永远不会发生。

### 修掉一条会误导人的同步日志（2026-10-13）

真机启动日志里 `AppRegistry: 缺少 manifest.json，跳过` 连着 16 条，
而 `filesDir/apps/` 里只有 6 个目录 —— 看起来像"磁盘上有一堆坏掉的目录"。

**那个判断是错的，真因在 `readManifest` 的判据上。**

`readManifest` 被当成"本机装没装这个应用"的**探针**用：`SyncEngine` 有四处
拿远端来的 appId 直接问它（`appIds()` 的集合是
`本机装了的 ∪ 本机有数据的 ∪ 远端有的`）。**远端有、本机没装，是正常状态**，
而且在总数里往往占多数 —— 这台手机上就是 6 本机 + 16 仅远端 = 22。

判据写成"manifest 文件在不在"的话，每轮自动同步都为每一个"仅远端"的应用
刷一条警告。**这把我自己引去查了一个并不存在的问题**（先怀疑沙箱里真有
16 个看不见的目录，逐个 user id、逐条日志排了一遍才发现方向错了）。

改成按**目录**判：目录不在 = 没装（静默，正常）；目录在、manifest 不在 =
"半个应用"（警告，`scan()` 防的就是这个）。前提是 `remove()` 删的是整棵
目录，所以移除过的应用不会留下空目录冒充"半个应用" —— 已核。

**顺带纠正一个我先前写错的结论**：当时记的"可能让同步把不存在的东西当
『本机装了』往网盘写"是**错的**。四个调用点在 `readManifest` 返回 null 时
全都是**直接返回、不碰远端** —— `syncCode` 那句注释写得很明白：
「本机没有这个应用的代码 → **这时绝不动远端的代码**」。没有数据风险。

**验证**：真机 ALN-AL10 装机复跑，警告 **16 → 0**，同步结果逐字不变
（`22 个应用，0 有变化，22 跳过，0 处冲突，0 个出错`）。
"半个应用"那条分支没法在设备上造（`hdc shell` 读得了沙箱、写不了），
它靠的是个平凡性质：`scan()` 的 appId 来自 `listFileSync(dir)`，
目录必然存在，所以照样会响。

---

## 〇、1.0.1 打回 → 1.0.2 修复（2026-10-10）

审核意见原文：

> 修改建议：请提交正式版本。您可参考《审核指南》第3.4项
> 测试信息：测试步骤：首次进入，有非示例的数据记录

### 真因：包是干净的，脏的是**审核机上的旧沙箱**

先把 1.0.1 的包逐项翻了一遍（`releases/1.0.1/奁-1.0.1.app`）：

| 检查项 | 结果 |
|---|---|
| `module.json5` | `buildMode: release`、`debug: false`、1.0.1 / 1000001 ✓ |
| `rawfile/apps/`（内置「清单」） | 不存在 ✓ |
| 随包相册的 `doc_storage` | **0 行**，首启无存档 ✓ |
| 全包搜「电梯 / 小司机 / 测 $gte / com.example.demo」 | 零命中 ✓ |

**首启干净却仍被判「有非示例的数据记录」，只剩一种解释 —— 升级不清沙箱。**
装过 1.0.0 的设备（审核机就是）再装 1.0.1，`AppRegistry.scan()` 扫的是沙箱
而不是包，于是 1.0.0 铺下的两个旧示例**原样留在首页上**：

- `capsule.app-81ff9308`「电梯游戏」—— 带着开发时真人玩的存档
  （`{"score":71,"badges":[5,10,20,35,50],"people":[…]}`），卡片上写着
  「带 1 项存档数据」（已从 `releases/1.0.0/奁-1.0.0.hap` 里解出来核对）
- `com.example.demo`「示例 · 清单」—— 占位文字带「测 $gte」的开发痕迹

1.0.1 做到的只是"**不再随包**"；旧副本不会自己消失（上一节末尾那句
「长按移除即可」指望的是用户，审核员不会替你删）。

### 修复：`RetiredSamples` 首启清退

新增 `entry/src/main/ets/services/RetiredSamples.ets`，在 `LianHost.init()`
里、三个导入器和首页 `scan()` **之前**跑一次：

- **只删代码目录、数据一个不动** —— 和「移除应用」同语义（`AppRegistry.remove`）。
  卡片没了就过了审核；万一用户真玩出过成绩，重新导入同名 `.capsule` 得到同一个
  appId，存档原样回来
- **只扫一次**（`preferences` 记旗标 `retired.samples.cleaned`）—— 不记的话，
  用户以后自己导入电梯游戏，下次冷启会被悄悄吃掉
- **名字护栏**：appId 撞上但 manifest 里的名字对不上，说明是用户自己导入的
  另一个应用，跳过
- 名单只收**随过已提交市场的构建**的示例（目前就上面两条）；0.1.x 开发期的
  四种 HTML 示例从未出过市场，不代劳清理

版本 1.0.1 → 1.0.2（versionCode 1000001 → 1000002）。

### 1.0.2 出包复核（2026-10-10）

- `releases/1.0.2/奁-1.0.2.app`（1444775 字节，release 编译 + 验签通过）
- 包内 `versionName 1.0.2 / versionCode 1000002`；三个随包示例 md5 与 1.0.1
  一致（**内容没动，动的只有容器**）
- `modules.abc` 里搜得到 `retired.samples.cleaned`（清退逻辑真的编进去了）
- `store-check.sh lian` → 没有硬伤

### 升级冒烟：模拟器上完整复现审核机路径（2026-10-10）

模拟器实例 `lian_test`（HarmonyOS 7.0.0 phone，26.0.0）。**用真包**，
不临时改源码 —— 装的就是 `releases/` 里那两个 release 签名的 hap：

| 步骤 | 结果 |
|---|---|
| 1. 装 **1.0.0 真包**（复现审核机状态）→ 首启 | 首页 4 件：电梯游戏「**带 1 项存档数据**」+ 示例·清单「演示 collection / assets / meta …」+ 两种格式 + 随手记 |
| 2. 进电梯游戏 | 显示「**已接送 71 位**」+ 5 枚徽章，3 位小朋友在等电梯 —— 审核看到的「非示例的数据记录」原样复现 |
| 3. 覆盖装 **1.0.2** → 过隐私门槛 → 首启 | 首页 **3 件**：相册 / 奁·三种格式 / 随手记 —— 两个旧示例都没了 |
| 4. hilog | `RetiredSamples: 已清退旧随包示例「电梯游戏」（1.0.0 的 samples/demo-capsule.capsule，数据保留）`；「示例 · 清单」同 |
| 5. 沙箱 `files/apps/` | 只剩 `bento.app-411ab964` / `capsule.app-005b7f71` / `html.app-14768324` |
| 6. 强杀重开 | 日志**无**「清退」；`preferences/lian-settings`：`retired.samples.cleaned=true` —— 只扫一次生效 |
| 7. 数据保留（拉 `lian.db` 直接查） | `doc_records` 里 `capsule.app-81ff9308 / elevator_game_v2` 存档仍在：`"score":71,"badges":[5,10,20,35,50]` —— 只删了代码 |

证据截图在 `~/harmony/apps/lian/store/evidence/`（1.0.2- 前缀三张）。

> 备注：模拟器首次启动要求接受《HarmonyOS Emulator 软件许可协议》；本机
> （harmony-new 这套工具链）在 `~/Library/Caches/Huawei/Emulator26.0/.emu_config`
> 里记这个状态，与 `~/.cache/Huawei/Emulator26.0/.emu_config`（10-03 已同意过）
> 是两个文件。已在两处都置为 agree。

### 随包示例换血：相册 → Todo List（2026-10-10，同日）

随包 `.capsule` 示例从「相册」换成桌面版 Capsule 导出的「Todo List」
（记录型应用，比图片更贴"数据落在沙箱里"这件事）。

**顺带修了一个真问题：`.capsule` 的导入不读 `doc_records`。** 导出路径
是写的（`CapsuleExporter`），导入路径却丢掉 —— 往返丢数据，桌面版导出的
演示应用（Todo List / Recipe Book / Expenses Tracker）导进奁全是空壳。
`RdbManager` 的表注释早就写着「导入 .capsule 时可以直接搬行」，这次兑现：
新增 `importBundleRecords`，行只在不存在时插（`INSERT OR IGNORE`，和资产
同约定），集合名过 `assertCollectionName` 校验，卡片描述相应变成
「带 N 条记录」。

- 新工具 `tools/make-todo-sample.mjs`：从导出的原件（`sample-src/todo-src/`）
  打随包示例 —— 默认删记录、删 `ai` 权限声明、删界面里的 AI 按钮
  （奁没有 AI 能力，不给"按了只会报不可用"的按钮）；`--keep-records`
  出验证版。三处删改都有断言钉住模板，模板一变就报错退出
- `RetiredSamples` 名单加「相册」（`capsule.app-005b7f71`）—— 老设备
  升级时清退（数据保留）
- `RetiredSamples` 旗标改为**每条一个**（`retired.cleaned.<appId>`）：
  整张名单一个旗标有洞 —— 往名单里加条目时，已经扫过的设备不会重扫
- 商店截图 01/02/03 重拍（旧三张里还有相册）

验证（模拟器 `lian_test`，release 真包）：

| 版本 | 结果 |
|---|---|
| 带记录的验证版 | `首次导入 … 记录 4 条`；进应用看到 4 条待办 + "3 items left"、无 ✨；「相册」被清退（日志 + 首页消失） |
| 出货版（不带记录） | 全新安装 → 门槛 → 首页三件（Todo List / 三种格式 / 随手记，卡片「Capsule 应用」）→ 进应用空列表（"No tasks found"）；手工加 3 条待办，落盘与渲染都正常 |

> 顺带确认了一条悬案：`Theme.ets` 里"ArkWeb 吃不吃 `setColorMode`"——
> **不吃**。容器切深色后，Web 内容里的 `prefers-color-scheme` 仍报 light
> （系统色模式也不变），截图 02 因此是深色容器 + 浅色内容。要修得给
> Web 组件配 `darkMode()`，是另一件事，这次不动。

**真机复验（ALN-AL10，2026-10-10 18:33）**：手机上装的是 1.0.0（debug 签名，
审核机残留的真实写照），用 debug 包覆盖安装（保数据）→ 启动日志：

```
RetiredSamples: 已清退旧随包示例「电梯游戏」（1.0.0 的 samples/demo-capsule.capsule，数据保留）
RetiredSamples: 已清退旧随包示例「示例 · 清单」（≤1.0.0 的 rawfile/apps/）
CapsuleImporter: 更新已有应用 随包示例 demo-todo.capsule → capsule.app-60dc56f7（保留用户数据，记录 0 条）
```

最后一条是"更新"而不是"首次导入"：这台手机上用户自己导入过一份 Todo List
（同名 → 同一个 appId），随包示例只更了代码、他自己的记录原样保留 ——
正是"代码与数据分离"该有的样子。首启出现隐私门槛（1.0.0 没有这道门）。

### 1.0.2 → 1.0.3：修「驼峰集合名打开即半死」（2026-10-10 晚）

用户报：`Time & Billing.capsule` 导进奁后「按进去不能正常显示」——界面
只剩静态壳（页脚都在），下拉、统计、按钮全是死的。

**排障第一步就卡住**：页面里的错误在设备上完全不可见（ArkWeb 的 console
不落 hilog，`hdc shell hilog` 里什么都没有）。所以先补了一块能力：

- `capsule-shim.js` 挂 `window.onerror` / `unhandledrejection` 转发；
- `CapsuleBridge.pageError` 落 hilog（tag `LianPage`）。

有了它，真凶一行就出来了：

```
LianPage: 页面异常: Uncaught Error: 集合名非法（小写字母开头……）: timeEntries
```

**真因**：奁的集合名白名单只认小写（`^[a-z][a-z0-9_]{0,31}$`），而桌面版
Capsule 允许驼峰 —— `timeEntries` / `invoiceItems` 这类名字在导出的应用里
很常见。应用在 `collection('timeEntries')` 这行被垫片拒绝，**启动脚本断在
那里**，后面全没执行（`loadAll`、事件绑定、boot 都在它后面），界面自然只剩
静态壳。Recipe Book / Expenses Tracker 只要用了驼峰同样中招。

**修复**：两边同步放开为 `^[A-Za-z][A-Za-z0-9_]{0,31}$`（`RdbManager` 的
`COLLECTION_NAME_RE` + 垫片 `makeCollection`）。集合名只作为绑定参数进 SQL
（单表设计，名字进的是列值不是表名），大写没有注入面。

**验证**（模拟器，release 包）：修前复现（Project 下拉空、Unbilled `—`，
日志见上）；修后 Time & Billing 完整渲染 —— Project 下拉有「Acme Studios ·
Brand Identity & Web A」、Unbilled `$1,424.00 + €0.00`、上次停留的 Timer
标签与 2 月 2–8 那周都从存档恢复。`pageError` 转发保留为常设能力。

版本 1.0.2 → 1.0.3（versionCode 1000003）。

### 同步审核账号材料（2026-10-10 晚）

模拟器上用审核账号（release 包、无内置配置）把「设置 → 网盘同步 →
同步设置」整条路走通：

| 步骤 | 结果 |
|---|---|
| 保存 | 已保存 |
| 测试连接 | ✓ 连接网盘（https://dav.jianguoyun.com/dav/）· ✓ 工作目录（`<目录名>/` 已就绪）· ✓ 读回比对（上传下载逐字节一致）|
| 立即同步 | 同步完成：4 个应用有变化，0 个未变 |

材料（含账号与应用密码）写在 `store/listing.md` §八 —— **listing 不上网、
不进仓库**（`build-pages.sh` 明确跳过），审核结束后在坚果云端撤销那条
应用密码。证据截图：`store/evidence/1.0.3-同步测试-三项通过-同步完成.png`。

> 排查记录：第一次测试出 401，用 curl 在电脑上验证同一组凭据
> （PROPFIND → 207）后确认**凭据没问题**；用「眼睛」显示明文核对密码
> 重新保存后三项全过 —— 那次 401 是模拟器上 uinput 输入密码的瞬态，
> 不是代码缺陷。

出包与材料（2026-10-10 19:30）：

- 终版：`apps/lian/releases/1.0.3/奁-1.0.3.app`（868691 字节，
  sha256 `5cc3828a…`，commit `9325b66`，`gitDirty: false`）
- 截图 04-设置 重拍（旧图停在 1.0.0/Oct-08 的构建戳）：现在显示
  1.0.3 (1000003) + `9325b66`，已装应用 3 件
- `store-check.sh lian` → 没有硬伤
- 真机：ALN-AL10 已装 1.0.3（debug），Time & Billing 在那台机上同样
  恢复正常（用户导入过的那份数据还在）

### 1.0.2 提交前还要做的

- [x] commit `0f84c62` + 在 harmony-new 重出市场包（2026-10-10 17:53）——
      终版：`apps/lian/releases/1.0.2/奁-1.0.2.app`（1444749 字节，
      sha256 `7b838e26…`，BUILD.json `gitDirty: false`）。早前在 `~/harmony`
      打的那份（dirty）已删，避免两份同版本包
- [x] 终版包复验：`versionCode 1000002`、示例 md5 未变、`modules.abc` 含
      `retired.samples.cleaned`；**全新安装**（卸载重装同一个 hap）→ 隐私门槛 →
      首页 3 件（证据：`store/evidence/1.0.2-全新安装首页-三个示例.png`）
- [ ] AGC 上传 1.0.2 提审（versionCode 1000002 > 1000001 ✓）。上传软件包时
      使用场景选**「测试和正式上架」**，别选「仅测试」—— 3.4 的
      「请提交正式版本」也指向这里

---

## 〇、1.0.0 打回 → 1.0.1 修复（2026-10-09）

2026-10-09 收到审核意见，四条全部集中在**随包示例**和**首启那一下**：

| # | 审核意见 | 真因 | 修复 |
|---|---|---|---|
| 1 | 内容含游戏玩法，与所属分类不符（测试步骤：电梯游戏） | 随包 `.capsule` 示例换成了电梯游戏 —— 它有真实游戏性，装在「工具/效率」分类的容器里被判「内容与分类不符」 | 随包示例换回**相册**；电梯游戏退出随包（源码留 `dev-samples/`，见 `sample-src/README.md`） |
| 2 | 提交的应用名称与终端显示、最近任务不一致（指南 1.20） | AGC 控制台里填的名称与设备显示名「奁 lián」不完全一致 | **改 AGC 控制台的「应用名称」**为 `奁 lián`（一字不差）；设备侧代码不动 —— 桌面 / 最近任务本来就显示「奁 lián」 |
| 3 | 应用含有测试数据：首次进入有非示例的数据记录（指南 3.4） | 电梯游戏随的那份存档是**开发时真人玩的记录**（分数、徽章、人员列表），不是示例数据 | 相册重打**不带 `--seed`**：`doc_storage` 0 行，首启干净，卡片显示「Capsule 应用」 |
| 4 | 首次启动未以显著方式提示阅读隐私政策（指南 7.5） | 设置页里一直有隐私一节和完整版链接，但**首启没有任何提示** —— 审核看的正是首次进入 | 新增首启隐私门槛：`services/Privacy.ets` + `pages/Index` 的 `privacyGate()`；未同意进不了应用，「不同意」退出 |

细节：

- **版本 1.0.0 → 1.0.1**（versionCode 1000000 → 1000001）。市场侧要求
  重提的 versionCode 必须大于上一版。
- `sample-src/README.md` 重写了：随包示例的打包命令（不带 seed）、为什么
  不带 seed、开发版怎么打（加 `--seed`，产物只放 `/tmp` 或 `dev-samples/`）。
- 相册 `demo-capsule.html` 里「文字是预置的」那两处文案一起改了 —— 不带
  seed 时那段说明根本不渲染，留着就是错的。
- 顺带移出**内置示例「清单」**（`rawfile/apps/com.example.demo`，首启由
  `AppRegistry` 铺进沙箱）：审核没点名，但占位文字带「测 $gte」、有
  `#diag` 调试区、描述是「演示三个 API」，同属开发痕迹。源码留
  `dev-samples/builtin-demo/`。
- 打回当天工作区里 `entry/oh_modules/lianSync` 软链接被外部同步工具吞掉了
  （编译报 `Cannot find module 'lianSync'` 才暴露），`ohpm install` 恢复；
  三个脚本的 exec 位也被吞过，`chmod +x` 恢复。**工程在 Nutstore 同步目录
  里，`oh_modules/` 和可执行位要盯着。**
- 升级路径：`CapsuleImporter` 每次启动扫随包示例，相册是新名字 → 新
  appId，**装了 1.0.1 直接多出一个相册**，不用卸载重装。电梯游戏作为用户
  应用留在设备上，长按「移除」即可（数据仍保留）。

### 1.0.1 提审前还要做的

- [x] 出市场包：`releases/1.0.1/奁-1.0.1.app`（1444255 字节，release 编译 +
      验签通过，BUILD.json `gitDirty: false`，gitCommit `24a6ca5` —— 内置示例
      移出随包后重出过一版，这是最终那个）
- [x] 重拍截图 01 首页 / 02 相册运行 / 03 长按菜单 / 06 权限
      （旧四张里有电梯游戏；04/05/07 没动，仍有效）
      —— 2026-10-09 模拟器实拍（1320×2232 → 缩放 1080 宽、上下各补 47px
      纯黑到 1080×1920），`store-check.sh` 复检 7 张全过
- [ ] AGC：应用名称改成 `奁 lián`，上传 1.0.1，提审

出包后整包复核（2026-10-09）：包内 `versionName 1.0.1 / versionCode 1000001`；
随包相册 `doc_storage=0`、`app_assets=6`，md5 与仓库源一致；全包搜
「电梯 / 小司机 / 游戏」均无匹配；`privacy.agreed` 与「同意并继续」出现在
`modules.abc` —— 门槛真的编进去了。`~/harmony/bin/store-check.sh lian`
→ 没有硬伤。

首启门槛冒烟（模拟器 127.0.0.1:5555，调试包，2026-10-09）：首启显示门槛 →
同意进首页（相册卡片显示「Capsule 应用」，无存档）→ 强杀重启直进首页；
删掉 `preferences/lian-settings` 后门槛重现；「不同意」→ 进程退出、任务
销毁、回桌面，且不写状态（再启动仍是门槛）；门槛上「查看《隐私政策》
全文」→ 系统浏览器打开公开页。证据截图在
`~/harmony/apps/lian/store/evidence/`。

> 注：首启首页出现过「示例·清单」—— 它不是旧会话残留，是**随包内置示例**
> （`rawfile/apps/com.example.demo`）。该示例随后从 1.0.1 移出随包（见上）；
> 设备上已铺下的旧副本不会自动消失，长按移除即可 —— 和电梯游戏同一处理。

---

## 〇、上架就绪（2026-10-07）

`~/harmony/bin/store-check.sh lian` → **没有硬伤**。

| 项 | 状态 |
|---|---|
| 提审整包 | `~/harmony/apps/lian/releases/0.1.15/奁-0.1.15.app`（213KB，发布签名 + 验签通过） |
| 图标 | 216 / 512 / 1024（`tools/make-icons.mjs` 重新渲染） |
| 截图 | 6 张 1080×1920 |
| 隐私政策 | https://songwupei.codeberg.page/lian-harmony/privacy/ |
| 应用描述 | `~/harmony/apps/lian/store/listing.md` |
| 源码 | https://codeberg.org/songwupei/lian-harmony （MIT） |

### 这一节里最该记住的一件事：发布签名**不需要重新申请证书**

之前记的是「缺 `lianRelease.p12`，AGC 只在创建证书时让下载一次，必须新建一张
发布证书」。**这个结论是错的。**

AGC 签发证书用的是**我们提交的 CSR 里的公钥**，私钥从头到尾只存在本地那一份
`lian-debug.p12` 里，AGC 那边没有也不需要。「只能下载一次」针对的是 AGC 代为
生成密钥对的情形 —— 我们不是那种。

证据：`lian-release.cer` 的叶子证书和 `lian-debug.p12` 里的证书，
公钥 sha256 前 8 字节都是 `e99d3b81829b9098`。habit 和 zimiao 用的也是这个办法。

所以 `tools/build-and-sign.sh --release` 现在直接用 debug 私钥库配发布证书，
并自动验签、自动打 `.app` 整包。**这个误判如果没被推翻，会白白多花一轮证书申请。**

### 顺带修掉的两个工程债

- **`BuildProfile.ets` 不再跟踪** —— hvigor 生成的，代码里没人 import 它，
  但每次 `--release` 编译都会把它从 debug 改成 release，工作区永远是脏的。
  `BUILD.json` 里那句「打包时工作区有未提交改动」因此一直是噪音。
- **`design-system.css` 移出版本库**（含历史）—— 它是桌面版 Capsule 的资源，
  不是本项目的代码。改成 `tools/fetch-design-system.mjs` 从本地安装包提取。
  历史也重写了：整个对象库里它出现 0 次。备份在
  `~/NutstoreFiles/2-Code/.lian-app-backup-20261007-1552`。



导出的三条路径现在都工作了：

| 触发方式 | 走哪条 | 状态 |
|---|---|---|
| 应用调 `capsule.file.save()` | 桥接 `fileSave` → 系统保存框 | ✅ |
| 网页调 `showSaveFilePicker()` | 垫片接管 → 同上 | ✅ |
| `<a download>` / blob 下载 | 原生下载器 → 同上 | ✅ |
| 长按卡片 → 导出 | 容器打包 → 同上 | ✅ |

恢复步骤见 `HANDOFF.md` 第一节。

**还没做的**：`.capsule` 里的资产、坚果云同步。

---

## 〇、刚做完的（2026-10-06 下午）

### bento 运行时更新 —— 结论是**不是代码缺陷**

上午的现象：更新报"连不上 `bento.page`"，耗时正好 10.043 秒（= 我设的
`connectMs: 10000`）。当时怀疑 rcp 不可用或权限不对。

**做了对照实验**（同一个 URL，`rcp` 和 `net.http` 两条通路各发一次 GET）：

```
[自检] OK rcp      https://www.baidu.com/                         | HTTP 200，2443 字节，183ms
[自检] OK net.http https://www.baidu.com/                         | HTTP 200，2349 字符，119ms
[自检] OK rcp      https://bento.page/releases/.../Bento_Slides   | HTTP 200，696433 字节，1889ms
[自检] OK net.http https://bento.page/releases/.../Bento_Slides   | HTTP 200，695929 字符，1801ms
[自检] OK rcp      https://dav.jianguoyun.com/dav/                | HTTP 401，0 字节，239ms
[自检] OK net.http https://dav.jianguoyun.com/dav/                | HTTP 401，0 字符，256ms
```

**六条全通**，包括失败的那个 URL 和坚果云入口。三条假设（rcp 不可用 / 权限
不对 / 域名到不了）全部推翻。直接调 `downloadText()` —— 就是失败的那个函数
本身 —— 1.5 秒下完 696KB。

**所以上午那次是瞬时的网络故障**，不是缺陷。为一次抖动去改代码是错的。

### 但顺带修了两个真实的健壮性问题

1. **`writeText` 改成原子写**（临时文件 + `fsync` + `rename`）
   原来是 `TRUNC` 直接写原文件。写到一半进程被杀或磁盘满，**用户的文档就变成
   半截**了 —— 这是几万字的内容，不是缓存。`fsync` 不能省：少了它，rename
   之后掉电换来的是一个**空文件**，比截断更糟。

2. **下载失败重试**（0 / 800 / 2500ms，判据用 `DavError.retryable`）
   连接层失败（status 0）、429、5xx 都是"等一会儿就好"。为一次抖动让用户
   重点一遍不值得 —— 而且他看到的只是一句"下载失败"，不知道再点一次就行。
   401/404 不重试：只是让用户多等几秒，还会盖住真正的问题。

### 替换路径的验证（这条最有价值）

两次更新都停在 `changed=false`（"运行时已经是最新的"），也就是说
**真正干活的那十几行 —— 抽取块、拼字符串、写回 1MB 文件 —— 在真机上一次
都没执行过**。Node 上的 `tools/upgrade-bento.mjs` 验过同一套逻辑，但那是
另一份实现。

做法：备份原件 → 把 `bento-rt` 的 `data-len` 减 1（块内容不动，只是让比较
不相等）→ 跑更新 → **断言还原后与原件逐字节一致** → 不一致就自动回滚。

```
[替换] 原件 1111483 字符，篡改后 1111483，备份已写
[替换] 篡改版已写入，开始更新
运行时已更新 bento.app-8789aa18: 650078 → 650079
[替换] update 返回 ok=true changed=true
[替换] changed=true 还原一致=true 长度 1111483→1111483 | 文档内容没动
[替换] 通过，备份已清理
```

**通过。** 之后重新打开文档，bento 编辑器正常渲染（工具栏、幻灯片、田字格、
缩放全在）。

诊断代码已全部删除。网络自检留在 `pages/DavProbe.ets`（长按首页「打开文件」
进入）—— 那是它该待的地方。

---

## 一、导出 —— 已完成（用户提的 tmp 方案）

用户问过两次「电梯游戏如何导出」「capsule 如何导出」，之前完全没有出口。
现在**bento 自己的保存流程已经能工作了**。

思路是用户提的「利用 tmp 临时文件夹」，它解决的是一个**顺序矛盾**：

```
要写文件，得先知道写到哪 → 位置只有系统保存框能问出来
                        → 但保存框得先有内容才好弹（要文件名和大小）
```

拆开就绕过去了：**数据先落到容器自己的暂存目录**（不需要权限、不需要手势、
随时可做），**再把暂存文件拷到用户选的位置**。

链路：
```
bento 点保存 → showSaveFilePicker（垫片拦下，收数据进内存）
  → close() 时过桥 fileSave
  → 容器写 cacheDir/export/<名字>
  → DocumentViewPicker.save() 弹系统保存框
  → 拷到用户选的位置 → 删暂存
```

### 先验的承重假设（这一步最关键）

浏览器的 `showSaveFilePicker` 规定**必须在真实用户手势里调用**（bento 原来
就栽在这上面：它先 await 一个下载，手势在那个 await 里被消耗掉了）。
**HarmonyOS 的 `DocumentViewPicker.save()` 有没有同样的限制，SDK 里没写。**

所以先花一次装机成本问清楚 —— 从 `onCreate` 直接调（上下文里连一个触摸事件
都没有）。**结果：保存框正常弹出**。没有手势要求。这条假设成立，整个设计才成立。

### 做的时候真机抓到两个 bug

1. **桥接返回值必须裹 `{ok:true, data}` 信封。** 我直接返回了裸的
   `SaveOutcome`，垫片判成"桥接拒绝了这次调用"。后果很隐蔽：
   **文件存下来了**（文件管理器里能看到），**应用却收到错误** ——
   "未保存"黄点一直挂着，用户会以为没存上再存一遍。比存失败还糟。

2. **30 秒的桥接超时对"要人来操作"的调用是错的。** 保存要弹系统框，用户得
   翻文件树、改名字、撞上同名还得确认替换 —— 实测一次用了 **66 秒**。
   超时后同样是"文件存了但应用以为失败"。

   修法：`call()` 加一个 `timeoutMs` 参数，保存这类调用走
   `HUMAN_TIMEOUT_MS`（10 分钟兜底）。**改完复测：等 66 秒，零错误，
   保存后黄点正常消失** —— 应用自己确认保存成功了。

### 附带做的一个改进

bento 传的文件名是 `Untitled.bento.html`（它不知道文档标题）。容器知道
（就是首页上那个名字），所以在桥接层把**明确的占位符**换掉：

```
Untitled.bento.html  →  汉字笔画与运笔方法 · 一年级上册硬笔书写课程（第三课）.bento.html
```

只在主文件名恰好等于已知占位词时才换，应用真给了名字就用它的。

### 相关代码

- `services/FileExporter.ets` — 暂存 → 选位置 → 拷贝 → 清理；文件名清洗
- `bridge/CapsuleBridge.ets` — `fileSave` 方法 + `betterName`
- `resources/rawfile/v1/capsule-shim.js` — `showSaveFilePicker` 接管 +
  `capsule.file.save(name, content)` 公开 API

### `.capsule` 导出 —— 也做完了

长按应用卡片 → 导出。规则是**"导出给你的是你当初导入的那种文件"**：

| 应用格式 | 导出成 |
|---|---|
| `.capsule` | `.capsule`（界面 + 存档打包回一个 SQLite 库） |
| `.bento.html` | `.bento.html`（就是它自己那份自包含文档） |
| 内置应用 | `.html` |

用户只需要记一件事：导入什么，就能导出什么。

### 真机验证的方法值得记一笔

导出的文件落在用户选的位置（`Documents/`），而 `hdc` 以 shell 身份**读不到**
那儿 —— **一个没法检查的导出等于没验过**。所以测试时改成写进应用沙箱
（shell 能读不能写），拉回电脑上用 `sqlite3` 逐项对照原文件：

```
PRAGMA integrity_check                          → ok
.schema 与 电梯小司机.capsule 逐字 diff          → 完全一致（8 张表全在）
doc_storage 值                                  → 与原件相同（且反转义正确）
app_ui.html 与容器的 index.html                  → 逐字节相同
```

### `.capsule` 导出的已知缺口

- **资产没导出**。`.capsule` 还有 `app_assets` / `doc_assets` / `doc_asset_blobs`
  三张表存二进制附件，容器这边对应 `filesDir/assets/<appId>/`。**表建出来了
  但是空的** —— 用到 `assets.add` 的应用导出后会少附件。这是个已知缺口，
  不是"已经支持了"
- **`app_permissions` 永远是空表** —— 文档里没有对应的权限模型设计

### 下载接管 —— 也做完了（最后一条导出口）

网页里 `<a download>`、`URL.createObjectURL(blob)` 这类**根本不会碰到桥接** ——
ArkWeb 自己就把它们当下载处理了。这是最后一条，现在也接上了。

**用的是 `WebDownloadDelegate`，不是 `onDownloadStart`。** 后者在组件层是个
只读的 `Callback<OnDownloadStartEvent>`（返回 void），**没有取消能力**，
只能被告知；真正的接管点是 `controller.setDownloadDelegate()`。

流程：`onBeforeDownload` 把任务转给原生下载器落到容器暂存目录 →
`onDownloadFinish` 拿现成文件调 `FileExporter.saveExisting()` 问位置。

**为什么用原生下载器而不是 rcp**：ArkWeb 交给 delegate 的是已经解析好的请求 ——
cookie、referer、重定向它都处理得了，而 **`blob:` 的内容只存在于渲染进程，
容器侧根本没有地址可抓**。所以只能让它去下，我们只管"下到哪、下完交给谁"。

真机验证（用 `runJavaScript` 在页面里造一个 blob 下载，那是最难的一种）：

```
AppRunner:  [下载测试] 页面返回: "clicked"
DownloadHandler: 下载开始 lian-download-probe.txt → cache/download/com.example.demo/muwd45ym_ba78dd53
FileExporter:    已导出 lian-download-probe.txt（20 字节）
```

保存框里显示的是**原始文件名**（`lian-download-probe.txt`），不是我们的临时
落盘名 —— 两者分开存：落盘名要唯一（同一页连点两次不能互相覆盖），显示名要好看。

### 一个次要发现

`filesDir` 里躺着几个 1.1MB 的残file（`Untitled.bento.bento.html.crswap` 之类，
3.3MB）。`.crswap` 是 Chromium 实现 `createWritable()` 时先写交换文件、
`close()` 时原子改名用的 —— 说明**加垫片之前 ArkWeb 部分实现了
`showSaveFilePicker`**：数据写完了，卡在"没有用户手势"那一步的改名上。

文件没清（它们能说明上面这件事），但卸载应用就没了。

---

## 一之二、「分享给奁」/「打开方式」（2026-10-06 晚）

**做之前的状态：奁不会出现在文件管理器的「打开方式」和分享面板里。**
`module.json5` 只有启动器那一条 skill。

### 实现

| 层 | 改动 |
|---|---|
| `module.json5` | 加 skill：`viewData` / `sendData` + `entity.system.browsable` + `pathRegex` |
| `EntryAbility` | `onCreate` 捕获 want 里的 uri；**`onNewWant` 同样要处理** |
| `FileOpener` | 拆出公开的 `openUri()`，「＋ 打开文件」和分享共用同一条分派 |
| `Index` | `notice` 改绑 AppStorage；加 `lianReloadApps` 自增信号触发重扫 |

**`onNewWant` 不能漏。** 应用已经在后台时再分享一个文件，走的是 `onNewWant`
而不是 `onCreate`。少了它，第二次以后的分享会"打开奁但什么都不发生" ——
很容易被当成"分享功能只有第一次好使"。

**`uris` 没有按后缀匹配的字段**（只有 `scheme` / `host` / `path` / `pathRegex` /
`type` / `utd`），所以用 `pathRegex` 精确匹配结尾，而不是 `type: "*/*"` ——
后者会让奁出现在**每一个**文件的打开方式里。匹配不上的失败方式是"不出现"，
比"出现但打不开"好。

**结果传递用 AppStorage。** 导入是 `EntryAbility` 做的，而那一刻首页可能
已经画出来了、也可能还没有 —— `@State` 只能接住后一种情况。顺带加了
`lianReloadApps` 自增信号让首页重扫列表（新应用是刚出现的，它不知道）。

### 顺带挖出一个真 bug：内容嗅探从来没生效过

`FileOpener.SNIFF_BYTES` 原来是 **1024**，注释还写着"bento 的标记也在开头"。
实测：

```
第三课-汉字笔画与运笔方法.bento.html      总大小 1089616 字节
application/bento+json 第一次出现在第 3559 字节
```

**1KB 的窗口永远看不到它。** 症状极隐蔽：`.bento.html` 靠扩展名匹配能过，
所以平时看不出来；只有文件名被改过（微信转存、下载器改名）时才误判成
"不支持的格式"，用户只会觉得"这个文件奁打不开"。

改成 **16KB**（不能按实测的 3559 卡着来 —— 标记位置取决于 `<head>` 有多长）。

### 第一次实测失败，找到四个原因

用户实测：**分享面板里没有奁**。查完是四个独立的错，每个都足够让匹配失败：

**一、`pathRegex` 在没有 host 时不生效。**

文档里 uris 支持 `scheme` / `host` / `path` / `pathStartWith` / `pathRegex` /
`type` / `utd`，但 **`path*` 那三个只在 scheme 和 host 同时存在时才被评估** ——
而文件管理器发来的 `file://docs/storage/...` **没有 host**。所以第一版写的
`pathRegex: ".*\\.capsule$"` 从头到尾没跑过。

**二、自定义后缀必须先声明 UTD。**

`.capsule` 系统不认识 —— 文件解析不出类型，skill 写得再对也没有东西可匹配。
必须声明在 `resources/rawfile/arkdata/utd/*.json5`（hvigor 的
`getModuleSrcMainResourceRawfileUtdPath()` 拼的就是这个路径，目录下每个文件
都会被 `customUtds.json` 校验）。schema 在 SDK 里：
`toolchains/modulecheck/customUtds.json`。

**三、「打开方式」和「分享」必须是两个 skill 对象。**

Intent 匹配要求 want 里包含 skill 声明的**全部** entities。把
`entity.system.browsable`（打开方式）和 `entity.system.share`（分享面板）
写在一条里，两个场景都匹配不上 —— 这是那种"看起来更简洁、实际全废"的改法。

**四、分享进来的 uri 不在 `want.uri` 里。**

- 「打开方式」（`viewData`）：uri 直接就在 `want.uri`
- 「分享面板」（`sendData`）：`want.uri` 是**空的**，文件在
  `systemShare.getSharedData(want)` 返回的 `SharedRecord[]` 里，而且**是异步的**

只处理前一种的话，分享进来的文件表现为"打开了奁但什么都没发生"，
日志里连 uri 都是空的 —— 很容易往"skill 没配好"的方向白查。

### `.bento.html` 的固有代价

它的后缀是 `.html`，系统按 `general.html` 认，再声明一个自定义 UTD 会和标准
类型撞。所以只能拿 `general.html` 去匹配 —— 代价是**奁也会出现在普通网页
文件的打开方式里**。

这个代价可以接受：奁本来就是单文件 HTML 应用的容器，"用奁打开一个 html"
是通顺的。但要知道这不是 bug。

### 已真机验证

用 `aa start -U <uri>` 模拟（绕开分享面板，直接测 want 链路）：

```
[分享] uri=/data/storage/el2/.../apps/bento.app-8789aa18/index.html
BentoImporter: 已更新 index.html → bento.app-8789aa18 (1111483 字节)
[分享] 结果: 已更新文档「汉字笔画与运笔方法 · …」
```

首页提示条正确显示，列表正确刷新。正常启动时走的是
`[分享] 没有分享数据（正常启动）`，不影响原有流程。

### 第二次实测仍然失败 —— 真因是自定义 UTD 没注册

改了上面四条之后**还是**不在分享面板里。这次没有继续猜，做了两件事：

**一、拆了这台设备上两个能正常工作的应用。**

```
微信 ChatShareAbility : entities: []  actions: [sendData]
WPS  DocumentAbility  : entities: []  actions: [viewData, sendData]
```

**两个都留空 entities。** 而 Intent 匹配要求 want 里包含 skill 声明的**全部**
entities —— 分享面板的 want 里没有 entities，所以我写的
`entity.system.share` / `entity.system.browsable` 直接把匹配卡死了。

**二、加了个能自己验的探针。**

`getUniformDataTypeByFilenameExtension('.capsule')` 问系统"这个后缀你认成什么"：

```
[UTD] .capsule     → flex.zh45depjomnqxa43vnrsq      ← 不是我们声明的！
[UTD] .bento.html  → flex.zh45depjomjsw45dpfzuhi3lm
[UTD] .html        → general.html
```

**`flex.` 前缀 = 动态类型 = 声明没生效。** 这个信号极易误读 ——
`getUniformDataTypeByFilenameExtension()` **查不到时不报错**，而是按入参
生成一个 `flex.*` 返回。所以"有返回值"不等于"类型存在"。skill 里写
`utd: "com.songwupei.lian.capsule"` 实际是在匹配一个不存在的类型。

修了两处（一起改的，没单独验是哪个起的作用）：文件名 `lian.json5` →
**`utd.json5`**、`BelongingToTypes` `general.object` → **`general.file`**
（官方 FAQ 的例子用的是后者）。改完：

```
[UTD] .capsule     → com.songwupei.lian.capsule      ✓
[UTD] .bento.html  → com.songwupei.lian.bento        ✓
[UTD] .html        → general.html
```

**顺带发现 `.bento.html` 不会落到 `general.html`。** 系统把 `bento.html`
**整体**当后缀看，匹配不上普通的 `.html` 规则，会造一个 `flex.*`。
所以原来那条 `utd: "general.html"` 一个 bento 文档都匹配不上，却会让奁
出现在所有普通网页文件的分享列表里 —— 两头不讨好。

现在给 `.bento.html` 单独声明了类型，匹配变**精确**：只有 `.capsule` 和
`.bento.html` 会命中，普通 `.html` 不受影响。

**待用户再测一次**：分享面板里现在出不出奁。UTD 注册这一环已经用探针
确认过了，剩下就是匹配维度对不对。

---

## 一之三、模板进奁（html-anything）

`github.com/nexu-io/html-anything`，**Apache-2.0**，75 个 skill 模板。
每个模板自带 `example.html` —— 预渲染，不需要 Agent。

### 关键事实：只有 38/75 是自包含的

另外 37 个（包括 `doc-kami-parchment`、`deck-swiss-international`）引用了：

```html
<script src="https://cdn.tailwindcss.com">
<link href="https://fonts.googleapis.com/css2?...">
```

**这两个域会被 CSP 挡掉**（`script-src` / `style-src` 都不含 `https:`，
和真版 Capsule 对齐）。已真机验证，见 `NOTES.md` 四之六。

**所以那 37 个必须先 monolith 离线化才能进奁 —— 硬要求，不是优化建议。**
反过来说，这也说明"自包含"是 `.capsule` 应用的一条隐含约束，
以后自己写模板时要知道。

### `tools/pack-capsule.mjs`

电脑端把 HTML 打成 `.capsule`（Node 内置 `node:sqlite`，不依赖任何东西）。
直接吃 skill 目录，名字从 `SKILL.md` 的 frontmatter 读：

```bash
node tools/pack-capsule.mjs <skill目录>... -o <输出目录>
```

产物用 `sqlite3` 验过：`integrity_check` 全 ok、schema 与真实 `.capsule`
对象一致（差别仅缩进）。和 `CapsuleExporter` 是同一套 schema。

### 已进随包样品、真机验证过

| 模板 | 中文名 | 真机结果 |
|---|---|---|
| `meeting-notes` | 会议纪要 | ✅ 内边距、字号、头像圆片、勾选全对 |
| `invoice` | 可打印发票 | 已导入，未逐个看 |
| `kanban-board` | 看板 / Kanban | 已导入，未逐个看 |
| `doc-kami-parchment` | Kami 羊皮纸文档 | 故意留的 CSP 对照样本 |

挑的原则是**自包含 + 窄屏友好**。刻意避开大部分 slides 模板 ——
它们是按桌面投屏设计的（`deck-presenter-mode` 还是方向键导航），
手机上栅格会崩。这条判断需要逐个看才能确认。

### 下一步

- 把另外 35 个自包含模板也转过来（一条命令的事）
- 那 37 个走 monolith 离线化 —— **要先在电脑上验一遍断网打开样式不崩**
- 「方式二」：给模板加占位符（`{{title}}` / `{{content}}`），
  在奁里做"选模板 → 填内容 → 生成新应用"。**HTML 转义别忘了**，
  用户输入里的 `<` `>` 会破坏结构

---

## 二、其余待办

### 坚果云 WebDAV

- 探针页写好了，**需要用户填账号密码**（我代不了）
- 应用密码 ≠ 登录密码，在坚果云网页版「账户信息 → 安全选项」生成
- 自检已经证明**网络层通**（`dav.jianguoyun.com` 返回 401 = 连上了，只是没认证）
- 探针过了才谈得上真正的同步（`WebDavClient` / ETagCache / SyncService）

### 小项验证（不需要写新代码）

- [ ] 深色模式切到深色时，**H5 内容**是否跟着变（容器壳变了是确认过的）
- [ ] 电梯游戏跑到 20 层后楼层线是否还画得出来
- [ ] 首页长按 → 移除应用，数据是否真的保留
- [ ] `WriteBatcher` 合并效果埋点（`batchCount` 有了，缺快速连点测试）
- [ ] 应用隔离：让示例请求 `lian://com.other.app/secret.txt`，应被拒

### 工程债

- ~~**`design-system.css` 的来源要单独考虑**~~ —— **已处理（2026-10-07）**。
  它是从桌面版 Capsule 的 `.deb` 里提取的，不是本项目的代码，现在不进版本库
  （**含历史**），改由 `tools/fetch-design-system.mjs` 从使用者本地的安装包提取。
  这样做的前提是：应用和宿主共用同一份设计 token 是**运行时**需求，不是编译
  需求 —— 缺了它工程照样编译，只是导入的应用会整片样式失效。

- **`rawfile/samples/` 的体积** —— 2026-10-07 实测 **160KB**，不是原来记的
  1.5MB（那个数字大概是量了解压后的 bento 文档）。HAP 总共 556KB，所以它占
  约 29%。
  **不再是"发布前移除"的硬要求** —— 前提变了，结论也要跟着变：它带来的是
  "第一次打开就有 4 个应用可以点"的开箱体验，对一个**价值不容易一眼看懂**的
  应用来说这份体验是有用的。代码里也早就按"没有 samples/ 目录"写了
  （`CapsuleImporter` / `BentoImporter` 都把它当可选项）。
  要减体积随时可以删，但不是必须删。

- ~~**`DavProbe` 页面**是临时的~~ —— **已在 v0.1.13 的「上架清理」里处理**。
  首页那个隐藏手势已移除，页面**不注册进 `main_pages.json`**，所以既打不开也
  编不进包（`entry` 的 `main_pages.json` 只有 Index / AppRunner /
  AppPermissions / Settings 四个）。文件本身留着，同步功能落地时还有用。
  **我一度以为它还在发布版里，是错的** —— 判断依据应当是 `main_pages.json`
  这个注册表，不是文件在不在。
- **权限模型** —— `.capsule` 里有 `app_permissions(permission, reason)` 表，
  文档里没有对应设计

### 没开始的大块

同步层（华为账号 / SyncService / 加密 / Merkle 验签）、简 App、`.lian` 打包
工具链、应用市场。

---

## 三、环境备忘

```bash
source ~/harmony/env.sh
hdc tconn 192.168.43.1:<端口>                          # USB 线有问题，走无线
cd apps/lian && ./tools/build-and-sign.sh --install    # 编译+签名+装+启动
node tools/verify-sql-design.mjs                       # 35 项断言，不需要设备

hdc shell uinput -T -c <x> <y>                         # 点击
hdc shell "uinput -T -d <x> <y>; sleep 1; uinput -T -u <x> <y>"   # 长按
```

**抓日志一定要用实时流**，事后 `hilog -x | grep` 会被 ArkWeb 的噪音冲掉：
```bash
hdc shell hilog > /tmp/hilog.log 2>&1 &
HPID=$!
hdc shell "aa force-stop <bundle>; sleep 1; aa start -a EntryAbility -b <bundle>"
sleep 50; kill $HPID
grep "A00000/com.songwupei.lian" /tmp/hilog.log
```

屏幕 1260×2720。签名 alias 是 `habit-debug`。
`signature/` 已被 gitignore 覆盖，提交前仍要确认一次没有 p12/p7b/cer 混进去。

---

## 四、桌面版 1.2.0（2026-12-03）

**状态**：三平台出包并已**公开发布**。桌面宿主是第三个实现（Tauri 2 + Rust +
Svelte），应用 HTML 一行没改。代码在 `apps/lian/desktop/`，提交 `d1e7bc7`
（分支 `desktop-1.2.0`，**没有合回远端 `harmony`**）。

- 发布：<https://codeberg.org/songwupei/lian-harmony/releases/tag/v1.2.0>
  （7 个资产：deb / tar.gz / Arch 包 / AppImage / NSIS exe / universal dmg /
  SHA256SUMS；release id `14179207`）
- 本地 `harmony` 已经包含桌面版提交（比 `origin/harmony` 多 3 个提交），
  远端 `harmony` 还是 `96674c1`。
- GitHub 镜像 `songwupei/lian-harmony`：`harmony` + `desktop-1.2.0` 两个分支，
  secret `LIAN_DESIGN_CSS_B64` 已配，tag `desktop-v1.2.0` 触发过三平台 CI（全成功）。
- 文档：`apps/lian/desktop/README.md`、`docs/RELEASE.md`、`docs/CONTRACT.md`
  （2551 行契约抽取，写 Rust 实现时逐条对照）。
- 归档：`apps/lian/releases/1.2.0/desktop/`（`BUILD.json` 记了 6 个产物、
  `gitDirty:false`、每个的 sha256；`SHA256SUMS` 是 ASCII 资产名）。

### 下次要做的

- [ ] **决定合并**：`desktop-1.2.0` 合不合回 `harmony`、推不推远端。本地
      `harmony` 已经是 `d1e7bc7`，push 前确认一次（会改远端 `harmony` 头）。
- [ ] **Windows / macOS 真机装一次**：CI 构建成功、产物格式正确，但这台机器
      跑不了 exe/dmg。重点看 NSIS 安装与 WebView2、dmg 拖进 Applications、
      窗口/菜单行为、文件关联双击 `.capsule`。
- [ ] **真实网盘验证**：界面「⇅」里填坚果云应用密码，或给测试账号跑
      `--dav-sync cfg.json`。目前只对本地 WebDAV 协议服务器 + 手机端
      `SyncMerge.ts` 对拍过；坚果云的限流/XML 细节可能还有差异。
- [ ] **AppImage 真机跑一次**：沙箱里 AppImage runtime 读不到自身 squashfs，
      所以这个产物只验了文件格式（ELF），没跑过。
- [ ] **代码版本回滚 UI**：数据版本的回滚已有（应用详情 →「历史版本」）；
      代码版本 `.history/<appId>/<stamp>/` 会写，但还没有恢复入口。
- [ ] **密码接系统钥匙串**：现在存 `<data>/.davpass`（0600），README 已登记偏差。
- [ ] **CI 小修**：`desktop-linux.yml` 的 `.portable/` 是隐藏目录，
      `actions/upload-artifact` 默认跳过隐藏文件，所以 CI 出的 tar.gz 没进
      artifact（release 里那份是本地构建的）。加 `include-hidden-files: true`
      或把输出目录改成 `portable-out/`。
- [ ] **推 workflow 的权限**：GitHub OAuth token 缺 `workflow` scope，直接推
      `.github/workflows/` 会被拒；用
      `GIT_SSH_COMMAND='ssh -F /dev/null'` 走 SSH，或先
      `gh auth refresh -s workflow`。tag `desktop-v*` 触发的路径不受影响。
- [ ] **发版脚本的坑**：Gitea 允许同名资产重复上传，脚本现在会先比
      `name + size`；同尺寸不同内容要用 `--force`。

### 常用命令

```bash
cd apps/lian/desktop
./tools/selftest.sh            # 桥接 15 项
./tools/sync-e2e.sh            # 同步：两设备收敛 / 回滚 / 错密码 / 坏快照
./tools/backup-e2e.sh          # STD-001 备份导出导入
./tools/network-e2e.sh         # CSP 权限执行层（拦不拦得住 fetch）
node tools/check-version.mjs   # 五处版本号是否一致

npm run build && npx tauri build --bundles deb
./tools/portable.sh && ./tools/archive.sh

./tools/publish-codeberg.sh                                  # 演练
./tools/publish-codeberg.sh --apply --release-id 14179207    # 追加资产
```

### 已知偏差（不是 bug，是没做）

- 代码版本回滚没有 UI（数据版本有）。
- 网盘密码没进系统钥匙串，落在 0600 文件。
- Windows / macOS 产物未签名：SmartScreen 提示、macOS 需右键打开。
- AppImage 82MB（把 WebKit 一起打进去了），日常用 deb / tar.gz 更省。
