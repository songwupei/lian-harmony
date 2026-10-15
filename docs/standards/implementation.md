---
standard: STD-001
wire: 1
doc: 1.2
app: lian
name: 奁
status: 部分符合
verifiedAt: 2026-10-15
verify: 手工步骤：`docs/standards/samples/` 7 份样例逐档导入（步骤见 §4）；可跑脚本待补
---

# 奁 · STD-001 贯标声明（备份文件格式）

标准正本：`~/harmony/standards/STD-001-backup-format.md`（副本 `docs/standards/`，脚本生成）

落地版本：**1.0.5** 起导出新信封、导入新信封 + legacy。实现集中在
`apps/lian/entry/src/main/ets/services/DataExport.ets`。

> 证据列的**行号对的是 2026-10-15 的工作树快照**；这个文件当时正在被改（你手上那笔是
> `M` 状态）。行号会漂，认**常量名**（`MAGIC` / `ENVELOPE` / `PAYLOAD_KIND` / `LEGACY_KIND`）
> 和函数名更耐用。

## 1. 逐条对照

| 要求 | 结论 | 证据 |
|---|---|---|
| R1 文件名 `<显示名>-备份-YYYY-MM-DD.json`，取本机时区当天 | **待核对** | 用系统保存面板 `DocumentSaveOptions`；文件名里的日期是不是本机当天要核一遍 |
| R2 顶层对象 + `magic` | 满足 | `MAGIC = 'songwupei-backup'`（:23）；顶层不是对象有专门提示（:340） |
| R3 信封字段 | 满足 | `ENVELOPE = 1`（:24）、`exportedAt` 用 `new Date().toISOString()`（:264）、`payloadKind` / `payloadVersion`（:266-267） |
| R4 标识符 | 满足 | `PAYLOAD_KIND = 'lian.snapshot'`（:28），全小写 ASCII；`app` 用 `SLUG` |
| R5 时间 | 满足（ISO 口径） | `exportedAt` ISO 8601 UTC 毫秒带 `Z`；payload 里 `_created_at` / `_updated_at` 同格式 |
| R6 二进制 | 满足（字段名 `mime` / `bytes`） | 资产 `{id, data, mime, bytes}`；base64 不带换行（:58-64 注释、:239-243 组装） |
| R7 id 稳定 | 满足 | 快照里的 `_id` 由数据本身带出，重导不变 |
| R8 判断流程与分档提示语 | **部分** | 1 / 2a / 2b / legacy 各档齐全（`importUri`，:336-380）；**2c 缺档**：`list = (raw.payload === undefined \|\| raw.payload.apps === undefined) ? [] : raw.payload.apps;`（:383）只兜"缺键"、不做类型检查，三种坏形状各有各的错法（见偏差表）。用例：`samples/broken-no-apps.json`、`samples/broken-apps-not-array.json` |
| R9 legacy | 满足 | `LEGACY_KIND = 'lian-backup'`（:35），读的时候按旧格式认（:317-319） |
| R10 透传未知字段 | **未实现** | 导出时 payload 由自家 store 重建，读到的未知字段不会带回去 |
| R11 版本 | 满足 | `envelope > 1` →「来自更新版本」（:365-366）；`payloadVersion > PAYLOAD_VERSION` 同理 |

## 2. 映射

| 标准概念 | 奁这边 | 说明 |
|---|---|---|
| 一个文件一个应用 | 文件里只有奁的数据 | v1 不合包 |
| `payloadKind` | `lian.snapshot` | |
| `payload` | `{ apps: [ {appId, snapshot, manifest, html, assets} ] }` | 每个子应用一段；`snapshot` 是网盘同步用的规范文本（JSON 字符串） |
| 附件 | `assets: [{id, data, mime, bytes}]`，base64 内联 | |
| legacy | `kind === "lian-backup"`，payload 就是 `apps` 数组 | 1.0.4 及以前 |

## 3. 偏差

| 要求 | 我怎么做 | 为什么 | 兜底 | 期限 |
|---|---|---|---|---|
| R8 2c | 三种坏形状都没有独立档：缺 `apps` 键 →「备份文件里没有任何应用」（与合法空备份同话）；`apps` 不是数组 → **静默报成功**「没有新数据」；`apps: []` → 被当成错误拒绝 | 1.0.5 现状；那行原本只想兜 `apps` 缺失 | 收紧时要分清三件事：**文件坏了**（缺键 / 类型不对 → 按 2c 报损坏）、**合法但空**（`apps: []` → 该报成功）、**某一条数据坏**（快照不是合法 JSON → 保留现在的逐条失败，能指出是哪条） | 下次动 `DataExport.ets` 时 |
| R10 透传 | 未知字段不保证带回 | 快照由自家 store 重建，未知字段没有落脚处 | v1 不混装，影响面仅限"将来合包" | 合包立项前 |
| R6 字段名 | 用 `mime` 而非 `mimeType` | 早于标准 | 标准 1.2 已放宽为"字段名自定、登记即可" | 已解决 |

## 4. 验证

`docs/standards/samples/` 里 7 份样例，逐档导入对着看（不用连设备）：

| 样例 | 期望 |
|---|---|
| `not-json.json` | 「这不是备份文件（内容不是 JSON）」 |
| `not-ours.json` | 「这不是备份文件」 |
| `foreign-yiyayiya.json` | 「这是「咿呀毅芽」的备份，请到咿呀毅芽里恢复」，**不导入** |
| `newer-envelope.json` | 「备份文件来自更新版本的奁（信封 v2），本机读不了」 |
| `broken-no-apps.json` | ⚠️ 现状：报「备份文件里没有任何应用」；应收成 2c「不完整或已损坏」 |
| `broken-apps-not-array.json` | ⚠️ 现状：**静默报成功**「没有新数据」；应收成 2c |
| `legacy-1.0.4.json` | 正常恢复（R9 的老路径） |
| `example-self.json` | 正常恢复 1 个应用（R1–R7 正路） |

还差的真样例：`real-export.json`（设备上导一次）—— 验 R1 文件名日期与 R3 信封字段的**真实值**。
`DataExport.ets` 的注释写了各档提示语的分工，可以当"活文档"对着核。

## 变更记录

| 日期 | 改了什么 |
|---|---|
| 2026-10-15 | 建：从原 `BACKUP-FORMAT.md` 里把奁专有的部分（payload 形状、legacy 判据、样例）搬到这里；逐条对照代码后标出 3 项待办（R8 2c、R10、R1 核对） |
| 2026-10-15 | 补验收样例（7 份，命名与咿呀毅芽那边一致）；把 R8 2c 的欠账核精确了 —— 不是"缺一句提示语"，是**静默导入 0 条**，并记下"空 `apps` 合法、缺键才非法"这个收紧时的坑 |
| 2026-10-15 | **更正上一条**：2c 的现状不是"静默导入 0 条"——缺 `apps` 键报的是「备份文件里没有任何应用」（ok:false），真正静默报成功的是 `apps` 不是数组（`apps: 42` → 「没有新数据」）。补 `samples/broken-apps-not-array.json` 作证，偏差表改成三件事分开写 |
