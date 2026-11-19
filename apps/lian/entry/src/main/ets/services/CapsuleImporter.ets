import { relationalStore } from '@kit.ArkData';
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppFormat, AppManifest, AppRegistry } from './AppRegistry';
import { LocalStorageApi } from '../bridge/LocalStorageApi';
import { ASSETS_TABLE, DOC_RECORDS, RdbManager, assertCollectionName, rdbRootOf } from '../db/RdbManager';
import { WriteBatcher } from '../db/WriteBatcher';
import { nowIso } from '../bridge/IdGen';
import { copyInto, explainFsError } from './FileAccess';
import { contentHash } from './CodeIdentity';

const TAG: string = 'CapsuleImporter';

/** 随包的资产。`filename` 来自 `.capsule`，`bytes` 是 BLOB 原文 */
interface BundleAsset {
  filename: string;
  mime: string;
  bytes: Uint8Array;
}

/**
 * `.capsule` 里的一条结构化记录（`doc_records` 表的一行）。
 *
 * 桌面版的表是 `(collection, _id, data_json)` 复合主键 —— 和容器 RDB 里
 * `doc_records` 的前三列一一对应（RdbManager 的表就是照它设计的，
 * 注释原话「导入 .capsule 时可以直接搬行」）。
 */
interface CapsuleRecord {
  collection: string;
  id: string;
  dataJson: string;
}

/**
 * 首页卡片上的那句话：这个 `.capsule` 带了多少东西。
 *
 * 只报**非零**的部分 —— "带 0 项存档、4 条记录" 里的零头是噪音。
 * 两样都没有就不提，回到只指代格式的「Capsule 应用」。
 */
function describeBundle(storageKeys: number, recordCount: number): string {
  const parts: string[] = [];
  if (storageKeys > 0) {
    parts.push(`${storageKeys} 项存档`);
  }
  if (recordCount > 0) {
    parts.push(`${recordCount} 条记录`);
  }
  return parts.length > 0 ? `带 ${parts.join('、')}` : 'Capsule 应用';
}

/**
 * 从文件名派生一个**稳定**的 assetId。
 *
 * 不稳定的话，每次导入同一张图都会得到新 id，`lian_assets` 里就会越积越多
 * 重复行，而磁盘上留着一堆再也没人引用的文件。用文件名做哈希，同一个
 * `.capsule` 导多少次都是同一个 id。
 *
 * 扩展名要保留 —— `lian://` 路由靠后缀推 MIME（见 SchemeRouter）。
 */
function bundleAssetId(filename: string): string {
  let h: number = 5381;
  for (let i = 0; i < filename.length; i++) {
    h = ((h * 33) ^ filename.charCodeAt(i)) >>> 0;
  }
  const dot: number = filename.lastIndexOf('.');
  const ext: string = dot > 0 ? filename.substring(dot + 1).toLowerCase() : '';
  return `asset_bundle_${h.toString(36)}${ext.length > 0 ? '.' + ext : ''}`;
}

/** 用户把 .capsule 放这里，容器从这里导入。 */
export const IMPORT_DIR: string = 'import';

/**
 * 随包分发的示例 .capsule，放在 resources/rawfile/samples/ 下。
 *
 * 为什么需要这条路：`hdc` 以 shell 身份运行，能读应用沙箱但**不能写**，
 * 所以调试期没法把 .capsule 直接推进 `filesDir/import/`。而 `rawfile` 是
 * 随 HAP 打进去的，容器能直接读。这两条来源合起来，导入路径在任何环境下
 * 都可验证，不需要先解决"怎么把文件弄进沙箱"。
 */
export const RAW_SAMPLE_DIR: string = 'samples';

/** 打开外部 .capsule 时用的相对子目录（相对 context.databaseDir）。 */
const SCRATCH_DIR: string = 'import-scratch';

export interface ImportOutcome {
  ok: boolean;
  appId: string;
  name: string;
  message: string;
}

/**
 * djb2 哈希，取 8 位十六进制。
 *
 * 用来给导入的应用生成稳定的 appId。不用加密哈希：这里只需要"同一个名字
 * 永远得到同一个 id"，不需要抗碰撞（撞了也只是两个不同名的应用共用数据，
 * 而且 .capsule 里本来就没有 id 字段，无从谈起更强的标识）。
 * 自己实现是为了避开 TextEncoder 那类接口名在不同 API 版本上的差异。
 */
function shortHash(s: string): string {
  let h: number = 5381;
  for (let i = 0; i < s.length; i++) {
    h = ((h * 33) ^ s.charCodeAt(i)) >>> 0;
  }
  return h.toString(16).padStart(8, '0');
}

/** 把任意文件名收敛成安全的文件名片段（只保留小写字母、数字、连字符）。 */
function safeSegment(name: string): string {
  let out: string = '';
  const lower: string = name.toLowerCase();
  for (let i = 0; i < lower.length; i++) {
    const c: string = lower.charAt(i);
    if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c === '-' || c === '_') {
      out += c;
    } else if (c === '.' || c === ' ') {
      out += '-';
    }
  }
  return out;
}

/**
 * 导入 `.capsule`（桌面版 Capsule 的文档/应用格式）。
 *
 * 它本身是一个 SQLite 数据库，里面装着：
 *   app_ui.html      —— 单文件应用的全部代码（唯一 is_active=1 的那行）
 *   app_meta         —— app_name / app_version 等元数据
 *   doc_storage      —— 应用的 localStorage 内容（key → value）
 *   doc_records      —— 结构化数据（当前用不到，格式和奁的新模型一致）
 *
 * **映射关系是直接对上的**：电梯小司机的 `STORAGE_KEY = 'elevator_game_v2'`
 * 和 doc_storage 里的键一模一样，所以 doc_storage → localStorage 是一对一搬运，
 * 不需要任何转换规则。
 *
 * 导入之后，这个应用就是奁的普通应用了：代码进 filesDir/apps/，数据进 RDB
 * 的 capsule_localstorage。它自己完全不知道被搬过家。
 */
export class CapsuleImporter {
  private context: common.Context;
  private registry: AppRegistry;
  private localStore: LocalStorageApi;
  private db: RdbManager;
  private batcher: WriteBatcher;

  constructor(context: common.Context, registry: AppRegistry, localStore: LocalStorageApi,
    db: RdbManager, batcher: WriteBatcher) {
    this.context = context;
    this.registry = registry;
    this.localStore = localStore;
    this.db = db;
    this.batcher = batcher;
  }

  /** 导入所有待处理的 .capsule：先是用户放进 import/ 的，再是随包的示例。 */
  async importPending(): Promise<ImportOutcome[]> {
    const results: ImportOutcome[] = [];
    const dir: string = `${this.context.filesDir}/${IMPORT_DIR}`;
    if (fs.accessSync(dir)) {
      const names: string[] = fs.listFileSync(dir);
      for (let i = 0; i < names.length; i++) {
        if (names[i].toLowerCase().endsWith('.capsule')) {
          results.push(await this.importFile(`${dir}/${names[i]}`));
        }
      }
    }
    results.push(...(await this.importBundledSamples()));
    return results;
  }

  /** 导入随包的示例 .capsule。首次装代码 + 灌数据，之后只按版本更新代码。 */
  private async importBundledSamples(): Promise<ImportOutcome[]> {
    const results: ImportOutcome[] = [];
    try {
      const names: string[] = await this.context.resourceManager
        .getRawFileList(RAW_SAMPLE_DIR);
      for (let i = 0; i < names.length; i++) {
        if (!names[i].toLowerCase().endsWith('.capsule')) {
          continue;
        }
        results.push(await this.importRawSample(names[i]));
      }
    } catch (err) {
      // 没有 samples/ 目录是常态，不算错误
      hilog.debug(0x0000, TAG, '没有随包示例: %{public}s', JSON.stringify(err));
    }
    return results;
  }

  private async importRawSample(name: string): Promise<ImportOutcome> {
    const displayGuess: string = name.replace(/\.capsule$/i, '');
    let scratch: string = '';
    try {
      const bytes: Uint8Array = await this.context.resourceManager
        .getRawFileContent(`${RAW_SAMPLE_DIR}/${name}`);
      scratch = await this.stageToScratch(displayGuess);
      // rawfile 读出来是 Uint8Array，写文件要 ArrayBuffer；按 byteOffset 精确切
      const ab: ArrayBuffer = bytes.buffer.slice(
        bytes.byteOffset, bytes.byteOffset + bytes.byteLength);
      const f = fs.openSync(scratch,
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        const written: number = fs.writeSync(f.fd, ab);
        hilog.info(0x0000, TAG,
          '写临时库: rawfile %{public}d 字节 → 写入 %{public}d → 落盘 %{public}d',
          bytes.byteLength, written, fs.statSync(scratch).size);
      } finally {
        fs.closeSync(f);
      }
      hilog.info(0x0000, TAG,
        '路径: filesDir=%{public}s | databaseDir=%{public}s | scratch=%{public}s',
        this.context.filesDir, this.context.databaseDir, scratch);
      return await this.importStaged(scratch, displayGuess, `随包示例 ${name}`, true);
    } catch (err) {
      hilog.error(0x0000, TAG, '导入随包示例失败 %{public}s: %{public}s',
        name, JSON.stringify(err));
      return { ok: false, appId: '', name: displayGuess,
        message: `随包示例 ${name} 导入失败：` +
          (err instanceof Error ? err.message : JSON.stringify(err)) };
    } finally {
      this.cleanupScratch(scratch);
    }
  }

  async importFile(capsulePath: string): Promise<ImportOutcome> {
    const fileName: string = capsulePath.substring(capsulePath.lastIndexOf('/') + 1).split('?')[0];
    const displayGuess: string = fileName.replace(/\.capsule$/i, '');
    let scratch: string = '';
    try {
      scratch = await this.stageToScratch(displayGuess);
      // 不用 fs.copyFile —— 来源可能是选择器给的 URI（file://docs/...），
      // copyFile 是否接受 URI 取决于版本；open+read+write 在所有情况下都成立
      copyInto(capsulePath, scratch);
      return await this.importStaged(scratch, displayGuess, fileName, false);
    } catch (err) {
      hilog.error(0x0000, TAG, '导入失败 %{public}s: %{public}s', fileName, JSON.stringify(err));
      return { ok: false, appId: '', name: displayGuess,
        message: `打不开「${fileName}」：${explainFsError(err)}` };
    } finally {
      this.cleanupScratch(scratch);
    }
  }

  // `rdbRoot()` 已提取到 `db/RdbManager.rdbRootOf()` —— 导出器也要用它，
  // 而"RDB 把库文件放哪"本来就该由管 RDB 的那一层回答。

  /**
   * 把源文件搬到 RDB 看得见的目录。
   *
   * `getRdbStore` 只能按 `databaseDir + customDir + name` 定位，够不到
   * filesDir，所以无论来源是哪，都得先把字节放到它够得着的地方。
   */
  private async stageToScratch(label: string): Promise<string> {
    const scratchDir: string = `${rdbRootOf(this.context)}/${SCRATCH_DIR}`;
    if (!fs.accessSync(scratchDir)) {
      fs.mkdirSync(scratchDir, true);
    }
    return `${scratchDir}/${safeSegment(label)}-${Date.now().toString(36)}.db`;
  }

  private cleanupScratch(scratch: string): void {
    if (scratch.length === 0 || !fs.accessSync(scratch)) {
      return;
    }
    try {
      fs.unlinkSync(scratch);
    } catch (err) {
      hilog.warn(0x0000, TAG, '删除临时文件失败: %{public}s', JSON.stringify(err));
    }
  }

  /** 打开已经放到 scratch 里的 .capsule，读出来并落地。 */
  private async importStaged(scratch: string, displayGuess: string,
    sourceLabel: string, isSample: boolean): Promise<ImportOutcome> {
    let store: relationalStore.RdbStore | null = null;
    try {
      /**
       * 打开这个临时副本。
       *
       * 不用 `isReadOnly: true` —— 试过，报 14800030（Unable to open the
       * database file）。SQLite 即便只读打开也可能要建 WAL/journal 文件，
       * 只读标志下建不了就整个打不开。文件是我们自己复制出来的临时副本，
       * 本来就只读不写，不需要靠这个标志来保护源文件。
       */
      const scratchName: string = scratch.substring(scratch.lastIndexOf('/') + 1);
      const config: relationalStore.StoreConfig = {
        name: scratchName,
        customDir: SCRATCH_DIR,
        securityLevel: relationalStore.SecurityLevel.S1
      };
      hilog.info(0x0000, TAG, '打开临时库: %{public}s (customDir=%{public}s, %{public}d 字节)',
        scratchName, SCRATCH_DIR, fs.statSync(scratch).size);
      store = await relationalStore.getRdbStore(this.context, config);

      // 诊断：RDB 打开之后，它眼里这个库有哪些表？
      // 如果看到 testschema/doc_records 之类我们自己的表，就说明它开的不是
      // 那个 .capsule，而是在别处新建了一个空库 —— 这比任何路径推断都直接。
      const tables: string[] = await this.listTables(store);
      hilog.info(0x0000, TAG, 'RDB 打开后看到的表: [%{public}s]', tables.join(', '));

      // 3. 读三张表
      const meta: Map<string, string> = await this.readKeyValue(store, 'app_meta');
      const name: string = meta.get('app_name') ?? displayGuess;
      const version: string = meta.get('app_version') ?? '1.0.0';
      const html: string = await this.readActiveUi(store);
      if (html.length === 0) {
        return { ok: false, appId: '', name: name,
          message: '这个 .capsule 里没有可用的界面（app_ui 没有 is_active=1 的行）' };
      }
      const storage: Map<string, string> = await this.readKeyValue(store, 'doc_storage');
      const records: CapsuleRecord[] = await this.readCapsuleRecords(store);

      // 4. .capsule 里没有 id 字段，用应用名派生一个稳定的。
      //    同一个应用反复导入会得到同一个 id，数据不会分裂成两份。
      const appId: string = `capsule.app-${shortHash(name)}`;

      // 5. 落地：代码进 apps/，元数据进 manifest.json
      const dir: string = this.registry.appDirOf(appId);
      // 这一行决定了后面要不要灌数据 —— 必须在写 manifest 之前判断
      const isFirstImport: boolean = !fs.accessSync(`${dir}/manifest.json`);
      /*
       * 上一份 manifest。新包里没声明 `update_url` 时把旧地址继承下来 ——
       * 作者某次打包忘了带 `--update-url`，不能让这个应用从此再也检查不了更新。
       */
      const previous: AppManifest | null = this.registry.readManifest(appId);
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir, true);
      }
      this.writeText(`${dir}/index.html`, html);
      this.writeText(`${dir}/manifest.json`, JSON.stringify({
        appId: appId,
        name: name,
        version: version,
        entry: 'index.html',
        // 描述会显示在首页卡片上，保持短 —— 来源信息对用户没什么意义
        description: describeBundle(storage.size, records.length),
        format: AppFormat.CAPSULE,
        importedAt: nowIso(),
        /*
         * 上面那个 `version` 是**作者声明的**，这里这个是**算出来的**。
         *
         * 同步判断"这份代码变没变"用这个，不用版本号 —— 作者重新打包却忘了
         * 升版本号的话，版本号那条路会把新代码永远挡在云端之外（相册那个
         * 示例就这么中过一次，内容从 7460 字节变成 8026，版本还是 1.0.0）。
         */
        contentHash: contentHash(html),
        /* 自升级源。新包没带就沿用旧的（见上面 previous 那段）。 */
        updateUrl: meta.get('update_url') ??
          (previous !== null ? previous.updateUrl : ''),
        /*
         * 来源。RetiredSamples 只清 `sample`/空串（老目录），
         * 用户自己导入的同名应用（比如电梯游戏）不会被当成测试数据清掉。
         */
        origin: isSample ? 'sample' : 'user'
      }, null, 2));

      /*
       * 6. doc_storage → localStorage 镜像。**只在首次导入时灌。**
       *
       * 这里踩过一个坑，值得写清楚：`doc_storage` 是**应用已经保存的数据**，
       * 不是"种子"。最初的实现每次启动都把它重灌一遍，结果是用户玩了半天
       * 电梯游戏、接送了新人、分数变了，下次打开全部回到导入那一刻的存档
       * —— 而且完全看不出是哪一层出的问题，因为写入本身是好的。
       *
       * 现在按文档 §7.1 的"代码与数据分离"来：代码随版本更新（重铺 apps/），
       * 数据只在应用第一次出现时灌入，之后归应用自己管。重铺代码不会碰数据，
       * 这条原则在 AppRegistry.seedBuiltins 里也验证过了。
       */
      /*
       * 5.5 随包的资产。
       *
       * **不受 `isFirstImport` 约束** —— 见 importBundleAssets 里那段：
       * 字节随应用版本走（每次重铺），行只在不存在时插。
       */
      const assetCount: number = await this.importBundleAssets(appId, store);
      /*
       * 5.6 随包的结构化记录（`doc_records`）→ RDB 的集合同名表。
       *
       * 和资产同一条约定：行只在不存在时插（importBundleRecords 里那段）。
       * 之前这一步是缺的 —— 导出路径写记录（CapsuleExporter）、导入路径
       * 不读，结果是带记录的 `.capsule`（桌面版 Capsule 的演示应用、
       * 从别的设备导出的应用）导进来数据全丢。
       */
      const recordCount: number = await this.importBundleRecords(appId, records);

      let seeded: number = 0;
      if (isFirstImport) {
        const keys: string[] = Array.from(storage.keys());
        for (let i = 0; i < keys.length; i++) {
          const r: string = await this.localStore.set(appId,
            JSON.stringify({ key: keys[i], value: storage.get(keys[i]) }));
          // 单个键失败不该让整个导入失败 —— 应用至少能以"这部分是默认值"跑起来
          if (r.indexOf('"ok":true') >= 0) {
            seeded++;
          }
        }
        hilog.info(0x0000, TAG,
          '首次导入 %{public}s → %{public}s（存储键 %{public}d 个，资产 %{public}d 张，记录 %{public}d 条）',
          sourceLabel, appId, seeded, assetCount, recordCount);
      } else {
        hilog.info(0x0000, TAG,
          '更新已有应用 %{public}s → %{public}s (保留用户数据，记录 %{public}d 条)',
          sourceLabel, appId, recordCount);
      }
      const carried: string = describeBundle(seeded, recordCount);
      return { ok: true, appId: appId, name: name,
        message: isFirstImport
          ? `已导入「${name}」v${version}${carried === 'Capsule 应用' ? '' : '，' + carried}`
          : `已更新「${name}」v${version}，数据保留` };
    } catch (err) {
      // 走到这里说明文件已经复制进来了，失败在解析阶段 —— 所以措辞是
      // "读不懂"而不是"打不开"，两者要排查的方向完全不同
      hilog.error(0x0000, TAG, '导入失败 %{public}s: %{public}s',
        sourceLabel, JSON.stringify(err));
      return { ok: false, appId: '', name: displayGuess,
        message: `读不懂「${sourceLabel}」：${explainFsError(err)}` };
    } finally {
      // 只关数据库；临时文件的清理归调用方（cleanupScratch）——
      // 它们可能失败在打开之前，那时这里根本没有 store 可关
      if (store !== null) {
        try {
          store.close();
        } catch (closeErr) {
          hilog.warn(0x0000, TAG, '关闭临时数据库失败: %{public}s', JSON.stringify(closeErr));
        }
      }
    }
  }

  /** 列出库里的用户表。纯诊断用。 */
  private async listTables(store: relationalStore.RdbStore): Promise<string[]> {
    const out: string[] = [];
    try {
      const rs: relationalStore.ResultSet = await store.querySql(
        `SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name`);
      try {
        while (rs.goToNextRow()) {
          out.push(rs.getString(rs.getColumnIndex('name')));
        }
      } finally {
        rs.close();
      }
    } catch (err) {
      out.push(`查询失败: ${JSON.stringify(err)}`);
    }
    return out;
  }

  /** 读一张 `(key, value)` 形状的表。表不存在时返回空 Map 而不是抛。 */
  private async readKeyValue(store: relationalStore.RdbStore,
    table: string): Promise<Map<string, string>> {
    const out: Map<string, string> = new Map<string, string>();
    try {
      const rs: relationalStore.ResultSet =
        await store.querySql(`SELECT key, value FROM ${table}`);
      try {
        while (rs.goToNextRow()) {
          const k: string = rs.getString(rs.getColumnIndex('key'));
          const v: string = rs.getString(rs.getColumnIndex('value'));
          out.set(k, v);
        }
      } finally {
        rs.close();
      }
    } catch (err) {
      hilog.warn(0x0000, TAG, '表 %{public}s 读不出来（可能不存在）: %{public}s',
        table, JSON.stringify(err));
    }
    return out;
  }

  /**
   * 取唯一 is_active=1 的那行界面 HTML。
   *
   * 表上有 `UNIQUE INDEX ... WHERE is_active = 1` 约束，正常情况下最多一行；
   * 这里仍然只取一行并显式排序，避免将来约束变化时行为不确定。
   */
  private async readActiveUi(store: relationalStore.RdbStore): Promise<string> {
    const rs: relationalStore.ResultSet = await store.querySql(
      `SELECT html FROM app_ui WHERE is_active = 1 ORDER BY version DESC LIMIT 1`);
    try {
      if (rs.goToNextRow()) {
        return rs.getString(rs.getColumnIndex('html'));
      }
      return '';
    } finally {
      rs.close();
    }
  }

  /**
   * 读随包的资产（`app_assets`）。
   *
   * **老 `.capsule` 没有这张表** —— 那是正常的，不是错误，所以这里吞掉。
   * 表在 DDL 里一直有，但 `pack-capsule.mjs` 直到 2026-10-08 才会往里插数据。
   */
  private async readBundleAssets(
    store: relationalStore.RdbStore): Promise<BundleAsset[]> {
    const out: BundleAsset[] = [];
    try {
      const rs: relationalStore.ResultSet = await store.querySql(
        `SELECT filename, mime_type, data FROM app_assets ORDER BY id`);
      try {
        while (rs.goToNextRow()) {
          const blob: Uint8Array = rs.getBlob(rs.getColumnIndex('data'));
          out.push({
            filename: rs.getString(rs.getColumnIndex('filename')),
            mime: rs.getString(rs.getColumnIndex('mime_type')),
            bytes: blob
          } as BundleAsset);
        }
      } finally {
        rs.close();
      }
    } catch (err) {
      hilog.info(0x0000, TAG, '这个 .capsule 没有 app_assets（老格式，正常）');
    }
    return out;
  }

  /**
   * 把随包的资产铺到运行时的位置。
   *
   * ## 文件每次都铺，行只在不存在时插
   *
   * 资产分两半：**字节在文件系统上**（`filesDir/assets/<appId>/`），
   * **元数据在 `lian_assets` 里**。少了任何一半，应用都读不到它。
   *
   * 字节属于"代码"那一侧 —— 它随应用版本走，所以每次导入都重铺（应用更新
   * 带来新图片时能生效）。
   *
   * 行**只在不存在时插**（`INSERT OR IGNORE`）。用 INSERT 的话，重导会把用户
   * 已经删掉的那条记录复活；用 UPDATE 的话，会把删除标记抹掉。两条都不对。
   */
  /**
   * 读 `.capsule` 的 `doc_records` 表。
   *
   * 表不存在（老 `.capsule` 没有这张表、或空库）时返回空数组而不是抛 ——
   * 和 `readKeyValue` 同一条约定：缺一张表是常态，不是错误。
   */
  private async readCapsuleRecords(store: relationalStore.RdbStore): Promise<CapsuleRecord[]> {
    const out: CapsuleRecord[] = [];
    try {
      const rs: relationalStore.ResultSet =
        await store.querySql(`SELECT collection, _id, data_json FROM ${DOC_RECORDS}`);
      try {
        while (rs.goToNextRow()) {
          out.push({
            collection: rs.getString(rs.getColumnIndex('collection')),
            id: rs.getString(rs.getColumnIndex('_id')),
            dataJson: rs.getString(rs.getColumnIndex('data_json'))
          });
        }
      } finally {
        rs.close();
      }
    } catch (err) {
      hilog.debug(0x0000, TAG, '读 doc_records 失败（可能没有这张表）: %{public}s',
        JSON.stringify(err));
    }
    return out;
  }

  /**
   * 把 `.capsule` 的结构化记录搬进 RDB 的集合。
   *
   * ## 行只在不存在时插（`INSERT OR IGNORE`）
   *
   * 和资产同一条约定，理由也一样：记录**属于应用**。应用删掉一条（软删除
   * 留墓碑）之后，下一次重导不能把它复活，也不能把墓碑抹掉。`_id` 是
   * 记录自己的，所以"不存在"是按 `(appId, collection, _id)` 判断 ——
   * 应用自己新建的记录用新 id，不会和随包的撞。
   *
   * `_created_at` / `_updated_at` 用**导入时刻**：`.capsule` 的表只有
   * `(collection, _id, data_json)` 三列，没有时间列可搬（记录自己的 JSON
   * 里可能带着它自己的时间字段，那是应用的数据，原样进 `data_json`）。
   *
   * ## 集合名要过校验
   *
   * 和 `CollectionApi.checkCollection` 同一套规则 —— 桌面版导出时若带了
   * 非法名（或保留前缀），跳过这一条并记警告，不让整个导入失败：
   * 一条奇怪的记录不值得让用户丢一个应用。
   */
  private async importBundleRecords(appId: string,
    records: CapsuleRecord[]): Promise<number> {
    if (records.length === 0) {
      return 0;
    }
    const now: string = nowIso();
    let imported: number = 0;
    for (let i = 0; i < records.length; i++) {
      const r: CapsuleRecord = records[i];
      try {
        assertCollectionName(r.collection);
      } catch (err) {
        hilog.warn(0x0000, TAG, '跳过非法集合名的记录: %{public}s / %{public}s',
          r.collection, r.id);
        continue;
      }
      await this.batcher.submit(
        `INSERT OR IGNORE INTO ${DOC_RECORDS} ` +
        `(app_id, collection, _id, _created_at, _updated_at, _deleted, data_json) ` +
        `VALUES (?, ?, ?, ?, ?, 0, ?)`,
        [appId, r.collection, r.id, now, now, r.dataJson]);
      imported++;
    }
    await this.batcher.flush();   // 不 flush 的话应用马上打开会读不到
    return imported;
  }

  private async importBundleAssets(appId: string,
    store: relationalStore.RdbStore): Promise<number> {
    const assets: BundleAsset[] = await this.readBundleAssets(store);
    if (assets.length === 0) {
      return 0;
    }
    const dir: string = `${this.context.filesDir}/assets/${appId}`;
    if (!fs.accessSync(dir)) {
      fs.mkdirSync(dir, true);
    }
    const now: string = nowIso();
    for (let i = 0; i < assets.length; i++) {
      const a: BundleAsset = assets[i];
      const id: string = bundleAssetId(a.filename);
      this.writeBytes(`${dir}/${id}`, a.bytes);
      await this.batcher.submit(
        `INSERT OR IGNORE INTO ${ASSETS_TABLE} ` +
        `(app_id, _id, belongs_to, mime, bytes, created_at, _updated_at) ` +
        `VALUES (?, ?, ?, ?, ?, ?, ?)`,
        [appId, id, 'bundle', a.mime, a.bytes.byteLength, now, now]);
    }
    await this.batcher.flush();   // 不 flush 的话应用马上打开会读不到
    return assets.length;
  }

  private writeBytes(path: string, bytes: Uint8Array): void {
    const f = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, bytes.buffer as ArrayBuffer);
    } finally {
      fs.closeSync(f);
    }
  }

  private writeText(path: string, text: string): void {
    const f = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, text);
    } finally {
      fs.closeSync(f);
    }
  }
}
