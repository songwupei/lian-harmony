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

### 3. `getRdbStore` 的 `customDir` 不是相对 `databaseDir`

**症状**：用 `{name: 'x.db', customDir: 'sub'}` 打开一个已经写在
`<databaseDir>/sub/x.db` 的 SQLite 文件，**不报错**，但库里一张表都没有
（`SELECT name FROM sqlite_master` 返回空）。

**原因**：RDB 会在 `databaseDir` 下面**再套一层 `rdb/`** 才放库文件。实测：
`context.databaseDir` 返回 `.../database/entry`，而主库 `lian.db` 实际在
`.../database/entry/**rdb**/lian.db`。所以照文档把文件写到
`<databaseDir>/<customDir>/` 会放错地方，RDB 在它自己的位置新建一个空库。

**危险性**：它**不报错**。表现是"文件明明写对了、也能打开、就是读不到数据"，
非常容易误判成文件损坏或权限问题。定位靠的是把
`SELECT name FROM sqlite_master` 打出来 —— 看到的是我们自己的表还是空列表，
一眼就能分辨。

**解法**：不写死 `rdb` 这个名字，用应用主库自己在哪来判断：

```ts
private rdbRoot(): string {
  const base = this.context.databaseDir;
  if (fs.accessSync(`${base}/rdb/${DB_NAME}`)) return `${base}/rdb`;
  if (fs.accessSync(`${base}/${DB_NAME}`)) return base;
  return `${base}/rdb`;   // 兜底
}
```

换版本、换设备导致布局变化时，这个判断会跟着走。

### 4. ⚠️ 导入器每次启动重灌种子，把用户数据冲掉

**症状**：电梯游戏玩到 78 分、6 枚徽章，杀进程重开后**回到导入那一刻的存档**
（71 分、5 枚徽章）。而且完全看不出是哪一层的问题 —— 桥接调用日志正常
（`OnInvokeMethod: method name: lsSet`）、没有落盘失败、数据也确实写进去了。

**原因**：纯粹的**我自己的设计错误**。`CapsuleImporter` 每次启动都会重新导入
随包示例，并把 `doc_storage` 重灌进 localStorage。我甚至把这个错误假设写进了
注释：「对示例应用来说这是期望行为（它们的数据本来就是种子数据）」
—— 对你的真实游戏进度来说完全不是。

**`doc_storage` 是应用已经保存的数据，不是"种子"。** 这个区别是整个 bug 的核心。

**解法**：按文档 §7.1 的「代码与数据分离」——代码随版本更新（重铺 `apps/`），
数据只在应用**第一次出现**时灌入，之后归应用自己管。判断依据是
`apps/{appId}/manifest.json` 是否存在，必须在写 manifest **之前**判断。

**验证**：修复后重启，日志变成 `更新已有应用 ... (保留用户数据)`，
游戏状态从 71 分前进到 78 分而不是回退。

### 5. `Web` 的 `src` 是数据绑定，会和 `loadUrl` 打架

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

## 四之二、`.bento.html` 不需要特殊处理（已真机验证）

文档把 `.bento.html` 划给"简"，容易读成"奁不用管它"。实际上**奁直接把它当
应用导入就能跑**，一行适配代码都不需要。

### 为什么

实测三份 bento 文档的属性：

| 检查项 | 结果 |
|---|---|
| CSP | 无 |
| 外部引用（`http`、`//`、绝对路径） | **一个都没有** |
| `localStorage` / `sessionStorage` | **0 次** |
| `fetch` / `XMLHttpRequest` | **0 次** |

它是完全自包含的：一个 `<script type="application/bento+json">` 装文档数据，
两个 `type="bento/deflate-b86"` 装压缩过的运行时和样式。**没有状态要迁移，
没有接口要提供，没有资源要代理** —— 它本来就是一个能独立跑的浏览器文档。

这和 `.capsule` 形成对照：那个是"代码 + 数据"两层（`app_ui` + `doc_storage`），
导入时要拆开、要把数据搬进 localStorage 镜像。bento 只有一层。

### 实现（`BentoImporter.ets`）

和 `.capsule` 导入共用入口：

1. 读 HTML 文本
2. 从 `<script id="bento-doc">` 的**文档数据**里取标题
3. `appId = bento.app-<title 的 djb2>`，写 `index.html` + `manifest.json`
4. 没有第 4 步 —— 没有数据要灌

**注意标题不能读 `<title>`**：bento-slides 生成器把它固定写成 `bento/slides`，
是占位值，读出来所有文档同名。真正的标题在文档数据的顶层 `title` 字段里。
只解析开头 4KB 做正则，不整个 parse（文档数据含全部幻灯片和资源，几百 KB）。

### 真机结果

```
BentoImporter: 已导入 随包示例 lesson2.bento.html → bento.app-6b3b5ff3 (1093048 字节)
```

打开后**连它自带的编辑器运行时一起渲染出来**：`v1.2.6` 工具栏、幻灯片封面
（「认识田字格」+ 田字格插图）、「幻灯片放映」按钮、25% 缩放控件全部正常。
那 648KB 的 `deflate-b86` 运行时在 `lian://` 页面里正常解码执行。

### 遗留：导出/下载路径没接

bento 工具栏上的"保存"大概率触发浏览器下载。**ArkWeb 的下载需要显式接管**
（`onDownloadStart`），现在没做 —— 用户点保存会没有任何反应。

这不只影响 bento：任何要导出文件的应用都会撞上。属于容器该提供的能力，
已列入待办。

### 那"简"还要不要做

要，但职责变了。奁已经能**阅读/放映** bento 文档；简该提供的是**编辑与打包**
——改内容、重新生成 `.bento.html`。两条路不冲突。

---

## 四之三、ArkTS 上反复踩到的坑

### 1. 字段和方法不能重名（踩了三次）

```ts
class Foo {
  private bar: X | null = null;   // 字段
  bar(): X { ... }                 // ← 编译报 Duplicate identifier
}
```

ArkTS 不区分字段和方法的命名空间。**报错信息还很容易误导**：它先在类里报
`Duplicate identifier`，然后**在调用点**报 `Cannot invoke an object which is
possibly 'null'` —— 看起来像空指针问题，实际是名字撞了，方法被解析成了字段。

这个项目里踩到的三次：
- `LianHost.context()` ↔ `private context`
- `LianHost.bentoImporter()` ↔ `private bentoImporter`
- `LianHost.bentoUpdater()` ↔ `private bentoUpdater`

**规避方式**：`LianHost` 里所有 getter 方法的字段名都去掉 `er` 后缀
（`importer`/`bento`/`bentoUpdate`/`opener`），和同名的 getter 拉开距离。

### 1.5 项目外的 HAR：编译通过但**装机即闪退**

共享 HAR 放在应用工程目录之外（`shared/lian-sync`，符合文档 §11 的布局）时，
有三个坑串联，而且**前两个在编译期完全看不出来**：

**坑一：不声明成模块 → 记录名用错前缀**

只在 `entry/oh-package.json5` 里加 `file:` 依赖是不够的。hvigor 会把 HAR 的
源码当外部代码编进 `modules.abc`，但记录名用的是**应用项目名**而不是 HAR 包名：

```
abc 里实际是:  lian/ets/index          ← lian 是 apps/lian 项目名
代码里 import:  from 'lian-sync'         → 编译成 lian-sync/ets/index
装机运行:       cannot find record 'com.songwupei.lian/entry@lian/ets/index'
                → Kill Reason: Js Error → 闪退
```

**解法**：在应用根的 `build-profile.json5` 的 `modules` 里显式声明这个 HAR。

**坑二：模块名不能有连字符**

声明成模块之后，`module.json5` 的 schema 校验会拦下 `lian-sync`：

```
instancePath: 'module.name',
pattern: '^[a-zA-Z][0-9a-zA-Z_.]*$'      ← 连字符不在允许集里
```

所以模块名、包名、依赖键、代码里的 import **全部**要改成 `lianSync`。

**坑三：HAR 入口的位置**

入口文件放在 HAR 根目录（DevEco 默认布局）时，ArkTS 编译器会把 HAR 内部的
相对导入判成"跨模块"，报一堆 `Cannot import files outside of the current
module`。把入口挪进 `src/main/ets/index.ets` 并在 `oh-package.json5` 的
`main` 里指过去就好了。

**这一串的教训**：跨工程共享代码在这个工具链上不是"配个路径就行"。
三个坑里有两个只在运行时暴露，而且报错信息（`cannot find record`）不指向
任何一条真正的原因。

### 2. `$r()` 在页面里才能用，返回类型是 `Resource` 不是 `string`

颜色 token 从字面量改成资源引用（为了跟随系统深浅色）之后，所有接收它的
函数签名都得从 `string` 改成 `Resource`。静态字段初始化里用 `$r()` 是合法的。

### 3. `@Builder` 返回 void，不能链式调用

```ts
this.badge(format).margin({ left: 12 })   // ✗ Property 'margin' does not exist on type 'void'
Row() { this.badge(format) }.margin({...}) // ✓ 包一层
```

### 4. `throw` 只接受 `Error`（`arkts-limited-throw`）

```ts
catch (err) {
  throw err;                                  // ✗ arkts-limited-throw
  throw err instanceof Error ? err as Error   // ✓
    : new Error(describe(err as Object));
}
```

在错误重试那类"判断一下要不要抛出去"的代码里很容易撞上。注意 `DavError`
是 `Error` 的子类，所以正常情况原样抛出去，`cause` 不会丢。

### 5. hilog 缓冲区**极小**，抓日志要用实时流

ArkWeb 一个组件就能刷出 4 万行/分钟。用 `hilog -x | grep` 事后捞，自己那几行
**早被冲掉了** —— 现象是"代码明明执行了但日志里什么都没有"，很容易误判成
代码没跑到。正确姿势是开一条流再触发：

```bash
hdc shell hilog > /tmp/hilog.log 2>&1 &     # 先开流
HPID=$!
hdc shell "aa force-stop <bundle>; sleep 1; aa start -a EntryAbility -b <bundle>"
sleep 50
kill $HPID
grep "A00000/com.songwupei.lian/EntryAbility" /tmp/hilog.log
```

顺带：`strings` 只认 ASCII，**中文日志在 `modules.abc` 里搜不到**。
要用 `grep -a -- "中文"` 直接搜字节。这一条在"确认新代码到底进没进包"时很有用。

### 6. 异步函数里"成功路径只有一行末尾日志" = 出问题就抓瞎

`runReplacementTest()` 在成功路径上的第一行日志排在 `await update()` **之后**。
它一旦卡住，表现是**整个进程一行输出都没有**，看起来像函数根本没被调用。
排查花了两个编译周期。**长流程的关键节点前后都要打点**，不要只打结果。

### 7. 桥接的返回值**必须**裹 `{ok:true, data}` 信封，裸对象会被判成失败

```ts
// ✗ 垫片只认 {ok:true,...}，裸对象 → "桥接拒绝了这次调用"
return JSON.stringify({ saved: true, name: 'x', size: 1 });

// ✓
return ok(JSON.stringify({ saved: true, name: 'x', size: 1 }));
```

这个坑的**症状极具误导性**：导出文件**真的写出去了**，在文件管理器里能看到，
但应用收到的是 error，于是它认为自己没保存成功，"未保存"标记一直挂着。
**存了却告诉应用没存，比存失败还糟** —— 用户会以为没存上，再存一遍。

其他方法都经由 `<X>Api` 类返回信封，所以没暴露过；只有新写的这个绕过了。
`Payload.ets` 里的 `ok()` / `fail()` 就是干这个的，**新加桥接方法时务必用它**。

### 8. 桥接的默认超时对"要人来操作"的调用是错的

垫片默认 30 秒不返回就报超时。文件保存要弹系统保存框 —— 用户得翻文件树、
可能改名字、撞上同名文件还得确认替换。真机实测一次用了 **66 秒**。

超时之后的表现和第 7 条一样：文件存了，应用以为失败，黄点不消失。

修法是给 `call()` 加一个 `timeoutMs`，保存这类调用走 `HUMAN_TIMEOUT_MS`
（10 分钟兜底）。**判据是"这次调用要不要等真人"**，不是操作重不重 ——
一个 700KB 的下载不需要等人，但一个 100 字节的保存需要。

### 9. `onDownloadStart` **不能**接管下载，得用 `WebDownloadDelegate`

两个名字很像，责任完全不同，而且**猜错的那个正好是没用的那个**：

```ts
// 组件层 web.d.ts —— 只是通知，返回 void，没法取消
onDownloadStart(callback: Callback<OnDownloadStartEvent>): WebAttribute;

// webview 层 —— 这才是接管点
controller.setDownloadDelegate(delegate: webview.WebDownloadDelegate);
```

还有一个能在 SDK 里查半天的地方：`onDownloadStart` 不在
`@ohos.web.webview.d.ts` 里，它在 **`component/web.d.ts`** —— 组件层的属性，
和 `@ohos.web.webview` 那个模块是两个文件。

接管的三个回调里，**`onBeforeDownload` 必须调 `item.start(path)`**，
否则任务就停在那儿了 —— 它是个"要不要下、下到哪"的钩子，不表态等于放弃。

**另：delegate 和 handler 都要持有强引用**，理由和 `bridge` 那段一样
（ArkWeb 只持弱引用，GC 掉就是"什么都不发生"，而且不报错）。

---

## 四之四、`.capsule` 的完整格式

文件本体是一个 SQLite 库，**8 张表**。下面这份 DDL 是从真实的
`电梯小司机.capsule`（`schema_version = 9`）上 `sqlite3 .schema` 抄下来的，
不是从"导入器读了哪几列"反推的 —— 导入器只读 3 张表，但一个合法的
`.capsule` 有 8 张，导出时必须全建出来，否则导出的文件"长得像但不是"。

```sql
CREATE TABLE app_meta        (key TEXT PRIMARY KEY, value TEXT) STRICT, WITHOUT ROWID;
CREATE TABLE app_permissions (permission TEXT PRIMARY KEY, reason TEXT) STRICT, WITHOUT ROWID;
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
CREATE TABLE doc_records (collection TEXT NOT NULL, _id TEXT NOT NULL,
                          data_json TEXT NOT NULL, PRIMARY KEY (collection, _id)) STRICT;
CREATE TABLE doc_storage (key TEXT PRIMARY KEY, value TEXT NOT NULL) STRICT;
CREATE TABLE app_assets (
  id INTEGER PRIMARY KEY AUTOINCREMENT, filename TEXT NOT NULL UNIQUE,
  mime_type TEXT NOT NULL, data BLOB NOT NULL, size_bytes INTEGER,
  hash_sha256 TEXT, created_at TEXT DEFAULT (datetime('now'))
) STRICT;
CREATE TABLE doc_assets (
  id TEXT PRIMARY KEY, display_name TEXT, belongs_to TEXT,
  mime_type TEXT NOT NULL, size_bytes INTEGER, hash_sha256 TEXT,
  created_at TEXT DEFAULT (datetime('now'))
) STRICT, WITHOUT ROWID;
CREATE INDEX idx_doc_assets_belongs_to ON doc_assets(belongs_to);
CREATE TABLE doc_asset_blobs (id TEXT PRIMARY KEY, data BLOB NOT NULL) STRICT;
```

`app_meta` 里实际写着的键：`app_name`、`app_version`、`created_at`、
`updated_at`、`schema_version`、`ui_version`。

### 和容器这边怎么对

| `.capsule` | 容器 |
|---|---|
| `app_ui.html` | `filesDir/apps/<appId>/index.html` |
| `app_meta` | `manifest.json` |
| `doc_storage` | RDB `doc_records`，`collection = 'capsule_localstorage'` |
| `doc_records` | RDB `doc_records`，其他 collection |
| `app_assets` / `doc_assets` / `doc_asset_blobs` | `filesDir/assets/<appId>/` **（尚未导出）** |

### 两个容易错的点

**一、`doc_storage` 的值要解一层引号。** 容器这边的 `data_json` 存的是
`JSON.stringify(值)`（见 `LocalStorageApi`），桌面版的 `value` 存的是**裸字符串**。
不解的话导出的文件里会多一层转义，导回去应用读到的是带引号的字符串 ——
长度会多 2 个字符，是那种"看着像对、其实错了"的偏差。

**二、`datetime()` 的格式。** 桌面版写的是 `2026-10-04 23:38:35`，不是 ISO 8601
的带 `T` 形式。所以 `created_at` 要过一遍 SQLite 的 `datetime(?)`（它认得 ISO），
而不是把 manifest 里的字符串直接塞进去。

---

## 四之五、设计系统必须是**真的那一份**（两个显示 bug）

用户反馈「capsule 显示效果和网页版差距很大」。两个独立原因，都出在容器
该提供而没提供的东西上。

### 一、`design-system.css` 是手写的近似版，缺 30 个 token

容器通过 `/v1/design-system.css` 给应用提供设计系统。最初那份是照着
shadcn 的命名自己写的，10678 字节、50 条规则。

对账之后：**应用用到的 41 个变量里，30 个没定义**。

```
间距  --space-2xs/xs/sm/md/lg/xl/2xl   ← 排版全废的元凶
字号  --text-xs/sm/base/lg/2xl/3xl、--tracking-tight、--font-sans
圆角  --radius-sm/md/lg/full
阴影  --shadow-md/lg
颜色  --primary-hover、--border-hover、--destructive-bg、--primary-text
```

后果比"颜色不对"严重得多：**`var()` 未定义会让整条声明失效**。应用写的
`padding: var(--space-xl) var(--space-2xl)` 整条被丢掉，内容就贴到边上、
右侧被切掉。同理字号、圆角、阴影全没了。

（这和项目早期踩过的是同一类 bug —— 当时是 `--border` 未定义导致边框全失效。
**判据：看到"某类样式整体消失"，先查 `var()` 有没有定义，而不是去调对比度。**）

**真值从哪来**：`~/Downloads/Capsule_0.5.2_amd64.deb` 里的
`usr/bin/capsule-app` 内嵌了完整的 `design-system.css`（21788 字符、
100 条规则、90 个变量）。用 ar + tar 解开，再按
`/* --- DESIGN TOKENS` 到 `/*! tailwindcss` 之间的边界提取。

**这次的教训**：这个文件不是"随便实现一份就行"的东西 —— 它是**应用和宿主
之间的契约**。应用按 Capsule 的设计系统写 CSS，宿主要么提供同一份，
要么应用的样式就整片失效。近似版看着像能用（颜色确实对），但尺度 token
一个都没有。

### 二、容器没读 `capsule-theme-color`

设计系统里 `--primary: var(--primary-seed)`，默认值是薄荷绿 `#34d399`。
应用要换品牌色只能声明：

```html
<meta name="capsule-theme-color" content="#f59e0b">   <!-- 电梯游戏 -->
<meta name="capsule-theme-color" content="#8b5cf6">   <!-- Capsule Notes -->
```

**由宿主读出来覆盖。** 应用自己改不了 —— 设计系统在它前面加载，它写
`--primary-seed` 也动不了已经算好的 `var(--primary)`。

容器不读的后果：**所有应用都长成同一个绿色**，而应用侧完全无从察觉
（它的 CSS 语法没错、值也对，只是没人读那个 meta）。

修法在 `ShimInjector`：读 meta，插一段
`<style>:root{--primary-seed:#xxx;}</style>`。位置必须在 `</head>` 之前、
**设计系统之后** —— CSS 同优先级下后出现的赢，插在 head 开头会被
默认值盖回去。只接受 `#rgb`/`#rrggbb`/`#rrggbbaa`，因为这段字符串是从
应用文件里读来再拼进 `<style>` 的，宽松匹配等于给应用一个注入点。

### 三、1.1.7：主题色注入位置不能用 `lastIndexOf('</head>')`

**症状**：一个 `.capsule` 导入奁后提示「带 82 条记录」，打开却是空壳：
周次列表、任务、概览全是空的（像数据没导入）。`hilog` 里其实有一行
`Uncaught SyntaxError: Invalid or unexpected token`，整段应用脚本没有执行。

**根因**：`insertBeforeHeadEnd` 用 `html.toLowerCase().lastIndexOf('</head>')`
找主题色 `<style>` 的插入点。只要应用脚本的字符串里写着字面量 `</head>`
（例如周报应用导出 HTML 定稿的模板 `buildWeeklyHTML`），`lastIndexOf`
命中的就是脚本里的那一个 —— 注入的 `<style>…</style>\n` 被插进 JS 单引号
字符串中间，把字符串撕成多行，直接在解析阶段炸掉。

**修法**：两端（`ShimInjector.ets` / Android `ShimInjector.kt`）都改成按
HTML 词法扫描的 `findHeadEnd`：跳过注释、`<!…>`/`<?…>`、带引号属性里的
`>`，以及 `script` / `style` / `title` / `textarea` / `xmp` / `iframe` /
`noembed` / `noframes` 这些 raw text / RCDATA 元素的内容，只认文档结构里
第一个真正的闭合 `head` 标签。应用侧不用改任何写法。

**教训**：宿主对应用 HTML 做字符串级改写，不能拿全局 `lastIndexOf` 找标签；
应用脚本里存 HTML 模板是常见写法（尤其“导出定稿页面”类应用），
回归测试要拿这种真实形态做输入。桌面端 `inject.rs` 目前只做
`insert_after_head`（没有主题色注入），不受影响。

### 关于那份 CSS 的来源

它是从桌面版 Capsule 的二进制里提取的，**不是自己写的**。作为本地运行的
容器，应用按这套系统写样式，宿主提供同一份才能正确渲染。**但如果要把奁
分发出去，这个文件的来源要单独考虑** —— 它是别人产品的一部分，
不是公开规范。记在 `TODO.md` 里。

---

## 四之六、CSP 是真的在执行（已真机验证）

`.capsule` 应用是单文件 HTML，业务代码内联 —— 所以 `script-src` 必须放开
`'unsafe-inline'` 和 `'unsafe-eval'`。放开这两条之后，脚本层面就没有隔离
可言了，**CSP 是唯一还能限制"这个页面能连到哪、能嵌什么"的东西**。

容器的做法：入口文档的 `WebResourceResponse` 带上 `Content-Security-Policy`
响应头，策略由已授予的权限拼出来（`web/Csp.ets`）。

### 验证方式：拿一个**依赖外链**的页面去撞

html-anything 的 `doc-kami-parchment` 模板引用了 `cdn.tailwindcss.com` 和
Google Fonts。打进奁打开，ArkWeb 的 console 直接给出：

```
Loading the script 'https://cdn.tailwindcss.com/' violates the following
Content Security Policy directive: "script-src 'self' 'unsafe-inline' 'unsafe-eval'".
The action has been blocked.

Loading the stylesheet 'https://fonts.googleapis.com/css2?...' violates the
following Content Security Policy directive: "style-src 'self' 'unsafe-inline'".
The action has been blocked.
```

渲染对照（本地 chromium vs 奁）：

| | 本地（外链可加载） | 奁（被拦） |
|---|---|---|
| 背景 | 暖羊皮纸 | **一样** ← 内联 `<style>` 生效 |
| 字体 | Source Serif Pro | fallback 手写体 |
| 排版 | 栅格 + 发丝线 | 松散流式 |

**差别正好是"内联的留下、外链的没了"。**

### 这一条同时证明了四件事

1. **ArkWeb 认 `onInterceptRequest` 里设的响应头** —— 不是所有平台都认，
   不验的话整个权限模型可能建在一个不生效的机制上
2. **CSP 真的在执行**，不是装饰
3. **权限有约束力**：`network` 关掉 → `connect-src 'none'` → 真的断网。
   授权界面上那个开关因此不是摆设
4. **html-anything 里 37/75 个模板必须先 monolith 离线化** —— 硬要求，
   不是优化建议。`script-src` / `style-src` 都不含 `https:`，
   这是**故意**的（和真版 Capsule 对齐）：`.capsule` 应用应当自包含

### 默认值：显式拒绝才算拒绝

见 `Permissions.grantedSync` 的注释。已装应用权限表里一行都没有，
默认拒绝会让它们**升级后突然断网** —— "以前好好的，更新完就打不开"
是最难查的一类回归。要收紧只改那一个函数，但必须同时做迁移。

---

## 四之七、1.1.0：市场版联网 + 隐私重同意

> **2026-11-26 补记：下面 1–4 条描述的隐私门槛与更新屏已在 1.1.6 删除**
> （审核打回「应用出现两个隐私弹窗」，见本节第 5 条）。保留这段是为了记住
> 为什么加过、以及为什么不该再加回来。

**不是重写同步。** WebDAV 同步在 2026-10-08 就落地并真机验证过
（`services/sync/` + `shared/lian-sync/`）；1.0.5 是为了过审把整条路从
市场版摘掉。1.1.0 做的是把它按市场版的要求接回来，四件事值得记：

### 1. 隐私同意要区分"表过态"和"同意的是哪一版"

`privacy.agreed` 是一个布尔，回答不了"同意的是不是当前政策"。新增
`privacy.version` 与 `PrivacyMeta.PRIVACY_VERSION` 比对：

- 首启用户同意时**直接记当前版本**，不会在同一个版本里又被"更新"打扰；
- 1.0.x 老用户没有这个键 → 升级后看一次 `pages/Index` 的 `privacyUpdate()`；
- 只改文字、不改处理方式时**不要动版本号**，否则每次改标点都弹一遍。

### 2. 「仅使用本地功能」清配置，但**不能清成功前就记同意**

`SyncConfig.clear()` 只清本机配置 + 影子时间戳 + 账本，**网盘上的数据不动**
（类注释里写明了）。点这个按钮时先 `await clear()`，成功了才
`Privacy.agreeCurrentVersion()`；失败就停在更新屏并提示重试。反过来会
出现"用户以为选了本地，实际配置还在，下次打开自动同步"——正是这一屏要防的。

### 3. 出包闸门从"必须没有 INTERNET"整个反过来

1.0.5 的 `--release` 要求 `ONLINE=false` + 产物无 INTERNET；1.1.0 市场版是
联网版，正好相反：源码 `ONLINE` 必须 true、产物**必须**有 INTERNET、
加 `--require-beian` 时备案号不能空。**这两条要一起改** —— 只改源码闸门
会出一个"申报联网、包里却连不出去"的包；只改产物闸门会放行纯本地分支。

### 4. 备案号只留一个入口

`services/Beian.ets` 的 `BEIAN_NO` 是唯一来源；关于页和隐私节都是
"填了才显示"，空串不留占位。正式提审用 `--require-beian` 硬拦，别靠人记得。

### 5. 1.1.6 反转：删除自建隐私弹窗，交给平台托管

2026-11-26 审核打回：「应用出现两个隐私弹窗」。真因不是弹窗写错了，而是
**应用市场侧已经接入标准化隐私声明托管服务**，首启会弹一次系统隐私弹窗；
应用自己在 1.0.1 加的首启门槛（`privacyGate`）又弹一次，1.1.0 起的
「隐私政策更新」屏也会在老用户升级时再拦一次。FAQ 的口径很直接：
**删除自行构建的隐私声明弹窗相关代码**，同意/拒绝/重新签署都由托管服务负责。

删掉的东西：

- `services/Privacy.ets`（同意状态 + 政策版本 + preferences 落盘）整个文件
- `services/PrivacyMeta.ets`（`PRIVACY_VERSION` / `PRIVACY_UPDATED_AT`）整个文件
- `pages/Index` 的 `privacyGate()`、`privacyUpdate()`、`chooseLocalOnly()`、
  `readPrivacy()` 以及 `privacyChecked / privacyAgreed / privacyNeedsUpdate /
  privacyMsg` 四个状态；`build()` 直接渲染 `home()`
- 老用户升级时的「隐私政策更新」屏也一并去掉 —— 托管服务支持政策版本变更后
  重新签署，应用内再拦一次就是同一类重复弹窗

保留的：`pages/Settings` 的「隐私」节（政策摘要 + 完整版链接 + 备案号），
它**不是弹窗**，只供用户主动查看；线上 `store/privacy.md` 不变。

`lian-settings` 里遗留的 `privacy.agreed` / `privacy.version` 两个键不再有人
读写，留着无害（旧版本卸载前也不会清）。别再把 `Privacy.init()` 加回来 ——
加了就是第三个隐私弹窗。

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

> **本节已过时大半。** 当前的中断点和优先级队列在 **`TODO.md`**，恢复步骤在 `HANDOFF.md`。
> 下面保留的是原始清单，已完成的直接划掉了。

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

1. **下载/导出路径没接** —— ArkWeb 的下载要显式接管（`onDownloadStart`），
   现在完全没做。bento 工具栏的"保存"点了没反应就是这个原因。影响所有要
   导出文件的应用，属容器该提供的能力
2. ~~**应用卸载**~~ ✅ **已做** —— 首页长按卡片 → 移除。按文档 §13.2 第 6 条
   的倾向，**默认保留数据**（措辞也是"移除"不是"删除"，按钮上的字要和实际
   发生的事一致）
3. ~~**文件选择器**~~ ✅ **已做** —— `DocumentViewPicker` + 格式嗅探，
   两种格式都能从手机里直接挑（`services/FileOpener.ets`）
4. **`WriteBatcher` 的合并效果埋点** —— `batchCount` 已经有了，缺一个
   自动化的快速连点测试
5. **应用隔离验证** —— 让示例请求 `lian://com.other.app/secret.txt`，应被拒
6. **`prompt()` 的输入框** —— 目前按"取消"处理（比返回空串安全）
7. **`rawfile/samples/` 的清理** —— 示例文件会打进 HAP（现在 1.5MB，
   bento 文档占 1MB）。发布前应移除或改成按需下载
8. **权限模型** —— `.capsule` 里有 `app_permissions(permission, reason)` 表，
   文档里完全没有对应的设计
9. ~~**同步层**~~ ✅ **已做（2026-10-08）** —— WebDAV 同步真机验证；
   1.1.0 起市场版也带可选网盘同步（见四之七）。第四节的三个阻断点由
   `shared/lian-sync/` 的传输层绕开（`@ohos.net.http` 之外还有 RCP 通道）
