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

## 排查

**`Failed to verify the signature`** — profile 里的 bundle-name 和
`AppScope/app.json5` 的 `bundleName` 不一致。两者必须都是 `com.songwupei.lian`。

**`install failed due to grant request permissions failed`** — 设备不在 profile
的 `device-ids` 里。回 AGC 把设备 UDID 加进去再重新下载 profile。

**查设备 UDID**：

```bash
hdc shell bm get --udid
```
