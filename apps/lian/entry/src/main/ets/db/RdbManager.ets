import { relationalStore } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const TAG: string = 'RdbManager';

/**
 * 应用主库的文件名。
 *
 * 导出它是给 `CapsuleImporter` 用的：RDB 打开外部数据库时会在
 * `context.databaseDir` 下再套一层 `rdb/`（实测目录是
 * `.../database/<bundle>/<module>/rdb/lian.db`，而 `databaseDir` 报的是
 * `.../database/<module>`）。导入器靠"这个文件在哪"来判断那一层叫什么，
 * 而不是把布局写死。
 */
export const DB_NAME: string = 'lian.db';

/**
 * RDB 真正把库文件放在哪。
 *
 * 用 `fs.accessSync` 探，而不是把布局写死：`context.databaseDir` 报的是
 * `.../database/<module>`，而 RDB 实际会再套一层 `rdb/`。这个差异在不同
 * API 版本上未必一样，**探一次比赌一次便宜**。
 *
 * 导入和导出都要用它 —— `getRdbStore` 只能按
 * `databaseDir + customDir + name` 定位，够不到 filesDir，所以无论往里搬
 * 还是往外拿，都得先经过这条路径。
 */
export function rdbRootOf(context: common.Context): string {
  const base: string = context.databaseDir;
  if (fs.accessSync(`${base}/rdb/${DB_NAME}`)) {
    return `${base}/rdb`;
  }
  if (fs.accessSync(`${base}/${DB_NAME}`)) {
    return base;
  }
  // 两个都没有通常意味着主库还没建起来，按观测到的布局兜底
  return `${base}/rdb`;
}

/** 所有应用的所有文档都存在这一张表里。 */
export const DOC_RECORDS: string = 'doc_records';

/** 资产元数据（二进制在文件系统里）。 */
export const ASSETS_TABLE: string = 'lian_assets';

/**
 * 集合名：字母开头，字母/数字/下划线，最长 32。
 *
 * **允许大写 —— 2026-10-10 改的。** 原来只认小写，后果是桌面版 Capsule
 * 导出的应用里那些驼峰集合名（`timeEntries` / `invoiceItems`，Time &
 * Billing 的 6 个集合里就占 2 个）在**打开的第一秒**就抛错：垫片在
 * `collection('timeEntries')` 这行拒绝，应用启动脚本断在那里，界面只剩
 * 静态壳 —— 看起来像"渲染坏了"，其实是名字被拒。
 *
 * 大写没有任何注入面：集合名只作为**绑定参数**进 SQL（单表设计，名字进的
 * 是列值，不是表名）。桌面版 Capsule 的规则是"字母开头、字母数字下划线"，
 * 这里对齐它。垫片里的同一条规则（capsule-shim.js 的 makeCollection）要
 * 同步改。
 */
export const COLLECTION_NAME_RE: RegExp = /^[A-Za-z][A-Za-z0-9_]{0,31}$/;

/**
 * appId：反向域名风格（com.example.demo）。
 * 只允许小写字母、数字、点、连字符。appId 只作为**绑定参数**进 SQL，
 * 这条白名单是第二道防线。
 */
export const APP_ID_RE: RegExp = /^[a-z0-9][a-z0-9.-]{2,63}$/;

/** 容器内部数据占用的集合名前缀，应用不能用。 */
export const RESERVED_PREFIX: string = 'capsule_';

export function assertCollectionName(name: string): void {
  if (!COLLECTION_NAME_RE.test(name)) {
    throw new Error(`集合名非法（需匹配 ${COLLECTION_NAME_RE.source}）: ${name}`);
  }
  if (name.startsWith(RESERVED_PREFIX)) {
    throw new Error(`集合名前缀 ${RESERVED_PREFIX} 为容器保留: ${name}`);
  }
}

export function assertAppId(appId: string): void {
  if (!APP_ID_RE.test(appId)) {
    throw new Error(`appId 非法（需匹配 ${APP_ID_RE.source}）: ${appId}`);
  }
}

/**
 * 建表语句。只在初始化时跑一次，之后不再有 DDL。
 *
 * ## 为什么是一张表而不是每个集合一张表
 *
 * 初版按 ARCHITECTURE.md §3.3 的设想做成"每个 collection 一张表"，表名
 * `{appId}__{collection}`。改成单表有三个理由：
 *
 *  1. **完全没有动态 DDL**。原方案要在首次 insert 时 CREATE TABLE，还要缓存
 *     "哪些表已存在"；单表把这些状态全部消掉。
 *  2. **和现有的 .capsule 格式对齐**。桌面版 Capsule 的 doc_records 就是
 *     `(collection, _id, data_json)` 复合主键一张表 —— 这是被真实数据验证过的
 *     设计，且导入 .capsule 时可以直接搬行。
 *  3. **集合可枚举**。`SELECT DISTINCT collection` 就能列出全部集合；分表方案
 *     得去查 sqlite_master。
 *
 * 代价是所有集合共享一张表，所以 (app_id, collection) 上的索引是必须的 ——
 * 否则任何一次查询都会扫到别的应用的数据。
 */
export const SCHEMA_SQL: string[] = [
  `CREATE TABLE IF NOT EXISTS ${DOC_RECORDS} (` +
  `app_id TEXT NOT NULL, ` +
  `collection TEXT NOT NULL, ` +
  `_id TEXT NOT NULL, ` +
  `_created_at TEXT NOT NULL, ` +
  `_updated_at TEXT NOT NULL, ` +
  `_deleted INTEGER NOT NULL DEFAULT 0, ` +
  `data_json TEXT NOT NULL, ` +
  `PRIMARY KEY (app_id, collection, _id))`,

  // 每次查询都会带 app_id + collection 两个条件，这个索引决定一切
  `CREATE INDEX IF NOT EXISTS idx_doc_scope ON ${DOC_RECORDS} (app_id, collection)`,

  // 软删除过滤几乎出现在每条查询里，把它并进索引让过滤不产生额外回表
  `CREATE INDEX IF NOT EXISTS idx_doc_scope_live ON ${DOC_RECORDS} (app_id, collection, _deleted)`,

  /*
   * 资产元数据。二进制在文件系统里。
   *
   * `_updated_at` / `_deleted` 是**为同步加的**（2026-10-08），原来只有硬删。
   * 少了它们，"本机删掉一张图 → 云端还在 → 下次同步又下回来"，
   * 用户看到的是"删掉的东西自己回来了" —— 最像数据损坏的一类 bug。
   *
   * 老库靠 `ensureSchema` 里的 `PRAGMA table_info` 迁移补上，见那儿。
   */
  `CREATE TABLE IF NOT EXISTS ${ASSETS_TABLE} (` +
  `app_id TEXT NOT NULL, ` +
  `_id TEXT NOT NULL, ` +
  `belongs_to TEXT, ` +
  `mime TEXT NOT NULL, ` +
  `bytes INTEGER NOT NULL DEFAULT 0, ` +
  `created_at TEXT NOT NULL, ` +
  `_updated_at TEXT NOT NULL DEFAULT '', ` +
  `_deleted INTEGER NOT NULL DEFAULT 0, ` +
  `PRIMARY KEY (app_id, _id))`,

  `CREATE INDEX IF NOT EXISTS idx_asset_belongs ON ${ASSETS_TABLE} (app_id, belongs_to)`,

  /*
   * 应用声明的权限。
   *
   * ## 这张表不是"记录"，是**执行依据**
   *
   * `.capsule` 文件里本来就有一张 `app_permissions(permission, reason)`，
   * 那是**应用声明**它要什么。容器这边要存的是**宿主打算给它什么** ——
   * 两者可能不同（用户拒绝过、或者容器根本提供不了这项能力）。
   *
   * 存下来之后真正起作用的地方是 **CSP**：`network` 没给，页面响应里就
   * 没有 `connect-src`，应用在浏览器层面发不出网络请求。不是"约定你别联网"。
   *
   * `granted` 和 `asked_at` 分开是因为"声明了但还没问过用户"和
   * "问过、用户拒绝了"是两种不同状态，界面上要区别对待。
   */
  `CREATE TABLE IF NOT EXISTS lian_permissions (` +
  `app_id TEXT NOT NULL, ` +
  `permission TEXT NOT NULL, ` +
  `reason TEXT NOT NULL DEFAULT '', ` +
  `granted INTEGER NOT NULL DEFAULT 0, ` +
  `asked_at TEXT, ` +
  `PRIMARY KEY (app_id, permission))`
];

export class RdbManager {
  private store: relationalStore.RdbStore | null = null;
  private schemaReady: boolean = false;

  async init(context: common.Context): Promise<void> {
    const config: relationalStore.StoreConfig = {
      name: DB_NAME,
      securityLevel: relationalStore.SecurityLevel.S1
    };
    this.store = await relationalStore.getRdbStore(context, config);
    await this.ensureSchema();
    hilog.info(0x0000, TAG, 'RDB 就绪: %{public}s', DB_NAME);
  }

  require(): relationalStore.RdbStore {
    if (this.store === null) {
      throw new Error('RdbManager 尚未初始化');
    }
    return this.store;
  }

  /** 幂等建表。因为不再有动态 DDL，整个进程只需要跑这一次。 */
  async ensureSchema(): Promise<void> {
    if (this.schemaReady) {
      return;
    }
    const store: relationalStore.RdbStore = this.require();
    for (let i = 0; i < SCHEMA_SQL.length; i++) {
      await store.executeSql(SCHEMA_SQL[i]);
    }
    await this.migrateAssets(store);
    this.schemaReady = true;
  }

  /**
   * 给已存在的 `lian_assets` 补上同步要用的两列。
   *
   * ## 为什么必须有这一段
   *
   * 上面的 `SCHEMA_SQL` 是 `CREATE TABLE IF NOT EXISTS` —— **对已经存在的表
   * 什么都不做**，新加的两列不会出现。这台设备上已经有一个建好的库了，
   * 少了迁移，`readAssets` 会去读两个不存在的列，同步一跑就报错。
   *
   * ## 为什么查 `PRAGMA table_info` 而不是 try/catch ALTER
   *
   * 直接 `ALTER TABLE ADD COLUMN` 撞上已有的列会抛，用 catch 吞掉看着更短 ——
   * 但那会把"列已经在了"和"ALTER 因为别的原因失败了"混成一件事。后者是真问题
   * （磁盘满、库损坏），被吞掉之后会在很久以后以"同步莫名少数据"的形式出现。
   * 查一次列名是明确的。
   *
   * 注意 `schemaReady` 只是**进程内存标志**，不是版本号 —— 它挡的是同一次
   * 启动内重复调用，跨启动的迁移得靠这里自己判断。
   */
  private async migrateAssets(store: relationalStore.RdbStore): Promise<void> {
    const cols: Set<string> = new Set<string>();
    const rs: relationalStore.ResultSet = store.querySqlSync(`PRAGMA table_info(${ASSETS_TABLE})`);
    try {
      while (rs.goToNextRow()) {
        cols.add(rs.getString(rs.getColumnIndex('name')));
      }
    } finally {
      rs.close();
    }

    if (!cols.has('_updated_at')) {
      await store.executeSql(
        `ALTER TABLE ${ASSETS_TABLE} ADD COLUMN _updated_at TEXT NOT NULL DEFAULT ''`);
      hilog.info(0x0000, TAG, '已迁移：%{public}s 加上 _updated_at', ASSETS_TABLE);
    }
    if (!cols.has('_deleted')) {
      await store.executeSql(
        `ALTER TABLE ${ASSETS_TABLE} ADD COLUMN _deleted INTEGER NOT NULL DEFAULT 0`);
      hilog.info(0x0000, TAG, '已迁移：%{public}s 加上 _deleted', ASSETS_TABLE);
    }
  }

  /** 校验一次集合名，让非法名字在进 SQL 之前就被挡下。 */
  checkCollection(collection: string): void {
    assertCollectionName(collection);
  }
}
