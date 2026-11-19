---
standard: STD-002
wire: 1
doc: 1.0
app: lian
name: 奁
status: 符合
verifiedAt: 2026-11-19
verify: 真机 23H0223B30012267：v2.2.2 → v2.2.3，存档保留
---

# 奁 · STD-002 贯标声明

标准正本：`~/harmony/standards/STD-002-capsule-update.md`（副本：本目录，脚本生成）

**2026-11-19 真机验证通过**：奁 1.1.4 上长按应用 → 菜单出现「检查更新」→ 提示「已更新「电梯游戏」v2.2.3，数据保留」→ 荣誉墙数据原样。状态转为**符合**。

## 1. 逐条对照

| 要求 | 结论 | 证据 |
|---|---|---|
| R1 更新源声明 | 满足 | `tools/pack-capsule.mjs`（`--update-url` → `app_meta.update_url`）；`services/CapsuleImporter.ets` 写进 manifest 的 `updateUrl` |
| R2 更新清单 | 满足 | `services/CapsuleUpdater.ets` `update()`：只认 `version` / `file` / `sha256`，其余忽略；`file` 直接拼在 base 后，不做路径解析 |
| R3 版本号 | 满足 | 同上，`version === app.version` 时直接返回、不下载 |
| R4 校验和 | 满足 | `sha256Hex()`（`cryptoFramework.createMd('SHA256')`），不匹配即放弃；缺 `sha256` 时打 warn 放行 |
| R5 顺序与失败处理 | 满足 | `update()` 六步：读 manifest → 比版本 → 下载 → 校验 → 导入 → 删暂存；每步失败都 return，不碰应用目录 |
| R6 数据保留 | 满足 | 复用 `CapsuleImporter.importFile()`，与用户手动重新导入**同一条路径**；`doc_storage` 只在首次导入时灌 |
| R7 地址继承 | 满足 | `CapsuleImporter.importStaged()`：`meta.get('update_url') ?? previous.updateUrl` |
| R8 入口可见性 | 满足 | `pages/Index.ets` `showAppMenu()`：`ONLINE && CAPSULE && updateUrl.length > 0` |
| R9 传输 | 满足 | `shared/lian-sync` `downloadBytes()`：HTTPS、`autoRedirect` 上限 3、连接 10s / 传输 120s；只由用户点「检查更新」触发 |

## 2. 映射

| 标准概念 | 我这边 | 说明 |
|---|---|---|
| 更新源 | `app_meta.update_url` → manifest.json 的 `updateUrl` | 应用自带，容器不维护名单 |
| 更新清单 | `<updateUrl>/manifest.json` | 和 `capsules` 仓库每个应用目录里那份是同一个文件 |
| 载荷 | `<updateUrl>/<file>` | 文件名字段直接拼接，不做目录逃逸解析 |
| 应用目录 | `filesDir/apps/<appId>/` | 代码在这儿；数据在 RDB |
| 替换代码 | `CapsuleImporter.importFile()` | 刻意复用，不另写落地逻辑 |
| 临时文件 | `filesDir/update-stage/<appId>.capsule` | 导入完立即删 |

## 3. 偏差

| 要求 | 我怎么做 | 为什么 | 兜底 | 期限 |
|---|---|---|---|---|
| R4（缺 `sha256`） | 放行，只记 warn | 早期更新源可能还没有校验和，硬拦会让整个功能不可用 | 日志里能查到"这次没校验" | 永久（标准允许） |

其余无偏差。

## 4. 验证

已做：

- `cd apps/lian && hvigorw assembleHap --mode module -p product=default -p buildMode=debug` → **BUILD SUCCESSFUL**（ArkTS 全部通过）
- `cd ~/NutstoreFiles/2-Code/lian-library && node build.mjs --only elevator-game` → 胶囊 `app_meta` 里出现
  `update_url = https://codeberg.org/songwupei/capsules/raw/branch/main/apps/elevator-game`
- `curl <updateUrl>/manifest.json` → 200，字段齐全

真机（2026-11-19，设备 `23H0223B30012267`，奁 1.1.4 / debug profile）：

| 验证点 | 结果 |
|---|---|
| 入口只在声明 `updateUrl` 时出现 | ✅ 带 `update_url` 的胶囊才有 |
| 版本比对 | ✅ 2.2.2 → 2.2.3 判定为需要更新 |
| 下载 + `sha256` 校验 | ✅ 走通 |
| **只换代码、数据保留（R6）** | ✅ 更新后分数与荣誉墙原样 |
| 更新后版本号 | ✅ 设置页显示 v2.2.3 |

尚未在真机点过的失败分支（代码有守卫，没有现场证据）：

- 断网 → 应提示「读取更新清单失败」，应用不动
- 篡改 `sha256` → 应提示「校验和不匹配，已放弃（没动你的应用）」

## 变更记录

| 日期 | 改了什么 |
|---|---|
| 2026-11-19 | 建。随 1.1.4 的胶囊自升级一起落地；状态定"部分符合"，等真机验证 |
| 2026-11-19 | 真机验证通过（2.2.2 → 2.2.3，存档保留）；状态转「符合」，补 §4 现场记录 |
