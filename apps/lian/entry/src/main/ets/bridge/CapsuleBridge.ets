import { relationalStore } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { RdbManager } from '../db/RdbManager';
import { errMessage, ok, fail } from './Payload';
import { CollectionApi } from './CollectionApi';
import { AssetApi } from './AssetApi';
import { MetaApi } from './MetaApi';
import { LocalStorageApi } from './LocalStorageApi';
import { FileExporter, SaveOutcome } from '../services/FileExporter';
import { BentoUpdater } from '../services/BentoUpdater';
import { AppFormat } from '../services/AppRegistry';

/**
 * 结果送达函数：由宿主注入，负责把结果送回 H5。
 * 签名是 (回调 ID, JSON 文本)，宿主实现里用 controller.runJavaScript 调用页面的
 * `window.__capsuleDeliver(id, json)`。
 */
export type Delivery = (callbackId: string, json: string) => void;

/** `fileSave` 的入参。字段都可选 —— 解析后再逐项校验，缺什么报什么。 */
interface SaveRequest {
  name?: string;
  mime?: string;
  data?: string;
}

/** Bento 文档内更新：垫片从下载到的完整文档里抽出的运行时块。 */
interface BentoApplyRequest {
  rt?: string;
  css?: string;
}

/**
 * 注入到 H5 的桥接对象，全局名 `capsuleBridge`。
 *
 * ## 为什么是"同步方法 + 回调"而不是 async/await
 *
 * 最初按文档 §3.2 写成 `async method(payload): Promise<string>` 并登记进
 * `asyncMethodList`。真机实测（Mate 60 Pro / API 26）**完全不工作**：
 *
 *   对照实验 —— 同一个对象、同一个注册时机、同一个页面：
 *     ping()       → 'pong' (string)     ← 同步方法，值正确送达
 *     pingAsync()  → 0      (number)     ← 异步方法，Promise 被丢弃，返回了个 0
 *
 * 也就是说 ArkWeb 的 asyncMethodList 在这个版本上既不返回 Promise、也不
 * 返回方法的结果，而是给一个状态码。文档里只有一句 "The async method of the
 * application side JavaScript object participating in the registration."，
 * 没有说明返回值语义。
 *
 * 所以改成不依赖这个机制：**所有方法都是同步的**，调用的瞬间就把活派下去、
 * 立刻返回，结果算完再通过 `runJavaScript` 主动送回页面。JS 侧用回调 ID
 * 把 Promise 兑现起来。这条路径只用到 `methodList` + `runJavaScript`，
 * 两者在实测中都可靠。
 *
 * 附带的好处：不再需要在 methodList / asyncMethodList 之间挑选，所有方法
 * 走同一条路，少一类"登记错列表就静默失效"的坑。
 */
export class CapsuleBridge {
  private appId: string;
  private collections: CollectionApi;
  private assets: AssetApi;
  private meta: MetaApi;
  private localStore: LocalStorageApi;
  private exporter: FileExporter;
  /** 应用显示名。导出时用来顶替 H5 给的占位名，见 betterName。 */
  private appName: string;
  /** 应用格式；Bento 文档内更新要靠它判断 */
  private format: string;
  /** Bento 运行时原地替换；只对 BENTO 应用有效 */
  private bentoUpdater: BentoUpdater;
  private db: RdbManager;
  /** 宿主注入。默认丢弃，避免未接线时抛异常掩盖真正的错误。 */
  private delivery: Delivery = (_id: string, _json: string): void => {};

  constructor(appId: string, db: RdbManager, collections: CollectionApi,
    assets: AssetApi, meta: MetaApi, localStore: LocalStorageApi,
    exporter: FileExporter, appName: string, format: string,
    bentoUpdater: BentoUpdater) {
    this.appId = appId;
    this.db = db;
    this.collections = collections;
    this.assets = assets;
    this.meta = meta;
    this.localStore = localStore;
    this.exporter = exporter;
    this.appName = appName;
    this.format = format;
    this.bentoUpdater = bentoUpdater;
  }

  /** 由 AppRunner 在注册前调用，接上回传通道。 */
  setDelivery(fn: Delivery): void {
    this.delivery = fn;
  }

  /**
   * 统一的派发：跑 Promise，把结果或错误送到回调 ID。
   *
   * 各 Api 已经自己把异常转成 `{ok:false,...}` 信封了，这里再兜一层是防
   * 它们本身出意外（比如构造参数不合法直接抛）—— 那种情况下回调永远不来，
   * H5 侧只能等到超时，排查起来很痛苦。
   */
  private dispatch(callbackId: string, task: Promise<string>): void {
    task.then((result: string) => {
      this.delivery(callbackId, result);
    }).catch((err: Object) => {
      this.delivery(callbackId,
        `{"ok":false,"error":"bridge_error","message":${JSON.stringify(errMessage(err))}}`);
    });
  }

  // ---------- collection ----------

  collectionInsert(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.collections.insert(this.appId, payload));
  }

  collectionFind(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.collections.find(this.appId, payload));
  }

  collectionFindOne(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.collections.findOne(this.appId, payload));
  }

  collectionUpdate(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.collections.update(this.appId, payload));
  }

  collectionDelete(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.collections.remove(this.appId, payload));
  }

  collectionCount(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.collections.count(this.appId, payload));
  }

  // ---------- assets ----------

  assetAdd(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.assets.add(this.appId, payload));
  }

  assetList(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.assets.list(this.appId, payload));
  }

  assetGetMeta(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.assets.getMeta(this.appId, payload));
  }

  assetReadBytes(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.assets.readBytes(this.appId, payload));
  }

  assetDelete(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.assets.remove(this.appId, payload));
  }

  assetDeleteAll(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.assets.deleteAll(this.appId, payload));
  }

  // ---------- 导出 ----------

  /**
   * 把 H5 产生的文件存到用户选的位置。
   *
   * payload: `{ name, mime, data }`，data 是 **base64**。
   *
   * 为什么走 base64 而不是别的：桥接只能传字符串，而这里要传的可能是任意
   * 二进制（图片、PDF、SQLite 文件）。base64 是唯一能把任意字节可靠塞进
   * JSON 字符串的办法。代价是 4/3 的体积和一次编解码 —— 见 FileExporter
   * 里的体积上限说明。
   *
   * mime 现在没用到，但留在协议里：将来要在保存框上做类型过滤时得靠它，
   * 那时候再改协议就意味着 H5 和容器要同时升级。
   */
  fileSave(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.doSave(payload));
  }

  private async doSave(payload: string): Promise<string> {
    let name: string = 'export.bin';
    let data: string = '';
    try {
      const req: SaveRequest = JSON.parse(payload) as SaveRequest;
      if (req.name !== undefined && req.name !== null && req.name.length > 0) {
        name = req.name;
      }
      if (req.data !== undefined && req.data !== null) {
        data = req.data;
      }
    } catch (err) {
      return fail('bad_request', 'fileSave 的 payload 解析不了');
    }
    if (data.length === 0) {
      return fail('bad_request', 'fileSave 没有内容可存');
    }

    const r: SaveOutcome = await this.exporter.saveBase64(this.betterName(name), data);
    // **必须裹信封。** 垫片只解 `{ok:true, data}` 这一种形状，返回裸对象会被
    // 判成"桥接拒绝了这次调用" —— 真机上就踩到了：文件其实存下来了
    // （文件管理器里能看到），但应用收到的是错误，于是它认为自己没保存成功，
    // "未保存"标记一直挂着。**存了却告诉应用没存**，比存失败还糟。
    return ok(JSON.stringify(r));
  }

  /**
   * Bento 文档内更新：垫片把新运行时块交进来，原地写回当前文档。
   *
   * payload: `{ rt, css }`，两个都是完整的 `<script ...>...</script>` 块。
   * 只换运行时，不碰 #bento-doc —— 文档内容由容器侧校验后原样保留。
   */
  bentoApplyRuntime(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.doApplyBento(payload));
  }

  private async doApplyBento(payload: string): Promise<string> {
    if (this.format !== AppFormat.BENTO) {
      return fail('bad_request', '这个应用不是 Bento 文档');
    }
    let rt: string = '';
    let css: string = '';
    try {
      const req: BentoApplyRequest = JSON.parse(payload) as BentoApplyRequest;
      if (req.rt !== undefined && req.rt !== null) {
        rt = req.rt;
      }
      if (req.css !== undefined && req.css !== null) {
        css = req.css;
      }
    } catch (err) {
      return fail('bad_request', 'bentoApplyRuntime 的 payload 解析不了');
    }
    if (rt.length === 0) {
      return fail('bad_request', 'bentoApplyRuntime 没有运行时块');
    }
    // 运行时块正常约 700KB；给一个上限，避免异常页面把整份文档塞进来
    if (rt.length > 2 * 1024 * 1024 || css.length > 2 * 1024 * 1024) {
      return fail('bad_request', '运行时块过大');
    }
    const r = await this.bentoUpdater.applyRuntime(this.appId, rt, css);
    if (!r.ok) {
      return fail('update_failed', r.message);
    }
    return ok(JSON.stringify(r));
  }

  /**
   * H5 给的**占位**文件名换成容器知道的名字。
   *
   * bento 传的是 `Untitled.bento.html` —— 它是自包含文档，标题存在文档数据里，
   * 而执行保存的那段代码只知道自己没有标题。于是用户点保存，保存框里写着
   * "Untitled"，存下来之后在文件管理器里根本认不出是哪份课件。
   *
   * 容器知道名字（就是首页上显示的那个），在这儿补上。
   *
   * **只在明确是占位符时才换。** 应用真给了名字就用它的 —— 那是它对自己
   * 文件的判断，容器不该替它做主。判据写得保守：整个主文件名恰好等于
   * 一个已知的占位词才算。
   */
  private betterName(name: string): string {
    if (this.appName.length === 0) {
      return name;
    }
    const dot: number = name.indexOf('.');
    const base: string = (dot >= 0 ? name.substring(0, dot) : name).trim();
    if (base.length === 0) {
      return name;
    }
    const low: string = base.toLowerCase();
    const PLACEHOLDERS: string[] = [
      'untitled', 'unnamed', 'document', '无标题', '未命名', '新建文档'
    ];
    for (let i = 0; i < PLACEHOLDERS.length; i++) {
      if (low === PLACEHOLDERS[i]) {
        // 后缀整段保留 —— `.bento.html` 是双后缀，切错了系统就不知道
        // 该用什么打开它
        return this.appName + name.substring(dot >= 0 ? dot : name.length);
      }
    }
    return name;
  }

  // ---------- localStorage 镜像 ----------

  /**
   * 这三个是给老一代应用用的：垫片把 window.localStorage 换成走容器之后，
   * 写入要通过它们落到 RDB。读取不走桥接 —— 种子在服务端渲染时就同步注入了。
   */
  lsSet(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.localStore.set(this.appId, payload));
  }

  lsRemove(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.localStore.remove(this.appId, payload));
  }

  lsClear(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.localStore.clear(this.appId));
  }

  // ---------- meta ----------

  metaGetAll(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.meta.getAll(this.appId));
  }

  metaInjectUi(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.meta.injectUi(this.appId, payload));
  }

  metaSet(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.meta.set(this.appId, payload));
  }

  metaRemove(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.meta.remove(this.appId, payload));
  }

  // ---------- 诊断 ----------

  /** 基础信息，垫片用它填 `window.capsule.native.getInfo()`。同步的，不需要回调。 */
  infoSync(): string {
    let runtimeSize: number = 0;
    if (this.format === AppFormat.BENTO) {
      // 读 data-len，不读整份文档；垫片用它判断"这是更新还是普通另存为"
      runtimeSize = this.bentoUpdater.runtimeSize(this.appId);
    }
    return ok(JSON.stringify({
      appId: this.appId,
      apiVersion: 1,
      format: this.format,
      bentoRuntimeSize: runtimeSize
    }));
  }

  /**
   * 页面里的未捕获错误 / 未处理的 Promise 拒绝（垫片转发进来）。
   *
   * 为什么需要它：**ArkWeb 的 console 不落 hilog** —— 页面一报错，设备上
   * 什么都看不见，排障只剩猜。2026-10-10 排「Time & Billing 显示不全」
   * （`loadAll()` 的 Promise.all 静默 reject，界面只渲染了静态壳）时，
   * 就是靠这一条把真正的异常从设备上捞出来的。
   *
   * 只记日志，不改变页面行为；转发失败也不抛回页面（垫片那边有 try 兜着）。
   */
  pageError(payload: string, callbackId: string): void {
    hilog.warn(0x0000, 'LianPage', '页面异常: %{public}s', payload);
    this.dispatch(callbackId, Promise.resolve(ok('null')));
  }

  /**
   * 跑一遍 SQLite 能力自检。
   *
   * json_extract 是否可用是整套存储方案的命门 —— 它属于 SQLite 的 JSON1 扩展，
   * 需要在编译期开启，SDK 的 .d.ts 里查不到，只能在真机上问。这个探针就是为了
   * 在装机第一分钟就把答案拿到，而不是等到业务逻辑莫名其妙出错。
   */
  diagnostics(payload: string, callbackId: string): void {
    this.dispatch(callbackId, this.runDiagnostics());
  }

  private async runDiagnostics(): Promise<string> {
    const checks: string[] = [];
    const store: relationalStore.RdbStore = this.db.require();

    checks.push(await this.check(store, 'json_extract',
      `SELECT json_extract('{"a":1}','$.a') AS v`, (rs: relationalStore.ResultSet): string => {
        const v: number = rs.getLong(rs.getColumnIndex('v'));
        return v === 1 ? 'ok(1)' : `意外: ${v}`;
      }));

    // 类型保真：数字必须排在字符串前面，否则数值比较会静默把字符串算进去
    checks.push(await this.check(store, 'json 类型保真',
      `SELECT (json_extract('{"n":3}','$.n') < json_extract('{"s":"高"}','$.s')) AS v`,
      (rs: relationalStore.ResultSet): string => {
        return rs.getLong(rs.getColumnIndex('v')) === 1
          ? 'ok(数字<字符串)' : '失败: 比较结果与 SQLite 类型序不符';
      }));

    checks.push(await this.check(store, 'json_patch',
      `SELECT json_extract(json_patch('{"a":1}','{"b":2}'),'$.b') AS v`,
      (rs: relationalStore.ResultSet): string => {
        return rs.getLong(rs.getColumnIndex('v')) === 2 ? 'ok' : '失败';
      }));

    checks.push(await this.check(store, 'changes()',
      `SELECT changes() AS v`, (rs: relationalStore.ResultSet): string => {
        rs.getLong(rs.getColumnIndex('v'));
        return 'ok';
      }));

    return ok(JSON.stringify({ appId: this.appId, checks: checks }));
  }

  private async check(store: relationalStore.RdbStore, name: string, sql: string,
    read: (rs: relationalStore.ResultSet) => string): Promise<string> {
    try {
      const rs: relationalStore.ResultSet = await store.querySql(sql);
      try {
        if (!rs.goToNextRow()) {
          return `${name}: 无结果`;
        }
        return `${name}: ${read(rs)}`;
      } finally {
        rs.close();
      }
    } catch (err) {
      return `${name}: 不可用 — ${errMessage(err)}`;
    }
  }

  // ---------- 尚未实现的模块 ----------

  /**
   * 同步与 peer 通信属后续阶段（见计划「不在本次范围」）。
   * 这里明确报错而不是返回空值 —— 应用能立刻知道是容器不支持，
   * 而不是以为自己拿到了一份空数据。
   */
  private notImplemented(callbackId: string, what: string): void {
    this.delivery(callbackId, `{"ok":false,"error":"not_implemented",` +
      `"message":${JSON.stringify(what + ' 尚未实现（当前版本只提供 collection / assets / meta）')}}`);
  }

  syncIsConfigured(_payload: string, callbackId: string): void {
    this.notImplemented(callbackId, 'sync.isConfigured');
  }

  syncExport(_payload: string, callbackId: string): void {
    this.notImplemented(callbackId, 'sync.export');
  }

  syncList(_payload: string, callbackId: string): void {
    this.notImplemented(callbackId, 'sync.listRemote');
  }

  syncImport(_payload: string, callbackId: string): void {
    this.notImplemented(callbackId, 'sync.import');
  }

  peerSend(_payload: string, callbackId: string): void {
    this.notImplemented(callbackId, 'peer.send');
  }
}

/**
 * 登记给 registerJavaScriptProxy 的**同步**方法名。
 *
 * 全部走 methodList，`asyncMethodList` 保持为空 —— 原因见类注释：
 * 实测 asyncMethodList 在这台设备上不作数（异步方法返回 0 而不是结果）。
 * 方法签名统一是 `(payloadJson: string, callbackId: string) => void`，
 * 唯一的例外是 infoSync（无参、直接返回）。
 */
export const BRIDGE_SYNC_METHODS: string[] = [
  'collectionInsert', 'collectionFind', 'collectionFindOne',
  'collectionUpdate', 'collectionDelete', 'collectionCount',
  'assetAdd', 'assetList', 'assetGetMeta', 'assetReadBytes',
  'assetDelete', 'assetDeleteAll',
  'metaGetAll', 'metaSet', 'metaRemove', 'metaInjectUi',
  'lsSet', 'lsRemove', 'lsClear',
  'fileSave', 'bentoApplyRuntime',
  'infoSync', 'diagnostics', 'pageError',
  'syncIsConfigured', 'syncExport', 'syncList', 'syncImport', 'peerSend'
];

/** 故意留空。见上面的说明。 */
export const BRIDGE_ASYNC_METHODS: string[] = [];
