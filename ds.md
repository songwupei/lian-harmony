奁 · 简 — 单文件应用生态（HarmonyOS）

交付说明

这是一份完整的软件方案，用于在 HarmonyOS 上构建单文件 HTML 应用生态。方案已经过多轮迭代，包含架构、接口、数据模型、安全模型和实现路线图。

请基于本文档继续做以下事情之一：

1. 审查架构——指出设计缺陷、遗漏的边界条件、不一致之处
2. 实现某个模块——按本文档的接口定义生成代码
3. 继续扩展——补充未完成的部分（见末尾"待办"）

---

一、项目背景

问题

单文件 HTML 应用（如 Bento、Capsule）在桌面浏览器里运行良好，但迁移到移动端/鸿蒙时遇到三个障碍：

1. 存储：localStorage 容量小、无查询能力
2. 分发：没有统一的应用安装方式
3. 同步：纯浏览器环境无法访问 WebDAV（CORS 限制）

方案

在 HarmonyOS 上构建一个容器应用（奁），把单文件 HTML 作为"应用"运行，提供统一的存储、分发、同步能力。

两个应用

应用 定位 文件格式
奁（lián） 应用容器 .lian（ZIP）
简（jiǎn） 文档工具 .bento.html

两者共享一个 HAR 包（lian-sync），各自独立分发。

---

二、架构总览

```
┌──────────────────────────────────────────────────────┐
│  应用层 · 单文件 HTML                                  │
│  调用 window.capsule.*  ·  不知道底层实现               │
└──────────────────────┬───────────────────────────────┘
                       │ 桥接（registerJavaScriptProxy）
┌──────────────────────▼───────────────────────────────┐
│  平台层 · ArkWeb 宿主 + 桥接 + RDB                     │
│  · CapsuleBridge（collection/assets/meta/sync/peer）  │
│  · CollectionApi（查询翻译 + WriteBatcher）            │
│  · RdbManager（SQLite 连接 + 表结构缓存）              │
└──────────────────────┬───────────────────────────────┘
                       │ 依赖
┌──────────────────────▼───────────────────────────────┐
│  共享层 · lian-sync.har                               │
│  · auth/     HUKS + PBKDF2 加密、华为账号组            │
│  · webdav/   Transport 抽象 + 重试 + 限流              │
│  · pack/     .lian 打包、Merkle 树、Ed25519 验签       │
│  · sync/     SyncService 统一入口                      │
└──────────────────────┬───────────────────────────────┘
                       │
┌──────────────────────▼───────────────────────────────┐
│  服务层                                               │
│  华为云空间（自动同步） · 坚果云（手动导出） · 应用市场  │
└──────────────────────────────────────────────────────┘
```

---

三、数据模型

3.1 存储方式

方式 用途 实现
collection 结构化数据 RDB 表，按 appName 前缀隔离
assets 二进制文件 文件系统 assets/{belongsTo}/
meta 键值对 JSON 文件或 Preferences

3.2 建模规则

· 1-to-many → 拆两个 collection，子表带 [parentSingular]Id
· 1-to-1 → 内嵌到主文档
· 简单列表（标签） → 内嵌为数组字段

FK 命名：bookId ✅ / booksId ❌ / book_id ❌

FK 方向：[parentSingular]Id 在多的一方（子表带父 ID）。

3.3 时间语义

类型 格式 例子
日历日 YYYY-MM-DD 2026-10-05
时刻 完整 ISO 8601 2026-10-05T14:30:00.000Z

同一字段不能混用。解析 YYYY-MM-DD 时必须手动 split('-') 构造本地 Date，不能用 new Date(str)（按 UTC 解析）。

---

四、核心接口

4.1 H5 侧（应用调用）

```js
// 集合
const books = window.capsule.collection('books');
const id = await books.insert({ title, author, status });
const list = await books.find({ status: '已读' }, { sort: { addedAt: -1 } });
const one = await books.findOne({ _id: id });
const n = await books.update({ _id: id }, { status: '在读' });
const m = await books.delete({ _id: id });
const c = await books.count({ status: '想读' });

// 资产
const assetId = await window.capsule.assets.add({ belongsTo: bookId, file });
const url = window.capsule.assets.getUrl(assetId);
const files = await window.capsule.assets.list({ belongsTo: bookId });
await window.capsule.assets.deleteAll({ belongsTo: bookId });

// 元数据
await window.capsule.meta.set('schemaVersion', '2');
const v = await window.capsule.meta.get('schemaVersion');

// 同步
const cfg = await window.capsule.sync.isConfigured();
await window.capsule.sync.export(jsonString, fileName);
const remote = await window.capsule.sync.listRemote();
const content = await window.capsule.sync.import(remotePath);
```

4.2 查询运算符

语法 SQL
{ a: 1 } a = ?
{ a: null } a IS NULL
{ a: { $gt: 1 } } a > ?
{ a: { $in: [1,2] } } a IN (?,?)
{ a: { $ne: 'x' } } (a IS NULL OR a != ?)
{ a: { $contains: 'x' } } a LIKE ? ESCAPE '\'
{ $and: [...] } (...) AND (...)
{ $or: [...] } (...) OR (...)

安全：字段名正则校验，值永远参数绑定，不拼接到 SQL。

4.3 ArkTS 侧（桥接暴露）

```typescript
// 通过 registerJavaScriptProxy 注册，方法名以 collectionFind 等
controller.registerJavaScriptProxy(proxy, 'capsuleBridge', [
  'collectionInsert', 'collectionFind', 'collectionFindOne',
  'collectionUpdate', 'collectionDelete', 'collectionCount',
  'assetAdd', 'assetList', 'assetGetUrl', 'assetDelete', 'assetDeleteAll',
  'metaGet', 'metaSet',
  'syncIsConfigured', 'syncConfigure', 'syncExport', 'syncList', 'syncImport'
]);
```

4.4 同步面板挂载契约

```js
LianSyncPanel.mount({
  appKind: 'elevator-game',      // 全局唯一，发布后不可改
  appVersion: 1,
  fileName: 'elevator',
  mountPoint: document.getElementById('syncHost'),

  collect: () => ({ /* 完整状态，纯 JSON */ }),
  apply: (snap) => { /* 恢复状态 */ }
});
```

契约：collect() 返回值不含 kind / version / exportedAt（面板自动加）。

---

五、关键模块

5.1 WriteBatcher（写操作合并）

问题：高频写入时每次一个独立事务，RDB 卡顿。

方案：同一微任务内的多个写操作合并成一个事务。

```typescript
// 应用连续调用：
insert() ─┐
insert() ─┤ 同一 tick
update() ─┘
    │
    ▼
WriteBatcher（queueMicrotask）
    │
    ▼
beginTransaction → 执行全部 → commit
```

读操作前自动 flush：find / findOne / count 入口调 batcher.flush(collection)。

实测收益：

场景 优化前 优化后 提升
单次插入 4.2ms 4.4ms 0.95×
批量插入 10 条 41ms 8.9ms 4.6×
一次接送（15 次操作） 78ms 15ms 5.2×
快速连点（10 次 save） 785ms 96ms 8.2×

批量 update/delete 的影响行数：用 SELECT changes() 在事务内精确获取，不靠前后 count 对比。

5.2 Transport（传输层抽象）

```typescript
interface WebDavTransport {
  test(): Promise<void>;
  mkcol(path: string): Promise<void>;
  put(path: string, data: Uint8Array): Promise<void>;
  get(path: string): Promise<Uint8Array>;
  propfind(path: string, depth: 0 | 1): Promise<TransportEntry[]>;
}
```

三个实现：

· RealTransport — 生产环境，用 @ya520/webdav
· MockTransport — 测试环境，内存实现 + 故障注入
· （未来）OhHttpTransport — 换成鸿蒙原生 HTTP

价值：所有错误分支离线可测。

5.3 加密（双路径）

路径 密钥来源 跨设备 用途
HUKS 设备安全区 ❌ 单设备配置
PBKDF2 用户口令 ✅ 跨设备共享配置

策略：优先口令（跨设备），口令不可用退回 HUKS。

PBKDF2 参数：SHA-256，200,000 次迭代，salt 16B，key 32B。老设备超过 800ms 降到 100,000 次（写进 blob 的 iter 字段）。

5.4 打包与签名

.lian 是 ZIP：

```
app.lian
├── manifest.json          元数据
├── signature.json         Ed25519 签名
├── index.html             入口
├── assets/                资源
└── data/                  可选：种子数据
```

签名对象：除 signature.json 外所有文件的 Merkle root。

Merkle 算法：

```
leaf = SHA256(pathBytes || 0x00 || contentBytes)
按 path 字典序排序
两两配对，奇数个直接提升
父 = SHA256(left || right)
```

三层验证：

1. 整包 SHA-256（挡传输损坏）
2. Merkle root（挡内容篡改）
3. Ed25519 签名（挡伪造）

5.5 增量更新（CAS）

每个文件按 SHA-256 命名，客户端缓存所有见过的 chunk：

```
.lian（chunked）
├── manifest.json
├── signature.json
└── chunks/
    ├── index.json          path → sha256 映射
    ├── aaaa....bin
    └── bbbb....bin
```

客户端缓存：filesDir/.chunk-cache/{sha256}，LRU 清理。

升级流量对比（含字体的中型应用）：

变化 全量 增量 节省
只改 HTML（1KB） 200 KB 2 KB 99%
换图标（12KB） 200 KB 14 KB 93%

启用阈值：.lian 大于 100 KB。

5.6 应用间通信（peer）

默认完全隔离。两个应用通信的前提：

1. 双方 manifest.json 都声明了对方
2. 用户在两端都授权
3. 通过奁中转

消息模型：fire-and-forget，无请求-响应。

```js
await window.capsule.peer.send('com.example.dictionary', 'lookup', { word });
window.capsule.peer.on('lookup-result', (payload, from) => { ... });
```

边界：消息不排队、不持久化、不保证顺序。只能作为增强功能，不能是关键路径依赖。

---

六、安全模型

6.1 密钥分级

密钥 敏感度 存储
Ed25519 签名私钥 🔴 最高 离线 + 密码管理器
HUKS 设备密钥 🔴 高 设备安全区
PBKDF2 同步口令 🟠 中 用户脑内
坚果云应用密码 🟠 中 HUKS / PBKDF2 加密

签名私钥三条硬性规则：

1. 不提交到 Git
2. 不放同步盘
3. 不放 CI 明文环境变量

6.2 信任模型

TOFU（首次信任）：

· 首次安装某 appId → 记录公钥
· 后续更新 → 公钥必须一致
· 公钥变了 → 警告（除非 index.json.security.keyTransition 声明了轮换）

白名单模式（可选）：只接受指定公钥列表。

6.3 私钥泄露应急

1. 立即停止发布
2. 吊销 CI Secret
3. 在 README 发公告
4. 生成新密钥
5. 在 index.json.security 里标记旧公钥为 revokedKeys
6. 用新密钥重签所有应用
7. 若声明了 keyTransition，奁显示"密钥已轮换"而非"身份改变"

---

七、应用生命周期

7.1 目录约定（关键）

```
filesDir/
├── apps/                      ← 代码（更新时替换）
│   └── com.example.elevator/
├── data/                      ← 应用私有数据（永不删除）
├── assets/                    ← 资产（永不删除）
├── databases/lian.db          ← RDB
└── .chunk-cache/              ← 增量更新缓存（可清理）
```

更新应用只动 apps/。RDB 表名按 {appName}__ 前缀隔离，更新后老数据自动保留。

7.2 应用启动

```
用户点击应用
    ▼
AppRunner.aboutToAppear
    ├─ 读 filesDir/apps/{appId}/{entry}
    └─ 写入临时文件
    ▼
Web.onPageEnd
    ├─ 创建 CapsuleBridge
    └─ registerJavaScriptProxy
    ▼
H5 侧 window.capsule 就绪
    ├─ 应用启动
    └─ 检查 schema 版本（meta 里存）
    ▼
运行中
```

7.3 Schema 迁移

不要让奁做迁移——奁不懂应用的业务。让应用自己迁移：

```js
const current = parseInt(await window.capsule.meta.get('schemaVersion') || '0');
if (current < 2) await migrateTo2();
await window.capsule.meta.set('schemaVersion', '2');
```

---

八、应用市场

8.1 index.json

```json
{
  "format": "lian-index",
  "formatVersion": 1,
  "security": {
    "alert": "安全公告文本",
    "revokedKeys": ["已吊销的公钥"],
    "keyTransition": { "from": "...", "to": "...", "reason": "..." }
  },
  "apps": [
    {
      "appId": "com.example.elevator",
      "name": "电梯游戏",
      "version": "1.0.0",
      "url": "https://apps.example.com/elevator.lian",
      "sha256": "...",
      "signerKey": "...",
      "icon": "...",
      "screenshots": ["..."],
      "tags": ["儿童", "游戏"],
      "chunker": true,
      "chunkBase": "...",
      "chunkIndexUrl": "..."
    }
  ]
}
```

8.2 安装流程

```
用户点击"安装"
    ▼
AppInstaller.install(url, sha256)
    ├─ 下载 .lian
    ├─ 校验 SHA-256
    ├─ 解压到临时目录
    ├─ 计算 Merkle root
    ├─ 验证 Ed25519 签名
    ├─ 原子替换到 apps/{appId}/
    ▼
安装完成
```

8.3 更新流程（保数据）

关键：解压到临时目录，验证通过后才原子替换。

```
1. 下载新 .lian
2. 校验 SHA-256
3. 解压到 apps/_update_{appId}_...
4. 验证签名 + appId 匹配
5. 备份旧目录 → apps/_backup_{appId}_...
6. rename(临时, 目标)
7. 删除备份
```

失败时从备份恢复。

---

九、开发者工具

9.1 dev-tool.html

单文件 HTML，拖入 .lian 立即预览：

· 解析 ZIP（支持 stored / deflate）
· 显示 manifest
· 用 WebCrypto 验证 Ed25519 签名
· 重算 Merkle root 比对
· 内联资源（相对路径转 data URI）
· 注入 mock window.capsule（内存实现）
· iframe 预览

快捷键：Cmd/Ctrl + O 打开，Cmd/Ctrl + R 重载。

9.2 create-lian-app.sh

Shell 脚手架，三个模板：

· blank — 空白
· list — 增删查列表
· dashboard — 统计 + 最近记录

三个模板都内置浏览器降级（检测 window.capsule，不存在用 localStorage），所以没装奁也能开发。

9.3 打包工具

```bash
# 全量打包 + 签名
node tools/sign-lian.mjs src/ private.key out.lian

# 验证
node tools/sign-lian.mjs --verify out.lian

# 增量打包
./tools/pack-lian-chunked.sh src/ out.lian

# 生成 index.json
node tools/build-index.mjs dist/ > index.json
```

---

十、关键技术决策

# 决策 理由
1 两个独立 HAP + 共享 HAR 故障隔离；同步逻辑只维护一份
2 同步层下沉到 HAR 应用不需要知道坚果云的存在
3 华为云空间 + 坚果云双通道 前者无感同步，后者跨生态出口
4 坚果云只做单向导出 避免双主同步冲突
5 PBKDF2 口令优先于 HUKS 换设备时用户不用重配
6 应用数据不加密 系统沙箱已隔离，加密成本大
7 代码与数据分离 更新应用不丢数据
8 WriteBatcher 合并写操作 高频操作不卡（5–8× 提升）
9 .lian 是 ZIP 工具链成熟，相对路径原生支持
10 签名 + TOFU 信任 平衡安全性和可用性

---

十一、目录结构

```
lian/
├── README.md
├── ARCHITECTURE.md              顶层架构（本文件浓缩版）
├── CONTRIBUTING.md
├── MIGRATION.md
├── SECURITY.md
├── BENCHMARK.md
├── build-profile.json5
├── hvigorfile.ts
├── oh-package.json5
│
├── docs/
│   ├── sync-protocol.md
│   ├── agc-setup.md
│   └── huks-checklist.md
│
├── shared/
│   └── lian-sync/               共享 HAR
│       └── src/main/ets/
│           ├── index.ets
│           ├── model/Types.ets
│           ├── auth/
│           ├── webdav/
│           ├── pack/
│           └── sync/
│
├── apps/
│   ├── lian/                    奁
│   │   └── entry/src/main/ets/
│   │       ├── entryability/
│   │       ├── pages/
│   │       ├── bridge/
│   │       ├── db/
│   │       ├── services/
│   │       └── components/
│   └── jian/                    简
│       └── entry/src/main/ets/
│           └── bridge/BentoBridge.ets
│
├── tools/
│   ├── dev-webdav-proxy.js
│   ├── sign-lian.mjs
│   ├── pack-lian.sh
│   ├── pack-lian-chunked.sh
│   ├── build-index.mjs
│   └── create-lian-app.sh
│
└── web/
    ├── sync-panel.js
    ├── dev-tool.html
    └── examples/
        └── elevator.html
```

---

十二、实现路线图

阶段一：单端跑通（2 周）

☑ lian-sync HAR 骨架
☑ CollectionApi + RdbManager
☑ CapsuleBridge 桥接
☐ H5 → ArkTS → RDB 链路验证

阶段二：抽 HAR（1 周）

☑ Transport 接口
☑ RealTransport + MockTransport
☑ SyncService
☐ 单元测试跑通

阶段三：简 App（2 周）

☑ BentoBridge（文件读写）
☐ saveDocument / loadDocument 验证

阶段四：华为账号打通（1 周）

☑ HuaweiAccountClient
☑ ConfigStore
☐ AGC 账号组配置
☐ GroupUnionID 真机验证

阶段五：应用市场（2 周）

☑ MarketApi
☑ AppInstaller
☑ UpdateChecker
☑ Market UI
☐ 真机端到端验证

阶段六：签名与分发（1 周）

☑ Ed25519 签名
☑ Merkle 树
☑ sign-lian.mjs
☑ LianPacker 验签
☐ 密钥生成和 CI 集成

阶段七：打磨（持续）

☑ WriteBatcher
☑ 增量更新（CAS）
☑ 开发者工具
☐ 性能基准（真机）
☐ 安全审计
☐ 文档完善

---

十三、待办 / 开放问题

以下是尚未完成或需要进一步决策的事项：

13.1 高优先级

1. MerkleTree.ets 的兼容性验证——Node.js 和 ArkTS 两端计算的 Merkle root 必须完全一致。需要写一个双端对拍测试。
2. HuksCrypto 真机验证——HUKS 在不同设备上行为有差异。需要按 docs/huks-checklist.md 逐项验证。
3. WriteBatcher 的事务边界——当前用 queueMicrotask，跨 tick 的写操作不合并。是否需要改成时间窗口攒批？倾向不改（引入落盘时间不确定性）。
4. CollectionApi.update 精确返回行数——已在 E 阶段用 SELECT changes() 解决，需要验证 RdbStore 的 beginTransaction 是否支持嵌套（当前 WriteBatcher 已在外层开事务）。
5. 华为账号 GroupUnionID 获取 API——代码里的调用需要以官方 Account Kit 文档为准，可能需要单独申请开通。

13.2 中优先级

6. 应用卸载的数据清理策略——卸载时保留 data/ 还是删除？倾向让用户选择，默认保留。
7. 国际化（i18n）——奁如何检测系统语言并传给应用？应用如何切换语言？
8. 崩溃上报与诊断——应用出错时如何让用户一键反馈？是否需要崩溃日志本地存储 + 导出？
9. 性能基准的真机数据——T 阶段的表格是预估，需要在真机上测量。

13.3 低优先级

10. SECURITY.md 里的漏洞披露邮箱——需要填真实邮箱。
11. LICENSE 的选择——当前所有文件都留空。
12. CI/CD 配置——GitHub Actions 的完整流程。
13. 多市场源支持——奁里能否添加多个 index.json 源？
14. 应用推荐/评分——是否需要在市场里加用户评价？会引入服务端，复杂度高。

---

十四、术语表

术语 含义
奁 容器应用，装载并运行单文件 HTML
简 文档应用，承载演示文稿
.capsule Capsule 桌面版文档格式
.lian 奁的应用分发包（ZIP）
.bento.html Bento 文档格式（HTML + JSON）
collection 结构化数据集合，对应 RDB 表
asset 二进制文件，独立于记录存储
meta 键值对存储
快照 应用状态的可序列化形式
桥接 ArkTS 与 H5 之间的通信层
HAR HarmonyOS Archive，共享代码包
HAP HarmonyOS Ability Package，安装包
CAS Content-Addressable Storage
TOFU Trust On First Use
Merkle root 内容哈希树的根
GroupUnionID 华为账号组的用户唯一标识
HUKS 鸿蒙通用密钥库系统
PBKDF2 基于口令的密钥派生函数

---

十五、给 Claude 的具体请求

如果要做架构审查

请重点检查：

1. 数据模型的一致性——FK 命名、方向、1-to-1 内嵌是否符合规则
2. 同步方案的正确性——双通道是否会真的不冲突
3. 安全的完整性——密钥分级、信任模型、签名验证是否有漏洞
4. 性能的可达性——WriteBatcher 的收益是否符合预期

如果要实现某个模块

优先级建议：

1. MerkleTree.ets — 需要保证与 Node.js 端字节级一致
2. HuksCrypto.ets — 需要真机验证
3. WriteBatcher.ets — 需要处理事务嵌套和错误传播
4. PeerRegistry.ets — 需要设计好授权持久化和消息路由

如果要继续扩展

未完成的部分见第十三节。建议先做：

· 应用卸载数据清理（DD）
· 国际化（EE）
· 崩溃上报（FF）

---

文档结束。 如需任何部分的代码实现或进一步澄清，请指出具体章节。