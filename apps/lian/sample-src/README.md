# 随包示例的**源**

`samples/` 里那三个是**产物**，这个是它们的源。放这儿而不是 `rawfile/` 里，
因为 `HtmlImporter` 会扫 `rawfile/samples/` 下的每个 `.html` 并各自导成一个应用 ——
把源放那儿的话，相册会以两种身份各出现一次。

## 重新生成

```bash
cd apps/lian

# ① 相册（.capsule）
node ../../tools/pack-capsule.mjs sample-src/demo-capsule.html \
  --id capsule.demo.gallery --name "相册" --version 1.0.1 \
  --asset sample-src/assets/a1.png --asset sample-src/assets/a2.png \
  --asset sample-src/assets/a3.png --asset sample-src/assets/a4.png \
  --asset sample-src/assets/a5.png --asset sample-src/assets/a6.png \
  --seed sample-src/demo-seed.json \
  -o entry/src/main/resources/rawfile/samples/demo-capsule.capsule

# ② 幻灯片（.bento.html）—— **需要一个现成的 bento 文档当模板**
#    标识图 assets/mark-lian.png 会被 base64 嵌进文档，所以要改图先重跑这一步
node ../../tools/make-bento-demo.mjs <任意一个.bento.html>

# ③ 随手记（.html）—— 不需要构建，源就是产物
```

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
摆放时就没法控制字和框之间的呼吸，"贴边"还是"留白"全凭那个字的字面大小。

**改完图必须重跑 `make-bento-demo.mjs`** —— 字节是 base64 嵌在文档 JSON 里的，
只换 PNG 文件的话文档里还是旧图（脚本有断言，但断言只管"有没有嵌进去"，
不管"嵌的是不是新图"）。

## ⚠️ 改了内容就要改 `--version`

同步引擎对齐应用本体时**先比版本号**：相同就认为内容相同、谁也不用动
（见 `syncEngine.syncCode`）。所以改了 HTML 却不升版本，云端那份永远更新不了，
而两台设备会各自以为自己是对的 —— 症状是「我明明改了，另一台设备上还是旧的」。

`.html` 和 `.bento.html` 这两种格式更要注意：它们的 manifest 是导入器生成的，
版本号写死 `1.0.0`（见 `HtmlImporter` / `BentoImporter`）—— **这类应用目前改内容
之后无法通过同步更新代码**，是同一个原因。

## 那六张图

`assets/a1..a6.png` 是从已打好的 `.capsule` 里抽出来的
（`sqlite3 x.capsule "SELECT writefile('out/'||filename, data) FROM app_assets;"`）——
它们是 ImageMagick 现画的几何抽象图，没有别的源文件，所以原始产物就存这儿。

六张图加起来 592KB，而这个 `.capsule` 本身 660KB，等于在仓库里放了两份。
可以接受：源和产物分开，README 里的命令才真的能跑通。

## 为什么 `.bento.html` 需要一个外部模板

`.bento.html` 里三块东西：文档 JSON（明文，可写）、运行时、运行时样式。
**后两块有几万字，不能手写**。所以 `make-bento-demo.mjs` 是拿一个现成的
文档当模板、只换掉文档那一块。

运行时是 **bento/slides, MIT, © 2026 The Bento authors**（文件里自带完整的
NOTICE 块，含 reveal.js / moveable / 两个 OFL 字体）。它**不进这个仓库** ——
任何已有的 `.bento.html` 里都带着一份，手边有任何一个就够了。
