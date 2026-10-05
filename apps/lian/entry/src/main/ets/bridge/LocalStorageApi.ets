import { relationalStore } from '@kit.ArkData';
import { DOC_RECORDS, RdbManager } from '../db/RdbManager';
import { WriteBatcher } from '../db/WriteBatcher';
import { errMessage, fail, ok, parseEnvelope, reqString } from './Payload';
import { nowIso } from './IdGen';

/**
 * 老一代应用用的存储：**镜像 localStorage**。
 *
 * 现有的 `.capsule` 应用（比如电梯小司机）不调 `window.capsule`，就是
 * 普通的 `localStorage.setItem(KEY, JSON.stringify(state))`。桌面版 Capsule
 * 是把这些内容存进 `.capsule` 的 `doc_storage` 表里的。
 *
 * 这里把同一套语义搬到 RDB：仍然存在 `doc_records` 这张表里，用固定的集合名
 * `capsule_localstorage` 隔离，`_id` 直接就是 localStorage 的键 —— 所以
 * 不需要走 CollectionApi 那条"自动生成 _id"的路，单独一条更直接。
 *
 * 值按 JSON 字符串存（`data_json` 必须是合法 JSON，而 LS 的值本来就是字符串，
 * `JSON.stringify("abc")` 得到 `"abc"`，自带引号，正好）。
 *
 * 这样两代应用的数据落在同一张表里，将来做同步时只需要处理一条数据通路。
 */
export const LS_COLLECTION: string = 'capsule_localstorage';

export class LocalStorageApi {
  private db: RdbManager;
  private batcher: WriteBatcher;

  constructor(db: RdbManager, batcher: WriteBatcher) {
    this.db = db;
    this.batcher = batcher;
  }

  /**
   * 同步读出全部键值，用于在服务端渲染入口 HTML 时把种子塞进去。
   *
   * **必须同步**：`onInterceptRequest` 的回调是同步的，而 localStorage 又必须
   * 在应用的第一个脚本执行前就绪 —— 异步读会晚一整轮，应用读到空的 localStorage
   * 就会用默认值覆盖掉真实数据。`querySqlSync` 正是为这种场合准备的。
   *
   * 返回拼好的 JSON 对象文本（形如 `{"k1":"v1"}`），直接嵌进 <script> 即可；
   * 没有数据时返回 `{}`。
   */
  dumpSync(appId: string): string {
    const pairs: string[] = [];
    try {
      const rs: relationalStore.ResultSet = this.db.require().querySqlSync(
        `SELECT _id, data_json FROM ${DOC_RECORDS} ` +
        `WHERE app_id = ? AND collection = ? AND _deleted = 0`,
        [appId, LS_COLLECTION]);
      try {
        while (rs.goToNextRow()) {
          const key: string = rs.getString(rs.getColumnIndex('_id'));
          const raw: string = rs.getString(rs.getColumnIndex('data_json'));
          // data_json 存的就是 JSON 字符串字面量，原样拼进对象即可
          pairs.push(`${JSON.stringify(key)}:${raw}`);
        }
      } finally {
        rs.close();
      }
    } catch (err) {
      // 读不出来就当没有 —— 让应用从空存储启动，比整个页面加载失败好
      return '{}';
    }
    return `{${pairs.join(',')}}`;
  }

  /** 写一个键。payload: `{ key, value }` */
  async set(appId: string, payloadJson: string): Promise<string> {
    try {
      const p: Record<string, Object> = parseEnvelope(payloadJson);
      const key: string = reqString(p, 'key');
      const value: Object = p['value'];
      // localStorage 会把所有值转成字符串，这里保持一致
      const text: string = typeof value === 'string' ? value as string : JSON.stringify(value);
      const now: string = nowIso();
      // 键就是主键，用 UPSERT 而不是先查后写 —— 一条语句，也避免并发覆盖
      const sql: string = `INSERT INTO ${DOC_RECORDS} ` +
        `(app_id, collection, _id, _created_at, _updated_at, _deleted, data_json) ` +
        `VALUES (?, ?, ?, ?, ?, 0, ?) ` +
        `ON CONFLICT(app_id, collection, _id) DO UPDATE SET ` +
        `data_json = excluded.data_json, _updated_at = excluded._updated_at, _deleted = 0`;
      await this.batcher.submit(sql,
        [appId, LS_COLLECTION, key, now, now, JSON.stringify(text)]);
      return ok('true');
    } catch (err) {
      return fail('localStorage.set', errMessage(err));
    }
  }

  /** 删一个键。payload: `{ key }` */
  async remove(appId: string, payloadJson: string): Promise<string> {
    try {
      const p: Record<string, Object> = parseEnvelope(payloadJson);
      const key: string = reqString(p, 'key');
      // 走软删除：和 collection 一致，同步时"删除"要是个可传播的事件
      const sql: string = `UPDATE ${DOC_RECORDS} SET _deleted = 1, _updated_at = ? ` +
        `WHERE app_id = ? AND collection = ? AND _id = ?`;
      await this.batcher.submit(sql, [nowIso(), appId, LS_COLLECTION, key]);
      return ok('true');
    } catch (err) {
      return fail('localStorage.removeItem', errMessage(err));
    }
  }

  /** 清空本应用的全部键。 */
  async clear(appId: string): Promise<string> {
    try {
      const sql: string = `UPDATE ${DOC_RECORDS} SET _deleted = 1, _updated_at = ? ` +
        `WHERE app_id = ? AND collection = ? AND _deleted = 0`;
      await this.batcher.submit(sql, [nowIso(), appId, LS_COLLECTION]);
      return ok('true');
    } catch (err) {
      return fail('localStorage.clear', errMessage(err));
    }
  }
}
