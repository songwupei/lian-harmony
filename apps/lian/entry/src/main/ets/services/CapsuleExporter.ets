import { relationalStore } from '@kit.ArkData';
import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { RdbManager, DOC_RECORDS, rdbRootOf } from '../db/RdbManager';
import { AppRegistry, AppManifest } from './AppRegistry';
import { LS_COLLECTION } from '../bridge/LocalStorageApi';
import { readAllBytes } from './FileAccess';

const TAG: string = 'CapsuleExporter';

/** 导出时临时库放的子目录（相对 RDB 根）。和导入器的 import-scratch 对称。 */
const SCRATCH_DIR: string = 'export-scratch';

/** 桌面版 Capsule 当前的 schema 版本。原文件 app_meta 里写的是 9。 */
const SCHEMA_VERSION: string = '9';

/**
 * `.capsule` 的建表语句。
 *
 * ## 逐字照抄，不是自己设计的
 *
 * 导出的文件要能被**桌面版 Capsule** 读回去 —— 那才是这个格式存在的意义。
 * 谁建的表、字段怎么排、约束怎么加，都得是它认的那一套。所以这份 DDL 是从
 * 真实文件（`电梯小司机.capsule`）上 `sqlite3 .schema` 抄下来的，不是根据
 * 导入器读了哪几列反推的（导入器只读 3 张表，但一个合法的 `.capsule` 有 8 张）。
 *
 * `STRICT` 和 `WITHOUT ROWID` 也照样保留：它们只是约束，对读取没有影响，
 * 但少了就等于导出了一个"长得像但不是"的文件。
 */
const DDL: string[] = [
  `CREATE TABLE app_meta (` +
  ` key TEXT PRIMARY KEY,` +
  ` value TEXT` +
  `) STRICT, WITHOUT ROWID`,

  `CREATE TABLE app_permissions (` +
  ` permission TEXT PRIMARY KEY,` +
  ` reason TEXT` +
  `) STRICT, WITHOUT ROWID`,

  `CREATE TABLE app_ui (` +
  ` id INTEGER PRIMARY KEY AUTOINCREMENT,` +
  ` version INTEGER NOT NULL DEFAULT 1,` +
  ` html TEXT NOT NULL,` +
  ` source_bundle TEXT,` +
  ` source_framework TEXT,` +
  ` created_at TEXT DEFAULT (datetime('now')),` +
  ` is_active INTEGER DEFAULT 1` +
  `) STRICT`,

  `CREATE UNIQUE INDEX idx_app_ui_single_active ON app_ui(is_active) WHERE is_active = 1`,

  `CREATE TABLE doc_records (` +
  ` collection TEXT NOT NULL,` +
  ` _id TEXT NOT NULL,` +
  ` data_json TEXT NOT NULL,` +
  ` PRIMARY KEY (collection, _id)` +
  `) STRICT`,

  `CREATE TABLE doc_storage (` +
  ` key TEXT PRIMARY KEY,` +
  ` value TEXT NOT NULL` +
  `) STRICT`,

  `CREATE TABLE app_assets (` +
  ` id INTEGER PRIMARY KEY AUTOINCREMENT,` +
  ` filename TEXT NOT NULL UNIQUE,` +
  ` mime_type TEXT NOT NULL,` +
  ` data BLOB NOT NULL,` +
  ` size_bytes INTEGER,` +
  ` hash_sha256 TEXT,` +
  ` created_at TEXT DEFAULT (datetime('now'))` +
  `) STRICT`,

  `CREATE TABLE doc_assets (` +
  ` id TEXT PRIMARY KEY,` +
  ` display_name TEXT,` +
  ` belongs_to TEXT,` +
  ` mime_type TEXT NOT NULL,` +
  ` size_bytes INTEGER,` +
  ` hash_sha256 TEXT,` +
  ` created_at TEXT DEFAULT (datetime('now'))` +
  `) STRICT, WITHOUT ROWID`,

  `CREATE INDEX idx_doc_assets_belongs_to ON doc_assets(belongs_to)`,

  `CREATE TABLE doc_asset_blobs (` +
  ` id TEXT PRIMARY KEY,` +
  ` data BLOB NOT NULL` +
  `) STRICT`
];

/** 打包好的结果。 */
export interface PackedApp {
  /** 建议的文件名，形如 `电梯游戏.capsule` */
  name: string;
  bytes: Uint8Array;
  /** 打包摘要，给日志和界面提示用 */
  summary: string;
}

/**
 * 把一个应用连同它的数据打包成 `.capsule`。
 *
 * ## 这是导入的逆运算
 *
 * 导入时读三张表（`app_ui` 的 HTML、`app_meta` 的名字和版本、`doc_storage`
 * 的存档），导出时写回去。中间那层映射是：
 *
 *     .capsule app_ui.html      ←→  filesDir/apps/<appId>/index.html
 *     .capsule app_meta         ←→  manifest.json
 *     .capsule doc_storage      ←→  RDB doc_records, collection='capsule_localstorage'
 *     .capsule doc_records      ←→  RDB doc_records, 其他 collection
 *
 * ## 一个没有解决的问题：资产
 *
 * `.capsule` 还有 `app_assets` / `doc_assets` / `doc_asset_blobs` 三张表存
 * 二进制附件，容器这边对应 `filesDir/assets/<appId>/`。**这次没有导出它们** ——
 * 表建出来（保持文件结构合法），但是空的。用到 `assets.add` 的应用导出后会
 * 少附件，这一点写在 `TODO.md` 里，不要当成已完成。
 */
export class CapsuleExporter {
  private context: common.Context;
  private registry: AppRegistry;
  private db: RdbManager;

  constructor(context: common.Context, registry: AppRegistry, db: RdbManager) {
    this.context = context;
    this.registry = registry;
    this.db = db;
  }

  /** 打包。失败抛异常，由调用方决定怎么显示。 */
  async pack(appId: string): Promise<PackedApp> {
    const manifest: AppManifest | null = this.registry.readManifest(appId);
    if (manifest === null) {
      throw new Error('找不到这个应用的信息');
    }

    const html: string = fs.readTextSync(`${this.registry.appDirOf(appId)}/index.html`);
    if (html.length === 0) {
      throw new Error('这个应用的界面文件是空的');
    }

    const storage: string[][] = this.localStorageRows(appId);
    const records: string[][] = this.recordRows(appId);

    const scratch: string = `${rdbRootOf(this.context)}/${SCRATCH_DIR}`;
    mkdirs(scratch);
    const fileName: string = `export-${Date.now().toString(36)}.db`;
    const path: string = `${scratch}/${fileName}`;
    // 时间戳撞车的可能性极低，但上一次失败留下的残file会让 getRdbStore
    // 打开一个半成品，宁可先删干净
    removeQuietly(path);

    let store: relationalStore.RdbStore | null = null;
    try {
      store = await relationalStore.getRdbStore(this.context, {
        name: fileName,
        customDir: SCRATCH_DIR,
        securityLevel: relationalStore.SecurityLevel.S1
      });
      for (let i = 0; i < DDL.length; i++) {
        await store.executeSql(DDL[i]);
      }
      await this.fill(store, manifest, html, storage, records);

      /*
       * 把 WAL 并回主文件。
       *
       * RDB 默认开 WAL —— 数据先落在 `-wal` 里，主文件要等 checkpoint 才更新。
       * 我们要的是**一个自包含的文件**（拷走就能用），所以必须显式收一次。
       * 少了这一步，导出的 .capsule 里只有建表语句、没有数据，而且文件本身
       * 完全合法、打开不报错 —— 是那种"看起来成功了"的失败。
       */
      await store.executeSql(`PRAGMA wal_checkpoint(TRUNCATE)`);
    } catch (err) {
      throw new Error(`打包失败：${describe(err)}`);
    } finally {
      if (store !== null) {
        try {
          store.close();
        } catch (closeErr) {
          hilog.warn(0x0000, TAG, '关闭导出库失败: %{public}s', describe(closeErr));
        }
      }
    }

    const bytes: Uint8Array = new Uint8Array(readAllBytes(path));
    removeQuietly(path);
    removeQuietly(`${path}-wal`);
    removeQuietly(`${path}-shm`);

    this.assertComplete(bytes, html);

    const summary: string = `${storage.length} 项存档` +
      (records.length > 0 ? ` + ${records.length} 条记录` : '');
    hilog.info(0x0000, TAG, '已打包 %{public}s（%{public}d 字节，%{public}s）',
      manifest.name, bytes.byteLength, summary);
    return { name: `${manifest.name}.capsule`, bytes: bytes, summary: summary };
  }

  /** 建完表之后灌数据。 */
  private async fill(store: relationalStore.RdbStore, manifest: AppManifest,
    html: string, storage: string[][], records: string[][]): Promise<void> {

    // ---- app_meta ----
    // created_at 用导入时间（manifest 里记着），updated_at 用现在。
    // 两者都过一遍 SQLite 的 datetime()，让格式和桌面版一致 ——
    // 它写的是 "2026-10-04 23:38:35"，不是 ISO 8601 的带 T 形式。
    await store.executeSql(
      `INSERT INTO app_meta (key, value) ` +
      `VALUES ('created_at', COALESCE(datetime(?), datetime('now')))`,
      [manifest.importedAt.length > 0 ? manifest.importedAt : null]);
    const meta: string[][] = [
      ['app_name', manifest.name],
      ['app_version', manifest.version],
      ['schema_version', SCHEMA_VERSION],
      ['ui_version', '1']
    ];
    for (let i = 0; i < meta.length; i++) {
      await store.executeSql(`INSERT INTO app_meta (key, value) VALUES (?, ?)`, meta[i]);
    }
    await store.executeSql(
      `INSERT INTO app_meta (key, value) VALUES ('updated_at', datetime('now'))`);

    // ---- app_ui ----
    // is_active=1 的那一行是唯一有效的界面（表上有 unique 索引保证只有一行）
    await store.executeSql(
      `INSERT INTO app_ui (version, html, is_active) VALUES (1, ?, 1)`, [html]);

    // ---- doc_storage ----
    for (let i = 0; i < storage.length; i++) {
      await store.executeSql(
        `INSERT INTO doc_storage (key, value) VALUES (?, ?)`, storage[i]);
    }

    // ---- doc_records ----
    // 同名 (collection, _id) 理论上不会出现（我们从主键里查出来的），
    // 但用 OR REPLACE 比让整次导出因为一条脏数据失败要好
    for (let i = 0; i < records.length; i++) {
      await store.executeSql(
        `INSERT OR REPLACE INTO doc_records (collection, _id, data_json) VALUES (?, ?, ?)`,
        records[i]);
    }
  }

  /**
   * 写完自查：**导出的文件里必须真的有数据。**
   *
   * 要防的是 WAL 没 checkpoint 那种失败 —— 文件完全合法、能打开、不报错，
   * 就是空的。用户拿到文件、拷到别的设备、导入，才发现什么都没有，
   * 而那时已经无从追查了。
   *
   * 判据是文件大小：HTML 是原样存在里面的，所以文件**不可能比 HTML 本身小**。
   * 只有建表语句的库大约十几 KB，而带内容的一定大于 HTML 的字节数。
   * 这个不等式足够简单，也足够准确地抓住"数据还在 WAL 里"这一种情况。
   */
  private assertComplete(bytes: Uint8Array, html: string): void {
    const htmlBytes: number = new util.TextEncoder().encodeInto(html).length;
    if (bytes.byteLength <= htmlBytes) {
      throw new Error(
        `打包结果不完整（文件 ${bytes.byteLength} 字节，装不下 ${htmlBytes} 字节的内容）`);
    }
  }

  /**
   * 从 RDB 里取 localStorage 镜像，还原成 `.capsule` 的 `doc_storage`。
   *
   * 我们的 `data_json` 存的是 `JSON.stringify(值)`（见 LocalStorageApi），
   * 桌面版的 `doc_storage.value` 存的是**裸字符串**。所以要解一层引号 ——
   * 不解的话导出的文件里会多一层转义，导回去应用读到的是带引号的字符串。
   */
  private localStorageRows(appId: string): string[][] {
    const out: string[][] = [];
    try {
      const rs: relationalStore.ResultSet = this.db.require().querySqlSync(
        `SELECT _id, data_json FROM ${DOC_RECORDS} ` +
        `WHERE app_id = ? AND collection = ? AND _deleted = 0`,
        [appId, LS_COLLECTION]);
      try {
        while (rs.goToNextRow()) {
          const key: string = rs.getString(rs.getColumnIndex('_id'));
          const raw: string = rs.getString(rs.getColumnIndex('data_json'));
          out.push([key, unquote(raw)]);
        }
      } finally {
        rs.close();
      }
    } catch (err) {
      hilog.warn(0x0000, TAG, '读 localStorage 镜像失败: %{public}s', describe(err));
    }
    return out;
  }

  /**
   * 取集合数据。**排除 localStorage 那一路** —— 它归 doc_storage。
   *
   * 桌面版的 `doc_records` 是 `(collection, _id, data_json)` 复合主键，
   * 我们的多出 app_id 和时间戳几列。这里只投影出它认的三列，正好对应
   * RdbManager 注释里说的"和现有的 .capsule 格式对齐"。
   */
  private recordRows(appId: string): string[][] {
    const out: string[][] = [];
    try {
      const rs: relationalStore.ResultSet = this.db.require().querySqlSync(
        `SELECT collection, _id, data_json FROM ${DOC_RECORDS} ` +
        `WHERE app_id = ? AND collection <> ? AND _deleted = 0`,
        [appId, LS_COLLECTION]);
      try {
        while (rs.goToNextRow()) {
          out.push([
            rs.getString(rs.getColumnIndex('collection')),
            rs.getString(rs.getColumnIndex('_id')),
            rs.getString(rs.getColumnIndex('data_json'))
          ]);
        }
      } finally {
        rs.close();
      }
    } catch (err) {
      hilog.warn(0x0000, TAG, '读集合数据失败: %{public}s', describe(err));
    }
    return out;
  }
}

/** 去掉一层 JSON 字符串的引号。解不开就原样返回（总比丢数据好）。 */
function unquote(json: string): string {
  try {
    const v: Object = JSON.parse(json);
    return typeof v === 'string' ? v as string : json;
  } catch (err) {
    return json;
  }
}

function mkdirs(dir: string): void {
  try {
    fs.mkdirSync(dir, true);
  } catch (err) {
    // 已存在是正常的，其余情况交给后面的 getRdbStore 报出来
  }
}

function removeQuietly(path: string): void {
  try {
    if (fs.accessSync(path)) {
      fs.unlinkSync(path);
    }
  } catch (err) {
    hilog.warn(0x0000, TAG, '残留文件没删掉 %{public}s: %{public}s', path, describe(err));
  }
}

function describe(err: Object): string {
  if (err instanceof Error) {
    return err.message;
  }
  return JSON.stringify(err);
}
