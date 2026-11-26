# 升级奁

**什么时候看这份**：代码改完，要把**某台设备上装着的奁**换成新版的时候。
改代码之前看 `NOTES.md`；日常接着干活看 `HANDOFF.md`；这份只管「升级」这一件事。

升级有两条路：

- **自己的手机 / 测试机** → 调试签名，`build-and-sign.sh --install` 覆盖安装，
  数据保留（速览在 §一，语义在 §三）
- **应用市场** → 统一出口 `bin/release.sh lian market` 出包 + `bin/store-check.sh`
  自查 + 提审（§4.2）

> 别和「奁里那款 capsule 应用」的升级搞混：那是应用自己经网盘自动更新本体
> 的事（`奁/apps/<appId>/` 那条线），和容器升级是两套东西，互不影响。

## 一、速览：把手上这台换成新调试版

```bash
source ~/harmony/env.sh                      # hdc / hvigorw / ohpm / JDK 都在这条 PATH 里
hdc list targets                             # 没设备就先连：hdc tconn 192.168.43.1:<端口>（见 §4.1）

cd ~/harmony/apps/lian/source/apps/lian
./tools/build-and-sign.sh --install          # 编译 → 签名 → 验签 → hdc install -r → 启动
```

装完别急着走，§六 有「装完看什么」的清单。

## 二、版本号：什么时候改、怎么改

**只在发版时动**。开发期一个下午能装十几次，靠「设置 → 关于」里的构建戳
区分装在设备上的是哪一次，不用碰版本号。

发版时改一处（两个字段）+ 打一个 tag：

| 位置 | 字段 |
|---|---|
| `apps/lian/AppScope/app.json5` | `versionName` + `versionCode` |
| git | `git tag v1.0.4`（现状只打到 `v1.0.0`，1.0.1–1.0.3 还没补） |

`versionCode = major*1000000 + minor*1000 + patch`：1.0.0 → 1000000，
1.0.3 → 1000003。

**⚠️ 只能增不能减。** HarmonyOS 拒绝安装 versionCode 更低的包
（`install version down`，9568263），**没有"降级安装"这回事** —— 把设备装回
旧版只有一条路：先 `hdc uninstall com.songwupei.lian`，代价是沙箱里的数据
全丢（导入的应用、应用数据全在里面）。所以：

- 升级前想留底，可以先 `hdc file recv` 把沙箱里的 `lian.db` 等拉出来
  （hdc 以 shell 身份运行，**读得了沙箱**，见 HANDOFF §三）
- 给数字编码换方案时，先确认新方案的最小值大于上一版的 versionCode（踩过）

`app.json5` 的注释里按版本记着每次跳号的缘由（打回、修复），改号时顺手续一行。

## 三、覆盖安装会发生什么（升级的核心语义）

**一句话：数据在沙箱里，换包不动沙箱。**

- `hdc install -r` = 覆盖安装：应用本体换成新的，沙箱（导入的应用、应用数据、
  设置）原样留下。1.0.0 → 1.0.2 在模拟器上实测过：旧示例的存档
  `doc_records` 一个字没动（TODO「升级冒烟」）
- **随包示例的"换血"要靠代码自己清退**：新包里不再随包的旧示例升级后会
  **留在首页上**，除非 `RetiredSamples` 在首启时清掉。清退只删代码、保留
  数据，且每条一个旗标（`retired.cleaned.<appId>`）、只扫一次
- 这条正是 1.0.1 被审核打回的真因：**审核机是升级过的设备**，首启干净不等于
  首页干净。做随包示例的增删时，别只验"全新安装"，要验"旧版覆盖装新版"
  （TODO 第〇节有完整复盘）

**复现审核机的路径**（模拟器实例 `lian_test`，用 `releases/` 里的真包，
不临时改源码）：装旧版 release 包 → 首启截图 / HiLog → 直接覆盖装新版 →
比首页件数、看 `RetiredSamples` 日志、拉 `lian.db` 验数据还在。步骤和证据见
TODO「升级冒烟」一节。

## 四、两条通道

### 4.1 自己/测试机：调试签名 + hdc

`tools/build-and-sign.sh --install` 一条龙。`--release` 模式**拒绝**自动安装
——发布 profile 没有设备白名单，装不装得上取决于设备怎么校验签名，不赌。

`bin/release.sh lian`（调试模式）归档的那份 `.hap` 可以手动装到别的机器：
`hdc install -r ~/harmony/apps/lian/releases/<版本>/奁-<版本>.hap`。同一目录里
市场模式的包是发布签名，装不装得上没有保证——这也是上面不让自动装的原因。

连不上 / 装不上时：

| 症状 | 处置 |
|---|---|
| `hdc list targets` 为空 | 手机开「无线调试」，`hdc tconn 192.168.43.1:<端口>`。**USB 线是坏的**（枚举 EPROTO）；地址要用网关那个 —— 电脑连的是手机开的热点，手机在这条链路上的地址是 192.168.43.1。详见 HANDOFF §四 |
| `install failed due to grant request permissions failed` | 这台设备不在 `lian-debug.p7b` 白名单里：`hdc shell bm get --udid` 拿 UDID → AGC「设备管理」登记 → 重下 profile 放回 `signature/` |
| `Failed to verify the signature` | profile 的 bundle-name 与 `AppScope/app.json5` 不一致（都必须是 `com.songwupei.lian`） |
| 读不出密钥库别名 | `signature/password.txt` 和 `.p12` 不是一套的 |

### 4.2 应用市场：统一出口在 ~/harmony

**别直接跑工程脚本出市场包** —— 归档、BUILD.json、泄露自查都在工作区那层：

```bash
cd ~/harmony
bin/release.sh lian market --note "这一版改了什么"   # 编译 + 发布签名 + 归档 + 写 BUILD.json
bin/store-check.sh lian                              # 提审材料自查（图标/截图/描述/版本号）
```

- 产物在 `~/harmony/apps/lian/releases/<版本>/` —— **提审交 `奁-x.y.z.app`**
  （市场只收整包，光有 `.hap` 传不上去）
- `BUILD.json` 记着 versionCode、git commit、`gitDirty`、每个产物的 sha256。
  出包前 `git status` 应该是干净的：`gitDirty: true` 意味着这个包对应不了
  任何一次提交
- 泄露自查（`app.conf` 的 `FORBIDDEN_IN_PACKAGE`）会拦"把本机数据打进包"
  —— 咿呀毅芽 1.0.6 真实发生过一次，别绕
- 审核材料在 `~/harmony/apps/lian/store/`：`listing.md` §八是审核账号材料，
  **不上网、不进仓库**；隐私政策改 `store/privacy.md` 后要跑
  `bin/build-pages.sh`，否则网页和 Markdown 会漂移
- **1.1.0 起市场版是联网版**（默认本地 + 可选网盘同步），按联网应用备案：
  - 备案号下来后只改 `apps/lian/entry/src/main/ets/services/Beian.ets`
    的 `BEIAN_NO`；「设置 → 关于」和隐私节会自动带出
  - `app.conf` 的 `CMD_MARKET` 带 `--require-beian`：备案号空串时
    `bin/release.sh lian market` 会拒绝出包（这是有意的）
  - 包内必须有 `ohos.permission.INTERNET`，闸门会查产物；纯本地
    `harmony-market` 分支上出包会被拒绝

## 五、构建环境要点

```bash
source ~/harmony/env.sh
```

- 这个工程是**纯 CLI 的**：构建一律走 `tools/build-and-sign.sh`。它会生成
  `BuildStamp.ets`（「设置 → 关于」里的构建戳），**用 DevEco 之类别的入口
  构建会缺这个文件、编译不过**
- 签名不走 hvigor 的 `signingConfigs`（那要求 DevEco 加密过的密码串），用
  SDK 自带的 `hap-sign-tool.jar`；签名材料与生成步骤见
  `apps/lian/signature/README.md`
- `design-system.css` 不在仓库里（别人的产品，不进公开库）：克隆 / 换机器后
  先 `node tools/fetch-design-system.mjs`，否则导入的应用会整片样式失效
- 两套命令行套件并存（5.1.0.840 编译、26.0.0 给 devecocli），`env.sh` 里
  分好了，别混

## 六、装完看什么

1. 首启：系统隐私弹窗（标准化隐私声明托管服务）→ 同意 → 首页（全新安装
   是空的盒子；升级后应"该清的清了、自己的还在"）。**应用内不再有第二个
   隐私页**（1.1.6 起删除）
2. **设置 → 关于 → 构建戳**：和刚才构建的输出对上 —— 分得清"新代码有问题"
   还是"装的还是上一版"
3. 进一个应用点两下 → 强杀重开 → 状态是新写的，不是回退
4. 升级专查：HiLog 里 `RetiredSamples` 的输出；`lian.db` 里老数据还在
5. 不需要设备的回归：`node tools/verify-sql-design.mjs`（35 项断言）与
   `node tools/verify-sync-merge.mjs`（65 项）
6. 跑日报的那台手机：确认「班级群日报」还在、能打开、数据在（容器升级不动它）
7. **1.1.6 升级专查**：从任意 1.0.x / 1.1.x 盖装，只出现系统那一个隐私弹窗，
   应用内不再出现「隐私政策更新」屏；设置 →「关于」里备案号仍在，
   点击能打开工信部备案系统

## 七、构建前的例行检查：这个仓库在坚果云同步目录里

`lian-app/` 整棵树都在坚果云同步里，同步工具**吞过**两样东西：

- `entry/oh_modules/lianSync` 软链接 → 编译报 `Cannot find module 'lianSync'`：
  `ohpm install` 恢复（见 TODO 第〇节末尾）
- 脚本的 exec 位 → `chmod +x` 恢复；`git status` 里的 "mode change" 多半是它

所以出包 / 升级前先看一眼 `git status`：该干净的时候干净，§4.2 的
`gitDirty` 才可信。

---

**相关**：`HANDOFF.md`（环境、无线调试、驱动 UI 的 hdc 命令）、`NOTES.md`（动
代码前先看）、`TODO.md`（第〇节 1.0.1→1.0.3 的打回复盘、「升级冒烟」）、
`~/harmony/README.md`（出包与提审工作区）。
