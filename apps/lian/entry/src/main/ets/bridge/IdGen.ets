/**
 * 生成 _id。
 *
 * 形如 `lx3k9a2_b2c1`：前缀是毫秒时间戳的 36 进制（长度随时间缓慢增长，
 * 但同一天内长度一致，字典序 ≈ 时间序，方便直接按 _id 排序），后缀是
 * 计数器 + 随机，保证同一毫秒内连续插入也不撞。
 *
 * 不用 UUID：UUID 是乱序的，按 _id 排序得到的是随机顺序；而且长一倍。
 */
let counter: number = 0;

export function newId(): string {
  const ms: number = Date.now();
  const time: string = ms.toString(36);
  counter = (counter + 1) % 1296;              // 36^2
  const seq: string = counter.toString(36).padStart(2, '0');
  const rand: string = Math.floor(Math.random() * 1679616).toString(36).padStart(4, '0');
  return `${time}_${seq}${rand}`;
}

/** 资产的 ID，前缀区分开，方便在文件系统里一眼看出是什么。 */
export function newAssetId(): string {
  return `asset_${newId()}`;
}

/** 当前时刻的 ISO 8601 字符串，与 §11.2 的"时刻"格式一致。 */
export function nowIso(): string {
  return new Date().toISOString();
}
