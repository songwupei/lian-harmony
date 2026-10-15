---
standard: STD-001
wire: 1
doc: 1.2
app: lian
name: 奁
status: 符合
verifiedAt: 2026-10-15
verify: 手工步骤：`docs/standards/samples/` 12 份样例逐档导入（步骤见 §4，平板模拟器实测）；可跑脚本待补
---

# 奁 · STD-001 贯标声明（备份文件格式）

标准正本：`~/harmony/standards/STD-001-backup-format.md`（副本 `docs/standards/`，脚本生成）

落地版本：**1.0.5** 起导出新信封、导入新信封 + legacy。实现集中在
`apps/lian/entry/src/main/ets/services/DataExport.ets`。

> 证据列的**行号对的是 2026-10-15 的工作树快照**；认**常量名**（`MAGIC` / `ENVELOPE` /
> `PAYLOAD_KIND` / `LEGACY_KIND` / `KEEP_STORE`）和函数名更耐用。

## 1. 逐条对照

| 要求 | 结论 | 证据 |
|---|---|---|
| R1 文件名 | 满足 | `fileName()` 返回 `` `${APP_NAME}-备份-${本机年月日}.json` ``，日期走 `new Date()` 的 `getFullYear/getMonth/getDate`，**不**从 `exportedAt` 反推（`DataExport.ets:878`）。现场证据：设备导出的 `奁-备份-2026-10-15.json`（`samples/real-export.json` 的原件） |
| R2 顶层对象 + `magic` | 满足 | `MAGIC = 'songwupei-backup'`（:25）；顶层不是对象有专门提示（:381） |
| R3 信封字段 | 满足 | `ENVELOPE = 1`（:26）、`exportedAt` 用 `new Date().toISOString()`（:294）、`payloadKind` / `payloadVersion`（:296-297）、`device` 取 `deviceName()`（:295，失败给空串）。真实值见 `samples/real-export.json` |
| R4 标识符 | 满足 | `PAYLOAD_KIND = 'lian.snapshot'`（:30），全小写 ASCII；`app` 用 `SLUG` |
| R5 时间 | 满足（ISO 口径） | `exportedAt` ISO 8601 UTC 毫秒带 `Z`（实件：`2026-10-15T03:42:56.648Z`）；payload 里 `_created_at` / `_updated_at` 同格式 |
| R6 二进制 | 满足（字段名 `mime` / `bytes`） | 资产 `{id, data, mime, bytes}`；base64 不带换行。**三方核对照真件验过**：两个附件的 base64 长度 × 3/4 与 `bytes` 都对上（§4） |
| R7 id 稳定 | 满足 | 快照里的 `_id` 由数据本身带出，重导不变（幂等实测：同一份导两次第二次报「没有新数据」） |
| R8 判断流程与分档提示语 | 满足 | 四档齐全，见下表 |
| R9 legacy | 满足 | `LEGACY_KIND = 'lian-backup'`（:37），读的时候按旧格式认（:452-468） |
| R10 透传未知字段 | 满足 | payload 顶层 `harvestPayload()`（:695）＋条目级 `harvestEntry()`（:715），存在独立的 `lian-import-keep` preferences（`KEEP_STORE` :46），导出时先铺存量未知键（:289 前的组装段）；往返实测见 §4 |
| R11 版本 | 满足 | `envelope > 1` →「来自更新版本」（:411）；`payloadVersion > PAYLOAD_VERSION` 同理（:425） |

### R8 四档（文案即为实测原话）

| 档 | 触发 | 文案 |
|---|---|---|
| 1 | 不是合法 JSON / 顶层不是对象 | 「这不是备份文件（内容不是 JSON）」/「（顶层不是对象）」 |
| 2a 认识 | `payloadKind` 认识、版本不超 | 读 payload |
| 2a 版本新 | `envelope` / `payloadVersion` 大于本机 | 「备份文件来自更新版本的「奁」（信封 v2），本机读不了」 |
| 2a 格式不认 | `payloadKind` 不是 `lian.snapshot` | 「这是「奁」的备份，但内容格式（…）本机读不了」 |
| **2c 形状不合法** | `payload` 缺 / `apps` 不是数组 / 数组里有非对象 | 「备份文件不完整或已损坏（没有 payload \| 应用列表不是一个数组 \| 应用列表里有一条不是对象）」 |
| **2c 合法但空** | `apps: []` | 「这份备份里没有应用」—— **报成功**，不是损坏 |
| 2b 别人家 | `magic` 对、`app` 不是自己 | 「这是「咿呀毅芽」的备份，请到「咿呀毅芽」里恢复」，**不导入** |
| 3 legacy | `kind === "lian-backup"` | 正常恢复 |
| 4 都不认识 | 合法 JSON 但没 `magic`、也不是老格式 | 「这不是备份文件」 |

## 2. 映射

| 标准概念 | 奁这边 | 说明 |
|---|---|---|
| 一个文件一个应用 | 文件里只有奁的数据 | v1 不合包 |
| `payloadKind` | `lian.snapshot` | |
| `payload` | `{ apps: [ {appId, snapshot, manifest, html, assets} ] }`，另可带未知键 | 每个子应用一段；`snapshot` 是网盘同步用的规范文本（JSON 字符串） |
| 附件 | `assets: [{id, data, mime, bytes}]`，base64 内联 | |
| legacy | `kind === "lian-backup"`，payload 就是 `apps` 数组 | 1.0.4 及以前 |

## 3. 偏差

| 要求 | 我怎么做 | 为什么 | 兜底 | 期限 |
|---|---|---|---|---|
| R8「**应该**：不半量导入」 | **偏离**：整份文件不做预检，一条记录的 `snapshot` 解不开时**只废这一条**，其余照导；坏的那条在结束语里点名（`；1 个应用没导成：<appId>：<原因>`） | 预检中止会让一条坏数据废掉整份备份，用户一点都拿不回来；点名失败既拿回好数据，又不让坏数据无声消失 | 结束语必带「N 个应用没导成：…」；落盘仍是"先附件字节、再写行"，不会留半行 | 永久（这是有意选择，不是欠账） |
| R6 字段名 | 用 `mime` 而非 `mimeType` | 早于标准 | 标准 1.2 已放宽为"字段名自定、登记即可" | 已解决 |

## 4. 验证

`docs/standards/samples/` 里 **12 份**样例，逐档导入对着看；下表是 2026-10-15 在平板模拟器
（1.0.5，收紧后的包）上**实测的原话**：

| 样例 | 期望 / 实测 |
|---|---|
| `not-json.json` | 「这不是备份文件（内容不是 JSON）」✅ |
| `not-ours.json` | 「这不是备份文件」✅ |
| `foreign-yiyayiya.json` | 「这是「咿呀毅芽」的备份，请到「咿呀毅芽」里恢复」，**不导入** ✅ |
| `newer-envelope.json` | 「备份文件来自更新版本的「奁」（信封 v2），本机读不了」✅ |
| `broken-no-apps.json` | 「备份文件不完整或已损坏（应用列表不是一个数组）」✅ |
| `broken-apps-not-array.json` | 同上 ✅（收紧前是**静默报成功**） |
| `empty-apps.json` | 「这份备份里没有应用」—— **成功**，不是损坏 ✅ |
| `mixed-one-broken.json` | 「没有新数据（这份备份本机都已经有了）；1 个应用没导成：capsule.app-broken01：云端文件不是合法的 JSON」✅（好条目照导、坏条目点名） |
| `r10-unknown.json` | 导入报「这份备份里没有应用」（成功）→ **再导出**，`payload` 键为 `['apps','futureThing','note']` ✅ |
| `r10-entry.json` | 导入成功 → 再导出，`capsule.app-sample` 条目带 `futureEntry` ✅ |
| `legacy-1.0.4.json` | 「已导入：1 个应用有变化 · 0 行记录 · 0 个附件」✅ |
| `example-self.json` | 「已导入：1 个应用有变化 · 1 行记录 · 0 个附件」✅ |
| `real-export.json`（裁剪版真件） | 信封十项真实值；**R6 三方核对**在原件上验过（两个附件的 base64 长度 × 3/4 == `bytes`）✅ |

R10 的现场证据就在 `real-export.json` 里：`payload` 的键是
`['futureThing','note','futureTop','apps']`，第四个条目 `capsule.app-sample` 带 `futureEntry` —— 这些键
**不在奁的数据模型里**，是导入时收下、导出时带回去的。

还差的真样例：`real-export-2.json`（同一天再导一次，验文件名加序号 `(1)` 与两份数据等价）。

## 变更记录

| 日期 | 改了什么 |
|---|---|
| 2026-10-15 | 建：从原 `BACKUP-FORMAT.md` 里把奁专有的部分（payload 形状、legacy 判据、样例）搬到这里；逐条对照代码后标出 3 项待办（R8 2c、R10、R1 核对） |
| 2026-10-15 | 补验收样例（7 份，命名与咿呀毅芽那边一致）；把 R8 2c 的欠账核精确了 —— 不是"缺一句提示语"，是**静默导入 0 条**，并记下"空 `apps` 合法、缺键才非法"这个收紧时的坑 |
| 2026-10-15 | **更正上一条**：2c 的现状不是"静默导入 0 条"——缺 `apps` 键报的是「备份文件里没有任何应用」（ok:false），真正静默报成功的是 `apps` 不是数组（`apps: 42` → 「没有新数据」）。补 `samples/broken-apps-not-array.json` 作证 |
| 2026-10-15 | **三项欠账清零**：R8 2c 拆成三档（缺键/类型不对 →「不完整或已损坏」；`apps: []` → 报成功；单条坏 → 逐条失败点名）；R10 两级透传落地（`harvestPayload` / `harvestEntry`，独立 `lian-import-keep` 存储）；R1 按现场真件核对（`fileName()` 走本机时区、不从 `exportedAt` 反推）。样例从 7 份扩到 12 份 + 裁剪版真件 `real-export.json`，全部在平板模拟器逐档实测；状态转**符合**；「不半量导入」偏离登记进 §3 |
