# 交接存档

**存档时间**：2026-10-05 18:00
**状态**：代码可编译、可签名、可装机；一项功能调试到一半。

---

## 一、怎么恢复工作

```bash
# 1. 环境
source ~/harmony/env.sh

# 2. 设备连接（见第四节，USB 线有问题，走无线）
hdc tconn 192.168.43.1:<手机无线调试显示的端口号>

# 3. 编译 + 签名 + 装机 + 启动
cd /home/songwp/NutstoreFiles/2-Code/lian-app/apps/lian
./tools/build-and-sign.sh --install

# 4. 自动化验证（不需要设备）
cd /home/songwp/NutstoreFiles/2-Code/lian-app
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

**三个真机独有的坑**（都已在 `NOTES.md` 一之二节详述，改动都在代码里）：

1. `asyncMethodList` 在这台设备上返回状态码 `0` 而不是 Promise 结果 → 全改成
   同步方法 + `runJavaScript` 回调
2. JS 对话框不接管就被静默丢弃 → 用 `promptAction.showDialog` 接管
3. `Web` 的 `src` 是数据绑定，会和 `loadUrl` 打架 → `src` 直接用目标地址 + 重载一次

---

## 三、⚠️ 中断在这里：`.capsule` 导入

### 现状

代码全部写完、编译通过，但**运行时报错**：

```
CapsuleImporter: 导入失败 随包示例 elevator.capsule: {"code":14800030}
LianHost: 导入 .capsule: 导入失败：SQLite: Unable to open the database file.
```

`14800030` = 打开数据库文件失败。

### 已经排除的

- ❌ `isReadOnly: true` —— 去掉之后仍然失败（这一版代码里已经去掉了）
- ✅ 源文件本身是好的：`sqlite3` 能正常读，表结构完整
- ✅ 文件复制逻辑：源文件 106496 字节

### 下一步该查什么

1. **加日志确认 scratch 文件真的写进去了**
   代码里已经有一行 `打开临时库: ..., N 字节`，但那版日志没打到（可能被上一轮的
   错误路径提前 return 了）。先确认 `fs.statSync(scratch).size` 是否等于 106496。

2. **确认 `context.databaseDir` 的实际值**
   实测沙箱结构是：
   ```
   /data/app/el2/100/database/com.songwupei.lian/entry/rdb/   ← databaseDir 大概在这
   ```
   `customDir` 文档说"相对 databaseDir"，但 RDB 可能还会再套一层自己的命名规则。
   用 `hdc shell ls` 看 scratch 目录里到底有什么。

3. **试试不用 customDir**：把临时文件放到 `<databaseDir>/<name>` 直接打开，
   排除 customDir 这一层。

4. **换个思路**：`StoreConfig` 里还有个 `rootDir`（@since 18），文档说是
   "Specifies the root directory relative to the database" —— 可能比 customDir
   更适合指向任意路径。

5. **实在不行就绕开 RDB**：用 `fs` 把 `.capsule` 整个读进内存，自己解析 SQLite
   页面格式（可行但工作量大）。或者换一条更实际的路：**用系统文件选择器
   （`@ohos.file.picker`）让用户挑文件**，同时也能顺带解决"怎么把文件弄进沙箱"
   这个问题。

### 相关的调试入口

- 导入器在 `LianHost.init()` 里自动跑（启动时扫 `filesDir/import/` + `rawfile/samples/`）
- 首页也有「扫描导入」按钮，不用重开应用
- 随包示例放在 `apps/lian/entry/src/main/resources/rawfile/samples/elevator.capsule`
  （就是你的 `电梯小司机.capsule`，106KB）

### 为什么要走 rawfile 这条来源

`hdc` 以 `uid=2000(shell)` 运行，**能读应用沙箱但不能写**：

```
mkdir: '/data/app/el2/100/base/com.songwupei.lian/files/import': Permission denied
```

所以调试期没法把 `.capsule` 直接推进 `filesDir/import/`。`rawfile` 是随 HAP
打进去的，容器能直接读 —— 这条来源让导入路径在任何环境下都可验证。
两条来源（`import/` 给用户、`samples/` 给预置）都保留。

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
        ├── apps/com.example.demo/ 内置示例（清单应用）
        └── samples/elevator.capsule  ← 随包的 .capsule 示例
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
cd /home/songwp/NutstoreFiles/2-Code/lian-app
git init && git add -A && git commit -m "奁容器最小闭环"
```

`.gitignore` 已经写好了（会排除 `signature/`、`build/`、`*.p12` 等敏感和产物文件），
可以直接用。
