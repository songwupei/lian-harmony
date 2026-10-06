# 签名材料

奁（`com.songwupei.lian`）的调试签名材料。**这个目录不进版本库**（见 `/​.gitignore`）。

## 为什么不能直接用现有的 habit 那套

`~/Projects/habit-racetrack-harmony/signature/` 里的材料**签不了奁**：

- `.p12` / `.cer`（开发者证书）是**账号级**的，可以复用
- `.p7b`（profile）是**按 bundleName 绑定**的。解开 habit-debug.p7b 看：

  ```
  bundle-name: com.songwupei.habitracetrack
  debug-info.device-ids: [两个 UDID]
  ```

  包名和设备都写死在 profile 里，所以用它签奁的 HAP 会校验失败。

## 生成步骤

只有第 3 步需要新建，前两步直接复用 habit 那套。

### 1. 复用开发者证书

```bash
H=~/NutstoreFiles/projects/habit-racetrack-harmony/signature
cp "$H/habit-debug.p12" signature/lian-debug.p12
cp "$H/habit-debug.cer" signature/lian-debug.cer
cp "$H/password.txt"    signature/password.txt
chmod 600 signature/password.txt
```

**文件名改了，但 p12 里的别名没改。** `keytool -list` 显示别名仍是
`habit-debug`，所以 `tools/build-and-sign.sh` 里 `-keyAlias` 用的也是
`habit-debug`。要换别名得重新生成 p12，没必要。

`.cer` 是三张证书的链（根 CA → Developer Relations CA → 开发者证书），
`openssl x509` 只读第一张会看到根证书，别被误导。

### 2. 在 AGC 建应用

浏览器打开 <https://developer.huawei.com/consumer/cn/service/josp/agc/index.html>：

1. 我的项目 → 选已有项目（或新建）
2. 添加应用 → 平台选 **HarmonyOS**，包名填 `com.songwupei.lian`
3. 应用类型选 **HarmonyOS 应用**

### 3. 生成 debug 证书 profile

1. AGC → 证书、App ID 和 Profile → **Profile** → 添加
2. 类型选 **调试**
3. 选上一步建的应用
4. 选已有的调试证书（就是 habit 用的那张）
5. **勾选设备** —— 必须包含你要装的那台手机。设备列表来自
   「设备管理」，如果手里这台没登记，先在那边用 UDID 注册
6. 下载得到 `lian-debug.p7b`，放进本目录

### 4. 验证

```bash
cd apps/lian
./tools/build-and-sign.sh --install
```

## 发布版签名

给应用市场用的，和调试版是**两套完全不同的材料**：

|  | 调试 | 发布 |
|---|---|---|
| profile | `lian-debug.p7b` | `lianRelease.p7b` |
| 证书 | Development 叶子 | **Release 叶子**（另一张） |
| 私钥 | `lian-debug.p12`（复用 habit 的） | `lianRelease.p12` |
| 设备白名单 | 有，只能装名单里的机器 | 无 |
| 能否 hdc install | 能 | 不保证，发布版是给市场用的 |

profile 里内嵌的那张叶子证书，`type` 字段是 `release`、
`app-distribution-type` 是 `app_gallery`。

### 证书链可以自己拼，私钥不行

`hap-sign-tool -appCertFile` 要的是**完整链**，而 `.p7b` 里只有叶子。
但链的上半截能推出来 —— **debug 和 release 两张叶子是同一个中间 CA 签的**：

```
Huawei CBG Root CA G2                    ┐ 这两张 debug 里就有
  └─ Huawei CBG Developer Relations CA G2 ┘
       ├─ 宋吴培(...)\Development   ← lian-debug.cer 的叶子
       └─ 宋吴培(...)\Release       ← profile 里内嵌的那张
```

所以跑一次就有 `lian-release.cer`：

```bash
cd apps/lian
./tools/make-release-cert.sh      # 拼链 + openssl verify 验一遍
```

**但私钥（`.p12`）拼不出来，只能从 AGC 拿，而且它只在创建证书时能下载一次。**
如果当时没存，**补不回来** —— 只能回 AGC 新建一张发布证书，这次记得存
`.p12`。新建之后 profile 也要重做，并重跑 `make-release-cert.sh`（叶子变了）。

### 拿到 p12 之后

放进本目录，命名 `lianRelease.p12`，然后：

```bash
./tools/build-and-sign.sh --release
```

不用管密钥库里的别名 —— 脚本自己从 p12 里读，不写死（调试那份之所以写死过
`habit-debug`，是因为密钥库是从 habit 项目复制过来的）。

## 排查

**`Failed to verify the signature`** — profile 里的 bundle-name 和
`AppScope/app.json5` 的 `bundleName` 不一致。两者必须都是 `com.songwupei.lian`。

**`install failed due to grant request permissions failed`** — 设备不在 profile
的 `device-ids` 里。回 AGC 把设备 UDID 加进去再重新下载 profile。

**`读不出密钥库里的别名（密码不对？）`** — `password.txt` 和 `.p12` 不是一套的。
`password.txt` 是跟 p12 一起设的，换 p12 就得一起换。

**查设备 UDID**：

```bash
hdc shell bm get --udid
```
