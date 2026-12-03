#!/usr/bin/env node
/**
 * 用手机端的 `SyncMerge.ts` 生成 canonical 黄金样例，供桌面端 Rust 逐字节对拍。
 *
 *   node --experimental-strip-types tools/gen-canonical-fixtures.mjs
 *
 * 为什么要这么干：`canonical()` 的输出是**跨设备共识**，错一个字节的后果是
 * 两台设备每轮都判定内容不同、互相覆盖、永远收敛不了。契约文档里的样例只能
 * 证明「我们和文档一致」；拿真机上跑的那份实现生成样例，才能证明「我们和
 * 手机一致」。
 *
 * 输出写到 `tests/fixtures/canonical.json`，Rust 单测直接读它。
 */
import { writeFileSync, mkdirSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

import {
  canonical,
  mergeSnapshot
} from '../../entry/src/main/ets/services/sync/SyncMerge.ts';

const HERE = dirname(fileURLToPath(import.meta.url));
const OUT = resolve(HERE, '../tests/fixtures/canonical.json');

const row = (id, doc, extra = {}) => ({
  collection: 'items',
  id,
  createdAt: '2026-01-01T00:00:00.000Z',
  updatedAt: '2026-01-02T00:00:00.000Z',
  deleted: 0,
  doc,
  ...extra
});

const meta = (key, value, ts) => ({ key, value, ts });

const asset = (id, extra = {}) => ({
  id,
  belongsTo: 'items',
  mime: 'image/png',
  bytes: 2048,
  createdAt: '2026-01-01T00:00:00.000Z',
  updatedAt: '2026-01-02T00:00:00.000Z',
  deleted: 0,
  ...extra
});

const base = {
  appId: 'html.app-00000000',
  name: '空',
  format: 'html',
  codeVersion: '',
  codeUpdatedAt: '',
  rows: [],
  meta: [],
  assets: []
};

const fixtures = [
  { label: '空应用', snapshot: { ...base } },
  {
    label: '单行 + 中文名 + meta',
    snapshot: {
      ...base,
      appId: 'capsule.app-1a2b3c4d',
      name: '电梯小司机',
      format: 'capsule',
      codeVersion: '1.0.0',
      codeUpdatedAt: '2026-10-15T01:00:00.000Z',
      rows: [row('lx3k9a2_b2c1', '{"_id":"lx3k9a2_b2c1","title":"买牛奶","done":false}')],
      meta: [meta('schemaVersion', '2', '2026-10-15T01:01:00.000Z')],
      assets: [asset('asset_lx3k9a2_b2c1.png')]
    }
  },
  {
    label: '多集合多行 + 软删行',
    snapshot: {
      ...base,
      appId: 'bento.app-9f8e7d6c',
      name: 'Bento · 周报',
      format: 'bento',
      codeVersion: '1.0.0',
      rows: [
        row('b', '{"_id":"b"}', { collection: 'notes' }),
        row('a', '{"_id":"a"}', { collection: 'notes' }),
        row('z', '{"_id":"z"}', { collection: 'items', deleted: 1 }),
        row('y', '{"_id":"y"}', { collection: 'items', deleted: 0 })
      ],
      meta: [
        meta('b', '2', '2026-01-03T00:00:00.000Z'),
        meta('a', '1', '2026-01-03T00:00:00.000Z')
      ]
    }
  },
  {
    label: 'UTF-16 排序（emoji 与 U+FFFD）',
    snapshot: {
      ...base,
      appId: 'html.app-emoji01',
      name: '排序测试 😀',
      format: 'html',
      rows: [
        row('\uFFFD', '{"_id":"replacement"}', { collection: '\uFFFD' }),
        row('\u{1F600}', '{"_id":"grin"}', { collection: '\u{1F600}' })
      ]
    }
  },
  {
    label: '控制字符与转义',
    snapshot: {
      ...base,
      appId: 'html.app-ctrl001',
      name: '转义 " \\ / 测试',
      format: 'html',
      rows: [
        row(
          'esc',
          '{"back":"\\\\","quote":"\\"","nl":"\\n","tab":"\\t","ctrl":"\\u0008\\u000c","slash":"/","html":"</script>"}'
        )
      ],
      meta: [meta('k"\\', 'v\n\t\u0008', '2026-01-04T00:00:00.000Z')]
    }
  },
  {
    label: 'meta 墓碑（有 ts 没 value）',
    snapshot: {
      ...base,
      appId: 'html.app-tomb001',
      name: '墓碑',
      format: 'html',
      meta: [
        meta('alive', '1', '2026-01-05T00:00:00.000Z'),
        meta('gone', '', '2026-01-06T00:00:00.000Z')
      ]
    }
  }
];

const out = fixtures.map(({ label, snapshot }) => ({
  label,
  snapshot,
  canonical: canonical(snapshot)
}));

mkdirSync(dirname(OUT), { recursive: true });
writeFileSync(OUT, JSON.stringify(out, null, 2) + '\n');

for (const f of out) {
  console.log(
    `${String(f.canonical.length).padStart(4)} 码元  ${Buffer.byteLength(f.canonical, 'utf8')} 字节  ${f.label}`
  );
}
console.log(`\n写到 ${OUT}`);

/* ---------------- 合并规则的交叉样例 ---------------- */

const withV = (s) => ({ v: 1, ...s });

const pairs = [
  {
    label: '并集：两边都有对方没有的行',
    local: withV({ ...base, rows: [row('a', '{"_id":"a","t":"local"}')] }),
    remote: withV({ ...base, rows: [row('b', '{"_id":"b","t":"remote"}')] })
  },
  {
    label: '远端更新：远端赢',
    local: withV({ ...base, rows: [row('a', '{"_id":"a","t":"old"}')] }),
    remote: withV({
      ...base,
      rows: [row('a', '{"_id":"a","t":"new"}', { updatedAt: '2026-01-03T00:00:00.000Z' })]
    })
  },
  {
    label: '本机更新：本机赢',
    local: withV({
      ...base,
      rows: [row('a', '{"_id":"a","t":"new"}', { updatedAt: '2026-01-03T00:00:00.000Z' })]
    }),
    remote: withV({ ...base, rows: [row('a', '{"_id":"a","t":"old"}')] })
  },
  {
    label: '同一时间戳：用 doc 打破，规则对称',
    local: withV({ ...base, rows: [row('a', '{"_id":"a","t":"b"}')] }),
    remote: withV({ ...base, rows: [row('a', '{"_id":"a","t":"a"}')] })
  },
  {
    label: 'meta 墓碑：空值 + 新 ts 赢',
    local: withV({ ...base, meta: [meta('k', 'old', '2026-01-02T00:00:00.000Z')] }),
    remote: withV({ ...base, meta: [meta('k', '', '2026-01-03T00:00:00.000Z')] })
  },
  {
    label: '附件：远端墓碑更新',
    local: withV({ ...base, assets: [asset('a.png')] }),
    remote: withV({
      ...base,
      assets: [asset('a.png', { deleted: 1, updatedAt: '2026-01-03T00:00:00.000Z' })]
    })
  },
  {
    label: '本机名字为空：用远端的',
    local: withV({ ...base, name: '' }),
    remote: withV({ ...base, name: '远端名字' })
  }
];

const mergedOut = pairs.map(({ label, local, remote }) => {
  const r = mergeSnapshot(local, remote);
  return {
    label,
    local,
    remote,
    conflicts: r.conflicts,
    merged: canonical(r.merged)
  };
});

const OUT_MERGE = resolve(HERE, '../tests/fixtures/merge.json');
writeFileSync(OUT_MERGE, JSON.stringify(mergedOut, null, 2) + '\n');
for (const m of mergedOut) {
  console.log(`merge: conflicts=${m.conflicts}  ${m.label}`);
}
console.log(`合并样例写到 ${OUT_MERGE}`);
