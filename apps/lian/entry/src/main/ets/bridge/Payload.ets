/**
 * 桥接载荷的读写helpers。
 *
 * 传输约定（对应文档 §3.2）：
 *  - 参数和返回值都是**字符串**，复杂结构用 JSON 文本传递
 *  - 返回值永远是 `{"ok":true,"data":...}` 或 `{"ok":false,"error":...,"message":...}`
 *  - ArkTS 侧从不抛异常给 H5：错误也走 ok:false 这条通道
 *
 * 关键设计：业务文档（doc / patch）以**已经序列化好的 JSON 文本**放在信封里，
 * 不嵌套成对象。这样 ArkTS 侧只解析信封本身，业务数据自始至终是一段字符串，
 * 不经过 parse/stringify —— 既省一次深拷贝，也避开了 ArkTS 处理任意 JSON 的麻烦。
 */
export function parseEnvelope(json: string): Record<string, Object> {
  const v: Object = JSON.parse(json);
  if (v === null || typeof v !== 'object' || Array.isArray(v)) {
    throw new Error('载荷必须是一个 JSON 对象');
  }
  return v as Record<string, Object>;
}

export function reqString(rec: Record<string, Object>, key: string): string {
  const v: Object = rec[key];
  if (typeof v !== 'string') {
    throw new Error(`缺少字符串字段: ${key}`);
  }
  return v as string;
}

export function optString(rec: Record<string, Object>, key: string): string | null {
  const v: Object = rec[key];
  return typeof v === 'string' ? v as string : null;
}

export function optRecord(rec: Record<string, Object>,
  key: string): Record<string, Object> | null {
  const v: Object = rec[key];
  if (v === null || v === undefined || typeof v !== 'object' || Array.isArray(v)) {
    return null;
  }
  return v as Record<string, Object>;
}

export function optNumber(rec: Record<string, Object>, key: string, def: number): number {
  const v: Object = rec[key];
  return typeof v === 'number' ? v as number : def;
}

export function optBool(rec: Record<string, Object>, key: string, def: boolean): boolean {
  const v: Object = rec[key];
  return typeof v === 'boolean' ? v as boolean : def;
}

export function ok(dataJson: string): string {
  return `{"ok":true,"data":${dataJson}}`;
}

export function okVoid(): string {
  return '{"ok":true,"data":null}';
}

export function fail(code: string, message: string): string {
  return `{"ok":false,"error":${JSON.stringify(code)},"message":${JSON.stringify(message)}}`;
}

export function errMessage(err: Object): string {
  if (err instanceof Error) {
    return (err as Error).message;
  }
  return JSON.stringify(err);
}
