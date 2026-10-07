#!/usr/bin/env node
/**
 * 出一套应用图标（应用市场要 216 / 512 / 1024 三个尺寸）。
 *
 *   node tools/make-icons.mjs            出图到发布工作区
 *   node tools/make-icons.mjs --check    只和现有的比，不写文件
 *   node tools/make-icons.mjs --apply    出图并覆盖工程里那两处图标
 *
 * 需要系统里有 chromium（不需要装 playwright —— 用命令行截图就够，
 * 少一层 npm 依赖，换台机器也能跑）。
 *
 * ## 图出到哪
 *
 * **发布工作区**（`~/harmony/apps/lian/store/icon/`），不是工程里。
 * 提审材料属于发布产物，和 `releases/` 是一类东西 —— 三个工程原本都没有
 * `store/` 目录，不该为这个往应用仓库里塞二进制。`--out` 可以改。
 *
 * `--apply` 才是写回工程的那一步：那两处是**应用自己的图标**（桌面显示用的），
 * 和市场要交的 1024 图标不是一回事，只是同源。
 *
 * ## 为什么要渲染，不能放大
 *
 * 工程里原来的 app_icon.png 只有 512。市场要 1024 —— 直接把 512 放大一倍
 * 会糊：那圈一像素的描金边和汉字的笔画边缘是最先烂掉的地方。
 * 这份图标本来就是 CSS 画出来的（背景色 + 内嵌圆角描边 + 一个汉字），
 * 按同一个配方重新渲染任意尺寸才是对的。
 *
 * ## 每个尺寸单独排版，不是缩放
 *
 * 216 不是 1024 缩来的。只有那圈描边例外：它是**一像素**的细线，
 * 按比例缩会在小尺寸下糊成一道灰边，所以小尺寸给一个可见的下限。
 *
 * ## 覆盖的那两处
 *
 * 工程里图标有两个位置，名字不一样 —— **只改一处是踩过的坑**
 * （桌面图标一直是旧的，因为改的是应用内那个）：
 *
 *   AppScope/resources/base/media/app_icon.png    桌面 / 市场图标
 *   entry/src/main/resources/base/media/icon.png  应用内图标
 */
import { writeFileSync, readFileSync, mkdirSync, existsSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { dirname, resolve, join } from 'node:path';
import { homedir } from 'node:os';
import { fileURLToPath } from 'node:url';

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const CHECK = process.argv.includes('--check');
const APPLY = process.argv.includes('--apply');

// ── 设计参数。改这里等于改图标。──
//
// ## 这一版（v2「一线盖缝」）为什么是这个样子
//
// 2026-10-07 换的。原来是「字居中 + 内嵌细边」，干净但没有意境。
// 试过三版：
//
//   v1 盒中字   盖 + 盒身 + 缝光，三样都在说「盒子」
//   v2 一线盖缝 只有一道盖缝光，字最大
//   v3 盒中字+外框  再加一圈外框
//
// **选 v2 是因为小尺寸下的可读性。** v1/v3 的盒身线在 48px 时变成字周围
// 的一圈噪点，字被迫缩小；v2 没有盒身线，字能占满，而"字在盖下"这层意思
// 靠**光和字的位置**就说清了 —— 意境不必多画一个盒子。
//
// 「奁」是个大多数人第一次见的字，图标的第一个任务是**让人认得出它**，
// 第二个才是好看。这个次序不能反。
const BG = '#1c1917';                    // 漆底
const GOLD = '#f0b429';                  // 描金
const FRAME = 'rgba(240,180,41,.36)';    // 内嵌那道细边（比上一版淡一点，别和盖缝抢）
const GLYPH = '奁';
const BASE = 220;                        // 设计基准画布
const SIZES = [216, 512, 1024];

function htmlFor(size) {
  const s = size / BASE;
  // 一像素的线在小尺寸下会糊，给一个可见的下限
  const px = (v) => Math.max(1, Math.round(v * s));
  const inset = 9 * s;
  const border = px(1);
  const lidH = px(2.6);                  // 盖缝那道线
  const fontSize = 118 * s;              // 字占比：118/220 ≈ 54%（旧版是 57%，不能为了氛围把字缩小太多）
  return `<!DOCTYPE html>
<html><head><meta charset="utf-8"><style>
  * { margin:0; padding:0; }
  html, body { width:${size}px; height:${size}px; }
  body {
    /* 深漆底：右上偏亮一点点，像有光从那边过来，不是一块死色 */
    background:radial-gradient(circle at 50% 40%, #2b2219 0%, #14100c 78%);
    display:flex; align-items:center; justify-content:center;
    position:relative; overflow:hidden;
    font-family:"Noto Sans CJK SC","Source Han Sans SC","Noto Sans SC",sans-serif;
  }
  /* 盖缝：两端渐隐的金线，不是一根硬杠 */
  .lid {
    position:absolute; top:12%; left:13%; right:13%; height:${lidH}px;
    background:linear-gradient(90deg, rgba(240,180,41,0), rgba(255,220,140,.95), rgba(240,180,41,0));
  }
  /* 缝里透出来的光。盖在字上方，位置本身就在说"字在盖下" */
  .glow {
    position:absolute; top:14%; left:18%; right:18%; height:14%;
    background:radial-gradient(ellipse at 50% 0%, rgba(255,214,120,.42), rgba(255,214,120,0) 72%);
    filter:blur(${Math.max(1, 4 * s)}px);
  }
  .frame { position:absolute; inset:${inset}px; border-radius:18%; border:${border}px solid ${FRAME}; }
  /* 字**不是居中**的，是"坐在盖下面"：上边留出缝的位置，所以用绝对定位从
     33% 起排。用 flex 居中再拿 margin 调是不行的 —— 百分比 margin 参照的是
     包含块的**宽度**，在这里碰巧是正方形才没出错，换个比例就错位。 */
  .ch {
    position:absolute; top:29%; left:0; right:0; text-align:center;
    font-size:${fontSize}px; line-height:1; color:${GOLD}; font-weight:500;
    text-shadow:0 0 ${Math.round(20 * s)}px rgba(240,180,41,.26);
  }
</style></head>
<body>
  <div class="frame"></div>
  <div class="lid"></div>
  <div class="glow"></div>
  <span class="ch">${GLYPH}</span>
</body></html>`;
}

function chromiumBin() {
  for (const name of ['chromium', 'chromium-browser', 'google-chrome', 'google-chrome-stable']) {
    for (const dir of (process.env.PATH || '').split(':')) {
      const p = join(dir, name);
      if (existsSync(p)) return p;
    }
  }
  throw new Error('找不到 chromium —— 装一个，或改成用 playwright');
}

function render(size, outPath) {
  const tmpHtml = `/tmp/lian-icon-${size}.html`;
  writeFileSync(tmpHtml, htmlFor(size));
  execFileSync(chromiumBin(), [
    '--headless',
    '--disable-gpu',
    '--no-sandbox',
    '--hide-scrollbars',
    '--force-device-scale-factor=1',    // 不加的话 HiDPI 屏会截成两倍大
    `--window-size=${size},${size}`,
    `--screenshot=${outPath}`,
    `file://${tmpHtml}`,
  ], { stdio: ['ignore', 'ignore', 'pipe'] });
  if (!existsSync(outPath)) throw new Error(`没截出图：${outPath}`);
  shrink(outPath);
}

/**
 * 压一下 PNG。
 *
 * 这张图标是**渐变 + 辉光**，PNG 最不擅长这种内容：chromium 直接截出来
 * 512 是 137KB，而它在 HAP 里要放两份（`AppScope` 和 `entry` 各一份），
 * 一下子把包撑大 250KB —— 比原来那张平面图标大八倍。
 *
 * 量化到 256 色降到 33KB（约 1/4），**肉眼看不出区别**（167 个颜色就够
 * 表达这个渐变，没有色带）。图标是纯不透明的，不需要 alpha 通道。
 *
 * 用 ImageMagick；没有就跳过 —— 压不压都能用，不该因为缺个工具就跑不了。
 */
function shrink(pngPath) {
  try {
    execFileSync('magick', ['convert', pngPath, '-colors', '256', '-strip', pngPath],
      { stdio: ['ignore', 'ignore', 'pipe'] });
  } catch (e) {
    try {
      // 老版本 ImageMagick 没有 magick 前缀命令
      execFileSync('convert', [pngPath, '-colors', '256', '-strip', pngPath],
        { stdio: ['ignore', 'ignore', 'pipe'] });
    } catch (e2) {
      // 没有 ImageMagick：留原图，不报错
    }
  }
}

// ── --check：和工程里现有的 512 比，确认配方没被改过 ──
if (CHECK) {
  const existing = join(ROOT, 'AppScope/resources/base/media/app_icon.png');
  if (!existsSync(existing)) {
    console.log(`没有可对比的文件：${existing}`);
    process.exit(1);
  }
  mkdirSync('/tmp/icon-check', { recursive: true });
  const rendered = '/tmp/icon-check/512.png';
  render(512, rendered);

  const total = 512 * 512;
  let diff = 0;
  try {
    // 图像完全相同时 compare 返回 0 且不打印；不同时返回非零并把差值写到 stderr。
    execFileSync('compare', ['-metric', 'AE', rendered, existing, 'null:'],
      { stdio: ['ignore', 'ignore', 'pipe'] });
  } catch (err) {
    // ImageMagick 7 打的是两个值：「883.301 (0.00336952)」—— 绝对数 + 归一化。
    // 直接 Number() 整个字符串会得到 NaN，得取第一个 token。
    diff = Number(String(err.stderr).trim().split(/\s+/)[0]);
    if (!Number.isFinite(diff)) diff = Infinity;
  }
  const pct = (diff / total * 100).toFixed(3);
  console.log('渲染结果 vs 现有 app_icon.png：');
  console.log(`  不同像素 ${diff} / ${total}  （${pct}%）`);
  if (diff / total < 0.02) {
    console.log('  → 配方对得上，可以出新尺寸');
  } else {
    console.log(`  → 差异偏大。先看 /tmp/icon-check/512.png 再决定`);
  }
  process.exit(0);
}

// ── 出图 ──
// 默认写到发布工作区。用 --out <目录> 改。
const outIdx = process.argv.indexOf('--out');
const DEFAULT_OUT = join(homedir(), 'harmony', 'apps', 'lian', 'store', 'icon');
const outDir = outIdx >= 0 && process.argv[outIdx + 1] ? process.argv[outIdx + 1] : DEFAULT_OUT;
mkdirSync(outDir, { recursive: true });
const made = [];
for (const size of SIZES) {
  const out = join(outDir, `app_icon-${size}.png`);
  render(size, out);
  made.push(out);
  console.log(`  app_icon-${size}.png`);
}

if (APPLY) {
  // 桌面图标用 512 那一档（工程里原本就是 512）
  const src = made.find((p) => p.includes('-512.'));
  for (const dest of [
    'AppScope/resources/base/media/app_icon.png',
    'entry/src/main/resources/base/media/icon.png',
  ]) {
    const full = join(ROOT, dest);
    if (existsSync(full)) {
      writeFileSync(full, readFileSync(src));
      console.log(`  已覆盖 ${dest}`);
    }
  }
}

console.log(`\n输出：${outDir.replace(ROOT + '/', '')}`);
if (!APPLY) {
  console.log('确认没问题后，加 --apply 覆盖工程里的两处图标。');
}
