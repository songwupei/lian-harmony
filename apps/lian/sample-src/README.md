# 示例的**源**（1.0.5 起不再随包）

`samples/` 里那三个曾经是**产物**，这里是它们的源。放这儿而不是 `rawfile/` 里，
因为 `HtmlImporter` 会扫 `rawfile/samples/` 下的每个 `.html` 并各自导成一个应用 ——
把源放那儿的话，示例会以两种身份各出现一次。

> **2026-10-14（1.0.5）：`rawfile/samples/` 整个目录退出随包。**
> 这是「删除所有内置文件」那条要求的落地 —— 市场版是容器，开箱体验靠用户
> 自己导入，不靠预置；而且随包示例已经让这个应用被审核打过两轮（3.4
> 「含测试数据」）。三个示例的 appId 都进了 `RetiredSamples` 名单。
>
> 这份说明**保留下来**，因为源和打包命令还在、还能用：要重新随包，把产物
> 打回 `entry/src/main/resources/rawfile/samples/`、并从 `RetiredSamples`
> 的名单里把对应条目删掉（不清退的话，老设备上刚铺下去的示例会被首启
> 清掉）。下面每节末尾都标了这一点。

```
apps/lian/
├── entry/src/main/resources/rawfile/   ← 打进 HAP
│   └── （1.0.5 起没有 samples/ —— 见上面那段）
├── sample-src/          ← 源（这份说明）
│   └── todo-src/Todo List.capsule   桌面版 Capsule 导出的原件（别改）
└── dev-samples/         ← 开发时的参考，**不进包**
```

## 三个示例分别演示什么

| 格式 | 示例 | 演示的是 |
|---|---|---|
| `.capsule` | Todo List | 界面 + **结构化记录**（`doc_records` 的集合）打包在一个文件里，导入即恢复。随包这份**不带记录**，首启是空列表，卡片显示「Capsule 应用」 |
| `.bento.html` | 奁 · 三种格式 | 文档自带编辑器运行时，打开就是成品 |
| `.html` | 随手记 | 同一个文件两种身份 —— 浏览器里是网页，拖进奁里是应用 |

> 相册（2026-10-09 到 2026-10-10 之间随过包）已换成 Todo List —— 记录型
> 应用比图片更贴奁的"数据落在沙箱里"这件事。相册的源仍在
> `dev-samples/gallery-src/`，重新打包的命令见 git 历史。

## 重新生成

```bash
cd apps/lian

# ① Todo List（.capsule）—— 从桌面版 Capsule 导出的原件重打。
#    **默认删 doc_records**（随包示例不带预置数据，理由见下一节）、
#    删 app_permissions 的 ai 声明，并清掉界面里的 AI 按钮（奁没有 AI 能力）。
node ../../tools/make-todo-sample.mjs "sample-src/todo-src/Todo List.capsule" \
  -o entry/src/main/resources/rawfile/samples/demo-todo.capsule

# 自查（app_name=Todo List、doc_records=0、app_permissions=0），过了才算数：
sqlite3 entry/src/main/resources/rawfile/samples/demo-todo.capsule \
  "SELECT value FROM app_meta WHERE key='app_name'; \
   SELECT count(*) FROM doc_records; SELECT count(*) FROM app_permissions;"

#    验证"记录搬运"那条路（doc_records → RDB 集合）用带记录的版本，
#    产物只进模拟器，**不要拷进 rawfile/**：
#      node ../../tools/make-todo-sample.mjs "sample-src/todo-src/Todo List.capsule" \
#        --keep-records -o /tmp/demo-todo-withrecords.capsule

# ② 幻灯片（.bento.html）—— **需要一个现成的 bento 文档当模板**
#    标识图 assets/mark-lian.png 会被 base64 嵌进文档，改图要先重跑这一步
node ../../tools/make-bento-demo.mjs <任意一个.bento.html>

# ③ 随手记（.html）—— 不需要构建，源就是产物
```

## ⚠️ 随包示例**不带预置数据**（存档和记录都不带）

2026-10-09 审核打回，原因之一：随包的 电梯游戏 示例首次进入就带着一份存档
（分数、徽章、人员列表）—— 审核判为「应用含有测试数据」（3.4，两轮同因）。
此后随包 `.capsule` 一律**不带预置数据**：

- `doc_storage`（存档）不带 —— 打相册那种示例时就是"不带 `--seed`"
- `doc_records`（结构化记录）不带 —— `make-todo-sample.mjs` 默认删，
  首启是空列表；卡片描述也不会出现「带 N 条记录」

两条路的**能力**都是真实存在的（doc_storage → localStorage、doc_records →
集合，都只在应用第一次出现时灌），验证它们用**开发版**：相册加
`--seed <seed.json>`、Todo List 加 `--keep-records`。产物只放 `/tmp` 或
`dev-samples/`，**不要拷进 `rawfile/samples/`**。

电梯游戏（`dev-samples/elevator.capsule`）**不再随包** —— 它有游戏性，装在一个
「工具/效率」分类的容器里会被判「内容与分类不符」（同一次打回的另一条）。
文件留在 `dev-samples/` 当参考（`doc_storage` 的映射就是照它验证的），
但任何构建都不要再把它放进 `rawfile/`。

内置示例「清单」（`dev-samples/builtin-demo/`）**也不再随包**。它从第一版容器
就在（躺在 `rawfile/apps/com.example.demo/`，首启由 `AppRegistry` 铺进沙箱），
审核没点名，但通身是开发痕迹：占位文字写「优先级（数字，测 $gte）」、有个
`#diag` 调试输出区、描述是「演示 collection / assets / meta 三个 API」。
2026-10-09 移出随包，源码留 `dev-samples/builtin-demo/`。`rawfile/apps/`
目录随之消失 —— `seedBuiltins` 把「没有内置应用」当正常情况（安静返回）。

## ⚠️ 示例退出随包，要把 appId 记进 `RetiredSamples`

**移出随包 ≠ 从设备上消失。** 装机升级不清沙箱，`AppRegistry.scan()` 扫的是
沙箱而不是包 —— 老设备上铺过旧示例的副本会继续留在首页。1.0.1 就是这么被
第二次打回的（审核机上 1.0.0 的电梯游戏带着开发存档还在，判「测试数据」3.4）。

所以：**凡是"曾经随过已提交市场的构建、现在不再随包"的示例，都要把它的
appId 加进 `services/RetiredSamples.ets` 的 `RETIRED` 名单**，容器首启会
把代码目录清掉（数据保留，重新导入同名文件即回）。appId 写当年实际写进沙箱
的值，别现算 —— `.capsule` 的 id 是 `capsule.app-` + 应用名 djb2，现算出来
的未必等于旧设备上的目录名（`RetiredSamples` 文件头有详细说明）。

从未出过市场的开发期示例（如 0.1.x 那四种 HTML）不用登记。目前名单里
六条：电梯游戏（1.0.0）、相册（1.0.1 / 1.0.2）、内置「示例 · 清单」（≤1.0.0），
以及 1.0.5 一起退出的三条 —— Todo List（1.0.2–1.0.4）、奁 · 三种格式
（≤1.0.4）、随手记 · .html 示例（≤1.0.4）。后三条的 appId 是**算出来的**
（三个导入器各自的 djb2 + 文件里的来源名），算法和来源写在
`RetiredSamples` 的类注释里；改名单前先核一遍那一段。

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
