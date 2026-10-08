#!/usr/bin/env node
/*
 * 生成随包的 bento 示例文档。
 *
 *   node tools/make-bento-demo.mjs <任意一个 .bento.html> [-o 输出]
 *
 * ## 为什么要有个脚本，而不是手写一个文件
 *
 * `.bento.html` 里其实是**三块东西**：
 *
 *   <script type="application/bento+json" id="bento-doc">   文档内容（明文 JSON）
 *   <script id="bento-rt"     type="bento/deflate-b86">     运行时（压缩）
 *   <script id="bento-rt-css" type="bento/deflate-b86">     运行时的样式
 *
 * 后两块有几万字，**不能手写也不能手改**。所以这个脚本做的事是：
 * 拿一个现成的 `.bento.html` 当模板，**只换掉 `#bento-doc` 那一块**，
 * 其余原样搬过去。
 *
 * ## 为什么要传一个模板进来
 *
 * 运行时是 bento 项目的东西（MIT，见文件里自带的那段 NOTICE），**不进这个仓库**。
 * 但奁本身会在设备上从 `bento.page` 更新运行时，任何已有的 `.bento.html`
 * 里都带着一份 —— 手边有任何一个就够了。
 *
 * 将来运行时升级了，用新的模板重新跑一遍这个脚本即可，内容不用动。
 *
 * ## 运行时的来源与许可
 *
 * bento/slides —— **MIT License，© 2026 The Bento authors**。
 * 它内嵌 reveal.js（MIT）、moveable/selecto 及 @daybrush/@scena/@egjs/@cfcs
 * 系列（MIT）、以及 Fraunces 和 Instrument Sans 两个字体（OFL）。
 * 这些声明**每个保存下来的 bento 文档里都自带一份**（在 HTML 注释里），
 * 所以 MIT 要求的"随副本附上许可声明"这条自动满足 —— 不要把那一段注释删掉。
 */
import { readFileSync, writeFileSync } from 'node:fs';
import { resolve, dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');

// ── 排版辅助。画布 1280×720（16:9 —— 横着看才是它该有的样子）──
const W = 1280, H = 720;
const BG = '#1c1917';        // 漆底
const SURFACE = '#262019';   // 卡片
const INK = '#e8e2d8';
const MUTED = '#9a9186';
const GOLD = '#f0b429';
const FONT = "'Microsoft YaHei','PingFang SC','HarmonyOS Sans SC','Noto Sans CJK SC','Heiti SC',sans-serif";

const rect = (id, x, y, w, h, fill, o = {}) => {
  const e = {
    id, type: 'shape', shape: o.shape || 'rect', x, y, w, h,
    fill, stroke: o.stroke || 'none', strokeWidth: o.strokeWidth || 0,
    radius: o.radius || 0, rotation: 0, opacity: o.opacity === undefined ? 1 : o.opacity
  };
  if (o.fx) { e.fx = o.fx; }
  return e;
};

const text = (id, x, y, w, h, html, size, color, o = {}) => {
  const e = {
    id, type: 'text', x, y, w, h, html,
    fontSize: size, fontFamily: FONT,
    fontWeight: o.weight || 400,
    color, align: o.align || 'left', valign: o.valign || 'top',
    lineHeight: o.lineHeight || 1.35,
    letterSpacing: o.letterSpacing || 0,
    rotation: 0, opacity: 1
  };
  if (o.fx) { e.fx = o.fx; }
  return e;
};

/**
 * 图片元素。`src` 写 `asset:<键>`，真正的字节在文档顶层 `assets` 里
 * （值是一个 data URL）—— 和文本一起内嵌在同一个文件里，所以文档仍然是
 * 自包含的，拷走一个文件就带走了图。
 *
 * `fit: 'contain'` 里的 `fx` 是 bento 的动效字段，schema 是从运行时里读出来的
 * （`bento-rt` 是 b86+deflate 压的，解开就能看到）：
 *
 *   enter     fade-up | fade | fade-down | slide-left | slide-right | slide-up | slide-down
 *   enterDur  0..600      入场时长
 *   order     先后次序，数值小的先出场
 *   ambient   kenburns    持续的缓慢漂移/缩放（静态图"呼吸"）
 *   ken       { dir: drift|out|in, scale, duration }
 *   loop      { type: dash-march|motion-path, path, duration, ease }  沿着路径循环
 */
const image = (id, x, y, w, h, src, o = {}) => {
  const e = {
    id, type: 'image', x, y, w, h, src: `asset:${src}`,
    fit: o.fit || 'contain', radius: o.radius || 0,
    rotation: 0, opacity: o.opacity === undefined ? 1 : o.opacity
  };
  if (o.fx) { e.fx = o.fx; }
  return e;
};

/** 一页的通用底：底色 + 页码 */
function page(id, bg, extra) {
  return {
    id, background: bg, transition: 'none', notes: '',
    elements: [rect(`${id}-bg`, 0, 0, W, H, bg)].concat(extra || [])
  };
}

// ── 标识图 ──────────────────────────────────────────────────────────
//
// 「奁」字。金色 / 透明底，字形用的是 HarmonyOS Sans SC Medium —— 和界面里
// 那个「奁」字是同一个字体（应用没指定字体族，走系统默认），所以文档里的
// 标识和首页左上角的印章是同一个字。
//
// 生成命令见 sample-src/README.md。**改图之后要重新跑这个脚本**，
// 因为字节是被 base64 嵌进文档 JSON 里的。
const MARK_PNG = join(ROOT, 'apps/lian/sample-src/assets/mark-lian.png');
const MARK_DATA_URL = `data:image/png;base64,${readFileSync(MARK_PNG).toString('base64')}`;

/**
 * 右上角的标识。第 2 页起每页都挂同一个 —— 同一张图在文档里用多次，
 * `assets` 里只存一份字节。
 *
 * `order: 0` 是让它**最先出场**：corner 标记是这一页的"框"，框先立住，
 * 内容再进来，看起来才稳。封面不挂，因为封面上这个大图本身就是主角。
 */
const cornerMark = (id) => image(`${id}-mark`, 1136, 64, 56, 56, 'mark',
  { fx: { enter: 'fade', order: 0, enterDur: 240 } });

// ── 内容 ─────────────────────────────────────────────────────────────
//
// 这份示例讲的就是「奁」自己 —— 和 kanban 那份一样，示例本身就是文档，
// 不需要另找题材。
const slides = [

  // ① 封面 —— 四样东西按 order 依次入场
  //
  // 原来是拿 `奁` 当文字排的，现在换成图片：同一个字，但成了一张真正的
  // 资产。这一页因此演示了三件事 —— 图片资产、入场动效的排序、kenburns。
  page('cover', BG, [
    rect('cover-line', 88, 214, 8, 292, GOLD, { fx: { enter: 'fade', order: 0, enterDur: 300 } }),
    /*
     * ⚠️ 这里**不能**同时给 `ambient: 'kenburns'`。
     *
     * 试过，结果是这张图整个不显示 —— 同一页上 order 0/2/3 的元素都正常
     * 出场，只有它空着（一个几乎看不见的方框）。`enter` 和 `ambient` 打架，
     * 元素停在透明度 0 上。
     *
     * 现有的 bento 文档里 `enter` 用了 17 次、`ambient` 一次都没用过，
     * 所以这个组合本来就没被验证过 —— 不是我们写错了字段名，是这条路不通。
     */
    image('cover-mark', 118, 205, 310, 310, 'mark', {
      fx: { enter: 'fade-up', order: 1, enterDur: 520 }
    }),
    text('cover-t', 470, 268, 720, 90, '单文件 HTML 应用容器', 60, INK,
      { weight: 500, fx: { enter: 'fade-up', order: 2, enterDur: 420 } }),
    text('cover-s', 470, 372, 720, 60,
      'lián · 古代的一种漆器盒子<br>盒子本身不重要，装进去的东西才重要',
      24, MUTED, { lineHeight: 1.7, fx: { enter: 'fade-up', order: 3, enterDur: 420 } })
  ]),

  // ② 三种格式
  page('formats', BG, [
    text('fmt-t', 88, 64, 900, 70, '三种格式，一个入口', 50, INK, { weight: 500 }),
    text('fmt-s', 88, 140, 900, 40, '都拖进奁里，都变成一个应用', 22, MUTED),

    ...[
      ['①', '.capsule', '打包好的应用', '界面、代码、存档、图片全在一个文件里。导入之后直接就是完整可用的状态 —— 数据不用自己录。'],
      ['②', '.bento.html', '文档', '自包含，含编辑器运行时。排版和内容内嵌在同一个文件里，打开就是成品。'],
      ['③', '.html', '普通单文件网页', '一个文件两种身份：双击打开是个网页，拖进奁里就是个应用。代码一行不用改。']
    ].flatMap(([n, name, kind, desc], i) => {
      const x = 88 + i * 376;
      return [
        rect(`f${i}-card`, x, 226, 344, 372, SURFACE, { radius: 22 }),
        text(`f${i}-n`, x + 30, 254, 60, 50, n, 30, GOLD, { weight: 500 }),
        text(`f${i}-name`, x + 30, 314, 284, 46, name, 26, INK, { weight: 500 }),
        text(`f${i}-kind`, x + 30, 366, 284, 32, kind, 17, GOLD),
        text(`f${i}-desc`, x + 30, 414, 284, 160, desc, 16, MUTED, { lineHeight: 1.75 })
      ];
    }),
    cornerMark('formats')
  ]),

  // ③ 一个文件两种身份
  page('dual', BG, [
    text('dual-t', 88, 64, 1000, 70, '同一份文件，两种身份', 50, INK, { weight: 500 }),
    text('dual-s', 88, 142, 1000, 40,
      '容器里的应用检测 window.capsule 是否存在，不存在就降级 —— 这是第③种格式的全部秘密',
      20, MUTED),

    rect('dual-l', 88, 232, 520, 320, SURFACE, { radius: 22 }),
    text('dual-lt', 124, 268, 448, 44, '在浏览器里打开', 24, GOLD, { weight: 500 }),
    text('dual-ld', 124, 330, 448, 190,
      '没有 window.capsule<br>→ 降级到 localStorage<br>→ 数据只存在那个浏览器里',
      18, MUTED, { lineHeight: 2.0 }),

    rect('dual-r', 664, 232, 520, 320, SURFACE, { radius: 22 }),
    text('dual-rt', 700, 268, 448, 44, '拖进奁里', 24, GOLD, { weight: 500 }),
    text('dual-rd', 700, 330, 448, 190,
      '有 window.capsule<br>→ 数据落在应用自己的沙箱<br>→ 卸载前一直在，能导出、能同步',
      18, MUTED, { lineHeight: 2.0 }),

    text('dual-foot', 88, 596, 1096, 50,
      '同一段代码，两条存储路径。应用不需要为容器写任何东西。',
      19, INK, { align: 'center' }),
    cornerMark('dual')
  ]),

  // ④ 数据在你自己手里
  page('data', BG, [
    text('data-t', 88, 64, 1000, 70, '数据在你自己手里', 50, INK, { weight: 500 }),

    ...[
      ['不用注册', '没有账号系统、没有使用统计、没有崩溃上报'],
      ['没有服务器', '奁只在两处联网，且都必须由你触发。不配置网盘就一行数据都不会出去'],
      ['能带走', '每个应用可以导出成 .capsule —— 界面、数据、图片打成一个文件']
    ].flatMap(([h, d], i) => [
      rect(`d${i}-dot`, 96, 214 + i * 132, 14, 14, GOLD, { radius: 7 }),
      text(`d${i}-h`, 136, 198 + i * 132, 400, 44, h, 26, INK, { weight: 500 }),
      text(`d${i}-d`, 136, 246 + i * 132, 1000, 80, d, 19, MUTED, { lineHeight: 1.7 })
    ]),
    cornerMark('data')
  ]),

  // ⑤ 结尾
  page('end', BG, [
    rect('end-line', 520, 300, 240, 4, GOLD),
    text('end-t', 240, 340, 800, 90, '它是一只盒子，装的是应用', 44, INK,
      { align: 'center', weight: 500 }),
    text('end-s', 240, 452, 800, 50, '奁 · 长按左上角的印章可以重新导入示例', 18, MUTED,
      { align: 'center' }),
    cornerMark('end')
  ])
];

const doc = {
  format: 'bento/slides',
  version: 1,
  title: '奁 · 三种格式',
  size: { width: W, height: H },
  theme: { background: BG, color: INK, accent: GOLD, fontFamily: FONT },
  meta: {
    author: '', subject: '奁 · 单文件 HTML 应用容器',
    event: '', keywords: 'capsule, bento, HTML, 容器, 示例'
  },
  /*
   * 图片资产。键就是元素里 `src: "asset:<键>"` 的那个键。
   * 值是 data URL —— 和文档 JSON 一起内嵌在这个文件里，所以文档仍然是
   * 自包含的：拷走一个 .bento.html 就带走了图，不依赖任何外部路径。
   */
  assets: { mark: MARK_DATA_URL },
  slides
};

// ── 组装 ─────────────────────────────────────────────────────────────
const srcPath = process.argv[2];
if (!srcPath) {
  console.error(`用法：node tools/make-bento-demo.mjs <任意一个 .bento.html> [-o 输出]

需要一个现成的 .bento.html 当模板 —— 运行时从那里面搬，内容换成我们的。
手边没有的话：随包的示例、或者从 bento.page 随便存一份都行。`);
  process.exit(1);
}

const src = readFileSync(resolve(srcPath), 'utf8');
const re = /(<script type="application\/bento\+json" id="bento-doc">)([\s\S]*?)(<\/script>)/;
if (!re.test(src)) {
  throw new Error(`${srcPath} 里没有 #bento-doc —— 它不是一份 bento 文档？`);
}
const json = JSON.stringify(doc);
const out = src.replace(re, (_m, a, _body, c) => a + json + c);

// 自查：换完之后必须还是完整的三块
for (const marker of ['id="bento-rt"', 'id="bento-rt-css"', 'id="bento-doc"', 'id="app"']) {
  if (!out.includes(marker)) {
    throw new Error(`替换后丢了 ${marker} —— 不要把整份文件重写，只换 bento-doc 那块`);
  }
}

/*
 * 自查：图必须真的嵌进去了。
 *
 * `assets` 少一项、或者 `src` 里的键名写错，文档照样能打开、也不报错 ——
 * 只是那一页的图是空的，要翻到那一页肉眼才发现。所以在这里断言。
 */
if (!json.includes('data:image/png;base64,')) {
  throw new Error('图片资产没嵌进文档 —— 检查 assets 和 mark-lian.png');
}
const imgCount = slides.reduce(
  (n, s) => n + s.elements.filter((e) => e.type === 'image').length, 0);
if (imgCount !== slides.length) {
  throw new Error(`图片元素 ${imgCount} 个，应该是 ${slides.length} 个` +
    '（封面一张大的 + 其余每页右上角一张）');
}
const orphan = slides.flatMap((s) => s.elements)
  .filter((e) => e.type === 'image' && !doc.assets[e.src.replace('asset:', '')]);
if (orphan.length > 0) {
  throw new Error(`这些图片元素指向了 assets 里没有的键：${orphan.map((e) => e.src).join(', ')}`);
}

const outIdx = process.argv.indexOf('-o');
const outPath = outIdx >= 0 && process.argv[outIdx + 1]
  ? resolve(process.argv[outIdx + 1])
  : join(ROOT, 'apps/lian/entry/src/main/resources/rawfile/samples/demo-bento.bento.html');

writeFileSync(outPath, out);
console.log(`✓ ${outPath.replace(ROOT + '/', '')}`);
console.log(`  文档 JSON ${(json.length / 1024).toFixed(1)} KB，${slides.length} 页，总 ${(out.length / 1024).toFixed(0)} KB`);
