import { hilog } from '@kit.PerformanceAnalysisKit';
import { Backend, CheckStep, WebDavBackend, StorageEntry, WriteOutcome } from 'lianSync';
import { AppRegistry, AppManifest } from '../AppRegistry';
import { LocalStore } from './LocalStore';
import { SyncConfig, DavConfig } from './SyncConfig';
import { SyncState, metaTsKey } from './SyncState';
import { AppSnapshot, MetaEntry, Row, AssetRow, MergeResult,
  mergeSnapshot, canonical, parseSnapshot, rowKey, SNAPSHOT_VERSION } from './SyncMerge';
import { nowIso } from '../../bridge/IdGen';
import { hashOf, sameCode } from '../CodeIdentity';
import { ONLINE } from '../Cap';

const TAG: string = 'SyncEngine';
const DOMAIN: number = 0x0000;

/** 远端那些路径。改这里等于改盘上的布局，旧设备上的文件会读不到 */
const MARKER: string = 'lian-sync.json';
const DATA_DIR: string = 'data';
const APPS_DIR: string = 'apps';
const ASSETS_DIR: string = 'assets';
const HISTORY_DIR: string = '.history';

/** 412 之后最多重读重合并几次。三次还没成，交给用户重按 */
const MAX_ATTEMPTS: number = 3;

/**
 * 每个应用在 `.history/` 里保留几版。
 *
 * 每版都是一份**完整的上传**，所以这个数直接乘在"每次内容变化的上传量"上。
 * 3 是"能回到前几次编辑"和"别把额度吃掉太多"之间的取舍 —— 再大的话，
 * 一个每天改十次的应用一天就传 40 份副本。
 */
const HISTORY_KEEP: number = 3;

/**
 * 自动同步的最小间隔。
 *
 * 10 分钟是个取舍：更短的话，用户反复进出首页会触发一串没必要的同步
 * （每次至少两个 PROPFIND，还会撞上坚果云 30 分钟 600 次的限流）；
 * 更长的话，「打开就同步」这件事就变得不可预期了。
 *
 * 注意这不影响手动同步 —— 那个按钮任何时候点都真跑。
 */
const AUTO_MIN_GAP_MS: number = 10 * 60 * 1000;

/** `lian-sync.json` 里的判据。目录归属靠它认 */
const MARKER_FORMAT: string = 'lian-sync';

/**
 * 远端能回滚到的一个版本。
 *
 * 名字里的时间戳是**存它的那一刻**，不是那个版本产生的时间 —— 两者的区别
 * 只在几十毫秒，而且时间戳一定是单调的（这正是排序依赖的性质）。
 */
export interface HistoryEntry {
  appId: string;
  /** 条目名，形如 `2026-10-08T02-56-50-536Z.json` 或 `2026-10-08T02-56-50-536Z/` */
  name: string;
  /** true = 应用本体的版本（目录），false = 数据版本（单个 json） */
  isCode: boolean;
  size: number;
}

/** 一次同步做完之后的账 */
export interface SyncReport {
  ok: boolean;
  /** 失败原因（人话）。ok 为 true 时是空串 */
  reason: string;
  /** 待同步的应用数（本机和远端两边的并集） */
  appsTotal: number;
  /** 其中真的动了数据的 */
  appsChanged: number;
  /** 因为两侧都没变而整个跳过的 */
  appsSkipped: number;
  /** 写回本机的行数 */
  rowsApplied: number;
  /** 两边内容不同、被时间戳裁决掉的数量 */
  conflicts: number;
  /** 出错的应用数。>0 时 ok 是 false，但其余应用已经同步完了 */
  appErrors: number;
  /** 传上去的附件数 */
  assetsUp: number;
  /** 拉下来的附件数 */
  assetsDown: number;
  /** 落到本机的附件行数 */
  assetsApplied: number;
  at: string;
}

/**
 * 同步的编排。
 *
 * ## 顺序：**先远端，后本机**
 *
 * ```
 * 读远端 → 合并 → 写远端 → 远端接受了 → 才写回本机
 * ```
 *
 * 这个次序是关键。中途崩溃最坏是白做一轮重算，**不会出现"本机以为同步好了、
 * 远端其实没有"**。反过来先写本机就可能留下这种假象 —— 而那种假象下一次
 * 同步看不出来（本机和"以为的远端"一致），于是永远错下去。
 *
 * ## 稳态是零字节
 *
 * 两侧都没变的应用**连 GET 都不发**：一次 `PROPFIND data/` 拿回全部 etag，
 * 和上次同步存下的比；本机指纹也没动就整个跳过。
 *
 * 坚果云免费版每月只有 1GB 上传额度、30 分钟 600 次请求 —— 少了这条，
 * 每次同步都会把每个应用重写一遍，额度几天就烧光。
 * 所以 `list(DATA_DIR)` 在 `sync()` 里**只调一次**，把结果传给每个应用，
 * 不要在循环里各调一遍。
 */
export class SyncEngine {
  private local: LocalStore;
  private registry: AppRegistry;
  /** 有一轮在跑时不再起第二轮 —— 手动和自动可能撞上 */
  private running: boolean = false;

  constructor(local: LocalStore, registry: AppRegistry) {
    this.local = local;
    this.registry = registry;
  }

  /* ================= 对外 ================= */

  /** 「测试连接」。用表单里当前的值，走的是同步真正会走的那条路 */
  async testConnection(cfg: DavConfig): Promise<CheckStep[]> {
    return await new WebDavBackend(cfg.base, cfg.user, cfg.secret, cfg.root).check();
  }

  /**
   * 打开奁时调用一次。**绝大多数情况下它什么都不做。**
   *
   * 三个条件全满足才真跑：配过网盘、距上次成功同步超过 `AUTO_MIN_GAP_MS`、
   * 当前没有一轮在跑。
   *
   * ## 为什么不做后台定时同步
   *
   * HarmonyOS 上要靠长时任务权限，限制多、容易被系统杀掉，而且用户看不到。
   * 「打开时拉一次」是**用户能预期**的时机 —— 他刚打开应用，等一下就能看到
   * 别处的改动。
   *
   * ## 为什么失败不提示
   *
   * 这条路径是**背景**行为：用户没点任何按钮。网络不通、网盘限流都很常见，
   * 每次都弹一句会变成噪音，而用户此刻要做的其实是打开某个应用。
   * 失败只记日志，用户想主动同步时去设置页，那里有明确的结果。
   *
   * 所以它永远不会抛 —— 调用方（首页）不需要 catch。
   */
  async maybeAutoSync(): Promise<void> {
    try {
      /*
       * 纯本地回退线（`ONLINE = false`，1.0.5 的 harmony-market）：应用里
       * 根本没有"网盘"这条路 —— 不管盘上存着什么旧配置（升级不清沙箱，
       * 联网版填过的账号可能还在），都不动它。那个包连 INTERNET 权限都没有，
       * 真发请求也只会得到失败。1.1.0 起市场版是 ONLINE=true，不走这里。
       */
      if (!ONLINE) {
        return;
      }
      if (this.running) {
        return;
      }
      if (!await SyncConfig.isConfigured()) {
        return;
      }
      const last: string = await SyncConfig.lastSyncAt();
      if (last.length > 0) {
        const ms: number = Date.parse(last);
        // 时间戳解析不出来（被改坏过）时当成"很久没同步"，宁可多跑一次 ——
        // 少跑的话用户会发现"我明明设了自动同步，它不同步"
        if (!Number.isNaN(ms) && Date.now() - ms < AUTO_MIN_GAP_MS) {
          return;
        }
      }
      hilog.info(DOMAIN, TAG, '自动同步开始');
      const report: SyncReport = await this.sync();
      hilog.info(DOMAIN, TAG, '自动同步结束：ok=%{public}s %{public}s',
        String(report.ok), report.reason);
    } catch (err) {
      hilog.warn(DOMAIN, TAG, '自动同步异常（已忽略）：%{public}s', describe(err));
    }
  }

  /**
   * 跑一轮同步。
   *
   * **一个应用失败不影响其余** —— 某个应用的文件坏了、或者中途超时，
   * 其他的照常同步。整体状态由 `ok` + `appErrors` 说明。
   */
  async sync(): Promise<SyncReport> {
    if (this.running) {
      return {
        ok: false, reason: '已经有一轮同步在跑，这次先不重复',
        appsTotal: 0, appsChanged: 0, appsSkipped: 0,
        rowsApplied: 0, conflicts: 0, appErrors: 0,
        assetsUp: 0, assetsDown: 0, assetsApplied: 0,
        at: new Date().toISOString()
      };
    }
    this.running = true;
    try {
      return await this.runSync();
    } finally {
      /*
       * **用 finally 重置，不要在每个 return 前各写一次。**
       *
       * 这个方法有六七个出口（配置读不出来、目录不是我们的、……），漏掉一个
       * 的话 `running` 就永远是 true —— 表现是"第一次同步之后就再也同步不了"，
       * 而且点按钮像是没反应（返回的是"已经有一轮在跑"）。
       */
      this.running = false;
    }
  }

  private async runSync(): Promise<SyncReport> {
    const at: string = new Date().toISOString();
    const report: SyncReport = {
      ok: false, reason: '', appsTotal: 0, appsChanged: 0, appsSkipped: 0,
      rowsApplied: 0, conflicts: 0, appErrors: 0,
      assetsUp: 0, assetsDown: 0, assetsApplied: 0, at: at
    };

    let cfg: DavConfig | null;
    try {
      cfg = await SyncConfig.load();
    } catch (err) {
      // 配置读不出来就**不要**当成"没配过"往下走 —— 见 SyncConfig 的类注释
      report.reason = '读取配置失败：' + describe(err);
      return report;
    }
    if (cfg === null || cfg.secret.length === 0) {
      report.reason = '还没有配置网盘';
      return report;
    }

    const backend = new WebDavBackend(cfg.base, cfg.user, cfg.secret, cfg.root);
    try {
      await this.ensureRoot(backend);
    } catch (err) {
      report.reason = describe(err);
      return report;
    }

    // **一次 PROPFIND 拿回全部应用的数据文件 etag。稳态成本就是这一次请求。**
    const remoteEtag: Map<string, string> = await this.etagMap(backend);
    const ids: string[] = this.appIds(remoteEtag);
    report.appsTotal = ids.length;

    const failures: string[] = [];
    for (const appId of ids) {
      try {
        if (await this.syncOne(appId, backend, remoteEtag, report)) {
          report.appsChanged++;
        } else {
          report.appsSkipped++;
        }
      } catch (err) {
        failures.push(`${appId}: ${describe(err)}`);
        report.appErrors++;
        hilog.error(DOMAIN, TAG, '同步 %{public}s 失败：%{public}s', appId, describe(err));
      }
    }

    if (failures.length > 0) {
      report.reason = `${failures.length} 个应用出错：${failures[0]}`;
    } else {
      report.ok = true;
      report.reason = '';
      // 只有**整轮没出错**才记"上次同步时间"。有应用失败时记下来，
      // 会让自动同步以为这个时间点之后的都同步过了
      await SyncConfig.setLastSyncAt(at);
    }

    hilog.info(DOMAIN, TAG,
      '同步完成：%{public}d 个应用，%{public}d 有变化，%{public}d 跳过，%{public}d 行，%{public}d 处冲突，%{public}d 个出错',
      report.appsTotal, report.appsChanged, report.appsSkipped,
      report.rowsApplied, report.conflicts, report.appErrors);
    return report;
  }

  /* ================= 版本历史 ================= */

  private buildBackend(cfg: DavConfig): WebDavBackend {
    return new WebDavBackend(cfg.base, cfg.user, cfg.secret, cfg.root);
  }

  private async backendOrThrow(): Promise<WebDavBackend> {
    const cfg: DavConfig | null = await SyncConfig.load();
    if (cfg === null || cfg.secret.length === 0) {
      throw new Error('还没有配置网盘');
    }
    return this.buildBackend(cfg);
  }

  /**
   * 列出所有能回滚的版本，**新的在前**。
   *
   * 代价是 N+1 次请求（一次列 `.history/`，每个应用一次）。这在**用户主动
   * 打开这个界面时**才发生，不在同步路径上，所以可以接受 —— 但别把它接到
   * 首页或者自动同步里。
   */
  async historyIndex(): Promise<HistoryEntry[]> {
    const backend: WebDavBackend = await this.backendOrThrow();
    const out: HistoryEntry[] = [];
    const apps: StorageEntry[] = await backend.list(HISTORY_DIR);
    for (const a of apps) {
      if (!a.isDir) {
        continue;
      }
      const entries: StorageEntry[] = await backend.list(`${HISTORY_DIR}/${a.name}`);
      for (const e of entries) {
        out.push({
          appId: a.name,
          name: e.name,
          // 代码版本是目录（`<时间戳>/` 里放着 index.html + manifest.json），
          // 数据版本是单个 `.json` 文件
          isCode: e.isDir,
          size: e.size
        } as HistoryEntry);
      }
    }
    // 条目名以 ISO 时间戳开头，字典序 = 时间序。倒过来让最新的排在最前
    out.sort((x: HistoryEntry, y: HistoryEntry) => (x.name < y.name ? 1 : (x.name > y.name ? -1 : 0)));
    return out;
  }

  /**
   * 把某个应用的数据还原到 `.history/` 里的某一版。
   *
   * ## 关键：**还原的行要盖上"现在"的时间戳**
   *
   * 直接写回原时间戳是不行的 —— 那些时间戳比当前的小，下一次合并里立刻
   * 又输给"当前这一版"，回滚等于没做，而且用户会以为按钮坏了。
   *
   * 盖上现在的时间戳，语义也说得通：**回滚不是"回到过去"，是"我现在就要
   * 这个内容"** —— 它是一次新的编辑，只是内容取自旧版本。
   *
   * ## 快照里没有的行要立墓碑
   *
   * 只写回快照里有的行是不够的：那一版之后**新建**的记录会留在本机，
   * 于是"回滚"之后数据比那个版本还多。该有的效果，是回到那一刻的样子。
   *
   * ## 只动本机，不动远端
   *
   * 还原之后本机的时间戳是最新的，下一次同步自然会把这份"新"内容推上去。
   * 直接去改远端会绕过合并，把另一台设备在这期间的改动抹掉。
   */
  async rollbackData(appId: string, name: string): Promise<number> {
    const backend: WebDavBackend = await this.backendOrThrow();
    const text: string | null = await backend.readText(`${HISTORY_DIR}/${appId}/${name}`);
    if (text === null) {
      throw new Error('这个版本在网盘上已经取不到了');
    }
    const parsed = parseSnapshot(text);
    if (parsed.snapshot === null) {
      throw new Error(`这一版读不了：${parsed.error}`);
    }
    const snap: AppSnapshot = parsed.snapshot;
    const now: string = nowIso();

    // ── 文档 ──
    const keep: Map<string, Row> = new Map<string, Row>();
    for (const r of snap.rows) {
      keep.set(rowKey(r), {
        collection: r.collection,
        id: r.id,
        createdAt: r.createdAt,
        updatedAt: now,
        // 快照里本来就是墓碑的，保持墓碑 —— 那一版里它确实是删掉的
        deleted: r.deleted,
        doc: r.doc
      } as Row);
    }
    // 本机有、快照里没有的 → 立墓碑（那一版之后新建的）
    for (const r of this.local.readRows(appId)) {
      if (!keep.has(rowKey(r)) && r.deleted === 0) {
        keep.set(rowKey(r), {
          collection: r.collection,
          id: r.id,
          createdAt: r.createdAt,
          updatedAt: now,
          deleted: 1,
          doc: r.doc
        } as Row);
      }
    }
    const rows: Row[] = Array.from(keep.values());
    const applied: number = await this.local.applyRows(appId, rows);

    // ── meta ──
    const puts: Record<string, string> = {};
    const deletes: string[] = [];
    const inSnap: Set<string> = new Set<string>();
    for (const m of snap.meta) {
      inSnap.add(m.key);
      // 值为空 = 那一版里这个键是删掉的
      if (m.value.length === 0) {
        deletes.push(m.key);
      } else {
        puts[m.key] = m.value;
      }
      await SyncState.put(metaTsKey(appId, m.key), now);
    }
    for (const k of Object.keys(await this.local.readMeta(appId))) {
      if (!inSnap.has(k)) {
        deletes.push(k);
        await SyncState.put(metaTsKey(appId, k), now);
      }
    }
    await this.local.applyMeta(appId, puts, deletes);

    // 本机的指纹变了（时间戳全刷新了），但远端的 etag 还没变 ——
    // **必须清掉账本**，否则下一次同步会认为"两侧都没动"而整个跳过，
    // 回滚就永远推不上去
    await SyncState.put(`fp.${appId}`, '');
    await SyncState.put(`etag.${appId}`, '');

    hilog.info(DOMAIN, TAG, '已还原 %{public}s 到 %{public}s：%{public}d 行',
      appId, name, applied);
    return applied;
  }

  /* ================= 单个应用 ================= */

  /**
   * 返回 `true` 表示动了数据，`false` 表示整个跳过（两侧都没变）。
   *
   * `remoteEtag` 是调用方**一次 PROPFIND 拿回来的全量**，这里只做查表 ——
   * 每个应用各列一次目录的话，10 个应用就是 10 次请求，稳态成本直接翻十倍。
   */
  private async syncOne(appId: string, backend: Backend,
    remoteEtag: Map<string, string>, report: SyncReport): Promise<boolean> {
    const fileName: string = `${appId}.json`;
    const remotePath: string = `${DATA_DIR}/${fileName}`;
    const etag: string = remoteEtag.get(appId) ?? '';
    const exists: boolean = remoteEtag.has(appId);

    const localFp: string = this.fingerprintOf(appId);
    const lastFp: string = await SyncState.get(`fp.${appId}`);
    const lastEtag: string = await SyncState.get(`etag.${appId}`);

    // **两侧都没动 → 连 GET 都不发。** 稳态成本靠的就是这一条
    if (exists && etag.length > 0 && etag === lastEtag && localFp === lastFp) {
      return false;
    }

    const remoteText: string | null = exists ? await backend.readText(remotePath) : null;
    let remote: AppSnapshot | null = null;
    if (remoteText !== null) {
      const parsed = parseSnapshot(remoteText);
      if (parsed.snapshot === null) {
        /*
         * **解析失败必须中止这个应用，绝不能当成空快照。**
         *
         * 当成空的话合并结果就是"本机全赢"，然后立刻把健康的本机数据盖到
         * 损坏的远端文件上 —— 用户手改坏的那份永久消失，而且他永远不会知道
         * 是哪一步丢的。
         */
        throw new Error(`${parsed.error}（已跳过，本机数据未动）`);
      }
      remote = parsed.snapshot;
    }

    /*
     * **应用本体先对齐，再合并数据。**
     *
     * 次序有讲究：合并出来的信封要写上"代码现在是什么版本"（`code.version` /
     * `code.updatedAt`），而那个值取决于刚才这一步谁赢了。反过来的话，
     * 信封里记的是**对齐之前**的版本，另一台设备读到会判错方向。
     */
    const code: CodeState = await this.syncCode(appId, backend, remote);

    const localSnap: AppSnapshot = await this.snapshotOf(appId);
    localSnap.codeVersion = code.version;
    localSnap.codeUpdatedAt = code.updatedAt;

    let currentEtag: string = etag;
    let currentRemote: AppSnapshot | null = remote;
    let currentText: string | null = remoteText;

    for (let attempt = 0; attempt < MAX_ATTEMPTS; attempt++) {
      const result: MergeResult = mergeSnapshot(localSnap, currentRemote);
      const text: string = canonical(result.merged);

      // 和远端逐字节相同 → 不写。省一次上传，也不产生没意义的 .history
      if (currentText !== null && text === currentText) {
        // 远端的文件不用写，但本机可能还得落地（比如本机落后、或附件缺字节），
        // 所以记一下这两个计数在调用前后差了多少
        const rowsBefore: number = report.rowsApplied;
        const assetsBefore: number = report.assetsApplied;
        await this.syncAssets(appId, backend, result.merged, report);
        await this.applyLocally(appId, result.merged, localSnap, report);
        report.conflicts += result.conflicts;
        await this.remember(appId, currentEtag, this.fingerprintOf(appId));
        /*
         * **真的动了东西才算"有变化"。**
         *
         * 这个返回值决定界面上那句「N 个应用有变化」。只因为"检查过了"
         * 就报有变化，用户看到的是"3 个应用有变化，0 行" —— 而他什么都没
         * 改，会以为自己的东西被动过。随包示例每次启动都被重铺一遍，
         * 每次同步都会走到这里，所以这句话每天都会看到。
         */
        return code.moved
          || report.rowsApplied > rowsBefore
          || report.assetsApplied > assetsBefore;
      }

      const w: WriteOutcome = await backend.writeText(remotePath, text,
        currentRemote === null ? '*' : currentEtag);

      if (w.ok) {
        // 顺序：先把旧版存进历史（`currentText` 就是被覆盖掉的那份），
        // **再对齐附件字节**，最后才落地本机和（附件）行。
        // 附件必须在写行之前传完 —— 见 syncAssets 的注释
        await this.snapshotHistory(appId, backend, currentText);
        await this.syncAssets(appId, backend, result.merged, report);
        await this.applyLocally(appId, result.merged, localSnap, report);
        report.conflicts += result.conflicts;
        // 写成功后重新拿 etag —— `WriteOutcome.etag` 在原实现里**永远是空串**，
        // 不能指望它
        await this.remember(appId, await this.etagOf(backend, fileName), this.fingerprintOf(appId));
        return true;
      }

      if (w.conflict) {
        // 另一台设备在中间写过了：**重读、重合并、再写**（不是重发同一个 body）
        hilog.info(DOMAIN, TAG, '%{public}s 遇到冲突，第 %{public}d 次重读',
          appId, attempt + 1);
        const reread: string | null = await backend.readText(remotePath);
        if (reread === null) {
          throw new Error('冲突后重读拿不到文件');
        }
        const parsed = parseSnapshot(reread);
        if (parsed.snapshot === null) {
          throw new Error(`冲突后重读：${parsed.error}`);
        }
        currentRemote = parsed.snapshot;
        currentText = reread;
        currentEtag = await this.etagOf(backend, fileName);
        continue;
      }

      throw new Error(`写入被拒（HTTP ${w.code}）`);
    }
    throw new Error(`冲突重试 ${MAX_ATTEMPTS} 次仍未成功`);
  }

  /**
   * 合并结果落地到本机。**远端接受了才走到这里。**
   *
   * 只提交**真的变了的行**：合并结果里绝大多数行和本机一模一样，全提交的话
   * 一次同步会写上几千条什么都没改的 UPDATE —— 慢，而且平白让库变脏。
   */
  private async applyLocally(appId: string, merged: AppSnapshot,
    localSnap: AppSnapshot, report: SyncReport): Promise<void> {
    const before: Map<string, Row> = new Map<string, Row>();
    for (const r of localSnap.rows) {
      before.set(rowKey(r), r);
    }
    const changedRows: Row[] = [];
    for (const r of merged.rows) {
      const b: Row | undefined = before.get(rowKey(r));
      if (b === undefined || b.updatedAt !== r.updatedAt
        || b.deleted !== r.deleted || b.doc !== r.doc) {
        changedRows.push(r);
      }
    }
    report.rowsApplied += await this.local.applyRows(appId, changedRows);

    const puts: Record<string, string> = {};
    const deletes: string[] = [];
    for (const m of merged.meta) {
      // 值为空 = 这个键被删过（墓碑），见 SyncMerge.parseSnapshot
      if (m.value.length === 0) {
        deletes.push(m.key);
      } else if (localSnapMeta(localSnap, m.key) !== m.value) {
        puts[m.key] = m.value;
      }
    }
    await this.local.applyMeta(appId, puts, deletes);

    // ── 附件行 ──
    // **只落"字节已经在本机"的那些。** 远端有行、字节却没传下来的，这一轮
    // 不写行 —— 写了就是一条指向不存在文件的记录，`assets.list()` 列得出来、
    // 点开读不到。宁可这一轮少一条，下一轮补。
    // 墓碑例外：它本来就不该有字节。
    const beforeAssets: Map<string, AssetRow> = new Map<string, AssetRow>();
    for (const a of localSnap.assets) {
      beforeAssets.set(a.id, a);
    }
    const changedAssets: AssetRow[] = [];
    for (const a of merged.assets) {
      const b: AssetRow | undefined = beforeAssets.get(a.id);
      if (b !== undefined && b.updatedAt === a.updatedAt && b.deleted === a.deleted) {
        continue;
      }
      if (a.deleted === 0 && !this.local.hasAsset(appId, a.id)) {
        hilog.warn(DOMAIN, TAG, '附件的字节还没到，先不写这一行：%{public}s/%{public}s',
          appId, a.id);
        continue;
      }
      changedAssets.push(a);
    }
    report.assetsApplied += await this.local.applyAssets(appId, changedAssets);
  }

  /* ================= 附件 ================= */

  /**
   * 把附件字节对齐。
   *
   * ## 为什么行和字节必须一起搬
   *
   * `lian_assets` 里只有元数据，**字节在文件系统上**。两者分开搬的话，中途
   * 失败就会留下一条**指向不存在文件的行** —— `assets.list()` 列得出来、
   * 点开读不到内容。那种坏法看起来像数据丢了，比"还没同步"严重得多。
   *
   * 所以顺序是：**先落字节，再写行**。行在 `applyLocally` 里落，而那里会
   * 跳过"字节还没到"的那些。
   *
   * ## 远端附件文件只增不删
   *
   * 墓碑（`_deleted = 1`）只让各设备删掉**本机**那份字节，不删远端的文件。
   * 删远端是破坏性的，而且"另一台还没同步的设备会把文件传回来"这种情况会让
   * 它很难推理。代价是网盘上会留下不再引用的文件 —— 将来需要一个明确的
   * "清理云端"动作，而不是让同步顺手删。
   */
  private async syncAssets(appId: string, backend: Backend,
    merged: AppSnapshot, report: SyncReport): Promise<void> {
    const dir: string = `${ASSETS_DIR}/${appId}`;
    const remote: Map<string, number> = new Map<string, number>();
    for (const e of await backend.list(dir)) {
      if (!e.isDir) {
        remote.set(e.name, e.size);
      }
    }

    // ── 先拉：本机缺字节的 ──
    for (const a of merged.assets) {
      if (a.deleted !== 0) {
        // 墓碑：本机那份字节该释放就释放，远端不动
        if (this.local.hasAsset(appId, a.id)) {
          this.local.deleteAssetBytes(appId, a.id);
        }
        continue;
      }
      if (!this.local.hasAsset(appId, a.id) && remote.has(a.id)) {
        await this.pullAsset(appId, a.id, a.bytes,
          remote.get(a.id) as number, backend);
        report.assetsDown++;
      }
    }

    // ── 再推：远端缺的 ──
    // 放在拉之后，是为了让刚拉下来的那些不会被这一轮又推回去
    for (const a of merged.assets) {
      if (a.deleted !== 0 || remote.has(a.id)) {
        continue;
      }
      if (this.local.hasAsset(appId, a.id)) {
        await this.pushAsset(appId, a.id, backend);
        report.assetsUp++;
      }
    }
  }

  /**
   * 从远端拉一个附件。
   *
   * ## 三重复核
   *
   * 三个数应当一致：**数据库记的字节数**（`lian_assets.bytes`）、
   * **远端 PROPFIND 报的大小**、**实际收到的长度**。对不上就抛，不落盘 ——
   * 传了一半的文件写进去，会变成一张打不开的图片，而同步那边显示"成功"。
   */
  private async pullAsset(appId: string, id: string, expectBytes: number,
    remoteSize: number, backend: Backend): Promise<void> {
    const bytes: Uint8Array | null =
      await backend.readBytes(`${ASSETS_DIR}/${appId}/${id}`);
    if (bytes === null) {
      throw new Error(`附件拉不下来：${id}`);
    }
    if (expectBytes > 0 && bytes.length !== expectBytes) {
      throw new Error(`附件大小和记录对不上：${id} 记录 ${expectBytes}，收到 ${bytes.length}`);
    }
    if (remoteSize > 0 && bytes.length !== remoteSize) {
      throw new Error(`附件大小和远端报的对不上：${id} 远端 ${remoteSize}，收到 ${bytes.length}`);
    }
    this.local.writeAssetBytes(appId, id, bytes);
  }

  /**
   * 把一个附件推上去。
   *
   * **无条件写**，不用 `If-None-Match`：附件的 id 是内容寻址的（`assetId`
   * 全局唯一），两台设备不可能生成同一个 id —— 真撞上了，那两份内容也是
   * 同一份，覆盖掉没有任何损失。走条件写反而多一次存在性检查。
   */
  private async pushAsset(appId: string, id: string, backend: Backend): Promise<void> {
    const bytes: Uint8Array | null = this.local.readAssetBytes(appId, id);
    if (bytes === null) {
      return;      // 读不到就不推，下一轮再说
    }
    await backend.ensureDirs([ASSETS_DIR, `${ASSETS_DIR}/${appId}`]);
    const w: WriteOutcome = await backend.writeBytes(
      `${ASSETS_DIR}/${appId}/${id}`, bytes, '');
    if (!w.ok) {
      throw new Error(`附件传不上去：${id}（HTTP ${w.code}）`);
    }
  }

  /* ================= 快照 ================= */

  /** 把本机这一侧凑成一个快照 */
  private async snapshotOf(appId: string): Promise<AppSnapshot> {
    const rows: Row[] = this.local.readRows(appId);
    const raw: Record<string, string> = await this.local.readMeta(appId);
    const manifest: AppManifest | null = this.registry.readManifest(appId);

    const meta: MetaEntry[] = [];
    const keys: string[] = Object.keys(raw);
    for (let i = 0; i < keys.length; i++) {
      // 影子时间戳：应用自己的 preferences 里**没有任何时间信息**
      // （MetaApi 存的就是裸的键值对），所以容器另存一份才能做 LWW
      let ts: string = await SyncState.get(metaTsKey(appId, keys[i]));
      if (ts.length === 0) {
        /*
         * **老数据没有时间戳 —— 现场盖一个"当前时刻"并立刻存下来。**
         *
         * 这条只会在第一次同步时走到（之后每个键都有真时间戳了）。它的后果是
         * 有界的、一次性的：那一刻两边都有这个键的话，**最后同步的那台设备赢**。
         *
         * 写在这里是为了让以后看到"某个键的值莫名其妙变成另一台设备的了"的人
         * 知道去哪找 —— 而不是当成 LWW 算错了。
         */
        ts = new Date().toISOString();
        await SyncState.put(metaTsKey(appId, keys[i]), ts);
      }
      meta.push({ key: keys[i], value: raw[keys[i]], ts: ts });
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
    };
  }

  /* ================= 应用本体（代码） =================
   *
   * 远端是 `apps/<appId>/manifest.json` + `index.html`，**和本机磁盘上的布局
   * 一一对应**（`filesDir/apps/{appId}/`）。所以"恢复一个应用"就是把两个文件
   * 写回去，不需要任何转换。
   *
   * ## 判定方向：版本号优先，mtime 只做仲裁
   *
   * 先比 `manifest.json` 的 `version`（相同就不折腾）。不同才用本机文件的
   * mtime 和远端信封里的 `code.updatedAt` 比大小。
   *
   * **这个次序不能反。** mtime 在重装之后完全不可靠 —— 沙箱被清掉重建，
   * 每个文件的 mtime 都是"重装那一刻"，于是本机永远"更新"，会把远端
   * 覆盖掉。版本号是应用自己声明的，不随重装变。
   */

  /**
   * 把应用本体对齐。返回**对齐之后**代码的版本和时间。
   *
   * `remote` 是刚解析出来的远端信封（可能为 null = 远端还没有这个应用）。
   */
  private async syncCode(appId: string, backend: Backend,
    remote: AppSnapshot | null): Promise<CodeState> {
    const remoteState: CodeState = remote === null
      ? { version: '', updatedAt: '', moved: false }
      : { version: remote.codeVersion, updatedAt: remote.codeUpdatedAt, moved: false };

    /*
     * **内置应用不参与本体同步。**
     *
     * 它的代码在安装包里（`rawfile/apps/`），每次启动按需铺到沙箱。把它也
     * 传上去、再在别的设备上下回来，只会**用一个旧版本顶掉新版本** ——
     * 因为 mtime 在重装/重铺之后完全不可靠，仲裁很容易判错方向。
     *
     * 而且没有意义：新设备装上奁，内置应用本来就在。要同步的是**导入的**
     * 那些应用。`importedAt` 为空的就是内置的（见 AppManifest 的定义）。
     *
     * 数据照同步 —— 内置应用的数据是用户自己的。
     */
    const manifest: AppManifest | null = this.registry.readManifest(appId);
    if (manifest === null || manifest.importedAt.length === 0) {
      return remoteState;
    }

    const localHtml: string | null = this.local.readAppFile(appId, 'index.html');
    if (localHtml === null) {
      /*
       * 本机没有这个应用的代码 —— 应用被移除了，但数据还在（`remove` 是
       * 保留数据的）。**这时绝不动远端的代码。**
       *
       * 动了的话，另一台设备上那个应用就没了；而这台设备只是"不想要了"，
       * 没道理牵连别的设备。要真删，得有一个明确的"连云端一起清掉"的动作。
       */
      return remoteState;
    }

    const localManifest: string = this.local.readAppFile(appId, 'manifest.json') ?? '';
    const localVersion: string = versionOf(localManifest);
    const localHash: string = hashOf(localManifest);
    const localMs: number = Math.max(
      this.local.appFileMtime(appId, 'index.html'),
      this.local.appFileMtime(appId, 'manifest.json'));

    const remoteManifest: string | null = await backend.readText(
      appPath(appId, 'manifest.json'));

    // ── 远端还没有 → 上传。这是"新应用第一次同步"走的路 ──
    if (remoteManifest === null) {
      return await this.uploadCode(appId, backend, localHtml, localManifest);
    }

    /*
     * 两侧都没动过就整个跳过。
     *
     * 少了这一步会出问题：上传时我们会把 `code.updatedAt` 设成"现在"，
     * 那个时刻**晚于**本机文件的 mtime —— 下一次同步比时间就会发现"远端更新"，
     * 于是把自己刚传上去的东西下回来，来回打转。
     * 所以要用账本记住"上次同步完两边各是什么样"，都不变就不比。
     */
    const localFp: string = this.localCodeFp(appId);
    const remoteIso: string = remoteState.updatedAt;
    if (await SyncState.get(`codeFp.${appId}`) === localFp
      && await SyncState.get(`codeIso.${appId}`) === remoteIso) {
      return remoteState;
    }

    const remoteMs: number = remoteIso.length > 0 ? Date.parse(remoteIso) : 0;
    const remoteValid: boolean = !Number.isNaN(remoteMs) && remoteMs > 0;

    /*
     * ── 两侧是不是同一份代码 ──
     *
     * 判据的演进值得留个记录。
     *
     * 原来只比 `version`（计划 §3.4 定的是"版本号相同 → 内容视为相同"）。
     * 那个想法**本身没错** —— 它省掉一次下载，是个便宜的等价判断。错在
     * 喂给它的版本号：三个导入器都写死 `1.0.0`，所以这条规则对**每一个**
     * 导入的应用永远成立，后果是"应用第一次传上云端之后，代码再也不会更新"。
     * 症状是"我明明改了 `.html` 重新导入，另一台设备上还是旧的"，而且
     * 两台设备各自以为自己是对的。（相册示例和这份 slides 都中过招。）
     *
     * 现在比**内容指纹**（导入时算好写进 manifest）。规则没变 —— 换了个
     * 真正会变的凭据，而且比版本号更准：版本号是作者声明的，指纹是算出来的。
     *
     * 判断本身在 `sameCode()` 里，有离线对拍（那条"一侧有指纹一侧没有"
     * 的分支是个死锁陷阱，注释在那边）。
     */
    if (sameCode(localHash, hashOf(remoteManifest), localVersion, versionOf(remoteManifest))) {
      await SyncState.put(`codeFp.${appId}`, localFp);
      await SyncState.put(`codeIso.${appId}`, remoteIso);
      return remoteState;
    }

    // ── 远端更新 → 下载 ──
    if (remoteValid && remoteMs > localMs) {
      const html: string | null = await backend.readText(appPath(appId, 'index.html'));
      if (html === null) {
        throw new Error('远端有 manifest.json 却没有 index.html');
      }
      // 覆盖本机之前先把本机这一版存进历史 —— 和数据的 .history 是同一个道理
      await this.snapshotCodeHistory(appId, backend, localHtml, localManifest);
      this.local.writeAppFile(appId, 'index.html', html);
      this.local.writeAppFile(appId, 'manifest.json', remoteManifest);
      const state: CodeState = { version: versionOf(remoteManifest), updatedAt: remoteIso,
        moved: true };
      // 刚把远端的 manifest 写到本机，所以这时候读本机就是读远端那份
      await SyncState.put(`codeFp.${appId}`, this.localCodeFp(appId));
      await SyncState.put(`codeIso.${appId}`, remoteIso);
      hilog.info(DOMAIN, TAG, '%{public}s 的应用本体已更新到 %{public}s',
        appId, state.version);
      return state;
    }

    // ── 本机更新 → 上传 ──
    return await this.uploadCode(appId, backend, localHtml, localManifest,
      remoteManifest, remoteIso);
  }

  /** 上传本机的应用本体。`oldManifest`/`oldIso` 只有覆盖已有代码时才给 */
  private async uploadCode(appId: string, backend: Backend, html: string,
    manifest: string, oldManifest: string | null = null,
    oldIso: string = ''): Promise<CodeState> {
    if (oldManifest !== null) {
      // 覆盖前把远端那一版存进历史。读不到 index.html 就算了 ——
      // 少一个后悔的机会，不该让整轮同步失败
      const oldHtml: string | null = await backend.readText(appPath(appId, 'index.html'));
      if (oldHtml !== null) {
        await this.snapshotCodeHistory(appId, backend, oldHtml, oldManifest);
      }
    }

    await backend.ensureDirs([APPS_DIR, `${APPS_DIR}/${appId}`]);
    const w1: WriteOutcome = await backend.writeText(
      appPath(appId, 'manifest.json'), manifest, oldManifest === null ? '*' : '');
    if (!w1.ok) {
      throw new Error(`上传 manifest.json 失败（HTTP ${w1.code}）`);
    }
    const w2: WriteOutcome = await backend.writeText(
      appPath(appId, 'index.html'), html, '');
    if (!w2.ok) {
      throw new Error(`上传 index.html 失败（HTTP ${w2.code}）`);
    }

    const state: CodeState = { version: versionOf(manifest), updatedAt: nowIso(), moved: true };
    await SyncState.put(`codeFp.${appId}`, this.localCodeFp(appId));
    await SyncState.put(`codeIso.${appId}`, state.updatedAt);
    return state;
  }

  /** 把一版应用本体存进 `.history/<appId>/<时间戳>/` */
  private async snapshotCodeHistory(appId: string, backend: Backend,
    html: string, manifest: string): Promise<void> {
    try {
      const stamp: string = new Date().toISOString().replace(/[:.]/g, '-');
      const dir: string = `${HISTORY_DIR}/${appId}/${stamp}`;
      await backend.ensureDirs([dir]);
      await backend.writeText(`${dir}/index.html`, html, '');
      await backend.writeText(`${dir}/manifest.json`, manifest, '');
      await this.pruneHistory(appId, backend);
    } catch (err) {
      // 和数据那边同一个原则：存历史失败不该让同步失败
      hilog.warn(DOMAIN, TAG, '存应用本体历史失败 %{public}s：%{public}s',
        appId, describe(err));
    }
  }

  /**
   * 只留最近 `HISTORY_KEEP` 版，多的删掉。
   *
   * ## 为什么必须清
   *
   * 每存一份快照就是**一次完整的上传**。不清的话，每次内容变化的上传量翻倍，
   * 而且**无限增长** —— 坚果云免费版每月只有 1GB 上传额度，这个账迟早要来。
   *
   * ## 排序靠文件名
   *
   * 条目名以 ISO 时间戳开头（`2026-10-08T02-56-50-536Z`），字典序就是时间序，
   * 直接 `sort()` 就够。数据和代码两种历史共用这一个目录，代码那种是
   * `<时间戳>/` 子目录 —— 名字同样以时间戳开头，所以混在一起排也是对的。
   *
   * 清理失败**不影响同步**：多留几版只是多占地方，不是错误。
   */
  private async pruneHistory(appId: string, backend: Backend): Promise<void> {
    try {
      const entries: StorageEntry[] = await backend.list(`${HISTORY_DIR}/${appId}`);
      const names: string[] = [];
      for (const e of entries) {
        names.push(e.name);
      }
      names.sort();
      while (names.length > HISTORY_KEEP) {
        const victim: string = names.shift() as string;
        const ok: boolean = await backend.remove(`${HISTORY_DIR}/${appId}/${victim}`);
        if (!ok) {
          // 删不掉就到此为止。继续往下删会变成"每一版都删不掉、还每次多发
          // 一个请求"，白白烧配额
          hilog.warn(DOMAIN, TAG, '旧快照删不掉，停止清理：%{public}s', victim);
          return;
        }
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, '清理历史失败 %{public}s：%{public}s', appId, describe(err));
    }
  }

  /* ================= 账本 =================
   *
   * 存的是"上次同步完两侧各是什么样"，**只用来决定"要不要连"，
   * 不用来决定"同步什么"**。
   *
   * 这个区别很重要：合并永远是 `(本机, 远端)` 的纯函数，和这里存了什么无关。
   * 把这些键全删掉，最坏的后果只是下一次全量跑一遍，结果一样。
   *
   * 一旦让它参与"同步什么"的判断，中断恢复就不再收敛了 —— 那是唯一能把
   * 整套设计搞坏的东西。
   */

  private async remember(appId: string, etag: string, fp: string): Promise<void> {
    await SyncState.put(`etag.${appId}`, etag);
    await SyncState.put(`fp.${appId}`, fp);
  }

  /**
   * 本机这一侧变没变。**必须把应用本体也算进去。**
   *
   * 第一版只算了文档和附件，于是：数据没变的那些应用在 `syncOne` 开头就整个
   * 返回了，`syncCode` **根本不会被调到** —— 表现是"同步完成，17 个全部跳过"，
   * 而你网盘上的 `apps/` 一直是空的，看不出哪里不对。
   *
   * 跳过判据的含义是"两侧都没动过"。代码是两侧状态的一部分，不算进去的话
   * 它就成了一个永远不会被检查的东西。
   */
  private fingerprintOf(appId: string): string {
    return `${this.local.docFingerprint(appId)}/${this.local.assetFingerprint(appId)}`
      + `/${this.codeFingerprintOf(appId)}`;
  }

  /**
   * 应用本体的指纹。**内置应用恒为 `-`**。
   *
   * 内置的代码在安装包里、每次启动按需铺到沙箱，mtime 每次都可能变 ——
   * 把它算进指纹的话，每次启动都"有变化"，跳过就永远失效了。
   * 而它们本来也不参与本体同步（见 `syncCode` 里那段）。
   */
  private codeFingerprintOf(appId: string): string {
    const m: AppManifest | null = this.registry.readManifest(appId);
    if (m === null || m.importedAt.length === 0) {
      return '-';
    }
    return this.localCodeFp(appId);
  }

  /**
   * 本机这一侧**代码**的指纹。写进账本（`codeFp.<appId>`）和上面那个
   * 跳过判据用的是同一个值，所以只有这一个地方算它。
   *
   * 优先用内容指纹。除了"更准"，它还顺手消掉了一类噪声：**随包示例每次
   * 启动都会被重铺一遍**，mtime 每次都变。靠 mtime 的话每次启动都要重新
   * 比一轮；靠内容指纹的话，内容没变就是没变。
   *
   * 老 manifest 没有 `contentHash` → 退回 `mtime|version`，也就是原来的行为。
   */
  private localCodeFp(appId: string): string {
    const m: AppManifest | null = this.registry.readManifest(appId);
    const version: string = m === null ? '' : m.version;
    if (m !== null && m.contentHash.length > 0) {
      return `${m.contentHash}|${version}`;
    }
    return `${Math.max(this.local.appFileMtime(appId, 'index.html'),
      this.local.appFileMtime(appId, 'manifest.json'))}|${version}`;
  }

  private async etagOf(backend: Backend, fileName: string): Promise<string> {
    const entries: StorageEntry[] = await backend.list(DATA_DIR);
    for (const e of entries) {
      if (e.name === fileName) {
        return e.etag;
      }
    }
    return '';
  }

  private async etagMap(backend: Backend): Promise<Map<string, string>> {
    const map: Map<string, string> = new Map<string, string>();
    const entries: StorageEntry[] = await backend.list(DATA_DIR);
    for (const e of entries) {
      if (!e.isDir && e.name.endsWith('.json')) {
        map.set(e.name.substring(0, e.name.length - 5), e.etag);
      }
    }
    return map;
  }

  /* ================= 目录与标记 ================= */

  /**
   * 准备好远端目录，并确认**这块地是我们的**。
   *
   * 目标目录已存在、非空、但标记不是我们写的 → **中止，一个字都不写**。
   * 用户填错路径（比如填成"我的文档"）时，这拦住的是他一整片文件被打乱。
   */
  private async ensureRoot(backend: Backend): Promise<void> {
    const marker: string | null = await backend.readText(MARKER);
    if (marker !== null) {
      if (marker.indexOf(MARKER_FORMAT) < 0) {
        throw new Error('目标目录里已经有一个不认识的 lian-sync.json。' +
          '为免弄乱你的文件，同步已中止 —— 换一个目录名再试。');
      }
      return;
    }

    const existing: StorageEntry[] = await backend.list('');
    if (existing.length > 0) {
      /*
       * **把实际看到的东西列出来。**
       *
       * 只说"目录不是空的"的话，用户去网盘一看是个空目录，于是不知道信谁 ——
       * 而这条报错本来是为了让他放心（"我没动你的东西"），结果反而让他怀疑。
       * 列出条目名，他就能自己判断那是什么、要不要换个目录名。
       */
      const names: string[] = [];
      for (const e of existing) {
        names.push(e.name + (e.isDir ? '/' : ''));
      }
      throw new Error(`目标目录里已经有 ${existing.length} 项（${names.join('、')}），` +
        `而且没有奁的标记文件。为免弄乱你的文件，同步已中止 —— 换个目录名再试。`);
    }

    await backend.ensureDirs(['', DATA_DIR, APPS_DIR, HISTORY_DIR]);
    const w: WriteOutcome = await backend.writeText(MARKER,
      `{"format":"${MARKER_FORMAT}","v":${SNAPSHOT_VERSION}}`, '*');
    if (!w.ok) {
      throw new Error(`建标记文件失败（HTTP ${w.code}）`);
    }
  }

  /* ================= 辅助 ================= */

  /**
   * 要处理的 appId = 本机装了的 ∪ 本机有数据的 ∪ 远端有的。
   *
   * ⚠️ **枚举不出"只写过 meta、从没写过文档"的应用**：这份 SDK 没有
   * `getAllPreferences` 之类能列出全部 preferences 的接口。这种应用如果又被
   * 移除了，它的 meta 就永远同步不出去。边界有限，记在这里免得以后当成 bug 查。
   */
  private appIds(remoteEtag: Map<string, string>): string[] {
    const set: Set<string> = new Set<string>();
    try {
      const manifests: AppManifest[] = this.registry.scan();
      for (const m of manifests) {
        set.add(m.appId);
      }
    } catch (err) {
      hilog.warn(DOMAIN, TAG, '扫描应用失败：%{public}s', describe(err));
    }
    for (const id of this.local.docAppIds()) {
      set.add(id);
    }
    for (const id of remoteEtag.keys()) {
      set.add(id);
    }
    return Array.from(set.values());
  }

  /* ================= 版本历史 ================= */

  /**
   * 覆盖远端之前，先把**旧的那一份**存进 `.history/`。
   *
   * 这就是冲突安全网：LWW 裁决掉的那一版始终躺在这里，能捞回来。也正因为
   * 有它，冲突策略才可以保持简单（比时间戳），不必去做字段级合并那种
   * 又复杂又难验证的东西。
   */
  private async snapshotHistory(appId: string, backend: Backend,
    oldText: string | null): Promise<void> {
    if (oldText === null || oldText.length === 0) {
      return;      // 之前就没有，没什么可存的
    }
    try {
      const stamp: string = new Date().toISOString().replace(/[:.]/g, '-');
      await backend.ensureDirs([`${HISTORY_DIR}/${appId}`]);
      await backend.writeText(`${HISTORY_DIR}/${appId}/${stamp}.json`, oldText, '');
      await this.pruneHistory(appId, backend);
    } catch (err) {
      // 存历史失败**不能让整轮同步失败** —— 数据本身已经正确地写完了。
      // 这只是少了一个后悔的机会，不是丢了数据
      hilog.warn(DOMAIN, TAG, '存历史快照失败 %{public}s：%{public}s', appId, describe(err));
    }
  }
}

/* ================= 模块级小工具 ================= */

/** 应用本体当前是什么版本、什么时候变成这样的 */
interface CodeState {
  version: string;
  /** ISO。对不上时是空串 */
  updatedAt: string;
  /**
   * 这一轮**真的动了代码没有**（上传或下载）。
   *
   * 界面上的「N 个应用有变化」和这个有关：光"检查过了"不算有变化。
   * 少了这个字段的话，随包示例每次启动被重铺一遍、下一步同步就会报
   * "3 个应用有变化"，而实际上一个字节都没写 —— 用户会以为自己的东西
   * 被动过。
   */
  moved: boolean;
}

/** 远端某个应用文件的路径 */
function appPath(appId: string, name: string): string {
  return `${APPS_DIR}/${appId}/${name}`;
}

/**
 * 从 `manifest.json` 原文里取 `version`。
 *
 * 手写正则而不是 `JSON.parse`：这个文件是**远端来的**，可能被改坏。
 * `JSON.parse` 抛异常的话整个应用的本体同步就中断了，而这里只需要一个字符串 ——
 * 取不到就当空串，走"版本判不出来"的分支（用 mtime 仲裁），比抛出去好。
 */
function versionOf(manifest: string): string {
  const m: RegExpMatchArray | null = manifest.match(/"version"\s*:\s*"([^"]*)"/);
  return m === null ? '' : m[1];
}

/** 本机快照里某个 meta 键的值。没有就返回 null（和空串区分开） */
function localSnapMeta(snap: AppSnapshot, key: string): string | null {
  for (const m of snap.meta) {
    if (m.key === key) {
      return m.value;
    }
  }
  return null;
}

/**
 * 把异常翻成人话。
 *
 * `JSON.stringify(new Error('x'))` 得到的是 `{}` —— Error 的属性不可枚举。
 * 这个坑让咿呀毅芽那边一整轮排查走在错方向上（日志里只有一个 `{}`），
 * 所以凡是要记错误的地方都走这个。
 */
function describe(e: Object): string {
  if (e instanceof Error) {
    return e.message;
  }
  return JSON.stringify(e);
}
