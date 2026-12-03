# 奁 · 桌面端（Tauri 2）复刻契约

**文档版本**：1.0
**抽取基准**：工作树 `96674c1`（2026-11-27），鸿蒙 `apps/lian/entry` 与 Android `apps/lian/android` 当时的最新实现。
**适用对象**：`apps/lian/desktop/src-tauri/` 的 Rust 实现，以及它注入给应用的 JS。
**地位**：这份文档是桌面端的**施工图**。文中的「必须」不是建议；与本文冲突的代码就是 bug。

> **行号会漂。** 引用格式 `文件:行号` 对的是上面的工作树快照；改代码之后请认**常量名 / 函数名 / 字符串字面量**，它们比行号耐用。每条结论后面都给了来源，遇到疑问先回源文件核对。

---

## 0. 阅读约定

### 0.1 路径别名

| 别名 | 实际路径 |
|---|---|
| `H:` | `apps/lian/entry/src/main/ets/` |
| `A:` | `apps/lian/android/app/src/main/java/com/songwupei/lian/android/` |
| `S:` | `apps/lian/entry/src/main/resources/rawfile/v1/capsule-shim.js`（786 行，Android `assets/v1/capsule-shim.js` 与它逐字节相同） |
| `D:` | `apps/lian/desktop/`（已存在的 Svelte + Tauri 脚手架；用来标注桌面端已选定的路径与现状） |
| `DOC:` | `source/docs/` |

### 0.2 术语

| 词 | 含义 |
|---|---|
| 宿主 | 桌面端的 Rust 进程 + 它创建的应用 WebView |
| 应用 | 装进 `apps/<appId>/` 的单文件 HTML，运行在**不可信**上下文里 |
| 桥接 | 注入到应用页面的 `window.capsuleBridge`，只有同步方法 |
| 垫片 | `capsule-shim.js`，在应用第一个脚本之前执行，提供 `window.capsule` |
| 信封 | 桥接回传的 `{"ok":true,"data":…}` / `{"ok":false,"error":…,"message":…}` |
| 快照 | 一个应用全部可同步数据的规范化 JSON，见 §7 |
| 两版 | 鸿蒙实现（`H:`）与 Android 实现（`A:`） |

### 0.3 三条不可协商的硬约束

1. **同一份垫片。** 桌面端不得改写 `S:` 的语义；它只通过 `window.capsuleBridge`、`window.__capsuleDeliver`、`window.__capsuleLSSeed`、`window.__capsuleAssetBase` 四个接触点与宿主交互（`S:31-35, 95-103, 704-707, 495`）。
2. **同一套字节。** 同步快照的 `canonical()` 输出必须与 `H:services/sync/SyncMerge.ts:291-374` **逐字节相同**，包括键序、排序、转义、数字写法。差一个字节，两端就会每轮互相覆盖（§7.7）。
3. **appId 只来自宿主。** URL、页面脚本、桥接参数里的任何应用标识都不可信；宿主只认「当前 WebView 绑定的是哪个 appId」（`H:web/SchemeRouter.ets:139-167`、`A:web/CapsuleBridge.kt:32-42`、`D:src-tauri/src/state.rs:12-17`）。

### 0.4 目录

- §1 桥接协议
- §2 JS 垫片 API
- §3 存储层
- §4 查询翻译
- §5 目录布局与 `manifest.json`
- §6 `lian://` 虚拟源与 CSP
- §7 同步格式
- §8 三种导入格式
- §9 导出
- §10 两版差异与桌面端取舍
- §11 桌面端最容易做错的 3 件事
- 附录 A 错误码总表
- 附录 B 来源索引
- 附录 C 待确认清单
- 附录 D 覆盖清单
- 附录 E 宿主 UI 命令（Svelte 侧已存在；不是应用 API）

---

## 1. 桥接协议

### 1.1 通道模型

宿主向应用页面注入一个全局对象 `window.capsuleBridge`。它的**每一个业务方法都是同步的**，签名统一为：

```ts
(payloadJson: string, callbackId: string) => void
```

调用瞬间返回，真正的结果由宿主在执行完后，向**发起调用的那个页面**执行一段脚本送达：

```js
window.__capsuleDeliver("<callbackId>", "<envelopeJson>")
```

页面里的垫片用 `callbackId` 把 Promise 兑现（`S:95-103, 111-161`）。

**回传时机**：结果**已经完成**之后 —— 数据库事务提交、文件写完、保存框返回之后。不要在「调用入队」时回传，也不要在事务提交前回传：应用收到 `ok:true` 就会认为自己写成功了，此时断电/被杀会留下「应用以为存了、磁盘上没有」的状态。鸿蒙的 `WriteBatcher` 在批量执行中逐条 resolve（`H:db/WriteBatcher.ets:102-108`），多操作同批时理论上存在「先回传、后提交」的窗口；桌面端不要复制这个窗口，统一在提交后回传。

**唯一例外**：`infoSync()` 无参、同步返回信封字符串，不走回调（`H:bridge/CapsuleBridge.ets:325-337`、`H:bridge/CapsuleBridge.ets:453-455`）。

为什么不是 `async`/Promise：鸿蒙实测 `asyncMethodList` 在这台设备上不返回 Promise、也不返回结果，只给一个状态码；因此全部方法登记在 `methodList`，`asyncMethodList` 故意为空（`H:bridge/CapsuleBridge.ets:38-56, 456-469`）。Android 照搬同一协议（`A:web/CapsuleBridge.kt:24-31`）。

### 1.2 注册与注入

| 项 | 鸿蒙 | Android | 桌面端必须 |
|---|---|---|---|
| 全局名 | `capsuleBridge`（`H:pages/AppRunner.ets:327-328`） | `CapsuleBridge.NAME = "capsuleBridge"`（`A:web/CapsuleBridge.kt:357`，注册于 `A:ui/RunnerScreen.kt:286`） | 同名，且**不可被页面覆盖/改写** |
| 注册时机 | 在 `onControllerAttached` 里接回传通道 + `registerJavaScriptProxy`，然后**再 `loadUrl` 入口地址一次**；组件首次加载早于注册，不重载就拿不到原生对象（`H:pages/AppRunner.ets:294-370`） | `addJavascriptInterface(bridge, NAME)` 后 `loadUrl`（`A:ui/RunnerScreen.kt:286-289`） | 必须在**入口文档的任何脚本执行之前**已存在；建议用 WebView 的 initialization script，或在自定义协议返回入口 HTML 时注入定义 |
| 方法清单 | `BRIDGE_SYNC_METHODS` 共 29 项（`H:bridge/CapsuleBridge.ets:456-466`） | 同名 29 个 `@JavascriptInterface` 方法 | 见 §1.5，一个都不能少、不能改名 |
| 回传方式 | `runJavaScript("window.__capsuleDeliver(" + JSON.stringify(id) + "," + JSON.stringify(json) + ")")`（`H:pages/AppRunner.ets:318-325`） | `evaluateJavascript("window.__capsuleDeliver(${jsonQuote(id)},${jsonQuote(json)})")`（`A:web/CapsuleBridge.kt:59-71`） | 必须把 **id 和整个信封各当作一个 JS 字符串字面量**再转义一次；不能把裸 JSON 拼进脚本 |

> `jsonQuote` 与 `JSON.stringify` 的转义规则见 `A:data/Json.kt:50-70` 与 §7.8：只转义 `"`、`\`、`\n`、`\r`、`\t`、其余 `<0x20` 走 `\u00XX`，非 ASCII **原样输出**。桌面端用 `serde_json::to_string` 生成 JS 字面量即可（它同样保留非 ASCII，但会把 `/` 原样、`\u0008`/`\u000c` 也用 `\b`/`\f` 输出 —— **这两个字符**上要与 `jstr` 对齐，见 §7.8）。

### 1.3 信封的精确形状

成功（`H:bridge/Payload.ets:53-55`、`A:web/CapsuleBridge.kt:73`）：

```json
{"ok":true,"data":null}
```

```json
{"ok":true,"data":"lx3k9a2_b2c1"}
```

```json
{"ok":true,"data":{"saved":true,"name":"成绩单.csv","uri":"file:///home/u/成绩单.csv","size":1024}}
```

失败（`H:bridge/Payload.ets:61-63`、`A:web/CapsuleBridge.kt:75-76`）：

```json
{"ok":false,"error":"collection.insert","message":"缺少字符串字段: doc"}
```

规则：

1. `ok` 必须是 JSON 布尔 `true`/`false`，不是 `1`/`0`、不是字符串。
2. `data` 是**已经序列化好的 JSON 值**，直接拼在冒号后面；所以 `data` 可能是 `null`、字符串、数字、布尔、数组、对象。字符串会带引号（`ok(JSON.stringify(id))`），对象不会多套一层字符串（`ok(JSON.stringify(r))` 里的 `r` 是对象）。
3. 失败信封**必须同时有** `error` 和 `message`；`error` 是稳定的 ASCII 码（应用会读 `err.code`），`message` 是给人看的中文（`S:141-146`）。`message` 允许包含任意 Unicode、引号、换行；它会被 `JSON.stringify` 转义一次，再被塞进 JS 字面量转义第二次。
4. 垫片只认 `res.ok === true`；`ok` 缺失、为 `0`、为 `"true"` 都判失败（`S:141-147`）。
5. 宿主内部异常（Api 层没接住的）由 dispatch 兜底成 `bridge_error`（`H:bridge/CapsuleBridge.ets:103-110`、`A:web/CapsuleBridge.kt:47-57`）。

### 1.4 callbackId 约定

| 项 | 规则 | 来源 |
|---|---|---|
| 形状 | 垫片生成 `'c' + (++seq) + '_' + Date.now().toString(36)`，例如 `c12_lx3k9a2`；页面错误转发用 `'err' + (++errSeq)`，例如 `err3` | `S:119, 55` |
| 语义 | **不透明字符串**。宿主不得解析、不得假设是数字、不得截断、不得改写；原样回传 | `S:95-103` |
| 长度 | 未定义上限；桌面端按 1KB 以内处理即可 | ⚠️ 无显式约束 |
| 复用 | 回调送达后垫片立即 `delete pending[id]`；超时后迟到的结果被静默丢弃，不报错 | `S:95-103, 122-127` |
| 重放 | 同一个 id 送达两次，第二次被忽略（`pending` 已删） | `S:97-102` |

**宿主不得自行给回调设超时**。垫片已经有两档预算：默认 30 000 ms，`fileSave` / `bentoApplyRuntime` 用 600 000 ms（`S:73, 89`）。宿主侧超时只会制造「数据写成功了、应用却收到失败」这类最难查的 bug。宿主只负责：算完 → 回传；页面已销毁/导航走了 → 丢弃。

### 1.5 方法全集（29 项）

参数里的 `?` 表示可选。`data` 列是成功信封里 `data` 的值（JSON 形状，不是字符串）。

| # | 方法 | 入参 JSON | 成功 `data` | 失败 `error`（鸿蒙 / Android） |
|---|---|---|---|---|
| 1 | `collectionInsert` | `{"c":string,"doc":string}` | 新 `_id` 字符串 | `collection.insert` / `bridge_error` |
| 2 | `collectionFind` | `{"c":string,"q"?:object,"sort"?:object,"limit"?:number,"skip"?:number,"includeDeleted"?:boolean}` | 文档原文数组 | `collection.find` / `bridge_error` |
| 3 | `collectionFindOne` | 同上 | 文档原文或 `null` | `collection.findOne` / `bridge_error` |
| 4 | `collectionUpdate` | `{"c":string,"q"?:object,"patch":string,"includeDeleted"?:boolean}` | 影响行数（number） | `collection.update` / `bridge_error` |
| 5 | `collectionDelete` | `{"c":string,"q"?:object,"includeDeleted"?:boolean}` | 影响行数（number） | `collection.delete` / `bridge_error` |
| 6 | `collectionCount` | `{"c":string,"q"?:object,"includeDeleted"?:boolean}` | 条数（number） | `collection.count` / `bridge_error` |
| 7 | `assetAdd` | `{"belongsTo"?:string,"mime"?:string,"ext"?:string,"data":string}` | `{"id":string,"url":string}` | `assets.add` / `bridge_error` |
| 8 | `assetList` | `{"belongsTo"?:string\|null}` | `[{"id","url","belongsTo","mime","bytes"}]` | `assets.list` / `bridge_error` |
| 9 | `assetGetMeta` | `{"id":string}` | 元数据对象或 `null` | `assets.getMeta` / `bridge_error` |
| 10 | `assetReadBytes` | `{"id":string}` | `{"dataBase64":string}` 或 `null` | `assets.readBytes` / `bridge_error` |
| 11 | `assetDelete` | `{"id":string}` | `true` | `assets.delete` / `bridge_error` |
| 12 | `assetDeleteAll` | `{"belongsTo":string}` | 删除条数（number） | `assets.deleteAll` / `bridge_error` |
| 13 | `metaGetAll` | `{}`（忽略内容） | 键值对象，值全是字符串 | `meta.get` / `bridge_error` |
| 14 | `metaSet` | `{"key":string,"value":any}` | `true` | `meta.set` / `bridge_error` |
| 15 | `metaRemove` | `{"key":string}` | `true` | `meta.remove` / `bridge_error` |
| 16 | `metaInjectUi` | `{"html":string,"permissions":string[]}` | `{"newPermissions":string[],"unavailable":string[]}` | `meta.injectUi` / `bridge_error` |
| 17 | `lsSet` | `{"key":string,"value":string}` | `true` | `localStorage.set` / `bridge_error` |
| 18 | `lsRemove` | `{"key":string}` | `true` | `localStorage.removeItem` / `bridge_error` |
| 19 | `lsClear` | `{}` | `true` | `localStorage.clear` / `bridge_error` |
| 20 | `fileSave` | `{"name"?:string,"mime"?:string,"data":string(base64)}` | `{"saved":boolean,"name":string,"uri":string,"size":number}` | `bad_request`（payload 坏）/ `bridge_error`（写盘失败） |
| 21 | `bentoApplyRuntime` | `{"rt":string,"css"?:string}` | `{"ok":true,"changed":boolean,"message":string}` | `bad_request` / `update_failed` / `bridge_error` |
| 22 | `infoSync` | **无参**，同步返回字符串 | `{appId,apiVersion,platform?,format,bentoRuntimeSize}` 的信封 | 不失败 |
| 23 | `diagnostics` | `{}` | `{"appId":string,"checks":string[]}` | `bridge_error` |
| 24 | `pageError` | `{"kind":"error"\|"rejection","message":string,"where":string}` | `null` | `bridge_error` |
| 25 | `syncIsConfigured` | `{}` | — | `not_implemented` |
| 26 | `syncExport` | `{}` | — | `not_implemented` |
| 27 | `syncList` | `{}` | — | `not_implemented` |
| 28 | `syncImport` | `{}` | — | `not_implemented` |
| 29 | `peerSend` | `{}` | — | `not_implemented` |

> **注意**：`CollectionApi` 还有一个 `collections(appId)` 方法（`H:bridge/CollectionApi.ets:248-265`），但它**没有**登记进 `BRIDGE_SYNC_METHODS`（`H:bridge/CapsuleBridge.ets:456-466`），H5 无法调用。桌面端不要自作主张加进去 —— 加了就多出一个两端都不存在的 API。

### 1.6 各方法的实现契约

#### 1.6.1 collection

**通用**：`c` 先过集合名校验，再进 SQL；`app_id` 永远是绑定参数、永远取自宿主。写操作必须串行：鸿蒙的 collection / localStorage 走 `WriteBatcher`（`H:db/WriteBatcher.ets:16-34`），assets 是单条 `executeSql`（`H:bridge/AssetApi.ets:94-97`），meta 走 Preferences；Android 全部经单线程 executor（`A:web/CapsuleBridge.kt:43`）。桌面端应把 collection / assets / meta / localStorage 的写**全部**放进同一个 per-app 队列 —— 比两端都严，但不改变任何可观察语义。`find`/`findOne`/`count` 在读取前必须 `flush`，否则「写完立刻读」会读到旧数据（`H:bridge/CollectionApi.ets:89, 139, 223`）。

**insert**：`doc` 是**已序列化的 JSON 文本**，宿主不重新序列化业务字段，只把 `_id` 拼进对象开头（`H:bridge/CollectionApi.ets:18-28, 62-78`）：

- 输入 `{"title":"a"}` → 存 `{"_id":"<id>","title":"a"}`；
- 输入 `{}` → 存 `{"_id":"<id>"}`；
- 输入非对象（如 `[1,2]`、`"x"`、空串）→ 存 `{"_id":"<id>","value":<原文或 null>}`。
- 鸿蒙**不校验** `doc` 是否是合法 JSON（字符串拼接直接入库）；Android 会 `parse`，非法时报 `doc 不是合法 JSON: …`（`A:data/DocStore.kt:49-53`）。桌面端取舍见 §10。

**find**：返回 `data_json` **原文**，不重新序列化、不补字段；数组元素之间用 `,` 连接（`H:bridge/CollectionApi.ets:119-127`）。默认过滤 `_deleted = 0`，`includeDeleted:true` 时不过滤。无 `sort` 时按底层扫描顺序返回 —— 桌面端应显式 `ORDER BY rowid`，与 Android 的 `ORDER BY rowid` 对齐（`A:data/DocStore.kt:211-221`），也保证可复现。

**findOne**：同上的过滤 + 排序，最后 `LIMIT 1`；没有结果返回 `data:null`（`H:bridge/CollectionApi.ets:150-157`）。`limit`/`skip` 对它无效（两端都不读）。

**update**：`patch` 是 RFC 7396 JSON Merge Patch 的序列化文本，**合并**不是替换；`null` 表示删除该字段（`H:bridge/CollectionApi.ets:166-192`、`A:data/Json.kt:100-114`）。只更新 `_updated_at`，不动 `_created_at`。`includeDeleted:false`（默认）时只作用于未删除行。

**delete**：软删除，`_deleted = 1` + `_updated_at = now`；只作用于 `_deleted = 0` 的行；返回实际改动行数（`H:bridge/CollectionApi.ets:201-215`）。

**count**：`COUNT(*)`，只受 `q` / `includeDeleted` 影响；`sort`/`limit`/`skip` 一律忽略（`H:bridge/CollectionApi.ets:218-242`）。

**返回行数的已知缺陷**：鸿蒙的 `update`/`delete` 用 `SELECT changes()` 读行数，而真机实测它**恒为 0**（读连接与写连接不是同一条，`H:db/WriteBatcher.ets:131-142`）。Android 返回 `db.update` 的真实值。桌面端必须返回**真实改动行数**（跟 Android），并在契约层面把它当作「匹配/改动行数」而不是鸿蒙那个 0。应用目前不依赖它，但不要复制这个 bug。

#### 1.6.2 assets

`assetAdd`（`H:bridge/AssetApi.ets:56-103`、`A:data/AssetStore.kt:37-80`）：

1. `belongsTo` 缺省 `""`；`mime` 缺省 `"application/octet-stream"`；`ext` 缺省 `""`，给了就必须匹配 `^[a-z0-9]{1,8}$`（先小写化）。
2. `data` 必须是 base64 字符串；按 `floor(len*3/4)` 估算原始字节，超过 **20 MiB** 直接失败（`H:bridge/AssetApi.ets:14, 68-71`、`A:data/AssetStore.kt:31, 43-44`）。
3. `id = "asset_" + newId()`，有 `ext` 时追加 `.` + `ext`（小写）。字节写到 `assets/<appId>/<id>`（§3.7）。
4. 元数据行：`app_id, _id, belongs_to, mime, bytes, created_at, _updated_at`，`created_at = _updated_at = nowIso()`，`_deleted = 0`。**`_updated_at` 必须和 `created_at` 一起写**，留空会让这条记录在同步比较里永远最旧（`H:bridge/AssetApi.ets:91-97`）。
5. 返回 `{"id":id,"url":assetUrl(id)}`。

`assetList`：`WHERE app_id=? AND _deleted=0`，`belongsTo` 给了就再加 `AND belongs_to=?`；`ORDER BY created_at ASC`（鸿蒙）/ `created_at ASC, rowid ASC`（Android，`A:data/AssetStore.kt:91`）。返回数组元素固定五字段：`id,url,belongsTo,mime,bytes`（`H:bridge/AssetApi.ets:109-142`）。

`assetGetMeta`：同一组五字段，但只查一条；不存在或已墓碑返回 `data:null`（`H:bridge/AssetApi.ets:150-173`）。

`assetReadBytes`：先查 `_deleted`；行不存在、是墓碑、或文件不存在 → `data:null`；否则读文件 → `{"dataBase64":"<标准 base64，无换行>"}`（`H:bridge/AssetApi.ets:184-204`、`A:data/AssetStore.kt:128-133`）。

`assetDelete`：**先删文件，再置墓碑**（`_deleted=1, _updated_at=now`）；行永远不物理删除（`H:bridge/AssetApi.ets:218-230`）。文件不存在不算失败。

`assetDeleteAll`：按 `belongs_to` 找出所有 `_id`（**不过滤 `_deleted`**），逐个删文件，然后一条 UPDATE 把这些行全部置墓碑；返回 `ids.length`（`H:bridge/AssetApi.ets:233-262`、`A:data/AssetStore.kt:145-166`）。

#### 1.6.3 meta

`metaGetAll`：返回**全部**键值，值统一为字符串。鸿蒙底层是每应用一个 Preferences 文件（`H:bridge/MetaApi.ets:55-98`），Android 是 `app_meta` 表（`A:data/DocStore.kt:316-327`）。桌面端用 `app_meta` 表（§3）。

`metaSet`：键必须是字符串；值只要不是字符串就序列化成字符串（鸿蒙 `JSON.stringify`，Android `metaString`）。写入后**必须**记影子时间戳 `metaTs.<appId>.<key> = nowIso()`（`H:bridge/MetaApi.ets:135-161`、`A:data/DocStore.kt:340-349`）。影子时间戳不能塞进 `app_meta` 本身 —— `meta.get()` 会把整个对象交给应用，多出来的键应用看得见（`H:bridge/MetaApi.ets:145-155`）。

`metaRemove`：删键并记同样的影子时间戳（删也要有时间，墓碑才能传播，`H:bridge/MetaApi.ets:233-248`）。

`metaInjectUi`：`html` 必须是非空字符串；**原子写** `apps/<appId>/index.html`（临时文件 + fsync + rename，`H:bridge/MetaApi.ets:22-32, 196-197`）；`permissions` 逐项走「只增不改」的声明（`INSERT OR IGNORE`，`H:services/Permissions.ets:106-128`）；返回本次新增的权限与容器给不了的权限（`H:bridge/MetaApi.ets:199-226`）。**它不更新 `manifest.json`** —— 这是当前实现的既定行为，桌面端照做，理由与风险见 §10 / §11。

#### 1.6.4 localStorage 镜像

`lsSet` / `lsRemove` / `lsClear` 落在 `doc_records` 的固定集合 `capsule_localstorage`，`_id` 就是 localStorage 的键（`H:bridge/LocalStorageApi.ets:23-116`、`A:data/DocStore.kt:377-433`）：

- `lsSet`：`data_json = JSON.stringify(value)`（值本身是字符串，所以存成带引号的 JSON 字符串）；`_created_at` 首次写时设 now，`_updated_at` 每次更新；`_deleted` 复位为 0。鸿蒙用 `INSERT ... ON CONFLICT DO UPDATE`（`H:bridge/LocalStorageApi.ets:78-84`），Android 用 update-then-insert（`A:data/DocStore.kt:393-417`），语义相同。
- `lsRemove`：`_deleted=1, _updated_at=now`；键不存在时也不报错。
- `lsClear`：把该应用在 `capsule_localstorage` 里 `_deleted=0` 的行全部置墓碑（Android 少了 `_deleted=0` 这个条件，见 §10）。
- 三者的返回都是 `data:true`。

#### 1.6.5 fileSave

payload 三字段：`name`（缺省 `export.bin`）、`mime`（保留但当前不用）、`data`（base64，必填）。`data` 为空 → `bad_request` / `fileSave 没有内容可存`（`H:bridge/CapsuleBridge.ets:183-199`）。

- 鸿蒙在 `FileExporter.saveBase64` 里按 `len*3/4 > 64 MiB` 拒绝（`H:services/FileExporter.ets:17, 68-75`）；Android 在桥接里做同样的估算检查并抛 `文件太大，单次导出上限 64MB`（`A:web/CapsuleBridge.kt:219-223`）。
- 文件名先过 `safeName`：只取最后一段、控制字符与 `<>:"|?*` 换成 `_`、去掉结尾的点和空格、空/`.`/`..` → `export.bin`、超 100 字符截断但保留 ≤16 字符的后缀（`H:services/FileExporter.ets:180-207`）。
- 再走 `betterName`：应用名非空且主文件名（第一个 `.` 之前、trim、小写）命中占位词 `untitled, unnamed, document, 无标题, 未命名, 新建文档` 时，换成 `appName + 原后缀`；后缀整段保留（`.bento.html` 是双后缀，切错系统就不知道用什么打开）（`H:bridge/CapsuleBridge.ets:263-284`、`A:web/CapsuleBridge.kt:339-346`）。
- 用户取消**不是错误**：返回 `saved:false`，`uri:""`，`name`/`size` 照给（`H:services/FileExporter.ets:149-153`）。
- 返回 `{"saved":bool,"name":string,"uri":string,"size":number}`；`size` 是原始字节数，不是 base64 长度。

#### 1.6.6 bentoApplyRuntime

仅当应用 `format == "bento"` 时可用；否则 `bad_request` / `这个应用不是 Bento 文档`（`H:bridge/CapsuleBridge.ets:219-222`）。

- `rt` 必须非空；`rt` 与 `css` 各自长度上限 **2 097 152** 字符（同一常量 `2 * 1024 * 1024`）；超限 `bad_request` / `运行时块过大`（`H:bridge/CapsuleBridge.ets:236-242`）。
- `rt` 是完整的 `<script id="bento-rt" …>…</script>` 块，`css` 是 `<script id="bento-rt-css" …>…</script>` 块；宿主只替换运行时，不碰 `#bento-doc`（`H:bridge/CapsuleBridge.ets:209-217`）。
- 成功时 `data` 是 `{"ok":true,"changed":boolean,"message":string}` —— 注意**信封里再套一个 `ok`**，应用读的是 `data.ok`（`S:399-405`）。
- 运行时内容没变时 `changed:false` 且 `ok:true`（`H:services/BentoUpdater.ets:195-205`）。

#### 1.6.7 infoSync

返回（鸿蒙）：

```json
{"ok":true,"data":{"appId":"html.app-1a2b3c4d","apiVersion":1,"format":"html","bentoRuntimeSize":0}}
```

Android 多一个 `"platform":"android"`（`A:web/CapsuleBridge.kt:237-254`）。字段规则：

| 字段 | 类型 | 规则 |
|---|---|---|
| `appId` | string | 当前应用；不得来自页面 |
| `apiVersion` | number | 固定 `1`（`H:bridge/CapsuleBridge.ets:333`） |
| `format` | string | `manifest.format` 的原始值：`builtin` / `capsule` / `bento` / `html` |
| `bentoRuntimeSize` | number | 仅 bento 读；是 `<script id="bento-rt" data-len="N">` 的 `N`，读不到 `0`（`H:bridge/CapsuleBridge.ets:326-330`、`H:services/BentoUpdater.ets:330-340`） |
| `platform` | string | 仅 Android 有；桌面端必须加 `"platform":"desktop"`（见 §10） |

#### 1.6.8 diagnostics

成功 `data` 固定形状：`{"appId":string,"checks":string[]}`（`H:bridge/CapsuleBridge.ets:361-396`、`A:web/CapsuleBridge.kt:292-304`）。`checks` 每一项是「名字: 结论」的人读字符串，**内容不属于应用契约**，两端不同：

- 鸿蒙：`json_extract`、`json 类型保真`、`json_patch`、`changes()` 四项（`H:bridge/CapsuleBridge.ets:369-393`）；
- Android：查询引擎、集合数、已授予权限三项（`A:web/CapsuleBridge.kt:293-297`）。

桌面端应当真跑 SQLite 探针（`json_extract` / 类型保真 / `json_patch` / `changes()`），形状不变。

#### 1.6.9 pageError

页面未捕获错误或未处理的 Promise 拒绝（`S:47-66`）。payload：

```json
{"kind":"error","message":"Uncaught TypeError: Cannot read properties of null (reading 'items')","where":"lian://html.app-0002b5f1/index.html:42:17"}
```

`kind` 是 `"error"` 或 `"rejection"`；`where` 对 rejection 是空串。宿主只记日志，`data` 回 `null`，绝不改变页面行为（`H:bridge/CapsuleBridge.ets:349-352`、`A:web/CapsuleBridge.kt:286-289`）。

#### 1.6.10 sync / peer

五个方法固定返回 `not_implemented`（`H:bridge/CapsuleBridge.ets:422-445`、`A:web/CapsuleBridge.kt:308-333`）：

```json
{"ok":false,"error":"not_implemented","message":"sync.isConfigured 尚未实现（当前版本只提供 collection / assets / meta）"}
```

鸿蒙的 `message` 带括号后缀，Android 只有 `"<what> 尚未实现"`。桌面端建议用鸿蒙的完整句子（更明确）。注意垫片**已经删掉了 `capsule.sync` / `capsule.peer`**，应用拿不到这两个模块；保留桥接方法只为协议完整（`S:615-628`）。

### 1.7 调度、并发与生命周期（宿主必须保证）

1. **同一应用的调用串行。** 写操作之间不能交错；Android 用单线程 executor（`A:web/CapsuleBridge.kt:43`），鸿蒙用单事务批处理（`H:db/WriteBatcher.ets:16-34`）。桌面端建议每个 app 一个 worker 队列，队列内顺序执行。
2. **读己之写。** 任何 `find` / `findOne` / `count` 之前必须先落盘此前排队的写；否则「insert 后立刻 find」查不到（`H:bridge/CollectionApi.ets:89, 139, 223`）。
3. **结果是发给「发起调用的那个 WebView」的。** 不是广播，不是发给主窗口。多窗口并存时按 WebView label 路由回调。
4. **页面导航/关闭后，未完成的回调直接丢弃。** Android 用 `destroyed` 标志（`A:web/CapsuleBridge.kt:44-57, 348-351`）；桌面端在 WebView 销毁时清空该 app 的待回传表。
5. **同一 appId 的多个窗口共享数据，但不共享回调表。** 回调 id 只在发起它的页面内有效。
6. **失败也要回传。** 任何分支都必须产生一个信封；「回调永远不来」在应用侧表现为 30 秒后超时，且无法区分「慢」和「死了」（`H:bridge/CapsuleBridge.ets:96-110`）。
7. **不要在宿主侧提前返回空数据。** 做不到就返回明确的 `ok:false`；返回空数组/空对象会让应用以为数据没了（`H:bridge/CapsuleBridge.ets:417-425` 的注释）。

---

## 2. JS 垫片 API

文件：`S:`（786 行）。它是一个 IIFE，`'use strict'`，在入口 HTML 的 `<head>` 之后注入，**必须早于应用自己的任何脚本**（`S:24-35`、`H:web/ShimInjector.ets:1-14`）。

### 2.0 加载前置条件

| 全局 | 谁注入 | 何时 | 缺了会怎样 |
|---|---|---|---|
| `window.capsuleBridge` | 宿主原生 | 页面任何脚本之前 | 垫片打印 `[capsule] 桥接未注入。这个页面不是通过奁打开的吗？` 并直接 `return`，`window.capsule` **不存在**（`S:31-35`） |
| `window.__capsuleLSSeed` | 宿主，内联 `<script>` | 垫片之前 | 垫片按 `{}` 处理，应用读到空 localStorage，可能用默认值覆盖真实数据（`S:704-707`、`H:web/ShimInjector.ets:33-46`） |
| `window.__capsuleAssetBase` | 宿主，内联 `<script>` | 垫片之前（可选） | 默认 `lian://asset/`；桌面端若不用 `lian://`，**必须**注入（`S:492-496`、`A:web/ShimInjector.kt:34-36`） |

注入顺序（`H:web/ShimInjector.ets:181-211`、`A:web/ShimInjector.kt:24-42`）：

```text
viewport（仅缺失时）
  → window.__capsuleLSSeed = {…};
  → window.__capsuleAssetBase = "…";      // 鸿蒙不注入，Android 注入
  → <script src="/v1/capsule-shim.js"></script>
  → （head 末尾）<style>:root{--primary-seed:#xxxxxx;}</style>   // 仅当应用声明了主题色
```

版本闸门：应用声明 `<meta name="capsule-api-version" content="N">`，`N > 1` 时**不注入垫片**，改成一段 `DOMContentLoaded` 后替换 `body` 的提示脚本（`H:web/ShimInjector.ets:188-196`）。`N` 缺失或解析失败按 `1` 处理（`H:web/ShimInjector.ets:125-139`）。

### 2.1 全局表面总表

| 入口 | 类型 | 说明 |
|---|---|---|
| `window.capsule` | object | 应用唯一应该使用的 API |
| `window.capsule.apiVersion` | number（只读） | 固定 `1`；`defineProperty`，`writable:false, configurable:false, enumerable:true`（`S:679-684`） |
| `window.capsule.diagnostics()` | function → Promise | §2.8 |
| `window.capsule.collection(name)` | function → object | §2.2 |
| `window.capsule.assets` | object | §2.3 |
| `window.capsule.meta` | object | §2.4 |
| `window.capsule.file.save(name, content)` | function → Promise | §2.5 |
| `window.capsule.native.getInfo()` | function → object（**同步**） | §2.6 |
| `window.capsule.ai.generateText(options)` | function → Promise（永远 reject） | §2.7 |
| `window.localStorage` | Storage 镜像 | §2.9 |
| `window.showSaveFilePicker(options)` | function → Promise\<handle\> | §2.10 |
| `window.__capsuleDeliver(id, rawJson)` | function | 宿主专用；页面不应调用 |
| `document.documentElement[data-capsule]` | string `"1"` | 应用据此判断「跑在容器里」（`S:781-782`） |

> `window.capsule.sync` 和 `window.capsule.peer` **不存在**。这不是没实现，是设计上删掉了 —— 同步是宿主级能力，应用不该驱动（`S:615-628`）。

### 2.2 collection

`capsule.collection(name)` 返回一个集合句柄。**集合名非法时同步 `throw`**，不是返回 rejected Promise：

```js
capsule.collection('bad name')
// Uncaught Error: 集合名非法（字母开头，只含字母/数字/下划线，最长 32 位）: bad name
```

规则：`/^[A-Za-z][A-Za-z0-9_]{0,31}$/`，允许大写/驼峰；与宿主侧 `COLLECTION_NAME_RE` 逐字相同（`S:176-182`、`H:db/RdbManager.ets:62`、`A:data/DocStore.kt:12`）。宿主的 `capsule_` 保留前缀检查**不在垫片里**，由宿主报 `集合名前缀 capsule_ 为容器保留`（`H:db/RdbManager.ets:71-81`）。

句柄成员：

| 成员 | 签名 | 线上 payload | 返回（解信封后的 `data`） | 何时 reject |
|---|---|---|---|---|
| `name` | string 属性 | — | — | — |
| `insert(doc)` | `insert(doc: any)` | `{"c":name,"doc":JSON.stringify(doc)}` | 新 `_id` 字符串 | `doc` 无法序列化（循环引用、BigInt）时同步抛 `TypeError`；宿主拒绝时 reject |
| `find(query?, options?)` | 见下 | `{"c","q"?,"sort"?,"limit"?,"skip"?,"includeDeleted"?}` | 文档数组 | 查询非法、超时、宿主失败 |
| `findOne(query?, options?)` | 同上 | 同上 | 文档或 `null` | 同上 |
| `update(query, patch)` | `update(query: object, patch: object)` | `{"c","q":query,"patch":JSON.stringify(patch)}` | 影响行数 | 同上 |
| `remove(query)` | `remove(query?: object)` | `{"c","q"?:query}` | 影响行数 | 同上 |
| `delete(query)` | `remove` 的**同一函数引用** | 同上 | 同上 | 同上 |

`packQuery` 的精确行为（`S:164-174`）：

```js
var p = { c: name };
if (query)   { p.q = query; }
if (options) {
  if (options.sort)           { p.sort = options.sort; }
  if (options.limit)          { p.limit = options.limit; }
  if (options.skip)           { p.skip = options.skip; }
  if (options.includeDeleted) { p.includeDeleted = true; }
}
```

因此：

- `find()` / `find(undefined)` / `find(null)` 都不带 `q`；
- `limit: 0`、`skip: 0`、`includeDeleted: false` 被**省略**（宿主拿到的就是默认值）；
- `sort: {}` 是 truthy，会原样带上；
- `query: {}` 是 truthy，会带上一个空对象（宿主翻成 `1 = 1`）。

`update` 的 `patch` 在垫片里先 `JSON.stringify`；宿主把它当**文本**用，不解析成对象再合并。`patch: null` 会得到字符串 `"null"`，RFC 7396 语义是「整体替换成 null」，而 `data_json` 必须保持对象，所以宿主会包成 `{"_id":…,"value":null}`（见 §4.7）。

### 2.3 assets

| 成员 | 签名 | 行为 | 返回 | 抛/拒 |
|---|---|---|---|---|
| `add(opts)` | `{file: File\|Blob, belongsTo?: string}` | 读成 base64；`ext` 从文件名推、推不出从 MIME 推；`mime` 从 data URL 取，取不到 `application/octet-stream` | `{id,url}` | 缺 `file` → `assets.add 需要 { belongsTo, file }`；读文件失败 reject |
| `list(opts?)` | `{belongsTo?: string}` | 组装 `{"belongsTo": opts.belongsTo \|\| null}` | 数组（五字段） | 宿主失败 |
| `delete(id)` | `string` | `{"id":id}` | `true` | 宿主失败 |
| `deleteAll(opts)` | `{belongsTo: string}` | 缺 `belongsTo` 直接 reject | 删除条数 | `assets.deleteAll 需要 { belongsTo }` |
| `getUrl(id)` | `string` | **同步**拼串：`(window.__capsuleAssetBase \|\| 'lian://asset/') + id` | URL 字符串 | 不抛 |
| `getMeta(id)` | `string` | `{"id":id}` | 元数据对象或 `null` | 宿主失败 |
| `readBytes(id)` | `string` | `{"id":id}`，再把 `dataBase64` 解成字节 | `Uint8Array` 或 `null` | `atob` 失败时 Promise reject；宿主失败同样 reject |

`add` 的 `extOf` 规则（`S:262-275`）：

1. 取文件名最后一个 `.` 之后、小写；匹配 `^[a-z0-9]{1,8}$` 就用它；
2. 否则按 MIME 查表：`image/png→png, image/jpeg→jpg, image/gif→gif, image/webp→webp, image/svg+xml→svg, application/pdf→pdf, text/plain→txt, text/html→html, application/json→json`；
3. 都没有 → `bin`。

`readBytes` 的返回语义：`r.dataBase64 == null` 时返回 `null`（宿主用 `data:null` 表示「不存在/已删除」）；否则 `atob` + `charCodeAt` 转 `Uint8Array`（`S:277-285, 513-520`）。

### 2.4 meta

| 成员 | 签名 | 线上 payload | 返回 | 说明 |
|---|---|---|---|---|
| `get()` | **无参** | `{}` | `{key: stringValue, …}` | 一次给全部；需要单键自己取 `(await get()).schemaVersion`（`S:523-534`） |
| `set(key, value)` | `key: string, value: any` | `{"key":key,"value":value}` | `true` | 值在宿主侧转字符串 |
| `remove(key)` | `string` | `{"key":key}` | `true` | 容器扩展，真 API 没有（`S:538-539`） |
| `injectUi(html, permissions?)` | `html: string, permissions?: string[]` | `{"html":html,"permissions":permissions \|\| []}` | `{newPermissions: string[], unavailable: string[]}` | `html` 为空/非字符串 → reject `meta.injectUi 需要一段 HTML`；写入下次打开生效（`S:541-569`） |

### 2.5 file.save

```js
await capsule.file.save('成绩单.csv', csvText)
await capsule.file.save('画.png', canvasBlob)
```

- `content` 是 `Blob` 时原样用；否则 `new Blob([content])`，所以字符串、`ArrayBuffer`、`Uint8Array`、数组都可以（`S:587-595`）。
- 读成 base64（不带 `data:` 前缀），调 `fileSave`，超时预算 `HUMAN_TIMEOUT_MS = 600000`（`S:89, 591-594`）。
- 返回 `{saved,name,uri,size}`。**用户取消时 `saved:false` 且 Promise 正常 resolve**，不 reject（`H:services/FileExporter.ets:149-153`）。
- 客户端**不做体积预检**；超 64 MiB 由宿主拒绝，Promise 以 `Error` reject，`err.code` 为宿主的 error 码。

### 2.6 native.getInfo

**同步**，不走回调。实现（`S:599-613`）：

```js
var raw = JSON.parse(bridge.infoSync());
return (raw && raw.ok === true && raw.data) ? raw.data : raw;
```

- 宿主返回带信封（当前两端都带）→ 解出 `data`；
- 宿主直接返回数据对象（无信封）→ 原样返回；
- `JSON.parse` 失败或 `infoSync` 抛 → 返回 `{appId: null, apiVersion: 1}`。

典型返回：

```js
{ appId: "bento.app-1a2b3c4d", apiVersion: 1, platform: "desktop", format: "bento", bentoRuntimeSize: 650079 }
```

### 2.7 ai.generateText

**永远 reject**，错误信息逐字（`S:629-668`）：

```text
capsule.ai.generateText 在当前容器上不可用：HarmonyOS 不向三方应用提供文本生成能力。请让应用在拿不到 AI 时走降级路径。
```

如果 `options.onToken` 是函数，末尾追加 `（与 onToken 无关，任何形式都会失败）`。桌面端如果没有 AI 后端，必须保留这个「明确拒绝」而不是删掉方法 —— 删掉会让应用拿到 `undefined is not a function`，整个 AI 面板崩掉，而不是优雅降级。

### 2.8 diagnostics

`capsule.diagnostics()` → `call('diagnostics', {})`，无参数。返回 `{appId, checks: string[]}`（`S:462-463`）。这是容器扩展，真 API 没有。

### 2.9 localStorage 镜像

垫片用 `defineProperty(window, 'localStorage', {configurable:true, get(){return mirror}})` 覆盖；不可配置时退回直接赋值；再失败则打印 `[capsule] 无法接管 localStorage，应用数据不会持久化: …` 并放弃（`S:762-779`）。

镜像接口（`S:726-760`）：

| 成员 | 行为 |
|---|---|
| `length`（getter） | `keys.length` |
| `key(i)` | `Number(i)`，越界返回 `null` |
| `getItem(k)` | 键存在则返回字符串，否则 `null` |
| `setItem(k, v)` | 键和值都 `String()`；新键追加到 `keys` 末尾；内存立即更新；`lsSet` **fire-and-forget**（失败只 `console.warn`，不抛） |
| `removeItem(k)` | 不存在直接返回（不落盘）；存在则从 `data`/`keys` 删除并 `lsRemove` |
| `clear()` | 清空内存并 `lsClear` |

种子：`window.__capsuleLSSeed` 的每个键值 `String()` 后按**对象键顺序**进入 `keys`；种子值本身必须是字符串（宿主用 `JSON.stringify` 拼字面量）。键序 = 种子顺序 + 新增顺序；删除后再加会到末尾 —— 与原生 `Storage` 的插入顺序语义一致（`S:703-714, 739-743`）。

### 2.10 showSaveFilePicker 接管

垫片**无条件覆盖** `window.showSaveFilePicker`（`S:345-443`）。它返回一个「像 `FileSystemFileHandle`」的对象：

```js
{
  kind: 'file',
  name: suggestedName || 'export.bin',
  createWritable: () => Promise<Writable>,
  getFile: () => Promise<Blob>   // 永远是空 Blob
}
```

`Writable`：

| 方法 | 行为 |
|---|---|
| `write(chunk)` | 追加到内存数组；已 `close`/`abort` 后 reject `writable 已经关闭` |
| `close()` | 只生效一次；把 chunks 合成 Blob 后 `flush()` |
| `abort()` | 标记完成、清空 chunks、resolve |
| `seek()` / `truncate()` | 无害空实现，resolve `undefined` |

`flush()` 的分支（`S:365-408`）：

1. 取 `window.capsule.native.getInfo()`；异常则按普通保存。
2. `info.format !== 'bento'` → 普通保存：base64 → `fileSave`（600 秒预算）→ 要求 `res.saved === true`，否则抛 `AbortError`。
3. 是 bento：`readAsText(blob)`，用正则抽 `<script id="bento-rt" …>…</script>`；抽不到 → 普通保存。
4. 取 `css = scriptBlock(text,'bento-rt-css')`；`current = info.bentoRuntimeSize`，`next = data-len(rt)`。
5. **`current > 0 && next <= current`** → 普通保存（另存为，或旧运行时）。
6. 否则 `bentoApplyRuntime({rt, css})`（600 秒预算）；`res.ok !== true` 抛普通 `Error`；成功后 `console.log('[capsule] Bento 文档内更新：…')`。

`scriptBlock` 的正则逐字：`<script\b[^>]*\bid="ID"[^>]*>[\s\S]*?<\/script>`，`i` 标志（`S:331-337`）；`data-len` 取 `/data-len="(\d+)"/`（`S:339-343`）。

**取消语义**：`abortError()` 优先 `new DOMException('用户取消了保存','AbortError')`，环境不支持时退回 `Error` 且 `name='AbortError'`（`S:445-454`）。应用会按 `e.name === 'AbortError'` 区分取消与出错，宿主不能让这条路径变成普通错误。

### 2.11 页面错误转发

`window.addEventListener('error'|'unhandledrejection')`，把 `{kind, message: String(message).slice(0,400), where}` 通过 `bridge.pageError(…, 'err'+n)` 送给宿主；整段 `try/catch`，转发失败绝不影响页面（`S:47-66`）。`where` 形如 `filename:lineno:colno`，没有就是空串。

### 2.12 垫片会抛出的错误（应用可能匹配文案）

| 场景 | 错误 | 来源 |
|---|---|---|
| 桥接对象不存在 | `桥接方法不存在: <method>（可能是奁的版本太旧）` | `S:113-116` |
| 30 秒/10 分钟超时 | `[<method>] 桥接超时（<budget>ms 未返回）` | `S:122-127` |
| 回传不是 JSON | `[<method>] 桥接返回了非 JSON: <前 200 字符>` | `S:134-139` |
| 信封 `ok !== true` | `[<method>] <message 或 '桥接拒绝了这次调用'>`，`err.code = res.error` | `S:141-146` |
| 原生调用同步抛 | `[<method>] 调用抛异常: <message>` | `S:151-159` |
| 集合名非法 | `集合名非法（字母开头，只含字母/数字/下划线，最长 32 位）: <name>` | `S:180-182` |
| assets.add 缺 file | `assets.add 需要 { belongsTo, file }` | `S:470-472` |
| assets.deleteAll 缺 belongsTo | `assets.deleteAll 需要 { belongsTo }` | `S:483-485` |
| injectUi html 为空 | `meta.injectUi 需要一段 HTML` | `S:562-564` |

> 注意：`err.code` 直接取宿主信封里的 `error`；如果宿主返回的成功信封没有 `data`（例如 `{"ok":true}`），`resolve(undefined)`，不报错。

### 2.13 已知边界（不要「顺手修」）

1. `collection(name)` 的校验错误是**同步 throw**。桌面端如果把它改成异步 reject，应用启动脚本里那句 `capsule.collection('timeEntries')` 的行为就变了。
2. `find` 的 options 用 truthy 判断，`limit:0` / `skip:0` / `includeDeleted:false` 不会出现在 payload 里；宿主不能指望它们「显式传了」。
3. `insert` 在垫片里就 `JSON.stringify(doc)`；如果 `doc` 是 `undefined`，`JSON.stringify` 返回 `undefined`，`JSON.stringify({c,doc:undefined})` 会把 `doc` 键整个丢掉，宿主报 `缺少字符串字段: doc`。
4. `assets.list` 把空字符串 `belongsTo` 变成 `null`，宿主因此列出全部；应用想筛「无归属」的资产做不到。
5. `localStorage` 的写盘是 fire-and-forget；页面关闭前没送达的写可能丢。宿主不保证持久化确认。
6. `showSaveFilePicker` 的 `getFile()` 永远返回空 Blob；应用若先 `getFile()` 再读内容会拿到空。

---

## 3. 存储层

### 3.1 数据库文件

| 平台 | 路径 | 来源 |
|---|---|---|
| 鸿蒙 | `context.databaseDir` 下再探一层 `rdb/`：`.../database/<module>/rdb/lian.db`（用 `fs.accessSync` 实测，不写死） | `H:db/RdbManager.ets:17-40` |
| Android | `databases/lian.db`（`SQLiteOpenHelper`，`DB_NAME="lian.db"`，`DB_VERSION=1`） | `A:data/LianDatabase.kt:104-106` |
| 桌面（已定） | `<数据根>/databases/lian.db` | `D:src-tauri/src/paths.rs:58-64`、`D:src-tauri/src/db.rs:19-27` |

打开参数：`journal_mode=WAL`、`synchronous=NORMAL`、`foreign_keys=OFF`（`D:src-tauri/src/db.rs:19-27`；Android 也显式关外键，`A:data/LianDatabase.kt:25-28`）。WAL 是必须的：同步/导入会长时间持有读，而应用在写。

**表结构版本**：桌面端用 `PRAGMA user_version = 1`（`D:src-tauri/src/db.rs:16-17, 29-90`）。鸿蒙没有版本号，用 `PRAGMA table_info` 做列级迁移（`H:db/RdbManager.ets:205-245`）。

> **五张表是 Android 的形状，不是鸿蒙的。** 鸿蒙的 RDB 里只有 `doc_records` / `lian_assets` / `lian_permissions` 三张；`app_meta` 在鸿蒙上体现为「每个 appId 一个 Preferences 文件」，`sync_state` 体现为名为 `lian-sync` 的 Preferences（`H:bridge/MetaApi.ets:55-64`、`H:services/sync/SyncConfig.ets:16`、`H:services/sync/SyncState.ets:38-44`）。桌面端按 Android 落成表，是为了让 `.capsule` 导入、备份、同步三条路都只有一套读写代码。

### 3.2 DDL（逐字）

来源：`A:data/LianDatabase.kt:30-97`；桌面端必须一字不差（`D:src-tauri/src/db.rs:38-87` 已按此建表）。

```sql
CREATE TABLE IF NOT EXISTS doc_records (
    app_id      TEXT NOT NULL,
    collection  TEXT NOT NULL,
    _id         TEXT NOT NULL,
    _created_at TEXT NOT NULL,
    _updated_at TEXT NOT NULL,
    _deleted    INTEGER NOT NULL DEFAULT 0,
    data_json   TEXT NOT NULL,
    PRIMARY KEY (app_id, collection, _id)
);
CREATE INDEX IF NOT EXISTS idx_doc_scope
    ON doc_records (app_id, collection);
CREATE INDEX IF NOT EXISTS idx_doc_scope_live
    ON doc_records (app_id, collection, _deleted);

CREATE TABLE IF NOT EXISTS lian_assets (
    app_id      TEXT NOT NULL,
    _id         TEXT NOT NULL,
    belongs_to  TEXT,
    mime        TEXT NOT NULL,
    bytes       INTEGER NOT NULL DEFAULT 0,
    created_at  TEXT NOT NULL,
    _updated_at TEXT NOT NULL DEFAULT '',
    _deleted    INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (app_id, _id)
);
CREATE INDEX IF NOT EXISTS idx_asset_belongs
    ON lian_assets (app_id, belongs_to);

CREATE TABLE IF NOT EXISTS lian_permissions (
    app_id     TEXT NOT NULL,
    permission TEXT NOT NULL,
    reason     TEXT NOT NULL DEFAULT '',
    granted    INTEGER NOT NULL DEFAULT 0,
    asked_at   TEXT,
    PRIMARY KEY (app_id, permission)
);

CREATE TABLE IF NOT EXISTS app_meta (
    app_id TEXT NOT NULL,
    key    TEXT NOT NULL,
    value  TEXT NOT NULL,
    PRIMARY KEY (app_id, key)
);

CREATE TABLE IF NOT EXISTS sync_state (
    key   TEXT PRIMARY KEY,
    value TEXT NOT NULL
);
```

**禁止改列名、加列、换主键。** 同步快照按行导出，两端表结构不同就意味着同一份数据在手机能读、桌面读不出来（`D:src-tauri/src/db.rs:35-37` 的注释）。

### 3.3 列语义

#### `doc_records`（所有集合共用一张表）

| 列 | 类型 | 含义 | 写入规则 |
|---|---|---|---|
| `app_id` | TEXT | 应用隔离键 | 只来自宿主；永远是绑定参数 |
| `collection` | TEXT | 集合名 | 匹配 `^[A-Za-z][A-Za-z0-9_]{0,31}$`，不得以 `capsule_` 开头 |
| `_id` | TEXT | 记录 id | `newId()`；同一 `(app_id,collection)` 内唯一 |
| `_created_at` | TEXT | 首次插入时刻 | `nowIso()`；之后**永不修改** |
| `_updated_at` | TEXT | 最后一次变更时刻 | 插入/更新/软删都写成 `nowIso()` |
| `_deleted` | INTEGER | 墓碑 | `0` 正常，`1` 已删；永远不物理删行 |
| `data_json` | TEXT | 文档原文（含 `_id` 字段） | 插入时把 `_id` 拼进开头；更新走 `json_patch` |

#### `lian_assets`（元数据；字节在文件系统）

| 列 | 类型 | 含义 | 写入规则 |
|---|---|---|---|
| `app_id` | TEXT | 应用隔离 | 宿主 |
| `_id` | TEXT | 资产 id，**带扩展名** | 见 §3.7 |
| `belongs_to` | TEXT NULL | 归属（应用自定义的文档 id / 逻辑分组） | 缺省 `''`；`.capsule` 随包资产固定 `'bundle'` |
| `mime` | TEXT | MIME | 缺省 `application/octet-stream`；路由时**不读它**，按后缀推（§6.4） |
| `bytes` | INTEGER | 原始字节数 | 解码后的 `len`，不是 base64 长度 |
| `created_at` | TEXT | 首次写入时刻 | `nowIso()`；注意**没有前导下划线** |
| `_updated_at` | TEXT | 最后一次变更 | 插入/软删都写；默认 `''` 只为兼容老库 |
| `_deleted` | INTEGER | 墓碑 | `1` 时列表/元数据/读字节都不可见，字节文件删除 |

#### `lian_permissions`（执行依据，不是日志）

| 列 | 类型 | 含义 | 写入规则 |
|---|---|---|---|
| `app_id` | TEXT | 应用 | 宿主 |
| `permission` | TEXT | 权限 id | 目前只认 `network`、`ai`；未知权限也存，但永远不可用 |
| `reason` | TEXT | 给用户看的一句话 | 声明时取应用给的 reason；为空则用 `describePermission(id)`（`H:services/Permissions.ets:118`） |
| `granted` | INTEGER | 用户是否放行 | `0`/`1`；只有用户操作能改（`H:services/Permissions.ets:130-153`） |
| `asked_at` | TEXT NULL | 问过用户的时间 | `NULL` = 从未问过；ISO = 问过（决定见 §3.6） |

#### `app_meta`

| 列 | 类型 | 含义 |
|---|---|---|
| `app_id` | TEXT | 应用 |
| `key` | TEXT | 键；**不能**放容器内部时间戳（`metaTs.*` 属于 `sync_state`） |
| `value` | TEXT | 一律字符串。数字 `2` 存成 `"2"`，对象存成紧凑 JSON 文本 |

`meta.get()` 返回的就是这张表的全部行；值永远是字符串，应用要比较数字自己 `parseInt`（`H:bridge/MetaApi.ets:34-42`）。

#### `sync_state`

| 列 | 类型 | 含义 |
|---|---|---|
| `key` | TEXT | 全局键，**不带 `app_id` 列**，靠字符串前缀做命名空间 |
| `value` | TEXT | 值 |

已知键（`H:services/sync/SyncEngine.ets:435-545, 1000-1060`、`H:services/sync/SyncConfig.ets:24-28`、`H:bridge/MetaApi.ets:156`）：

| 键 | 值 | 用途 |
|---|---|---|
| `dav.base` | URL | WebDAV 服务器 |
| `dav.user` | string | 用户名 |
| `dav.secret` | string | **加密后**的密码（桌面端应用 OS keychain 或加密存储；⚠️ 具体方案待定） |
| `dav.root` | string | 网盘目录名，默认 `奁` |
| `sync.lastAt` | ISO | 上次**整轮成功**的时间 |
| `fp.<appId>` | string | 上次同步时本机指纹 |
| `etag.<appId>` | string | 上次看到的远端 etag |
| `codeFp.<appId>` | string | 本机代码指纹 |
| `codeIso.<appId>` | ISO | 上次对齐后的 `code.updatedAt` |
| `metaTs.<appId>.<key>` | ISO | meta 的影子时间戳（§7.9） |

### 3.4 时间格式与时区

| 场景 | 格式 | 例子 | 来源 |
|---|---|---|---|
| 文档/资产/meta 时间戳 | JS `toISOString()`：UTC、毫秒、`Z`、定长 24 字符 | `2026-10-15T01:23:45.678Z` | `H:bridge/IdGen.ets:27-29`、`A:data/Json.kt:22` |
| 文件名里的本地日期（备份） | 本机时区的 `YYYY-MM-DD` | `2026-10-15` | `H:services/DataExport.ets:878` 附近 |
| `.capsule` 内部 `datetime('now')` | UTC、**空格分隔、无 T/Z** | `2026-10-04 23:38:35` | `H:services/CapsuleExporter.ets:210-227` |
| 历史快照文件名 | ISO 的 `:` 和 `.` 换成 `-` | `2026-10-08T02-56-50-536Z` | `H:services/sync/SyncEngine.ets:930-932` |

**时区规则**：所有 `_created_at` / `_updated_at` / `_deleted_at` 语义的时间一律 UTC，**不得**写本地时间、不得写无时区串。定长 + UTC 让「字典序 = 时间序」成立，合并逻辑直接比字符串（`H:services/sync/SyncMerge.ts:90-116`）。

### 3.5 软删除

**永远不物理删 `doc_records` / `lian_assets` 的行**。删除 = `_deleted = 1` + `_updated_at = now`。理由：删除本身是要传播的事件；行没了，另一端下次上传会把它「复活」（`H:bridge/CollectionApi.ets:194-200`、`H:bridge/AssetApi.ets:206-217`）。

| 读路径 | 是否含墓碑 | 来源 |
|---|---|---|
| `collection.find` / `findOne` / `count` | 默认排除；`includeDeleted:true` 时包含 | `H:bridge/CollectionApi.ets:97-99, 143-145, 227-229` |
| `collection.update` / `delete` | 默认排除；`includeDeleted` 控制 | `H:bridge/CollectionApi.ets:182-184, 207-208` |
| `assets.list` / `getMeta` / `readBytes` | 永远排除 | `H:bridge/AssetApi.ets:115-116, 155-156, 190-192` |
| `assets.deleteAll` | **包含**墓碑（按 `belongs_to` 全置 1） | `H:bridge/AssetApi.ets:238-258` |
| 同步快照 / `.capsule` 导出 | 快照**包含**墓碑；`.capsule` 导出只含未删 | `H:services/sync/LocalStore.ets:80-120`、`H:services/CapsuleExporter.ets:305-327` |
| 备份（STD-001） | 附件墓碑不导出；行墓碑随 snapshot 导出 | `H:services/DataExport.ets:240-246` |

资产墓碑还多一步：**立刻删本机字节文件**，行保留（`H:bridge/AssetApi.ets:218-230`）。同步收到资产墓碑时，也只删本机字节、**不删远端文件**（`H:services/sync/SyncEngine.ets:660-675`）。

### 3.6 权限的默认值（两版不同，必须先定）

| | 鸿蒙 | Android |
|---|---|---|
| 生效集合 | `KNOWN_PERMISSIONS` 里 `available=true` 且**未被显式拒绝**的 | `granted = 1` 的 |
| 判据 | `denied` = `granted=0 AND asked_at IS NOT NULL`；没问过 = 给 | 默认拒绝；没行 = 拒绝 |
| 代码 | `H:services/Permissions.ets:205-233` | `A:data/PermissionStore.kt:83-101` |
| 理由 | 老应用没有权限行，默认拒绝会让它们更新后突然断网 | 新平台没有历史包袱，最小权限 |

桌面端**跟 Android：默认拒绝**。桌面是全新平台，没有「已装应用」的历史包袱；默认放行会让任何导入的 HTML 一上来就能联网，而 CSP 是唯一约束（`D:src-tauri/src/db.rs:120-142` 已按 `granted=1` 实现）。代价与补救：

- 未授权时应用必须看到 `connect-src 'none'`（§6.7），而不是只关一个 UI 开关；
- **权限页必须始终显示已知权限**（`network`、`ai`），哪怕应用从未调用 `meta.injectUi`。否则一个没声明 `network` 的应用在桌面上永远没有入口开启网络 —— Android 的 `list()` 就是「已知权限即使没有行也合成一行」的做法（`A:data/PermissionStore.kt:63-80`）；
- 首次打开一个**声明了** `network` 的应用时，宿主应当主动提示授权；没声明的应用由用户在权限页手动开。

这条会与鸿蒙行为不同，列在 §10。

### 3.7 asset 字节的落盘路径与命名

```
<数据根>/assets/<appId>/<assetId>
```

| 平台 | 根 | 来源 |
|---|---|---|
| 鸿蒙 | `filesDir/assets/<appId>/` | `H:bridge/AssetApi.ets:42-44` |
| Android | `filesDir/assets/<appId>/` | `A:data/AssetStore.kt:33-35` |
| 桌面 | `<数据根>/assets/<appId>/` | `D:src-tauri/src/paths.rs:50-56` |

**assetId 生成**（`H:bridge/IdGen.ets:12-24`、`A:data/Json.kt:90-98`）：

```text
newId()      = base36(Date.now()) + "_" + base36(counter % 1296, 2) + base36(random(0..1679615), 4)
newAssetId() = "asset_" + newId()
```

例子：`asset_lx3k9a2_b2c1.png`。`asset_` 之后的时间段是**毫秒时间戳的 36 进制**（长度随时间缓慢增长），所以同一毫秒内靠 2 位计数器 + 4 位随机防撞；字典序 ≈ 时间序。**不要换成 UUID**：UUID 是乱序的，按 id 排序会得到随机顺序，而且长一倍。

- 扩展名：小写，`^[a-z0-9]{1,8}$`；由 H5 的 `extOf` 或桥接的 `ext` 给出。**没有扩展名时资产 URL 会以 `application/octet-stream` 返回**，`<img>` 显示不出来（`H:web/SchemeRouter.ets:26-60`）。
- 随包资产（`.capsule` 的 `app_assets`）用**内容无关的稳定 id**：`asset_bundle_<base36(djb2(filename))>[.<ext>]`，同一份 `.capsule` 导多少次都是同一个 id（`H:services/CapsuleImporter.ets:61-69`、`A:data/Importer.kt:449-458`）。
- 大小上限 **20 MiB**（原始字节）；按 base64 长度 `floor(len*3/4)` 预检，避免先解码出一个巨大 buffer（`H:bridge/AssetApi.ets:14, 68-71`）。
- 写入方式：鸿蒙/Android 都是直接 `open(TRUNC)+write`，没有临时文件 + rename。桌面端建议改成「临时文件 + rename」以抗断电；这不会改变任何可观察契约（读到的字节相同），但能避免半文件。同步拉取时有三重复核（DB `bytes`、远端 PROPFIND 大小、实际长度），半文件会被拒（`H:services/sync/SyncEngine.ets:690-712`）。

### 3.8 appId 白名单

```text
^[a-z0-9][a-z0-9.-]{2,63}$
```

- 长度 3–64；首字符小写字母或数字；其余只允许小写字母、数字、`.`、`-`（`H:db/RdbManager.ets:69`、`A:data/DocStore.kt:16`）。
- 三个导入器生成的 id 都满足：`capsule.app-<8hex>`、`bento.app-<8hex>`、`html.app-<8hex>`（§8.5）。
- appId 只作为**绑定参数**进 SQL、作为**单层目录名**进文件系统；这条白名单是第二道防线（第一道是「只来自宿主」）。
- `apps/` 下以 `_` 开头的目录是容器内部目录（更新中转、备份），`scan()` 必须跳过（`H:services/AppRegistry.ets:335-339`）。
- `asset` 是 `lian://` 的保留 host；合法 appId 带点、不会与它撞名（`H:web/LianScheme.ets:17-18`）。

### 3.9 事务与读一致性

- **事务只有一个入口。** 鸿蒙只有 `WriteBatcher` 有权 `beginTransaction`；collection / localStorage 的写走它，assets 是单条 `executeSql`（不显式开事务）；`RdbStore` 不支持嵌套事务（`H:db/WriteBatcher.ets:16-34`）。Android 每个桥接实例一个单线程 executor（`A:web/CapsuleBridge.kt:43`）。桌面端用一个 per-app 写队列把所有写串起来，事务边界自定。
- **同一微任务内的写合并成一个事务**（鸿蒙的 batcher），批与批之间串行；`flush()` 等到真正落盘（`H:db/WriteBatcher.ets:53-95`）。
- **读之前 flush。** 见 §1.7 第 2 条。
- **同步落地的 guard**：`UPDATE ... WHERE app_id=? AND collection=? AND _id=? AND _updated_at <= ?`；更新 0 行才 `INSERT ... ON CONFLICT IGNORE`（`A:data/DocStore.kt:263-299`、`H:services/sync/LocalStore.ets:200-260`）。桌面端照抄这个「先带 guard 更新、再 ignore 插入」，不要用 `ON CONFLICT DO UPDATE`：后者不带时间戳 guard，会用旧行覆盖新行。
- 桌面端一个 `Mutex<Connection>` 足够；如果拆读连接，必须自己保证「写后读」的可见性，否则会退化成鸿蒙 `changes()` 那个坑。

### 3.10 与两版的表级差异

| 项 | 鸿蒙 | Android | 桌面 |
|---|---|---|---|
| `app_meta` | 每应用一个 Preferences（`name=appId`） | 表 | 表 |
| `sync_state` | Preferences（`name="lian-sync"`） | 表 | 表 |
| `lian_assets._updated_at/_deleted` | 老库用 `PRAGMA table_info` + `ALTER TABLE` 补 | v1 首发即有 | 建表即有 |
| `lian_permissions.reason` | 声明时写 `describePermission` | 同 | 同（桌面现有 `set_permission` 把 reason 写成 `''`，`D:src-tauri/src/db.rs:144-155`，**待修**） |
| 权限默认 | 没问过 = 给 | 默认拒绝 | 默认拒绝 |
| 表结构版本 | 无 | `DB_VERSION=1` | `user_version=1` |

---

## 4. 查询翻译

### 4.1 输入

```json
{
  "c": "timeEntries",
  "q": {
    "projectId": "p1",
    "minutes": { "$gte": 30 },
    "note": { "$contains": "评审" },
    "$or": [ { "billable": true }, { "tag": { "$in": ["internal", "ops"] } } ]
  },
  "sort": { "startedAt": -1, "title": 1 },
  "limit": 20,
  "skip": 40,
  "includeDeleted": false
}
```

- `q` / `sort` 必须是**普通对象**；数组、字符串、数字在鸿蒙/Android 都被当作「没有条件」（`optRecord`/`optObject` 返回 null，`H:bridge/Payload.ets:34-41`、`A:data/Json.kt:30`）。桌面端当前会报「查询条件必须是一个对象」（`D:src-tauri/src/docs.rs:212-216`）—— 见 §10，建议改成忽略。
- `limit` / `skip` 只认 JSON number；字符串 `"20"` 被忽略（`H:bridge/Payload.ets:43-46`）。
- `includeDeleted` 只认 JSON boolean；`1`、`"true"` 被忽略（`H:bridge/Payload.ets:48-51`）。
- `sort` 的方向只认 `-1`（数字）、`"-1"`、`"desc"`、`"DESC"`；**其它一切值都是 ASC**，包括 `1`、`"asc"`、`"Desc"`（`H:bridge/QueryTranslator.ets:196-198`、`A:data/Query.kt:212-213`）。

### 4.2 字段名与保留列

```text
FIELD_NAME_RE = ^[A-Za-z_][A-Za-z0-9_]{0,63}$
```

来源：`H:bridge/QueryTranslator.ets:10`、`A:data/Query.kt:29`。

- 只允许扁平字段名：字母/下划线开头，字母数字下划线，最长 64。
- `$.a.b`、`a.b`、`a-b`、`$x` 一律拒绝 —— 这条正则也是**注入防线**：字段名会被拼进 `json_extract(data_json,'$.<field>')` 的路径字符串，路径没法参数绑定（`H:bridge/QueryTranslator.ets:3-9`）。
- 四个保留列**不是**文档字段，是表上的真实列：`_id`、`_created_at`、`_updated_at`、`_deleted`。必须单独认出来，否则 `{_id: id}` 会被翻成 `json_extract(data_json,'$._id')`，而 `_id` 不在文档里（文档里那份是冗余副本），结果恒为 NULL（`H:bridge/QueryTranslator.ets:17-36`）。
- 保留列也走同一条 `FIELD_NAME_RE`（都以下划线开头，合法）。

### 4.3 运算符全集

**只有这些**，其它一律报 `不支持的运算符: <op>`（`H:bridge/QueryTranslator.ets:75-120`、`A:data/Query.kt:102-159`）：

| 运算符 | 右值类型 | 语义 | 生成的 SQL（鸿蒙） |
|---|---|---|---|
| `$gt` | 任意标量 | 大于 | `<col> > ?` |
| `$gte` | 任意标量 | 大于等于 | `<col> >= ?` |
| `$lt` | 任意标量 | 小于 | `<col> < ?` |
| `$lte` | 任意标量 | 小于等于 | `<col> <= ?` |
| `$ne` | 任意 | 不等于；**字段不存在也算不等于** | `(<col> IS NULL OR <col> != ?)`；右值为 `null` 时是 `<col> IS NOT NULL` |
| `$in` | 数组 | 属于集合；空数组恒不匹配 | `<col> IN (?,…)`；空数组 `0 = 1` |
| `$contains` | 字符串 | 子串包含（SQL `LIKE`，ASCII 大小写不敏感） | `<col> LIKE ? ESCAPE '\'`，参数 `%<转义后>%` |
| `$and` | 对象数组 | 全部满足 | `(… AND …)` |
| `$or` | 对象数组 | 任一满足 | `(… OR …)` |

**没有** `$exists`、`$regex`、`$nin`、`$not`、`$elemMatch`、`$startsWith`、`$like`。应用用了就报错，别默默当成不支持。

值归一化（`H:bridge/QueryTranslator.ets:61-73`）：

| JSON 值 | 绑定参数 |
|---|---|
| `null` | SQL NULL；字段条件直接写 `IS NULL`，不用 `= ?` |
| `true` / `false` | `1` / `0`（SQLite 没有布尔类型；`json_extract` 读布尔也返回 1/0） |
| number | 原样 |
| string | 原样 |
| 数组 / 对象 | `JSON.stringify(v)` 的文本（边界用法，语义见 NOTES） |

> 注意：**右值是对象就会被当成运算符集合**。`{meta: {a: 1}}` 不会去比较「meta 的 a 字段」，而是报 `不支持的运算符: a`。文档里的嵌套对象无法用等值查询。

### 4.4 `$and` / `$or` 的精确语义

- 值必须是数组，否则 `$and 需要一个数组` / `$or 需要一个数组`。
- **空数组被跳过**（`continue`），不产生任何约束 —— 所以 `$and: []` 和 `$or: []` 都等价于「真」，查询返回全部（`H:bridge/QueryTranslator.ets:150-152`、`A:data/Query.kt:67`）。
- 数组里每一项必须是对象，否则 `$and 的每一项都必须是对象`。
- 同层多个键之间是 **AND**；`$and` / `$or` 与普通字段混排时，按 JSON 键的出现顺序拼进同一个 AND 链。
- 顶层其它 `$` 开头的键（`$nor`、`$where`…）报 `不支持的顶层运算符: <key>`。

### 4.5 SQL 生成（鸿蒙，桌面端照此实现）

`buildWhere(query)` 返回 `{sql, args}`，`sql` 一定非空：`null` 或 `{}` 得到 `1 = 1`（`H:bridge/QueryTranslator.ets:176-182`）。

`find` 的完整 SQL（`H:bridge/CollectionApi.ets:84-131`）：

```sql
SELECT data_json
FROM doc_records
WHERE app_id = ? AND collection = ? AND (<where>)
  AND _deleted = 0                    -- includeDeleted 为 false 时
ORDER BY json_extract(data_json,'$.startedAt') DESC, json_extract(data_json,'$.title') ASC
LIMIT ? OFFSET ?
```

绑定参数顺序是**严格的位置顺序**：

```text
[app_id, collection] + <where 的 args> + [limit?] + [skip?]
```

分页规则（逐字）：

1. `limit > 0` → 追加 ` LIMIT ?`，绑定 `limit`；
2. 否则若 `skip > 0` → 追加 ` LIMIT -1`（SQLite 要求 OFFSET 必须伴随 LIMIT）；
3. `skip > 0` → 追加 ` OFFSET ?`，绑定 `skip`。

`limit <= 0` 且 `skip <= 0` → 不分页。负数一律当 0（`optNumber` 只保证是 number，后续判断是 `> 0`）。

`findOne`：同样的 WHERE / ORDER BY，末尾 `LIMIT 1`，**忽略** `limit`/`skip`（`H:bridge/CollectionApi.ets:134-164`）。

`count`（`H:bridge/CollectionApi.ets:218-242`）：

```sql
SELECT COUNT(*) AS n
FROM doc_records
WHERE app_id = ? AND collection = ? AND (<where>)
  AND _deleted = 0
```

返回 `n`（JSON number）。`sort`/`limit`/`skip` 对 count 无效。

`update`（`H:bridge/CollectionApi.ets:173-192`）：

```sql
UPDATE doc_records
SET data_json = json_patch(data_json, ?), _updated_at = ?
WHERE app_id = ? AND collection = ? AND (<where>)
  AND _deleted = 0
```

绑定顺序：`[patch, now, app_id, collection] + <where args>`。

`delete`（`H:bridge/CollectionApi.ets:201-215`）：

```sql
UPDATE doc_records
SET _deleted = 1, _updated_at = ?
WHERE app_id = ? AND collection = ? AND (<where>) AND _deleted = 0
```

绑定顺序：`[now, app_id, collection] + <where args>`。

### 4.6 比较与类型序

SQLite 的 `json_extract` 返回原生类型，比较遵循 SQLite 的排序规则：

```text
NULL < INTEGER/REAL < TEXT < BLOB
```

- 数字与数字按数值比（`3 > 2`，不是字典序）；
- 数字与字符串：数字恒小于字符串（这正是 `diagnostics` 要验的「类型保真」，`H:bridge/CapsuleBridge.ets:375-381`）；
- 缺失字段 → `json_extract` 返回 NULL → 参与比较恒不匹配（`$gt`/`$lt` 系列），`$ne` 例外（它把 NULL 算作「不等于」，所以字段缺失也匹配）；
- `$in` 里含 `null`：`col IN (NULL)` 对任何值都是 NULL，不会命中；鸿蒙没有剔除，Android 显式跳过 `JsonNull`（`A:data/Query.kt:133-141`），两端结果一致。

**排序**：`ORDER BY` 的字段用同一个 `colExpr`；缺失字段是 NULL，ASC 排最前、DESC 排最后；同值行的相对顺序**未定义**（SQLite 不保证稳定）。桌面端若要可复现，建议在 `ORDER BY` 末尾补 `rowid ASC` —— 但这会让「同值行顺序」与鸿蒙可能不同，属于可接受偏差；Android 的内存排序是稳定排序（保持 `ORDER BY rowid` 的载入顺序，`A:data/DocStore.kt:211-221`），所以补 rowid 反而更接近 Android。

### 4.7 更新合并（RFC 7396）

`patch` 是**序列化后的 JSON 文本**，不是对象。语义：

- 对象递归合并；
- `null` 删除该键；
- 非对象值整体替换；
- 数组整体替换（不合并）。

鸿蒙用 SQLite 的 `json_patch(data_json, ?)`（`H:bridge/CollectionApi.ets:166-171` 的注释、`:180-181`）。Android 自己实现 `mergePatch`（`A:data/Json.kt:100-114`）。两者都遵循 RFC 7396，但**输出字节可能不同**：

- SQLite `json_patch` 输出是紧凑 JSON，键序通常是「原序 + 新键追加」；
- Android 的 `JsonObject.toString()` 也是紧凑、保序；
- 差异主要在浮点写法、转义、非 ASCII 上。

桌面端**必须用 SQL 的 `json_patch`**（rusqlite 的 `bundled` 特性自带 JSON1，`D:src-tauri/Cargo.toml` 已启用），不要用 `serde_json` 合并后再序列化：后者在浮点/转义/键序上无法保证与手机端一致，而 `data_json` 会原样进同步快照的 `doc` 字段（§7.7）——差一个字节就是一次无意义的冲突。

**已知边界**：

1. `patch` 不是合法 JSON → `json_patch` 抛错 → `collection.update` 失败。
2. `patch` 是 `null` 文本 → SQLite 返回 `NULL`，`data_json = NULL` 违反 NOT NULL → 更新失败；Android 会包成 `{"_id":…,"value":null}`。桌面端建议与 Android 一致地包一层 `value`，否则应用会看到一次失败。
3. `doc` 是 `{ }`（带空格）时，插入的拼接会产生 `{"_id":"x", }`（非法 JSON）。两端都有这个洞；桌面端应把「只有空白成员的对象」按空对象处理成 `{"_id":"x"}`，并在日志里记一条。这是**有意偏离**，因为复刻一个会让应用无法 `JSON.parse` 的字节没有价值（列入 §10）。
4. `insert` 的 `doc` 合法性：鸿蒙不校验、Android 校验。桌面端建议**只校验、不重排**：`serde_json::from_str` 验证合法后，仍用原文拼接 `_id`。这样合法文档的字节与鸿蒙一致，非法文档在入口就失败，不会把坏 JSON 写进库、再被同步到所有设备。

### 4.8 两版查询实现的差异

| 项 | 鸿蒙（SQL） | Android（内存） | 桌面跟谁 |
|---|---|---|---|
| 引擎 | `json_extract` + SQLite 比较 | 解析每条文档，Kotlin 里求值（API 26 的 SQLite 不一定有 JSON1） | 鸿蒙：bundled SQLite 有 JSON1，SQL 更接近同步/排序的既定语义 |
| `$contains` 大小写 | SQLite `LIKE` 只对 ASCII 大小写不敏感 | `String.contains(ignoreCase=true)`，Unicode 简单折叠 | 鸿蒙（跨端一致优先） |
| 数组/对象右值 | 归一化成 `JSON.stringify` 文本比较 | 归一化成 `value.toString()` 文本 | 鸿蒙（`serde_json::to_string` 紧凑输出） |
| `$in` 含 null | 不剔除，`IN (NULL)` 不命中 | 显式跳过 `JsonNull` | 结果一致，随便 |
| `$and/$or` 空数组 | 跳过 | 跳过 | 一致 |
| 字段缺失参与 `$gt` | NULL 比较 → 不匹配 | `actual == null` → 不匹配 | 一致 |
| 排序 | SQL `ORDER BY`，同值顺序未定义 | 稳定排序，保持 rowid 顺序 | 鸿蒙 + 末尾补 `rowid` |
| `find` 无 sort | 无 `ORDER BY`，扫描顺序 | `ORDER BY rowid` | 补 `ORDER BY rowid` |
| `q` 非对象 | 忽略（当 null） | 忽略 | 忽略（当前 Rust 报错，需改） |
| 影响行数 | `changes()` 恒 0（已知缺陷） | 真实值 | Android |

---

## 5. 目录布局与 `manifest.json`

### 5.1 一个应用的代码、数据、资产分别在哪

| 东西 | 鸿蒙 | Android | 桌面（已定） |
|---|---|---|---|
| 应用代码 | `filesDir/apps/<appId>/` | `filesDir/apps/<appId>/` | `<root>/apps/<appId>/` |
| 应用入口 | `apps/<appId>/<entry>`（默认 `index.html`） | 同 | 同 |
| 应用清单 | `apps/<appId>/manifest.json` | 同 | 同 |
| 结构化数据 | RDB `doc_records` | SQLite `doc_records` | `<root>/databases/lian.db` 的 `doc_records` |
| meta | 每应用 Preferences | `app_meta` 表 | `app_meta` 表 |
| localStorage 镜像 | RDB `doc_records` 的 `capsule_localstorage` | 同 | 同 |
| 资产元数据 | RDB `lian_assets` | 同 | 同 |
| 资产字节 | `filesDir/assets/<appId>/<assetId>` | `filesDir/assets/<appId>/` | `<root>/assets/<appId>/` |
| 数据库文件 | `databaseDir/rdb/lian.db` | `databases/lian.db` | `<root>/databases/lian.db` |
| 待导入文件 | `filesDir/import/` | `filesDir/import/`（成功移到 `import/done/`） | `<root>/import/` |
| 导出暂存 | `cacheDir/export/` | 同（`DocumentSaver`） | `<root>/cache/export/`（建议） |
| 下载暂存 | `cacheDir/download/<appId>/` | 同 | `<root>/cache/download/<appId>/`（建议） |
| 导入临时库 | `databaseDir/rdb/import-scratch/`、`export-scratch/` | `cacheDir/import/` | `<root>/cache/import/`（建议） |
| chunk 缓存 | **未实现**（只在设计文档里） | **未实现** | v1 不实现，见 §5.6 |

来源：`H:services/AppRegistry.ets:171-177`、`H:bridge/AssetApi.ets:42-44`、`H:services/CapsuleImporter.ets:72, 84-85, 255-261`、`H:services/CapsuleExporter.ets:14, 150-153`、`H:services/FileExporter.ets:90`、`H:services/DownloadHandler.ets:87`、`A:data/Importer.kt:29, 38-41`、`D:src-tauri/src/paths.rs:5-72`。

### 5.2 「数据目录」到底是什么

`ARCHITECTURE.md` §2.5 画过一个 `filesDir/data/<appId>/`（`DOC:ARCHITECTURE.md:117-127`），但**两套实现都没有用它**：结构化数据全在数据库里，资产全在 `assets/` 里。桌面端**不要**创建 `data/<appId>/` 并把任何「唯一一份」数据放进去 —— 同步、备份、`.capsule` 导出三条路都只认数据库 + `assets/`（+ `apps/` 里的代码）。如果将来要放文件级缓存，它必须是**可重建**的，且不能改变 `canonical()` 的内容。

### 5.3 `manifest.json` 全字段与缺省值

类型定义：`H:services/AppRegistry.ets:35-70`、`A:data/AppRegistry.kt:29-40`、`D:src-tauri/src/apps.rs:23-44`。

| 字段 | 类型 | 缺省（读不到时） | 谁写 | 含义 |
|---|---|---|---|---|
| `appId` | string | 目录名 | 导入器 | 目录名才是权威；文件里的值**不被读取**（两个 reader 都用目录名/入参填 `appId`） |
| `name` | string | `appId` | 导入器 | 首页显示名；`fileSave` 的占位名替换也用它 |
| `version` | string | `"0.0.0"` | 导入器 | **作者声明的版本**；三个导入器写常量 `1.0.0`，不要用它判断代码变没变 |
| `entry` | string | `"index.html"` | 导入器 | 入口文件相对路径；URL 里拼成 `/{entry}` |
| `description` | string | `""` | 导入器 | 首页卡片副标题 |
| `format` | string | `"builtin"` | 导入器 | `builtin` / `capsule` / `bento` / `html`；认不出按 `builtin` |
| `importedAt` | string | `""` | 导入器 | ISO；**空串 = 内置应用**，不参与代码同步（`H:services/sync/SyncEngine.ets:786-791`） |
| `contentHash` | string | `""` | 导入器 | `index.html` 的内容指纹（§8.5）；同步判代码变更用它，不用 `version` |
| `updateUrl` | string | `""` | `.capsule` 导入器 | STD-002 自升级源；空串 = 不显示「检查更新」 |
| `origin` | string | `""` | 鸿蒙导入器 | `user` / `sample` / 空串（老目录）；Android 无此字段 |

**缺省值源码**：`fallbackManifest()` 在 `H:services/AppRegistry.ets:138-152`，逐字：

```json
{
  "appId": "<目录名>",
  "name": "<目录名>",
  "version": "0.0.0",
  "entry": "index.html",
  "description": "",
  "format": "builtin",
  "importedAt": "",
  "contentHash": "",
  "updateUrl": "",
  "origin": ""
}
```

**一个完整的真实形状**：

```json
{
  "appId": "capsule.app-1a2b3c4d",
  "name": "电梯小司机",
  "version": "1.4.0",
  "entry": "index.html",
  "description": "带 12 项存档、3 条记录",
  "format": "capsule",
  "importedAt": "2026-10-15T01:23:45.678Z",
  "contentHash": "3f2a1b4c9d8e7f6012ab",
  "updateUrl": "https://example.org/capsules/apps/elevator",
  "origin": "user"
}
```

读写规则：

1. `format` 解析：严格等于 `capsule` / `bento` / `html` 才认，其它（含缺失、大小写不符）→ `builtin`（`H:services/AppRegistry.ets:99-111`、`A:data/AppRegistry.kt:17-22`）。
2. 目录在、`manifest.json` 不在 → 返回 `null` 并记一条警告（「半个应用」）；目录都不在 → 静默返回 `null`，这是「本机没装」的正常状态（`H:services/AppRegistry.ets:350-384`）。
3. JSON 解析失败 → 记错误、返回 `null`，应用不出现在列表里（`H:services/AppRegistry.ets:405-409`）。
4. 鸿蒙读之前**不校验 appId**；Android 先跑 `^[a-z0-9][a-z0-9.-]{2,63}$`，不匹配直接 `null`（`A:data/AppRegistry.kt:74-75`）。桌面端跟 Android（目录名是不可信输入）。
5. `appId` 字段写而不读：两个 reader 都用**目录名**填 `AppManifest.appId`（`H:services/AppRegistry.ets:390-391`、`A:data/AppRegistry.kt:81-82`）。
6. 写入格式：鸿蒙导入器用 `JSON.stringify(obj, null, 2)`（2 空格、无尾随换行、字段顺序如上表）；Android 用紧凑 `JsonObject.toString()`。桌面端用 2 空格 pretty（`D:src-tauri/src/apps.rs:77-82`），但**必须补上 `origin`**（当前 `Manifest` 结构体没有这个字段，见 §10）。
7. `contentHash` 由 `CodeIdentity.contentHash(html)` 生成，算法见 §8.5；改算法会让所有应用被判定为「代码变了」，不要动。
8. `updateUrl` 继承：重新导入时新包没带 `update_url`，沿用上一份 manifest 的值，避免作者某次漏参数导致永远检查不了更新（`H:services/CapsuleImporter.ets:323-327, 349-351`、`A:data/Importer.kt:202-219`）。

### 5.4 徽章与说明

| format | 徽章文字 | 补充说明 | 来源 |
|---|---|---|---|
| `capsule` | `CAPSULE` | 空 | `H:services/AppRegistry.ets:73-84, 92-97` |
| `bento` | `BENTO` | 空 | 同上 |
| `html` | `HTML` | `数据不在文件里` | 同上 |
| `builtin` | `应用` | 空 | 同上 |

三种格式的**渲染路径完全相同**，差别只在「数据在哪」（`H:services/AppRegistry.ets:22-33, 86-97`）。桌面首页必须保留这三个徽章与那句说明，不能合并成「HTML」。

### 5.5 升级应用时哪些目录不动

| 动作 | `apps/<appId>/` | `databases/lian.db` | `assets/<appId>/` | 说明 |
|---|---|---|---|---|
| 重新导入 `.capsule` / `.bento.html` / `.html` | **覆盖** `index.html`、重写 `manifest.json` | `doc_records` 只 `INSERT OR IGNORE`；`doc_storage→localStorage` **只在首次导入时灌** | 字节**每次重写**；行只 `INSERT OR IGNORE` | `H:services/CapsuleImporter.ets:388-406, 613-636` |
| 移除应用 | 整棵目录删除 | **不动** | **不动** | `H:services/AppRegistry.ets:285-325`、`A:data/AppRegistry.kt:143-149` |
| 铺内置应用 | 目标不存在或随包版本更新时整棵重铺 | 不动 | 不动 | `H:services/AppRegistry.ets:192-223` |
| 应用内更新界面（`meta.injectUi`） | 只重写 `index.html`，**不碰 manifest** | 不动 | 不动 | `H:bridge/MetaApi.ets:195-197` |
| Bento 运行时替换 | 只改 `index.html` 里的 `bento-rt` / `bento-rt-css` 块 | 不动 | 不动 | `H:services/BentoUpdater.ets:171-246` |
| 同步代码到达 | 覆盖 `index.html` + `manifest.json` | 不动 | 不动 | `H:services/sync/SyncEngine.ets:876-884` |

「代码与数据分离」的落点就是这张表：更新代码只动 `apps/`，数据（DB 行 + `assets/` 字节）永不随代码更新删除（`H:services/AppRegistry.ets:154-160`、`A:data/AppRegistry.kt:49-52`）。

> 另有一个**显式**的「清除数据」动作（Android 有，鸿蒙没有）：删 `doc_records` / `lian_assets` / `app_meta` / `lian_permissions` 的行、`assets/<appId>/` 整棵字节目录，并清掉该应用的同步账本，但**不动 `apps/<appId>/`**（`A:AppViewModel.kt:164-175`、`A:data/DocStore.kt:437-448`）。桌面端如果提供这个按钮，必须单独入口、二次确认，绝不能混进「移除应用」。

**重复导入的两个差异点**：

- 鸿蒙的 `.capsule`/`.bento`/`.html` 导入不移动也不删除已导入文件；`importPending()` 每次启动都会再导一遍（manifest 的 `importedAt` 被刷新、`contentHash` 重算、`origin` 重写）。Android 把成功的文件移到 `import/done/`，避免重复（`A:data/Importer.kt:38-65`）。
- 桌面端跟 Android：成功导入后移到 `import/done/`。否则「每次启动重导」会把 `importedAt` 一直往后推，同步的代码判定和首页排序都会抖。

### 5.6 chunk 缓存（v1 不实现）

设计文档里有一个 `<root>/.chunk-cache/<sha256>` 的增量更新缓存（`DOC:ARCHITECTURE.md:117-127`、`ds.md:270-282`），但**两套实现都没有它**：`H:`/`A:` 里没有任何 chunk 相关代码。桌面端 v1 **不要**实现，也不要创建这个目录；如果将来加，它必须满足：

- 目录可随时整个删掉，不影响任何应用运行；
- 内容按 SHA-256 寻址，LRU 清理；
- 不参与同步快照、不进 `.capsule`、不进备份。

> ⚠️ 待确认：`D:src-tauri/src/paths.rs:66-68` 已经创建了 `<root>/.history/`，但手机端的历史快照只存在于**远端** `.history/`，本机没有。桌面端本地这份目前没有任何契约；建议先留空目录或干脆不建，别把它当成本地版本历史。

### 5.7 桌面端数据根目录

Tauri 的 `app_data_dir()` 会按 identifier 给出：

| 系统 | 典型路径 |
|---|---|
| Linux | `$XDG_DATA_HOME/com.songwupei.lian`（默认 `~/.local/share/com.songwupei.lian`） |
| macOS | `~/Library/Application Support/com.songwupei.lian` |
| Windows | `%APPDATA%\com.songwupei.lian` |

identifier 已在 `D:src-tauri/tauri.conf.json` 定为 `com.songwupei.lian`。`Paths::new` 负责一次性创建 `apps/`、`assets/`、`databases/`、`import/`（`D:src-tauri/src/paths.rs:24-36`）。

---

## 6. `lian://` 虚拟源与 CSP

### 6.1 URL 形状

| 用途 | 鸿蒙 | Android（等价映射） | 桌面端建议 |
|---|---|---|---|
| 应用入口 | `lian://<appId>/<entry>` | `https://lian.local/app/<appId>/<entry>` | `lian://<appId>/<entry>`（Windows 可能被迫 `http://<appId>.lian.localhost/<entry>`） |
| 应用内相对资源 | `lian://<appId>/assets/a.png` | `https://lian.local/app/<appId>/assets/a.png` | 同入口 host |
| 平台资源 | `lian://<appId>/v1/design-system.css` | `https://lian.local/v1/design-system.css` | `lian://<appId>/v1/…` |
| 资产 | `lian://asset/<assetId>` | `https://lian.local/asset/<assetId>` | `lian://asset/<assetId>`（或对应 host） |

来源：`H:web/LianScheme.ets:65-73`、`H:web/SchemeRouter.ets:139-184`、`A:data/LianWeb.kt:10-18`、`A:web/LianWebViewClient.kt:58-109`。

> **相对路径的解析**依赖 scheme 被注册成「标准 scheme」：鸿蒙 `isStandard: true`，这样 `/v1/x.css`、`assets/y.png` 才能正确解析成 `lian://<appId>/v1/x.css`（`H:web/LianScheme.ets:25-52`）。桌面端的自定义协议必须同样表现为 standard scheme，否则应用里的根绝对路径（`/v1/design-system.css`）会 404。

### 6.2 host 规则

鸿蒙的 `routeLianUrl(url, filesDir, currentAppId)`（`H:web/SchemeRouter.ets:139-184`）：

1. `host === "asset"` → 资产分支；`path` 去掉前导 `/` 就是 assetId；**assetId 不能含 `/`**；实际路径是 `assets/<currentAppId>/<assetId>`。必须拼 `currentAppId` —— 少了这一段会 404，而且两边看起来都合理，很难查。
2. 其它 host 必须**逐字等于** `currentAppId`；否则 404，理由 `跨应用访问被拒: <host> != <currentAppId>`。**URL 里的 host 永远不是可信 appId 来源。**
3. `path` 以 `/v1/` 开头 → 平台资源分支，映射到随包 `rawfile/v1/<rest>`。
4. 其余 → 应用目录内的文件，`apps/<currentAppId>/<path>`。
5. 解析失败 / 空 host / 空 path / query 处理完没路径 → 404。

Android 用路径段承担 host 的角色：`/app/<appId>/<rel>`，第一段必须等于当前 appId（`A:web/LianWebViewClient.kt:82-106`）。

**query / fragment**：鸿蒙先剥掉 `?` 和 `#` 再解析路径，容器不解析它们（`H:web/SchemeRouter.ets:101-116`）。桌面端同样剥掉，但**保留原始 URL 用于日志**。

### 6.3 `/v1/` 前缀

- 只在「host 等于当前 appId」时生效；`lian://asset/v1/x` 不走平台分支。
- `path.substring("/v1/".length)` 再经 `safeJoin('v1', rest)`；空、`..`、反斜杠、NUL → 404。
- 目标文件在 `resources/rawfile/v1/`（鸿蒙）/ APK `assets/v1/`（Android）/ 桌面 `resources/v1/`（由 `D:tools/sync-resources.mjs` 从鸿蒙工程同步）。
- `isEntryDocument(url, entry)` 只用于判断「这次响应要不要注入垫片 + CSP」：`path` 必须**精确等于** `/<entry>`（`H:web/SchemeRouter.ets:186-190`）。`/index.html?x=1` 剥掉 query 后相等，算入口。

### 6.4 MIME 表

按**路径最后一个点之后**的小写后缀查表，查不到 `application/octet-stream`（`H:web/SchemeRouter.ets:26-60`、`A:web/LianWebViewClient.kt:168-200`）：

| 后缀 | MIME | 后缀 | MIME |
|---|---|---|---|
| `html` | `text/html` | `png` | `image/png` |
| `htm` | `text/html` | `jpg` | `image/jpeg` |
| `js` | `application/javascript` | `jpeg` | `image/jpeg` |
| `mjs` | `application/javascript` | `gif` | `image/gif` |
| `css` | `text/css` | `webp` | `image/webp` |
| `json` | `application/json` | `svg` | `image/svg+xml` |
| `txt` | `text/plain` | `ico` | `image/x-icon` |
| `md` | `text/plain` | `woff` | `font/woff` |
| `mp3` | `audio/mpeg` | `woff2` | `font/woff2` |
| `mp4` | `video/mp4` | `ttf` | `font/ttf` |
| `pdf` | `application/pdf` | `otf` | `font/otf` |
| `wasm` | `application/wasm` | `wav`（仅 Android） | `audio/wav` |

两者差 `wav` 一条（`A:web/LianWebViewClient.kt:190` 有，鸿蒙 `H:web/SchemeRouter.ets:26-50` 没有）。桌面端用**并集**（加 `wav`）：多一条不会改变任何现有应用的行为，少一条会让 wav 资源变成 `octet-stream`。

**文本判定**（决定响应是否带 `charset=UTF-8`，Android）：`text/*`、`application/javascript`、`application/json`、`image/svg+xml`（`A:web/LianWebViewClient.kt:202-206`）。其余二进制给 `null` 编码。

### 6.5 路径越界拦截（`safeJoin` 的精确算法）

```text
safeJoin(base, rel):
  if rel == ""                          -> reject
  if rel 含 "\" 或 "\0"                 -> reject
  parts = rel.split("/")
  kept = []
  for p in parts:
      if p == "" or p == "."            -> skip
      if p == ".."                      -> reject      # 不做规范化后放行
      kept.push(p)
  if kept 为空                          -> reject
  return base + "/" + kept.join("/")
```

来源：`H:web/SchemeRouter.ets:70-93`；桌面端已有同构实现并多挡了 Windows 盘符段 `C:`（`D:src-tauri/src/paths.rs:81-105`）。

要点：

- **任何 `..` 直接判死**，不尝试 `canonicalize` 后判断是否仍在 base 内。原因是规范化在不同平台/文件系统上的边界行为不一致，直接拒绝更好审计（`H:web/SchemeRouter.ets:62-69`）。
- 反斜杠和 NUL 一律拒绝；空段与 `.` 被丢弃（`a//b`、`a/./b` 合法）。
- 桌面端必须额外挡 Windows 盘符（`C:`、`\\?\`）和 ADS（`file:stream`）；`Path::join` 遇到绝对路径会替换 base，所以**不能**在 `..` 检查之外还允许绝对段。现有 Rust `safe_join` 已处理 `:`（Windows 分支）。
- 应用目录还要再确认「解析后的 canonical path 以 app 目录 + 分隔符开头」；Android 做了这一层（`A:web/LianWebViewClient.kt:90-95`），鸿蒙靠 `safeJoin`。桌面端建议两层都做（防符号链接逃逸）。

### 6.6 响应头与状态码

| 场景 | 状态 | 头 | 来源 |
|---|---|---|---|
| 入口 HTML | 200 | `Content-Type: text/html`、`Cache-Control: no-store`、`X-Content-Type-Options: nosniff`、`Content-Security-Policy: <§6.7>` | `A:web/LianWebViewClient.kt:97-103, 116-125` |
| 其它应用文件 | 200 | 同 MIME、`no-store`、`nosniff`，**无 CSP** | 同上 |
| 平台资源 | 200 | 同上 | 同上 |
| 资产 | 200 | 同上 | 同上 |
| 路径非法 / 跨应用 | 403（鸿蒙内部是 404，见下） | `text/plain` | `A:web/LianWebViewClient.kt:63, 87-95, 111-114` |
| 文件不存在 | 404 | `text/plain` | 同上 |
| 读取异常 | 500 | `text/plain` | `A:web/LianWebViewClient.kt:44-49` |
| 无网络权限时请求 http(s) | 403 | `text/plain`，body `这个应用没有联网权限` | `A:web/LianWebViewClient.kt:51-54` |

> 鸿蒙把所有拒绝都折成 `RouteKind.REJECTED` → 宿主回 404（`H:web/SchemeRouter.ets:10-12` 的注释）。Android 区分 403/404/500。桌面端跟 Android 的状态码；应用几乎不会读状态码，但 403 能让日志一眼看出是权限还是路径问题。

**外部链接**：Android 的 `shouldOverrideUrlLoading` 在无 `network` 权限时拦下 `http(s)` 导航并提示；`mailto:`/`tel:` 交给系统；其它 scheme 一律拦（`A:web/LianWebViewClient.kt:135-156`）。桌面端必须做同样的事：应用页面不能把宿主窗口导航去外部网址，外链走系统浏览器（Tauri opener），且受 `network` 权限约束。

### 6.7 CSP 的完整生成逻辑

#### 鸿蒙（`H:web/Csp.ets:41-73`）

固定顺序、`'; '` 连接：

```text
default-src 'self' lian:;
img-src 'self' lian: data: blob:;
media-src 'self' lian: data: blob:;
font-src 'self' lian: data:;
style-src 'self' 'unsafe-inline';
script-src 'self' 'unsafe-inline' 'unsafe-eval';
connect-src 'self' lian: https: http: wss: ws:;      // 有 network
connect-src 'none';                                   // 无 network
object-src 'none';
base-uri 'none';
frame-ancestors 'none';
form-action 'self' lian:
```

#### Android（`A:web/Csp.kt:12-33`）

```text
default-src 'self' https://lian.local;
img-src 'self' data: blob:;                           // 无 network
img-src 'self' data: blob: https: http:;              // 有 network
media-src 'self' data: blob:;                         // 同上，有 network 时加 https: http:
font-src 'self' data:;
style-src 'self' 'unsafe-inline';
script-src 'self' 'unsafe-inline' 'unsafe-eval';
connect-src 'self';                                   // 无 network
connect-src 'self' https: http: wss: ws:;             // 有 network
worker-src 'self' blob:;
object-src 'none';
base-uri 'none';
frame-ancestors 'none';
form-action 'self' https://lian.local
```

#### 权限名 → CSP 的映射

| 权限 | 对 CSP 的影响 | 容器能提供吗 |
|---|---|---|
| `network` | 有 → `connect-src` 放开 `https: http: wss: ws:`；无 → `connect-src 'none'`（Android 还额外把 `img-src`/`media-src` 的 `https: http:` 去掉） | `ONLINE` 构建常量（`H:services/Permissions.ets:33-48`）；桌面端恒 `true`（宿主本身就能联网） |
| `ai` | **不影响 CSP** | `false`（`H:services/Permissions.ets:46-48`、`A:data/PermissionStore.kt:105-108`） |
| 未知权限 | 不影响 CSP | `false`（不认识的就不放行） |

只有 `network` 是「执行依据」；其余权限目前只是 UI 声明（`H:web/Csp.ets:13-34`）。`ai` 永远 `unavailable`，因为 HarmonyOS 不向三方应用提供文本生成（`S:640-655`）。

#### 桌面端的策略模板

先定 **origin**：

- 自定义 scheme：`lian://<appId>` → `'self'` 就是 `lian://<appId>`，按鸿蒙模板，把 `lian:` 换成 `lian:`（同一个东西）；
- `http://<appId>.lian.localhost` → 按 Android 模板，把 `https://lian.local` 换成 `http://<appId>.lian.localhost`。

建议的桌面端**唯一模板**（`{ORIGIN}` 由当前 app 的 origin 填充）：

```text
default-src 'self' {ORIGIN};
img-src 'self' {ORIGIN} data: blob:{IMG_NET};
media-src 'self' {ORIGIN} data: blob:{MEDIA_NET};
font-src 'self' {ORIGIN} data:;
style-src 'self' 'unsafe-inline';
script-src 'self' 'unsafe-inline' 'unsafe-eval';
connect-src {CONNECT};
worker-src 'self' blob:;
object-src 'none';
base-uri 'none';
frame-ancestors 'none';
form-action 'self' {ORIGIN}
```

其中：

- 有 `network`：`{CONNECT} = 'self' {ORIGIN} https: http: wss: ws:`，`{IMG_NET} = {MEDIA_NET} = " https: http:"`；
- 无 `network`：`{CONNECT} = 'none'`，`{IMG_NET} = {MEDIA_NET} = ""`。

**这几条无条件保留**：`object-src 'none'`、`base-uri 'none'`、`frame-ancestors 'none'`。`base-uri` 尤其重要：应用若能插 `<base href="lian://别的应用/">`，页面上所有相对路径都会跑到别的应用去（`H:web/Csp.ets:21-33`）。

> **CSP 必须只加在入口文档上**，不要给同一 origin 下的 JS/CSS/图片也加 —— 那些响应加 CSP 没有意义，还可能影响 `worker-src` 等指令的继承。Android 就是这么做的（`A:web/LianWebViewClient.kt:98-103`）。

### 6.8 入口注入的精确算法（`ShimInjector`）

`injectShim(html, lsJson)`（`H:web/ShimInjector.ets:181-211`、`A:web/ShimInjector.kt:24-42`）：

1. `viewport = hasViewport(html) ? '' : '<meta name="viewport" content="width=device-width, initial-scale=1">\n'`。
   - `hasViewport` 先**删除 HTML 注释**再匹配 `<meta[^>]*\bname\s*=\s*["']?viewport["']?[^>]*>`（`i`）。注释掉的 viewport 不算；只声明 `initial-scale` 也算有（`H:web/ShimInjector.ets:98-120`）。
2. `declared = readApiVersion(html)`：找字面量 `name="capsule-api-version"`（**只认双引号**），取同标签内 `content\s*=\s*["']?(\d+)`；找不到/解析失败 → `1`。
3. 若 `declared > 1`：只插入 `viewport + tip` 到 `<head>` 后，**不插种子、不插垫片**，直接返回。`tip` 是 `DOMContentLoaded` 后把 `body.innerHTML` 换成一段提示的脚本（`H:web/ShimInjector.ets:188-196`）。
4. 否则拼：

   ```html
   <meta name="viewport" …>            <!-- 仅缺失时 -->
   <script>window.__capsuleLSSeed={…};</script>
   <script>window.__capsuleAssetBase="…";</script>   <!-- Android 有；鸿蒙无 -->
   <script src="/v1/capsule-shim.js"></script>
   ```

   插到 `<head …>` 开标签之后；没有 `<head` 就插到文档最前面。顺序不能反：种子必须先于垫片，垫片必须先于应用脚本（`H:web/ShimInjector.ets:158-171, 197-203`）。
5. `escapeForInlineScript(json)`：把 `</script`（大小写不敏感）替换成 `<\/script`，防止应用数据里的 `</script>` 提前结束标签（`H:web/ShimInjector.ets:48-55`）。
6. 主题色：`readThemeColor(out)` 找 `<meta … name="capsule-theme-color" …>`，从同标签取 `content="#[0-9a-fA-F]{3,8}"`；有值就插到 `</head>` 之前（必须在 design-system.css 之后，否则默认绿色会盖回去）：`<style>:root{--primary-seed:<color>;}</style>`（`H:web/ShimInjector.ets:57-96, 205-209`）。
7. `readThemeColor` 只接受 `#rgb` / `#rrggbb` / `#rrggbbaa` 形状；这是把应用文件里的字符串拼进 `<style>`，宽松匹配等于给应用一个 CSS 注入点（`H:web/ShimInjector.ets:76-92`）。

**桌面端注意**：`window.__capsuleBridge` 的定义不能依赖 `runJavaScript` 事后注入 —— 应用的内联脚本会在页面解析时立刻执行（`H:pages/AppRunner.ets:24-32`）。必须走「页面脚本执行前就存在」的机制（WebView initialization script / 自定义协议响应里内联定义）。同时 `__capsuleLSSeed` 必须是**同步可得**的字面量：页面第一行就可能 `localStorage.getItem()`，异步读会晚一整轮，应用会拿默认值把真实数据覆盖掉（`H:web/ShimInjector.ets:33-43`）。

### 6.9 桌面端实现 `lian://` 的注意点

1. **origin 必须按 app 隔离。** 鸿蒙的 host 就是 appId，所以 `lian://appA` 与 `lian://appB` 是不同 origin；Android 所有应用共用 `https://lian.local`，只靠垫片覆盖 `localStorage`，`indexedDB` / `caches` / cookie 仍是共享的（这是一个已知弱点）。桌面端应跟鸿蒙：每个 app 一个 host。
2. Tauri 2 的自定义协议在 Windows 上会被映射成 `http://<scheme>.localhost`；如果框架不允许 host 随 app 变化，退而求其次：
   - 用 `http://<appId>.lian.localhost`（需要 DNS 通配 / 本地解析）；
   - 或者每个 app 用独立 WebView data directory / partition，并明确接受「共享 origin」的代价。⚠️ 待确认：Tauri 2 的 `register_uri_scheme_protocol` 在三个平台上是否保留 URL 的 host，需要在 Linux/macOS/Windows 各验一次。
3. **不要把 Tauri 的 IPC 暴露给应用页面。** 应用页面只应有 `capsuleBridge`；`window.__TAURI_INTERNALS__` 若存在，必须通过 CSP/初始化脚本隔离或删除。否则应用可以直接调宿主命令，绕过 appId 绑定。
4. **CSP 头必须真的发出去**：自定义协议处理器返回的 `http::Response` 要带 `Content-Security-Policy`；如果某平台的 WebView 忽略自定义协议的响应头，就退回在入口 HTML 里插 `<meta http-equiv="Content-Security-Policy" content="…">`（语义等价，但 `frame-ancestors` 在 meta 里无效 —— 这条本来也靠 WebView 不嵌页面来保证）。
5. **`__capsuleAssetBase` 必须指向真实可访问的资产 URL**。如果桌面端不用 `lian://asset/`，就必须在注入种子脚本的同一处注入 `window.__capsuleAssetBase`；否则 `assets.getUrl()` 返回 `lian://asset/…`，`<img>` 直接裂图（`S:492-496`）。
6. **不要用 `file://`。** 三个理由：根绝对路径 `/v1/…` 会解析到文件系统根、`file://` + 文件访问权限会让应用用 `../../assets/其他appId/` 读到别人的文件、`assets.getUrl()` 的 `file://` URL 在 `<img>` 里是否可加载不确定（`H:web/LianScheme.ets:6-13`）。
7. **URL 规范化**：WebView 可能在发给宿主前就把 `..` 解析掉（`lian://app/../secret` → `lian://app/secret`）。所以不能只靠「看到 `..` 就拒」；真正的边界是「base 固定为当前 app 目录 + 解析后仍在 base 内」。

---

## 7. 同步格式（跨端数据一致性的命门）

### 7.1 远端目录布局

网盘上的一个同步根（默认目录名 `奁`，`H:services/sync/SyncConfig.ets:22`）长这样：

```text
<root>/
├── lian-sync.json                      # 归属标记
├── data/
│   ├── capsule.app-1a2b3c4d.json       # 一个应用一个快照
│   └── html.app-9f8e7d6c.json
├── apps/
│   └── capsule.app-1a2b3c4d/
│       ├── manifest.json               # 原样上传，不改造
│       └── index.html                  # 原样上传
├── assets/
│   └── capsule.app-1a2b3c4d/
│       └── asset_lx3k9a2_b2c1.png      # 文件名就是 assetId
└── .history/
    └── capsule.app-1a2b3c4d/
        ├── 2026-10-08T02-56-50-536Z.json      # 数据版本（单个文件）
        └── 2026-10-08T02-56-50-536Z/          # 代码版本（目录）
            ├── index.html
            └── manifest.json
```

来源：`H:services/sync/SyncEngine.ets:16-21, 435-436, 630-632, 908-932, 1140-1160`；Android 同构（`A:sync/SyncEngine.kt:76-81, 246-247, 554-581`）。

规则：

1. **`data/<appId>.json`**：一个应用一份，文件名是 appId + `.json`；内容就是 §7.7 的 `canonical()` 输出，**没有尾随换行**。
2. **`apps/<appId>/`**：只同步**导入的**应用（`importedAt` 非空）；内置应用不传（`H:services/sync/SyncEngine.ets:786-791`）。文件原样上传，不做规范化（manifest 的字节取决于写入者，见 §5.3）。
3. **`assets/<appId>/<assetId>`**：资产字节；远端**只增不删**。墓碑只让各设备删本机字节，不删远端文件（`H:services/sync/SyncEngine.ets:606-628`）。
4. **`.history/<appId>/`**：数据版本是 `<stamp>.json`，代码版本是 `<stamp>/` 目录；两种条目共用同一层，靠「名字以时间戳开头」统一排序。最多保留 **3** 版（`HISTORY_KEEP = 3`，`H:services/sync/SyncEngine.ets:26-33`）。
5. **`stamp` 的算法**：`new Date().toISOString().replace(/[:.]/g, '-')` → `2026-10-08T02-56-50-536Z`（`H:services/sync/SyncEngine.ets:930-932, 1157-1158`；Android 的 `stamp()` 用两次 `replace`，等价，`A:sync/SyncEngine.kt:554`）。
6. **不要写「本次同步时刻」进快照**，也不要写设备名/游标。快照只是内容的纯函数；写了会导致每次同步文本都不同，永远要 PUT，烧配额还留一堆无意义历史（`H:services/sync/SyncMerge.ts:285-290`）。

### 7.2 归属标记 `lian-sync.json`

- 路径：`<root>/lian-sync.json`，内容逐字：

  ```json
  {"format":"lian-sync","v":1}
  ```

  无空格、无换行（`H:services/sync/SyncEngine.ets:1106-1107`）。
- 建立根目录前先读它：
  - 存在且文本里**包含** `lian-sync` → 认为目录是本容器的；
  - 存在但不包含 → 中止，报「目标目录里已经有一个不认识的 lian-sync.json。为免弄乱你的文件，同步已中止 —— 换一个目录名再试。」；
  - 不存在且根目录**非空** → 中止，并把实际看到的条目名列出来；
  - 不存在且空 → `ensureDirs(['', 'data', 'apps', '.history'])`，再写标记（`H:services/sync/SyncEngine.ets:1068-1110`）。

> 注意「包含」而不是「JSON 相等」：实现是 `marker.indexOf(MARKER_FORMAT) < 0`。桌面端照抄这个宽松判断，别改成严格解析 —— 用户手改过标记文件时，严格解析会拒绝一个本来能同步的目录。

### 7.3 哪些应用参与同步

```text
ids = 本机已安装(scan) ∪ 本机有 doc_records 的 app_id ∪ 远端 data/*.json 的 appId
```

鸿蒙就是这个并集（`H:services/sync/SyncEngine.ets:1112-1140`）；Android 再多加一项 `apps/` 下的目录名（`A:sync/SyncEngine.kt:230-235`）。桌面端跟鸿蒙即可，多加的那一项只影响「远端有代码但本机没数据也没装」的恢复场景，Android 的更全，建议也加上。

**跳过条件**（稳态零字节的关键）：

```text
远端 data/<appId>.json 存在
且 远端 etag 非空 且 == 账本 etag.<appId>
且 本机指纹 == 账本 fp.<appId>
→ 整个应用跳过（连 GET 都不发）
```

来源：`H:services/sync/SyncEngine.ets:440-447`。本机指纹：

```text
docFingerprint   = "<MAX(_updated_at)>|<COUNT(*)>"      # 不过滤 _deleted
assetFingerprint = "<MAX(_updated_at)>|<COUNT(*)>"      # 不过滤 _deleted
codeFingerprint  = 内置应用 ? "-" : localCodeFp(appId)
fingerprintOf    = docFingerprint + "/" + assetFingerprint + "/" + codeFingerprint
```

- 空表时鸿蒙返回 `0|0`（`H:services/sync/LocalStore.ets:168-178`），Android 返回 `|0`（`A:data/AssetStore.kt:278-285`）；只影响跳过判断，不影响快照内容。桌面端统一用 `|0`（`MAX` 为 NULL → 空串）。
- `localCodeFp`：manifest 有 `contentHash` → `"<contentHash>|<version>"`；否则 `"<max(index.html, manifest.json 的 mtime 毫秒)>|<version>"`（`H:services/sync/SyncEngine.ets:1035-1050`）。mtime 在鸿蒙只有秒级精度（`H:services/sync/LocalStore.ets:336-345`），桌面端用毫秒即可，仅影响本机账本。

### 7.4 一轮同步的顺序

```text
读配置 → 校验根目录 → 一次 PROPFIND data/ 拿全部 etag
  → 对每个 appId:
       读远端（必要时）
       解析失败 → 抛错、跳过这个应用，本机一个字不动
       对齐应用本体（代码）
       生成本机快照
       合并 → canonical
       文本与远端逐字节相同 → 不 PUT，直接落本机
       否则 PUT（If-Match: 上次 etag 或 *）
         → 成功：把被覆盖的旧文本存进 .history → 对齐附件字节 → 落本机行
         → 412：重读、重解析、重合并，最多 3 次
```

**为什么先远端、后本机**：中途崩溃最坏是白做一轮；反过来先写本机会留下「本机以为同步好了、远端其实没有」的假象，下一次同步看不出来，于是永远错下去（`H:services/sync/SyncEngine.ets:90-112`）。

**附件与行的顺序**：先落字节，再写行。反了会留下「有行没字节」——`assets.list()` 列得出来、点开读不到，看起来像数据丢了（`H:services/sync/SyncEngine.ets:606-628, 690-712`）。

### 7.5 快照版本

```ts
SNAPSHOT_VERSION = 1
```

- `canonical()` 永远写常量 `1`，不读 `snapshot.v`（`H:services/sync/SyncMerge.ts:293`）。
- 解析时 `v > 1` → 报「云端数据来自更新版本的奁（格式 vN），本机读不了」；`v < 1` → 报「云端文件缺少格式版本号」（`H:services/sync/SyncMerge.ts:456-462`）。
- 标记文件的 `v` 也用同一个常量（`H:services/sync/SyncEngine.ets:1106-1107`）。

### 7.6 应用本体（代码）的同步

| 判定 | 动作 |
|---|---|
| `importedAt` 为空（内置） | 不同步代码，返回远端的 `code.version/updatedAt` |
| 本机 `index.html` 不存在（应用被移除） | **绝不动远端代码**，返回远端状态 |
| 远端 `apps/<appId>/manifest.json` 不存在 | 上传本机 `manifest.json` + `index.html` |
| 账本 `codeFp.<appId>` 与 `codeIso.<appId>` 都和当前一致 | 跳过 |
| `sameCode(localHash, remoteHash, localVersion, remoteVersion)` | 跳过 |
| 远端 `code.updatedAt` 的毫秒 > 本机两文件 mtime 的较大值 | 下载：先把本机这版存进 `.history`，再写 `index.html` + `manifest.json` |
| 否则 | 上传：先把远端这版存进 `.history`（若存在），再写远端两个文件 |

来源：`H:services/sync/SyncEngine.ets:760-910`、`A:sync/SyncEngine.kt:374-460`。

`sameCode` 的精确规则（`H:services/CodeIdentity.ts:87-96`）：

| 本机 hash | 远端 hash | 判定 |
|---|---|---|
| 非空 | 非空 | 相等才算同一份 |
| 空 | 空 | 版本号非空且相等才算同一份 |
| 空 | 非空 | **不算同一份**（false） |
| 非空 | 空 | **不算同一份**（false） |

最后两条是关键：退回「比版本号」会造成死锁 —— 版本号相等 → 判同一份 → 不更新 → 远端永远拿不到指纹（`H:services/CodeIdentity.ts:67-86`）。

上传后 `code.updatedAt` 设为**上传那一刻**的 `nowIso()`（`H:services/sync/SyncEngine.ets:916-925`）。下载后用远端的 `codeUpdatedAt` 原值，不刷新。

### 7.7 `canonical()`：逐字节规则

以下规则全部来自 `H:services/sync/SyncMerge.ts:291-406`，Android 的 `A:sync/SyncMerge.kt:123-190` 是同一套。

#### 7.7.1 顶层结构

```text
{"v":1
,"appId":<jstr>
,"name":<jstr>
,"format":<jstr>
,"code":{"version":<jstr>,"updatedAt":<jstr>}
,"collections":{ <集合名>: [ <行>, … ], … }
,"meta":{ <键>: <值>, … }
,"metaTs":{ <键>: <时间戳>, … }
,"assets":[ <资产>, … ]}
```

没有空格、没有换行、没有尾随换行。键的顺序**就是上面这个顺序**，不能按字母重排。

#### 7.7.2 集合与行

- 集合按**集合名**升序；排序是 JS 默认 `Array.prototype.sort()`，即 **UTF-16 码元**字典序（不是 UTF-8 字节序，也不是 locale）。
- 每个集合里的行按 `_id` 升序，同样是 UTF-16 码元序。
- 行的字段顺序写死：

  ```text
  {"_id":<jstr>,"_created_at":<jstr>,"_updated_at":<jstr>,"_deleted":<int>,"doc":<jstr>}
  ```

- `doc` 是 `data_json` 的**原文**，作为 JSON **字符串值**嵌进去，所以会再转义一层。不要 parse 再 stringify。
- `_deleted` 写成十进制整数（`0` / `1`），不写成布尔。

#### 7.7.3 meta / metaTs

- `meta` 按键升序；值是字符串。
- `metaTs` **用同一个排好序的 meta 列表**逐项写：`"<key>":"<ts>"`。
- 被删掉的 meta 键在解析后会以 `value:""` + 原 `ts` 存在（`H:services/sync/SyncMerge.ts:501-510`），所以它们也会出现在 `meta` 和 `metaTs` 里 —— 这是墓碑，必须保留。
- `metaTs` 里**不会**出现「meta 里没有的键」。

#### 7.7.4 资产

按 `_id` 升序，字段顺序写死：

```text
{"_id":<jstr>,"belongsTo":<jstr>,"mime":<jstr>,"bytes":<int>,"_created_at":<jstr>,"_updated_at":<jstr>,"_deleted":<int>}
```

`bytes` 是十进制整数字节数，不是 base64 长度。

#### 7.7.5 一个完整的字节样例

下面这一行就是 `canonical()` 的**完整输出**（源文本里是**一行**；渲染器可能视觉折行，但文件里不能有换行）。它恰好是 **624 个 UTF-16 码元 / 640 个 UTF-8 字节**；单测应把整行当作黄金字符串逐字节比较：

```json
{"v":1,"appId":"capsule.app-1a2b3c4d","name":"电梯小司机","format":"capsule","code":{"version":"1.0.0","updatedAt":"2026-10-15T01:00:00.000Z"},"collections":{"items":[{"_id":"lx3k9a2_b2c1","_created_at":"2026-10-15T01:00:00.000Z","_updated_at":"2026-10-15T01:05:00.000Z","_deleted":0,"doc":"{\"_id\":\"lx3k9a2_b2c1\",\"title\":\"买牛奶\",\"done\":false}"}]},"meta":{"schemaVersion":"2"},"metaTs":{"schemaVersion":"2026-10-15T01:01:00.000Z"},"assets":[{"_id":"asset_lx3k9a2_b2c1.png","belongsTo":"items","mime":"image/png","bytes":2048,"_created_at":"2026-10-15T01:02:00.000Z","_updated_at":"2026-10-15T01:02:00.000Z","_deleted":0}]}
```

再给一个**空应用**的最小输出（150 个 UTF-16 码元 / 152 个 UTF-8 字节）：

```json
{"v":1,"appId":"html.app-00000000","name":"空","format":"html","code":{"version":"","updatedAt":""},"collections":{},"meta":{},"metaTs":{},"assets":[]}
```

#### 7.7.6 `jstr` 的转义表

| 输入字符 | 输出 | 备注 |
|---|---|---|
| `"` (U+0022) | `\"` | |
| `\` (U+005C) | `\\` | |
| LF (U+000A) | `\n` | |
| CR (U+000D) | `\r` | |
| TAB (U+0009) | `\t` | |
| 其它 `< 0x20` | `\u00XX`，**小写 hex、4 位** | 例：BS → `\u0008`，FF → `\u000c` |
| `/` | `/` | **不转义** |
| `\u007f` (DEL) | 原样 | 不属于 `< 0x20` |
| 非 ASCII（中文、emoji…） | 原样（UTF-8 存盘） | 中文目录名和内容都可读 |
| U+2028 / U+2029 | 原样 | JS 能接受；某些 JSON 解析器也能 |

来源：`H:services/sync/SyncMerge.ts:384-406`。Android 的 `jsonQuote` 逐字节同规则（`A:data/Json.kt:50-70`）。

> **Rust 实现注意**：不要用 `serde_json::to_string` 生成这些字符串，它在 `\b`/`\f`、`/`、非 ASCII 上的选择与 `jstr` 不同（serde 会把 BS 写成 `\b`，而 `jstr` 写 `\u0008`）。必须自己写一遍这个转义函数，或逐字符扫描只处理上表列出的字符，其余原样拷贝。

#### 7.7.7 排序必须是 UTF-16 码元序

这是桌面端最容易做错的地方：

- JS 的 `sort()` 和 `<` 比的是 **UTF-16 码元**；
- Kotlin 的 `String.compareTo` 也是 UTF-16 码元；
- **Rust 的 `str::cmp` 是 UTF-8 字节序**，对基本平面字符等价于码点序，但对增补平面（emoji、部分生僻字）会与 UTF-16 不同。

反例：`U+FFFD`（`EF BF BD`）与 `U+1F600`（`F0 9F 98 80`）：

- UTF-8 字节序：`U+FFFD` < `U+1F600`；
- UTF-16 码元序：`U+1F600` 的首个码元是 `D83D`，`U+FFFD` 是 `FFFD`，所以 `U+1F600` < `U+FFFD`。

集合名、`_id`、meta 键、资产 id 都可能含 emoji。排序错 → 两台设备对同一份内容算出不同文本 → 每轮都判定「有变化」，互相覆盖，永远收敛不了。Rust 必须这样比：

```rust
use std::cmp::Ordering;

fn cmp_utf16(a: &str, b: &str) -> Ordering {
    a.encode_utf16().cmp(b.encode_utf16())
}
```

（`Iterator::cmp` 对 `u16` 是逐项无符号比较，正好等价于 JS 的码元比较。）

#### 7.7.8 数字与空值

- `_deleted` / `bytes` 必须是十进制整数；不要出现 `1.0`、`+1`、`01`。
- `v` 固定 `1`。
- 字符串 `null` 与 JSON `null` 不同：`name` 为空串时写 `""`，不是 `null`。
- 缺失字段一律补空串/0，不要省略键 —— 解析侧对缺失是宽容的，但 canonical 必须自描述。

### 7.8 合并规则

#### 7.8.1 比较函数

```text
cmpRow(l, r):
  if l.updatedAt != r.updatedAt -> 字符串比较（> 返回 1，< 返回 -1）
  if l.doc == r.doc           -> 0
  return l.doc > r.doc ? 1 : -1          # 平局用 doc 的 UTF-16 码元序打破

cmpMeta(l, r):
  if l.ts != r.ts     -> 字符串比较
  if l.value == r.value -> 0
  return l.value > r.value ? 1 : -1      # 平局用值打破

cmpAsset(l, r):
  if l.updatedAt != r.updatedAt -> 字符串比较
  if l.deleted == r.deleted     -> 0
  return l.deleted > r.deleted ? 1 : -1  # 平局用删除标记打破
```

来源：`H:services/sync/SyncMerge.ts:108-135`。

**平局必须由「两边的值本身」决定**，不能写成「远端优先」或「本机优先」。不对称的规则会让 A/B 两台设备各自保留自己的版本、轮流上传，永久互相覆盖且永不收敛（`H:services/sync/SyncMerge.ts:97-107`）。

`updatedAt` / `ts` 是定长 UTC ISO，所以字符串比较 = 时间比较，不要 parse 成时间（parse 会引入时区/精度问题，而且慢）。

#### 7.8.2 并集

```text
index = { local 的 key -> item }        # 保持 local 的顺序
for r in remote (按数组顺序):
    l = index[key(r)]
    if l 不存在: index[key] = r; continue
    v = cmp(l, r)
    if v < 0:                          # 远端赢
        if !sameContent(l, r): conflicts++
        index[key] = r
    else if v > 0:                     # 本机赢
        if !sameContent(l, r): conflicts++
    # v == 0: 保留 local（对象引用），不计冲突
out = index.values()                   # 顺序 = local 顺序 + 新键按 remote 顺序追加
```

关键：

- **绝不做减法**。结果里不会丢掉「只有一边有的键」；这是中断后重跑能收敛的全部依据（`H:services/sync/SyncMerge.ts:146-155`）。
- 冲突计数只在**内容真的不同**时 +1。`sameContent` 忽略 `updatedAt` 和 `ts`，逐个比较其余自有属性（严格 `!==`）；键数不同直接 false（`H:services/sync/SyncMerge.ts:191-211`）。
  - 对 Row：参与比较的是 `collection,id,createdAt,deleted,doc` —— 注意 `createdAt` 不同也算冲突。
  - 对 MetaEntry：`key,value`（`ts` 被排除）。
  - 对 AssetRow：`id,belongsTo,mime,bytes,createdAt,deleted`。

#### 7.8.3 `mergeSnapshot`

```text
remote == null → 返回 { merged: local, conflicts: 0 }
否则:
  rows   = mergeRows(local.rows, remote.rows)
  meta   = mergeMeta(local.meta, remote.meta)
  assets = mergeAssets(local.assets, remote.assets)
  merged = {
    v: 1,
    appId: local.appId,
    name: local.name 非空 ? local.name : remote.name,
    format: local.format 非空 ? local.format : remote.format,
    codeVersion: local.codeVersion,
    codeUpdatedAt: local.codeUpdatedAt,
    rows, meta, assets
  }
  conflicts = rows.conflicts + meta.conflicts + assets.conflicts
```

来源：`H:services/sync/SyncMerge.ts:238-261`。

`codeVersion` / `codeUpdatedAt` **永远取 local**：调用方在合并前已经通过 `syncCode` 把 local 对齐到胜出的那一版（`H:services/sync/SyncEngine.ets:470-487`）。

### 7.9 meta 的影子时间戳

应用自己的 `meta` 里**没有时间信息** —— `meta.set(key,value)` 存的就是裸键值。同步需要 LWW，所以容器另存：

```text
sync_state["metaTs.<appId>.<key>"] = ISO
```

- 写：`meta.set` / `meta.remove` 都要写（`H:bridge/MetaApi.ets:156, 243`）。
- 读快照：每个键取这个时间戳；**老数据没有时间戳时，现场盖一个 `nowIso()` 并立刻存下来**。后果有界：那一刻两边都有这个键的话，最后同步的设备赢（`H:services/sync/SyncEngine.ets:726-744`）。
- 删除的键：值消失但时间戳保留；解析远端时要把「metaTs 有、meta 没有」的键还原成 `{key, value:"", ts}`，否则另一端会拿旧值把它覆盖回来（记录复活）（`H:services/sync/SyncMerge.ts:501-510`）。

### 7.10 解析远端（`parseSnapshot`）的容错规则

远端文件是用户能直接手改的，所以解析必须宽容，但**失败必须中止这个应用**，绝不能当成空快照 —— 当成空会让「本机全赢」的合并立刻覆盖掉损坏的远端，用户手改坏的那份永久消失（`H:services/sync/SyncMerge.ts:433-446`）。

| 情况 | 结果 |
|---|---|
| 不是合法 JSON | `{snapshot:null, error:"云端文件不是合法的 JSON"}` |
| 顶层不是对象（null/字符串/数字） | `error:"云端文件顶层不是对象"` |
| `v > 1` | `error:"云端数据来自更新版本的奁（格式 vN），本机读不了"` |
| `v < 1` 或缺失/非数字 | `error:"云端文件缺少格式版本号"` |
| `collections` 不是对象 | 当作没有行 |
| 行 `_id` 不是非空字符串 | **跳过这一行** |
| `_created_at`/`_updated_at`/`doc` 不是字符串 | 取 `""` |
| `_deleted` 不是有限数字 | 取 `0`（字符串 `"1"` 会变成 0，注意！） |
| `meta` 不是对象 | 当作空 |
| `metaTs` 不是对象 | 所有 ts 取 `""` |
| `assets` 不是数组 | 当作空 |
| 资产 `_id` 不是非空字符串 | 跳过 |
| `code` 不是对象 | `version`/`updatedAt` 取 `""` |

来源：`H:services/sync/SyncMerge.ts:445-547`。`asNumber` 只认 `typeof number && Number.isFinite`（`H:services/sync/SyncMerge.ts:423-425`）。

> 解析出的 `snapshot.appId` **不校验**是否等于文件名；合并时用的是本机 `appId`。文件名才是权威（§7.1）。

### 7.11 附件同步的精确顺序

```text
1. 列出远端 assets/<appId>/，得到 name -> size（跳过目录）
2. 先拉：merged.assets 里 deleted==0 且本机没有字节 且远端有该文件
       读字节 → 校验：a.bytes>0 时必须等于收到长度；远端 size>0 时必须等于收到长度
       校验失败 → 抛错，不落盘
       通过 → 写本机 assets/<appId>/<id>
3. 再推：merged.assets 里 deleted==0 且远端没有该文件 且本机有字节
       读本机字节 → PUT（无条件，不带 If-None-Match）
4. 墓碑：deleted!=0 且本机有字节 → 删本机字节；远端不动
```

来源：`H:services/sync/SyncEngine.ets:630-720`。推送放在拉取之后，避免刚拉下来的又被这一轮推回去。

### 7.12 历史快照与回滚

- **写远端之前**：如果远端已有旧文本，先把它写到 `.history/<appId>/<stamp>.json`（`H:services/sync/SyncEngine.ets:1140-1160`）。
- **用远端代码覆盖本机之前**：先把本机这版写到 `.history/<appId>/<stamp>/`（index.html + manifest.json）（`H:services/sync/SyncEngine.ets:876-884, 926-940`）。
- **用本机代码覆盖远端之前**：先把远端这版存进 `.history`（`H:services/sync/SyncEngine.ets:896-905`）。
- 每应用只留 3 版；按条目名排序，删最旧的（`H:services/sync/SyncEngine.ets:944-980`）。删除失败就停止清理，不要继续发请求。
- 存历史失败**不能让整轮同步失败** —— 数据本身已经正确写完了，只是少一次后悔的机会（`H:services/sync/SyncEngine.ets:1150-1156`）。
- 回滚（如果桌面端做 UI）：把快照里的行写回本机，**时间戳盖成 now**（否则下一轮合并立刻又输给当前版本，回滚等于没做）；快照里没有的本机行要立墓碑（否则回滚后数据比那一版还多）；meta 同理：快照里 `value` 为空的键删掉，快照里没有的本机键也删掉，`metaTs` 一律盖 now；最后清掉 `fp.<appId>` / `etag.<appId>` 账本 —— 不清的话下一轮同步会认为「两侧都没动」而整个跳过，回滚永远推不上去。只动本机，不动远端（`H:services/sync/SyncEngine.ets:330-420`）。

### 7.13 账本键（再次强调：只决定「要不要连」）

| 键 | 写时机 | 用途 |
|---|---|---|
| `etag.<appId>` | 成功写入/跳过之后 | 下次和远端 etag 比 |
| `fp.<appId>` | 同上 | 下次和本机指纹比 |
| `codeFp.<appId>` | 代码对齐后 | 避免来回下载 |
| `codeIso.<appId>` | 同上 | 同上 |
| `metaTs.<appId>.<key>` | `meta.set/remove` | LWW |
| `sync.lastAt` | **整轮无错**时 | 自动同步的最小间隔（10 分钟） |

**这些键不参与「同步什么」的判断。** 合并永远是 `(本机, 远端)` 的纯函数；把账本全删掉，最坏只是下一轮全量跑一遍，结果一样（`H:services/sync/SyncEngine.ets:982-1000`）。一旦让账本参与合并，中断恢复就不再收敛。

### 7.14 桌面端落地检查单

- [ ] `canonical()` 与样例逐字节相等（用同一份数据跑手机与桌面，`cmp` 二进制）。
- [ ] 集合名/`_id`/meta 键排序用 UTF-16 码元序。
- [ ] 字符串转义按 §7.7.6，不借 `serde_json`。
- [ ] `data/<appId>.json` 写入前先 GET 拿 etag；412 最多重试 3 次，且每次**重读重合并**。
- [ ] 文本与远端相等时**不发 PUT**。
- [ ] 附件先字节后行；墓碑只删本机字节。
- [ ] `.history` 保留 3 版，失败不阻断。
- [ ] 标记文件与根目录非空检查按 §7.2。
- [ ] 远端解析失败时跳过该应用，本机一行不动。

---

## 8. 三种导入格式

### 8.0 入口

| 来源 | 鸿蒙 | Android | 桌面端 |
|---|---|---|---|
| 用户放到沙箱的 `import/` | `filesDir/import/`，启动时扫 | `filesDir/import/`，成功移到 `import/done/` | `<root>/import/`，成功移到 `import/done/` |
| 系统选择器 / 分享 | `importFile(path)` | `importUri(uri)` → 临时文件 | Tauri dialog 选文件 → `import_file(path)` |
| 随包示例 | `rawfile/samples/*.capsule`、`*.bento.html` | 无 | v1 可不做 |

来源：`H:services/CapsuleImporter.ets:157-171`、`H:services/BentoImporter.ets:91-105`、`H:services/HtmlImporter.ets:54-80`、`A:data/Importer.kt:38-81`。

### 8.1 判定顺序

**鸿蒙按扩展名分派**：`.capsule` → `CapsuleImporter`，`.bento.html` → `BentoImporter`，`.html/.htm`（且不以 `.bento.html` 结尾）→ `HtmlImporter`；`isPlainHtml` 必须排掉 `.bento.html`，否则两个导入器都认 `.html`，谁先跑谁赢（`H:services/HtmlImporter.ets:142-154`）。

**Android 更稳，先扩展名再嗅内容**（`A:data/Importer.kt:84-119`）：

```text
lower = displayName.lowercase()
if lower.endsWith(".capsule")          -> capsule
else if lower.endsWith(".bento.html")  -> bento
else if lower.endsWith(".html") || lower.endsWith(".htm"):
        if content.contains("application/bento+json") -> bento
        else                                          -> html
else if file 头部 16 字节 == "SQLite format 3\0"        -> capsule
else if 头部 512 字节 trimStart().lowercase() 以 "<!doctype" 或 "<html" 开头 -> html
else -> 失败："奁只认 .html / .bento.html / .capsule 三种文件"
```

桌面端**跟 Android**：扩展名 + 内容嗅探。理由：下载器/微信转存常把 `.bento.html` 改成 `.html`；只看扩展名会把它当普通网页导入，丢掉 BENTO 格式和「更新运行时」入口（`A:data/Importer.kt:92-95` 的注释）。

### 8.2 `.capsule`：外部 SQLite 怎么读

`.capsule` 本身是一个 SQLite 数据库。桌面版 Capsule 的 schema 用了 `STRICT` 表（SQLite 3.37+），所以 Android 用 AndroidX 自带的 SQLite 打开，而不是系统 SQLite（`A:data/Importer.kt:185-189`）。桌面端的 `rusqlite`（bundled）版本足够新，直接 `Connection::open` 即可。

#### 8.2.1 只读这五张表

| 表 | 读法 | 缺表时 |
|---|---|---|
| `app_meta(key,value)` | `SELECT key, value FROM app_meta` | 当作空 Map（`H:services/CapsuleImporter.ets:451-472`） |
| `app_ui(id,version,html,source_bundle,source_framework,created_at,is_active)` | `SELECT html FROM app_ui WHERE is_active = 1 ORDER BY version DESC LIMIT 1` | HTML 为空 → 导入失败 |
| `doc_storage(key,value)` | `SELECT key, value FROM doc_storage` | 当作空 Map |
| `doc_records(collection,_id,data_json)` | `SELECT collection, _id, data_json FROM doc_records` | 当作空数组 |
| `app_assets(id,filename,mime_type,data,size_bytes,hash_sha256,created_at)` | `SELECT filename, mime_type, data FROM app_assets ORDER BY id` | 当作空数组（老 `.capsule` 没有这张表，正常） |

来源：`H:services/CapsuleImporter.ets:303-317, 451-521, 543-564`、`A:data/Importer.kt:277-361`。

**NULL 的容错**（Android 显式处理，鸿蒙依赖 RDB 的 `getString` 行为）：

| 列 | NULL 时 |
|---|---|
| `app_meta.key` | 跳过这一行 |
| `app_meta.value` | `""` |
| `app_ui.html` | `""` |
| `doc_records.collection` / `_id` | `""`（随后集合名校验会失败，跳过该行） |
| `doc_records.data_json` | `"{}"` |
| `app_assets.filename` | `""` |
| `app_assets.mime_type` | `"application/octet-stream"` |
| `app_assets.data` | 空字节数组 |

#### 8.2.2 元数据映射

| `.capsule` | 用途 | 缺省 |
|---|---|---|
| `app_meta.app_name` | 显示名、appId 的输入 | 文件名去掉 `.capsule` |
| `app_meta.app_version` | manifest 的 `version` | `"1.0.0"` |
| `app_meta.update_url` | manifest 的 `updateUrl`（没有就继承上一份） | `""` |
| `app_ui.html`（`is_active=1`） | 写 `apps/<appId>/index.html` | 空则失败 |
| `doc_storage` | 首次导入时灌 localStorage 镜像 | 无 |
| `doc_records` | 合并进 `doc_records`（`INSERT OR IGNORE`） | 无 |
| `app_assets` | 写 `assets/<appId>/<id>` + `lian_assets` 行 | 无 |

注意：`.capsule` 的 `doc_records` **只有三列** `(collection,_id,data_json)`，没有时间列；导入时 `_created_at` / `_updated_at` 一律用**导入时刻**（`H:services/CapsuleImporter.ets:576-579`）。记录自己 JSON 里的时间字段是应用数据，原样进 `data_json`。

#### 8.2.3 资产

```text
id = "asset_bundle_" + base36(djb2(filename)) + (ext ? "." + ext : "")
```

- `djb2` 与 `shortHash` 同一套（`h=5381; h=((h*33)^code)>>>0`），输出 36 进制；
- `ext` = 文件名最后一个 `.` 之后的小写（`dot > 0` 才取）；
- 字节写到 `assets/<appId>/<id>`；行 `INSERT OR IGNORE`，`belongs_to='bundle'`，`bytes = data.length`，`created_at = _updated_at = now`；
- **每次导入都重写字节**（应用版本带来的新图要生效），行只在不存在时插（不能复活用户删过的行，也不能抹掉墓碑）（`H:services/CapsuleImporter.ets:523-536, 613-636`）。

#### 8.2.4 结构化记录

- 对每条 `(collection,_id,data_json)`：先 `assertCollectionName(collection)`；非法就**跳过这一条并记警告**，不让整个导入失败；
- 合法则 `INSERT OR IGNORE INTO doc_records (app_id,collection,_id,_created_at,_updated_at,_deleted,data_json) VALUES (?,?,?,now,now,0,?)`；
- 返回的 `imported` 是**尝试条数**，不是实际插入条数（`INSERT OR IGNORE` 可能 0 行）；
- 最后 flush 一次，保证应用马上打开能读到（`H:services/CapsuleImporter.ets:586-611`、`A:data/Importer.kt:234-244`）。

#### 8.2.5 doc_storage → localStorage

- **只在首次导入时灌**（`isFirstImport = !exists(apps/<appId>/manifest.json)`）。
- 每个键调用一次 `lsSet`，payload `{"key":k,"value":v}`；`v` 是 `doc_storage.value` 的**裸字符串**，宿主会在 `data_json` 里存成 JSON 字符串字面量。
- 之后再导入同一个应用，**一个键都不碰** —— 否则用户玩了半天的存档会回到导入那一刻（`H:services/CapsuleImporter.ets:359-370, 388-398`）。
- 单个键失败不中止整个导入，只计入 `seeded` 的数（`H:services/CapsuleImporter.ets:392-398`）。

### 8.3 `.bento.html`

`.bento.html` 是**完全自包含**的单文件 HTML：一个 `<script type="application/bento+json" id="bento-doc">` 装文档数据，两个 `type="bento/deflate-b86"` 的块装压缩运行时和样式（`H:services/BentoImporter.ets:55-80`）。

导入几乎不做转换，只做三件事：

1. **取标题**（决定显示名与 appId）：

   ```text
   at = html.indexOf('id="bento-doc"')
   if at >= 0:
       gt = html.indexOf('>', at)
       head = html.substring(gt+1, gt+1+4096)
       m = head.match(/"title"\s*:\s*"((?:[^"\\]|\\.)*)"/)
       if m: t = unescapeJson(m[1]).trim(); if t 非空 -> 用它
   退路：<title>…</title>（大小写不敏感），trim 后非空且 != "bento/slides" -> 用它
   再退路：文件名去掉 .bento.html
   ```

   来源：`H:services/BentoImporter.ets:195-236`、`A:data/Importer.kt:412-439`。

   **不能直接用 `<title>`**：bento-slides 生成器把它固定写成 `bento/slides`，所有文档会重名（`H:services/BentoImporter.ets:195-206`）。只解析开头 4KB 而不是整份 JSON：文档数据可能几百 KB，为了一个标题不值得全 parse。

2. **appId** = `bento.app-` + `shortHash(name)`。
3. **写文件**：`index.html` 原样；`manifest.json` 见 §8.6。

运行时不拆、不压缩、不转码 —— 浏览器直接能跑（`H:services/BentoImporter.ets:58-74`）。导入阶段**不解析、不改写**这两个块，原样保留：

| 块 | 精确形状 | 谁读它 |
|---|---|---|
| 文档数据 | `<script type="application/bento+json" id="bento-doc">…</script>` | 导入器取标题（§8.3 第 1 步） |
| 运行时 | `<script id="bento-rt" type="bento/deflate-b86" data-len="<N>">…</script>` | `bentoApplyRuntime` / `showSaveFilePicker` 的 `scriptBlock(text,'bento-rt')` + `data-len` |
| 样式运行时 | `<script id="bento-rt-css" type="bento/deflate-b86" …>…</script>` | 同上的 `scriptBlock(text,'bento-rt-css')` |

`scriptBlock` 是**正则抽块**，不是 DOM 解析：`<script\b[^>]*\bid="ID"[^>]*>[\s\S]*?<\/script>`（`i`）。`data-len` 是运行时块解压后的字节数，用来判断「新运行时是不是比当前新」；缺 `data-len` 时按 `0`（`S:331-343`）。

### 8.4 `.html`

普通单文件 HTML，**没有任何格式校验**：不知道容器存在的 HTML 也照收，它就是个网页，只是拿不到 `window.capsule`（`H:services/HtmlImporter.ets:39-44`）。

- 标题：`/<title[^>]*>([\s\S]{0,200}?)<\/title>/i`，取第 1 组，把连续空白折叠成一个空格、trim（`H:services/HtmlImporter.ets:163-169`）。
- 名称：标题非空用标题；否则文件名去掉 `.html?`；再空用 `未命名`（Android 有最后这个兜底，鸿蒙没有 —— 桌面端要有）。
- appId = `html.app-` + `shortHash(name)`。
- `index.html` 原样写；manifest 见 §8.6。

### 8.5 appId 与 `contentHash` 的精确算法

#### 8.5.1 `shortHash`（djb2，8 位小写 hex）

```js
h = 5381
for each UTF-16 code unit c of s:
    h = ((h * 33) ^ c) >>> 0
return h.toString(16).padStart(8, '0')
```

来源：`H:services/CapsuleImporter.ets:102-108`、`H:services/BentoImporter.ets:47-53`、`H:services/HtmlImporter.ets:184-190`、`A:data/Importer.kt:441-447`。

- 按 **UTF-16 码元**遍历（`charCodeAt` / Kotlin `Char`）。Rust 用 `s.encode_utf16()`，**不要**用 `chars()`：emoji 名字会算出不同 appId，同一个文件在手机和桌面会变成两个应用。
- 前缀：`capsule.app-` / `bento.app-` / `html.app-`。
- 撞车不处理：不同名可能同 hash，后果只是两个应用共用数据目录；`.capsule` 里本来就没有 id 字段，无从谈起更强标识（`H:services/CapsuleImporter.ets:94-101`）。

**测试向量**（桌面端单测必须过）：

| 输入 | `shortHash` |
|---|---|
| `""` | `00001505` |
| `"abc"` | `0b873285` |
| `"会议纪要"` | `a46d48da` |
| `"电梯小司机"` | `c1cc97d2` |
| `"<html></html>"` | `53393d8a` |

#### 8.5.2 `contentHash`（应用本体指纹）

```js
a = 0x811c9dc5
b = 0x9e3779b9
for each UTF-16 code unit c of text:
    a = (((a << 5) - a) + c) >>> 0          // a*31 + c
    b = (((b << 13) - b) + c * 7) >>> 0     // b*8191 + c*7
return hex8(a) + hex8(b) + text.length.toString(16)
```

来源：`H:services/CodeIdentity.ts:38-49`。

- `text.length` 是 **UTF-16 码元数**，不是字节数；输出的第三段长度不补零（可能是 1 位、2 位…）。
- `hex8` = 8 位小写、左补零。
- 为什么不用标准 FNV-1a：ArkTS 的 number 是 double，`h * 16777619` 会越过 2^53，低位被舍入，碰撞概率上升；这里的乘 31/8191 全在 32 位内。
- 比对时读 manifest 原文的正则 `/"contentHash"\s*:\s*"([^"]*)"/`，读不到返回空串（`H:services/CodeIdentity.ts:62-65`）。

**测试向量**：

| 输入 | `contentHash` |
|---|---|
| `""` | `811c9dc59e3779b90` |
| `"abc"` | `e11d487d1f19e8f53` |
| `"会议纪要"` | `686f8e3003656da64` |
| `"电梯小司机"` | `ae0b539246d029285` |
| `"<html></html>"` | `f3fed1a4c9ea2846d` |

> 改动这个函数会让**所有已导入应用**的内容指纹全变，同步会认为代码更新了。没有明确理由不要动。

### 8.6 每种格式写入的 manifest

| 字段 | `.capsule` | `.bento.html` | `.html` |
|---|---|---|---|
| `appId` | `capsule.app-<hash>` | `bento.app-<hash>` | `html.app-<hash>` |
| `name` | `app_name` 或文件名 | 文档标题或文件名 | `<title>` 或文件名 |
| `version` | `app_version` 或 `1.0.0` | 常量 `"1.0.0"` | 常量 `"1.0.0"` |
| `entry` | `"index.html"` | `"index.html"` | `"index.html"` |
| `description` | `describeBundle(storage.size, records.length)` | `humanSize(html.length)` | `humanSize(html.length)` |
| `format` | `"capsule"` | `"bento"` | `"html"` |
| `importedAt` | `nowIso()` | `nowIso()` | `nowIso()` |
| `contentHash` | `contentHash(html)` | `contentHash(html)` | `contentHash(html)` |
| `updateUrl` | `app_meta.update_url` 或上一份的值 | 不写（读时默认 `""`） | 不写 |
| `origin` | `sample` / `user` | `user` | `user` |

来源：`H:services/CapsuleImporter.ets:332-357`、`H:services/BentoImporter.ets:163-177`、`H:services/HtmlImporter.ets:115-133`、`A:data/Importer.kt:121-178, 207-221`。

`describeBundle`（`H:services/CapsuleImporter.ets:41-50`）：

```text
parts = []
if storageKeys > 0: parts.push("<n> 项存档")
if recordCount > 0: parts.push("<n> 条记录")
return parts.length ? "带 " + parts.join("、") : "Capsule 应用"
```

`humanSize` 两端不同：

- 鸿蒙 bento：`>= 1 MiB` → `(bytes/1048576).toFixed(1) + " MB"`，否则 `Math.round(bytes/1024) + " KB"`（没有 B 分支，小于 1KB 会显示 `0 KB`）（`H:services/BentoImporter.ets:23-29`）；
- 鸿蒙 html：`< 1024` → `"<n> B"`，`< 1 MiB` → `"<n> KB"`，否则 `"x.y MB"`（`H:services/HtmlImporter.ets:192-200`）；
- Android：两者都用 `html.toByteArray().size`（**UTF-8 字节**），且都有 B 分支（`A:data/Json.kt:136` 附近、`A:data/Importer.kt:132, 147`）。

桌面端跟 Android：用 UTF-8 字节数，统一 B/KB/MB 三分支。描述只影响首页显示，不影响数据。

**manifest 的写入格式**：`JSON.stringify(obj, null, 2)`，2 空格，**无尾随换行**，字段顺序按上表；桌面端 `serde_json::to_string_pretty` 同样是 2 空格无换行，但必须补 `origin`（当前 `D:src-tauri/src/apps.rs:23-44` 没有这个字段）。

### 8.7 落地顺序与失败语义

`.capsule` 的完整顺序（`H:services/CapsuleImporter.ets:319-411`）：

```text
1. 读出 name / version / html / storage / records / assets
2. html 为空 -> 失败（不创建目录）
3. appId = capsule.app-<shortHash(name)>
4. isFirstImport = 不存在 apps/<appId>/manifest.json
5. previous = 读旧 manifest（用于继承 updateUrl）
6. mkdir apps/<appId>
7. 写 index.html（原文）
8. 写 manifest.json
9. 写资产字节 + INSERT OR IGNORE 行（每次）
10. INSERT OR IGNORE 记录（每次）
11. isFirstImport 时逐键 lsSet(doc_storage)
12. flush
```

- 第 7 步失败 → 目录可能留下半个应用；下次导入会重写，`scan()` 会跳过没有 manifest 的目录。
- 第 9/10 步的单条失败不阻断其余（集合名非法只跳过那一条）。
- 返回文案：
  - 首次：`已导入「<name>」v<version>` + （有携带内容时）`，带 N 项存档、M 条记录`
  - 更新：`已更新「<name>」v<version>，数据保留`
  - 没有可用界面：`这个 .capsule 里没有可用的界面（app_ui 没有 is_active=1 的行）`
  - 打不开：`打不开「<file>」：<原因>`
  - 读不懂：`读不懂「<file>」：<原因>`

`.bento.html` / `.html` 的返回：

- 首次 `已导入文档「<name>」` / `已更新文档「<name>」`（bento）；
- 首次 `已导入「<name>」` / `已更新「<name>」`（html）。

### 8.8 两版导入的差异

| 项 | 鸿蒙 | Android | 桌面跟谁 |
|---|---|---|---|
| 判定 | 只看扩展名 | 扩展名 + 内容嗅探（bento JSON / SQLite magic / doctype） | Android |
| 成功文件 | 留在 `import/`，下次启动重导 | 移到 `import/done/` | Android |
| `.capsule` 打开 | 复制到 `rdb/import-scratch`，用 RDB 打开 | AndroidX SQLite 直接开 | 桌面直接 `rusqlite` |
| 缺表 | try/catch 吞掉 | 先查 `sqlite_master` | 先查表 |
| 描述体积 | 字符数（bento/html） | UTF-8 字节数 | Android |
| `origin` | 写 | 不写（字段不存在） | 写 |
| 空标题兜底 | 可能得到空名字 | `未命名` / `未命名文档` | Android |
| `.html` 用户投放 | 导入器只扫 samples，用户文件走选择器 | `import/` 也扫 | Android |

---

## 9. 导出

### 9.1 `.capsule` 导出（鸿蒙 `CapsuleExporter`）

只有鸿蒙实现了 `.capsule` 导出；Android 没有。桌面端要做的话，按这一节逐字复刻（`H:services/CapsuleExporter.ets`）。

#### 9.1.1 建表 DDL（9 条，逐字）

```sql
CREATE TABLE app_meta (
  key TEXT PRIMARY KEY,
  value TEXT
) STRICT, WITHOUT ROWID;

CREATE TABLE app_permissions (
  permission TEXT PRIMARY KEY,
  reason TEXT
) STRICT, WITHOUT ROWID;

CREATE TABLE app_ui (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  version INTEGER NOT NULL DEFAULT 1,
  html TEXT NOT NULL,
  source_bundle TEXT,
  source_framework TEXT,
  created_at TEXT DEFAULT (datetime('now')),
  is_active INTEGER DEFAULT 1
) STRICT;

CREATE UNIQUE INDEX idx_app_ui_single_active ON app_ui(is_active) WHERE is_active = 1;

CREATE TABLE doc_records (
  collection TEXT NOT NULL,
  _id TEXT NOT NULL,
  data_json TEXT NOT NULL,
  PRIMARY KEY (collection, _id)
) STRICT;

CREATE TABLE doc_storage (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL
) STRICT;

CREATE TABLE app_assets (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  filename TEXT NOT NULL UNIQUE,
  mime_type TEXT NOT NULL,
  data BLOB NOT NULL,
  size_bytes INTEGER,
  hash_sha256 TEXT,
  created_at TEXT DEFAULT (datetime('now'))
) STRICT;

CREATE TABLE doc_assets (
  id TEXT PRIMARY KEY,
  display_name TEXT,
  belongs_to TEXT,
  mime_type TEXT NOT NULL,
  size_bytes INTEGER,
  hash_sha256 TEXT,
  created_at TEXT DEFAULT (datetime('now'))
) STRICT, WITHOUT ROWID;

CREATE INDEX idx_doc_assets_belongs_to ON doc_assets(belongs_to);

CREATE TABLE doc_asset_blobs (
  id TEXT PRIMARY KEY,
  data BLOB NOT NULL
) STRICT;
```

来源：`H:services/CapsuleExporter.ets:32-93`。这份 DDL 是从真实 `.capsule` 上 `sqlite3 .schema` 抄的，不是反推的；`STRICT` / `WITHOUT ROWID` 也要保留 —— 少了就是「长得像但不是」的文件。桌面端 bundled SQLite 必须 ≥ 3.37（`STRICT` 需要）。

#### 9.1.2 灌数据

| 表 | 写什么 |
|---|---|
| `app_meta` | `created_at` = `COALESCE(datetime(manifest.importedAt), datetime('now'))`；`app_name` = manifest.name；`app_version` = manifest.version；`schema_version` = `'9'`；`ui_version` = `'1'`；`updated_at` = `datetime('now')` |
| `app_ui` | 一行：`version=1, html=<index.html 原文>, is_active=1` |
| `doc_storage` | 来自 `capsule_localstorage` 集合、`_deleted=0` 的行；`data_json` 是 JSON 字符串字面量，要**解一层引号**还原成裸字符串（`unquote`） |
| `doc_records` | 来自其它集合、`_deleted=0` 的行，只投影 `(collection,_id,data_json)`；排除 `capsule_localstorage` |
| `app_permissions` | **空**（没有从 `lian_permissions` 导） |
| `app_assets` / `doc_assets` / `doc_asset_blobs` | **空**（表建出来保持结构合法，但附件没导 —— 已知缺口） |

来源：`H:services/CapsuleExporter.ets:206-248, 276-327`。

`unquote`：`JSON.parse(data_json)`，结果是字符串就用它，否则原样返回（`H:services/CapsuleExporter.ets:331-338`）。

#### 9.1.3 收尾

1. **WAL checkpoint**：`PRAGMA wal_checkpoint(TRUNCATE)`。不做的话数据还在 `-wal` 里，导出的文件只有建表语句、打开不报错、但是空的（`H:services/CapsuleExporter.ets:170-178`）。
2. 读整个文件字节，删除 `.db` / `-wal` / `-shm` 临时文件。
3. **完整性断言**：文件字节数必须**大于** HTML 的 UTF-8 字节数，否则抛 `打包结果不完整（文件 N 字节，装不下 M 字节的内容）`（`H:services/CapsuleExporter.ets:250-267`）。
4. 文件名：`<manifest.name>.capsule`；摘要：`<storage 条数> 项存档` +（records>0 时）` + <records 条数> 条记录`（`H:services/CapsuleExporter.ets:198-202`）。

### 9.2 STD-001 备份格式

标准正本：`DOC:standards/STD-001-backup-format.md`；贯标声明：`DOC:standards/implementation.md`。实现：`H:services/DataExport.ets`（Android 没有这个功能）。

#### 9.2.1 文件名

```text
奁-备份-YYYY-MM-DD.json
```

`YYYY-MM-DD` 是**本机时区**的当天，用 `getFullYear/getMonth/getDate`，**不得**从 `exportedAt` 反推（东八区凌晨 0–8 点两者会差一天）（`H:services/DataExport.ets:878-886`，标准 R1）。

#### 9.2.2 信封（10 个字段，逐字）

| 字段 | 值 |
|---|---|
| `magic` | `"songwupei-backup"` |
| `envelope` | `1` |
| `app` | `"lian"` |
| `appName` | `"奁"` |
| `appVersion` | 导出时的应用版本（桌面端取 `package.json`/`tauri.conf.json` 的 `1.2.0`） |
| `exportedAt` | `new Date().toISOString()` |
| `device` | 设备名；拿不到 `""` |
| `payloadKind` | `"lian.snapshot"` |
| `payloadVersion` | `1` |
| `payload` | 见下 |

来源：`H:services/DataExport.ets:24-37, 287-300`。

#### 9.2.3 payload 形状

```json
{
  "apps": [
    {
      "appId": "html.app-0002b5f1",
      "manifest": "{\"appId\":\"html.app-0002b5f1\",\"name\":\"T\",\"version\":\"1.0.0\",\"entry\":\"index.html\",\"description\":\"31 B\",\"format\":\"html\",\"importedAt\":\"2026-10-15T03:40:00.000Z\",\"contentHash\":\"2e045fa65203ea141f\",\"origin\":\"user\"}",
      "html": "<!doctype html><title>T</title>",
      "snapshot": "{\"v\":1,\"appId\":\"html.app-0002b5f1\",\"name\":\"T\",\"format\":\"html\",\"code\":{\"version\":\"1.0.0\",\"updatedAt\":\"\"},\"collections\":{},\"meta\":{},\"metaTs\":{},\"assets\":[]}",
      "assets": [
        {
          "id": "asset_lx3k9a2_b2c1.png",
          "mime": "image/png",
          "bytes": 70,
          "data": "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg=="
        }
      ]
    }
  ]
}
```

规则：

- `apps` 是权威键；payload 顶层可以有未知键（R10 透传），导出时先铺存量未知键，最后压 `apps`。
- 每个条目可以有未知键；导出时先铺该 appId 留存的未知键，再压 `appId/manifest/html/snapshot/assets`。
- `manifest` / `html` / `snapshot` 都是**字符串**（原文），不是对象。`snapshot` 就是 §7.7 的 `canonical()` 输出。
- `assets` 只含 `_deleted = 0` 且本机有字节的资产；`bytes` 是**原始字节数**，`data` 是标准 base64、不带换行（R6）。
- 备份里**不导出墓碑**（附件墓碑没有意义）；行墓碑通过 snapshot 的 `_deleted` 带出去（`H:services/DataExport.ets:240-246`）。
- 要导的应用 = 已安装的 ∪ 有数据的（应用被移除但数据留着的情况不能漏）（`H:services/DataExport.ets:796-814`）。

完整信封示例：

```json
{
  "magic": "songwupei-backup",
  "envelope": 1,
  "app": "lian",
  "appName": "奁",
  "appVersion": "1.2.0",
  "exportedAt": "2026-10-15T03:42:56.648Z",
  "device": "MacBookPro18,3",
  "payloadKind": "lian.snapshot",
  "payloadVersion": 1,
  "payload": { "apps": [] }
}
```

`JSON.stringify(env)` 紧凑输出，无尾随换行（`H:services/DataExport.ets:301-303`）。

#### 9.2.4 旧信封（legacy，R9）

`kind === "lian-backup"`，payload 就是 `apps` 数组（不是 `{apps:[...]}`）；条目的 `appId/mime/bytes` 可能缺失，由 `appFromLoose` 补成统一形状（`H:services/DataExport.ets:452-468`）。**只读不写**：新导出永远是 §9.2.2 的信封。

#### 9.2.5 读的一侧（R8 四档，提示语不许串档）

| 档 | 触发 | 文案（实测原话） |
|---|---|---|
| 1 | 不是合法 JSON / 顶层不是对象 | `这不是备份文件（内容不是 JSON）` / `这不是备份文件（顶层不是对象）` |
| 2a 认识 | `payloadKind === "lian.snapshot"` 且版本不超 | 读 payload |
| 2a 版本新 | `envelope > 1` 或 `payloadVersion > 1` | `备份文件来自更新版本的「奁」（信封 v2），本机读不了` |
| 2a 格式不认 | `payloadKind` 不是 `lian.snapshot` | `这是「奁」的备份，但内容格式（…）本机读不了` |
| 2c 形状不合法 | payload 缺 / `apps` 不是数组 / 数组元素不是对象 | `备份文件不完整或已损坏（没有 payload \| 应用列表不是一个数组 \| 应用列表里有一条不是对象）` |
| 2c 合法但空 | `apps: []` | `这份备份里没有应用` —— **成功**，不是损坏 |
| 2b 别人家 | `magic` 对、`app !== "lian"` | `这是「<appName>」的备份，请到「<appName>」里恢复`，**不导入** |
| 3 legacy | `kind === "lian-backup"` | 正常恢复 |
| 4 都不认识 | 合法 JSON 但没 `magic`、也不是老格式 | `这不是备份文件` |

来源：`DOC:standards/implementation.md:38-50`、`H:services/DataExport.ets:340-500`。

**逐条容错**：整份文件不做预检；一条 `snapshot` 解不开只废这一条，其余照导，结束时点名 `；N 个应用没导成：<appId>：<原因>`。这是对标准 R8「应该不半量导入」的**有意偏离**，登记在贯标声明 §3（`DOC:standards/implementation.md:62-67`）。

导入落地：

1. 应用本体**只在本机没有这个应用时**铺（`readManifest(id) === null` 且 html+manifest 非空）；已有代码一个字节都不动（`H:services/DataExport.ets:563-585`）。
2. 数据走 `mergeSnapshot(local, remote)`，和网盘同步同一个合并函数；只提交真的变了的行；meta 的 `ts` 写回 `sync_state`；空值 meta 作为删除处理（`H:services/DataExport.ets:587-615`）。
3. 附件：**先落字节**（只写合并后 `_deleted=0` 且本机缺字节 / 备份版本赢了的），再写行；行只写「字节已经在本机」的（`H:services/DataExport.ets:617-681`）。
4. 结束语：`已导入：N 个应用有变化 · M 行记录 · K 个附件`；没有变化：`没有新数据（这份备份本机都已经有了）`；有失败追加 `；N 个应用没导成：…`（`H:services/DataExport.ets:540-559`）。

#### 9.2.6 R10 透传存哪

鸿蒙存在独立的 preferences `lian-import-keep`，键 `keep`，值：

```json
{
  "payload": { "futureThing": { "note": "keep me" } },
  "apps": { "html.app-0002b5f1": { "futureEntry": "opaque" } }
}
```

浅合并：新值覆盖同名键，其余保留（`H:services/DataExport.ets:140-155, 700-780`）。桌面端建议落成 `<root>/import-keep.json`（同样的形状），**不要**塞进 `app_meta` —— 它是全局的、生命周期与主题/同步配置都不同。⚠️ 路径待定。

### 9.3 桌面端实现顺序建议

1. 先做 `.capsule` 导出所需的 DDL + 填充 + WAL checkpoint + 完整性断言（可与导入共用 schema 常量）。
2. 再做备份导出：`allAppIds` → 每应用 `snapshotOf`（复用同步的 LocalStore 读法）→ `canonical` → base64 附件 → `JSON.stringify`。
3. 备份导入：先按 R8 分档校验，再逐条 `parseSnapshot` + `mergeSnapshot` + `applyRows`/`applyMeta`/附件；**先字节后行**。
4. 未知字段留存：一张独立的 JSON 文件或用 `app_meta` 的保留键（不建议）。

### 9.4 两版导出的差异

| 项 | 鸿蒙 | Android | 桌面 |
|---|---|---|---|
| `.capsule` 导出 | 有（8 张表，附件表空） | **无** | 按 §9.1 实现 |
| STD-001 备份 | 有（R1–R11 符合） | **无** | 按 §9.2 实现 |
| 附件导出 | 只导未删且有字节的 | — | 同 |
| 权限导出 | 不导 | — | 同（`app_permissions` 空） |
| `updateUrl` 进备份 | 在 manifest 字符串里 | — | 同 |

---

## 10. 两版差异与桌面端取舍

### 10.1 差异总表

「桌面跟谁」列是**决定**，不是建议；理由写在最后一列。没有列出的差异 = 两端一致，桌面照做。

| # | 差异 | 鸿蒙 | Android | 桌面跟谁 | 理由 |
|---|---|---|---|---|---|
| D1 | 业务错误码粒度 | 每个 API 一个码：`collection.insert`、`assets.add`、`meta.get`… | 几乎全部折成 `bridge_error` | **鸿蒙** | `error` 只进 `err.code`；细码是粗码的超集，不会破坏只判断 `ok` 的应用，排障却差很多。`bridge_error` 仍作为兜底 |
| D2 | `fileSave` / `bentoApplyRuntime` / `metaInjectUi` 的坏参数 | `bad_request` / `update_failed` / `meta.injectUi` | 抛异常 → `bridge_error` | **鸿蒙** | 同上；且 `bad_request` 能把「参数错」和「写盘失败」分开 |
| D3 | `update` / `delete` 的返回行数 | `changes()` 恒 0（已知缺陷，`H:db/WriteBatcher.ets:131-142`） | `db.update` 真实值 | **Android** | 返回 0 是错的；应用若拿它做 UI 会一直显示「0 条已改」 |
| D4 | `insert` 对 `doc` 的校验 | 不校验，字符串拼接入库 | `parse` 校验，非法报错；并**重新序列化** | **混合**：校验 + 保留原文 | 校验能挡住坏 JSON 污染同步；保留原文能让合法文档的 `data_json` 字节与鸿蒙一致（Android 的重排会引入无意义的字节差异） |
| D5 | `q` / `sort` 非对象 | `optRecord` → null，忽略 | `optObject` → null，忽略 | **忽略** | 两端都忽略；报错会让一个本来能跑的应用在桌面挂掉（当前 Rust 报错，需改） |
| D6 | 查询引擎 | SQL `json_extract` | Kotlin 内存求值（API 26 无 JSON1） | **鸿蒙** | bundled SQLite 有 JSON1；SQL 的比较/排序语义就是同步和 `diagnostics` 依赖的那套 |
| D7 | `$contains` 大小写 | SQLite `LIKE`：仅 ASCII 不敏感 | `contains(ignoreCase=true)`：Unicode 折叠 | **鸿蒙** | 跨端一致优先；非 ASCII 的大小写匹配差异极小 |
| D8 | `find` 无 `sort` 的顺序 | 无 `ORDER BY`，未定义 | `ORDER BY rowid` | **Android** | 可复现；同值行顺序也更接近 Android |
| D9 | `assetList` 同 `created_at` 的顺序 | 只按 `created_at` | `created_at, rowid` | **Android** | 同上 |
| D10 | `meta` 存哪 | 每应用 Preferences | `app_meta` 表 | **Android** | 五张表方案；同步、备份、`.capsule` 都只读一套 |
| D11 | `sync_state` 存哪 | Preferences `lian-sync` | `sync_state` 表 | **Android** | 同上；且账本键天然是全局命名空间 |
| D12 | 权限默认值 | 没问过 = 给（老应用不能突然断网） | 默认拒绝，显式 `granted=1` 才放行 | **Android** | 桌面是全新平台，没有历史包袱；CSP 是唯一约束，默认放行等于没有约束 |
| D13 | CSP 串 | `lian:` scheme、无 `worker-src`、`img/media` 不受 `network` 影响 | `https://lian.local`、有 `worker-src`、`img/media` 在无网时去掉 `http(s)` | **按 origin 选结构，取 Android 的 `worker-src` 与网络门控** | 桌面 origin 由协议决定；Android 的结构更严，且 `worker-src` 是应用常用能力 |
| D14 | 资产 URL / scheme | `lian://asset/<id>` | `https://lian.local/asset/<id>` | **桌面自定义 scheme + 注入 `__capsuleAssetBase`** | 垫片默认值是 `lian://asset/`；换 scheme 必须显式注入，否则 `<img>` 裂图 |
| D15 | MIME 表 | 24 条，无 `wav` | 25 条，有 `wav` | **并集** | 多一条不会改变现有行为；少一条会让 wav 变 `octet-stream` |
| D16 | `manifest.json` 字段 | 10 个（含 `origin`），写 2 空格 pretty，读不校验 appId | 9 个（无 `origin`），写紧凑 JSON，读先校验 appId | **10 个 + pretty + 校验** | `origin` 用于清退示例；pretty 与鸿蒙导入器一致；appId 校验是安全边界 |
| D17 | 导入判定 | 只看扩展名 | 扩展名 + 内容嗅探（bento / SQLite / doctype） | **Android** | 下载器改名是常态；只看扩展名会丢 BENTO 格式 |
| D18 | 导入成功后 | 文件留在 `import/`，下次启动重导 | 移到 `import/done/` | **Android** | 避免 `importedAt` 每次启动被刷新、代码指纹抖动 |
| D19 | 描述体积 | 字符数；bento 无 B 分支 | UTF-8 字节数；有 B 分支 | **Android** | 中文字符数会明显小于真实体积；B 分支更准确 |
| D20 | 同步 appId 并集 | 安装 ∪ 有数据 ∪ 远端 | 再加 `apps/` 下的目录 | **Android** | 多恢复一种「远端有代码、本机没装也没数据」的场景，没有副作用 |
| D21 | 空表指纹 | `0\|0` | `\|0` | **`\|0`** | 与 SQL `MAX()` 的 NULL 语义一致；只影响本机账本 |
| D22 | `lsClear` 的条件 | 只清 `_deleted = 0` 的行 | 清全部（含已墓碑） | **鸿蒙** | 给已经墓碑的行再盖新时间戳，会让快照无意义地变化、触发同步 |
| D23 | `infoSync.platform` | 无 | `"android"` | **加 `"platform":"desktop"`** | 应用可据此做平台分支；缺字段不等于 desktop |
| D24 | `diagnostics` 内容 | 4 条 SQLite 探针 | 3 条内存引擎信息 | **鸿蒙的探针** | 桌面用 SQL 引擎，探针要回答「JSON1 在不在」这个真问题 |
| D25 | 内置应用铺装 | 有 `seedBuiltins` | 无 | **v1 不做** | 桌面没有随包应用；`resources/bento/` 只用于运行时更新 |
| D26 | `.capsule` 导出 / STD-001 备份 | 有 | **无** | **鸿蒙 + 标准** | 这两块只有鸿蒙实现，必须按 §9 复刻 |

### 10.2 桌面端的 8 条取舍（一句话版）

1. **错误码跟鸿蒙**（细粒度），`bridge_error` 只做兜底。
2. **行数跟 Android**（真实影响行数），不复制 `changes()`=0。
3. **SQL 引擎跟鸿蒙**，bundled SQLite（JSON1 + `json_patch`）。
4. **五张表跟 Android**，包括 `app_meta` / `sync_state`。
5. **权限默认拒绝跟 Android**，首次使用必须显式授权 `network`。
6. **导入嗅探 / done 目录 / 描述体积跟 Android**。
7. **manifest 十字段 + pretty + appId 校验**（鸿蒙的字段、Android 的校验）。
8. **同步格式跟 `SyncMerge.ts` 逐字节**，这是唯一没有「取舍」余地的部分 —— 另一端只认字节。

### 10.3 截至本文抽取时，脚手架里需要补齐的点

这一小节**不是契约**，只是把「现有 Rust 代码与本文的偏差」列出来，避免实现者以为已经对齐。文件名都是 `D:src-tauri/src/`。

| 位置 | 现状 | 应为 |
|---|---|---|
| `apps.rs:23-44` | `Manifest` 没有 `origin` | 加 `origin: String`，`#[serde(default)]`，并放在结构体最后（序列化顺序与鸿蒙导入器一致） |
| `apps.rs:11-19` | `version` 缺省 `1.0.0`、`format` 缺省 `html` | 与手机端一致：`version` 缺省 `0.0.0`、`format` 缺省 `builtin` |
| `apps.rs:25-43` | `app_id` / `name` 是必填，缺了 `serde_json::from_str` 直接失败，应用从列表消失 | 读不到 `name` 时回退目录名；不要因为 manifest 少一个展示字段就判定应用不存在（手机端是宽容的） |
| `db.rs:144-155` | `set_permission` 把 `reason` 写成 `''` | 写 `describe(permission)`（`network` → `访问网络`，`ai` → `使用 AI 功能`） |
| `docs.rs:find` | 无 `sort` 时没有 `ORDER BY` | 追加 `ORDER BY rowid` |
| `docs.rs:build_where` | `q` 非对象直接报错 | 当作 `1 = 1` |
| `docs.rs:ls_clear` | 没有 `_deleted = 0` 条件 | 加条件 |
| 尚无 | 没有 `assets` / `meta` / `bridge` / 同步 / 导入导出模块 | 按本文实现 |

---

## 11. 桌面端最容易做错的 3 件事

### 11.1 第一名：`canonical()` 的字节

这不是「差不多就行」的序列化，是**跨设备共识**。错一个字节的后果不是崩溃，是每轮同步都判定「内容不同」→ 两台设备轮流上传、互相覆盖、网盘额度被烧光，而且永远收敛不了。

最容易错的三个点，按概率排序：

1. **排序用了 Rust 的 `str::cmp`（UTF-8 字节序）**。集合名、`_id`、meta 键、资产 id 都可能含 emoji。必须 `encode_utf16().cmp()`。反例见 §7.7.7。
2. **转义借了 `serde_json`**。`jstr` 把 BS/FF 写成 `\u0008`/`\u000c`，把 `/` 原样输出，非 ASCII 原样输出；`serde_json` 的选择不同。必须自己实现 §7.7.6 那张表。
3. **`doc` 被 parse 再 stringify**。`doc` 是 `data_json` 的**原文**，必须作为字符串值原样转义嵌入。重新序列化会改变键序/空格/数字写法，直接改变快照字节。

验收方法：用 §7.7.5 的样例做黄金测试；再把同一份 `doc_records` 在手机和桌面上各跑一次 `canonical()`，`cmp` 两个文件。不要只测「JSON 语义相等」——必须测字节。

### 11.2 第二名：桥接的时序与回传

- **方法必须同步返回**。垫片在调用后立刻把 Promise 挂起，等 `__capsuleDeliver`。如果 Rust 侧做成 `async` 命令、返回 Promise，垫片拿到的不是它要的东西，`call()` 里 `fn.call()` 的返回值被忽略，于是它会一直等到超时（30 秒 / 10 分钟）。Tauri 的 `invoke` 是异步的，所以**不能把 `capsuleBridge` 直接映射成 `invoke`**；要在初始化脚本里定义一个同步函数，内部 fire-and-forget 地 `invoke`，Rust 算完后 `eval` 回传。
- **`infoSync` 必须真同步**。它不能走 `invoke`。宿主必须在页面加载前把 `{appId,apiVersion,platform,format,bentoRuntimeSize}` 作为字面量注入，`infoSync` 只做 `JSON.stringify`。
- **回传要转义两层**。信封本身是 JSON 字符串，塞进 `window.__capsuleDeliver(id, json)` 时还要再转义一次。用 `format!("window.__capsuleDeliver({},{})", serde_json::to_string(&id)?, serde_json::to_string(&json)?)`；不要手拼引号。
- **同一应用串行 + 读前 flush**。否则 `insert` 后立刻 `find` 可能查不到，应用会以为写入失败。
- **回调只发给发起它的 WebView**。多窗口时按 label 路由；页面导航/关闭后丢弃，不要发给新页面（新页面的 `pending` 表里没有这个 id，会静默丢弃，但别浪费一次 eval）。
- **不要给回调设短超时**。`fileSave` 要等人操作保存框，10 分钟是垫片的预算；宿主提前超时会制造「文件存了、应用收到失败」——比存失败更糟（`S:75-89` 的注释）。

### 11.3 第三名：origin、CSP 与资产基址

这三样必须一起对，错一个就是「页面能开、但图片全裂 / 应用连不上网 / 应用偷偷联网」：

- **origin 与 CSP 的 `'self'` 必须一致**。用 `lian://<appId>` 就按鸿蒙模板；用 `http://<appId>.lian.localhost` 就按 Android 模板并把 `https://lian.local` 换成实际 origin。CSP 里写错 origin，`script-src 'self'` 会把应用自己的内联脚本之外的东西全挡掉（或反过来，把不该放的放了）。
- **每个 app 一个 host**。鸿蒙是 `lian://<appId>/`，所以应用之间天然不同源；Android 全部共用 `https://lian.local`，只靠垫片覆盖 `localStorage`，`indexedDB`/`caches`/cookie 仍共享。桌面端应跟鸿蒙；如果 Tauri 的自定义协议在某个平台不允许 host 随 app 变，必须用独立的 WebView data directory/partition 补上隔离，并在文档里登记这个偏差。
- **`__capsuleAssetBase` 必须注入**。默认值 `lian://asset/` 只对鸿蒙成立；桌面换了 scheme 而不注入，`assets.getUrl()` 返回的 URL 一定裂图。
- **`network` 默认拒绝**。没授权时 `connect-src 'none'` 必须真的发出去；否则「权限开关」只是 UI 装饰。授权后也只放开 `https: http: wss: ws:`，不要放开 `*`。
- **不要把 Tauri IPC 暴露给应用页面**。应用是 untrusted；它若能调 `invoke`，就能绕过 appId 绑定读写别的应用。应用页面只应有 `capsuleBridge`。

> 荣誉提名：`data_json` 的 `_id` 注入与「保留原文」、`fileSave` 的 64 MiB/base64/取消语义、`.capsule` 的 WAL checkpoint（不做会导出空库但文件合法）。这三个也容易错，但症状更局部、更容易发现。

---

## 附录 A · 错误码总表

`error` 是稳定 ASCII 码；`message` 是中文、可含任意字符。桌面端以鸿蒙的细粒度码为准（§10 D1）。

| error | 触发方法 | 典型 message | 来源 |
|---|---|---|---|
| `collection.insert` | `collectionInsert` | `缺少字符串字段: doc` / `集合名非法…` / `载荷必须是一个 JSON 对象` | `H:bridge/CollectionApi.ets:76` |
| `collection.find` | `collectionFind` | 同上 + `不支持的运算符: $x` / `字段名非法…` | `H:bridge/CollectionApi.ets:129` |
| `collection.findOne` | `collectionFindOne` | 同上 | `H:bridge/CollectionApi.ets:162` |
| `collection.update` | `collectionUpdate` | `缺少字符串字段: patch` / `$in 需要一个数组` / JSON 解析错误 | `H:bridge/CollectionApi.ets:190` |
| `collection.delete` | `collectionDelete` | 同上 | `H:bridge/CollectionApi.ets:213` |
| `collection.count` | `collectionCount` | 同上 | `H:bridge/CollectionApi.ets:240` |
| `assets.add` | `assetAdd` | `扩展名非法: <ext>` / `资产超过 20MB 上限` / `缺少字符串字段: data` | `H:bridge/AssetApi.ets:101` |
| `assets.list` | `assetList` | 载荷解析错误 | `H:bridge/AssetApi.ets:140` |
| `assets.getMeta` | `assetGetMeta` | `缺少字符串字段: id` | `H:bridge/AssetApi.ets:171` |
| `assets.readBytes` | `assetReadBytes` | 同上 + 读文件失败 | `H:bridge/AssetApi.ets:202` |
| `assets.delete` | `assetDelete` | 同上 | `H:bridge/AssetApi.ets:228` |
| `assets.deleteAll` | `assetDeleteAll` | `缺少字符串字段: belongsTo` | `H:bridge/AssetApi.ets:260` |
| `meta.get` | `metaGetAll` | 读 Preferences 失败 | `H:bridge/MetaApi.ets:80` |
| `meta.set` | `metaSet` | `缺少字符串字段: key` | `H:bridge/MetaApi.ets:159` |
| `meta.remove` | `metaRemove` | 同上 | `H:bridge/MetaApi.ets:246` |
| `meta.injectUi` | `metaInjectUi` | `界面内容是空的` / `缺少字符串字段: html` | `H:bridge/MetaApi.ets:191-193, 228` |
| `localStorage.set` | `lsSet` | `缺少字符串字段: key` | `H:bridge/LocalStorageApi.ets:87` |
| `localStorage.removeItem` | `lsRemove` | 同上 | `H:bridge/LocalStorageApi.ets:102` |
| `localStorage.clear` | `lsClear` | 写库失败 | `H:bridge/LocalStorageApi.ets:114` |
| `bad_request` | `fileSave` / `bentoApplyRuntime` | `fileSave 的 payload 解析不了` / `fileSave 没有内容可存` / `这个应用不是 Bento 文档` / `运行时块过大` | `H:bridge/CapsuleBridge.ets:195-241` |
| `update_failed` | `bentoApplyRuntime` | `BentoUpdater` 失败原因 | `H:bridge/CapsuleBridge.ets:245` |
| `bridge_error` | 任意（dispatch 兜底） | 异常 message | `H:bridge/CapsuleBridge.ets:107-108` |
| `not_implemented` | `sync*` / `peerSend` | `<what> 尚未实现（当前版本只提供 collection / assets / meta）` | `H:bridge/CapsuleBridge.ets:422-425` |

---

## 附录 B · 来源索引

| 文件 | 主要覆盖 |
|---|---|
| `H:bridge/CapsuleBridge.ets` | §1 全部：方法表、dispatch、信封、错误码、infoSync、stubs |
| `H:bridge/Payload.ets` | §1.3、§1.6：信封与入参 helper |
| `H:bridge/CollectionApi.ets` | §1.6.1、§4.5：CRUD SQL、软删、行数 |
| `H:bridge/QueryTranslator.ets` | §4 全部：字段正则、运算符、排序、分页 |
| `H:bridge/AssetApi.ets` | §1.6.2、§3.7：资产 |
| `H:bridge/MetaApi.ets` | §1.6.3、§7.9：meta、injectUi |
| `H:bridge/LocalStorageApi.ets` | §1.6.4、§3：LS 镜像 |
| `H:bridge/IdGen.ets` | §3.4、§3.7：id 与时间 |
| `H:db/RdbManager.ets` | §3：DDL、appId/集合名白名单、迁移 |
| `H:db/WriteBatcher.ets` | §1.7、§3.9：事务与行数缺陷 |
| `H:services/AppRegistry.ets` | §5：manifest、目录、seed、remove |
| `H:services/CapsuleImporter.ets` | §8.2、§8.5、§8.7 |
| `H:services/BentoImporter.ets` | §8.3、§8.6 |
| `H:services/HtmlImporter.ets` | §8.4、§8.6 |
| `H:services/CodeIdentity.ts` | §8.5.2、§7.6 |
| `H:services/CapsuleExporter.ets` | §9.1 |
| `H:services/DataExport.ets` | §9.2 |
| `H:services/Permissions.ets` | §3.6、§6.7 |
| `H:services/sync/SyncMerge.ts` | §7.7、§7.8、§7.10 |
| `H:services/sync/SyncEngine.ets` | §7.1-§7.6、§7.11-§7.13 |
| `H:services/sync/LocalStore.ets` | §3.9、§7.3、§7.11 |
| `H:services/sync/SyncConfig.ets` / `SyncState.ets` | §3.3、§7.9、§7.13 |
| `H:services/BentoUpdater.ets` | §1.6.6、infoSync 的 `bentoRuntimeSize` |
| `H:services/FileExporter.ets` | §1.6.5：fileSave、safeName、64MiB |
| `H:web/Csp.ets` | §6.7（鸿蒙） |
| `H:web/LianScheme.ets` / `SchemeRouter.ets` | §6.1-§6.6 |
| `H:web/ShimInjector.ets` | §6.8 |
| `H:pages/AppRunner.ets` | §1.2：注册与回传 |
| `A:web/CapsuleBridge.kt` | §1 的 Android 对照 |
| `A:web/Csp.kt` / `LianWebViewClient.kt` / `ShimInjector.kt` | §6 的 Android 对照 |
| `A:data/DocStore.kt` / `Query.kt` / `AssetStore.kt` | §3、§4 的 Android 对照 |
| `A:data/LianDatabase.kt` | §3.2：五张表 DDL |
| `A:data/Importer.kt` | §8 的 Android 对照 |
| `A:data/AppRegistry.kt` | §5 的 Android 对照 |
| `A:sync/SyncMerge.kt` / `SyncEngine.kt` | §7 的 Android 对照 |
| `S:capsule-shim.js` | §2 全部、§1.4 超时 |
| `DOC:standards/STD-001-backup-format.md` | §9.2 的标准条文 |
| `DOC:standards/implementation.md` | §9.2 的落地与实测文案 |
| `DOC:ARCHITECTURE.md` | §5.2、§5.6 的历史设计 |

---

## 附录 C · ⚠️ 待确认清单

下面这些**没有在现有两套实现里找到确定答案**，写 Rust 前必须逐条定掉。不要用「大概」代替验证。

| # | 问题 | 为什么重要 | 建议的验证方式 |
|---|---|---|---|
| C1 | Tauri 2 的 `register_uri_scheme_protocol("lian", …)` 在 Linux/macOS/Windows 上是否保留 URL 的 host（`lian://<appId>/…`）？Windows 是否强制变成 `http://lian.localhost/…`？ | 决定 origin 隔离与 CSP 串，直接影响 §6.7 / §11.3 | 三个平台各开一个 WebView，打印 `location.origin` 与 `location.host` |
| C2 | WebView 是否采纳自定义协议响应里的 `Content-Security-Policy` 头？ | 不采纳则 CSP 形同虚设 | 在入口响应里故意发 `script-src 'none'`，看内联脚本是否被执行 |
| C3 | 初始化脚本里能否同步拿到 Tauri 的 IPC 通道（`window.__TAURI_INTERNALS__`）？ | 决定 `capsuleBridge` 的同步包装怎么写 | 在 initialization script 里打印 `typeof window.__TAURI_INTERNALS__.invoke` |
| C4 | 应用 WebView 里怎么弹「另存为」对话框（`fileSave`）？`tauri-plugin-dialog` 在主窗口调用时，焦点/父窗口如何指定？ | 保存框弹错窗口，用户会以为没反应 | 从 Rust 侧在应用 WebView 的窗口上调用保存框；三平台各测一次 |
| C5 | 附件字节写入是否要改成「临时文件 + rename」？现有两端都是直接写 | 断电会留半文件；同步三重复核能挡住，但本机读会读到坏图 | 写入 20MB 时 kill 进程，重启后读 `bytes` 是否一致 |
| C6 | `dav.secret` 在桌面上存哪？keychain（macOS Keychain / Windows Credential Manager / libsecret）还是加密文件？ | 明文密码落盘是安全问题 | 定一个跨平台方案；至少不能进日志/快照 |
| C7 | WebDAV 客户端的 etag 语义：坚果云返回的 `getetag` 是否稳定？412 与 409 的区分？ | 决定「稳态零字节」是否成立 | 用真账号跑两轮：第二轮应只发一次 PROPFIND、0 次 PUT |
| C8 | 桌面端是否要支持「本地 `.history/`」？脚手架创建了 `<root>/.history/`，但手机端的历史只在远端 | 多一份本地历史就多一套状态与清理逻辑 | 明确 v1 不写本地历史，目录留空；或删掉创建 |
| C9 | `metaInjectUi` / `bentoApplyRuntime` 改了 `index.html` 却不更新 `manifest.contentHash`，导致同步判定「代码没变」而不上传 | 这是现有两端的**既定行为**，修复会改变跨端指纹；不修则桌面/手机都同步不到运行时更新 | 先按现状复刻；把「更新 contentHash」作为独立变更，三端同时改，并写迁移 |
| C10 | 应用页面里的 `window.capsule` 是否需要 `structuredClone` 之类的额外 polyfill？ | 现有垫片没有；加了会改变应用可见表面 | 不加 |
| C11 | 多窗口：同一应用开两个窗口时，回调 id 是否可能撞车？ | 垫片计数器是每页面独立的，理论上不撞；宿主路由错就会串 | 用固定 label + 每页面 pending 表验证 |
| C12 | `fileSave` 的保存框在用户 10 分钟内不操作时，垫片超时后的迟到写入如何处理？ | 文件可能已写、应用已超时 | 宿主写完后仍回传；垫片忽略迟到结果，但日志要留痕 |

---

## 附录 D · 覆盖清单（自检）

| 类别 | 数量 | 明细 |
|---|---|---|
| 桥接方法 | **29** | §1.5 表 1–29；与 `BRIDGE_SYNC_METHODS` 逐项对应 |
| 垫片可调用入口 | **29** | `diagnostics`、`collection`、collection 6 方法（含 `delete` 别名）、assets 7、meta 4、`file.save`、`native.getInfo`、`ai.generateText`、localStorage 5、`__capsuleDeliver`、`showSaveFilePicker` |
| 垫片只读属性 | **3** | `capsule.apiVersion`、`localStorage.length`、`collection.name` |
| 数据库表 | **5** | `doc_records`、`lian_assets`、`lian_permissions`、`app_meta`、`sync_state` |
| 索引 | **3** | `idx_doc_scope`、`idx_doc_scope_live`、`idx_asset_belongs` |
| manifest 字段 | **10** | §5.3 |
| 查询运算符 | **7 + 2** | `$gt/$gte/$lt/$lte/$ne/$in/$contains` + `$and/$or` |
| 导入格式 | **3** | `.capsule`、`.bento.html`、`.html` |
| 导出格式 | **2** | `.capsule`、STD-001 JSON |
| 同步远端路径 | **4 + 1** | `data/`、`apps/`、`assets/`、`.history/` + `lian-sync.json` |
| CSP 指令 | **12** | §6.7 |

---

## 附录 E · 宿主 UI 命令（Svelte 侧已存在；不是应用 API）

`D:src/lib/api.ts` 已经定义了首页/导入/权限界面要调的 7 个 Tauri 命令。它们属于**宿主 UI**，与应用页面看到的 `capsuleBridge` 是两套东西：**绝对不要**把 `invoke` 暴露给应用 WebView（应用只能看到 `capsuleBridge`）。

| 命令 | 入参 | 返回 | 语义 |
|---|---|---|---|
| `list_apps` | — | `AppEntry[]` | 扫 `apps/`，每个 manifest 摊平 + 该应用已授予的权限名数组。排序：`importedAt` 降序、同刻按 `name` 升序（`D:src-tauri/src/apps.rs:98-117`） |
| `import_file` | `{path: string}` | `AppEntry` | 按 §8.1 判定并导入；返回导入后的应用 |
| `open_app` | `{appId: string}` | `void` | 为这个 appId 创建/复用应用 WebView，绑定窗口 label；入口 URL 与垫片注入见 §6 |
| `remove_app` | `{appId: string}` | `void` | 只删 `apps/<appId>/`，数据与资产保留（§5.5） |
| `rename_app` | `{appId: string, name: string}` | `void` | 只改 manifest 的 `name`；**不改 appId、不改目录名、不改 contentHash**（名字不是内容） |
| `set_permission` | `{appId, permission, granted}` | `void` | 写 `lian_permissions`，`asked_at = nowIso()`，`reason` 用 `describePermission`；这是唯一能改 `granted` 的入口 |
| `app_diagnostics` | `{appId: string}` | `string` | 返回 §1.6.8 的 `data` JSON 文本（或人读报告） |

`AppEntry` 的字段（`D:src/lib/api.ts:6-19`）：`appId, name, version, description, format, entry, importedAt, contentHash, permissions`。`format` 是 §5.3 的四个字符串。

`rename_app` 的边界：`name` 只影响显示和 `fileSave` 的占位名替换；manifest 里 `appId` 与目录名不动，否则会变成「换了个应用」——数据、同步账本、备份里的 appId 全部对不上。

---

*本文只描述契约，不修改任何现有实现。发现与实现不一致时，以本文的「来源」列为准回源核对；如果来源本身有歧义，记进附录 C，不要猜。*

