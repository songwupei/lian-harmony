# 实现记录：与设计文档的偏离

本仓有两份设计文档：`ds.md`（早期子集）和从 DeepSeek 分享链接取回的
`ARCHITECTURE.md`（A→GG 收敛稿，全文在 `docs/ARCHITECTURE.md`）。两份在若干处
互相矛盾，本文记录**代码实际怎么做的、以及为什么**。两份原文档都不修改。

---

## 一、承重墙：三条假设 —— 已在真机验证通过

整个方案建立在三条 SDK 里查不到答案的假设上。**任一条不成立就要改设计**。

**验证环境**：华为 ALN-AL10（Mate 60 Pro），系统 API 26，签名 debug 包。

| # | 假设 | 结论 | 证据 |
|---|---|---|---|
| 1 | `customizeSchemes` + `onInterceptRequest` 能服务 `lian://`，且绝对路径能解析 | ✅ **成立** | `customizeSchemes 成功: lian://`；`/v1/design-system.css` 正常加载（样式生效）。这个绝对路径在 `file://` 下必然 404 —— 现有 `电梯小司机.capsule` 的 HTML 用的就是它，所以 D1 不只是"更好"，是必需 |
| 2 | **HarmonyOS 的 SQLite 编入了 JSON1 扩展** | ✅ **成立** | 自检面板：`json_extract: ok(1)` / `json 类型保真: ok` / `json_patch: ok` / `changes(): ok`。D2 的泛型表方案成立 |
| 3 | 桥接对象能被注入并在页面首行可用 | ⚠️ **成立，但机制与文档描述完全不同** | 同步方法可靠送达；`asyncMethodList` **完全不可用**——见第二节 |

第 2 条原本最危险：JSON1 是编译期开关，SDK 的 `.d.ts` 里查不到任何痕迹。
现在确认存在，`{priority: {$gte: 3}}` 这类查询可以走类型正确的原生比较。

**附带结论**：`tools/verify-sql-design.mjs` 用 Node 内置 SQLite 跑的那 35 项断言，
预测的行为与真机**完全一致**（包括那个字符串被数值比较命中的反直觉行为）。
这个脚本可以继续当作真机行为的前哨。

---

## 一之二、真机上撞到的三个问题

这三个都是 SDK 文档里查不到、只有装机跑起来才暴露的。

### 1. ⚠️ `asyncMethodList` 在这台设备上不作数

**症状**：按文档 §3.2 把方法声明成 `async xxx(): Promise<string>` 并登记进
`asyncMethodList`，JS 侧 `window.capsuleBridge` 上 20 个方法**全部存在、
`typeof` 全是 `function`**，但一调用就报
`native proxy object not found, name:capsuleBridge`，且返回 `null`。

**定位过程**：这个报错极具误导性——我照着它改了三轮（去掉 `as Object` 强转、
改用 `registerJavaScriptProxy`、换成"先注册再加载"的时序），全都没用。
最后靠一个**最小对照实验**才把变量分离出来：同一个对象、同一个注册时机、
同一个页面，只放两个方法——

```
ping()       → 'pong' (typeof=string)   ← 同步：值正确送达
pingAsync()  → 0      (typeof=number)   ← 异步：Promise 被丢弃，返回了数字 0
```

结论：`native proxy object not found` 是**噪音**，同步调用成功时它照样打印；
真正的差异在同步/异步。ArkWeb 在这个版本上对 `asyncMethodList` 的处理是
"同步调用 + 返回状态码"，方法声明的 `Promise` 和它的结果都被丢弃。
SDK 里对此只有一句 "The async method of the application side JavaScript
object participating in the registration."，没有任何返回值语义的说明。

**解法**：不再依赖这个机制。所有桥接方法改成**同步签名**
（`(payloadJson, callbackId) => void`），调用的瞬间返回，结果算完再通过
`controller.runJavaScript` 调用页面的 `window.__capsuleDeliver(id, json)` 送回。
JS 侧用一个 pending 表把回调 ID 对回 Promise。见 `CapsuleBridge.dispatch()`
和垫片里的 `call()`。

**代价**：结果多走一趟 JS 字符串，大数据量（几千条记录）会有序列化开销；
加了 30 秒超时兜底。**收益**：只依赖 `methodList` + `runJavaScript` 两条实测
可靠的路径，少一类"登记错列表就静默失效"的坑。

### 2. ⚠️ JS 对话框不接管就被静默丢弃

**症状**：应用调 `confirm()`，对话框根本不出现，且直接返回 `false`。
真机上表现为用户点"删除"毫无反应。

**原因**：ArkWeb 的 `onAlert` / `onConfirm` / `onPrompt` 三个回调不注册时，
`alert`/`confirm`/`prompt` 被静默抑制，不弹任何东西。

**解法**：在 `AppRunner` 里全部接管，用 `promptAction.showDialog` 渲染成
风格一致的 ArkUI 原生弹窗，再把结果回给 `JsResult` 的
`handleConfirm()` / `handleCancel()`。回调返回 `true` 表示"应用自己处理了，
不要走默认对话框"。

`prompt` 的输入框暂未实现，**明确按"取消"处理而不是返回空串** ——
返回空串会让应用以为用户提交了空值，比"用户取消"更糟。

**遗留**：这是容器级的职责，不只影响示例应用。§11.4 要求"删除记录要二次确认"，
现在容器能正确承载这个确认框了，但容器自己还不提供统一的确认组件给应用用。

### 3. `Web` 的 `src` 是数据绑定，会和 `loadUrl` 打架

**症状**：按官方建议的"先 `about:blank`、在 `onControllerAttached` 里注册代理、
再 `loadUrl` 真实地址"写，页面一片空白。日志里能看到：

```
LoadUrl url:lian://com***          ← loadUrl 成功，HTML 已送出
NWEB_STRING_TYPE response_length=10049
LoadUrl url:about:blank            ← 同一毫秒，把页面顶掉了
```

**原因**：ArkUI 在组件绑定时会把 `src` 值再应用一次，这一下发生在 `loadUrl`
**之后**。所以 `src` 是 `about:blank` 就必然把页面顶回去。

**解法**：让 `src` 和目标地址一致（直接用真实地址），注册完成后调一次
`loadUrl` 强制重新加载，让注册对"下一次加载"生效。`src` 的再应用此时
指向同一地址，无害。

**代价**：页面会多加载一次（能看到一个短暂的闪烁）。彻底避免需要 ArkUI
提供不绑定 src 的用法，或者 ArkWeb 让注册能作用于当前加载。

---

## 二、逐条偏离

### D1 用自定义 scheme 代替 `file://`

- **文档**：`ARCHITECTURE.md` §3.1 —— `file://` 加载 + `fileAccess(true)`
- **实际**：注册 `lian://`（`isStandard: true`），由 `onInterceptRequest` 接管

**为什么必须改**：§2.1 要求应用引用 `<link rel="stylesheet" href="/v1/design-system.css">`。
这是**根绝对路径**，在 `file://` 下会解析到文件系统根，必然 404。
这不是理论问题 —— 现有的 `电梯小司机.capsule` 里的 `app_ui.html` 用的就是这个路径。

顺带解决的另外两件事：
- `fileAccess(true)` 时，应用能用 `../../assets/{别的appId}/` 读到别的应用的文件。
  §6.4 花了整节讲应用间隔离，但文件系统这层是敞开的
- `assets.getUrl()` 返回的 `file://` URL 能不能被 `<img>` 加载不确定

路由表见 `web/SchemeRouter.ets`。安全边界是 `safeJoin()`：任何 `..`、反斜杠、
NUL 一律判死，且 **host 必须等于当前 appId**（不认 URL 里的 host）。

### D2 泛型表 + `json_extract` 代替动态建列

- **文档**：`ARCHITECTURE.md` §3.3 —— 首次 insert 时 `CREATE TABLE`，新字段 `ALTER TABLE ADD COLUMN`
- **实际**：固定 schema + `json_extract(data_json, '$.field')`

**为什么必须改**：动态建列的类型只能靠首次插入的值推断。一旦某列被推成 `TEXT`，
`{priority: {$gte: 3}}` 翻成 `priority >= 3` 时，SQLite 的 `INTEGER < TEXT`
排序规则会让它**恒为真** —— 不报错，静默返回全表。这是正确性问题，不是性能问题。

**后来又被 .capsule 印证**：`电梯小司机.capsule` 里的 `doc_records` 表就是这样：

```sql
CREATE TABLE doc_records (
    collection TEXT NOT NULL, _id TEXT NOT NULL, data_json TEXT NOT NULL,
    PRIMARY KEY (collection, _id)
) STRICT;
```

一张表 + JSON 文档列。这是被真实数据验证过的设计。

### D3 单表 `doc_records` 代替每集合一张表

- **初版实现**：每集合一张表，表名 `{appId}__{collection}`（照 §3.3 的例子）
- **实际**：一张 `doc_records` 表，`PRIMARY KEY (app_id, collection, _id)`

**为什么改**：
1. **完全没有动态 DDL**。原方案要在首次 insert 时建表，还要缓存"哪些表已存在"
2. **和 .capsule 格式对齐** —— 导入时可以整行搬
3. **集合可枚举** —— `SELECT DISTINCT collection` 就够了

代价是所有集合共享一张表，所以 `(app_id, collection)` 上的索引是必须的。

> 注：文档用短名做前缀（`elevator__state`），初版实现改用完整 appId。
> 单表方案下这个问题消失了 —— `app_id` 是独立列，不再需要拼进表名。

### D4 软删除 + 自动过滤

- **文档**：§3.3 建了 `_deleted INTEGER DEFAULT 0`，但 §3.5 的查询翻译和
  §2.3 的 API 全程没提它 —— 文档里两种读法都成立
- **实际**：`delete()` 置 `_deleted = 1`；`find`/`findOne`/`count` 自动加
  `_deleted = 0`；传 `{includeDeleted: true}` 绕过

**为什么**：误删可恢复；更重要的是同步 —— 设备 A 删除后，如果记录直接消失，
另一端下次上传会让它"复活"。删除必须是一个可传播的事件。

### D5 垫片在响应体里注入，不用 `onPageEnd`

- **文档**：§12.2 / §7.2 —— `Web.onPageEnd` → 创建 Bridge → `registerJavaScriptProxy`
- **实际**：`.javaScriptProxy()` 挂在 Web 组件声明期；垫片由 `ShimInjector`
  插进入口 HTML 的响应体

**为什么必须改**：`registerJavaScriptProxy` 要等下次 `refresh()` 才对页面可见，
而应用的业务脚本是内联在 HTML 里的，`onPageEnd` 之前早就跑完了。结果是
应用第一行 `window.capsule.collection(...)` 必然拿到 `undefined`。

在响应体里插 `<script src>` 是唯一能**保证**垫片先执行的位置。

### D6 `asyncMethodList` 是必须的

- **文档**：§3.2 只说"异步方法返回 Promise"
- **实际**：所有桥接方法登记进 `.javaScriptProxy()` 的 `asyncMethodList`

**为什么**：不登记的话 JS 侧拿到的是同步 stub，`await` 得到 `undefined` 且不报错。
垫片里还额外用 `Promise.resolve()` 包了一层，两种返回形式都能走通。

### D7 桥接载荷：业务数据不解析

- **文档**：§3.2 "参数和返回值都是基础类型（复杂结构用 JSON 字符串传递）"
- **实际**：信封是 JSON，但 `doc` / `patch` 是以**已序列化的 JSON 文本**放在信封里的

```js
// 垫片发出去的
{ c: 'items', doc: '{"title":"..."}' }
```

这样 ArkTS 只解析信封本身，业务数据自始至终是一段字符串，不经过 parse/stringify。
`find` 返回时也是 `'[' + docs.join(',') + ']'` 直接拼 —— 一次深拷贝都不做。

### D8 `_id` 同时存在列和文档里

`_id` 是主键列，但 §4.1 的用法 `books.findOne({_id: id})` 要求记录能直接读
`record._id`。所以：

- **查询走列** —— `QueryTranslator` 认出 `_id`/`_created_at`/`_updated_at`/`_deleted`
  四个保留字段，直接用列名而不是 `json_extract`，`_id` 因此走主键索引
- **取值走文档** —— 插入时把 `_id` 拼进 `data_json`

时间戳只存在列里，不重复进文档（避免 update 时两边不一致）。这是刻意的取舍。

---

## 三、文档没写、实现时才暴露的问题

这些在 `ds.md` / `ARCHITECTURE.md` 里都找不到答案，是写代码时才撞上的。

### 1. `assets.add({belongsTo, file})` 的传输方式

`registerJavaScriptProxy` 的参数只支持基础类型，**传不了 Blob/ArrayBuffer**。
§4.1 的签名 `add({belongsTo, file})` 没法直接实现。

**当前做法**：垫片用 `FileReader.readAsDataURL` 把 File 读成 base64 再递过去。
代价是 **33% 体积膨胀**，所以设了 20MB 单文件上限。

> 更好的做法（未实现）：应用先用 `assets.add` 拿到一个 ID 和上传地址，
> 再通过 `lian://asset/{id}` 反向 PUT。但 ArkWeb 的拦截器只能响应请求、
> 不能收请求体，这条路需要在垫片里另开一条通道。

### 2. `update()` 的合并语义

文档只写了 `update({_id}, {status:'在读'})`，没定义是**合并**还是**替换**。

**当前做法**：用 SQLite 的 `json_patch`（RFC 7396 递归合并）。
坑：RFC 7396 里 `null` 表示"删除该字段"，所以**没法用 `{field: null}` 把字段置空**。
要清空得用空字符串或显式传 `{"field": null}` 再自行处理。

### 3. ⚠️ `$gt` / `$gte` / `$lt` / `$lte` 会把字符串值一起捞进来

**这是本项目目前最危险的一个行为**，由 `tools/verify-sql-design.mjs` 第 2 节钉住。

同一字段先插 `{priority: 3}` 再插 `{priority: "高"}`，两者在表里共存不互转
（这是 D2 的目的，也是对的）。但此时：

```js
items.find({ priority: { $gte: 4 } })
// → 返回 priority 是数字且 ≥4 的，**外加所有 priority 是字符串的**
```

**为什么**：SQLite 的类型序是 `NULL < 数字 < TEXT < BLOB`，而 `json_extract()`
的返回值**没有列亲和性**（它不是列，是函数结果）。所以比较退化成按存储类别排序，
`'高' >= 4` 判定为**真**。

**为什么文档里没这个问题**：文档 §3.3 的动态列方案里，`priority` 是一张真实
带类型的列，列亲和性会让比较走数值语义。D2 换成泛型表后，这个隐式的类型约束
消失了 —— 这是换方案时被带走的、不显眼的代价。

**这不是实现 bug**，是 SQLite 的既定语义。但它反直觉，且会静默多返回数据。

**两条出路**：

1. **应用侧**：保证参与比较的字段类型单一。这是最简单也最该做的
2. **翻译器侧**：数值比较时自动加类型守卫（`verify-sql-design.mjs` 第 9 节
   有可抄的写法）。代价是 `typeof()` 逐行计算，用不上普通索引 ——
   除非配套建一条带同样限定的表达式索引

> **待决策**：是否把类型守卫下沉成 `$gte` 等的默认行为。
> 倾向做 —— 它恢复的是文档原本就假定的语义；但会改变所有已有查询的结果集，
> 所以留给你拍板。

### 4. 资产文件与元数据不是原子操作

`assets.add` 先写文件再写表。中途失败会留下孤儿文件（元数据缺失）。
`deleteAll` 反过来，先删文件再删行 —— 失败时留孤儿文件而不是悬空元数据，
因为后者会让应用看到一个指向不存在文件的 URL。

### 5. `unzip` 能力：`.lian` 是按条目打包的，但 SDK 只能整包解

后续阶段的问题，先记下。见第四节。

---

## 四、后续阶段的已知阻断点

这三条是探索 SDK 时发现的，**不在本次范围**，但会影响同步层和市场模块的设计，
需要重新讨论：

### 1. `@ohos.net.http` 发不出 WebDAV 请求

`RequestMethod` 是封闭枚举，只有 `OPTIONS / GET / HEAD / POST / PUT / DELETE /
TRACE / CONNECT` —— **没有 PROPFIND，也没有 MKCOL**，且没有字符串重载。

文档 §5.2 的坚果云同步、§4.2 的 `WebDavTransport` 整体建立在这个假设上。

可能的出路（都不轻松）：
- 用 `@ohos.net.socket` 自己构造 HTTP 报文
- 把 WebDAV 下沉到 Web 层，用 H5 的 `fetch`（fetch 支持任意方法）
- 换一个不需要 PROPFIND 的同步后端

### 2. `@ohos.zlib` 没有 ZIP 条目级 API

只有整文件的 `compressFile` / `decompressFile` / `compressFiles`，
没有遍历 ZIP entry、按条目读取的接口。

§5.5 的 CAS 增量更新需要按条目挑选下载，§8.2 的安装需要解压特定文件。
目前只能整包解开再读文件。

### 3. cryptoFramework 的算法名字符串无法从 SDK 证实

`@ohos.security.cryptoFramework.d.ts` 里**完全没有算法字符串的枚举** ——
全文搜不到 `sha`，`Ed25519` 只以密钥规格（`ED25519PriKeySpec`）的形式存在。
所以 `createSign("Ed25519")`、`createMd("SHA256")`、`createKdf("PBKDF2|SHA256")`
能否用必须实测。

HUKS 侧有明确常量可作备选：`HUKS_ALG_ED25519 = 102`、
`HUKS_ALG_PBKDF2 = 52`、`HUKS_DIGEST_SHA256 = 12`。

---

## 五、两代应用模型

`电梯小司机.capsule` 揭示了一件文档里没写的事：**现有应用不用 `window.capsule`**。

```js
// app_ui.html 里实际是这么写的
localStorage.setItem(STORAGE_KEY, JSON.stringify({ maxFloor, elevatorFloor, ... }))
```

桌面版 Capsule 是把 localStorage 的内容镜像进 `doc_storage` 表的
（`elevator_game_v2` 那条就是）。

所以存在两代模型，目前**只实现了新的那一代**：

| | 老模型 | 新模型 |
|---|---|---|
| 应用怎么写 | `localStorage.setItem` | `capsule.collection('items').insert()` |
| 落到哪 | `doc_storage`（待实现） | `doc_records` ✅ |
| 能力 | 只能整块存取 | 有查询、软删、资产、meta |
| 现有应用 | 电梯小司机 | — |

**已决定两代都支持**，localStorage 镜像的落点已经预留好了 ——
`ShimInjector` 注入垫片的位置，正好是拦截 `localStorage` 的唯一入口。
待办见第六节。

---

## 六、待办

### 真机验收结果（华为 ALN-AL10 / API 26）

| 验收项 | 结果 |
|---|---|
| 打开奁 → 看到内置示例 → 点击进入 | ✅ |
| `/v1/design-system.css` 生效（样式正确渲染） | ✅ |
| 增删改查 | ✅ |
| 杀进程重开数据仍在 | ✅ `_id` 一致（`muv27nc1_02jz5r` 等） |
| 软删除：删除后重启依然不出现 | ✅ |
| `{priority:{$gte:3}}` 在混合类型字段上的行为 | ✅ 与桌面 SQLite 预测一致（字符串被命中） |
| JSON1 扩展可用 | ✅ 四项自检全过 |
| WriteBatcher 批量合并 | ⏳ 未单独验证（需要埋点统计事务次数） |
| 应用隔离（跨 appId 请求被拒） | ⏳ 未单独验证 |

### 按优先级排的后续

> **最新的进度和中断点见 `HANDOFF.md`** —— 那里有恢复工作的完整步骤。

1. **`.capsule` 导入** —— 代码写完但运行时报 `14800030 Unable to open the
   database file`，调试中断在这里。详见 `HANDOFF.md` 第三节
2. **资产 API 真机验证** —— `assets.add/list/delete` 完全没测过，
   base64 传输路径和 `lian://asset/` 渲染都需要实测
3. **`WriteBatcher` 的合并效果埋点** —— `batchCount` 已经有了，缺一个
   自动化的快速连点测试
4. **应用隔离验证** —— 让示例请求 `lian://com.other.app/secret.txt`，应被拒
5. **`prompt()` 的输入框** —— 目前按"取消"处理（比返回空串安全）
6. **文件选择器** —— 让用户能直接从手机里挑 `.capsule`。也是导入的正式 UX：
   `hdc` 以 shell 身份运行不能写沙箱，所以调试期只能用 `rawfile/samples/`
7. **`.bento.html` 的处理** —— 它是自包含的（外壳 HTML + deflate+base86 压缩的
   运行时 + `type="application/bento+json"` 的文档数据），零容器依赖。
   属于简的范畴，奁这边只需要能当普通 HTML 文件打开
8. **权限模型** —— `.capsule` 里有 `app_permissions(permission, reason)` 表，
   文档里完全没有对应的设计
9. **同步层** —— 先解决第四节的三个阻断点再动手
