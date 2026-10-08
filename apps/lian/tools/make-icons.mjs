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
 * 提审材料属于发布产物，和 `releases/` 是一类东西。`--out` 可以改。
 *
 * `--apply` 才是写回工程的那一步：那两处是**应用自己的图标**（桌面显示用的），
 * 和市场要交的 1024 图标不是一回事，只是同源。
 * 注意工程里图标有两个位置，名字不一样 —— **只改一处是踩过的坑**
 * （桌面图标一直是旧的，因为改的是应用内那个）：
 *
 *   AppScope/resources/base/media/app_icon.png    桌面 / 市场图标
 *   entry/src/main/resources/base/media/icon.png  应用内图标
 *
 * ─────────────────────────────────────────────────────────────────────
 *
 * ## 这一版（v3「戗金漆奁」）为什么是这个样子
 *
 * 2026-10-08 换的。前两版都是**字形**（v1 盒中字 / v2 一线盖缝，都是「奁」字
 * 配一道盖缝光）。这一版换成了**器物**——一只汉代漆奁的样子。
 *
 * ### 为什么放弃字形
 *
 * v2 当时的理由是"小尺寸下字能占满、最稳"。那个理由成立，但它悬在一个
 * 没被质疑的前提上：**「奁」这个字大多数人念不出也认不得**（显示名才要加
 * 拼音）。所以它在图标里从来不是"告诉你叫什么"，只是**一个占面积的形状**。
 * 既然如此，就没有必要为了保住这个形状而牺牲"能看出这是个装东西的盒子"。
 *
 * ### 形状取自哪件实物
 *
 * **湖南省博物馆藏 针刻纹小奁**：通高 8cm、底径 8.7cm（高宽比 0.92，近乎正方），
 * 夹纻胎（薄壁、轻巧），盖隆起，器身以针刻几何纹带加朱绘点纹分层。
 *
 * ### 颜色不是配的，是工艺本身
 *
 * **「戗金」= 在针刻的线缝里填金彩。** 所以「深漆底 + 金线」不是我挑的配色，
 * 是这件器物的做法。这条把之前"朱红还是金色"的犹豫直接解掉了 ——
 * 朱红是这件实物的实际状态（照片上线缝里填的是朱红），而戗金是同一技法
 * 在汉代的发展，正好也是应用现有的配色。
 *
 * ### 画的时候最关键的一条：横线必须是弧
 *
 * 第一版把器身的横线全画成直的，结果整体读起来像**帐篷或者手提箱** ——
 * 因为这是个**圆柱**，圆柱上任何一道环绕的线看上去都是**椭圆弧**。
 * 圆顶变成尖顶、盒身变成方箱，全是这一条造成的。改成弧之后才像圆盒。
 *
 * ### 主图必须按 48px 来设计，不是按 1024
 *
 * 第一版我在这里按尺寸分了四档减细节 —— **那是错的**：系统只拿**一张**图标
 * 资源缩放着用，48px 那档是从 1024 缩下来的，那几档降级代码永远不会执行。
 *
 * 所以**只有一份主图，而它必须为最小的那档设计**。实测缩到 48px 之后：
 *
 *   · 十道线 → 糊成一团
 *   · 两道"菱形纹带"（实物上真有）→ 缩下去变成刺眼的虚线噪声
 *   · 圆顶占高 41% → 看着像提篮的把手（实物约 30%）
 *
 * 改法：线减到 8 道、线宽按最终像素给到 1.9%（48px 下约 1px，刚好立得住）、
 * 圆顶压平到 30%、去掉菱形带，只留点纹（点很小，缩下去只是一层质感，
 * 不会变成噪声）。
 *
 * 真实的云气纹（流动的 S 形卷曲）在这个尺度上**画不了字面意思**，收成一道
 * 同心弧；这是取舍，不是遗漏。
 *
 * ### 最后一处修正：盒子要有实体，不能是线框
 *
 * 中间试过一版把线加粗，「线框」的两个方向就都暴露了：**线细了缩到 48px 就
 * 消失，线粗了整块变金、整个图标读成一只提篮**。
 *
 * 根子在于我把它画成了线框 —— 而真实的漆奁是**一只深色的器物**，金线只是
 * 它表面的装饰。改成「盒身填一档比底色亮的漆色 + 金线刻在上面」之后，
 * 48px 看到的是"一只深色的盒子 + 一层金线纹理"，大尺寸下金线仍然是细的。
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
const GROUND = '#1c1917';                 // 漆底
const GOLD = '#f0b429';                   // 描金 / 戗金

/*
 * 盒身自己的漆色。
 *
 * **它和底色的差要够大** —— 第一版用 #3a2f24，和底色 #1c1917 太近，结果整只
 * 盒子实际上是被金边"描"出来的轮廓，没读成"一只深色的器物"，而是读成
 * "一个描金边的形状" —— 和我们要的正好相反。
 *
 * 提到 #4c3b29 之后（明度约 23% vs 底色的 10%），盒身才真的是一块漆。
 * 再亮就不是漆器了。
 */
const LACQUER = '#4c3b29';
const SIZES = [216, 512, 1024];

/*
 * 几何。都在 300×300 的坐标系里，SVG 负责缩放到实际尺寸。
 *
 *   盖沿最宽处 y=132，底 y=240（高 108）；盖顶顶点 y=86（圆顶占高约 30%）
 *   盖沿半宽 105，底半宽 92 —— **器身收底**，下窄上宽
 *
 * 收底不是装饰：那件实物本来就微微收底，而且等高的话整只盒子会显得笨。
 * 收掉 13% 之后有了一点"立起来"的劲。
 */
const CX = 150;
const DOME = 132;
const SEAM = 150;
const BASE = 240;
const APEX = 86;
const R_TOP = 105;    // 盖沿处半宽
const R_BOT = 92;     // 底处半宽
const RY = 16;        // 椭圆纵向半径 —— 决定"看上去多圆"

/** 某个高度上的半宽。器身是收的，所以横线不能都按同一个半径画 */
function radiusAt(y) {
  const t = Math.max(0, Math.min(1, (y - DOME) / (BASE - DOME)));
  return R_TOP + (R_BOT - R_TOP) * t;
}

/** 环绕器身的一道横线。**必须是弧，不能是直线** —— 见文件头 */
function band(y) {
  const rx = radiusAt(y);
  return `M ${(CX - rx).toFixed(1)},${y} A ${rx.toFixed(1)},${RY} 0 0 0 ${(CX + rx).toFixed(1)},${y}`;
}

/** 盖顶：从盖沿两端起拱到顶点 */
function dome(apex) {
  const yc = (apex - (DOME + DOME) / 4) * 2;
  return `M ${CX - R_TOP},${DOME} Q ${CX},${yc.toFixed(1)} ${CX + R_TOP},${DOME}`;
}

/** 盖顶弧上的一点（t 从 0 到 1） */
function domePoint(t, apex) {
  const yc = (apex - (DOME + DOME) / 4) * 2;
  const u = 1 - t;
  return [u * u * (CX - R_TOP) + 2 * u * t * CX + t * t * (CX + R_TOP),
          u * u * DOME + 2 * u * t * yc + t * t * DOME];
}

/** 弧上的一点 —— 点纹要贴着弧走，不能落在直线上 */
function onBand(y, t) {
  const rx = radiusAt(y);
  const x = CX - rx + 2 * rx * t;
  return [x, y + RY * Math.sin(Math.PI * t)];
}

/** 菱形纹带。真纹样经不起缩小，所以只做得很小、很稀 */
function diamondBand(y, n, h) {
  const out = [];
  for (let i = 0; i < n; i++) {
    const [x, yy] = onBand(y, (i + 0.5) / n);
    out.push(`M ${(x - h).toFixed(1)},${yy.toFixed(1)} L ${x.toFixed(1)},${(yy - h).toFixed(1)} ` +
      `L ${(x + h).toFixed(1)},${yy.toFixed(1)} L ${x.toFixed(1)},${(yy + h).toFixed(1)} Z`);
  }
  return out.join(' ');
}

/**
 * 画出来。
 *
 * `size` 是**最终像素尺寸** —— 线宽按它算，不写死。
 * 小尺寸给一个可见的下限，不跟着等比缩细。
 */
/**
 * 视觉排版。
 *
 * 几何画完之后，还有三件**纯视觉**的事要做 —— 这三件才是"精致"和"能用"的区别：
 *
 *   1. **放大到填满**。原始几何只占画布竖向 57%、横向 70%，看着像缩在中间。
 *   2. **视觉居中，不是几何居中**。椭圆底让整只盒子"看上去更沉"，几何中心在
 *      y=171，比画布中心低了 21 个单位。按几何居中会显得往下坠。
 *   3. **线宽分层级**。结构线（轮廓、盖沿、缝）粗，纹样线（菱形、点纹）细 ——
 *      真实的针刻就是这个关系，**这个对比是"精致"的来源**。全都一样粗的话，
 *      再细也只是"线稿"，不是"刻出来的"。
 */
const BOX_CY = 171;          // 原始几何的实际视觉重心
const FIT = 1.086;           // 放大到横竖匹配
const WRAP = `translate(${(150 - FIT * 150).toFixed(1)},${(150 - FIT * BOX_CY).toFixed(1)}) scale(${FIT})`;

function artFor(size) {
  const sw = size * 0.0082;
  const paths = [];

  const sil = `M ${CX - R_TOP},${DOME} Q ${CX},${((APEX - DOME / 2) * 2).toFixed(1)} ${CX + R_TOP},${DOME} ` +
              `L ${CX + R_BOT},${BASE} A ${R_BOT},${RY} 0 0 1 ${CX - R_BOT},${BASE} Z`;

  // ── 结构线（粗）──
  paths.push({ d: band(DOME), w: 1.0 });      // 盖沿
  paths.push({ d: band(SEAM), w: 0.78 });     // 缝
  paths.push({ d: band(BASE), w: 0.9 });      // 底
  paths.push({ d: band(178), w: 0.72 });      // 器身主横线
  paths.push({ d: dome(APEX), w: 0.85 });     // 盖顶轮廓
  paths.push({ d: `M ${CX - R_TOP},${DOME} L ${CX - R_BOT},${BASE}`, w: 0.85 });
  paths.push({ d: `M ${CX + R_TOP},${DOME} L ${CX + R_BOT},${BASE}`, w: 0.85 });

  // ── 纹样线（细）──
  for (const [t0, t1, rise, w] of [[0.35, 0.65, 84, 0.42], [0.27, 0.73, 90, 0.3]]) {
    const p0 = domePoint(t0, rise), p1 = domePoint(t1, rise);
    const cy = (rise - (p0[1] + p1[1]) / 4) * 2;
    paths.push({
      d: `M ${p0[0].toFixed(1)},${p0[1].toFixed(1)} Q ${CX},${cy.toFixed(1)} ${p1[0].toFixed(1)},${p1[1].toFixed(1)}`,
      w: w
    });
  }
  paths.push({ d: band(206), w: 0.45 });
  paths.push({ d: band(BASE - 11), w: 0.4 });
  paths.push({ d: diamondBand(SEAM + 13, 9, 4.0), w: 0.34 });
  paths.push({ d: diamondBand(BASE - 11, 10, 3.6), w: 0.3 });

  // ── 点纹：只放两排。三排会变成纹理，两排还看得出是"点" ──
  let dots = '';
  for (const y of [SEAM, 178]) {
    for (let i = 1; i <= 7; i++) {
      const [x, yy] = onBand(y, i / 8);
      dots += `<circle cx="${x.toFixed(1)}" cy="${yy.toFixed(1)}" r="2.5"/>`;
    }
  }

  const body = paths.map((p) =>
    `<path d="${p.d}" stroke-width="${(sw * p.w).toFixed(2)}"/>`).join('');

  return `<defs>
      <linearGradient id="lac" x1="0" y1="0" x2="0" y2="1">
        <stop offset="0" stop-color="#57442e"/>
        <stop offset="1" stop-color="#3f3021"/>
      </linearGradient>
    </defs>
    <g transform="${WRAP}">
      <path d="${sil}" fill="url(#lac)"/>
      <g fill="none" stroke="${GOLD}" stroke-linecap="round"
         stroke-linejoin="round" vector-effect="non-scaling-stroke">${body}</g>
      <g fill="${GOLD}">${dots}</g>
    </g>`;
}

function htmlFor(size) {
  return `<!DOCTYPE html>
<html><head><meta charset="utf-8"><style>
  * { margin:0; padding:0; }
  html, body { width:${size}px; height:${size}px; }
  /* 极轻的暖调径向。**不是模拟材质** —— 只是让四角略沉、中心略亮，
     死平的一块深色会让整张图看着"没做完"。半径给得很大、落差只有几个百分点。 */
  body { background:radial-gradient(circle at 50% 40%, #241d17 0%, #16120e 78%); overflow:hidden; }
  svg { display:block; width:${size}px; height:${size}px; }
</style></head>
<body><svg viewBox="0 0 300 300" xmlns="http://www.w3.org/2000/svg">
  ${artFor(size)}
</svg></body></html>`;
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
 * 这张图标是**大块纯色 + 细线**，PNG 对这类内容很有效率，但 chromium 截出来的
 * 原始文件仍然偏大，而它在 HAP 里要放两份（`AppScope` 和 `entry` 各一份）。
 * 量化到 256 色能砍掉一大半，**肉眼看不出区别**（就两个颜色，加上抗锯齿的过渡）。
 * 图标是纯不透明的，不需要 alpha 通道。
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
    console.log('  → 差异偏大。先看 /tmp/icon-check/512.png 再决定');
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
