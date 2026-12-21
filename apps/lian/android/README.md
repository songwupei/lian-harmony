# 奁 · Android 版

对齐鸿蒙 1.1.3 的 Android 移植（Kotlin + Jetpack Compose）。与鸿蒙版：

- 应用名：奁
- **applicationId**：`com.songwupei.lian.android`（可与鸿蒙版并存）
- **产物名**：`奁-<版本>.android.apk`
- **版本**：1.1.5 / versionCode 1010005
- 数据：应用沙箱内 SQLite + 文件，不读外部存储
- 同步：与鸿蒙版共用同一套网盘目录（`lian-sync.json` / `data/` / `apps/` /
  `assets/` / `.history/`），两端可以互相同步

## 已实现

| 模块 | 说明 |
|---|---|
| 首页 | 应用列表、格式徽章、导入时间；空态；长按菜单（打开/权限/移除）；平板双列 |
| 导入 | 系统文件选择器、系统「用奁打开 / 分享给奁」、`files/import/` 批处理；`.html` / `.bento.html` / `.capsule` |
| `.capsule` | 用 AndroidX 自带 SQLite 读 `app_ui` / `app_meta` / `doc_storage` / `doc_records` / `app_assets`（系统 SQLite 在部分版本上不认 `STRICT`） |
| 运行 | WebView + `https://lian.local` 虚拟源 + `/v1/design-system.css` + 注入 `capsule-shim.js` + CSP |
| Bento 运行时 | 长按「更新运行时」下载线上 `Bento_Slides.bento.html`；失败用 APK 内随包快照；只换 `#bento-rt` / `#bento-rt-css`，`#bento-doc` 不动 |
| 文档内更新 | 垫片拦截 Bento 自己的 `showSaveFilePicker`，`bentoApplyRuntime` 原地替换运行时，不弹保存框；普通另存为仍走保存框 |
| 外观 | 打开应用自动收顶栏，设置 → 外观可关；点顶部中间小箭头召回，4 秒后再收 |
| 桥接 | collection（增删改查/计数/排序/分页/软删）、meta、assets、localStorage 镜像、`file.save`、`native.getInfo`；沿用鸿蒙的「同步调用 + `__capsuleDeliver` 回调」协议 |
| 权限 | INTERNET 已声明；每个应用**默认断网**，权限页逐项打开；关掉时 CSP `connect-src 'self'` + 非本地请求拦截 |
| 设置 | 主题跟随系统/浅/深；隐私政策 + 首启同意；关于 |
| 同步 | WebDAV 配置（Keystore AES-GCM 加密密码）、测试连接、手动/自动同步、历史版本与还原 |
| 网盘恢复 | 首页「网盘」/ 设置「网盘同步」→「网盘上的应用」列出远端应用；只读 manifest，不自动恢复；用户点「恢复」才下载本体并合并数据 |
| 隔离 | 每个应用独立 `app_id`、独立代码目录、独立附件目录；移除应用只删代码，数据保留 |

## 构建

```bash
cd ~/harmony/apps/lian/source/apps/lian/android
./build.sh            # debug
./build.sh release    # release（当前复用 debug 签名，内测口径）
# 产物：dist/奁-1.1.5.android.apk
```

工具链复用咿呀毅芽那套（`~/harmony/apps/yiyayiya/.android-sdk`、`.gradle-dist`、
`.gradle-home`），不额外下载 SDK/Gradle。要求 JDK 17。

`build.sh` 会从鸿蒙工程同步：

- `entry/src/main/resources/rawfile/v1/design-system.css`
- `entry/src/main/resources/rawfile/v1/capsule-shim.js`
- `entry/src/main/resources/rawfile/bento/Bento_Slides.bento.html`

设计系统、桥接垫片和 Bento 随包运行时**只有一份来源**，改它们只改鸿蒙侧。Android 隐私政策是
`privacy-android.md`（平台口径不同：Keystore / INTERNET / Bento 运行时更新），
构建时复制进 assets。

## 测试

### 模拟器

```bash
adb install -r dist/奁-1.1.5.android.apk
adb shell am start -n com.songwupei.lian.android/.MainActivity
```

`files/import/` 是自动导入目录（和鸿蒙同名机制）。debug 包里可以直接投递：

```bash
adb shell "run-as com.songwupei.lian.android sh -c \
  'mkdir -p files/import && cat > files/import/self-test.html'" < test-lian.html
adb shell am force-stop com.songwupei.lian.android
adb shell am start -n com.songwupei.lian.android/.MainActivity
```

导入成功后文件移到 `files/import/done/`，不会每次启动重复导入。

### 桥接自检

`test-lian.html` 覆盖 15 项：`window.capsule`、`native.getInfo`、insert / find /
`$gte` + sort、update 合并、软删、meta、localStorage、assets.add / list /
readBytes、资产 URL 请求、diagnostics。真机/模拟器上应显示 `15 passed, 0 failed`。

`test-network.html` 验证按应用联网开关：默认 `NETWORK BLOCKED`，在权限页打开
后变 `NETWORK ALLOWED`。

### 与鸿蒙快照逐字节对拍

`data/*.json` 的格式必须和鸿蒙侧 `SyncMerge.ts` 的 `canonical()` 完全一致。
把一份快照目录（例如从网盘 `奁/data/` 拷回来）交给脚本：

```bash
node --experimental-strip-types tools/verify-sync-format.mjs /path/to/data
# 每个文件输出 OK / DIFF，最后一行是 "N identical, 0 different"
```

脚本直接 import 鸿蒙侧的 `SyncMerge.ts`，不是复刻一份实现。

### WebDAV 同步

本机起一个最小 WebDAV 测试服务（不需要外部账号）：

```bash
python3 tools/webdav_test_server.py --root .tmp/davroot --port 8099
```

模拟器里把同步配置的服务器填成 `http://10.0.2.2:8099/`，账号/密码随便填
（测试服务接受任何 Basic）。验收过的链路：

- 首次同步：4 个应用上传、7 个附件上传、远端生成 `apps/`、`data/`、`assets/`、`lian-sync.json`
- 第二次：`4 跳过 / 0 变化`，只发 PROPFIND，不重复上传（稳态零字节）
- 在远端手改一条记录 → 再同步 → 本机收到该行（`1 行写回`）
- 远端文件被改得不是 canonical 格式 → 客户端重写并在 `.history/<appId>/` 留旧版
- 同步页「查看历史」列出数据版本，可还原
- 远端造一个未安装的应用 → 「网盘上的应用」列出它 → 点「恢复」→ 首页出现并
  能打开（实测应用数从 5 变 6）
- 客户端配置密码用 Android Keystore 加密；测试服务不校验真实凭据

## 已知限制

- **应用代码不会自动从网盘恢复**：远端有、本机没装应用时，普通同步只同步数据；
  要恢复代码，得在「网盘上的应用」里明确点「恢复」。这和鸿蒙 `syncCode`
  「本机没代码就不动远端代码」的规则一致，避免把用户主动移除的应用又拉回来。
- 未移植 `.lian` 打包、数据备份 JSON（同步可代替）。
- release 复用 debug 签名，只用于局域网内测；上架前要换 AppGallery 上传密钥。
- `usesCleartextTraffic=true` 是为了本地测试 WebDAV / HTTP 应用；上架前建议收紧。
- `minSdk 26`；主库用 update+insert 两步代替 SQL UPSERT（API 26 的 SQLite 3.18
  不支持 `ON CONFLICT DO UPDATE`）。
- `.capsule` 的 `STRICT` 表依赖 AndroidX 自带 SQLite（`sqlite-bundled`），
  系统 SQLite 在部分 Android 版本上打不开。
