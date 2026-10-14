# 奁（lián）

> 古代的一种漆器盒子。盒子本身不重要，装进去的东西才重要。

**奁是一个单文件 HTML 应用的容器**，跑在 HarmonyOS 上。

它把散落的 `.html` / `.capsule` / `.bento.html` 文件装进一只盒子：统一地
存、统一地跑、数据留在本地。导入一个文件就得到一个应用，不需要安装、不需要
联网、不需要账号。

```
┌─────────────────────────────────────────┐
│  奁（容器）                              │
│  ├─ ArkWeb 宿主 + lian:// 资源服务       │
│  ├─ 桥接：window.capsule（存储/资产/设置）│
│  ├─ 每个应用独立沙箱 + 独立权限开关       │
│  └─ 应用们：                          │
│      · 相册.capsule                      │
│      · 汉字笔画.bento.html               │
│      · 会议纪要.html                     │
└─────────────────────────────────────────┘
```

## 当前状态

**已在真机验证**（华为 Mate 60 Pro / API 26）。已验证的部分：

| 能力 | 证据 |
|---|---|
| `lian://` 自定义 scheme + 资源服务 | 页面加载、`/v1/design-system.css` 生效 |
| 桥接注入 `window.capsule` | `collection` / `assets` / `meta` 三组 API |
| RDB 泛型表 + SQLite JSON1 | `json_extract` / `json_patch` / `changes()` 全可用 |
| 进程被杀后数据仍在 | `_id` 跨重启一致 |
| 三种格式导入 | `.capsule`（含存档）/ `.bento.html` / `.html` |
| 导出（三条路径） | 桥接保存 / `<a download>` / 长按卡片导出 |
| 分享面板接入 | 从文件管理器「分享给奁」直接导入 |
| 按应用关联网 | CSP 层面拦截，实测 `connect-src 'none'` 时请求 4ms 内失败 |
| bento 运行时更新 | 篡改字节 → 更新 → 逐字节还原一致 |

**还没做的**：`.capsule` 里的资产导出。（网盘同步已落地；1.0.5 起
`services/DataExport` 提供不经过网络的整机导出 / 导入；应用市场那条线
1.0.0–1.0.4 各因审核意见打回过，最新一轮见 `replay/1.0.4.md` 与 `TODO.md`。）

## 两个分支

和咿呀毅芽同一套：**`harmony`（自用主线）** 与 **`harmony-market`（提审）**。
两分支的代码差异只有一处 —— `entry/src/main/ets/services/Cap.ets` 里的
`ONLINE`（自用 true / 市场 false），提审分支另需去掉 `module.json5` 的
INTERNET 权限。市场版是**纯本地单机**：没有网盘同步、没有「更新运行时」，
数据搬迁走「设置 → 数据备份」的导出 / 导入。

```bash
# 提审包（必须在 harmony-market 上；自用分支上跑会被脚本拒绝）
apps/lian/tools/build-and-sign.sh --release
```

改动市场分支时：正常在 `harmony` 上提交，然后 `git checkout harmony-market
&& git merge harmony`，冲突**只该出现在 Cap.ets**（那是唯一的长期差异）。

## 构建

需要 HarmonyOS SDK（命令行工具即可，不必装 DevEco Studio）和 Java。

```bash
# 1）取设计系统 —— 必须先做这一步，它不是本仓库的文件
node tools/fetch-design-system.mjs

# 2）编译 + 签名
cd apps/lian
./tools/build-and-sign.sh            # 编译 + 调试签名
./tools/build-and-sign.sh --install  # 顺便装到连着的设备
./tools/build-and-sign.sh --release  # 发布包（市场提审用，含 .app 整包）
```

签名材料需要先准备一次，步骤见 `apps/lian/signature/README.md`。
**签名目录不进版本库**（`signature/*` 已 gitignore）。

### 第 1 步为什么是必需的

`design-system.css` 是**应用和宿主之间的契约**：奁里每个应用都按这套设计
token 写 CSS，宿主得提供同一份定义，样式才成立。

它**不是这个项目的代码** —— 是从桌面版 Capsule 的安装包里提取的资源，
属于别人的产品，所以不进这个公开仓库。`tools/fetch-design-system.mjs`
会从你本地的安装包里把它取出来，用法见脚本头部注释。

缺了它工程照样能编译，只是**导入的应用会整片样式失效**（间距、字号、圆角
全没，内容贴到边上）—— 原因是 `var()` 未定义会让整条 CSS 声明作废。
详细分析见 `NOTES.md` 四之五。

## 奁应用长什么样

**就是一个 HTML 文件。** 奁目前支持三种：

| 格式 | 来源 | 数据在哪 |
|---|---|---|
| `.capsule` | Capsule 打包的应用（SQLite 库，含界面 + 存档） | 库内的表 |
| `.bento.html` | bento 文档（自包含，含编辑器运行时） | 文件自己 |
| `.html` | 普通单文件网页 | 容器提供的存储 |

### 在浏览器里也能跑

应用检测 `window.capsule` 是否存在，不存在就降级到 `localStorage` ——
同一个文件双击打开就是个网页，拖进奁里就是个应用。

```js
const store = window.capsule
  ? window.capsule.collection('items')
  : /* localStorage 适配层 */;

await store.insert({ title: '买牛奶', priority: 3 });
const urgent = await store.find({ priority: { $gte: 3 } }, { sort: { priority: -1 } });
await store.update({ _id: id }, { title: '买燕麦奶' });   // 合并，不是替换
await store.delete({ _id: id });                          // 软删除

await window.capsule.meta.set('schemaVersion', '2');
const asset = await window.capsule.assets.add({ belongsTo: id, file });
img.src = asset.url;                                      // lian://asset/xxx
```

### 两条硬约束

```html
<!-- 1. 声明需要的容器 API 版本 -->
<meta name="capsule-api-version" content="1">

<!-- 2. 用设计系统（由宿主提供，不要自己引 CDN） -->
<link rel="stylesheet" href="/v1/design-system.css">
```

**不能引用外部 CDN。** 奁给每个应用下发内容安全策略（CSP），`script-src` 和
`style-src` 都不含外部域 —— 引 `cdn.tailwindcss.com` 这类会被直接拦掉。
应用必须是自包含的，这是设计要求，不是配置问题。

> 需要内联的第三方库时，把它们打进 HTML 里（monolith 离线化）。
> 75 个可参考的排版模板见 [html-anything](https://github.com/nexu-io/html-anything)，
> 其中约一半是自包含的。`tools/pack-capsule.mjs` 可以把一个模板目录打成
> `.capsule`。

## 版本编号

从 **0.1.0** 起步，每次改动 +0.0.1。两处要一起改：

| 位置 | 字段 |
|---|---|
| `apps/lian/AppScope/app.json5` | `versionName` + `versionCode` |
| git | `git tag v0.1.15` |

`versionCode` 用 `major*1000000 + minor*1000 + patch` 编码 semver，每次补丁版
正好 +1：`0.1.0 → 1000`、`0.1.1 → 1001`、`0.2.0 → 2000`。

> **⚠️ 只能增不能减。** HarmonyOS 拒绝安装 `versionCode` 更低的包，报
> `install version down`（9568263）。定这套编号时踩过一次：从占位值
> `1.0.0 / 1000000` 改到 `0.1.0 / 1000` 是**降级**，只能卸载重装
> （`hdc uninstall com.songwupei.lian`），代价是丢掉容器沙箱里的数据。
> 换编号方案时先确认新方案的最小值大于上一版的 `versionCode`。

## 隐私

**奁不收集任何信息**，没有账号、没有统计、没有崩溃上报，也没有自己的服务器。
你导入的文件和数据全部留在这台设备上。

完整政策：<https://songwupei.codeberg.page/lian-harmony/privacy/>

## 目录

```
lian-app/
├── apps/lian/          奁（容器）—— 独立的 hvigor 工程
│   ├── entry/src/main/ets/
│   │   ├── bridge/     桥接：collection / assets / meta
│   │   ├── db/         RDB 泛型表 + WriteBatcher
│   │   ├── services/   导入导出、权限、主题、运行时更新
│   │   ├── web/        scheme 路由、垫片注入、CSP
│   │   └── pages/      Index / AppRunner / AppPermissions / Settings
│   └── tools/          该工程自己的构建脚本
├── shared/lian-sync/   共享 HAR（同步/加密/打包）—— 占位，未实现
├── docs/               设计文档
├── tools/              仓库级工具
├── NOTES.md            实现记录：与设计文档的偏离 ← 动代码前先看
├── TODO.md             待办（含已知缺口）
├── UPGRADE.md          升级操作手册：改版号 / 装机 / 出包提审
└── HANDOFF.md          恢复工作的步骤
```

## 文档

| 文档 | 内容 |
|---|---|
| `NOTES.md` | **动代码前先看** —— 8 条设计偏离、9 个 ArkTS 陷阱、真机上才暴露的问题 |
| `TODO.md` | 待办与已知缺口（诚实列出没做的部分） |
| `UPGRADE.md` | 升级操作手册 —— 版本号规矩、覆盖安装语义、出包提审、装完验什么 |
| `docs/ARCHITECTURE.md` | 顶层架构 |
| `apps/lian/signature/README.md` | 签名材料生成 |

## 许可

代码见 `LICENSE`。**注意**：`design-system.css` 不属于本仓库，见上文。
