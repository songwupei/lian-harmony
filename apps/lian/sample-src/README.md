# 随包示例的**源**

`samples/` 里那三个是**产物**，这里是它们的源。放这儿而不是 `rawfile/` 里，
因为 `HtmlImporter` 会扫 `rawfile/samples/` 下的每个 `.html` 并各自导成一个应用 ——
把源放那儿的话，示例会以两种身份各出现一次。

```
apps/lian/
├── entry/src/main/resources/rawfile/samples/   ← 打进 HAP，用户装完就看得到
│   ├── demo-capsule.capsule      电梯游戏
│   ├── demo-bento.bento.html     奁 · 三种格式
│   └── demo-html.html            随手记 · .html 示例
├── sample-src/          ← 源（这份说明）
└── dev-samples/         ← 开发时的参考，**不进包**
```

## 三个示例分别演示什么

| 格式 | 示例 | 演示的是 |
|---|---|---|
| `.capsule` | 电梯游戏 | 界面 + 代码 + **存档**全在一个文件里。有状态、能玩，比静态图有说服力 |
| `.bento.html` | 奁 · 三种格式 | 文档自带编辑器运行时，打开就是成品 |
| `.html` | 随手记 | 同一个文件两种身份 —— 浏览器里是网页，拖进奁里是应用 |

## 重新生成

```bash
cd apps/lian

# ① 电梯游戏（.capsule）—— 就是那个文件，直接拷
cp dev-samples/elevator.capsule \
   entry/src/main/resources/rawfile/samples/demo-capsule.capsule

# ② 幻灯片（.bento.html）—— **需要一个现成的 bento 文档当模板**
#    标识图 assets/mark-lian.png 会被 base64 嵌进文档，改图要先重跑这一步
node ../../tools/make-bento-demo.mjs <任意一个.bento.html>

# ③ 随手记（.html）—— 不需要构建，源就是产物
```

## ⚠️ 改了内容就要改版本号

同步引擎对齐应用本体时**先比内容指纹**（manifest 里的 `contentHash`，
见 `services/CodeIdentity.ts`）。指纹是导入时算出来的，所以内容一变它就变，
不用你操心。

但要留意的是 `--version`：`.capsule` 的版本号来自包里的 `app_meta.app_version`，
是**作者声明的**；`.html` / `.bento.html` 的版本号由导入器写死 `1.0.0`。
两者都只是显示用的标签，**不参与同步判断** —— 这是 2026-10-08 修掉的一个 bug，
之前正是"版本号永远不变"让应用本体永远推不上云端。

## 标识图 `assets/mark-lian.png`

「奁」字，金色 `#f0b429`、透明底、512×512。字体用 **HarmonyOS Sans SC Medium** ——
和界面里那个「奁」是同一个字体（应用没指定字体族，走系统默认），所以文档里的
标识和首页左上角的印章是同一个字。

```bash
FONT=~/.fonts/sans/HarmonyOS-Sans/HarmonyOS_Sans_SC/HarmonyOS_Sans_SC_Medium.ttf
magick -background none -fill '#f0b429' -font "$FONT" -pointsize 400 label:'奁' \
  -trim +repage -resize 384x384 -background none -gravity center -extent 512x512 \
  -depth 8 -define png:compression-level=9 -strip assets/mark-lian.png
```

`-resize 384x384 -extent 512x512` 是留出 12.5% 的边距：图铺满画布的话，
摆放时就没法控制字和框之间的呼吸。

**改完图必须重跑 `make-bento-demo.mjs`** —— 字节是 base64 嵌在文档 JSON 里的。

## 为什么 `.bento.html` 需要一个外部模板

`.bento.html` 里三块东西：文档 JSON（明文，可写）、运行时、运行时样式。
**后两块有几万字，不能手写**。所以 `make-bento-demo.mjs` 是拿一个现成的
文档当模板、只换掉文档那一块。

运行时是 **bento/slides, MIT, © 2026 The Bento authors**（文件里自带完整的
NOTICE 块，含 reveal.js / moveable / 两个 OFL 字体）。它**不进这个仓库** ——
任何已有的 `.bento.html` 里都带着一份，手边有任何一个就够了。

想查它能写什么字段（元素类型、`fx` 有哪些动效），用
`tools/unpack-bento-runtime.mjs` 把运行时解开看。

## `dev-samples/gallery-src/`

相册那套的源（`demo-capsule.html` + 六张图 + 预置存档）。**它曾经是随包的
`.capsule` 示例**，2026-10-08 换成了电梯游戏 —— 一个有状态能玩的应用比一组
静态图片更能说明"存档也打包在这个文件里"。

留在这儿是因为它是**唯一**用到 `app_assets`（`.capsule` 内嵌图片）的样例，
而 `CapsuleImporter` 读 `app_assets` 那段代码是照着它修的。哪天要验那条路径，
它还在：

```bash
node ../../tools/pack-capsule.mjs gallery-src/demo-capsule.html \
  --id capsule.demo.gallery --name "相册" --version 1.0.1 \
  --asset gallery-src/a1.png --asset gallery-src/a2.png \
  --asset gallery-src/a3.png --asset gallery-src/a4.png \
  --asset gallery-src/a5.png --asset gallery-src/a6.png \
  --seed gallery-src/demo-seed.json \
  -o /tmp/gallery.capsule
```
