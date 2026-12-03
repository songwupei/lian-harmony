#!/usr/bin/env node
/**
 * 把「盒子里的应用」需要的运行时资源从鸿蒙工程同步过来。
 *
 *   node tools/sync-resources.mjs
 *
 * 同步的三样东西**只有一份来源**，都在鸿蒙工程的 rawfile 里：
 *
 *   v1/capsule-shim.js                 桥接垫片（三端共用同一份契约）
 *   v1/design-system.css               设计系统（应用样式的前提）
 *   bento/Bento_Slides.bento.html      Bento 运行时的随包快照
 *
 * 这和 android/build.sh 是同一个口径：改这些文件只改鸿蒙侧，别的地方不碰。
 *
 * ## design-system.css 缺席时
 *
 * 它被 .gitignore 排除（属于 Capsule，不是本项目的代码），克隆后需要先跑
 * 一次 `node ../../tools/fetch-design-system.mjs`。这里**不偷偷跳过** ——
 * 缺了它构建照样能过，但所有应用的间距/字号/圆角会整片失效，而症状看起来
 * 像"界面坏了"，很难联想到打包时少了一个 CSS。
 */
import { copyFileSync, existsSync, mkdirSync, statSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const DESKTOP = resolve(HERE, '..');
const HARMONY = resolve(DESKTOP, '..');
const RAWFILE = join(HARMONY, 'entry/src/main/resources/rawfile');

const FILES = [
  ['v1/capsule-shim.js', 'v1/capsule-shim.js'],
  ['v1/design-system.css', 'v1/design-system.css'],
  ['bento/Bento_Slides.bento.html', 'bento/Bento_Slides.bento.html']
];

let failed = false;

for (const [src, dest] of FILES) {
  const from = join(RAWFILE, src);
  const to = join(DESKTOP, 'resources', dest);
  if (!existsSync(from)) {
    console.error(`缺文件：${from}`);
    if (src === 'v1/design-system.css') {
      console.error('  先跑：node ../../tools/fetch-design-system.mjs');
    }
    failed = true;
    continue;
  }
  mkdirSync(dirname(to), { recursive: true });
  copyFileSync(from, to);
  console.log(`  ${dest}  ${statSync(to).size} 字节`);
}

if (failed) {
  process.exit(1);
}

console.log('运行时资源已同步到 resources/');
