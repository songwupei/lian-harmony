#!/usr/bin/env node
/*
 * 升级 .bento.html 里的运行时，保留文档内容。
 *
 * ## 为什么需要这个
 *
 * 每个 `.bento.html` 都是自包含的：文档数据（`#bento-doc`）和**渲染它的应用**
 * （`#bento-rt` + `#bento-rt-css`，都是 deflate+b86 压过的）在同一个文件里。
 * 所以文档会提示"有新版本"—— 它比的是自己内嵌的运行时和线上最新版。
 *
 * 升级不能重新下载一个最新版了事（那样文档内容就没了），也不能把文档 JSON
 * 导出来再导进去走一圈 GUI。正确的做法是**只替换运行时块**：
 *
 *     文档数据     ←  原样不动
 *     bento-rt-css ←  用最新版的（没变就等价于没换）
 *     bento-rt     ←  用最新版的
 *
 * 实测两个版本的差异：`bento-rt-css` 的 data-len 完全一致（26923），
 * 只有 `bento-rt` 从 648067 变成 650079 —— 变化确实集中在运行时。
 *
 * ## 用法
 *
 *   node tools/upgrade-bento.mjs <文件.bento.html> [--in-place]
 *   node tools/upgrade-bento.mjs <文件.bento.html> --runtime <最新版.bento.html>
 *
 * 默认输出到 `<名字>.upgraded.bento.html`，不动原文件。
 */
import { readFileSync, writeFileSync, existsSync, statSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { basename, dirname, join } from 'node:path';

const RELEASE_URL = 'https://bento.page/releases/slides/Bento_Slides.bento.html';

/**
 * 提取一个 <script id="..."> 块（含标签）。
 *
 * 注意 id 不一定紧跟 `<script`：文档块的写法是
 * `<script type="application/bento+json" id="bento-doc">`，属性顺序不固定，
 * 所以要在整个开始标签里找 id，不能假设它是第一个属性。
 */
function extractBlock(html, id) {
  const openRe = new RegExp(`<script\\b[^>]*\\bid="${id}"[^>]*>`, 'i');
  const m = openRe.exec(html);
  if (!m) {
    return null;
  }
  const start = m.index;
  const close = html.indexOf('</script>', start);
  if (close < 0) {
    return null;
  }
  return html.slice(start, close + '</script>'.length);
}

function attr(block, name) {
  const m = new RegExp(`${name}="([^"]*)"`).exec(block);
  return m ? m[1] : null;
}

function humanSize(n) {
  return n >= 1048576 ? (n / 1048576).toFixed(2) + ' MB' : Math.round(n / 1024) + ' KB';
}

function loadRuntime(pathOrUrl) {
  if (pathOrUrl.startsWith('http')) {
    // 用 curl 而不是 fetch：下载的是 700KB 的二进制感文本，curl 更稳
    const tmp = join('/tmp', 'bento-latest-' + Date.now() + '.html');
    execFileSync('curl', ['-fsSL', '-m', '90', '-A', 'Mozilla/5.0', pathOrUrl, '-o', tmp]);
    return { html: readFileSync(tmp, 'utf8'), from: pathOrUrl };
  }
  if (!existsSync(pathOrUrl)) {
    throw new Error(`找不到运行时文件：${pathOrUrl}`);
  }
  return { html: readFileSync(pathOrUrl, 'utf8'), from: pathOrUrl };
}

/**
 * 裁掉块里的压缩数据做安全校验。
 *
 * b86 的字符集里没有 `<`，所以理论上不会出现 `</script>` 把标签提前闭合。
 * 但这是**把别人的数据原样嵌进 HTML**，一旦猜错就是整页崩 —— 所以显式验一次，
 * 不靠"应该不会"。
 */
function assertSafe(block, id) {
  const body = block.slice(block.indexOf('>') + 1, block.lastIndexOf('</script>'));
  if (body.includes('</script')) {
    throw new Error(`${id} 的内容里出现了 </script>，嵌进 HTML 会破坏结构`);
  }
}

function main() {
  const args = process.argv.slice(2);
  if (args.length === 0) {
    console.error('用法: node tools/upgrade-bento.mjs <文件.bento.html> [--in-place] [--runtime <最新版>]');
    process.exit(2);
  }
  const target = args[0];
  const inPlace = args.includes('--in-place');
  const rtIdx = args.indexOf('--runtime');
  const runtimeSrc = rtIdx >= 0 ? args[rtIdx + 1] : RELEASE_URL;

  if (!existsSync(target)) {
    console.error(`找不到文件：${target}`);
    process.exit(2);
  }

  const original = readFileSync(target, 'utf8');
  console.log(`目标：${basename(target)}  (${humanSize(statSync(target).size)})`);

  const myDoc = extractBlock(original, 'bento-doc');
  if (!myDoc) {
    console.error('这个文件里没有 #bento-doc —— 不是 bento 文档？');
    process.exit(1);
  }

  const myRt = extractBlock(original, 'bento-rt');
  const myCss = extractBlock(original, 'bento-rt-css');
  if (!myRt) {
    console.error('这个文件里没有 #bento-rt —— 运行时块缺失，无法升级');
    process.exit(1);
  }

  console.log(`运行时来源：${runtimeSrc}`);
  const runtime = loadRuntime(runtimeSrc);
  const newRt = extractBlock(runtime.html, 'bento-rt');
  const newCss = extractBlock(runtime.html, 'bento-rt-css');
  if (!newRt) {
    console.error('运行时来源里没有 #bento-rt，下载到的可能不是一份 bento 应用');
    process.exit(1);
  }

  assertSafe(newRt, 'bento-rt');
  if (newCss) {
    assertSafe(newCss, 'bento-rt-css');
  }

  // ---- 变更报告：让"升了什么"看得见，而不是只报一句成功 ----
  const before = Number(attr(myRt, 'data-len') || 0);
  const after = Number(attr(newRt, 'data-len') || 0);
  console.log(`  bento-rt       ${before} → ${after}` + (before === after ? '  (无变化)' : ''));
  if (myCss && newCss) {
    const cb = Number(attr(myCss, 'data-len') || 0);
    const ca = Number(attr(newCss, 'data-len') || 0);
    console.log(`  bento-rt-css   ${cb} → ${ca}` + (cb === ca ? '  (无变化)' : ''));
  }
  console.log(`  bento-doc      ${myDoc.length} 字符  (不动)`);

  if (before === after && myCss && newCss &&
      Number(attr(myCss, 'data-len')) === Number(attr(newCss, 'data-len'))) {
    console.log('\n运行时已经是最新的，没什么可升。');
    if (!inPlace) {
      console.log('（未写文件）');
    }
    return;
  }

  // ---- 替换：从后往前替换，避免前面的替换让后面的索引失效 ----
  let out = original;
  const jobs = [];
  if (newCss && myCss) {
    jobs.push([myCss, newCss]);
  }
  jobs.push([myRt, newRt]);
  jobs.sort((a, b) => out.indexOf(b[0]) - out.indexOf(a[0]));
  for (const [oldBlock, newBlock] of jobs) {
    const at = out.indexOf(oldBlock);
    if (at < 0) {
      throw new Error('替换失败：在原文件里找不到要替换的块');
    }
    out = out.slice(0, at) + newBlock + out.slice(at + oldBlock.length);
  }

  // ---- 校验产物 ----
  const check = [
    ['文档数据还在', out.includes(myDoc)],
    ['新运行时已就位', out.includes(newRt)],
    ['只有一个 bento-doc', (out.match(/id="bento-doc"/g) || []).length === 1],
    ['只有一个 bento-rt', (out.match(/id="bento-rt"/g) || []).length === 1],
  ];
  let ok = true;
  for (const [label, pass] of check) {
    console.log(`  ${pass ? '✓' : '✗'} ${label}`);
    if (!pass) {
      ok = false;
    }
  }
  if (!ok) {
    console.error('\n校验没过，不写文件。');
    process.exit(1);
  }

  const dest = inPlace
    ? target
    : join(dirname(target), basename(target).replace(/\.bento\.html$/i, '') + '.upgraded.bento.html');
  writeFileSync(dest, out);
  console.log(`\n已写出：${dest}  (${humanSize(Buffer.byteLength(out))})`);
}

main();
