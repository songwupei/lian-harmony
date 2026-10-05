import { relationalStore } from '@kit.ArkData';
import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppRegistry } from './AppRegistry';
import { LocalStorageApi } from '../bridge/LocalStorageApi';

const TAG: string = 'CapsuleImporter';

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

  constructor(context: common.Context, registry: AppRegistry, localStore: LocalStorageApi) {
    this.context = context;
    this.registry = registry;
    this.localStore = localStore;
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

  /**
   * 导入随包的示例 .capsule。
   *
   * 每次都跑，靠 appId 稳定（由应用名派生）来保证幂等 —— 重复导入会覆盖
   * 代码、重放 doc_storage 到 localStorage。对示例应用来说这是期望行为
   * （它们的数据本来就是种子数据），所以不需要额外的"已导入"标记。
   */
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
        fs.writeSync(f.fd, ab);
      } finally {
        fs.closeSync(f);
      }
      return await this.importStaged(scratch, displayGuess, `随包示例 ${name}`);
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
    const fileName: string = capsulePath.substring(capsulePath.lastIndexOf('/') + 1);
    const displayGuess: string = fileName.replace(/\.capsule$/i, '');
    let scratch: string = '';
    try {
      scratch = await this.stageToScratch(displayGuess);
      await fs.copyFile(capsulePath, scratch);
      return await this.importStaged(scratch, displayGuess, fileName);
    } catch (err) {
      hilog.error(0x0000, TAG, '导入失败 %{public}s: %{public}s', fileName, JSON.stringify(err));
      return { ok: false, appId: '', name: displayGuess,
        message: `导入失败：${err instanceof Error ? err.message : JSON.stringify(err)}` };
    } finally {
      this.cleanupScratch(scratch);
    }
  }

  /**
   * 把源文件搬到 databaseDir 下的临时目录。
   *
   * `getRdbStore` 的 customDir 只能相对 databaseDir，够不到 filesDir，
   * 所以无论来源是哪，都得先把字节放到它看得见的地方。
   */
  private async stageToScratch(label: string): Promise<string> {
    const scratchDir: string = `${this.context.databaseDir}/${SCRATCH_DIR}`;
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
    sourceLabel: string): Promise<ImportOutcome> {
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

      // 4. .capsule 里没有 id 字段，用应用名派生一个稳定的。
      //    同一个应用反复导入会得到同一个 id，数据不会分裂成两份。
      const appId: string = `capsule.app-${shortHash(name)}`;

      // 5. 落地：代码进 apps/，元数据进 manifest.json
      const dir: string = this.registry.appDirOf(appId);
      if (!fs.accessSync(dir)) {
        fs.mkdirSync(dir, true);
      }
      this.writeText(`${dir}/index.html`, html);
      this.writeText(`${dir}/manifest.json`, JSON.stringify({
        appId: appId,
        name: name,
        version: version,
        entry: 'index.html',
        description: `从 .capsule 导入（来源 ${sourceLabel}）`
      }, null, 2));

      // 6. doc_storage → localStorage 镜像。键是一对一搬的。
      let seeded: number = 0;
      const keys: string[] = Array.from(storage.keys());
      for (let i = 0; i < keys.length; i++) {
        const r: string = await this.localStore.set(appId,
          JSON.stringify({ key: keys[i], value: storage.get(keys[i]) }));
        // 这里不检查 r 的 ok —— 单个键失败不该让整个导入失败，
        // 应用至少能以"这部分数据是默认值"的状态跑起来
        if (r.indexOf('"ok":true') >= 0) {
          seeded++;
        }
      }

      hilog.info(0x0000, TAG, '已导入 %{public}s → %{public}s (%{public}d 个存储键)',
        sourceLabel, appId, seeded);
      return { ok: true, appId: appId, name: name,
        message: `已导入「${name}」v${version}，带 ${seeded} 条数据` };
    } catch (err) {
      hilog.error(0x0000, TAG, '导入失败 %{public}s: %{public}s',
        sourceLabel, JSON.stringify(err));
      return { ok: false, appId: '', name: displayGuess,
        message: `导入失败：${err instanceof Error ? err.message : JSON.stringify(err)}` };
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

  private writeText(path: string, text: string): void {
    const f = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, text);
    } finally {
      fs.closeSync(f);
    }
  }
}
