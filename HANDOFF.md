# 交接存档

**更新时间**：2026-10-05 22:05
**状态**：容器最小闭环 + localStorage 镜像 + 两种格式导入 + 资产 API
**全部跑通并真机验证**。

三个真实产物都在真机上跑起来了：

- `电梯游戏`（从 `电梯小司机.capsule` 导入）：导入时恢复出存档（71 分 / 5 徽章），
  玩到 78 分 / 6 徽章 / 楼层扩到 20，杀进程重开后**状态是新的而不是回退**
- `认识田字格`（从 `第二课-认识田字格.bento.html` 导入）：**连它自带的编辑器运行时
  一起渲染**，工具栏、幻灯片、放映按钮、缩放控件全部正常
- `示例 · 清单`（内置）：collection / assets / meta 三组 API 全部验证，
  资产从 canvas 生成到 `lian://asset/` 渲染再删除，整条路径通了

---

## 一、怎么恢复工作

**分支**（2026-11-10 起，1.1.0 口径）：`harmony` 是唯一维护线 ——
**自用 + 市场**，`services/Cap.ets` 的 `ONLINE = true`：默认本地存储，
用户主动配置 WebDAV 后才联网；市场版按「联网应用（含用户自配网盘同步）」
申报 APP 备案。`harmony-market` 是 1.0.5 的**纯本地回退线**，已退役，
不再合并、不再用于出市场包；`main` 留在原地没动。

**提审包从 `harmony` 出**，正式提审走 `--release --require-beian`；
`services/Beian.ets` 的备案号空着会被闸门拒绝（2026-11-25 已填
`京ICP备2026072169号-3A`，1.1.5 起放行）。1.0.4 的教训见
`replay/1.0.4.md`，1.1.0 的做法见 `TODO.md` 的 1.1.0 一节。

```bash
# 1. 环境
source ~/harmony/env.sh

# 2. 设备连接（见第四节，USB 线有问题，走无线）
hdc tconn 192.168.43.1:<手机无线调试显示的端口号>

# 3. 编译 + 签名 + 装机 + 启动（自用调试包；在 harmony 分支上）
cd /home/songwp/harmony/apps/lian/source/apps/lian
./tools/build-and-sign.sh --install

# 3'. 提审包（在 harmony 上）：发布签名 + 产物自查 + 备案号闸门
./tools/build-and-sign.sh --release --require-beian

# 4. 自动化验证（不需要设备）
cd /home/songwp/harmony/apps/lian/source
node tools/verify-sql-design.mjs      # 35 项断言，应全绿
```

驱动 UI 用 `hdc shell uinput -T -c <x> <y>`（点击）和 `hdc shell uinput -K -t "<文字>"`（输入）。
截图：`hdc shell snapshot_display -f /data/local/tmp/s.jpeg` + `hdc file recv`。

---

## 二、已完成并**真机验证**的部分

设备：华为 ALN-AL10（Mate 60 Pro），系统 API 26。

| 功能 | 状态 | 证据 |
|---|---|---|
| `lian://` 自定义 scheme + 资源服务 | ✅ | 页面加载、`/v1/design-system.css` 生效 |
| 桥接注入（同步 + 回调模式） | ✅ | 20 个方法可调用，自检面板有输出 |
| RDB 泛型表 + JSON1 扩展 | ✅ | `json_extract: ok(1)` / `json_patch: ok` / `changes(): ok` |
| 增删改查 | ✅ | 写入、查询、排序都正确 |
| 进程被杀后数据仍在 | ✅ | `_id` 跨重启一致 |
| 软删除 + 自动过滤 | ✅ | 删除后重启依然不出现 |
| `$gte` 混合类型行为 | ✅ | 与桌面 SQLite 预测完全一致 |
| JS 对话框接管 | ✅ | confirm 弹 ArkUI 原生框，删除流程走通 |
| **localStorage 镜像** | ✅ | 「第 2 次打开（共 1 个键）」—— 写入跨重启持久化 |
| 内置应用版本感知重铺 | ✅ | 日志 `1.0.0 → 1.0.1`，且**没碰数据** |
| **`.capsule` 导入** | ✅ | `电梯游戏` 出现在首页，代码 + 存档一并恢复 |
| 导入应用的完整闭环 | ✅ | 见下方「电梯游戏验证」 |
| **`.bento.html` 导入** | ✅ | 自包含文档，零适配；真机渲染出编辑器 UI |
| **`assets.add`** | ✅ | canvas → File → base64 过桥 → 落盘 2091 字节 + 建索引 |
| **`assets.list` + `lian://asset/` 渲染** | ✅ | `<img>` 正常显示，MIME 推断正确 |
| **`assets.deleteAll`** | ✅ | 文件与元数据一并清除 |

> **注意**：导入的验证依赖 `rawfile/samples/` 下的示例文件，它们会打进 HAP
> （当前 1.5MB，其中 bento 文档占 1MB）。发布前应该移除或改成按需下载。

**三个真机独有的坑**（都已在 `NOTES.md` 一之二节详述，改动都在代码里）：

1. `asyncMethodList` 在这台设备上返回状态码 `0` 而不是 Promise 结果 → 全改成
   同步方法 + `runJavaScript` 回调
2. JS 对话框不接管就被静默丢弃 → 用 `promptAction.showDialog` 接管
3. `Web` 的 `src` 是数据绑定，会和 `loadUrl` 打架 → `src` 直接用目标地址 + 重载一次

---

## 三、`.capsule` 导入：已跑通

### 电梯游戏验证（完整闭环）

导入你的 `电梯小司机.capsule` 之后，真机上跑出来的结果：

| 检查点 | 结果 |
|---|---|
| 首页出现「电梯游戏」 | ✅ 带来源说明「从 .capsule 导入」 |
| 打开后恢复出存档 | ✅ 71 分 / 5 徽章 / 电梯在 10 楼 / 3 个小朋友的位置 —— 与 `doc_storage` 里的 JSON 逐项对应 |
| 可交互 | ✅ 点小朋友，电梯过去接，乘客上梯 |
| 写入落盘 | ✅ 玩到 78 分 / 6 徽章 / 楼层扩到 20 |
| 杀进程重开后 | ✅ **是新状态不是回退** |

### 调试过程中解掉的两个坑

**1. `getRdbStore` 的 `customDir` 不是相对 `databaseDir`**

RDB 会在 `databaseDir` 下**再套一层 `rdb/`**。照文档把文件写到
`<databaseDir>/<customDir>/` 会放错地方，RDB 在它自己的位置新建一个空库 ——
**不报错**，只是读不到任何表（`sqlite_master` 返回空）。定位靠的是把这个
查询打出来。解法是用应用主库自己的位置推断那一层叫什么，不写死。

**2. 导入器每次启动重灌种子，把用户进度冲掉**

`doc_storage` 是**应用已保存的数据**，不是"种子"。原实现每次启动都重灌，
导致玩到 78 分后重启回到 71 分。改成首次导入才灌数据，之后只按版本更新代码
（§7.1 代码与数据分离）。

两个坑的完整记录在 `NOTES.md` 一之二节的第 3、4 条。

### 为什么导入有两条来源

`hdc` 以 `uid=2000(shell)` 运行，**能读应用沙箱但不能写**：

```
mkdir: '.../files/import': Permission denied
```

所以调试期没法把 `.capsule` 直接推进 `filesDir/import/`。`rawfile/samples/`
是随 HAP 打进去的，容器能直接读。两条来源都保留：
`filesDir/import/` 给用户，`rawfile/samples/` 给预置。

> 正式 UX 应该是**系统文件选择器**（`@ohos.file.picker`），让用户直接从手机里
> 挑 `.capsule`。列为待办。

---

## 四、环境备忘

### 设备连接：USB 线是坏的，走无线

内核日志显示 USB 枚举反复失败：

```
usb 1-2: new full-speed USB device number 79 using xhci_hcd
usb 1-2: device descriptor read/64, error -71      ← EPROTO
usb1-port2: unable to enumerate USB device
```

同一个根集线器上鼠标/摄像头/指纹/蓝牙全部正常（口是好的），手机却只能以
`full-speed`(12M) 枚举而本该是 `high-speed`(480M) —— **换根线**能解决。

**当前用无线调试**：

```bash
hdc tconn 192.168.43.1:<端口>
```

⚠️ **注意地址**：手机无线调试界面显示的 IP（如 `192.168.10.112`）**连不上** ——
电脑连的是手机自己开的热点（本机 `192.168.43.13`，网关 `192.168.43.1`），
手机在这条链路上的地址是**网关地址**。所以要用 `192.168.43.1:<端口>`。

### 签名

- 材料在 `apps/lian/signature/`（**不进版本库**，见 `.gitignore`）
- `.p7b` 是从 AGC 下载的 `com.songwupei.lian` 专用 profile
- `.p12`/`.cer` 复用 habit 项目的账号级证书，**`-keyAlias` 是 `habit-debug`**
  不是 `lian-debug`（文件名改了、别名没改）
- 生成步骤：`apps/lian/signature/README.md`

### 构建

```bash
./tools/build-and-sign.sh            # 编译 + 签名
./tools/build-and-sign.sh --install  # 再装到设备
./tools/build-and-sign.sh --unsigned # 只编译
```

hvigor 的 `signingConfigs` 用不了（要求 DevEco 加密过的密码串），所以签名独立走
`hap-sign-tool.jar` 的 `localSign` 模式。

---

## 五、文件地图

```
lian-app/
├── NOTES.md                    ★ 实现记录：所有与设计文档的偏离 + 真机踩坑
├── README.md                     快速开始、开发一个奁应用
├── docs/ARCHITECTURE.md          从 DeepSeek 分享链接取回的设计文档
├── ds.md / ds.txt                早期设计文档 + 分享链接
├── tools/verify-sql-design.mjs ★ 35 项 SQL 断言，不需要设备，能预测真机行为
└── apps/lian/
    ├── entry/src/main/ets/
    │   ├── web/                  LianScheme(注册 scheme) / SchemeRouter(路由+安全边界)
    │   │                         / ShimInjector(垫片+localStorage种子注入)
    │   ├── db/                   RdbManager(建表) / WriteBatcher(事务合并)
    │   ├── bridge/               CapsuleBridge(同步+回调) / CollectionApi / QueryTranslator
    │   │                         / AssetApi / MetaApi / LocalStorageApi / Payload / IdGen
    │   ├── services/             LianHost(单例) / AppRegistry(扫描+重铺) / CapsuleImporter ★
    │   └── pages/                Index(首页) / AppRunner(Web宿主)
    └── entry/src/main/resources/rawfile/
        ├── v1/                   design-system.css / capsule-shim.js
        └── samples/              随包示例（相册 / bento / 随手记）
                                  —— 都不带预置存档；不带内置应用
```

★ = 中断点相关的文件。

---

## 六、待办（按优先级）

1. **修 `.capsule` 导入**（第三节）
2. **资产 API 真机验证** —— `assets.add/list/delete` 完全没测过。
   示例应用里可以加一个用 canvas 生成小图 → `assets.add` → 显示在 `<img>` 的用例，
   不需要用户选文件就能覆盖整条路径
3. **WriteBatcher 合并效果埋点** —— `batchCount` 已经有了，缺自动化的快速连点测试
4. **应用隔离验证** —— 试着让示例请求 `lian://com.other.app/secret.txt`，应被拒
5. **`prompt()` 的输入框** —— 目前按"取消"处理（比返回空串安全）
6. **文件选择器** —— 让用户能直接从手机里挑 `.capsule`，也是导入的正式 UX
7. **`tools/` 的打包链** —— `sign-lian.mjs` / `build-index.mjs` 等全没做
8. **同步层** —— 动手前先解决 `NOTES.md` 第四节的三个阻断点
   （`@ohos.net.http` 发不出 PROPFIND / `@ohos.zlib` 没有 ZIP 条目级 API /
   cryptoFramework 算法名无法从 SDK 证实）

---

## 七、建议

**这个仓库还不是 git 仓库。** 现在代码能编译、有 35 项回归断言、有一份详细的
偏离记录 —— 是个很好的初始提交点。建议：

```bash
cd /home/songwp/harmony/apps/lian/source
git init && git add -A && git commit -m "奁容器最小闭环"
```

`.gitignore` 已经写好了（会排除 `signature/`、`build/`、`*.p12` 等敏感和产物文件），
可以直接用。
