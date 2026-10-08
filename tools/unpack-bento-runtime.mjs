#!/usr/bin/env node
/*
 * 把 .bento.html 里压缩的运行时还原成能读的 JS / CSS。
 *
 *   node tools/unpack-bento-runtime.mjs <某个.bento.html> [-o 输出目录]
 *
 * ## 为什么要这个
 *
 * `.bento.html` 里三块东西，后两块是压过的：
 *
 *   <script id="bento-doc"    type="application/bento+json">  文档内容（明文，能直接读）
 *   <script id="bento-rt"     type="bento/deflate-b86">       运行时（压缩）
 *   <script id="bento-rt-css" type="bento/deflate-b86">       运行时的样式（压缩）
 *
 * 想知道能用哪些字段（比如元素支持哪些入场动效、`fx` 里都有什么）时，
 * 对着文档 JSON 猜是没用的 —— 得看运行时。这个脚本把它解出来。
 *
 * ## 格式是 `b86` + raw deflate
 *
 * 编码不是标准的 ascii85/z85，是 bento 自己的 base86，字母表是**可打印 ASCII
 * 去掉 8 个**（`"` `&` `'` `-` `<` `>` `\` `{`）—— 大概是那 8 个在 HTML/JS 里
 * 要转义。整张表按码位升序：
 *
 *   ! # $ % ( ) * + , . / 0-9 : ; = ? @ A-Z [ ] ^ _ ` a-z | } ~
 *
 * 分组是 **4 字节 → 5 字符**，大端。末组不足 5 个字符时**补 85**
 * （字母表最后一个下标，不是 0）—— 这条最坑：补 0 解出来的是垃圾，
 * inflate 会直接失败，但没有任何提示告诉你补错了。
 *
 * 这些是从文件末尾那段**没压缩**的引导脚本里读出来的（`B86` 常量和一对
 * 编解码函数就在那儿）。运行时换了编码的话，去那儿对着改。
 */
import { readFileSync, writeFileSync, mkdirSync } from 'node:fs';
import { resolve, dirname, join } from 'node:path';
import { inflateRawSync } from 'node:zlib';

const ALPHABET = "!#$%()*+,./0123456789:;=?@ABCDEFGHIJKLMNOPQRSTUVWXYZ[]^_`abcdefghijklmnopqrstuvwxyz|}~";

/** 字符码 → 字母表下标。128 够用（表里全是 ASCII）。 */
const INDEX_OF = new Int16Array(128).fill(-1);
for (let i = 0; i < ALPHABET.length; i++) {
  INDEX_OF[ALPHABET.charCodeAt(i)] = i;
}

/** b86 文本 → 字节。 */
function fromB86(text) {
  const out = Buffer.alloc(Math.ceil(text.length / 5) * 4);
  let o = 0;
  for (let i = 0; i < text.length; i += 5) {
    let v = 0;
    for (let k = 0; k < 5; k++) {
      // 末组不够 5 个字符 → 补 85，不是 0
      const at = i + k;
      v = v * 86 + (at < text.length ? INDEX_OF[text.charCodeAt(at)] : 85);
    }
    out[o++] = (v >>> 24) & 255;
    out[o++] = (v >>> 16) & 255;
    out[o++] = (v >>> 8) & 255;
    out[o++] = v & 255;
  }
  return out;
}

const srcPath = process.argv[2];
if (!srcPath) {
  console.error(`用法：node tools/unpack-bento-runtime.mjs <.bento.html> [-o 输出目录]

解出来的文件名是 bento-rt.js / bento-rt-css.css。`);
  process.exit(1);
}

const html = readFileSync(resolve(srcPath), 'utf8');
const outIdx = process.argv.indexOf('-o');
const outDir = outIdx >= 0 && process.argv[outIdx + 1]
  ? resolve(process.argv[outIdx + 1])
  : resolve(srcPath, '..');
mkdirSync(outDir, { recursive: true });

let found = 0;
for (const [id, ext] of [['bento-rt', 'js'], ['bento-rt-css', 'css']]) {
  // 属性顺序不固定（`id` 在前、`type` 在后），所以只认 id
  const m = html.match(new RegExp(`<script id="${id}"[^>]*>([\\s\\S]*?)</script>`));
  if (!m) {
    console.error(`✗ 没找到 #${id} —— 这不是一份 bento 文档？`);
    continue;
  }
  const body = m[1].trim();
  const out = resolve(outDir, `${id}.${ext}`);
  try {
    writeFileSync(out, inflateRawSync(fromB86(body)));
    found++;
    console.log(`✓ ${id}.${ext}  ${body.length} 字符 → ${readFileSync(out).length} 字节`);
  } catch (err) {
    console.error(`✗ ${id} 解压失败：${err.message}`);
    console.error('  大概率是字母表或补位值变了 —— 去文件末尾那段没压缩的引导脚本里看 B86。');
  }
}

if (found > 0) {
  console.log(`
现在可以直接搜了，比如：
  grep -oE 'We\\.fx,\\{[^;]{0,400}' ${join(outDir, 'bento-rt.js')}
  grep -n 'fade-up' ${join(outDir, 'bento-rt.js')} | head`);
}
