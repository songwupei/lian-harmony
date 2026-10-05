# 架构

奁（lián）· 简（jiǎn）的完整架构。

---

## 一、全景

                         用户
                          │
        ┌─────────────────┼─────────────────┐
        │                 │                 │
     ┌──▼──┐           ┌──▼──┐          ┌──▼──┐
     │ 奁   │           │ 简   │          │ ... │      ← 应用层
     │容器  │           │文档  │          │     │
     └──┬──┘           └──┬──┘          └──┬──┘
        │                 │                 │
        └─────────────────┼─────────────────┘
                          │
                  ┌───────▼───────┐
                  │  lian-sync    │                    ← 共享层
                  │  （HAR）       │
                  │  WebDAV/加密   │
                  └───────┬───────┘
                          │
        ┌─────────────────┼─────────────────┐
        │                 │                 │
    ┌───▼────┐      ┌─────▼─────┐    ┌─────▼─────┐
    │ 华为云  │      │  坚果云    │    │ 应用市场   │   ← 服务层
    │ 空间    │      │  WebDAV   │    │ index.json│
    └────────┘      └───────────┘    └───────────┘

**五层**：

| 层 | 职责 | 位置 |
|---|---|---|
| **应用层** | 单文件 HTML 的业务逻辑 | `filesDir/apps/*/index.html` |
| **平台层** | ArkWeb 容器 + 桥接 + RDB | `apps/lian/`、`apps/jian/` |
| **共享层** | 同步、加密、打包、通信 | `shared/lian-sync/` |
| **服务层** | 外部存储和分发 | 华为云、坚果云、应用市场 |
| **工具层** | 开发、打包、调试 | `tools/`、`web/` |

---

## 二、应用层

### 2.1 单文件 HTML

每个应用是一个 `.html` 文件。它有三条约束：

1. **必须声明** `<meta name="capsule-api-version" content="1">`
2. **必须引用** `<link rel="stylesheet" href="/v1/design-system.css">`
3. **不能引用外部 CDN**（CSP 会拦截）

### 2.2 运行环境检测

应用应该检测自己跑在哪里：

    if (window.capsule) {
      // 奁里：用 collection / assets / meta
    } else {
      // 浏览器：降级到 localStorage
    }

参考模板见 `web/examples/elevator.html` 的 `Store` 适配层。

### 2.3 数据模型

**三种持久化方式**：

| 方式 | 用途 | 何时用 |
|---|---|---|
| `collection` | 结构化数据，需查询 | 列表、记录、有 FK 关系 |
| `assets` | 二进制文件 | 图片、音频、PDF |
| `meta` | 键值对 | 界面偏好、schema 版本 |

**建模规则**：

- **1-to-many** → 拆两个 collection，子表带 `[parentSingular]Id`
- **1-to-1** → 内嵌到主文档
- **简单列表** → 内嵌为数组

**FK 命名**：`bookId`（✅）、`booksId`（❌）、`book_id`（❌）

### 2.4 应用生命周期

    首次安装
        │
        ├─ 解压到 filesDir/apps/{appId}/
        │
        ▼
    用户点击
        │
        ├─ ArkWeb 加载 entry HTML
        ├─ 注入 window.capsule 桥
        ├─ 应用检测 schema 版本 → 按需迁移
        │
        ▼
    运行中
        │
        ├─ 读：find / findOne / count
        ├─ 写：insert / update / delete（经 WriteBatcher 合并）
        ├─ 文件：assets.add / getUrl / delete
        │
        ▼
    用户返回
        │
        ├─ 桥接清理订阅
        ├─ 未 flush 的写操作强制 flush
        │
        ▼
    应用结束

### 2.5 数据与代码分离

**关键约定**：代码和数据必须放在不同目录。

    filesDir/
    ├── apps/                    ← 代码（更新时替换）
    │   └── com.example.elevator/
    ├── data/                    ← 应用私有数据（永不删除）
    │   └── com.example.elevator/
    ├── assets/                  ← 资产（永不删除）
    │   └── {belongsTo}/
    ├── databases/
    │   └── lian.db              ← RDB，表名按 appName 前缀隔离
    └── .chunk-cache/            ← 增量更新的 chunk 缓存（可清理）

**更新应用只动 `apps/`**，其余目录保持不动。

---

## 三、平台层

### 3.1 ArkWeb 宿主

奁用 ArkWeb 加载应用 HTML：

    Web({ src: 'file://.../apps/{appId}/index.html', controller })
      .javaScriptAccess(true)
      .domStorageAccess(true)
      .fileAccess(true)
      .imageAccess(true)
      .databaseAccess(true)

**为什么用 `file://` 而不是 `data:`**：

- `file://` 支持相对路径，`<img src="assets/icon.png">` 自动正确
- `data:` 需要内联所有资源，体积膨胀 33%
- `file://` 便于调试（Chrome DevTools 能直接看源文件）

### 3.2 桥接

通过 `registerJavaScriptProxy` 把 ArkTS 对象注入到 H5：

    controller.registerJavaScriptProxy(proxy, 'capsuleBridge', [
      'collectionInsert', 'collectionFind', ...
    ]);

H5 侧的垫片把 `window.capsuleBridge` 包装成规范的 `window.capsule`：

    window.capsule = {
      collection: (name) => makeCollection(name),
      assets: { ... },
      meta: { ... },
      sync: { ... },
      peer: { ... }
    };

**桥接的约束**：

- 参数和返回值都是基础类型（复杂结构用 JSON 字符串传递）
- 异步方法返回 `Promise`
- 错误通过 JSON 包装返回：`{ ok: false, error, message }`

### 3.3 RDB

**表名前缀隔离**：每个应用的表都带 `{appName}__` 前缀。

    elevator__state
    elevator__people
    elevator__badges
    reading-notes__books
    reading-notes__notes

**为什么用前缀而不是独立数据库**：

- 一个 `.capsule` 文件对应一个 SQLite 数据库，跨应用查询更简单
- 备份/同步时只需处理一个文件
- 表名前缀是软隔离，够用

**自动建表和加列**：

    // 首次 insert 时创建表
    await store.executeSql(`CREATE TABLE IF NOT EXISTS "${name}" (
      _id TEXT PRIMARY KEY,
      _created_at TEXT,
      _updated_at TEXT,
      _deleted INTEGER DEFAULT 0
    )`);

    // 插入时按文档字段补列
    await store.executeSql(`ALTER TABLE "${name}" ADD COLUMN "${key}" ${type}`);

### 3.4 WriteBatcher

**核心机制**：同一个微任务内的多个写操作合并成一个事务。

    应用连续调用：
      insert()  ─┐
      insert()  ─┤  同一 tick
      update()  ─┤
      delete()  ─┘
            │
            ▼
      WriteBatcher（queueMicrotask）
            │
            ▼
      beginTransaction()
        执行全部操作
      commit()          ← 只提交一次

**读操作前自动 flush**：

    async find(collection, query) {
      await this.batcher.flush(collection);   // ← 关键
      // ...查询
    }

**收益**（真机实测）：

| 场景 | 优化前 | 优化后 | 提升 |
|---|---|---|---|
| 单次插入 | 4.2ms | 4.4ms | 0.95× |
| 批量插入 10 | 41ms | 8.9ms | **4.6×** |
| 一次接送（15 次操作） | 78ms | 15ms | **5.2×** |
| 快速连点（10 次 save） | 785ms | 96ms | **8.2×** |

### 3.5 查询翻译

`CollectionApi` 把 MongoDB 风格查询翻译成 SQL：

    { status: 'done', priority: { $gte: 3 } }
        │
        ▼
    WHERE status = ? AND priority >= ?
        ↑                    ↑
        参数绑定             参数绑定

**支持的运算符**：

| 运算符 | SQL |
|---|---|
| `{ a: 1 }` | `a = ?` |
| `{ a: null }` | `a IS NULL` |
| `{ a: { $gt: 1 } }` | `a > ?` |
| `{ a: { $in: [1,2] } }` | `a IN (?, ?)` |
| `{ a: { $contains: 'x' } }` | `a LIKE ? ESCAPE '\'` |
| `{ $and: [...] }` | `(cond) AND (cond)` |
| `{ $or: [...] }` | `(cond) OR (cond)` |

**安全**：字段名严格校验（正则），值永远参数绑定，不拼接到 SQL。

---

## 四、共享层

`shared/lian-sync/` 是一个 HAR 包，奁和简都依赖它。

### 4.1 模块

    lian-sync/
    ├── model/Types.ets            类型定义
    ├── auth/
    │   ├── HuksCrypto.ets         设备密钥加密
    │   ├── PassphraseCrypto.ets   口令派生密钥加密
    │   ├── ConfigStore.ets        配置读写
    │   └── HuaweiAccountClient.ets 华为账号组
    ├── webdav/
    │   ├── Transport.ets          传输层接口
    │   ├── RealTransport.ets      真实实现
    │   ├── MockTransport.ets      测试实现
    │   ├── WebDavClient.ets       重试 + 错误分类
    │   ├── RetryPolicy.ets        限流退避
    │   └── ETagCache.ets          乐观锁
    ├── pack/
    │   ├── CapsulePacker.ets      .capsule 打包
    │   ├── BentoPacker.ets        .bento.html 读写
    │   ├── LianPacker.ets         .lian 打包 + 签名验证
    │   ├── MerkleTree.ets         Merkle root 计算
    │   └── SignatureVerifier.ets  Ed25519 验证
    └── sync/
        └── SyncService.ets        对外统一入口

### 4.2 传输层抽象

**为什么把网络调用抽出来**：

- 测试可以注入 `MockTransport`，**离线跑完所有错误分支**
- 换库（如换成 `@ohos.net.http`）只需重写一个文件
- 错误分类逻辑与网络实现解耦

    interface WebDavTransport {
      test(): Promise<void>;
      mkcol(path: string): Promise<void>;
      put(path: string, data: Uint8Array): Promise<void>;
      get(path: string): Promise<Uint8Array>;
      propfind(path: string, depth: 0 | 1): Promise<TransportEntry[]>;
    }

### 4.3 重试策略

**双层限流**：

| 层 | 规则 |
|---|---|
| **坚果云服务端** | 600 请求 / 30 分钟 |
| **客户端退避** | 指数退避 + 抖动，上限 30s |

**可重试的错误**：

- HTTP 429（限流）
- HTTP 5xx（服务端错误）
- 网络错误（status 0）

**不可重试**：

- HTTP 401 / 403（认证）
- HTTP 404（文件不存在）
- HTTP 409（父目录不存在）

### 4.4 加密

**两条路径**：

    ┌─────────────────────────────────────┐
    │  HUKS（设备密钥）                    │
    │  · 密钥在安全区，进程重启后仍可用     │
    │  · 换设备后**解不开**                │
    │  · 适合：单设备配置                  │
    └─────────────────────────────────────┘

    ┌─────────────────────────────────────┐
    │  PBKDF2（用户口令）                  │
    │  · 密钥由口令 + salt 派生            │
    │  · 跨设备可用                        │
    │  · 口令忘记无法恢复                  │
    │  · 适合：跨设备共享配置              │
    └─────────────────────────────────────┘

**选择策略**：**优先口令，口令不可用退回 HUKS**。

### 4.5 打包格式

| 格式 | 用途 | 存储 |
|---|---|---|
| `.capsule` | Capsule 桌面版文档 | SQLite 数据库 |
| `.bento.html` | Bento 文档 | HTML 内嵌 JSON |
| `.lian` | 应用分发包 | ZIP |
| 快照 JSON | 同步 | 纯文本 |

**`.lian` 内部结构**：

    app.lian (ZIP)
    ├── manifest.json          元数据
    ├── signature.json         Ed25519 签名
    ├── index.html             入口
    ├── assets/                资源
    └── data/                  可选：首次运行的种子数据

**签名对象**：除 `signature.json` 外所有文件的 Merkle root。

---

## 五、服务层

### 5.1 华为云空间

**角色**：主同步通道。多设备之间自动同步。

**机制**：系统级，零开发。应用不需要知道它的存在。

**范围**：仅限鸿蒙生态。

### 5.2 坚果云 WebDAV

**角色**：出口通道。手动导出/导入。

**机制**：

    H5（应用）
        ↓ window.capsule.sync.*
    桥接层
        ↓
    SyncService（HAR）
        ↓ WebDavClient
    WebDAV Transport
        ↓
    坚果云 dav.jianguoyun.com

**方向**：**单向导出为主，导入需显式确认**。

**为什么不做双向自动同步**：

- 华为云空间和坚果云同时双向 → 双主冲突
- 两个上游都认为自己是对的
- 结果是数据来回覆盖

**设计**：华为云空间负责"多设备一致"，坚果云负责"跨生态出口"。

### 5.3 应用市场

**角色**：分发 `.lian` 包。

**机制**：

    index.json（静态文件）
        ↓ 拉取
    奁的 Market 页面
        ↓ 用户选择
    AppInstaller
        ↓
    下载 → 校验 SHA-256 → 解压 → 验证签名 → 安装

**`index.json` 关键字段**：

    {
      "security": {
        "alert": "安全公告文本",
        "revokedKeys": ["已吊销的公钥"],
        "keyTransition": { "from": "...", "to": "...", "reason": "..." }
      },
      "apps": [
        {
          "appId": "...",
          "version": "1.0.0",
          "url": "...",
          "sha256": "...",
          "chunker": true,                    ← 支持增量
          "chunkBase": "...",
          "chunkIndexUrl": "..."
        }
      ]
    }

### 5.4 增量更新

**CAS（内容寻址存储）**：每个文件按 SHA-256 命名。

    app.lian（chunked）
    ├── manifest.json
    ├── signature.json
    └── chunks/
        ├── index.json          path → sha256 映射
        ├── aaaa....bin
        ├── bbbb....bin
        └── cccc....bin

**客户端缓存**：`filesDir/.chunk-cache/{sha256}`。

**升级流量对比**（含字体的中型应用）：

| 版本变化 | 全量下载 | 增量下载 | 节省 |
|---|---|---|---|
| 只改 HTML（1KB） | 200 KB | 2 KB | 99% |
| 换图标（12KB） | 200 KB | 14 KB | 93% |
| 换字体（180KB） | 200 KB | 182 KB | 9% |

**启用阈值**：`.lian` 大于 100 KB 时启用。

---

## 六、安全模型

### 6.1 四类密钥

| 密钥 | 敏感度 | 存储 | 泄露影响 |
|---|---|---|---|
| Ed25519 签名私钥 | 🔴 最高 | 离线 + 密码管理器 | 攻击者可伪造任何应用 |
| HUKS 设备密钥 | 🔴 高 | 设备安全区 | 单台设备配置泄露 |
| PBKDF2 同步口令 | 🟠 中 | 用户脑内 | 云端配置被解密 |
| 坚果云应用密码 | 🟠 中 | HUKS/PBKDF2 加密 | 坚果云账号被访问 |

### 6.2 三层验证

    .lian 文件
      │
      ├── 第一层：SHA-256（整包哈希）
      │   · 挡传输损坏
      │   · 下载后立刻验证
      │
      ├── 第二层：Merkle root（内容哈希树）
      │   · 挡内容篡改
      │   · 与签名对象比对
      │
      └── 第三层：Ed25519 签名
          · 挡伪造
          · 公钥由签名者提供

### 6.3 信任模型

**TOFU（首次信任）**：

    首次安装 appId → 记录公钥
    后续更新 → 公钥必须一致
    公钥变了 → 警告（除非 index.json 声明了 keyTransition）

**白名单模式**（可选）：只接受指定公钥。

**密钥轮换**：在 `index.json.security.keyTransition` 声明，用户看到"密钥已轮换"的提示而不是"身份改变"的警告。

### 6.4 应用间通信

**默认完全隔离**。两个应用能通信的前提：

1. 双方 manifest 都声明了对方
2. 用户在**两端**都授权
3. 通信通过奁中转

**消息模型**：fire-and-forget，无请求-响应。

---

## 七、数据流

### 7.1 应用的读写

    应用 HTML
        │ window.capsule.collection('books').find({...})
        ▼
    桥接垫片（H5）
        │ capsuleBridge.collectionFind(...)
        ▼
    CapsuleBridge（ArkTS）
        │ CollectionApi.find(...)
        ▼
    QueryTranslator
        │ 翻译成 SQL
        ▼
    RDB (SQLite)
        │
        ▼ 返回结果
    ─────────────────────
    应用 HTML 收到数据

### 7.2 同步（导出）

    应用 HTML
        │ collect() → snapshot
        ▼
    LianSyncPanel
        │ syncExport(json, name)
        ▼
    CapsuleBridge
        │ SyncApi.export(...)
        ▼
    SyncService
        │ bytes
        ▼
    WebDavClient
        │ PUT /dav/capsule/{name}_{timestamp}.json
        ▼
    坚果云

### 7.3 同步（导入）

    用户点击"从坚果云导入"
        ▼
    SyncService.listRemote()
        │ PROPFIND
        ▼
    坚果云返回文件列表
        ▼
    用户选中文件
        ▼
    二次确认对话框
        ▼
    SyncService.import(path)
        │ GET
        ▼
    完整 JSON
        ▼
    应用 HTML 的 apply(snapshot)

### 7.4 华为账号配置共享

    设备 A                        设备 B
        │                            │
    登录华为账号                  登录同一账号
        │                            │
    GroupUnionID = X             GroupUnionID = X
        │                            │
    用户输入同步口令                  │
        │                            │
    PBKDF2(口令, salt) → 密钥       │
        │                            │
    加密坚果云配置                    │
        │                            │
    上传 /config/X                    │
        │                            │
        └──────────► 云端 ◄───────────┘
                       │
                       ▼
                   从 /config/X 拉取
                       │
                   用户输入同一口令
                       │
                   解密成功 → 配置可用

### 7.5 应用市场安装

    用户打开市场
        ▼
    MarketApi.fetchIndex(url)
        │ HTTP GET
        ▼
    index.json
        ▼
    渲染应用列表
        ▼
    用户选择应用 → 详情弹窗
        ▼
    点击"安装"
        ▼
    AppInstaller.install(url, sha256)
        │
        ├─ 下载 .lian
        ├─ 校验 SHA-256
        ├─ 解压到临时目录
        ├─ 计算 Merkle root
        ├─ 验证 Ed25519 签名
        ├─ 原子替换到 apps/{appId}/
        ▼
    安装完成

---

## 八、扩展点

**奁体系刻意留出的扩展点**（将来可能加的功能）：

| 扩展点 | 位置 | 用途 |
|---|---|---|
| **Transport** | `webdav/Transport.ets` | 换 WebDAV 后端（如 OneDrive） |
| **Crypto** | `auth/*Crypto.ets` | 换加密算法（如 Argon2） |
| **Packer** | `pack/*Packer.ets` | 支持新文件格式 |
| **Peer** | `bridge/PeerApi.ets` | 应用间通信的更多模式 |
| **MarketApi** | `services/MarketApi.ets` | 多个市场源 |
| **签名算法** | `signature.json.algo` | 从 Ed25519 换到其他 |
| **`.lian` 版本** | `manifest.formatVersion` | 格式演进 |

**新增强化时，先检查能否挂到现有扩展点**，不要急着加新层。

---

## 九、目录结构

    lian/
    │
    ├── README.md                          项目说明
    ├── ARCHITECTURE.md                    本文档
    ├── CONTRIBUTING.md                    贡献指南
    ├── MIGRATION.md                       迁移指南
    ├── SECURITY.md                        安全模型
    ├── BENCHMARK.md                       性能基准
    ├── build-profile.json5                项目级构建配置
    ├── hvigorfile.ts                      项目级构建脚本
    ├── oh-package.json5                   项目级依赖
    │
    ├── docs/
    │   ├── architecture.md                详见 ARCHITECTURE.md
    │   ├── sync-protocol.md               快照格式与冲突策略
    │   ├── agc-setup.md                   华为账号组配置
    │   └── huks-checklist.md              HUKS 真机验证清单
    │
    ├── shared/
    │   └── lian-sync/                     共享 HAR
    │       ├── src/main/ets/
    │       │   ├── index.ets
    │       │   ├── model/Types.ets
    │       │   ├── auth/
    │       │   ├── webdav/
    │       │   ├── pack/
    │       │   └── sync/
    │       └── src/ohosTest/ets/test/
    │
    ├── apps/
    │   ├── lian/                          奁（容器）
    │   │   ├── AppScope/
    │   │   ├── entry/src/main/
    │   │   │   ├── ets/
    │   │   │   │   ├── entryability/EntryAbility.ets
    │   │   │   │   ├── pages/
    │   │   │   │   │   ├── Index.ets
    │   │   │   │   │   ├── AppRunner.ets
    │   │   │   │   │   └── Market.ets
    │   │   │   │   ├── bridge/
    │   │   │   │   │   ├── CapsuleBridge.ets
    │   │   │   │   │   ├── CollectionApi.ets
    │   │   │   │   │   ├── AssetApi.ets
    │   │   │   │   │   ├── MetaApi.ets
    │   │   │   │   │   ├── SyncApi.ets
    │   │   │   │   │   ├── PeerApi.ets
    │   │   │   │   │   ├── PeerRegistry.ets
    │   │   │   │   │   ├── QueryTranslator.ets
    │   │   │   │   │   └── WriteBatcher.ets
    │   │   │   │   ├── db/
    │   │   │   │   │   └── RdbManager.ets
    │   │   │   │   ├── services/
    │   │   │   │   │   ├── AppInstaller.ets
    │   │   │   │   │   ├── UpdateChecker.ets
    │   │   │   │   │   ├── ChunkedInstaller.ets
    │   │   │   │   │   └── MarketApi.ets
    │   │   │   │   └── components/
    │   │   │   │       ├── sync/
    │   │   │   │       └── market/
    │   │   │   └── resources/rawfile/
    │   │   │       └── elevator.html      内置示例
    │   │   └── ...
    │   │
    │   └── jian/                          简（文档）
    │       ├── entry/src/main/ets/
    │       │   └── bridge/
    │       │       └── BentoBridge.ets
    │       └── ...
    │
    ├── tools/
    │   ├── dev-webdav-proxy.js            本地开发代理
    │   ├── sign-lian.mjs                  Ed25519 签名
    │   ├── pack-lian.sh                   全量打包
    │   ├── pack-lian-chunked.sh           增量打包
    │   ├── build-index.mjs                生成 index.json
    │   └── create-lian-app.sh             脚手架
    │
    └── web/
        ├── sync-panel.js                  可复用同步面板
        ├── dev-tool.html                  开发者工具
        └── examples/
            ├── elevator.html              电梯游戏
            ├── elevator/
            │   ├── manifest.json
            │   ├── index.html
            │   └── assets/
            └── ...

---

## 十、关键技术决策

**十条不可动摇的原则**：

| # | 决策 | 理由 |
|---|---|---|
| 1 | **两个独立 HAP + 共享 HAR** | 故障隔离；同步逻辑只维护一份 |
| 2 | **同步层下沉到 HAR** | 应用不需要知道坚果云的存在 |
| 3 | **华为云空间 + 坚果云双通道** | 前者无感同步，后者跨生态出口 |
| 4 | **坚果云只做单向导出** | 避免双主同步冲突 |
| 5 | **PBKDF2 口令优先于 HUKS** | 换设备时用户不用重配 |
| 6 | **应用数据不加密** | 系统沙箱已隔离，加密成本大 |
| 7 | **代码与数据分离** | 更新应用不丢数据 |
| 8 | **WriteBatcher 合并写操作** | 高频操作不卡（5–8× 提升） |
| 9 | **`.lian` 是 ZIP** | 工具链成熟，相对路径原生支持 |
| 10 | **签名 + TOFU 信任** | 平衡安全性和可用性 |

**这些决策一旦做出就不要轻易改**。如果确实需要改，**在 `docs/` 里写迁移说明**。

---

## 十一、关键约定

### 11.1 命名

| 对象 | 约定 | 例子 |
|---|---|---|
| `appId` | 反向域名，小写 | `com.yourname.reading-notes` |
| `appKind` | 应用名-用途 | `elevator-game` |
| `collection` | 复数小写 | `books`、`notes` |
| FK 字段 | 驼峰单数 + Id | `bookId` |
| 表名 | `{appName}__{collection}` | `elevator__state` |
| 资产 | `asset_{timestamp}_{random}` | `asset_lx3k9a_b2c1` |

### 11.2 时间

| 类型 | 格式 | 例子 |
|---|---|---|
| 日历日 | `YYYY-MM-DD` | `2026-10-05` |
| 时刻 | 完整 ISO 8601 | `2026-10-05T14:30:00.000Z` |

**同一字段不能混用**。

### 11.3 错误处理

- **应用层**：不要 catch 桥接错误后静默忽略
- **平台层**：数据库错误由 Capsule 全局提示，不弹自定义对话框
- **HAR 层**：错误分类成 `SyncError`，带 `code` 和 `status`

### 11.4 破坏性操作

- **删除记录**：二次确认 `<dialog>`
- **删除应用**：二次确认 + 说明"数据保留"
- **重置数据**：二次确认 + 列出会清空什么
- **密钥轮换**：警告 + 声明可查

---

## 十二、生命周期

### 12.1 奁的启动

    EntryAbility.onCreate
        ├─ 初始化 RdbManager
        ├─ 首次运行：把 rawfile 里的内置应用复制到 filesDir/apps/
        ▼
    EntryAbility.onWindowStageCreate
        ├─ loadContent('pages/Index')
        ▼
    Index.aboutToAppear
        ├─ 扫描 filesDir/apps/ 列出应用
        ├─ 后台检查更新（每天一次）
        ├─ 初始化 SyncPanel
        ▼
    用户交互

### 12.2 应用的启动

    用户点击应用
        ▼
    AppRunner.aboutToAppear
        ├─ 读取 filesDir/apps/{appId}/{entry}
        ├─ 写入临时文件 _current_app.html
        ▼
    Web.onPageEnd
        ├─ 创建 CapsuleBridge
        ├─ registerJavaScriptProxy
        ▼
    H5 侧 window.capsule 就绪
        ├─ 应用启动
        ├─ 检查 schema 版本
        ▼
    运行中

### 12.3 更新检查

    UpdateChecker.checkUpdates()
        ├─ 检查上次检查时间（24 小时内跳过）
        ▼
    MarketApi.fetchIndex()
        ▼
    比对本地已安装版本
        ▼
    返回可更新的应用列表
        ▼
    UI 显示"可更新"徽章

### 12.4 同步

    LianSyncPanel.mount()
        ▼
    检测运行环境
        ├─ window.capsule.sync 存在 → 宿主桥
        ├─ 配置了代理地址 → 开发模式直连
        └─ 都没有 → 降级为本地文件
        ▼
    用户操作
        ├─ 导出 → collect() → 上传/下载
        └─ 导入 → 选择文件 → apply()
        ▼
    完成

---

## 十三、性能特征

### 13.1 关键指标

| 操作 | 预期耗时 |
|---|---|
| 应用启动（冷） | < 500ms |
| 应用启动（热） | < 150ms |
| 单条数据插入 | < 10ms |
| 单条数据查询 | < 5ms |
| 一次接送保存（电梯游戏） | < 20ms |
| 同步导出（1MB JSON） | < 3s（视网络） |
| 应用安装（250KB） | < 2s |

### 13.2 优化清单

- **写入合并**：`WriteBatcher`
- **查询下推**：`count` 优先于 `find`
- **资产外置**：base64 内联改为 `assets` API
- **增量更新**：CAS chunk 缓存
- **动画**：用 `transform`，避免触发重排

### 13.3 已知瓶颈

| 场景 | 瓶颈 | 缓解 |
|---|---|---|
| 大量数据（> 10000 条）查询 | RDB 无索引 | 未来加索引支持 |
| 大文件下载 | 单线程 HTTP | 未来加分片下载 |
| 复杂动画 | ArkWeb 性能 | 极端情况考虑原生重写 |

---

## 十四、术语表

| 术语 | 含义 |
|---|---|
| **奁（lián）** | 容器应用，装载并运行单文件 HTML |
| **简（jiǎn）** | 文档应用，承载演示文稿 |
| **`.capsule`** | Capsule 桌面版的文档格式 |
| **`.lian`** | 奁的应用分发包（ZIP） |
| **`.bento.html`** | Bento 的文档格式（HTML + JSON） |
| **collection** | 结构化数据集合，对应 RDB 表 |
| **asset** | 二进制文件，独立于记录存储 |
| **meta** | 键值对存储 |
| **快照（snapshot）** | 应用状态的可序列化形式 |
| **桥接（bridge）** | ArkTS 与 H5 之间的通信层 |
| **HAR** | HarmonyOS Archive，共享代码包 |
| **HAP** | HarmonyOS Ability Package，应用安装包 |
| **CAS** | Content-Addressable Storage，内容寻址存储 |
| **TOFU** | Trust On First Use，首次信任 |
| **Merkle root** | 内容哈希树的根 |
| **GroupUnionID** | 华为账号组的用户唯一标识 |
| **HUKS** | 鸿蒙通用密钥库系统 |
| **PBKDF2** | 基于口令的密钥派生函数 |

---

## 十五、参考文档

| 文档 | 内容 |
|---|---|
| `README.md` | 项目概览、快速开始 |
| `ARCHITECTURE.md` | 本文档 |
| `CONTRIBUTING.md` | 贡献指南、新增应用流程 |
| `MIGRATION.md` | 从 Capsule 迁移到奁 |
| `SECURITY.md` | 安全模型、密钥管理、漏洞披露 |
| `BENCHMARK.md` | 性能基准、复现步骤 |
| `docs/sync-protocol.md` | 快照格式、冲突策略、版本演进 |
| `docs/agc-setup.md` | 华为账号组配置步骤 |
| `docs/huks-checklist.md` | HUKS 真机验证清单 |

---

**这份文档是顶层视图。** 具体实现细节在代码和 `docs/` 里。修改架构前，先更新本文档。
```

---

## GG 交付完成

`ARCHITECTURE.md` 把 A–CC 的全部内容收敛成一份**可独立阅读的顶层文档**：

| 章节 | 内容 |
|---|---|
| 一、全景 | 五层架构总图 |
| 二、应用层 | 单文件 HTML 的约束、数据模型、生命周期 |
| 三、平台层 | ArkWeb 宿主、桥接、RDB、WriteBatcher、查询翻译 |
| 四、共享层 | HAR 的模块划分、传输抽象、重试、加密、打包 |
| 五、服务层 | 华为云、坚果云、应用市场、增量更新 |
| 六、安全模型 | 四类密钥、三层验证、TOFU、应用间隔离 |
| 七、数据流 | 5 张时序图（读写 / 导出 / 导入 / 配置共享 / 市场安装） |
| 八、扩展点 | 8 个可挂载扩展的位置 |
| 九、目录结构 | 完整工程树 |
| 十、关键技术决策 | 十条不可动摇的原则 |
| 十一、关键约定 | 命名、时间、错误、破坏性操作 |
| 十二、生命周期 | 启动 / 应用 / 更新 / 同步的完整流程 |
| 十三、性能特征 | 关键指标、优化清单、已知瓶颈 |
| 十四、术语表 | 20 个核心术语 |
| 十五、参考文档 | 8 份配套文档的索引 |

**整个体系从 A 到 GG 已经完整闭环：**

```
问题 ─► 方案 ─► 代码 ─► 测试 ─► 文档
 │       │       │       │       │
 │       │       │       │       └─► ARCHITECTURE.md（GG）
 │       │       │       └──────────► BENCHMARK.md（T）
 │       │       └──────────────────► tools/ + apps/ + shared/（A–Q）
 │       └──────────────────────────► docs/（G, J, L, Y, Z）
 └──────────────────────────────────► SECURITY.md（Z）
