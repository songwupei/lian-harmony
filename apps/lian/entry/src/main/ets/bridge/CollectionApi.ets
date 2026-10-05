import { relationalStore } from '@kit.ArkData';
import { DOC_RECORDS, RdbManager } from '../db/RdbManager';
import { WriteBatcher } from '../db/WriteBatcher';
import { buildOrderBy, buildWhere, SqlFragment } from './QueryTranslator';
import { errMessage, fail, ok, optBool, optNumber, optRecord, parseEnvelope, reqString } from './Payload';
import { newId, nowIso } from './IdGen';

/**
 * 把 _id 塞进文档文本里。
 *
 * _id 是主键列，但应用拿到的记录应该是自描述的 —— §4.1 的用法里
 * `findOne({_id: id})` 查出结果后，应用会直接读 `record._id`。所以插入时
 * 顺手写一份进文档，两边都有：查询走列（走主键索引），取值走文档（自包含）。
 *
 * 用字符串拼接而不是 parse → 改 → stringify：文档本来就是合法 JSON 文本，
 * 省一次深拷贝，也避开 ArkTS 处理任意 JSON 的麻烦。
 */
function withId(doc: string, id: string): string {
  const head: string = `{"_id":${JSON.stringify(id)}`;
  const trimmed: string = doc.trim();
  if (trimmed.length >= 2 && trimmed.charAt(0) === '{' && trimmed.charAt(1) !== '}') {
    return `${head},${trimmed.substring(1)}`;
  }
  if (trimmed === '{}') {
    return `${head}}`;
  }
  return `${head},"value":${trimmed.length === 0 ? 'null' : trimmed}}`;
}

/**
 * collection 的增删改查。
 *
 * 两个贯穿全局的约定：
 *  1. **appId 只来自宿主持有的值**，不读 H5 传来的任何标识。应用即使知道别的
 *     应用叫什么，也拼不出访问它的 SQL —— app_id 永远是绑定参数（§6.4 隔离）。
 *  2. **所有写操作走 WriteBatcher**，因为只有它有权开事务（见 WriteBatcher 注释）。
 */
export class CollectionApi {
  private db: RdbManager;
  private batcher: WriteBatcher;

  constructor(db: RdbManager, batcher: WriteBatcher) {
    this.db = db;
    this.batcher = batcher;
  }

  /** 拼一段带命名空间前缀的 WHERE，返回的 args 里前两个一定是 app_id / collection。 */
  private scope(appId: string, collection: string, where: SqlFragment): SqlFragment {
    // 显式标注类型：不标的话 ArkTS 会把 [appId, collection] 推成 string[]，
    // 之后 concat(ValueType[]) 就匹配不上了
    const head: relationalStore.ValueType[] = [appId, collection];
    return {
      sql: `app_id = ? AND collection = ? AND (${where.sql})`,
      args: head.concat(where.args)
    };
  }

  /**
   * 插入一条。payload: `{ c: 'items', doc: '{"title":"..."}' }`
   * 返回新记录的 _id。
   */
  async insert(appId: string, payloadJson: string): Promise<string> {
    try {
      const p: Record<string, Object> = parseEnvelope(payloadJson);
      const collection: string = reqString(p, 'c');
      this.db.checkCollection(collection);
      const doc: string = reqString(p, 'doc');
      const id: string = newId();
      const now: string = nowIso();
      const sql: string = `INSERT INTO ${DOC_RECORDS} ` +
        `(app_id, collection, _id, _created_at, _updated_at, _deleted, data_json) ` +
        `VALUES (?, ?, ?, ?, ?, 0, ?)`;
      await this.batcher.submit(sql, [appId, collection, id, now, now, withId(doc, id)]);
      return ok(JSON.stringify(id));
    } catch (err) {
      return fail('collection.insert', errMessage(err));
    }
  }

  /**
   * 查询。payload: `{ c, q?, sort?, limit?, skip?, includeDeleted? }`
   * 返回 JSON 数组文本 —— 每个元素都是原样存进去的文档，不经过重新序列化。
   */
  async find(appId: string, payloadJson: string): Promise<string> {
    try {
      const p: Record<string, Object> = parseEnvelope(payloadJson);
      const collection: string = reqString(p, 'c');
      this.db.checkCollection(collection);
      await this.batcher.flush();          // 先落盘，否则"写完立刻读"读到旧数据

      const scope: SqlFragment = this.scope(appId, collection, buildWhere(optRecord(p, 'q')));
      const args: relationalStore.ValueType[] = [];
      for (let i = 0; i < scope.args.length; i++) {
        args.push(scope.args[i]);
      }
      let sql: string = `SELECT data_json FROM ${DOC_RECORDS} WHERE ${scope.sql}`;
      if (!optBool(p, 'includeDeleted', false)) {
        sql += ' AND _deleted = 0';
      }
      const orderBy: string = buildOrderBy(optRecord(p, 'sort'));
      if (orderBy.length > 0) {
        sql += orderBy;
      }
      // SQLite 的 OFFSET 必须伴随 LIMIT；只有 skip 时用 LIMIT -1 表示不限
      const limit: number = optNumber(p, 'limit', 0);
      const skip: number = optNumber(p, 'skip', 0);
      if (limit > 0) {
        sql += ' LIMIT ?';
        args.push(limit);
      } else if (skip > 0) {
        sql += ' LIMIT -1';
      }
      if (skip > 0) {
        sql += ' OFFSET ?';
        args.push(skip);
      }

      const rs: relationalStore.ResultSet = await this.db.require().querySql(sql, args);
      const docs: string[] = [];
      try {
        while (rs.goToNextRow()) {
          docs.push(rs.getString(rs.getColumnIndex('data_json')));
        }
      } finally {
        rs.close();
      }
      return ok(`[${docs.join(',')}]`);
    } catch (err) {
      return fail('collection.find', errMessage(err));
    }
  }

  /** 同 find，但只取一条。 */
  async findOne(appId: string, payloadJson: string): Promise<string> {
    try {
      const p: Record<string, Object> = parseEnvelope(payloadJson);
      const collection: string = reqString(p, 'c');
      this.db.checkCollection(collection);
      await this.batcher.flush();

      const scope: SqlFragment = this.scope(appId, collection, buildWhere(optRecord(p, 'q')));
      let sql: string = `SELECT data_json FROM ${DOC_RECORDS} WHERE ${scope.sql}`;
      if (!optBool(p, 'includeDeleted', false)) {
        sql += ' AND _deleted = 0';
      }
      const orderBy: string = buildOrderBy(optRecord(p, 'sort'));
      if (orderBy.length > 0) {
        sql += orderBy;
      }
      sql += ' LIMIT 1';

      const rs: relationalStore.ResultSet = await this.db.require().querySql(sql, scope.args);
      try {
        if (rs.goToNextRow()) {
          return ok(rs.getString(rs.getColumnIndex('data_json')));
        }
        return ok('null');
      } finally {
        rs.close();
      }
    } catch (err) {
      return fail('collection.findOne', errMessage(err));
    }
  }

  /**
   * 更新。payload: `{ c, q, patch: '{"status":"在读"}' }`
   *
   * patch 走 SQLite 的 json_patch（RFC 7396 递归合并），是**合并**不是替换 ——
   * `update({_id}, {status:'在读'})` 不会清掉 title。
   * 注意 RFC 7396 里 `null` 表示"删除该字段"，不能用来把字段置空。见 NOTES.md。
   */
  async update(appId: string, payloadJson: string): Promise<string> {
    try {
      const p: Record<string, Object> = parseEnvelope(payloadJson);
      const collection: string = reqString(p, 'c');
      this.db.checkCollection(collection);
      const patch: string = reqString(p, 'patch');
      const scope: SqlFragment = this.scope(appId, collection, buildWhere(optRecord(p, 'q')));
      let sql: string = `UPDATE ${DOC_RECORDS} SET data_json = json_patch(data_json, ?), ` +
        `_updated_at = ? WHERE ${scope.sql}`;
      if (!optBool(p, 'includeDeleted', false)) {
        sql += ' AND _deleted = 0';
      }
      // 绑定顺序必须与 SQL 里 ? 出现的顺序一致：patch、时间，然后才是作用域
      const head: relationalStore.ValueType[] = [patch, nowIso()];
      const n: number = await this.batcher.submit(sql, head.concat(scope.args));
      return ok(JSON.stringify(n));
    } catch (err) {
      return fail('collection.update', errMessage(err));
    }
  }

  /**
   * 删除 —— 软删除：置 `_deleted = 1`，行还在。
   *
   * find / findOne / count 会自动过滤掉它们，要看到得显式传 includeDeleted。
   * 之所以不硬删：误删可恢复；而且同步时"删除"本身是一个需要传播的事件，
   * 记录若直接消失，另一端下次上传会让它"复活"（见 NOTES.md 决策 D4）。
   */
  async remove(appId: string, payloadJson: string): Promise<string> {
    try {
      const p: Record<string, Object> = parseEnvelope(payloadJson);
      const collection: string = reqString(p, 'c');
      this.db.checkCollection(collection);
      const scope: SqlFragment = this.scope(appId, collection, buildWhere(optRecord(p, 'q')));
      const sql: string = `UPDATE ${DOC_RECORDS} SET _deleted = 1, _updated_at = ? ` +
        `WHERE ${scope.sql} AND _deleted = 0`;
      const head: relationalStore.ValueType[] = [nowIso()];
      const n: number = await this.batcher.submit(sql, head.concat(scope.args));
      return ok(JSON.stringify(n));
    } catch (err) {
      return fail('collection.delete', errMessage(err));
    }
  }

  /** 计数。比 find 再取长度便宜得多。 */
  async count(appId: string, payloadJson: string): Promise<string> {
    try {
      const p: Record<string, Object> = parseEnvelope(payloadJson);
      const collection: string = reqString(p, 'c');
      this.db.checkCollection(collection);
      await this.batcher.flush();

      const scope: SqlFragment = this.scope(appId, collection, buildWhere(optRecord(p, 'q')));
      let sql: string = `SELECT COUNT(*) AS n FROM ${DOC_RECORDS} WHERE ${scope.sql}`;
      if (!optBool(p, 'includeDeleted', false)) {
        sql += ' AND _deleted = 0';
      }
      const rs: relationalStore.ResultSet = await this.db.require().querySql(sql, scope.args);
      try {
        if (rs.goToNextRow()) {
          return ok(JSON.stringify(rs.getLong(rs.getColumnIndex('n'))));
        }
        return ok('0');
      } finally {
        rs.close();
      }
    } catch (err) {
      return fail('collection.count', errMessage(err));
    }
  }

  /**
   * 列出本应用用过的所有集合名。
   * 单表方案下这就是一条 DISTINCT —— 分表方案得去查 sqlite_master 再剥前缀。
   */
  async collections(appId: string): Promise<string> {
    try {
      const rs: relationalStore.ResultSet = await this.db.require().querySql(
        `SELECT DISTINCT collection FROM ${DOC_RECORDS} WHERE app_id = ? ORDER BY collection`,
        [appId]);
      const names: string[] = [];
      try {
        while (rs.goToNextRow()) {
          names.push(rs.getString(rs.getColumnIndex('collection')));
        }
      } finally {
        rs.close();
      }
      return ok(JSON.stringify(names));
    } catch (err) {
      return fail('collection.collections', errMessage(err));
    }
  }
}
