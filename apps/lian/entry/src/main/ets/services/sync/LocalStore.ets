import { relationalStore } from '@kit.ArkData';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { DOC_RECORDS, ASSETS_TABLE, RdbManager } from '../../db/RdbManager';
import { WriteBatcher } from '../../db/WriteBatcher';
import { MetaApi } from '../../bridge/MetaApi';
import { AppRegistry } from '../AppRegistry';
import { Row, AssetRow } from './SyncMerge';

const TAG: string = 'LocalStore';
const DOMAIN: number = 0x0000;

/**
 * 每批往 `WriteBatcher` 里塞多少条。
 *
 * `submit` 只是入队，真正的执行在微任务里合并成一个事务 —— 所以
 * **一批就是一次事务**。不分批的话，一万行会在队列里堆一万个 Promise 和闭包，
 * 而且整个同步要么全成功要么全回滚，中途断一次前面的都白做。
 *
 * 分批之间不原子，但没关系：见下面「只 upsert」那条不变式。
 */
const BATCH: number = 400;

/**
 * 本机侧的读写。
 *
 * ## 三条不变式（改这个文件之前先读这里）
 *
 * **1. 只 upsert，绝不删行。**
 *    永远不执行"不在合并结果里的本机行就删掉"。删除是通过墓碑
 *    （`_deleted = 1` + 新时间戳）传播的，不是通过删行。
 *
 *    这一条是**整套设计能从中断里恢复的全部依据**：合并是
 *    `(本机, 远端)` 的纯函数，不依赖任何"上次同步到哪了"的游标，
 *    所以跑到一半断了，重跑一次一定收敛到同一个结果。
 *
 *    反过来说：**永远不要给这里加 per-row 的 synced 标记或同步游标。**
 *    那是唯一能把这个性质搞坏的东西，而坏了之后的症状是随机的数据丢失。
 *
 * **2. 读的时候不过滤 `_deleted`。**
 *    同步要看到墓碑，否则它会以为"本机没有这条"，然后从远端把已删的记录
 *    拿回来 —— 记录复活。过滤是给应用看的（`CollectionApi.find` 已经在做）。
 *
 * **3. 写回带时间戳 guard。**
 *    见 `applyRows` 里那条 SQL 的 `WHERE`。
 */
export class LocalStore {
  private db: RdbManager;
  private batcher: WriteBatcher;
  private meta: MetaApi;
  private registry: AppRegistry;
  private filesDir: string;

  constructor(db: RdbManager, batcher: WriteBatcher, meta: MetaApi, registry: AppRegistry,
    filesDir: string) {
    this.db = db;
    this.batcher = batcher;
    this.meta = meta;
    this.registry = registry;
    this.filesDir = filesDir;
  }

  /* ---------------- 读 ---------------- */

  /**
   * 一个应用的全部文档行，**含墓碑**。
   *
   * 不走 `CollectionApi.find` —— 它的 SELECT 只投影 `data_json`，
   * `_updated_at` / `_deleted` 一个都拿不到，而同步全靠这两个字段。
   * 这条路径和 `CapsuleExporter.recordRows` 一样：宿主侧直接读原始列。
   */
  readRows(appId: string): Row[] {
    const out: Row[] = [];
    const rs: relationalStore.ResultSet = this.db.require().querySqlSync(
      `SELECT collection, _id, _created_at, _updated_at, _deleted, data_json ` +
      `FROM ${DOC_RECORDS} WHERE app_id = ?`, [appId]);
    try {
      while (rs.goToNextRow()) {
        out.push({
          collection: rs.getString(rs.getColumnIndex('collection')),
          id: rs.getString(rs.getColumnIndex('_id')),
          createdAt: rs.getString(rs.getColumnIndex('_created_at')),
          updatedAt: rs.getString(rs.getColumnIndex('_updated_at')),
          deleted: rs.getLong(rs.getColumnIndex('_deleted')),
          doc: rs.getString(rs.getColumnIndex('data_json'))
        } as Row);
      }
    } finally {
      rs.close();
    }
    return out;
  }

  /** 一个应用的全部附件行，**含墓碑** */
  readAssets(appId: string): AssetRow[] {
    const out: AssetRow[] = [];
    const rs: relationalStore.ResultSet = this.db.require().querySqlSync(
      `SELECT _id, belongs_to, mime, bytes, created_at, _updated_at, _deleted ` +
      `FROM ${ASSETS_TABLE} WHERE app_id = ?`, [appId]);
    try {
      while (rs.goToNextRow()) {
        out.push({
          id: rs.getString(rs.getColumnIndex('_id')),
          belongsTo: rs.getString(rs.getColumnIndex('belongs_to')),
          mime: rs.getString(rs.getColumnIndex('mime')),
          bytes: rs.getLong(rs.getColumnIndex('bytes')),
          createdAt: rs.getString(rs.getColumnIndex('created_at')),
          updatedAt: rs.getString(rs.getColumnIndex('_updated_at')),
          deleted: rs.getLong(rs.getColumnIndex('_deleted'))
        } as AssetRow);
      }
    } finally {
      rs.close();
    }
    return out;
  }

  /** meta 走 MetaApi 的缓存实例，见那边 rawGetAll 的说明 */
  async readMeta(appId: string): Promise<Record<string, string>> {
    return await this.meta.rawGetAll(appId);
  }

  /**
   * 本机有文档数据的所有 appId。
   *
   * 用来补上"应用已被移除、但数据还在"的那种 —— `AppRegistry.scan()` 看不到
   * 它们（没有 manifest.json 了），可它们的数据还该同步。
   */
  docAppIds(): string[] {
    const out: string[] = [];
    const rs: relationalStore.ResultSet = this.db.require().querySqlSync(
      `SELECT DISTINCT app_id FROM ${DOC_RECORDS}`);
    try {
      while (rs.goToNextRow()) {
        out.push(rs.getString(rs.getColumnIndex('app_id')));
      }
    } finally {
      rs.close();
    }
    return out;
  }

  /* ---------------- 指纹 ----------------
   *
   * 用来判断"本机这一侧有没有变过"。远端那一侧用 PROPFIND 拿到的 etag。
   * 两个都没变 → 这一次连接到此为止，**零字节传输**。
   *
   * 坚果云免费版每月只有 1GB 上传额度、30 分钟 600 次请求，稳态开销靠的
   * 就是这一条。少了它，每次同步都会把每个应用重写一遍。
   *
   * 不用哈希：`MAX(_updated_at)` 就够了 —— insert / update / remove
   * **每一条写路径都会 bump 它**（见 CollectionApi），所以内容变了它必变。
   * 配上 COUNT 是为了挡住"删掉最后一行"这种 MAX 反而变小的情况。
   */

  docFingerprint(appId: string): string {
    return this.scalar(
      `SELECT MAX(_updated_at) AS t, COUNT(*) AS n FROM ${DOC_RECORDS} WHERE app_id = ?`,
      appId);
  }

  assetFingerprint(appId: string): string {
    return this.scalar(
      `SELECT MAX(_updated_at) AS t, COUNT(*) AS n FROM ${ASSETS_TABLE} WHERE app_id = ?`,
      appId);
  }

  private scalar(sql: string, appId: string): string {
    const rs: relationalStore.ResultSet = this.db.require().querySqlSync(sql, [appId]);
    try {
      if (!rs.goToNextRow()) {
        return '0|0';
      }
      const idxT: number = rs.getColumnIndex('t');
      const idxN: number = rs.getColumnIndex('n');
      const t: string = rs.isColumnNull(idxT) ? '' : String(rs.getString(idxT));
      return `${t}|${rs.getLong(idxN)}`;
    } finally {
      rs.close();
    }
  }

  /* ---------------- 写 ---------------- */

  /**
   * 把合并结果写回本机。
   *
   * ## `WHERE excluded._updated_at >= ...` 这个 guard 不能省
   *
   * 同步期间应用有可能刚写了一行（设置页打开时应用页面已经关了，但不是零风险）。
   * 没有 guard 的话，"同步开始时读到的旧值"会盖掉"同步进行中应用刚写的新值"，
   * 而两边的时间戳又会被拉平 —— 症状极难复现。
   *
   * 用 `>=` 而不是 `>`：平局是 `cmpRow` 已经裁决过的，本机必须接受。
   * 用 `>` 会让平局时本机不更新，于是**两端永久分歧**，每次同步都白写一遍。
   *
   * ## 只有本机确实要变的行才提交
   *
   * 合并结果里大部分行和本机一模一样。不过滤的话，一次同步会提交几千条
   * 什么都没改的 UPDATE —— 慢，而且平白让库变脏。
   *
   * ## 返回值是"提交了多少行"，不再是 `changes()` 报的"影响多少行"
   *
   * 2026-10-14 模拟器实测：**`SELECT changes()` 在真机上恒返回 0**。
   * `WriteBatcher.readChanges()` 是 await `store.querySql()` 拿的，而 RDB 的
   * 读走的是连接池里另一条连接 —— `changes()` 是**按连接**计的，在那边自然
   * 是 0。证据：全新沙箱里导入 7 行 todo，数据一条不少地落库了，
   * 而计数是 0（那次导出的提示写着「0 行记录」，翻库才确认数据是好的）。
   *
   * 后果不只是难看：`SyncEngine.syncOne` 用 `report.rowsApplied > rowsBefore`
   * 判断"这一轮到底动没动数据"，恒 0 会让它永远判"没动"。
   *
   * 所以这里不再依赖 `changes()`：调用方（`SyncEngine.applyLocally`、
   * `rollbackData`、`DataExport`）传进来的都是**先和本机比对过、确实要写**的
   * 行，条数本身就是答案。与 guard 的唯一偏差是理论上"读快照之后、写之前应用
   * 刚好又写了同一行"的那种竞争 —— 那几个字节的误差不值得再引一条连接语义。
   */
  async applyRows(appId: string, rows: Row[]): Promise<number> {
    const sql: string =
      `INSERT INTO ${DOC_RECORDS} ` +
      `(app_id, collection, _id, _created_at, _updated_at, _deleted, data_json) ` +
      `VALUES (?, ?, ?, ?, ?, ?, ?) ` +
      `ON CONFLICT(app_id, collection, _id) DO UPDATE SET ` +
      `_created_at = excluded._created_at, ` +
      `_updated_at = excluded._updated_at, ` +
      `_deleted = excluded._deleted, ` +
      `data_json = excluded.data_json ` +
      `WHERE excluded._updated_at >= ${DOC_RECORDS}._updated_at`;

    let chunk: Row[] = [];
    for (let i = 0; i < rows.length; i++) {
      const r: Row = rows[i];
      chunk.push(r);
      if (chunk.length >= BATCH) {
        await this.submitChunk(sql, chunk, (x: Row) => [
          appId, x.collection, x.id, x.createdAt, x.updatedAt, x.deleted, x.doc
        ]);
        chunk = [];
      }
    }
    await this.submitChunk(sql, chunk, (x: Row) => [
      appId, x.collection, x.id, x.createdAt, x.updatedAt, x.deleted, x.doc
    ]);
    // 提交了多少条就是多少条 —— 不读 changes()，理由见方法注释
    return rows.length;
  }

  /** 附件行。和文档同一套 guard */
  async applyAssets(appId: string, rows: AssetRow[]): Promise<number> {
    const sql: string =
      `INSERT INTO ${ASSETS_TABLE} ` +
      `(app_id, _id, belongs_to, mime, bytes, created_at, _updated_at, _deleted) ` +
      `VALUES (?, ?, ?, ?, ?, ?, ?, ?) ` +
      `ON CONFLICT(app_id, _id) DO UPDATE SET ` +
      `belongs_to = excluded.belongs_to, ` +
      `mime = excluded.mime, ` +
      `bytes = excluded.bytes, ` +
      `_updated_at = excluded._updated_at, ` +
      `_deleted = excluded._deleted ` +
      `WHERE excluded._updated_at >= ${ASSETS_TABLE}._updated_at`;

    let chunk: AssetRow[] = [];
    for (let i = 0; i < rows.length; i++) {
      chunk.push(rows[i]);
      if (chunk.length >= BATCH) {
        await this.submitChunk(sql, chunk, (x: AssetRow) => [
          appId, x.id, x.belongsTo, x.mime, x.bytes, x.createdAt, x.updatedAt, x.deleted
        ]);
        chunk = [];
      }
    }
    await this.submitChunk(sql, chunk, (x: AssetRow) => [
      appId, x.id, x.belongsTo, x.mime, x.bytes, x.createdAt, x.updatedAt, x.deleted
    ]);
    return rows.length;   // 同 applyRows：不读 changes()
  }

  /**
   * 一批行塞进同一个事务。
   *
   * **`submit` 之间不能出现 `await`** —— 一 await 就换了一轮微任务，
   * 队列被推下去执行，后面那些就落到下一批了（各是一个事务）。
   * 这里整个 for 循环是同步的，所以它们确实在同一批里。
   *
   * **不等 `submit` 返回的行数**：那个数在真机上是 0（`changes()` 走的是
   * 连接池里另一条连接，见 `applyRows` 的注释）。只等"这一批落了没有" ——
   * `flush()` 会等到事务提交，抛错也照样抛给调用方。
   */
  private async submitChunk<T>(sql: string, chunk: T[],
    argsOf: (item: T) => relationalStore.ValueType[]): Promise<void> {
    if (chunk.length === 0) {
      return;
    }
    const pending: Promise<number>[] = [];
    for (let i = 0; i < chunk.length; i++) {
      const p: Promise<number> = this.batcher.submit(sql, argsOf(chunk[i]));
      // 挂一个空 catch：批失败时 WriteBatcher 会把这一批的 promise **全部**
      // reject，不挂的话会先冒出一串 unhandled rejection 告警，真正的错误
      // 反而被淹掉。下面 Promise.all 拿的还是原来那个 promise，错误照样抛。
      p.catch(() => {});
      pending.push(p);
    }
    await this.batcher.flush();
    await Promise.all(pending);
  }

  /** meta 批量落地。走 MetaApi 的缓存实例 —— 自己开一份会读到旧值 */
  async applyMeta(appId: string, puts: Record<string, string>, deletes: string[]): Promise<void> {
    if (Object.keys(puts).length === 0 && deletes.length === 0) {
      return;
    }
    await this.meta.rawApply(appId, puts, deletes);
  }

  /* ---------------- 应用本体（代码） ----------------
   *
   * 目录布局和本机完全一致（`filesDir/apps/{appId}/` 下 manifest.json +
   * index.html），远端照镜像，所以"恢复一个应用"就是把文件写回来。
   */

  appDir(appId: string): string {
    return this.registry.appDirOf(appId);
  }

  readAppFile(appId: string, name: string): string | null {
    const path: string = `${this.appDir(appId)}/${name}`;
    try {
      return fs.accessSync(path) ? fs.readTextSync(path) : null;
    } catch (e) {
      return null;
    }
  }

  /**
   * 应用某个文件的修改时间，毫秒。拿不到返回 0。
   *
   * 鸿蒙的 `fs.Stat.mtime` 是**秒**级，所以乘 1000 之后精度也只有秒 ——
   * 用它判"代码有没有变"是够的（人不会在同一秒里改两次应用），
   * 但别拿它当内容指纹用。
   */
  appFileMtime(appId: string, name: string): number {
    try {
      const st = fs.statSync(`${this.appDir(appId)}/${name}`);
      return st.mtime * 1000;
    } catch (e) {
      return 0;
    }
  }

  /** 原子写 —— 和 MetaApi.writeAtomic 同一个理由：写到一半被杀会让应用打不开 */
  writeAppFile(appId: string, name: string, text: string): void {
    const dir: string = this.appDir(appId);
    try {
      fs.mkdirSync(dir, true);
    } catch (e) {
      // 已存在
    }
    const path: string = `${dir}/${name}`;
    const tmp: string = `${path}.tmp`;
    const f = fs.openSync(tmp, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, text);
      fs.fsyncSync(f.fd);
    } finally {
      fs.closeSync(f);
    }
    fs.renameSync(tmp, path);
  }

  /* ---------------- 附件的字节 ----------------
   *
   * 路径要**原样照搬 AssetApi**：`{filesDir}/assets/{appId}/{assetId}`，
   * 而且 assetId 带扩展名。`lian://` 路由靠后缀推 MIME，改名就读不出来了。
   */

  private assetDir(appId: string): string {
    return `${this.filesDir}/assets/${appId}`;
  }

  assetPath(appId: string, assetId: string): string {
    return `${this.assetDir(appId)}/${assetId}`;
  }

  hasAsset(appId: string, assetId: string): boolean {
    try {
      return fs.accessSync(this.assetPath(appId, assetId));
    } catch (e) {
      return false;
    }
  }

  readAssetBytes(appId: string, assetId: string): Uint8Array | null {
    const path: string = this.assetPath(appId, assetId);
    try {
      if (!fs.accessSync(path)) {
        return null;
      }
      const f = fs.openSync(path, fs.OpenMode.READ_ONLY);
      try {
        const size: number = fs.statSync(f.fd).size;
        const buf: ArrayBuffer = new ArrayBuffer(size);
        fs.readSync(f.fd, buf);
        return new Uint8Array(buf);
      } finally {
        fs.closeSync(f);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '读附件失败 %{public}s', assetId);
      return null;
    }
  }

  writeAssetBytes(appId: string, assetId: string, bytes: Uint8Array): void {
    const dir: string = this.assetDir(appId);
    try {
      fs.mkdirSync(dir, true);
    } catch (e) {
      // 已存在
    }
    const path: string = this.assetPath(appId, assetId);
    const f = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, bytes.buffer as ArrayBuffer);
    } finally {
      fs.closeSync(f);
    }
  }

  /** 附件被墓碑标记时，本机那份字节也要清掉（磁盘该释放就释放） */
  deleteAssetBytes(appId: string, assetId: string): void {
    const path: string = this.assetPath(appId, assetId);
    try {
      if (fs.accessSync(path)) {
        fs.unlinkSync(path);
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, '删附件文件失败 %{public}s', assetId);
    }
  }

  /** 文件字节数，用来做三重复核 */
  assetSize(appId: string, assetId: string): number {
    try {
      return fs.statSync(this.assetPath(appId, assetId)).size;
    } catch (e) {
      return -1;
    }
  }
}
