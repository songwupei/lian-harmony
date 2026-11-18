import { common } from '@kit.AbilityKit';
import { picker } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { deviceInfo } from '@kit.BasicServicesKit';
import { preferences } from '@kit.ArkData';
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

/* ================= 信封（跨应用标准 STD-001） =================
 *
 * 这一段里的常量和字段名**所有应用逐字相同** —— 标准正本在
 * `~/harmony/standards/STD-001-backup-format.md`（本仓库副本
 * `docs/standards/`，脚本生成、别手改）。改字段名之前先读那份标准的
 * R3（信封）、R8（读的一侧，各档提示语不许串档）、R10（透传）。
 */
const MAGIC: string = 'songwupei-backup';
const ENVELOPE: number = 1;
const APP_ID: string = 'lian';
const APP_NAME: string = '奁';
/** payload 的格式 id。R4：全小写 ASCII、机器会拿它比较，改显示名不许动它 */
const PAYLOAD_KIND: string = 'lian.snapshot';
const PAYLOAD_VERSION: number = 1;

/**
 * 旧信封的标记（≤1.0.4 的 `kind`）。**只读不写** —— 用户网盘里已经躺着
 * 这种文件了，识别要永远留着（R9）；新导出的文件一律走上面那个信封。
 */
const LEGACY_KIND: string = 'lian-backup';

/**
 * 导入时留下的**未知字段**（R10 透传）存这儿。
 *
 * 另开一个 store，不塞进 `lian-settings`、也不塞进 SyncState ——
 * `SyncState` 的注释里那条规矩：生命周期不同的状态别混一个 store。
 * 它是"导入残留"，跟主题、网盘凭据都不同命（要清就整个删掉）。
 */
const KEEP_STORE: string = 'lian-import-keep';
const KEEP_KEY: string = 'keep';

/** 条目里我们认识的键。其余的一律当"别人的字段"留起来（R10） */
const KNOWN_APP_KEYS: string[] = ['appId', 'manifest', 'html', 'snapshot', 'assets'];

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
 * 三方核对的（base64 长度 × 3/4 应当等于 bytes，见标准 R6）。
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

/** 新信封（标准 R3）。字段含义见那份标准的表格，这里不重复 */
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
  /** **Object 不解释它**（R10 要求原样透传未知字段）—— 组装时按 map 走 */
  payload: Object;
}

/**
 * 读进来的那份文件。**新老两个形状都挂在这一个 interface 上**：
 * 先 parse 一次，再看 `magic` 决定按哪边解释。
 *
 * `payload` / `apps` 故意是 `Object` 而不是具体形状 —— 读的一侧要**先做形状
 * 校验**（R8 2c：缺键、不是数组、元素不是对象都算文件坏了），拿具体类型接
 * 就等于把校验交给编译器、运行时是不知道的。
 */
interface BackupFile {
  // 新信封
  magic?: string;
  envelope?: number;
  app?: string;
  appName?: string;
  payloadKind?: string;
  payloadVersion?: number;
  payload?: Object;
  // 旧信封
  kind?: string;
  apps?: Object;
}

/**
 * 导入时从别的版本/别的应用那里捡到的未知字段（R10）。
 *
 * 结构：`{ payload: {…顶层未知键}, apps: { "<appId>": {…条目级未知键} } }`。
 * **浅合并**：新值覆盖同名键、其余保留 —— 不同备份文件可能各带一部分，
 * 整体替换会把上一次留的丢掉。
 */
interface KeptFields {
  payload: Record<string, Object>;
  apps: Record<string, Object>;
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
 * 纯本地回退线（`ONLINE = false`）没有网盘同步：换设备、备份、卸载重装
 * 以前唯一的出路是"临时开一次网盘同步"，没有网盘的普通用户等于没有出路。
 * 这个模块把数据搬走的门槛降到"存一个文件"。1.1.0 起市场版也有网盘同步，
 * 但备份仍有独立价值（见下一段）。
 *
 * 自用版也带上它 —— 网盘是**同步**（双向、自动、按记录合并），这里是
 * **备份**（手动、一次性、全量）。两件事不互相替代：网盘账号被回收、
 * 或者只想在换机前留一份离线底，靠的都是这个文件。
 *
 * ## 文件格式按跨应用标准 STD-001（2026-10-15 起）
 *
 * 一个应用、一个文件、纯 JSON；信封字段所有应用逐字相同，`payload` 里是
 * 奁自己的东西。**旧文件永远读得进来**（`kind === "lian-backup"`，R9）。
 * 读的一侧的判断顺序与各档提示语见 `importUri`；贯标声明在
 * `docs/standards/implementation.md`。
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
   *
   * **未知字段会铺回去**（R10）：payload 顶层和每个条目里，导入时留下的
   * 别人的字段先垫底，我们认识的字段压在上面（同名以本机为准）。
   */
  async exportAll(appVersion: string): Promise<ExportOutcome> {
    try {
      const kept: KeptFields = await this.loadKeep();
      const ids: string[] = this.allAppIds();
      const outApps: Object[] = [];
      const b64: util.Base64Helper = new util.Base64Helper();
      let assetCount: number = 0;
      for (let i = 0; i < ids.length; i++) {
        const id: string = ids[i];
        const snap: AppSnapshot = await this.snapshotOf(id);
        const html: string = this.local.readAppFile(id, 'index.html') ?? '';
        const manifest: string = this.local.readAppFile(id, 'manifest.json') ?? '';

        // 附件字节跟着一起走。墓碑不导 —— 文件里留一条"已删除"的字节没有意义
        const bytes: Object[] = [];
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
            // R6：带上原始字节数，导入端拿 base64 长度 ×3/4 跟它对
            bytes: data.length,
            data: b64.encodeToStringSync(data)
          } as BackupAsset);
          assetCount++;
        }

        // 条目：先垫该 appId 留着的未知键，再压我们认识的（R10）
        const entry: Record<string, Object> = {};
        const keepEntry: Object | undefined = kept.apps[id];
        if (isPlainObject(keepEntry)) {
          const km: Record<string, Object> = keepEntry as Record<string, Object>;
          const kk: string[] = Object.keys(km);
          for (let k = 0; k < kk.length; k++) {
            entry[kk[k]] = km[kk[k]];
          }
        }
        entry['appId'] = id;
        entry['manifest'] = manifest;
        entry['html'] = html;
        entry['snapshot'] = canonical(snap);
        entry['assets'] = bytes;
        outApps.push(entry);
      }

      // payload：顶层留着的未知键垫底，`apps` 是权威键、最后压上
      const payload: Record<string, Object> = {};
      const pk: string[] = Object.keys(kept.payload);
      for (let k = 0; k < pk.length; k++) {
        payload[pk[k]] = kept.payload[pk[k]];
      }
      payload['apps'] = outApps;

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
        payload: payload
      } as Envelope;

      const text: string = JSON.stringify(env);
      const saved: SaveOutcome = await this.exporter.saveBytes(this.fileName(),
        new util.TextEncoder().encodeInto(text));
      if (!saved.saved) {
        return { ok: false, msg: '已取消导出', apps: 0 } as ExportOutcome;
      }
      hilog.info(DOMAIN, TAG, '已导出 %{public}d 个应用（%{public}d 个附件）到 %{public}s',
        outApps.length, assetCount, saved.uri);
      return {
        ok: true,
        msg: `已导出 ${outApps.length} 个应用（${assetCount} 个附件）`,
        apps: outApps.length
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
   * 导入一份备份。**先整体读进来、逐条预解析，再动本机数据**。
   *
   * 一条快照解不开时**只废这一条**、其余照导 —— 数据救援优先于"全有全无"。
   * 这偏离了 R8 那条「应该」（不半量导入），按标准 §4 登记在贯标声明的偏差里：
   * 兜底是结束语里点名报出是哪条没导成，不是悄没声地留半份。
   *
   * 判断顺序照标准 R8，**每档不许串档**（提示语可以自己措辞，但别把"文件坏了"
   * 说成"版本不对"）：
   *
   *   1. 不是合法 JSON / 顶层不是对象        →「这不是备份文件」
   *   2. magic = songwupei-backup
   *      2a 是自己 → 认 payloadKind / payloadVersion / 形状
   *            形状不合法（缺键、不是数组）  →「备份文件不完整或已损坏」
   *      2b 是别人 →「这是「X」的备份，请到「X」里恢复」，**不导入**
   *   3. 没有 magic → legacy（kind === "lian-backup"）
   *   4. 都不认识                            →「这不是备份文件」
   *
   * 「形状不合法」和「某一条数据坏」是**两件事**：前者是整个文件不成形，
   * 后者是文件好、某条记录解不开 —— 后者报哪一条，别把能救的一起毙掉。
   * 而 `apps: []`（合法但空）**报成功**：本机没有应用时导出空备份是合法的。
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
    if (raw === null || typeof raw !== 'object' || Array.isArray(raw)) {
      return { ok: false, msg: '这不是备份文件（顶层不是对象）',
        apps: 0, rows: 0, assets: 0 } as ImportOutcome;
    }

    const magic: string = strOf(raw.magic);
    const list: BackupApp[] = [];
    /** 每个条目**原文的 map** —— R10 要拿它挑出未知键；legacy 没有这一层 */
    const looseList: Record<string, Object>[] = [];
    /** payload 顶层的 map（新信封才有）—— 同上，挑未知键用 */
    let payloadMap: Record<string, Object> | null = null;

    if (magic === MAGIC) {
      // ── 新信封：先认领，再认内容，最后校形状（2c）──
      const who: string = strOf(raw.app);
      const whoName: string = raw.appName !== undefined && strOf(raw.appName).length > 0
        ? strOf(raw.appName) : who;
      if (who !== APP_ID) {
        return {
          ok: false,
          msg: who.length > 0 ? `这是「${whoName}」的备份，请到「${whoName}」里恢复`
            : '这份备份没有写是哪个应用的，本机读不了',
          apps: 0, rows: 0, assets: 0
        } as ImportOutcome;
      }
      const envelope: number = numOf(raw.envelope);
      if (!(envelope >= 1)) {
        return { ok: false, msg: '这不是备份文件（缺少信封版本号）',
          apps: 0, rows: 0, assets: 0 } as ImportOutcome;
      }
      if (envelope > ENVELOPE) {
        return { ok: false, msg: `备份文件来自更新版本的「${APP_NAME}」（信封 v${envelope}），本机读不了`,
          apps: 0, rows: 0, assets: 0 } as ImportOutcome;
      }
      const kind: string = strOf(raw.payloadKind);
      if (kind !== PAYLOAD_KIND) {
        return { ok: false, msg: `这是「${APP_NAME}」的备份，但内容格式（${kind}）本机读不了`,
          apps: 0, rows: 0, assets: 0 } as ImportOutcome;
      }
      const pv: number = numOf(raw.payloadVersion);
      if (!(pv >= 1)) {
        return { ok: false, msg: '这不是备份文件（缺少格式版本号）',
          apps: 0, rows: 0, assets: 0 } as ImportOutcome;
      }
      if (pv > PAYLOAD_VERSION) {
        return { ok: false, msg: `备份文件来自更新版本的「${APP_NAME}」（格式 v${pv}），本机读不了`,
          apps: 0, rows: 0, assets: 0 } as ImportOutcome;
      }

      // ── 2c：形状不合法（文件坏了）──
      if (!isPlainObject(raw.payload)) {
        return { ok: false, msg: '备份文件不完整或已损坏（没有 payload）',
          apps: 0, rows: 0, assets: 0 } as ImportOutcome;
      }
      payloadMap = raw.payload as Record<string, Object>;
      const appsRaw: Object | undefined = payloadMap['apps'];
      if (!Array.isArray(appsRaw)) {
        // 缺 `apps` 键、或它不是数组 —— 都算文件坏了。
        // （`apps: []` 是另一种情况：合法但空，下面按成功报）
        return { ok: false, msg: '备份文件不完整或已损坏（应用列表不是一个数组）',
          apps: 0, rows: 0, assets: 0 } as ImportOutcome;
      }
      const arr: Object[] = appsRaw as Object[];
      for (let i = 0; i < arr.length; i++) {
        if (!isPlainObject(arr[i])) {
          return { ok: false, msg: '备份文件不完整或已损坏（应用列表里有一条不是对象）',
            apps: 0, rows: 0, assets: 0 } as ImportOutcome;
        }
        const m: Record<string, Object> = arr[i] as Record<string, Object>;
        looseList.push(m);
        list.push(appFromLoose(m));
      }
    } else if (strOf(raw.kind) === LEGACY_KIND) {
      // ── 旧信封（≤1.0.4，R9）：payload 就是 apps 数组，条目没有 appId/mime/bytes ──
      if (!Array.isArray(raw.apps)) {
        return { ok: false, msg: '备份文件不完整或已损坏（应用列表不是一个数组）',
          apps: 0, rows: 0, assets: 0 } as ImportOutcome;
      }
      const arr: Object[] = raw.apps as Object[];
      for (let i = 0; i < arr.length; i++) {
        if (!isPlainObject(arr[i])) {
          return { ok: false, msg: '备份文件不完整或已损坏（应用列表里有一条不是对象）',
            apps: 0, rows: 0, assets: 0 } as ImportOutcome;
        }
        // 旧条目缺的字段（appId / mime / bytes）由 appFromLoose 补成同一个形状
        list.push(appFromLoose(arr[i] as Record<string, Object>));
      }
      hilog.info(DOMAIN, TAG, '按旧信封（%{public}s）读入 %{public}d 个应用',
        LEGACY_KIND, list.length);
    } else {
      return { ok: false, msg: '这不是备份文件',
        apps: 0, rows: 0, assets: 0 } as ImportOutcome;
    }

    // R10：payload 顶层的未知键**这里就收下** —— 它跟"文件里有没有应用条目"
    // 无关。放进下面的落地循环里收，`apps: []` 的空备份就会在循环之前返回、
    // 把它们漏掉（实测踩过：futureThing / note 收了没存）。
    const kept: KeptFields = await this.loadKeep();
    let keptDirty: boolean = false;
    if (payloadMap !== null) {
      keptDirty = this.harvestPayload(payloadMap, kept);
    }

    if (list.length === 0) {
      // 合法但空 —— **报成功**。本机没有应用时导出空备份是完全合法的，
      // 把它当错误拒绝等于自己造了一个假故障。
      if (keptDirty) {
        await this.saveKeep(kept);
      }
      hilog.info(DOMAIN, TAG, '这份备份里没有应用');
      return { ok: true, msg: '这份备份里没有应用', apps: 0, rows: 0, assets: 0 } as ImportOutcome;
    }

    // ── 预解析：所有条目的快照先解一遍 ──
    //
    // **解不开的那条单独失败、不中止整份导入** —— 一份文件里一条记录坏了，
    // 另外几条能救的照样救（这是数据救援，不是事务）。代价是导入可能"半量"，
    // 这正是标准 R8 那个「应该」项要登记偏差的地方：我们没有停在半路不发一声，
    // 失败的那条会带着 appId 报出来（见结尾的汇总文案）。
    const parsedList: (AppSnapshot | null)[] = [];
    const parseErrors: string[] = [];
    for (let i = 0; i < list.length; i++) {
      const outcome = parseSnapshot(list[i].snapshot);
      parsedList.push(outcome.snapshot);
      parseErrors.push(outcome.snapshot === null ? outcome.error : '');
    }

    // ── 落地 ──
    let apps: number = 0;
    let rows: number = 0;
    let assets: number = 0;
    const failed: string[] = [];
    for (let i = 0; i < list.length; i++) {
      const entry: BackupApp = list[i];
      const parsed: AppSnapshot | null = parsedList[i];
      let r: AppOutcome;
      if (parsed === null) {
        // 这条解不开 —— 点名报出来，能救的其余条目继续
        r = { ok: false, rows: 0, assets: 0, code: false,
          note: `${entry.appId.length > 0 ? entry.appId : '（没有 id 的那条）'}：${parseErrors[i]}`
        } as AppOutcome;
      } else {
        r = await this.importOne(entry, parsed);
      }
      // R10：不管这一条导没导成，它带的未知字段都先收下 —— 收下不等于导入，
      // 下次导出会原样带回去
      if (i < looseList.length) {
        const harvestId: string = parsed !== null ? parsed.appId : entry.appId;
        if (this.harvestEntry(looseList[i], harvestId, kept)) {
          keptDirty = true;
        }
      }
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
    if (keptDirty) {
      await this.saveKeep(kept);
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
   * `remote` 是**预校验时解好的快照**（调用方已确认它解得到），所以这里不再
   * 解第二遍 —— 也正因为预校验在循环之外，"某一条坏"能在动任何数据之前就报出来。
   *
   * 顺序不能反（和网盘同步那边是同一条不变式）：
   *   **先落附件字节，再写附件行，最后处理墓碑。**
   * 反过来的话，中途失败会留下"有行没字节"的记录 —— `assets.list()` 列得
   * 出来、点开读不到，看起来就是数据丢了。
   */
  private async importOne(entry: BackupApp, remote: AppSnapshot): Promise<AppOutcome> {
    const id: string = remote.appId;
    if (id.length === 0) {
      return { ok: false, rows: 0, assets: 0, code: false,
        note: '有一条记录没有应用 id' } as AppOutcome;
    }

    try {
      // ── 代码：本机没有这个应用才铺 ──
      const html: string = entry.html.length > 0 ? entry.html : '';
      const manifest: string = entry.manifest.length > 0 ? entry.manifest : '';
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
          // R6 的三方核对：base64 长度 × 3/4 应当等于文件里写的 bytes。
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

  /* ================= R10：未知字段透传 ================= */

  /**
   * 收 payload **顶层**的未知键（`apps` 是权威键，不收）。
   * 返回是否真的收进了东西（没有就不必落盘）。
   */
  private harvestPayload(payloadMap: Record<string, Object>, kept: KeptFields): boolean {
    let dirty: boolean = false;
    const pk: string[] = Object.keys(payloadMap);
    for (let i = 0; i < pk.length; i++) {
      const k: string = pk[i];
      if (k === 'apps') {
        continue;
      }
      kept.payload[k] = payloadMap[k];
      dirty = true;
    }
    return dirty;
  }

  /**
   * 收**某一条**里的未知键（按 appId 存，浅合并：留过的旧键保留、同名新值覆盖）。
   *
   * 条目级也要收的理由：奁的 payload 是"装多条记录的容器"，将来加字段
   * （tags、origin……）更可能加在条目上 —— 只做顶层的话，条目级照样丢。
   */
  private harvestEntry(entryMap: Record<string, Object>, appId: string,
    kept: KeptFields): boolean {
    if (appId.length === 0) {
      return false;
    }
    const unknown: Record<string, Object> = {};
    let any: boolean = false;
    const ek: string[] = Object.keys(entryMap);
    for (let i = 0; i < ek.length; i++) {
      const k: string = ek[i];
      if (KNOWN_APP_KEYS.indexOf(k) >= 0) {
        continue;
      }
      unknown[k] = entryMap[k];
      any = true;
    }
    if (!any) {
      return false;
    }
    const merged: Record<string, Object> = {};
    const old: Object | undefined = kept.apps[appId];
    if (isPlainObject(old)) {
      const om: Record<string, Object> = old as Record<string, Object>;
      const ok: string[] = Object.keys(om);
      for (let i = 0; i < ok.length; i++) {
        merged[ok[i]] = om[ok[i]];
      }
    }
    const nk: string[] = Object.keys(unknown);
    for (let i = 0; i < nk.length; i++) {
      merged[nk[i]] = unknown[nk[i]];
    }
    kept.apps[appId] = merged;
    return true;
  }

  /** 读留存。读不出来就当空的 —— 它只是"顺带保留"，不该挡住导入/导出 */
  private async loadKeep(): Promise<KeptFields> {
    const empty: KeptFields = { payload: {}, apps: {} } as KeptFields;
    try {
      const store: preferences.Preferences =
        await preferences.getPreferences(this.context, { name: KEEP_STORE });
      const text: string = store.getSync(KEEP_KEY, '') as string;
      if (text.length === 0) {
        return empty;
      }
      const parsed: KeptFields = JSON.parse(text) as KeptFields;
      if (parsed === null || !isPlainObject(parsed.payload) || !isPlainObject(parsed.apps)) {
        return empty;
      }
      return parsed;
    } catch (err) {
      hilog.warn(DOMAIN, TAG, '读导入留存失败（按空处理）：%{public}s', JSON.stringify(err));
      return empty;
    }
  }

  private async saveKeep(kept: KeptFields): Promise<void> {
    try {
      const store: preferences.Preferences =
        await preferences.getPreferences(this.context, { name: KEEP_STORE });
      store.putSync(KEEP_KEY, JSON.stringify(kept));
      await store.flush();
      hilog.info(DOMAIN, TAG, '留存的未知字段：payload %{public}d 项 / 条目 %{public}d 个',
        Object.keys(kept.payload).length, Object.keys(kept.apps).length);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, '写导入留存失败（下次导出少带几个字段，不影响数据）：%{public}s',
        JSON.stringify(err));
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

  /**
   * 文件名：`<显示名>-备份-YYYY-MM-DD.json`（R1）。
   * 日期取**本机时区**的今天 —— 不用 `exportedAt` 反推（东八区凌晨会差一天）；
   * 同一天导两次由系统保存面板自己加序号。
   */
  private fileName(): string {
    const d: Date = new Date();
    return `${APP_NAME}-备份-${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}.json`;
  }
}

function pad(n: number): string {
  return n < 10 ? `0${n}` : String(n);
}

/**
 * 设备名（信封的 `device`，标准 R3 里是可选字段）。
 * **拿不到就空串** —— 它只是给人看的，不该因为一个可选字段让导出整个失败。
 */
function deviceName(): string {
  try {
    return deviceInfo.productModel;
  } catch (err) {
    return '';
  }
}

/* ================= JSON 的宽松读法 =================
 *
 * 读的一侧拿到的是 `JSON.parse` 的结果，字段类型在编译期是不知道的 ——
 * 下面三个小函数就是那道运行时防线（R8 2c 靠它们把"文件坏了"和
 * "值刚好是空"分开）。别图省事改成 `as` 强转：那等于把校验删掉。
 */

function isPlainObject(v: Object | undefined): boolean {
  return v !== undefined && v !== null && typeof v === 'object' && !Array.isArray(v);
}

function strOf(v: Object | undefined): string {
  return typeof v === 'string' ? v as string : '';
}

function numOf(v: Object | undefined): number {
  return typeof v === 'number' ? v as number : 0;
}

/**
 * 把一个条目（宽松 map）翻成 `BackupApp`。
 * 缺的字段补成空串/空数组 —— 旧信封（R9）的条目本来就没有 `appId` / `mime` /
 * `bytes`，走同一条路补齐，不用第二套代码。
 */
function appFromLoose(m: Record<string, Object>): BackupApp {
  const assets: BackupAsset[] = [];
  const rawAssets: Object | undefined = m['assets'];
  if (Array.isArray(rawAssets)) {
    const arr: Object[] = rawAssets as Object[];
    for (let i = 0; i < arr.length; i++) {
      if (!isPlainObject(arr[i])) {
        continue;   // 坏的单条附件丢掉；它的行也缺字节，导入时本来就会跳过
      }
      const am: Record<string, Object> = arr[i] as Record<string, Object>;
      assets.push({
        id: strOf(am['id']),
        mime: strOf(am['mime']),
        bytes: numOf(am['bytes']),
        data: strOf(am['data'])
      } as BackupAsset);
    }
  }
  return {
    appId: strOf(m['appId']),
    manifest: strOf(m['manifest']),
    html: strOf(m['html']),
    snapshot: strOf(m['snapshot']),
    assets: assets
  } as BackupApp;
}
