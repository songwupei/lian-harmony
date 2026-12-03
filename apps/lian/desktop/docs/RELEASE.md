# 出包与发布

## 版本号在哪

一次改五个地方，**别只改一个**：

| 文件 | 字段 |
|---|---|
| `package.json` | `version` |
| `package-lock.json` | 两处（根包 + `packages[""]`）—— 跑 `npm install` 会自动跟 |
| `src-tauri/Cargo.toml` | `version` |
| `src-tauri/Cargo.lock` | `lian-desktop` 那一节的 `version`（`cargo build` 会自动跟） |
| `src-tauri/tauri.conf.json` | `version` |

改完 `npm run check` + `npm run check:version` + `cargo test --lib`，再出包。
`check:version` 会核对五个位置（含两个 lock 文件）是否一致 —— 漏改一个，
包里的版本号就会和 tag 对不上。

## design-system.css 从哪来

它是 Capsule 的资源，**不在仓库里**（`apps/lian/entry/.../v1/design-system.css`
被 gitignore）。本地从 Capsule 的安装包里取：

```bash
node ../../tools/fetch-design-system.mjs          # 自动在 ~/Downloads 找 .deb
node ../../tools/fetch-design-system.mjs --deb /path/Capsule_0.5.2_amd64.deb
```

版本对不上时脚本会打印基准（21795 字节 / 621 行 / 90 个变量），**看一眼再决定**：
改了它，所有应用的渲染都会跟着变。

### CI 怎么拿到它

GitHub Actions 里用仓库 secret `LIAN_DESIGN_CSS_B64`。生成办法：

```bash
base64 -w0 apps/lian/entry/src/main/resources/rawfile/v1/design-system.css
```

把输出整串贴进 Settings → Secrets → Actions → `LIAN_DESIGN_CSS_B64`。

**不要**改成「提交进仓库」—— 那是别人的资源，仓库是公开的。也不要让 workflow
在 CI 里下载 Capsule 的 .deb：Windows/macOS runner 上没有 `ar`，解包不可靠。

## Linux

```bash
cd apps/lian/desktop

# 1) 安装包（Debian 系）
npx tauri build --bundles deb
#    src-tauri/target/release/bundle/deb/lian_<ver>_amd64.deb

# 2) 便携包（任何发行版，解压即用）
./tools/portable.sh
#    .portable/lian-<ver>-linux-x86_64.tar.gz

# 3) Arch 包（本机 makepkg）
cp .portable/lian-<ver>-linux-x86_64.tar.gz packaging/arch/
cd packaging/arch && makepkg -f
#    lian-desktop-bin-<ver>-1-x86_64.pkg.tar.zst
```

### AppImage

`npx tauri build --bundles appimage` 已经配好，但**在开发容器的沙箱里跑不了**：
AppImage 的 runtime 需要从自身 ELF 尾部读出 squashfs，沙箱里 `/proc/self/exe`
的行为让它读不到，报 `Failed to open squashfs image`。同样的命令在普通机器或
CI 上是正常的。出包后产物在
`src-tauri/target/release/bundle/appimage/lian_<ver>_amd64.AppImage`。

## Windows / macOS

只能走 GitHub Actions（Codeberg 没有 Win/Mac runner）：

```bash
git push github <branch>
gh workflow run desktop-windows.yml -R songwupei/lian-harmony --ref <branch>
gh workflow run desktop-macos.yml   -R songwupei/lian-harmony --ref <branch>
gh run list -R songwupei/lian-harmony --limit 3
gh run watch <id> -R songwupei/lian-harmony --exit-status
gh run download <id> -R songwupei/lian-harmony -D /tmp/win
```

产物：`lian_<ver>_x64-setup.exe`（NSIS）/ `lian_<ver>_universal.dmg`。

**都没签名**：Windows 会弹 SmartScreen「更多信息 → 仍要运行」；macOS 首次打开
要右键 →「打开」，或 `xattr -dr com.apple.quarantine /Applications/奁.app`。
release notes 里必须写这两句。

## 归档（一条命令）

```bash
./tools/archive.sh
```

它会把 `target/release/bundle/` 里现有的产物（deb / nsis / dmg / appimage）
连同 `.portable/` 和 Arch 包一起拷到 `apps/lian/releases/<ver>/desktop/`，
算好 sha256，写 `BUILD.json` 和 `SHA256SUMS`。**手工抄 sha256 一定会错一次。**

## 归档（手工版）

```
apps/lian/releases/<ver>/desktop/
├── 奁-<ver>-linux-x86_64.deb
├── lian-<ver>-linux-x86_64.tar.gz
├── lian-desktop-bin-<ver>-1-x86_64.pkg.tar.zst
├── lian_<ver>_x64-setup.exe
├── lian_<ver>_universal.dmg
└── BUILD.json          # 版本、commit、gitDirty、每个产物的 size + sha256
```

`gitDirty` 要如实写：有未提交改动就是 true，别为了让记录好看而写 false。

## 发布到 Codeberg

```bash
./tools/publish-codeberg.sh                    # 演练：只列清单
./tools/publish-codeberg.sh --apply --draft    # 建**草稿**（不公开），先核对
./tools/publish-codeberg.sh --apply --release-id <id>   # 往已有 release 追加资产
./tools/publish-codeberg.sh --apply --publish-id <id>   # 草稿 → 公开发布
./tools/publish-codeberg.sh --apply            # 直接建公开 release
```

推荐节奏：`--draft` 建草稿 → 在网页上（或用 API）核对标题/说明/资产 →
Windows / macOS 产物到了用 `--release-id` 追加 → 最后 `--publish-id` 公开。
草稿在匿名访问下不可见（`/releases/tags/<tag>` 返回 404），不会提前暴露。

脚本会：核对版本 → 把本地中文名拷成 ASCII 资产名 → 生成 `SHA256SUMS` →
建 release（`target_commitish` 默认 `harmony`）→ 逐个上传 → **回读核对每个
资产的字节数**。默认演练是因为发 release 对外可见。

token 用 `CODEBERG_API_KEY`（环境变量，或
`~/.config/bashrc/custom/.secrets.env` 里同名的一行）。脚本不打印它。

`target_commitish` 必须是 Codeberg 上已存在的分支/commit，只推到 GitHub 的
commit 会 422。

资产名统一 ASCII：`lian_<ver>_amd64.deb`、`lian_<ver>_x86_64.tar.gz`、
`lian_<ver>_x64-setup.exe`、`lian_<ver>_universal.dmg`、`SHA256SUMS`。

`target_commitish` 必须是 Codeberg 上已存在的分支/commit，只推到 GitHub 的
commit 会 422。

## 续命检查

- [ ] `npx tauri build --bundles deb` 成功，`dpkg-deb -c` 里桌面项是「奁」
- [ ] 包内二进制 `--selftest` 15/15
- [ ] `./tools/sync-e2e.sh`、`./tools/backup-e2e.sh` 全过
- [ ] 便携包解压后 `--selftest` 15/15
- [ ] 三平台产物 sha256 与 BUILD.json 一致
