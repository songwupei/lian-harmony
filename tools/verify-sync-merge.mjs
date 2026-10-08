#!/usr/bin/env node
/*
 * 同步合并逻辑的离线对拍。
 *
 * ## 为什么这个测试比别的测试重要
 *
 * 合并出错**不会崩溃**。它的表现是：删掉的记录自己回来、刚写的编辑弹回旧值、
 * 两台设备每次同步都白写一次网盘。这些症状都出现在**别的地方**——用户看到的是
 * "我的数据不对了"，而原因在几百行之外的比较函数里。等你去查的时候，现场早没了。
 *
 * 而且真机上验这个极慢：编译 30 秒、装机、解锁、点屏幕、看两台设备……一轮
 * 十几分钟，还很难构造"同一毫秒两台设备各写一次"这种局面。
 *
 * ## 和实现是同一个文件，不是复刻
 *
 * 直接 `import` 真机上跑的那份 `SyncMerge.ts`（Node 26 原生支持跑 TS）。
 * `tools/verify-sql-design.mjs` 那种"在 Node 里复刻一遍规则"的做法对一次性
 * 翻译可以接受，对**合并**不行——平局打破规则要是两边抄岔了，测试会给出一致的
 * 假象，而真机上两台设备会永久互相覆盖。这里没有第二份实现可以抄岔。
 */
import {
  cmpRow, mergeRows, mergeMeta, mergeSnapshot, canonical, parseSnapshot,
  maxRowTime, countTombstones, SNAPSHOT_VERSION
} from '../apps/lian/entry/src/main/ets/services/sync/SyncMerge.ts';
import {
  contentHash, hashOf, sameCode
} from '../apps/lian/entry/src/main/ets/services/CodeIdentity.ts';

let passed = 0;
let failed = 0;

function check(name, actual, expected) {
  const a = JSON.stringify(actual);
  const e = JSON.stringify(expected);
  if (a === e) {
    passed++;
    console.log(`  \x1b[32m✓\x1b[0m ${name}`);
  } else {
    failed++;
    console.log(`  \x1b[31m✗\x1b[0m ${name}\n      期望 ${e}\n      实际 ${a}`);
  }
}

function section(title) {
  console.log(`\n\x1b[1m${title}\x1b[0m`);
}

// ─────────────────────────────────────────────────────────────────────────
// 造数据
// ─────────────────────────────────────────────────────────────────────────

const T = (n) => `2026-10-0${n}T00:00:00.000Z`;

function row(id, updatedAt, doc, opts = {}) {
  return {
    collection: opts.collection ?? 'cards',
    id,
    createdAt: opts.createdAt ?? T(1),
    updatedAt,
    deleted: opts.deleted ?? 0,
    doc: doc
  };
}

function snap(rows, opts = {}) {
  return {
    v: SNAPSHOT_VERSION,
    appId: opts.appId ?? 'html.app-test',
    name: opts.name ?? '看板',
    format: opts.format ?? 'html',
    codeVersion: opts.codeVersion ?? '1.0.0',
    codeUpdatedAt: opts.codeUpdatedAt ?? T(1),
    rows,
    meta: opts.meta ?? [],
    assets: opts.assets ?? []
  };
}

const meta = (key, value, ts) => ({ key, value, ts });

// ─────────────────────────────────────────────────────────────────────────
section('一、比较 —— 平局必须两端同解');
// ─────────────────────────────────────────────────────────────────────────

// 这一组是全套里最要紧的。不对称的平局规则会让两台设备永久互相覆盖
const tieA = row('x', T(3), '{"v":"AAA"}');
const tieB = row('x', T(3), '{"v":"BBB"}');
check('时间戳不同 → 晚的赢', cmpRow(row('x', T(5), '{}'), row('x', T(3), '{}')) > 0, true);
check('时间戳相同、doc 不同 → 有确定的胜负（不等于 0）', cmpRow(tieA, tieB) !== 0, true);
check('平局判定是对称的（a>b 则 b<a）', cmpRow(tieA, tieB) === -cmpRow(tieB, tieA), true);
check('平局判定可交换顺序仍然稳定', cmpRow(tieA, tieB) > 0, tieA.doc > tieB.doc);
check('完全相同 → 0', cmpRow(tieA, row('x', T(3), '{"v":"AAA"}')), 0);

// ─────────────────────────────────────────────────────────────────────────
section('二、合并 —— 逐类');
// ─────────────────────────────────────────────────────────────────────────

// 本机没有 → 取远端（新设备恢复）
{
  const r = mergeRows([], [row('a', T(2), '{"n":1}')]);
  check('本机空 → 全取远端', r.rows.length, 1);
  check('  ↑ 内容对', r.rows[0].doc, '{"n":1}');
}

// 远端没有 → 保留本机（推上去）
{
  const r = mergeRows([row('a', T(2), '{"n":1}')], []);
  check('远端空 → 全留本机', r.rows.length, 1);
}

// 两边都有、远端更新
{
  const l = row('a', T(2), '{"n":"旧"}');
  const rr = row('a', T(4), '{"n":"新"}');
  const r = mergeRows([l], [rr]);
  check('远端更新 → 远端赢', r.rows[0].doc, '{"n":"新"}');
  check('  ↑ 计入一次冲突', r.conflicts, 1);
}

// 两边都有、本机更新
{
  const l = row('a', T(6), '{"n":"本机新"}');
  const rr = row('a', T(4), '{"n":"远端旧"}');
  const r = mergeRows([l], [rr]);
  check('本机更新 → 本机赢', r.rows[0].doc, '{"n":"本机新"}');
  check('  ↑ 计入一次冲突', r.conflicts, 1);
}

// 时间戳不同但内容相同 → 不算冲突（否则冲突数天天涨，用户就不看了）
{
  const l = row('a', T(2), '{"n":1}');
  const rr = row('a', T(5), '{"n":1}');
  const r = mergeRows([l], [rr]);
  check('时间戳不同但内容相同 → 不算冲突', r.conflicts, 0);
  check('  ↑ 行数不翻倍', r.rows.length, 1);
}

// 墓碑传播：远端删了，本机跟着删
{
  const l = row('a', T(2), '{"n":1}');
  const rr = row('a', T(4), '{"n":1}', { deleted: 1 });
  const r = mergeRows([l], [rr]);
  check('远端墓碑更新 → 本机跟着删', r.rows[0].deleted, 1);
}

// 反向：本机删了，远端不该把它拉回来
{
  const l = row('a', T(6), '{"n":1}', { deleted: 1 });
  const rr = row('a', T(4), '{"n":1}');
  const r = mergeRows([l], [rr]);
  check('本机墓碑更新 → 不会复活', r.rows[0].deleted, 1);
}

// 墓碑不能被过滤掉 —— 滤掉的话另一端下次会把它带回来
{
  const r = mergeRows([], [row('a', T(4), '{}', { deleted: 1 })]);
  check('墓碑原样留在结果里（不滤）', r.rows.length, 1);
  check('  ↑ 且标记还在', r.rows[0].deleted, 1);
}

// 不同集合里的同名 id 是两条记录
{
  const r = mergeRows(
    [row('a', T(2), '{"c":1}', { collection: 'cards' })],
    [row('a', T(2), '{"n":1}', { collection: 'notes' })]
  );
  check('(collection, _id) 才是主键', r.rows.length, 2);
}

// 永远不做减法
{
  const r = mergeRows([row('keep', T(2), '{}')], [row('other', T(2), '{}')]);
  check('并集不做减法（两边独有的都留下）', r.rows.map((x) => x.id).sort(), ['keep', 'other']);
}

// _created_at 跟胜方走
{
  const l = row('a', T(2), '{"n":"旧"}', { createdAt: T(1) });
  const rr = row('a', T(4), '{"n":"新"}', { createdAt: T(3) });
  const r = mergeRows([l], [rr]);
  check('_created_at 取自胜方', r.rows[0].createdAt, T(3));
}

// meta
{
  const r = mergeMeta([meta('theme', 'dark', T(2))], [meta('theme', 'light', T(4))]);
  check('meta 按时间戳 LWW', r.meta[0].value, 'light');
  check('  ↑ 计入冲突', r.conflicts, 1);
}
{
  const r = mergeMeta([meta('a', '1', T(2))], [meta('b', '2', T(2))]);
  check('meta 求并集（不同键都留下）', r.meta.map((m) => m.key).sort(), ['a', 'b']);
}

// ─────────────────────────────────────────────────────────────────────────
section('三、收敛性 —— 两台设备各算一遍必须得到同一份');
// ─────────────────────────────────────────────────────────────────────────

/*
 * 这是本文件最重要的一组。两台设备各自跑 merge，参数顺序是相反的
 * （A 的本机是 B 的远端）。如果结果不一致，就会出现：
 *   同步 → A 写一版 → B 读到后算出不同的结果 → B 写一版 → A 又算出不同……
 * 每次同步都白写一次网盘，永远停不下来。
 */
const scenarioLocal = [
  row('a', T(2), '{"n":"只在本机"}'),
  row('b', T(5), '{"n":"本机新"}'),
  row('c', T(3), '{"n":"本机旧"}'),
  row('d', T(4), '{"n":1}', { deleted: 1 }),
  row('tie', T(9), '{"n":"AAA"}')
];
const scenarioRemote = [
  row('c', T(7), '{"n":"远端新"}'),
  row('e', T(3), '{"n":"只在远端"}'),
  row('d', T(2), '{"n":1}'),
  row('tie', T(9), '{"n":"BBB"}')
];

{
  const fromA = mergeRows(scenarioLocal, scenarioRemote);
  const fromB = mergeRows(scenarioRemote, scenarioLocal);

  const keyOf = (r) => `${r.collection}/${r.id}`;
  const norm = (rows) =>
    rows.slice().sort((x, y) => (keyOf(x) < keyOf(y) ? -1 : 1))
      .map((r) => `${keyOf(r)}=${r.doc}@${r.updatedAt}/${r.deleted}`);

  check('两设备各算一遍结果一致', norm(fromA.rows), norm(fromB.rows));
  check('  ↑ 冲突计数也一致', fromA.conflicts, fromB.conflicts);

  // 幂等：拿合并结果再和同一份远端合一次，不该再变
  const again = mergeRows(fromA.rows, scenarioRemote);
  check('再合一次是幂等的', norm(again.rows), norm(fromA.rows));

  // 三方都合过之后，任何顺序再来一遍都不再产生变化
  const roundTrip = mergeRows(fromB.rows, fromA.rows);
  check('两端结果互相合 → 不变', norm(roundTrip.rows), norm(fromA.rows));
}

// ─────────────────────────────────────────────────────────────────────────
section('四、序列化 —— 逐字节确定');
// ─────────────────────────────────────────────────────────────────────────

{
  const a = snap([
    row('a', T(2), '{"n":1}'),
    row('b', T(2), '{"n":2}')
  ]);
  // 同样的内容，行序和集合序都反过来
  const b = snap([
    row('b', T(2), '{"n":2}'),
    row('a', T(2), '{"n":1}')
  ]);
  check('输入顺序不同 → 输出逐字节相同', canonical(a) === canonical(b), true);
}

{
  const s = snap(
    [row('a', T(2), '{"n":1}', { collection: 'zzz' }), row('b', T(2), '{}', { collection: 'aaa' })],
    { meta: [meta('z', '1', T(2)), meta('a', '2', T(2))] }
  );
  const text = canonical(s);
  check('集合名排序', text.indexOf('"aaa"') < text.indexOf('"zzz"'), true);
  check('meta 键排序', text.indexOf('"a":') < text.indexOf('"z":'), true);
}

// 最要紧的一条：解析回来再序列化必须逐字节一致。
// 不一致的话"没变化就不写"永远判不出"没变化"——每次同步都白传一遍
{
  const s = snap([
    row('a', T(2), '{"n":1,"嵌套":{"x":[1,2,3]}}'),
    row('b', T(3), '{"中文":"值","q":"引号\\"和反斜杠\\\\"}')
  ], { meta: [meta('theme', 'dark', T(2))] });
  const text = canonical(s);
  const back = parseSnapshot(text);
  check('解析不报错', back.error, '');
  check('往返逐字节一致', canonical(back.snapshot), text);
}

// 转义要正确 —— doc 是原文，作为字符串值嵌进去
{
  const tricky = '{"s":"a\\"b\\\\c\\nd\\te","u":"中文🎉","c":"\\u0001"}';
  const s = snap([row('a', T(2), tricky)]);
  const back = parseSnapshot(canonical(s));
  check('转义往返无损', back.snapshot.rows[0].doc, tricky);
}

// ─────────────────────────────────────────────────────────────────────────
section('五、解析 —— 坏数据必须被挡住，不能当空快照');
// ─────────────────────────────────────────────────────────────────────────

/*
 * 这一组挡的是最坏的一种白做：远端文件被用户手改坏了，如果我们把它当成
 * 一个空快照，合并结果就是"本机全赢"，然后**立刻把健康的本机数据盖到
 * 损坏的远端上** —— 用户手改的那份永久消失，而且他永远不会知道是哪一步丢的。
 */
{
  const bad = parseSnapshot('{ 这不是 json');
  check('非法 JSON → 报错且不给快照', [bad.snapshot === null, bad.error.length > 0], [true, true]);
}
{
  const bad = parseSnapshot('null');
  check('顶层是 null → 报错', bad.snapshot === null, true);
}
{
  const bad = parseSnapshot(JSON.stringify({ v: 99, appId: 'x' }));
  check('来自更新版本 → 报错', bad.snapshot === null, true);
  check('  ↑ 错误里说明原因', bad.error.includes('更新版本'), true);
}
{
  const bad = parseSnapshot(JSON.stringify({ appId: 'x' }));
  check('缺版本号 → 报错', bad.snapshot === null, true);
}
{
  const ok = parseSnapshot(JSON.stringify({ v: 1, appId: 'x' }));
  check('最小合法文件 → 解析成功且为空', [ok.error, ok.snapshot.rows.length], ['', 0]);
}

// 被删掉的 meta 键：值没了但影子时间戳还在，不还原的话另一端会把它覆盖回来
{
  const text = JSON.stringify({
    v: 1, appId: 'x',
    collections: {}, assets: [],
    meta: { alive: 'yes' },
    metaTs: { alive: T(2), removed: T(5) }
  });
  const back = parseSnapshot(text);
  check('删除过的 meta 键被还原成墓碑', back.snapshot.meta.map((m) => m.key).sort(), ['alive', 'removed']);
  const removed = back.snapshot.meta.find((m) => m.key === 'removed');
  check('  ↑ 它的值是空的', removed.value, '');
  check('  ↑ 但时间戳留着', removed.ts, T(5));
}

// ─────────────────────────────────────────────────────────────────────────
section('六、辅助');
// ─────────────────────────────────────────────────────────────────────────

{
  const s = snap([row('a', T(2), '{}'), row('b', T(9), '{}'), row('c', T(9), '{}', { deleted: 1 })]);
  check('maxRowTime 取最大', maxRowTime(s), T(9));
  check('countTombstones 数墓碑', countTombstones(s), 1);
}

{
  const local = snap([row('a', T(2), '{}')]);
  const r = mergeSnapshot(local, null);
  check('远端没有 → 本机原样（新应用首次上传）', r.merged.rows.length, 1);
  check('  ↑ 零冲突', r.conflicts, 0);
}

// ─────────────────────────────────────────────────────────────────────────
section('七、应用本体的身份');
// ─────────────────────────────────────────────────────────────────────────
//
// 这一节是**回归测试**。它盯着的是一个已经发生过的 bug：
//
//   同步判断"两边这份代码是不是同一份"时只看 `version`，而三个导入器都写死
//   `1.0.0`。于是那条规则对每个应用永远成立，**应用第一次上传之后代码再也
//   不会更新** —— 用户改了 .html 重新导入，本机是新版、云端永远是旧版，
//   而两台设备各自以为自己是对的。
//
// 修法是换一个真正会变的凭据（内容指纹），但换的时候有个陷阱：**一侧有指纹
// 一侧没有的时候怎么判**。退回比版本号是死锁（见 sameCode 的注释），必须判 false。
// 下面 who='not-a-hash' 那几条就是专门钉这个的。

{
  // 指纹本身的性质
  const a = contentHash('<!doctype html><p>hi</p>');
  check('同样输入 → 同样的指纹', contentHash('<!doctype html><p>hi</p>'), a);
  check('  ↑ 指纹非空', a.length > 0, true);
  check('空串也有指纹', contentHash('').length > 0, true);

  check('差一个字符 → 指纹不同',
    contentHash('abcdefghij') === contentHash('abcdefghiJ'), false);
  check('前缀相同、只差结尾 → 指纹不同',
    contentHash('x'.repeat(5000)) === contentHash('x'.repeat(5000) + 'y'), false);
  // 上面那条同时钉住"长度也算进去"：只差长度也必须分开

  // 拿一份接近真实大小的输入，逐位改一遍，全部都要变 ——
  // 这一条是冲着"乘法越过 2^53 把低位舍掉"去的：真出现那种精度丢失，
  // 长输入靠后的字节就再也影响不到结果了。
  const big = 'A'.repeat(200000) + 'TAIL';
  const base = contentHash(big);
  let allDiffer = true;
  for (const at of [0, 1, 99999, 199999, 200000, 200003]) {
    const mutated = big.slice(0, at) + (big[at] === 'Z' ? 'Y' : 'Z') + big.slice(at + 1);
    if (contentHash(mutated) === base) { allDiffer = false; }
  }
  check('20 万字节的输入里，改任意一位（含最后一位）指纹都变', allDiffer, true);
}

{
  // 从 manifest 原文里读指纹
  const withHash = '{ "version": "1.0.0", "contentHash": "deadbeef00000001" }';
  check('能从 manifest 里读出指纹', hashOf(withHash), 'deadbeef00000001');
  check('没有这个字段 → 空串', hashOf('{ "version": "1.0.0" }'), '');
  check('被手改坏的 manifest 不抛异常', hashOf('这不是 JSON'), '');
}

{
  const H1 = 'aaaaaaaa00000001';
  const H2 = 'bbbbbbbb00000002';

  // 常规路径：两边都有指纹
  check('两侧指纹相同 → 同一份', sameCode(H1, H1, '1.0.0', '1.0.0'), true);
  check('两侧指纹不同 → 不是同一份', sameCode(H1, H2, '1.0.0', '1.0.0'), false);
  check('  ↑ 版本号相同也推翻不了指纹', sameCode(H1, H2, '1.0.0', '1.0.0'), false);

  // 老数据：两边都没有指纹，只能比版本号
  check('两侧都没指纹、版本相同 → 同一份',
    sameCode('', '', '1.0.0', '1.0.0'), true);
  check('两侧都没指纹、版本不同 → 不是同一份',
    sameCode('', '', '1.0.0', '1.0.1'), false);
  check('两侧都没指纹、版本都没有 → 不是同一份',
    sameCode('', '', '', ''), false);

  // 过渡态：一侧有一侧没有。**这几条是死锁的钉子。**
  // 判成 true 的话：远端拿不到指纹 → 永远走老判断 → 老判断让它不用更新
  // → 它永远拿不到指纹。云端那份代码会被永久冻结。
  check('只有本机有指纹 → 不是同一份（判 true 会死锁）',
    sameCode(H1, '', '1.0.0', '1.0.0'), false);
  check('只有本机有指纹、版本还相同 → 仍不是同一份',
    sameCode(H1, '', '1.0.0', '1.0.0'), false);
  check('只有远端有指纹 → 不是同一份',
    sameCode('', H1, '1.0.0', '1.0.0'), false);
}

// ─────────────────────────────────────────────────────────────────────────
// 汇总
// ─────────────────────────────────────────────────────────────────────────
console.log(`\n${failed === 0 ? '\x1b[32m' : '\x1b[31m'}${passed} 通过 / ${failed} 失败\x1b[0m`);
process.exit(failed === 0 ? 0 : 1);
