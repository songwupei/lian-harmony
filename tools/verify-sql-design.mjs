#!/usr/bin/env node
/*
 * 用 Node 内置的 SQLite 验证 lian.db 的 SQL 设计。
 *
 * 为什么值得写：真机上没法快速迭代 —— 编译 35 秒、装机、点屏幕、看日志。
 * 而存储方案里最容易出错的地方恰恰是**纯 SQL 语义**，跟 HarmonyOS 无关：
 *   · json_extract 在混合类型字段上的比较顺序
 *   · json_patch 到底是合并还是替换、null 什么语义
 *   · changes() 在事务里读到的是不是"最近一条"
 *   · 复合主键 + 软删除过滤的查询计划
 *
 * 这些在桌面的 SQLite 上跑一遍就能定下来，剩下的只有"鸿蒙的 SQLite 版本
 * 是否一致"这一个变量需要真机确认（见 CapsuleBridge.diagnostics）。
 *
 * 它复刻了 ets/bridge/QueryTranslator.ets 的翻译规则。两边必须保持同步 ——
 * 改了翻译器就要改这里，否则这个测试就成了摆设。这也是它只能算"设计验证"
 * 而不是"单元测试"的原因：真正的 ArkTS 代码要在真机上验。
 */
import { DatabaseSync } from 'node:sqlite';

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

// ─────────────────────────────────────────────────────────────
// 建表：与 RdbManager.SCHEMA_SQL 一致
// ─────────────────────────────────────────────────────────────
const db = new DatabaseSync(':memory:');

db.exec(`
  CREATE TABLE IF NOT EXISTS doc_records (
    app_id      TEXT NOT NULL,
    collection  TEXT NOT NULL,
    _id         TEXT NOT NULL,
    _created_at TEXT NOT NULL,
    _updated_at TEXT NOT NULL,
    _deleted    INTEGER NOT NULL DEFAULT 0,
    data_json   TEXT NOT NULL,
    PRIMARY KEY (app_id, collection, _id)
  ) STRICT;
  CREATE INDEX IF NOT EXISTS idx_doc_scope
    ON doc_records (app_id, collection);
  CREATE INDEX IF NOT EXISTS idx_doc_scope_live
    ON doc_records (app_id, collection, _deleted);
`);

// ─────────────────────────────────────────────────────────────
// QueryTranslator 的翻译规则（复刻 ArkTS 版）
// ─────────────────────────────────────────────────────────────
const RESERVED = new Set(['_id', '_created_at', '_updated_at', '_deleted']);
const FIELD_RE = /^[A-Za-z_][A-Za-z0-9_]{0,63}$/;

const col = (f) => (RESERVED.has(f) ? f : `json_extract(data_json,'$.${f}')`);

function normalize(v) {
  if (v === null || v === undefined) return null;
  if (typeof v === 'boolean') return v ? 1 : 0;
  if (typeof v === 'object') return JSON.stringify(v);
  return v;
}

function escapeLike(s) {
  return s.replace(/[\\%_]/g, (c) => '\\' + c);
}

function translateOperators(c, ops, args) {
  const parts = [];
  for (const [op, v] of Object.entries(ops)) {
    if (op === '$gt' || op === '$gte' || op === '$lt' || op === '$lte') {
      const mark = { $gt: '>', $gte: '>=', $lt: '<', $lte: '<=' }[op];
      args.push(normalize(v));
      parts.push(`${c} ${mark} ?`);
    } else if (op === '$ne') {
      if (v === null) parts.push(`${c} IS NOT NULL`);
      else { args.push(normalize(v)); parts.push(`(${c} IS NULL OR ${c} != ?)`); }
    } else if (op === '$in') {
      if (!Array.isArray(v)) throw new Error('$in 需要数组');
      if (v.length === 0) parts.push('0 = 1');
      else {
        parts.push(`${c} IN (${v.map(() => '?').join(',')})`);
        v.forEach((x) => args.push(normalize(x)));
      }
    } else if (op === '$contains') {
      args.push(`%${escapeLike(String(v))}%`);
      parts.push(`${c} LIKE ? ESCAPE '\\'`);
    } else throw new Error(`不支持的运算符: ${op}`);
  }
  return parts.length ? parts.join(' AND ') : '1 = 1';
}

function translateField(f, v, args) {
  if (!FIELD_RE.test(f)) throw new Error(`字段名非法: ${f}`);
  const c = col(f);
  if (v !== null && typeof v === 'object' && !Array.isArray(v)) {
    return translateOperators(c, v, args);
  }
  if (v === null || v === undefined) return `${c} IS NULL`;
  args.push(normalize(v));
  return `${c} = ?`;
}

function translateNode(node, args) {
  const parts = [];
  for (const [k, v] of Object.entries(node)) {
    if (k === '$and' || k === '$or') {
      if (!Array.isArray(v)) throw new Error(`${k} 需要数组`);
      if (!v.length) continue;
      const subs = v.map((x) => `(${translateNode(x, args)})`);
      parts.push(`(${subs.join(k === '$and' ? ' AND ' : ' OR ')})`);
    } else if (k.startsWith('$')) throw new Error(`不支持的顶层运算符: ${k}`);
    else parts.push(translateField(k, v, args));
  }
  return parts.length ? parts.join(' AND ') : '1 = 1';
}

function buildWhere(q) {
  const args = [];
  return { sql: q ? translateNode(q, args) : '1 = 1', args };
}

function scope(appId, collection, where) {
  return { sql: `app_id = ? AND collection = ? AND (${where.sql})`,
           args: [appId, collection, ...where.args] };
}

// ─────────────────────────────────────────────────────────────
// 写入测试数据
//
// 关键：priority 字段**故意混入字符串**，这正是动态建列方案会静默出错的地方
// ─────────────────────────────────────────────────────────────
const APP = 'com.example.demo';
const OTHER = 'com.other.app';

const rows = [
  ['a1', { title: '低',    priority: 1,   done: false }],
  ['a2', { title: '高',    priority: 9,   done: false }],
  ['a3', { title: '中',    priority: 5,   done: true  }],
  ['a4', { title: '文字值', priority: '高', done: false }],  // ← 字符串
  ['a5', { title: '无优先级', done: false }],                 // ← 字段缺失
  ['a6', { title: '百分号%测试', priority: 3, done: false }],
];

const ins = db.prepare(
  `INSERT INTO doc_records (app_id, collection, _id, _created_at, _updated_at, _deleted, data_json)
   VALUES (?, ?, ?, ?, ?, 0, ?)`);
const T = '2026-10-05T00:00:00.000Z';
for (const [id, doc] of rows) {
  ins.run(APP, 'items', id, T, T, JSON.stringify({ _id: id, ...doc }));
}
// 另一个应用的记录：验证隔离
ins.run(OTHER, 'items', 'x1', T, T, JSON.stringify({ _id: 'x1', title: '别人的' }));

function find(appId, collection, query, opts = {}) {
  const w = scope(appId, collection, buildWhere(query));
  const args = [...w.args];
  let sql = `SELECT data_json FROM doc_records WHERE ${w.sql}`;
  if (!opts.includeDeleted) sql += ' AND _deleted = 0';
  const docs = db.prepare(sql).all(...args).map((r) => JSON.parse(r.data_json));
  return docs.map((d) => d._id).sort();
}

// ─────────────────────────────────────────────────────────────
console.log('\n\x1b[1m1. json_extract 的类型保真（D2 的核心假设）\x1b[0m');
{
  // 这是整个存储方案成立的前提：JSON 数字取出来必须是 INTEGER 而不是 TEXT
  const t = db.prepare(
    `SELECT typeof(json_extract('{"n":3}','$.n')) AS num,
            typeof(json_extract('{"s":"高"}','$.s')) AS str`).get();
  check('JSON 数字 → INTEGER', t.num, 'integer');
  check('JSON 字符串 → text', t.str, 'text');

  // SQLite 的类型序：INTEGER < TEXT 恒成立
  const ord = db.prepare(
    `SELECT (json_extract('{"n":3}','$.n') < json_extract('{"s":"高"}','$.s')) AS r`).get();
  check('数字 < 字符串（SQLite 类型序）', ord.r, 1);
}

console.log('\n\x1b[1m2. $gte 在混合类型字段上：字符串会被数字比较命中（⚠️ 陷阱）\x1b[0m');
{
  // SQLite 的类型序是 NULL < 数字 < TEXT < BLOB，且 json_extract 的返回值
  // **没有列亲和性** —— 所以 '高' >= 4 判定为**真**。
  // 也就是说：给一个混了字符串的字段做数字比较，所有字符串值都会被捞进来。
  //
  // 这不是实现 bug，是 SQLite 的既定语义。但它非常反直觉，而且和文档
  // §3.5 的假设不符（文档那套动态列方案里列有固定亲和性，不存在这个情况）。
  // 应用要么保证字段类型单一，要么显式加类型守卫。见本文件第 9 节。
  check('priority >= 4 → 数字命中，字符串也命中',
    find(APP, 'items', { priority: { $gte: 4 } }), ['a2', 'a3', 'a4']);

  check('priority = 5（等值不受影响）', find(APP, 'items', { priority: 5 }), ['a3']);
  check('priority = "高"（字符串精确匹配）', find(APP, 'items', { priority: '高' }), ['a4']);
  // 字段缺失时 json_extract 返回 NULL；NULL 参与任何比较都是假
  check('缺失字段不参与 > 比较（a5 被正确排除）',
    find(APP, 'items', { priority: { $gt: 0 } }), ['a1', 'a2', 'a3', 'a4', 'a6']);
  check('缺失字段可以用 IS NULL 单独找出来',
    find(APP, 'items', { priority: null }), ['a5']);
}

console.log('\n\x1b[1m3. 保留字段走真实列而不是 json_extract\x1b[0m');
{
  // data_json 里的 _id 和列上的 _id 都在，这里验证查的是列（走主键索引）
  const plan = db.prepare(
    `EXPLAIN QUERY PLAN SELECT data_json FROM doc_records
     WHERE app_id = ? AND collection = ? AND (_id = ?)`).all(APP, 'items', 'a2');
  const usesPk = plan.some((p) => /PRIMARY KEY|COVERING INDEX|USING INDEX/.test(p.detail));
  check('_id 查询走索引', usesPk, true);
}

console.log('\n\x1b[1m4. 应用隔离（§6.4）\x1b[0m');
{
  check('只看到本应用的记录', find(APP, 'items', {}).length, 6);
  check('别的应用看到自己的', find(OTHER, 'items', {}), ['x1']);
  // 即使 H5 构造出别的 appId 的查询，绑定参数也把它挡在外面
  check('同集合名不同应用互不可见',
    find('com.evil.app', 'items', {}), []);
}

console.log('\n\x1b[1m5. 运算符\x1b[0m');
{
  check('$in', find(APP, 'items', { _id: { $in: ['a1', 'a3'] } }), ['a1', 'a3']);
  check('$in 空数组 → 恒假', find(APP, 'items', { _id: { $in: [] } }), []);
  check('$ne 匹配不到缺失字段（字段不存在算“不等于”）',
    find(APP, 'items', { priority: { $ne: 5 } }),
    ['a1', 'a2', 'a5', 'a6', 'a4'].sort());
  check('$contains', find(APP, 'items', { title: { $contains: '中' } }), ['a3']);
  // LIKE 的通配符必须转义，否则 % 会变成“匹配任意”
  check('$contains 转义 %', find(APP, 'items', { title: { $contains: '%' } }), ['a6']);
  check('$contains 没把 % 当通配符', find(APP, 'items', { title: { $contains: '%' } }).length, 1);
  // a4 是字符串 priority，同样被 $gte:3 命中（见第 2 节）
  check('$and', find(APP, 'items', { $and: [{ priority: { $gte: 3 } }, { done: false }] }),
    ['a2', 'a4', 'a6']);
  check('$or', find(APP, 'items', { $or: [{ priority: 1 }, { priority: 9 }] }), ['a1', 'a2']);
  check('$gt + $lt 组合', find(APP, 'items', { priority: { $gt: 1, $lt: 9 } }), ['a3', 'a6']);
  // null 匹配要用 IS NULL，不能用 = ?
  check('null → IS NULL', find(APP, 'items', { priority: null }), ['a5']);
}

console.log('\n\x1b[1m6. json_patch：合并语义与 null 的坑（NOTES.md 三.2）\x1b[0m');
{
  db.prepare(`UPDATE doc_records SET data_json = json_patch(data_json, ?)
              WHERE app_id = ? AND collection = ? AND _id = ?`)
    .run(JSON.stringify({ extra: '新字段' }), APP, 'items', 'a1');
  const merged = JSON.parse(db.prepare(
    `SELECT data_json FROM doc_records WHERE app_id=? AND collection=? AND _id=?`)
    .get(APP, 'items', 'a1').data_json);
  check('合并保留了原有字段', merged.title, '低');
  check('合并加上了新字段', merged.extra, '新字段');

  // RFC 7396：null 表示删除该字段，不能用来置空
  db.prepare(`UPDATE doc_records SET data_json = json_patch(data_json, ?)
              WHERE app_id = ? AND collection = ? AND _id = ?`)
    .run(JSON.stringify({ extra: null }), APP, 'items', 'a1');
  const after = JSON.parse(db.prepare(
    `SELECT data_json FROM doc_records WHERE app_id=? AND collection=? AND _id=?`)
    .get(APP, 'items', 'a1').data_json);
  check('patch 里的 null 删除了字段（RFC 7396）', 'extra' in after, false);
}

console.log('\n\x1b[1m7. changes() 的读取时机（WriteBatcher 的关键）\x1b[0m');
{
  db.exec('BEGIN');
  const n1 = db.prepare(
    `UPDATE doc_records SET _deleted = 1 WHERE app_id=? AND collection=? AND _id=?`)
    .run(APP, 'items', 'a2').changes;
  const c1 = db.prepare('SELECT changes() AS n').get().n;
  const n2 = db.prepare(
    `UPDATE doc_records SET _deleted = 1 WHERE app_id=? AND collection=? AND _id=?`)
    .run(APP, 'items', 'nope').changes;   // 不存在
  const c2 = db.prepare('SELECT changes() AS n').get().n;
  db.exec('COMMIT');

  check('第一条影响 1 行', c1, 1);
  check('第二条影响 0 行', c2, 0);
  // 这里证明的是：changes() 只反映"最近一条"，所以必须在每条 DML 后立刻读。
  // 若在事务末尾统一读，就只会拿到最后一条的 0，前一条的 1 就丢了
  check('changes() 是逐条的，不是累计的', c1 !== c2, true);
}

console.log('\n\x1b[1m8. 软删除的自动过滤（D4）\x1b[0m');
{
  check('默认看不到已删除的', find(APP, 'items', {}).includes('a2'), false);
  check('includeDeleted 能看到', find(APP, 'items', {}, { includeDeleted: true }).includes('a2'), true);
  const n = db.prepare(
    `SELECT COUNT(*) AS n FROM doc_records
     WHERE app_id=? AND collection=? AND (1 = 1) AND _deleted = 0`).get(APP, 'items').n;
  check('count 也过滤', n, 5);
}

console.log('\n\x1b[1m9. 类型守卫：怎么让数字比较只命中数字\x1b[0m');
{
  // 用自己的数据，不依赖前面章节留下的状态 —— 否则第 7 节的软删除会把
  // 预期打乱，测试就变成顺序耦合的了
  const TA = 'com.example.typesafe';
  for (const [id, p] of [['t1', 1], ['t2', 4], ['t3', 9], ['t4', '高']]) {
    ins.run(TA, 'items', id, T, T, JSON.stringify({ _id: id, priority: p }));
  }

  // 第 2 节的陷阱的解法：数值比较时显式限定 json_extract 的返回类型。
  // 这个写法可以直接抄进应用，也可以将来下沉成 $gte 的默认行为。
  const guarded = (min) => db.prepare(
    `SELECT data_json FROM doc_records
     WHERE app_id = ? AND collection = ? AND _deleted = 0
       AND typeof(json_extract(data_json,'$.priority')) IN ('integer','real')
       AND json_extract(data_json,'$.priority') >= ?`)
    .all(TA, 'items', min)
    .map((r) => JSON.parse(r.data_json)._id).sort();

  const naive = (min) => db.prepare(
    `SELECT data_json FROM doc_records
     WHERE app_id = ? AND collection = ? AND _deleted = 0
       AND json_extract(data_json,'$.priority') >= ?`)
    .all(TA, 'items', min)
    .map((r) => JSON.parse(r.data_json)._id).sort();

  check('不加守卫：字符串 t4 混进来了', naive(2), ['t2', 't3', 't4']);
  check('加守卫后只命中数字', guarded(2), ['t2', 't3']);
  check('加守卫后字符串被排除', guarded(2).includes('t4'), false);
  check('守卫不影响正常数字匹配', guarded(1), ['t1', 't2', 't3']);

  // 代价：typeof() 是逐行计算的函数调用，用不上普通索引。
  // 数据量大时的正确做法是建一条带同样限定的表达式索引：
  //   CREATE INDEX ... ON doc_records(json_extract(data_json,'$.priority'))
  //     WHERE typeof(json_extract(data_json,'$.priority')) IN ('integer','real');
}

// ─────────────────────────────────────────────────────────────
console.log(`\n${failed === 0 ? '\x1b[32m' : '\x1b[31m'}${passed} 通过, ${failed} 失败\x1b[0m\n`);
process.exit(failed === 0 ? 0 : 1);
