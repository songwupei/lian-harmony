/*
 * ─────────────────────────────────────────────────────────────────────────
 *  远端快照的编解码与合并 —— **纯逻辑，不碰 IO、不碰 RDB、不碰任何鸿蒙 API**
 * ─────────────────────────────────────────────────────────────────────────
 *
 * ## 为什么是 `.ts` 而不是 `.ets`
 *
 * 这个文件被**两处同时引用**：
 *
 *   · `services/sync/SyncEngine.ets` —— 真机上跑的那份
 *   · `tools/verify-sync-merge.mjs`  —— 桌面上跑的离线对拍
 *
 * 所以它不能有任何鸿蒙依赖。写成 `.ts` 之后 Node 26 能直接跑（原生类型擦除），
 * 测试和实现是**同一个文件**，不存在"两边抄得不一致"这件事。
 *
 * 这一点对本文件尤其重要：别的脚本（`verify-sql-design.mjs`）是在 Node 里
 * 复刻一遍规则，那个做法对一次性翻译还行，对**合并**不行 —— 平局打破规则
 * 要是两边抄岔了，测试会给出一致的假象，而真机上两台设备会永久互相覆盖。
 *
 * ## 这里的东西一旦改错，症状出现在别处
 *
 * 合并出错的典型表现不是崩溃，是**静默的数据丢失或复活**：删掉的记录自己
 * 回来、刚写的编辑弹回旧值、两台设备每次同步都写一次网盘。所以下面每条
 * 规则旁边都写了它挡住的是哪个具体后果，改动前先读那句。
 */

// ─────────────────────────────────────────────────────────────────────────
// 类型
// ─────────────────────────────────────────────────────────────────────────

/** `doc_records` 里的一行。字段是那张表的列，不是列的子集 */
export interface Row {
  collection: string;
  id: string;
  createdAt: string;
  updatedAt: string;
  /** 0 / 1。墓碑标记，删除靠它传播 */
  deleted: number;
  /** `data_json` 的**原文**。全程不 parse —— 和 CollectionApi 一致 */
  doc: string;
}

/** 一条 meta。容器只认「键 + 值 + 这个值什么时候被写的」 */
export interface MetaEntry {
  key: string;
  value: string;
  /** 影子时间戳。见 SyncMerge 里的说明 —— 应用自己的 preferences 里没有时间 */
  ts: string;
}

/** `lian_assets` 里的一行（元数据；字节在文件系统） */
export interface AssetRow {
  id: string;
  belongsTo: string;
  mime: string;
  bytes: number;
  createdAt: string;
  updatedAt: string;
  deleted: number;
}

/** 一个应用在远端的样子 */
export interface AppSnapshot {
  v: number;
  appId: string;
  name: string;
  format: string;
  /** 应用本体（代码）的版本号，来自 manifest.json */
  codeVersion: string;
  /** 代码最后一次变化的时间 */
  codeUpdatedAt: string;
  rows: Row[];
  meta: MetaEntry[];
  assets: AssetRow[];
}

export interface MergeResult {
  merged: AppSnapshot;
  /** 两边内容不同、被时间戳裁决掉的数量。**上报给用户，不假装没发生** */
  conflicts: number;
}

/** 当前格式版本。读到更大的值说明云端数据来自更新版本的奁，要跳过 */
export const SNAPSHOT_VERSION = 1;

// ─────────────────────────────────────────────────────────────────────────
// 比较
// ─────────────────────────────────────────────────────────────────────────

/**
 * 一行的胜负。
 *
 * `_updated_at` 是 `toISOString()` 写出来的 —— 恒 UTC、定长 24 字符，
 * 所以**字典序就等于时间序**，直接比字符串是对的，不用 parse 成 Date。
 * （parse 反而会引入时区/精度问题，而且慢。）
 *
 * ## 平局必须打破，而且两端要算出同一个答案
 *
 * 时间戳相同、内容不同是有可能的：同一毫秒内两台设备各写了一次。
 *
 * 如果规则是「远端更新就用远端」这种**不对称**的写法，后果是：
 * A 保留自己的并上传 → B 读到后也保留自己的并上传 → A 再读到后再上传……
 * **两台设备永久互相覆盖，每次同步都白写一次网盘**，而且永远收敛不了。
 *
 * 所以平局时比 `doc` 的字节序取大的 —— 这个判定**只依赖两边的值本身**，
 * 两台设备各自算都会得到同一个赢家。
 */
export function cmpRow(l: Row, r: Row): number {
  if (l.updatedAt !== r.updatedAt) {
    return l.updatedAt > r.updatedAt ? 1 : -1;
  }
  if (l.doc === r.doc) {
    return 0;
  }
  return l.doc > r.doc ? 1 : -1;
}

/** 同上，meta 用值和键一起打破平局 */
export function cmpMeta(l: MetaEntry, r: MetaEntry): number {
  if (l.ts !== r.ts) {
    return l.ts > r.ts ? 1 : -1;
  }
  if (l.value === r.value) {
    return 0;
  }
  return l.value > r.value ? 1 : -1;
}

/** 同上，附件用 id 打破（附件本身不可变，只有删除标记会变） */
export function cmpAsset(l: AssetRow, r: AssetRow): number {
  if (l.updatedAt !== r.updatedAt) {
    return l.updatedAt > r.updatedAt ? 1 : -1;
  }
  return l.deleted === r.deleted ? 0 : (l.deleted > r.deleted ? 1 : -1);
}

/** 行的唯一键。`(collection, _id)` 就是 doc_records 的主键 */
export function rowKey(r: Row): string {
  return r.collection + '\u0000' + r.id;
}

// ─────────────────────────────────────────────────────────────────────────
// 合并 —— 逐类同构：求并集，每个键取赢的那一边
// ─────────────────────────────────────────────────────────────────────────

/**
 * 按 key 求并集，冲突时用 `pick` 裁决。
 *
 * **绝不做减法**：结果里不会出现"只有一边有的键被丢掉"。这是整套设计能从中断
 * 里恢复的全部依据 —— 合并是 `(本机, 远端)` 的纯函数，不依赖任何"上次同步到
 * 哪了"的游标，所以跑到一半断了再跑一次一定收敛。
 *
 * 反过来说：**永远不要给这里加 per-row 的 "synced" 标记或者同步游标**。
 * 那是唯一能把这个性质搞坏的东西，而坏了之后的症状是随机的数据丢失。
 */
function unionByKey<T>(
  local: T[],
  remote: T[],
  keyOf: (item: T) => string,
  cmp: (a: T, b: T) => number
): { out: T[]; conflicts: number } {
  const index = new Map<string, T>();
  for (const item of local) {
    index.set(keyOf(item), item);
  }
  let conflicts = 0;

  for (const r of remote) {
    const k = keyOf(r);
    const l = index.get(k);
    if (l === undefined) {
      // 本机没有 → 取远端。**新设备恢复走的就是这一条**
      index.set(k, r);
      continue;
    }
    const verdict = cmp(l, r);
    if (verdict < 0) {
      // 远端赢。但只有内容真的不同才算一次冲突 —— 时间戳不同而内容相同的
      // 情况是有的（比如两边各自重新保存了一次同样的数据），那不是冲突
      if (!sameContent(l, r)) {
        conflicts++;
      }
      index.set(k, r);
    } else if (verdict > 0 && !sameContent(l, r)) {
      conflicts++;
    }
  }
  return { out: Array.from(index.values()), conflicts };
}

/**
 * 两边内容是否等价（忽略时间戳）。
 *
 * 用来**区分"真的冲突"和"只是时间戳不同"** —— 冲突数是要报给用户的，
 * 把后者也算进去会让这个数字变得没有意义（每天都在涨，用户很快就不看了）。
 */
function sameContent(a: unknown, b: unknown): boolean {
  const x = a as Record<string, unknown>;
  const y = b as Record<string, unknown>;
  const keysX = Object.keys(x).filter((k) => k !== 'updatedAt' && k !== 'ts');
  const keysY = Object.keys(y).filter((k) => k !== 'updatedAt' && k !== 'ts');
  if (keysX.length !== keysY.length) {
    return false;
  }
  for (const k of keysX) {
    if (x[k] !== y[k]) {
      return false;
    }
  }
  return true;
}

export function mergeRows(local: Row[], remote: Row[]): { rows: Row[]; conflicts: number } {
  const r = unionByKey(local, remote, rowKey, cmpRow);
  return { rows: r.out, conflicts: r.conflicts };
}

export function mergeMeta(local: MetaEntry[], remote: MetaEntry[]): { meta: MetaEntry[]; conflicts: number } {
  const r = unionByKey(local, remote, (m) => m.key, cmpMeta);
  return { meta: r.out, conflicts: r.conflicts };
}

export function mergeAssets(local: AssetRow[], remote: AssetRow[]): { assets: AssetRow[]; conflicts: number } {
  const r = unionByKey(local, remote, (a) => a.id, cmpAsset);
  return { assets: r.out, conflicts: r.conflicts };
}

/**
 * 整个应用的合并。`remote === null` 表示远端还没有这个应用 —— 那就是本机全赢，
 * 走的是同一条路径（并集里只有本机的键）。
 *
 * ## 代码（应用本体）的胜负不在这个函数里
 *
 * 那是一个文件，不是一行数据，判定靠 `manifest.json` 的 version + 文件 mtime，
 * 由 `SyncEngine` 处理。这里只负责把两边的 `codeVersion` / `codeUpdatedAt`
 * 原样带过去。
 */
export function mergeSnapshot(local: AppSnapshot, remote: AppSnapshot | null): MergeResult {
  if (remote === null) {
    return { merged: local, conflicts: 0 };
  }
  const rows = mergeRows(local.rows, remote.rows);
  const meta = mergeMeta(local.meta, remote.meta);
  const assets = mergeAssets(local.assets, remote.assets);

  const merged: AppSnapshot = {
    v: SNAPSHOT_VERSION,
    appId: local.appId,
    name: local.name.length > 0 ? local.name : remote.name,
    format: local.format.length > 0 ? local.format : remote.format,
    codeVersion: local.codeVersion,
    codeUpdatedAt: local.codeUpdatedAt,
    rows: rows.rows,
    meta: meta.meta,
    assets: assets.assets
  };
  return {
    merged,
    conflicts: rows.conflicts + meta.conflicts + assets.conflicts
  };
}

// ─────────────────────────────────────────────────────────────────────────
// 序列化 —— 必须**逐字节确定**
// ─────────────────────────────────────────────────────────────────────────

/**
 * 把一个快照写成文本。
 *
 * ## 手写拼接，不用 JSON.stringify
 *
 * `JSON.stringify` 的键顺序**取决于对象是怎么构造出来的**，不是语言规定的。
 * 同一份数据，先写 `name` 再写 `format` 和反过来会得到不同的字符串 —— 而
 * 我们需要的是「同样的内容 → 逐字节同样的文本」。
 *
 * 有了这个性质，判断"要不要写远端"就是一次 `===` 字符串比较：内容没变就不发
 * PUT。**坚果云免费版每月只有 1GB 上传额度、30 分钟 600 次请求**，靠的就是
 * 这一条把稳态开销压到零。
 *
 * ## 排序也要写死
 *
 * Map / 对象的键顺序在跨设备时不可靠。所以集合按名字排、行按 id 排、
 * meta 按键排、附件按 id 排。输入顺序不同、内容相同 → 输出必须一致。
 *
 * ## 没有时间戳字段
 *
 * 这里**不写"本次同步的时刻"**。写了的话每次同步文本都不同 → 永远判定为
 * "要写" → 白白烧掉额度，而且每次都在 .history 里留一份没意义的快照。
 * "上次同步是什么时候"是本机状态，存在 SyncConfig 里，不属于远端内容。
 */
export function canonical(s: AppSnapshot): string {
  const parts: string[] = [];
  parts.push('{"v":' + String(SNAPSHOT_VERSION));
  parts.push(',"appId":' + jstr(s.appId));
  parts.push(',"name":' + jstr(s.name));
  parts.push(',"format":' + jstr(s.format));
  parts.push(',"code":{"version":' + jstr(s.codeVersion) +
    ',"updatedAt":' + jstr(s.codeUpdatedAt) + '}');

  // ── 集合：键排序，行按 id 排序 ──
  const byCollection = new Map<string, Row[]>();
  for (const r of s.rows) {
    const list = byCollection.get(r.collection);
    if (list === undefined) {
      byCollection.set(r.collection, [r]);
    } else {
      list.push(r);
    }
  }
  const names = Array.from(byCollection.keys()).sort();
  parts.push(',"collections":{');
  for (let i = 0; i < names.length; i++) {
    const name = names[i];
    const rows = byCollection.get(name) as Row[];
    rows.sort((a, b) => (a.id < b.id ? -1 : (a.id > b.id ? 1 : 0)));
    if (i > 0) {
      parts.push(',');
    }
    parts.push(jstr(name) + ':[');
    for (let j = 0; j < rows.length; j++) {
      const r = rows[j];
      if (j > 0) {
        parts.push(',');
      }
      // 字段顺序写死。`doc` 是原文，作为**字符串值**嵌进去，所以要转义
      parts.push('{"_id":' + jstr(r.id) +
        ',"_created_at":' + jstr(r.createdAt) +
        ',"_updated_at":' + jstr(r.updatedAt) +
        ',"_deleted":' + String(r.deleted) +
        ',"doc":' + jstr(r.doc) + '}');
    }
    parts.push(']');
  }
  parts.push('}');

  // ── meta：键排序 ──
  const meta = s.meta.slice().sort((a, b) => (a.key < b.key ? -1 : (a.key > b.key ? 1 : 0)));
  parts.push(',"meta":{');
  for (let i = 0; i < meta.length; i++) {
    if (i > 0) {
      parts.push(',');
    }
    parts.push(jstr(meta[i].key) + ':' + jstr(meta[i].value));
  }
  parts.push('}');
  parts.push(',"metaTs":{');
  for (let i = 0; i < meta.length; i++) {
    if (i > 0) {
      parts.push(',');
    }
    parts.push(jstr(meta[i].key) + ':' + jstr(meta[i].ts));
  }
  parts.push('}');

  // ── 附件：id 排序 ──
  const assets = s.assets.slice().sort((a, b) => (a.id < b.id ? -1 : (a.id > b.id ? 1 : 0)));
  parts.push(',"assets":[');
  for (let i = 0; i < assets.length; i++) {
    const a = assets[i];
    if (i > 0) {
      parts.push(',');
    }
    parts.push('{"_id":' + jstr(a.id) +
      ',"belongsTo":' + jstr(a.belongsTo) +
      ',"mime":' + jstr(a.mime) +
      ',"bytes":' + String(a.bytes) +
      ',"_created_at":' + jstr(a.createdAt) +
      ',"_updated_at":' + jstr(a.updatedAt) +
      ',"_deleted":' + String(a.deleted) + '}');
  }
  parts.push(']}');

  return parts.join('');
}

/**
 * JSON 字符串字面量转义。
 *
 * 手写而不是 `JSON.stringify(s)`：`stringify` 会把非 ASCII 转成 `\uXXXX`
 * 或者保留原样，取决于运行时的版本和配置 —— 那是个我们控制不了、又要
 * 逐字节比较的东西。自己写就确定：非 ASCII 一律原样输出（UTF-8 存进网盘，
 * 中文目录名和内容都可读）。
 */
function jstr(s: string): string {
  let out = '"';
  for (let i = 0; i < s.length; i++) {
    const ch = s.charAt(i);
    const code = s.charCodeAt(i);
    if (ch === '"') {
      out += '\\"';
    } else if (ch === '\\') {
      out += '\\\\';
    } else if (ch === '\n') {
      out += '\\n';
    } else if (ch === '\r') {
      out += '\\r';
    } else if (ch === '\t') {
      out += '\\t';
    } else if (code < 0x20) {
      out += '\\u' + code.toString(16).padStart(4, '0');
    } else {
      out += ch;
    }
  }
  return out + '"';
}

// ─────────────────────────────────────────────────────────────────────────
// 反序列化
// ─────────────────────────────────────────────────────────────────────────

/** 解析出来的东西可能是任何一种形状 —— 远端文件是用户可以手改的 */
type Loose = Record<string, any>;

function asArray(v: any): any[] {
  return Array.isArray(v) ? v : [];
}

function asString(v: any): string {
  return typeof v === 'string' ? v : '';
}

function asNumber(v: any): number {
  return typeof v === 'number' && Number.isFinite(v) ? v : 0;
}

export interface ParseOutcome {
  snapshot: AppSnapshot | null;
  /** 解析失败的原因（人话）。非空时 `snapshot` 一定是 null */
  error: string;
}

/**
 * 解析远端文本。
 *
 * ## 解析失败必须**中止这个应用**，绝不能当成空快照
 *
 * 远端文件是用户能直接手改的（也可以被别的程序弄坏）。如果解析失败时返回
 * 一个空快照，合并的结果就是"本机全赢"，然后**立刻把健康的本机数据盖到
 * 损坏的远端文件上** —— 用户手改坏的那份就永久没了，而且他永远不会知道
 * 是哪一步弄丢的。
 *
 * 所以这里出错就返回 null + 原因，由调用方记下来跳过这个应用，本机一行不动。
 */
export function parseSnapshot(text: string): ParseOutcome {
  let raw: Loose;
  try {
    raw = JSON.parse(text) as Loose;
  } catch (e) {
    return { snapshot: null, error: '云端文件不是合法的 JSON' };
  }
  if (raw === null || typeof raw !== 'object') {
    return { snapshot: null, error: '云端文件顶层不是对象' };
  }

  const v = asNumber(raw['v']);
  if (v > SNAPSHOT_VERSION) {
    return { snapshot: null, error: '云端数据来自更新版本的奁（格式 v' + v + '），本机读不了' };
  }
  if (v < 1) {
    return { snapshot: null, error: '云端文件缺少格式版本号' };
  }

  // ── 行 ──
  const rows: Row[] = [];
  const collections = raw['collections'];
  if (collections !== null && typeof collections === 'object') {
    for (const name of Object.keys(collections)) {
      for (const item of asArray((collections as Loose)[name])) {
        const o = item as Loose;
        const id = asString(o['_id']);
        if (id.length === 0) {
          continue;      // 没有 _id 的行无法参与合并，丢掉
        }
        rows.push({
          collection: name,
          id,
          createdAt: asString(o['_created_at']),
          updatedAt: asString(o['_updated_at']),
          deleted: asNumber(o['_deleted']),
          doc: asString(o['doc'])
        });
      }
    }
  }

  // ── meta：值和影子时间戳分两张表存，这里合起来 ──
  const meta: MetaEntry[] = [];
  const metaObj = raw['meta'];
  const metaTsObj = raw['metaTs'];
  const tsMap = (metaTsObj !== null && typeof metaTsObj === 'object') ? metaTsObj as Loose : {};
  if (metaObj !== null && typeof metaObj === 'object') {
    for (const key of Object.keys(metaObj)) {
      meta.push({
        key,
        value: asString((metaObj as Loose)[key]),
        ts: asString(tsMap[key])
      });
    }
  }
  // **被删掉的键**：值没了，但影子时间戳还在。不还原它们的话，
  // 另一端下次同步会拿它自己那份旧值把这个删除覆盖回去（记录复活）
  if (metaObj !== null && typeof metaObj === 'object') {
    const alive = new Set<string>(Object.keys(metaObj));
    for (const key of Object.keys(tsMap)) {
      if (!alive.has(key)) {
        meta.push({ key, value: '', ts: asString(tsMap[key]) });
      }
    }
  }

  // ── 附件 ──
  const assets: AssetRow[] = [];
  for (const item of asArray(raw['assets'])) {
    const o = item as Loose;
    const id = asString(o['_id']);
    if (id.length === 0) {
      continue;
    }
    assets.push({
      id,
      belongsTo: asString(o['belongsTo']),
      mime: asString(o['mime']),
      bytes: asNumber(o['bytes']),
      createdAt: asString(o['_created_at']),
      updatedAt: asString(o['_updated_at']),
      deleted: asNumber(o['_deleted'])
    });
  }

  const code = (raw['code'] !== null && typeof raw['code'] === 'object') ? raw['code'] as Loose : {};

  return {
    snapshot: {
      v,
      appId: asString(raw['appId']),
      name: asString(raw['name']),
      format: asString(raw['format']),
      codeVersion: asString(code['version']),
      codeUpdatedAt: asString(code['updatedAt']),
      rows,
      meta,
      assets
    },
    error: ''
  };
}

// ─────────────────────────────────────────────────────────────────────────
// 辅助
// ─────────────────────────────────────────────────────────────────────────

/**
 * 一份快照里最大的文档时间戳。
 *
 * 用来把「时钟下限」往前推（见 SyncClock）：本机见过的最大时间戳是哪一刻，
 * 本机写的下一个时间戳就不能比它早。**这只能修"钟慢"那一侧** —— 钟快的
 * 设备会永远赢，那个要靠 HTTP Date 响应头估偏移，v1 不做。
 */
export function maxRowTime(s: AppSnapshot): string {
  let max = '';
  for (const r of s.rows) {
    if (r.updatedAt > max) {
      max = r.updatedAt;
    }
  }
  for (const m of s.meta) {
    if (m.ts > max) {
      max = m.ts;
    }
  }
  if (s.codeUpdatedAt > max) {
    max = s.codeUpdatedAt;
  }
  return max;
}

/** 有没有墓碑（`_deleted = 1` 的行）。用来在日志里说明"这次同步传播了删除" */
export function countTombstones(s: AppSnapshot): number {
  let n = 0;
  for (const r of s.rows) {
    if (r.deleted !== 0) {
      n++;
    }
  }
  for (const a of s.assets) {
    if (a.deleted !== 0) {
      n++;
    }
  }
  return n;
}
