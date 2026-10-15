import { common } from '@kit.AbilityKit';
import { picker } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { deviceInfo } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppManifest, AppRegistry } from './AppRegistry';
import { LocalStore } from './sync/LocalStore';
import { SyncState, metaTsKey } from './sync/SyncState';
import { Row, MetaEntry, AssetRow, AppSnapshot, MergeResult,
  mergeSnapshot, canonical, parseSnapshot, rowKey, SNAPSHOT_VERSION } from './sync/SyncMerge';
import { readAllText, explainFsError } from './FileAccess';
import { FileExporter, SaveOutcome } from './FileExporter';

const TAG: string = 'DataExport';
const DOMAIN: number = 0x0000;

/* ================= 信封（跨应用标准 v1） =================
 *
 * 这一段里的常量和字段名**所有应用逐字相同** —— 正本在
 * `~/harmony/standerds/BACKUP-FORMAT.md`（仓库副本 `docs/BACKUP-FORMAT.md`）。
 * 换字段名之前先读那份文档的第六节（识别与报错的口径也在那里）。
 */
const MAGIC: string = 'songwupei-backup';
const ENVELOPE: number = 1;
const APP_ID: string = 'lian';
const APP_NAME: string = '奁';
/** payload 的格式 id。**应用自己的事** —— 改数据模型时跟 payloadVersion 一起动 */
const PAYLOAD_KIND: string = 'lian.snapshot';
const PAYLOAD_VERSION: number = 1;

/**
 * 旧信封的标记（≤1.0.4 的 `kind`）。**只读不写** —— 用户网盘里已经躺着
 * 这种文件了，识别要永远留着；新导出的文件一律走上面那个信封。
 */
const LEGACY_KIND: string = 'lian-backup';

export interface ExportOutcome {
  ok: boolean;
  msg: string;
  /** 导出了几个应用 */
  apps: number;
}

export interface ImportOutcome {
  ok: boolean;
  msg: string;
  /** 有几个应用真的动了数据 */
  apps: number;
  /** 写进本机的行数（合并的增量，不是文件里的总数） */
  rows: number;
  /** 落到本机的附件个数 */
  assets: number;
}

/**
 * 一个附件。
 *
 * `data` 是**标准 base64、不带换行**；`mime` / `bytes`（原始字节数）是给导入端
 * 三方核对的（base64 长度 × 3/4 应当等于 bytes，见标准 §5）。
 */
interface BackupAsset {
  id: string;
  mime: string;
  bytes: number;
  data: string;
}

/**
 * 一个应用在 payload 里的样子。
 *
 * `snapshot` 是**网盘同步用的那份规范文本**（`canonical()` 的输出），
 * 不是另起一套格式。这样做的理由：
 *
 *   1. 解析/校验/合并走的是同一批函数（`parseSnapshot` / `mergeSnapshot`），
 *      真机上验过的那条路，不是一条只在这里用的新路；
 *   2. 将来要把备份文件丢进网盘 `data/` 目录，它是能被认出来的。
 *
 * `manifest` / `html` 是**应用本体**（代码）。网盘同步把本体放在另一条路上
 * （apps/<appId>/ 下两个文件），备份文件只有一份，就一起塞进来 ——
 * 换台设备导入时，应用本体和数据一起回去，不用再找原来的 .capsule 文件。
 */
interface BackupApp {
  /** 方便人扫一眼文件里有什么；权威的 id 在 snapshot 里，两边必须一致 */
  appId: string;
  manifest: string;
  html: string;
  snapshot: string;
  assets: BackupAsset[];
}

interface BackupPayload {
  apps: BackupApp[];
}

/** 新信封（标准 §4）。字段含义见那份文档的表格，这里不重复 */
interface Envelope {
  magic: string;
  envelope: number;
  app: string;
  appName: string;
  appVersion: string;
  exportedAt: string;
  device: string;
  payloadKind: string;
  payloadVersion: number;
  payload: BackupPayload;
}

/* ── 旧信封（≤1.0.4）：assets 只有 id/data，没有 appId/mime/bytes ── */
interface LegacyAsset {
  id: string;
  data: string;
}

interface LegacyApp {
  snapshot: string;
  manifest: string;
  html: string;
  assets: LegacyAsset[];
}

/**
 * 读进来的那份文件。**新老两个形状都挂在这一个 interface 上**：
 * 先 parse 一次，再看 `magic` 决定按哪边解释。
 *
 * 为什么不定义两个 interface 再互相换型：ArkTS 里 `as unknown as` 那种写法
 * 编译器不喜欢（`arkts-no-as-unknown`），而 parse 两遍纯属浪费。
 */
interface BackupFile {
  // 新信封
  magic?: string;
  envelope?: number;
  app?: string;
  appName?: string;
  appVersion?: string;
  exportedAt?: string;
  device?: string;
  payloadKind?: string;
  payloadVersion?: number;
  payload?: BackupPayload;
  // 旧信封
  kind?: string;
  apps?: LegacyApp[];
}

/** 导入一个应用的结果（内部用） */
interface AppOutcome {
  ok: boolean;
  rows: number;
  assets: number;
  /** 这次是不是把这个应用的**本体**铺回来了（本机原来没有它） */
  code: boolean;
  note: string;
}

/**
 * 本机数据导出 / 导入 —— **不经过网络**，纯文件。
 *
 * ## 为什么要有它
 *
 * 市场版（`ONLINE = false`）没有网盘同步：换设备、备份、卸载重装以前唯一的
 * 出路是"临时开一次网盘同步"，没有网盘的普通用户等于没有出路。这个模块把
 * 数据搬走的门槛降到"存一个文件"。
 *
 * 自用版也带上它 —— 网盘是**同步**（双向、自动、按记录合并），这里是
 * **备份**（手动、一次性、全量）。两件事不互相替代：网盘账号被回收、
 * 或者只想在换机前留一份离线底，靠的都是这个文件。
 *
 * ## 文件格式按**跨应用标准 v1** 出（2026-10-15 起）
 *
 * 一个应用、一个文件、纯 JSON；信封字段所有应用逐字相同，`payload` 里是
 * 奁自己的东西。**旧文件永远读得进来**（`kind === "lian-backup"`）——
 * 用户网盘里躺着的 1.0.4 备份不能因为升级就作废。见文件头的信封常量，
 * 以及 `~/harmony/standerds/BACKUP-FORMAT.md`。
 *
 * ## 为什么导入是**合并**而不是覆盖
 *
 * 数据和网盘同步走的是同一个合并函数（`mergeSnapshot`）：每条记录带时间戳，
 * 按 (collection, _id) 求并集，时间戳新的赢，删除靠墓碑传播。带来两个性质：
 *
 *   · **幂等** —— 同一份备份导两次，第二次一行都不会多；
 *   · **可中断** —— 导到一半失败不会留下坏数据，重导一次收敛到同一个结果。
 *
 * 覆盖式导入（"清空再灌"）做不到这两条：中断一次就是数据没了。
 *
 * ## 应用本体（代码）只在**本机没有这个应用**时铺
 *
 * 导入的职责是"补回没有的"。本机已有代码时**一个字节都不动** ——
 * 备份可能是旧的，而本机的代码只会在它之后更新，不会被备份更新。
 * （网盘同步那条路有完整的代码版本判定，本机文件优先也是同一个方向。）
 */
export class DataExport {
  private context: common.Context;
  private local: LocalStore;
  private registry: AppRegistry;
  private exporter: FileExporter;

  constructor(context: common.Context, local: LocalStore, registry: AppRegistry,
    exporter: FileExporter) {
    this.context = context;
    this.local = local;
    this.registry = registry;
    this.exporter = exporter;
  }

  /* ================= 导出 ================= */

  /**
   * 把本机全部应用（代码 + 数据 + 附件）写成一个 JSON 文件。
   *
   * 文件名和保存位置由用户在系统面板里定 —— 走 `FileExporter.saveBytes`，
   * 它内部先落暂存目录再问位置（顺序问题在那边的注释里）。
   */
  async exportAll(appVersion: string): Promise<ExportOutcome> {
    try {
      const ids: string[] = this.allAppIds();
      const apps: BackupApp[] = [];
      const b64: util.Base64Helper = new util.Base64Helper();
      let assetCount: number = 0;
      for (let i = 0; i < ids.length; i++) {
        const id: string = ids[i];
        const snap: AppSnapshot = await this.snapshotOf(id);
        const html: string = this.local.readAppFile(id, 'index.html') ?? '';
        const manifest: string = this.local.readAppFile(id, 'manifest.json') ?? '';

        // 附件字节跟着一起走。墓碑不导 —— 文件里留一条"已删除"的字节没有意义
        const bytes: BackupAsset[] = [];
        for (let j = 0; j < snap.assets.length; j++) {
          const a: AssetRow = snap.assets[j];
          if (a.deleted !== 0) {
            continue;
          }
          const data: Uint8Array | null = this.local.readAssetBytes(id, a.id);
          if (data === null) {
            // 有行没字节 —— 网盘那条路上也会跳过这种，是"还没传完"的中间态
            hilog.warn(DOMAIN, TAG, '附件没有字节，跳过：%{public}s/%{public}s', id, a.id);
            continue;
          }
          bytes.push({
            id: a.id,
            mime: a.mime,
            // 标准要求带上原始字节数：导入端拿 base64 长度 ×3/4 跟它对
            bytes: data.length,
            data: b64.encodeToStringSync(data)
          } as BackupAsset);
          assetCount++;
        }

        apps.push({
          appId: id,
          manifest: manifest,
          html: html,
          snapshot: canonical(snap),
          assets: bytes
        } as BackupApp);
      }

      const env: Envelope = {
        magic: MAGIC,
        envelope: ENVELOPE,
        app: APP_ID,
        appName: APP_NAME,
        appVersion: appVersion,
        exportedAt: new Date().toISOString(),
        device: deviceName(),
        payloadKind: PAYLOAD_KIND,
        payloadVersion: PAYLOAD_VERSION,
        payload: { apps: apps } as BackupPayload
      } as Envelope;

      const text: string = JSON.stringify(env);
      const saved: SaveOutcome = await this.exporter.saveBytes(this.fileName(),
        new util.TextEncoder().encodeInto(text));
      if (!saved.saved) {
        return { ok: false, msg: '已取消导出', apps: 0 } as ExportOutcome;
      }
      hilog.info(DOMAIN, TAG, '已导出 %{public}d 个应用（%{public}d 个附件）到 %{public}s',
        apps.length, assetCount, saved.uri);
      return {
        ok: true,
        msg: `已导出 ${apps.length} 个应用（${assetCount} 个附件）`,
        apps: apps.length
      } as ExportOutcome;
    } catch (err) {
      hilog.error(DOMAIN, TAG, '导出失败 %{public}s', JSON.stringify(err));
      return { ok: false, msg: '导出失败：' + explainFsError(err), apps: 0 } as ExportOutcome;
    }
  }

  /* ================= 导入 ================= */

  /** 选一个备份文件并进来。用户取消不算失败（msg 里说明），调用方按 ok 上色 */
  async pickAndImport(): Promise<ImportOutcome> {
    let uris: string[] = [];
    try {
      const opts: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      opts.maxSelectNumber = 1;
      opts.fileSuffixFilters = ['.json'];
      uris = await new picker.DocumentViewPicker(this.context).select(opts);
    } catch (err) {
      hilog.error(DOMAIN, TAG, '打开选择器失败 %{public}s', JSON.stringify(err));
      return { ok: false, msg: '打不开文件选择器', apps: 0, rows: 0, assets: 0 } as ImportOutcome;
    }
    if (uris === undefined || uris === null || uris.length === 0) {
      return { ok: false, msg: '已取消导入', apps: 0, rows: 0, assets: 0 } as ImportOutcome;
    }
    return await this.importUri(uris[0]);
  }

  /**
   * 导入一份备份。
   *
   * **先整体解析、再逐应用落地** —— 解析阶段不碰任何本机数据。一份被改坏的
   * 文件应该停在"读不懂"，而不是导进去一半。
   *
   * 识别顺序照标准 §6：`magic` 是不是自己人 → 是哪个应用 → payload 认不认识；
   * 没有 `magic` 的按旧格式（`kind === "lian-backup"`）读。**每一步的提示语
   * 都要说人话** —— "这是「咿呀毅芽」的备份，请到咿呀毅芽里恢复" 比笼统的
   * "这不是备份文件"有用得多。
   */
  async importUri(uri: string): Promise<ImportOutcome> {
    let text: string = '';
    try {
      // 走 readAllText 而不是 fs.readTextSync —— 选择器给的是 file://docs/... URI
      text = readAllText(uri);
    } catch (err) {
      hilog.error(DOMAIN, TAG, '读备份文件失败 %{public}s', JSON.stringify(err));
      return { ok: false, msg: '读不了这个文件：' + explainFsError(err),
        apps: 0, rows: 0, assets: 0 } as ImportOutcome;
    }

    let raw: BackupFile | null = null;
    try {
      raw = JSON.parse(text) as BackupFile;
    } catch (err) {
      return { ok: false, msg: '这不是备份文件（内容不是 JSON）',
        apps: 0, rows: 0, assets: 0 } as ImportOutcome;
    }
    if (raw === null || typeof raw !== 'object') {
      return { ok: false, msg: '这不是备份文件（顶层不是对象）',
        apps: 0, rows: 0, assets: 0 } as ImportOutcome;
    }

    const magic: string = raw.magic === undefined ? '' : raw.magic;
    let list: BackupApp[] = [];

    if (magic === MAGIC) {
      // ── 新信封：先认领，再认内容 ──
      const who: string = raw.app === undefined ? '' : raw.app;
      const whoName: string = (raw.appName !== undefined && raw.appName.length > 0)
        ? raw.appName : who;
      if (who !== APP_ID) {
        return {
          ok: false,
          msg: who.length > 0 ? `这是「${whoName}」的备份，请到${whoName}里恢复`
            : '这份备份没有写是哪个应用的，本机读不了',
          apps: 0, rows: 0, assets: 0
        } as ImportOutcome;
      }
      const envelope: number = raw.envelope === undefined ? 0 : raw.envelope;
      if (envelope < 1) {
        return { ok: false, msg: '这不是备份文件（缺少信封版本号）',
          apps: 0, rows: 0, assets: 0 } as ImportOutcome;
      }
      if (envelope > ENVELOPE) {
        return { ok: false, msg: `备份文件来自更新版本的奁（信封 v${envelope}），本机读不了`,
          apps: 0, rows: 0, assets: 0 } as ImportOutcome;
      }
      const kind: string = raw.payloadKind === undefined ? '' : raw.payloadKind;
      if (kind !== PAYLOAD_KIND) {
        return { ok: false, msg: `这是奁的备份，但内容格式（${kind}）本机读不了`,
          apps: 0, rows: 0, assets: 0 } as ImportOutcome;
      }
      const pv: number = raw.payloadVersion === undefined ? 0 : raw.payloadVersion;
      if (pv < 1) {
        return { ok: false, msg: '这不是备份文件（缺少格式版本号）',
          apps: 0, rows: 0, assets: 0 } as ImportOutcome;
      }
      if (pv > PAYLOAD_VERSION) {
        return { ok: false, msg: `备份文件来自更新版本的奁（格式 v${pv}），本机读不了`,
          apps: 0, rows: 0, assets: 0 } as ImportOutcome;
      }
      list = (raw.payload === undefined || raw.payload.apps === undefined) ? [] : raw.payload.apps;
    } else if (raw.kind === LEGACY_KIND) {
      // ── 旧信封（≤1.0.4）：补齐成同一个形状再走后面的路 ──
      const legacy: LegacyApp[] = raw.apps === undefined ? [] : raw.apps;
      for (let i = 0; i < legacy.length; i++) {
        const a: LegacyApp = legacy[i];
        const assets: BackupAsset[] = [];
        const oldAssets: LegacyAsset[] = a.assets === undefined ? [] : a.assets;
        for (let j = 0; j < oldAssets.length; j++) {
          // 旧格式没有 mime / bytes —— 置空串和 0（导入端不拿它们做判断）
          assets.push({ id: oldAssets[j].id, mime: '', bytes: 0,
            data: oldAssets[j].data } as BackupAsset);
        }
        list.push({ appId: '', manifest: a.manifest, html: a.html,
          snapshot: a.snapshot, assets: assets } as BackupApp);
      }
      hilog.info(DOMAIN, TAG, '按旧信封（%{public}s）读入 %{public}d 个应用',
        LEGACY_KIND, list.length);
    } else {
      return { ok: false, msg: '这不是备份文件',
        apps: 0, rows: 0, assets: 0 } as ImportOutcome;
    }

    if (list.length === 0) {
      return { ok: false, msg: '备份文件里没有任何应用', apps: 0, rows: 0, assets: 0 } as ImportOutcome;
    }

    let apps: number = 0;
    let rows: number = 0;
    let assets: number = 0;
    const failed: string[] = [];
    for (let i = 0; i < list.length; i++) {
      const entry: BackupApp = list[i];
      const r: AppOutcome = await this.importOne(entry);
      if (!r.ok) {
        failed.push(r.note);
        continue;
      }
      // 「有变化」= 数据变了**或者**本体铺回来了。只算数据的话，
      // 一个纯代码应用（bento 文档没有数据）恢复成功却不进计数 ——
      // 用户看到「0 个应用有变化」而首页确实多了一个，那是在骗人
      if (r.rows > 0 || r.assets > 0 || r.code) {
        apps++;
      }
      rows += r.rows;
      assets += r.assets;
    }

    hilog.info(DOMAIN, TAG, '导入完成：%{public}d 个应用有变化，%{public}d 行，%{public}d 个附件，%{public}d 个失败',
      apps, rows, assets, failed.length);
    let msg: string = apps > 0
      ? `已导入：${apps} 个应用有变化 · ${rows} 行记录 · ${assets} 个附件`
      : '没有新数据（这份备份本机都已经有了）';
    if (failed.length > 0) {
      msg += `；${failed.length} 个应用没导成：${failed[0]}`;
    }
    return { ok: true, msg: msg, apps: apps, rows: rows, assets: assets } as ImportOutcome;
  }

  /**
   * 导入一个应用：补代码（缺才补）+ 合并数据 + 搬附件字节。
   *
   * 顺序不能反（和网盘同步那边是同一条不变式）：
   *   **先落附件字节，再写附件行，最后处理墓碑。**
   * 反过来的话，中途失败会留下"有行没字节"的记录 —— `assets.list()` 列得
   * 出来、点开读不到，看起来就是数据丢了。
   */
  private async importOne(entry: BackupApp): Promise<AppOutcome> {
    const snapPoint: string = entry.snapshot === undefined ? '' : entry.snapshot;
    const parsed = parseSnapshot(snapPoint);
    if (parsed.snapshot === null) {
      return { ok: false, rows: 0, assets: 0, code: false, note: parsed.error } as AppOutcome;
    }
    const remote: AppSnapshot = parsed.snapshot;
    const id: string = remote.appId;
    if (id.length === 0) {
      return { ok: false, rows: 0, assets: 0, code: false,
        note: '有一条记录没有应用 id' } as AppOutcome;
    }

    try {
      // ── 代码：本机没有这个应用才铺 ──
      const html: string = entry.html === undefined ? '' : entry.html;
      const manifest: string = entry.manifest === undefined ? '' : entry.manifest;
      const installed: boolean = this.registry.readManifest(id) !== null;
      let installedCode: boolean = false;
      if (!installed && html.length > 0 && manifest.length > 0) {
        this.local.writeAppFile(id, 'index.html', html);
        this.local.writeAppFile(id, 'manifest.json', manifest);
        installedCode = true;
        hilog.info(DOMAIN, TAG, '补上应用本体：%{public}s', id);
      }

      // ── 合并 ──
      const local: AppSnapshot = await this.snapshotOf(id);
      const result: MergeResult = mergeSnapshot(local, remote);
      const merged: AppSnapshot = result.merged;

      const changedRows: Row[] = this.changedRows(local, merged);
      const appliedRows: number = await this.local.applyRows(id, changedRows);

      // meta 的影子时间戳跟着走 —— 它就是"这个键什么时候被写的"那份账本，
      // 不写回去，下一次合并会拿空时间戳去比，胜负就成了字典序
      const puts: Record<string, string> = {};
      const deletes: string[] = [];
      for (let i = 0; i < merged.meta.length; i++) {
        const m: MetaEntry = merged.meta[i];
        await SyncState.put(metaTsKey(id, m.key), m.ts);
        // 值为空 = 这个键在那一版里是被删掉的（墓碑），见 parseSnapshot
        if (m.value.length === 0) {
          deletes.push(m.key);
        } else {
          puts[m.key] = m.value;
        }
      }
      await this.local.applyMeta(id, puts, deletes);

      // ── 附件：先落字节 ──
      const bytesById: Map<string, BackupAsset> = new Map<string, BackupAsset>();
      const incoming: BackupAsset[] = entry.assets === undefined ? [] : entry.assets;
      for (let i = 0; i < incoming.length; i++) {
        bytesById.set(incoming[i].id, incoming[i]);
      }
      const b64: util.Base64Helper = new util.Base64Helper();
      const localAssets: Map<string, AssetRow> = new Map<string, AssetRow>();
      for (let i = 0; i < local.assets.length; i++) {
        localAssets.set(local.assets[i].id, local.assets[i]);
      }
      const remoteAssets: Map<string, AssetRow> = new Map<string, AssetRow>();
      for (let i = 0; i < remote.assets.length; i++) {
        remoteAssets.set(remote.assets[i].id, remote.assets[i]);
      }
      for (let i = 0; i < merged.assets.length; i++) {
        const a: AssetRow = merged.assets[i];
        if (a.deleted !== 0) {
          // 墓碑：本机那份字节该释放就释放（和网盘同步同一条语义）
          if (this.local.hasAsset(id, a.id)) {
            this.local.deleteAssetBytes(id, a.id);
          }
          continue;
        }
        const entryBytes: BackupAsset | undefined = bytesById.get(a.id);
        if (entryBytes === undefined) {
          continue;   // 文件里没有这份字节（本机的行，或旧格式），本机那份照旧
        }
        // 本机缺字节，或者备份里那一版赢了合并（时间戳相同 = 用的是它），才写
        const mine: AssetRow | undefined = localAssets.get(a.id);
        const theirs: AssetRow | undefined = remoteAssets.get(a.id);
        const mineWins: boolean = mine !== undefined && theirs !== undefined
          && mine.updatedAt > theirs.updatedAt;
        if (!this.local.hasAsset(id, a.id) || !mineWins) {
          const data: Uint8Array = b64.decodeSync(entryBytes.data);
          // 标准里的三方核对：base64 长度 × 3/4 应当等于文件里写的 bytes。
          // 对不上只记日志 —— 数据本身在 data 里，不值得为一句对不上丢一整条
          if (entryBytes.bytes > 0 && data.length !== entryBytes.bytes) {
            hilog.warn(DOMAIN, TAG,
              '附件字节数与文件声明不符：%{public}s/%{public}s（%{public}d vs %{public}d）',
              id, a.id, data.length, entryBytes.bytes);
          }
          this.local.writeAssetBytes(id, a.id, data);
        }
      }

      // ── 附件行：只落"字节已经在本机"的那些（有行没字节是坏数据）──
      const changedAssets: AssetRow[] = [];
      for (let i = 0; i < merged.assets.length; i++) {
        const a: AssetRow = merged.assets[i];
        const before: AssetRow | undefined = localAssets.get(a.id);
        if (before !== undefined && before.updatedAt === a.updatedAt
          && before.deleted === a.deleted) {
          continue;
        }
        if (a.deleted === 0 && !this.local.hasAsset(id, a.id)) {
          hilog.warn(DOMAIN, TAG, '附件字节不在，先不写这一行：%{public}s/%{public}s', id, a.id);
          continue;
        }
        changedAssets.push(a);
      }
      await this.local.applyAssets(id, changedAssets);

      hilog.info(DOMAIN, TAG, '%{public}s 导入：%{public}d 行，%{public}d 个附件（冲突 %{public}d）',
        id, appliedRows, changedAssets.length, result.conflicts);
      return { ok: true, rows: appliedRows, assets: changedAssets.length,
        code: installedCode, note: '' } as AppOutcome;
    } catch (err) {
      hilog.error(DOMAIN, TAG, '导入 %{public}s 失败 %{public}s', id, JSON.stringify(err));
      return { ok: false, rows: 0, assets: 0, code: false,
        note: `${id}：${explainFsError(err)}` } as AppOutcome;
    }
  }

  /* ================= 读本机 ================= */

  /**
   * 要导的应用 = 装了的 ∪ 有数据的。
   *
   * 后者不是多余的：应用被「移除」之后**数据是留着的**（那是设计，
   * 见 `AppRegistry.remove`），只导出"装了的"会把这类数据漏在备份外面 ——
   * 而用户重新导入同名应用时那些数据是会回来的，漏掉等于悄悄丢东西。
   */
  private allAppIds(): string[] {
    const out: string[] = [];
    const seen: Set<string> = new Set<string>();
    const installed: AppManifest[] = this.registry.scan();
    for (let i = 0; i < installed.length; i++) {
      if (!seen.has(installed[i].appId)) {
        seen.add(installed[i].appId);
        out.push(installed[i].appId);
      }
    }
    const dataOnly: string[] = this.local.docAppIds();
    for (let i = 0; i < dataOnly.length; i++) {
      if (!seen.has(dataOnly[i])) {
        seen.add(dataOnly[i]);
        out.push(dataOnly[i]);
      }
    }
    return out;
  }

  /**
   * 把本机这一侧凑成一个快照。和 `SyncEngine.snapshotOf` 是同一套读法。
   *
   * meta 的影子时间戳存在 `SyncState` 里（网盘同步那份账本）。**两边共用**是
   * 有意的：它是"这个键什么时候被写的"的唯一记录，分开存会让同一份数据在
   * 两条路径上得到不同的胜负 —— 那是最难查的一类不一致。
   */
  private async snapshotOf(appId: string): Promise<AppSnapshot> {
    const rows: Row[] = this.local.readRows(appId);
    const raw: Record<string, string> = await this.local.readMeta(appId);
    const manifest: AppManifest | null = this.registry.readManifest(appId);

    const meta: MetaEntry[] = [];
    const keys: string[] = Object.keys(raw);
    for (let i = 0; i < keys.length; i++) {
      let ts: string = await SyncState.get(metaTsKey(appId, keys[i]));
      if (ts.length === 0) {
        // 从来没有过时间戳（没同步过、也没导入过）—— 现场盖一个并存下来。
        // 和 SyncEngine 那边同一条规则：只会在第一次走到，后果有界
        ts = new Date().toISOString();
        await SyncState.put(metaTsKey(appId, keys[i]), ts);
      }
      meta.push({ key: keys[i], value: raw[keys[i]], ts: ts } as MetaEntry);
    }

    return {
      v: SNAPSHOT_VERSION,
      appId: appId,
      name: manifest === null ? '' : manifest.name,
      format: manifest === null ? '' : manifest.format,
      codeVersion: manifest === null ? '' : manifest.version,
      codeUpdatedAt: '',
      rows: rows,
      meta: meta,
      assets: this.local.readAssets(appId)
    } as AppSnapshot;
  }

  /** 合并结果里**和本机不一样**的那些行。全量提交会白写几千条 UPDATE */
  private changedRows(local: AppSnapshot, merged: AppSnapshot): Row[] {
    const before: Map<string, Row> = new Map<string, Row>();
    for (let i = 0; i < local.rows.length; i++) {
      const r: Row = local.rows[i];
      before.set(rowKey(r), r);
    }
    const out: Row[] = [];
    for (let i = 0; i < merged.rows.length; i++) {
      const r: Row = merged.rows[i];
      const b: Row | undefined = before.get(rowKey(r));
      if (b === undefined || b.updatedAt !== r.updatedAt || b.deleted !== r.deleted
        || b.doc !== r.doc) {
        out.push(r);
      }
    }
    return out;
  }

  /** 文件名：奁-备份-2026-10-15.json（同一天导两次由系统面板自己加序号） */
  private fileName(): string {
    const d: Date = new Date();
    return `奁-备份-${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}.json`;
  }
}

function pad(n: number): string {
  return n < 10 ? `0${n}` : String(n);
}

/**
 * 设备名（信封的 `device`，标准 §4 里是可选字段）。
 * **拿不到就空串** —— 它只是给人看的，不该因为一个可选字段让导出整个失败。
 */
function deviceName(): string {
  try {
    return deviceInfo.productModel;
  } catch (err) {
    return '';
  }
}
