// 用鸿蒙侧 SyncMerge.ts 的 canonical 逐字节对拍 Android 写出的快照。
// 用法：node --experimental-strip-types tools/verify-sync-format.mjs <快照目录>
import fs from 'node:fs';
import path from 'node:path';
import { parseSnapshot, canonical } from '../../../../apps/lian/entry/src/main/ets/services/sync/SyncMerge.ts';

const dir = process.argv[2];
if (!dir) {
  console.error('用法: node --experimental-strip-types tools/verify-sync-format.mjs <快照目录>');
  process.exit(2);
}
let ok = 0, bad = 0;
for (const name of fs.readdirSync(dir).filter(n => n.endsWith('.json'))) {
  const text = fs.readFileSync(path.join(dir, name), 'utf8');
  const p = parseSnapshot(text);
  if (!p.snapshot) {
    console.log(`FAIL ${name}: ${p.error}`);
    bad++;
    continue;
  }
  const out = canonical(p.snapshot);
  if (out === text) {
    console.log(`OK   ${name} (${text.length} bytes)`);
    ok++;
  } else {
    console.log(`DIFF ${name}: harmony=${out.length} android=${text.length}`);
    for (let i = 0; i < Math.min(out.length, text.length); i++) {
      if (out[i] !== text[i]) {
        console.log(`  first diff at ${i}: harmony=${JSON.stringify(out.slice(i, i + 40))} android=${JSON.stringify(text.slice(i, i + 40))}`);
        break;
      }
    }
    bad++;
  }
}
console.log(`\n${ok} identical, ${bad} different`);
process.exit(bad ? 1 : 0);
