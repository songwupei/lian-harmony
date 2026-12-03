#!/usr/bin/env node
/**
 * 版本号一致性检查：出包前跑一次，防止「改了五个地方里的三个」。
 *
 *   node tools/check-version.mjs
 *
 * 要检查的（改一处忘一处就是这几个）：
 *   package.json / package-lock.json（两处）/ Cargo.toml / Cargo.lock / tauri.conf.json
 */
import { readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const ROOT = resolve(HERE, '..');

function read(rel) {
  return readFileSync(join(ROOT, rel), 'utf8');
}

const found = [];
const pkg = JSON.parse(read('package.json'));
found.push(['package.json', pkg.version]);

const lock = JSON.parse(read('package-lock.json'));
found.push(['package-lock.json', lock.version]);
found.push(['package-lock.json packages[""]', lock.packages?.['']?.version]);

const cargoToml = read('src-tauri/Cargo.toml');
const cargoTomlVersion = cargoToml.match(/^version\s*=\s*"([^"]+)"/m)?.[1];
found.push(['src-tauri/Cargo.toml', cargoTomlVersion]);

const cargoLock = read('src-tauri/Cargo.lock');
const lockBlock = cargoLock.split('[[package]]').find((b) => /^name\s*=\s*"lian-desktop"/m.test(b));
found.push(['src-tauri/Cargo.lock', lockBlock?.match(/^version\s*=\s*"([^"]+)"/m)?.[1]]);

const conf = JSON.parse(read('src-tauri/tauri.conf.json'));
found.push(['src-tauri/tauri.conf.json', conf.version]);

let bad = false;
const versions = new Set(found.map(([, v]) => v));
for (const [where, v] of found) {
  if (!v) bad = true;
  console.log(`${v === [...versions][0] ? '  ' : '✗ '}${String(v ?? '<缺失>').padEnd(10)} ${where}`);
}
if (versions.size !== 1 || bad) {
  console.error(`\n版本号不一致（${[...versions].join(' / ')}）`);
  process.exit(1);
}
console.log(`\n一致：${pkg.version}`);
