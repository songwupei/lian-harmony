# 奁 · 桌面版

> 盒子本身不重要，装进去的东西才重要。

奁（lián）的桌面宿主：把 `.html` / `.bento.html` / `.capsule` 装进一只盒子，
统一地存、统一地跑、数据留在本地。跑在 Linux、Windows、macOS 上。

这是**第三个宿主实现**，不是把手机 UI 搬过来：

| 端 | 宿主 | 界面 | 状态 |
|---|---|---|---|
| 鸿蒙 | ArkWeb + ArkTS | ArkUI | 1.1.7 |
| Android | WebView + Kotlin | Jetpack Compose | 1.1.5 |
| **桌面** | **WebView + Rust（Tauri 2）** | **Svelte** | **1.2.0** |

三端**共用同一份** `capsule-shim.js`：应用 HTML 一行不改，桥接契约、
`appId` 生成规则、SQLite 表结构、网盘快照格式全部一致。

## 目录

```
desktop/
├── src/                 Svelte 界面：应用库、设置、（后续）同步
├── src-tauri/
│   └── src/
│       ├── lib.rs       命令注册、窗口创建、自检
│       ├── scheme.rs    lian:// 虚拟源（路由 + MIME + 越界拦截）
│       ├── inject.rs    垫片注入 + CSP + 桥接适配层
│       ├── bridge.rs    桥接方法分派、fileSave、diagnostics
│       ├── docs.rs      collection 增删改查 + 查询翻译
│       ├── assets.rs    附件（元数据在库，字节在文件系统）
│       ├── meta.rs      meta 键值 + injectUi
│       ├── import.rs    三种格式导入
│       ├── bento.rs     Bento 运行时块
│       ├── db.rs        表结构、权限
│       └── paths.rs     数据目录布局、路径安全
├── resources/           从鸿蒙工程同步（不进版本库）
├── tests/bridge.html    桥接自检页
└── tools/sync-resources.mjs
```

## 数据在哪

```
<app_data_dir>/
├── apps/<appId>/            应用代码 + manifest.json
├── assets/<appId>/          附件字节
├── databases/lian.db        所有应用共用的 SQLite
├── .history/                同步历史
└── import/                  自动导入目录
```

`<app_data_dir>` 在 Linux 是 `~/.local/share/com.songwupei.lian`，macOS 是
`~/Library/Application Support/com.songwupei.lian`，Windows 是
`%APPDATA%\com.songwupei.lian`。

**应用代码和数据分开**：重新导入一个应用只动 `apps/`，`assets/` 和库里的行
都不碰。移除应用也只删代码 —— 数据留着，重新导入就回来了。

## 三个必须对齐的东西

改这三样之前先想清楚，它们会同时影响三端：

1. **`capsule-shim.js`** —— 唯一来源是鸿蒙工程的 `rawfile/v1/`。桌面端
   注入时只多一层适配（`inject.rs` 的 `ADAPTER`），把 Tauri 的异步 IPC
   桥成垫片要的「同步调用 + 回调 ID」协议。
2. **`appId` 规则** —— `html.app-<hash8>` / `bento.app-<hash8>` /
   `capsule.app-<hash8>`，哈希是 djb2 按 UTF-16 码元。**同一份文件在手机和
   桌面上必须得到同一个 appId**，否则同步时它们是两个应用。
3. **表结构与快照格式** —— 见 `db.rs` 的 DDL 和 `sync/` 的实现。

## 构建

前置：Node 22+、Rust 1.77+，以及 Linux 上的 WebKitGTK 开发包。

```bash
# 1) 运行时资源（垫片 / 设计系统 / Bento 快照）
#    唯一来源是鸿蒙工程，每次构建前同步一次
node tools/sync-resources.mjs

# 2) 前端依赖。**注意 --include=dev**：环境里 NODE_ENV=production 时
#    npm 会跳过 devDependencies，之后 vite/tauri 都找不到
npm install --include=dev

# 3) 开发
npm run desktop

# 4) 出包
npm run bundle                                  # 当前平台
npx tauri build --bundles deb,appimage          # Linux
npx tauri build --bundles nsis                  # Windows
npx tauri build --target universal-apple-darwin # macOS
```

Linux 出包会得到 `src-tauri/target/release/bundle/deb/lian_<ver>_amd64.deb`
（1.2.0 实测 **3.8 MB**，依赖只有 `libwebkit2gtk-4.1-0` 和 `libgtk-3-0`）。

同一条流水线还有两种产物：

```bash
./tools/portable.sh                 # tar.gz，解压即用（任何发行版）
cd packaging/arch && makepkg -f     # Arch 本地包（pkg.tar.zst）
```

完整出包/发版流程、版本号要改哪五处、CI 的 `LIAN_DESIGN_CSS_B64`
怎么生成，都在 [`docs/RELEASE.md`](docs/RELEASE.md)。

两个打包期的坑：

1. **deb 打包会去 GitHub 下载一个 GStreamer 插件**（`libgsttauriasset`，
   给 WebKit 放音视频用）。网络不通时打包会失败，而且错误发生在**编译成功
   之后**，看起来像编译挂了。可以手动把插件放到
   `$XDG_CACHE_HOME/tauri/gstreamer-1.0/x86_64/libgsttauriasset.so`。
2. **`NODE_ENV=production` 的环境里 `npm install` 会跳过 devDependencies**，
   之后 vite/tauri 全找不到。用 `npm install --include=dev`。

`design-system.css` 不在版本库里（它是 Capsule 的资源）。克隆之后先跑一次：

```bash
node ../../tools/fetch-design-system.mjs
```

缺了它工程照编，但**所有应用的间距/字号/圆角会整片失效** —— 因为 `var()`
未定义会让整条声明作废。症状看起来像「界面坏了」，很难联想到打包时少了
一个 CSS。

## 自检

```bash
cargo build --bin lian-desktop
./src-tauri/target/debug/lian-desktop \
  --data-dir /tmp/lian-selftest \
  --selftest tests/bridge.html
```

它会把测试页当普通应用导入、打开，等页面把结果写进 `#out`，然后把文本打到
stdout 并按结果退出（全过 → 0）。覆盖 15 项：`window.capsule` 存在、
`native.getInfo`、insert / find / `$gte` + sort、update 合并、软删、meta、
localStorage、assets 增删读、资产 URL 可请求、diagnostics。

桌面端没有屏幕可看，所以让它自己汇报 —— 这也让 CI 能跑同一套断言。

## 网盘同步（M2）

用标准 WebDAV（坚果云、Nextcloud…）把盒子同步到网盘，**和手机端共用同一个目录**：

```text
<服务器>/<目录名，默认「奁」>/
├── lian-sync.json              归属标记
├── data/<appId>.json           每应用一份快照（canonical，无尾随换行）
├── apps/<appId>/               index.html + manifest.json
├── assets/<appId>/<assetId>    附件字节（远端只增不删）
└── .history/<appId>/           覆盖前的旧快照，每应用留 3 版
```

界面：顶栏 `⇅` → 填地址 / 账号 / 应用密码 / 目录名 → 测试连接 → 保存 →
立即同步。配置在 `<data>/sync.json`，密码在 `<data>/.davpass`（0600）。

命令行（便于排查和 CI）：

```bash
./src-tauri/target/debug/lian-desktop \
  --data-dir ~/.local/share/com.songwupei.lian \
  --dav-sync /tmp/sync.json     # {"url":...,"user":...,"password":...,"dir":"奁"}
```

一轮同步的顺序（和契约 §7.4 一致）：校验根目录 → PROPFIND 拿 etag →
逐应用「读远端 → 对齐代码 → 生成本机快照 → 合并 → 文本相同就不 PUT →
否则带 If-Match PUT → 覆盖前存历史 → 对齐附件 → 写回本机」。**先远端后本机**
是刻意的：中途崩溃最坏是白做一轮，反过来的话本机会以为已经同步好了。

跳过条件（稳态零字节）：远端 etag 与账本相同，且本机指纹（doc/asset/代码）
与账本相同 —— 连 GET 都不发。

### 备份（STD-001）

设置页有「导出备份 / 从备份恢复」。文件是 `奁-备份-YYYY-MM-DD.json`，
信封和 payload 逐字照标准，**手机端能直接恢复**：

```json
{"magic":"songwupei-backup","envelope":1,"app":"lian","appName":"奁",
 "appVersion":"1.2.0","exportedAt":"…","device":"…",
 "payloadKind":"lian.snapshot","payloadVersion":1,
 "payload":{"apps":[{"appId":"…","manifest":"…","html":"…","snapshot":"…",
                     "assets":[{"id":"…","mime":"…","bytes":70,"data":"<base64>"}]}]}}
```

应用详情里还有「导出为 .capsule」：按 Capsule 的 9 张表逐字建库，写
`app_meta` / `app_ui` / `doc_storage` / `doc_records`，收尾做 WAL checkpoint
并断言文件装得下 HTML。附件不导出（和鸿蒙一致，三张附件表建出来是空的）。

导入走**和网盘同步同一套** `merge` / `apply_to_local`：只在本机没有这个应用
时才铺代码，数据按 LWW 合并，附件先落字节再写行。拿错应用的备份会被拒绝并
说明该去哪个应用恢复。命令行：`--export-backup <path>` / `--import-backup <path>`。

### 历史与回滚

每次覆盖远端之前，旧快照会先写进 `.history/<appId>/<stamp>.json`，每应用留
3 版。应用详情里有「历史版本」：列出网盘上的版本，点两次「恢复」写回本机。

回滚**只动本机**，并且遵守契约 §7.12 的三条：写回的行时间戳盖成 `now`
（否则下一轮又输给当前版本）、本机有但历史里没有的行立墓碑（否则数据比那一
版还多）、清掉 `etag` / `fp` 账本（否则下一轮同步会以为「两侧都没动」而
整个跳过）。下一轮同步会把回滚结果推上去。

### 已知偏差

- **密码没有进系统钥匙串**：存在 `<data>/.davpass`（0600）。Linux 上要走
  secret-service，无头/精简环境常常没有，先这样，凭据文件的权限就是边界。
- 代码版本（`<stamp>/` 目录）的历史会写，但界面只列数据快照；代码回滚还没
  做入口。

## 测试

```bash
# 桥接自检：15 条断言，全过才退出 0
./tools/selftest.sh

# 同步端到端：起一个本地 WebDAV，跑「上传 → 手机改远端 → 合并 → 稳态零写入
# → 第二台设备双向收敛 → 附件字节 → 历史快照」
./tools/sync-e2e.sh

# 备份端到端：导出 → 全新设备导入 → 重复导入零变化 → 别人家的备份被拒
./tools/backup-e2e.sh

# 权限执行层：未授权时 fetch 被 CSP 拦下，授权后能拿到 pong
./tools/network-e2e.sh

# 单元测试：含手机端 TS 实现生成的 canonical / merge 样例逐字节对拍
cd src-tauri && cargo test --lib

# 单测里那两组交叉样例由手机端实现生成：
#   node --experimental-strip-types tools/gen-canonical-fixtures.mjs
# 覆盖 UTF-16 排序（emoji vs U+FFFD）、控制字符转义、meta 墓碑、
# 双向 LWW 与 conflicts 计数。改 canonical/merge 之后重跑一次，样例要一起更新。
```

`tools/mock-dav.py` 是最小 WebDAV 服务器，只服务测试。要连真网盘，用上面的
`--dav-sync`。

## 和手机端的差异

| 项 | 手机 | 桌面 |
|---|---|---|
| 虚拟源 | `lian://<appId>/` | `lian://localhost/app/<appId>/` |
| 资产 URL | `lian://asset/<id>` | `lian://localhost/asset/<appId>/<id>` |
| 桥接传输 | JS Proxy / `addJavascriptInterface` | Tauri IPC + 适配层 |
| 隔离 | 每应用独立 sandbox | 同进程；`lian://` 路径 + CSP 是硬边界 |
| 权限 | 系统级 | 只剩 CSP（`connect-src`）有约束力 |

桌面端把 appId 放进路径而不是 host，是因为 Windows 的 WebView2 只认
`http(s)`，Tauri 会把自定义 scheme 改写成 `http://<scheme>.localhost`，
host 位置留不住；路径位置三端稳定，根绝对路径 `/v1/...` 也仍然能解析。

## 已知限制

- 未签名：Windows SmartScreen 会拦，macOS 首次打开要右键或
  `xattr -dr com.apple.quarantine`。
- 权限模型比手机弱：同进程，能兜住的是 CSP 和路径拦截，不是系统沙箱。
- `.capsule` 是**导入副本**，不是原地打开。之后在 Capsule 里改原文件，
  两侧会分叉 —— 要同步得重新导入。
- Bento 文档内更新已实现；在线拉新运行时的「检查更新」入口还没做。
