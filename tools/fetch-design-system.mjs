#!/usr/bin/env node
/**
 * 从桌面版 Capsule 的安装包里取出 `design-system.css`。
 *
 *   node tools/fetch-design-system.mjs                 取出来并写入工程
 *   node tools/fetch-design-system.mjs --check         只比，不写
 *   node tools/fetch-design-system.mjs --deb <路径>    指定安装包
 *
 * ## 为什么这个文件不在仓库里
 *
 * `design-system.css` **不是这个项目的代码**。它是桌面版 Capsule 的一部分，
 * 从 `Capsule_0.5.2_amd64.deb` 的可执行文件里嵌着的一份资源提取出来的。
 * 它属于别人的产品，不是公开规范，所以不进这个公开仓库 —— 由使用者自己
 * 按下面的步骤从官方安装包里取。
 *
 * ## 它为什么又必须存在
 *
 * 这份文件是**应用和宿主之间的契约**。奁里跑的每个应用都按 Capsule 的
 * 设计系统写 CSS（引用 `var(--space-xl)` 这类 token）；宿主需要提供**同一份**
 * 定义，应用的样式才成立。
 *
 * 早期这里放的是一份"照着 shadcn 命名手写的近似版"，看着像能用（颜色确实
 * 对），但**尺度 token 一个都没有** —— 应用用到的 41 个变量里 30 个没定义。
 * 而 `var()` 未定义会让**整条声明失效**，所以症状不是"颜色不对"，是
 * "内边距、字号、圆角全没了，内容贴到边上被切掉"。
 *
 * 判据：看到"某类样式整体消失"，先查 `var()` 有没有定义，别去调对比度。
 *
 * ## 怎么拿到安装包
 *
 *   https://capsule.page/  → 下载 Linux 版（.deb，约 13MB）
 *
 * 脚本不代你下载：那是别人的产品，从哪里获取应当由你确认。
 * 默认去 `~/Downloads/` 找，文件名匹配 `Capsule_*.deb`。
 *
 * ## 提取出来的对不对
 *
 * 提取的是可执行文件里 `/* --- DESIGN TOKENS` 到 `/*! tailwindcss` 之间的
 * 那一段。这个边界由源文件的结构决定，不是猜的 —— 落在这两个标记之外的是
 * 打进同一个二进制的其它资源。
 *
 * 已知基准（本机 2026-10-07 实测）：
 *   21795 字节 / 621 行 / 90 个变量定义
 * 对不上不一定是坏事（上游可能更新了），但**要看一眼再决定**，
 * 因为改了它，所有应用的渲染都会跟着变。
 */
import { readFileSync, writeFileSync, existsSync, mkdirSync, readdirSync } from 'node:fs';
import { execFileSync } from 'node:child_process';
import { dirname, resolve, join } from 'node:path';
import { homedir, tmpdir } from 'node:os';
import { fileURLToPath } from 'node:url';
import { createHash } from 'node:crypto';

const ROOT = resolve(dirname(fileURLToPath(import.meta.url)), '..');
const TARGET = join(ROOT, 'apps/lian/entry/src/main/resources/rawfile/v1/design-system.css');

const CHECK = process.argv.includes('--check');
const debIdx = process.argv.indexOf('--deb');

// 已知基准，用来判断"是不是同一个版本"
const EXPECT_BYTES = 21795;
const EXPECT_VARS = 90;

function findDeb() {
  if (debIdx >= 0 && process.argv[debIdx + 1]) {
    const p = process.argv[debIdx + 1];
    if (!existsSync(p)) throw new Error(`指定的安装包不存在：${p}`);
    return p;
  }
  const dir = join(homedir(), 'Downloads');
  if (!existsSync(dir)) throw new Error(`找不到 ~/Downloads`);
  // 有多个版本时取最新的那个（按文件名排序，版本号在名字里）
  const hits = readdirSync(dir).filter((f) => /^capsule.*\.deb$/i.test(f)).sort();
  if (hits.length === 0) {
    throw new Error(
      `~/Downloads 里没有 Capsule 的 .deb。\n` +
      `  从 https://capsule.page/ 下载 Linux 版，或加 --deb <路径> 指定。`);
  }
  return join(dir, hits[hits.length - 1]);
}

function extract(debPath) {
  const work = join(tmpdir(), `lian-ds-${Date.now()}`);
  mkdirSync(work, { recursive: true });

  // .deb = ar 归档，里面是 control.tar.* + data.tar.*
  execFileSync('ar', ['x', debPath], { cwd: work, stdio: ['ignore', 'ignore', 'pipe'] });
  const dataTar = readdirSync(work).find((f) => f.startsWith('data.tar'));
  if (!dataTar) throw new Error(`解开 ${debPath} 后没找到 data.tar.*`);

  execFileSync('tar', ['xf', dataTar, 'usr/bin/capsule-app'],
    { cwd: work, stdio: ['ignore', 'ignore', 'pipe'] });

  const bin = join(work, 'usr/bin/capsule-app');
  if (!existsSync(bin)) throw new Error(`安装包里没有 usr/bin/capsule-app`);

  const data = readFileSync(bin);
  const startMark = Buffer.from('/* --- DESIGN TOKENS');
  const endMark = Buffer.from('/*! tailwindcss');
  const start = data.indexOf(startMark);
  if (start < 0) throw new Error('可执行文件里找不到 DESIGN TOKENS 标记 —— 上游结构变了');
  const end = data.indexOf(endMark, start);
  if (end < 0) throw new Error('找不到 tailwindcss 结束标记 —— 上游结构变了');

  return { css: data.subarray(start, end), binBytes: data.length, start, end };
}

const debPath = findDeb();
console.log(`安装包：${debPath}`);
const { css, binBytes, start, end } = extract(debPath);

const text = css.toString('utf8');
// 数**唯一变量名**。两个坑：
//   1. 深色模式块会把同一批变量再定义一遍，按定义行数会数出 130，而不同
//      的 token 只有 90 个 —— 后者才说明设计系统完不完整。
//   2. 缩进要用 `[ \t]*` 而不是 `\s*`：`\s` 连换行一起吃，匹配串会跨行，
//      去重就永远去不掉（曾经数出 131 = 总数，正是这个原因）。
const varCount = new Set(
  (text.match(/^[ \t]*--([a-z0-9-]+)/gim) || []).map((s) => s.trim())).size;
const lines = text.split('\n').length;
const sha = createHash('sha256').update(css).digest('hex');

console.log(`二进制 ${binBytes} 字节；提取区间 ${start}–${end}`);
console.log(`提取结果：${css.length} 字节 / ${lines} 行 / ${varCount} 个变量定义`);
console.log(`sha256：${sha}`);

const sameVersion = css.length === EXPECT_BYTES && varCount === EXPECT_VARS;
if (!sameVersion) {
  console.log();
  console.log(`！ 和基准对不上（预期 ${EXPECT_BYTES} 字节 / ${EXPECT_VARS} 个变量）`);
  console.log('  上游可能更新了。改了它**所有应用的渲染都会跟着变**，');
  console.log('  先 diff 看一眼再决定要不要用。');
}

if (CHECK) {
  if (!existsSync(TARGET)) {
    console.log(`\n工程里还没有这份文件：${TARGET.replace(ROOT + '/', '')}`);
    process.exit(1);
  }
  const cur = readFileSync(TARGET);
  if (cur.equals(css)) {
    console.log('\n工程里那份和安装包里的一致 ✓');
  } else {
    console.log(`\n不一致：工程 ${cur.length} 字节，安装包 ${css.length} 字节`);
    const tmp = join(tmpdir(), 'lian-ds-current.css');
    writeFileSync(tmp, cur);
    console.log(`  工程里那份已存到 ${tmp}，可以 diff 对比`);
  }
  process.exit(0);
}

mkdirSync(dirname(TARGET), { recursive: true });
writeFileSync(TARGET, css);
console.log(`\n已写入 ${TARGET.replace(ROOT + '/', '')}`);
console.log('它不在版本库里（见 .gitignore）—— 别人克隆后要跑一次本脚本才能完整构建。');
