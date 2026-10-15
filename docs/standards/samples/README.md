# 奁 · 验收样例

STD-001 读入路径的用例，**不用连设备就能跑一遍**。命名和咿呀毅芽那边那套一致
（`habit-racetrack-harmony/docs/standards/samples/`），两边好对照。

| 文件 | 验哪一档 | 期望结果 |
|---|---|---|
| `not-json.json` | R8 第 1 档 | 「这不是备份文件（内容不是 JSON）」 |
| `not-ours.json` | R8 第 4 档 | 「这不是备份文件」——合法 JSON，但没 `magic`、也不是老格式 |
| `foreign-yiyayiya.json` | R8 2b | 「这是「咿呀毅芽」的备份，请到咿呀毅芽里恢复」，**不导入** |
| `newer-envelope.json` | R8 2a（更新版本） | 「备份文件来自更新版本的奁（信封 v2），本机读不了」 |
| `broken-no-apps.json` | R8 2c（缺 `apps` 键） | 「备份文件不完整或已损坏」—— ⚠️ 现状报「备份文件里没有任何应用」，见下 |
| `broken-apps-not-array.json` | R8 2c（`apps` 不是数组） | 同上 —— ⚠️ 现状**静默报成功**「没有新数据」，见下 |
| `legacy-1.0.4.json` | R9 | 正常恢复（`kind === "lian-backup"` 的老路径，`appId` 补成空串） |
| `example-self.json` | R1–R7 正路 | 正常恢复 1 个应用；信封十项齐全 |

## 两个要说清的地方

1. **2c 现在有三种表现，都不合标准**（都源自 `DataExport.ets` 里那句
   `list = (raw.payload === undefined || raw.payload.apps === undefined) ? [] : raw.payload.apps;`
   —— 它只兜了"缺键"，没做类型检查）：
   - `broken-no-apps.json`（缺 `apps` 键）→ 落到 `list.length === 0` 的兜底，报
     「备份文件里没有任何应用」—— 和**合法空备份**共用一句话，用户分不出是文件坏了还是本来没东西；
   - `broken-apps-not-array.json`（`apps: 42`）→ 没有类型检查，`for (let i = 0; i < undefined; i++)`
     一圈都不跑 → **静默报成功**：「没有新数据（这份备份本机都已经有了）」；
   - `apps: []`（合法空备份）→ 和第一种一样被当成错误拒绝。

   三种得在 R8 2c 里分开（"文件损坏" / "合法但空"），详见贯标声明的偏差表。
2. **`example-self.json` 是手造的最小样例**（`snapshot` / `manifest` 都是精简过的
   JSON 字符串），只为走通信封与基本回读；真样例请在设备上导一次盖掉它，并在上面那张表里补日期。

## 还缺的真样例

| 文件 | 怎么来 | 用来验 |
|---|---|---|
| `real-export.json` | 奁 → 导出备份，原样复制进来 | R1–R7、R11（信封、文件名、时间格式都按真实值） |
| `real-export-2.json` | 同一天再导一次 | 文件名加序号 `(1)`；两份数据等价 |

导出来放进本目录、在表里补一行即可 —— 贯标声明 §4 引用的就是本目录。
