import { relationalStore } from '@kit.ArkData';

/**
 * 字段名白名单。
 *
 * 两重作用：一是防止 `{ "a' OR 1=1 --": 1 }` 这类键名注进 json_extract 的
 * 路径字符串（路径是拼在单引号里的，没法参数绑定）；二是挡掉 `$.a.b` 这种
 * 嵌套路径写法，让字段名保持扁平、可预测。
 */
export const FIELD_NAME_RE: RegExp = /^[A-Za-z_][A-Za-z0-9_]{0,63}$/;

export interface SqlFragment {
  sql: string;
  args: relationalStore.ValueType[];
}

/**
 * 这四个不是 doc 里的字段，是表上的真实列。
 *
 * 必须单独认出来，否则 `{_id: id}` 会被翻成 `json_extract(doc,'$._id')`，
 * 而 _id 并不在 doc 里 —— 结果是恒为 NULL，`findOne({_id})` 永远查不到东西。
 * 落到真实列还有个好处：_id 是主键，这个查询直接走索引。
 */
const RESERVED_COLUMNS: Set<string> = new Set<string>(
  ['_id', '_created_at', '_updated_at', '_deleted']);

/** 业务文档所在的列名。单表方案下所有集合共用这一列。 */
const DOC_COLUMN: string = 'data_json';

/** 取字段的 SQL 表达式：保留字段用列名，其余从 data_json 里抽原生类型。 */
function colExpr(field: string): string {
  if (RESERVED_COLUMNS.has(field)) {
    return field;
  }
  return `json_extract(${DOC_COLUMN},'$.${field}')`;
}

function isPlainRecord(v: Object | null | undefined): boolean {
  return v !== null && v !== undefined && typeof v === 'object' && !Array.isArray(v);
}

function escapeLike(s: string): string {
  let out: string = '';
  for (let i = 0; i < s.length; i++) {
    const c: string = s.charAt(i);
    if (c === '\\' || c === '%' || c === '_') {
      out += '\\';
    }
    out += c;
  }
  return out;
}

/**
 * 把 H5 传来的值转成能绑定的类型。
 *
 * JSON 的 true/false 在 SQLite 里没有对应类型，统一转 1/0 —— json_extract 读
 * JSON 布尔时返回的也是 1/0，两边一致才能比较。
 * 数组/对象不是可比较的标量，转成 JSON 文本；这属于边界用法，语义在 NOTES.md 里写明。
 */
function normalizeValue(v: Object | null | undefined): relationalStore.ValueType {
  if (v === null || v === undefined) {
    return null;
  }
  const t: string = typeof v;
  if (t === 'number' || t === 'string') {
    return v as relationalStore.ValueType;
  }
  if (t === 'boolean') {
    return (v as boolean) ? 1 : 0;
  }
  return JSON.stringify(v);
}

function translateOperators(col: string, ops: Record<string, Object>,
  args: relationalStore.ValueType[]): string {
  const parts: string[] = [];
  const keys: string[] = Object.keys(ops);
  for (let i = 0; i < keys.length; i++) {
    const op: string = keys[i];
    const v: Object = ops[op];
    if (op === '$gt' || op === '$gte' || op === '$lt' || op === '$lte') {
      const mark: string = op === '$gt' ? '>' : op === '$gte' ? '>=' : op === '$lt' ? '<' : '<=';
      args.push(normalizeValue(v));
      parts.push(`${col} ${mark} ?`);
    } else if (op === '$ne') {
      if (v === null || v === undefined) {
        parts.push(`${col} IS NOT NULL`);
      } else {
        args.push(normalizeValue(v));
        // 与文档 §3.5 的语义一致：字段不存在也算"不等于"
        parts.push(`(${col} IS NULL OR ${col} != ?)`);
      }
    } else if (op === '$in') {
      if (!Array.isArray(v)) {
        throw new Error('$in 需要一个数组');
      }
      const arr: Array<Object> = v as Array<Object>;
      if (arr.length === 0) {
        parts.push('0 = 1');   // 空集：恒不匹配
      } else {
        const marks: string[] = [];
        for (let j = 0; j < arr.length; j++) {
          args.push(normalizeValue(arr[j]));
          marks.push('?');
        }
        parts.push(`${col} IN (${marks.join(',')})`);
      }
    } else if (op === '$contains') {
      if (typeof v !== 'string') {
        throw new Error('$contains 需要字符串');
      }
      args.push(`%${escapeLike(v as string)}%`);
      parts.push(`${col} LIKE ? ESCAPE '\\'`);
    } else {
      throw new Error(`不支持的运算符: ${op}`);
    }
  }
  return parts.length === 0 ? '1 = 1' : parts.join(' AND ');
}

function translateField(field: string, value: Object,
  args: relationalStore.ValueType[]): string {
  if (!FIELD_NAME_RE.test(field)) {
    throw new Error(`字段名非法（需匹配 ${FIELD_NAME_RE.source}）: ${field}`);
  }
  const col: string = colExpr(field);
  if (isPlainRecord(value)) {
    return translateOperators(col, value as Record<string, Object>, args);
  }
  if (value === null || value === undefined) {
    return `${col} IS NULL`;
  }
  args.push(normalizeValue(value));
  return `${col} = ?`;
}

function translateNode(node: Record<string, Object>,
  args: relationalStore.ValueType[]): string {
  const parts: string[] = [];
  const keys: string[] = Object.keys(node);
  for (let i = 0; i < keys.length; i++) {
    const key: string = keys[i];
    const value: Object = node[key];
    if (key === '$and' || key === '$or') {
      if (!Array.isArray(value)) {
        throw new Error(`${key} 需要一个数组`);
      }
      const arr: Array<Object> = value as Array<Object>;
      if (arr.length === 0) {
        continue;
      }
      const subs: string[] = [];
      for (let j = 0; j < arr.length; j++) {
        if (!isPlainRecord(arr[j])) {
          throw new Error(`${key} 的每一项都必须是对象`);
        }
        subs.push(`(${translateNode(arr[j] as Record<string, Object>, args)})`);
      }
      parts.push(`(${subs.join(key === '$and' ? ' AND ' : ' OR ')})`);
    } else if (key.startsWith('$')) {
      throw new Error(`不支持的顶层运算符: ${key}`);
    } else {
      parts.push(translateField(key, value, args));
    }
  }
  return parts.length === 0 ? '1 = 1' : parts.join(' AND ');
}

/**
 * 把 MongoDB 风格的查询翻成 WHERE 片段。值永远参数绑定，字段名走白名单。
 *
 * 返回的 sql 一定是非空条件（空查询得到 `1 = 1`），调用方自己决定要不要
 * 拼接 `_deleted = 0`。
 */
export function buildWhere(query: Record<string, Object> | null): SqlFragment {
  const args: relationalStore.ValueType[] = [];
  if (query === null) {
    return { sql: '1 = 1', args: args };
  }
  return { sql: translateNode(query, args), args: args };
}

/** 把 `{ addedAt: -1 }` 翻成 ORDER BY 子句；空对象或 null 返回空串。 */
export function buildOrderBy(sort: Record<string, Object> | null): string {
  if (sort === null) {
    return '';
  }
  const keys: string[] = Object.keys(sort);
  const parts: string[] = [];
  for (let i = 0; i < keys.length; i++) {
    const f: string = keys[i];
    if (!FIELD_NAME_RE.test(f)) {
      throw new Error(`排序字段名非法: ${f}`);
    }
    const dir: Object = sort[f];
    const desc: boolean = dir === -1 || dir === '-1' || dir === 'desc' || dir === 'DESC';
    parts.push(`${colExpr(f)} ${desc ? 'DESC' : 'ASC'}`);
  }
  return parts.length === 0 ? '' : ` ORDER BY ${parts.join(', ')}`;
}
