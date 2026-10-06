# 奁 · 简 — 单文件 HTML 应用生态（HarmonyOS）

在 HarmonyOS 上把单文件 HTML 当"应用"跑起来，提供统一的存储、分发、同步能力。

```
lian-app/
├── apps/lian/          奁（容器）—— 独立 hvigor 工程，本次实现的主体
├── apps/jian/          简（文档）—— 占位，未实现
├── shared/lian-sync/   共享 HAR（同步/加密/打包）—— 占位，未实现
├── docs/               设计文档
├── tools/              仓库级工具
├── NOTES.md            实现记录：与设计文档的偏离 ← 动代码前先看这个
├── ds.md               早期设计文档（子集）
└── ds.txt              DeepSeek 分享链接（ARCHITECTURE.md 的来源）
```

## 当前状态

奁的**容器最小闭环**已实现并可编译：

- ArkWeb 宿主 + `lian://` 自定义 scheme + `onInterceptRequest` 资源服务
- 桥接注入（`window.capsule`）—— `collection` / `assets` / `meta` 三组 API 可用
- RDB 单表 `doc_records` + 软删除 + `WriteBatcher` 写合并
- MongoDB 风格查询翻译（`$gt` / `$in` / `$contains` / `$and` / `$or`）
- 首页（应用列表）+ AppRunner + 内置示例应用

**尚未在真机验证。** 三条承重墙假设必须先过 —— 见 `NOTES.md` 第一节。

## 版本

从 **0.1.0** 起步，**每次改动 +0.0.1**（0.1.1、0.1.2……）。攒够一批再加次版本号。

两处要一起改：

| 位置 | 字段 |
|---|---|
| `apps/lian/AppScope/app.json5` | `versionName`（如 `0.1.1`）+ `versionCode` |
| git | `git tag v0.1.1` |

`versionCode` 是整数，用 `major*1000000 + minor*1000 + patch` 编码 semver ——
每次补丁版正好 +1，肉眼能对上：`0.1.0 → 1000`、`0.1.1 → 1001`、`0.2.0 → 2000`。

> **⚠️ 只能增不能减**。HarmonyOS 会拒绝安装 versionCode 更低的包，报
> `install version down`（code 9568263）。定这套编号时踩过一次：从最初的占位值
> `1.0.0 / 1000000` 改到 `0.1.0 / 1000` 是**降级**，只能卸载重装一次
> （`hdc uninstall com.songwupei.lian`），代价是丢掉应用沙箱里的数据 ——
> 手机上的 `.capsule` 之类的用户文件不受影响，它们在应用沙箱外面。
>
> 换编号方案时先确认新方案的最小值大于上一版的 versionCode。

## 构建

```bash
cd apps/lian

# 只编译（不签名）
./tools/build-and-sign.sh --unsigned

# 编译 + 签名 + 装到设备
./tools/build-and-sign.sh --install
```

签名材料需要先准备一次，步骤见 `apps/lian/signature/README.md`。
签名目录不进版本库。

## 开发一个奁应用

一个 `.lian` 应用就是一个 HTML 文件加一个 manifest：

```
myapp/
├── manifest.json
└── index.html
```

`manifest.json`：

```json
{
  "appId": "com.example.myapp",
  "name": "我的应用",
  "version": "1.0.0",
  "entry": "index.html",
  "description": "一句话说明"
}
```

`index.html` 的三条约束（`ARCHITECTURE.md` §2.1）：

```html
<meta name="capsule-api-version" content="1">
<link rel="stylesheet" href="/v1/design-system.css">
<!-- 不能引用外部 CDN，CSP 会拦 -->
```

然后就能用容器 API：

```js
const items = window.capsule.collection('items');

await items.insert({ title: '买牛奶', priority: 3 });
const urgent = await items.find({ priority: { $gte: 3 } }, { sort: { priority: -1 } });
await items.update({ _id: id }, { title: '买燕麦奶' });   // 合并，不是替换
await items.delete({ _id: id });                          // 软删除

await window.capsule.meta.set('schemaVersion', '2');
const asset = await window.capsule.assets.add({ belongsTo: id, file: fileInput.files[0] });
img.src = asset.url;                                       // lian://asset/xxx
```

**同一个文件在浏览器里也能跑** —— 检测 `window.capsule` 是否存在，不存在就降级
到 localStorage。内置示例应用里有完整的适配层写法。

把应用目录放进设备沙箱的 `filesDir/apps/` 下即可（调试期可以 `hdc file send`）。

## 验证

装机后打开奁 → 进入「示例 · 清单」：

- 首页第一屏的**容器自检**面板会列出 `json_extract` / `json_patch` /
  `changes()` 是否可用。**这是最重要的一屏** —— 它决定了存储方案是否成立
- 增删改查，返回后杀掉进程重开，数据应仍在
- 「按优先级筛选」用来验证 `$gte` 在数字/字符串混合字段上的类型正确性

## 相关文档

| 文档 | 内容 |
|---|---|
| `NOTES.md` | 实现记录：8 条偏离 + 5 个文档未覆盖的问题 + 3 个后续阻断点 |
| `docs/ARCHITECTURE.md` | 顶层架构（A→GG 收敛稿） |
| `ds.md` | 早期设计文档 |
| `apps/lian/signature/README.md` | 签名材料生成 |
