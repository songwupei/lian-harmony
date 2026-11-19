import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { RdbManager } from '../db/RdbManager';
import { WriteBatcher } from '../db/WriteBatcher';
import { AppRegistry, AppManifest } from './AppRegistry';
import { RetiredSamples } from './RetiredSamples';
import { CapsuleBridge } from '../bridge/CapsuleBridge';
import { CollectionApi } from '../bridge/CollectionApi';
import { AssetApi } from '../bridge/AssetApi';
import { MetaApi } from '../bridge/MetaApi';
import { LocalStorageApi } from '../bridge/LocalStorageApi';
import { CapsuleImporter } from './CapsuleImporter';
import { BentoImporter } from './BentoImporter';
import { HtmlImporter } from './HtmlImporter';
import { ImportOutcome } from './CapsuleImporter';
import { FileOpener } from './FileOpener';
import { BentoUpdater } from './BentoUpdater';
import { CapsuleUpdater } from './CapsuleUpdater';
import { FileExporter } from './FileExporter';
import { CapsuleExporter } from './CapsuleExporter';
import { Permissions } from './Permissions';
import { DataExport } from './DataExport';
import { SyncConfig } from './sync/SyncConfig';
import { LocalStore } from './sync/LocalStore';
import { SyncEngine } from './sync/SyncEngine';

/**
 * 容器进程级的共享状态。
 *
 * RdbManager 和 WriteBatcher 必须是**单例**，理由不是省内存，而是正确性：
 * WriteBatcher 的不变量是"全进程只有它开事务"。要是每个应用页面各建一个
 * batcher，两个页面同时写就会撞上 SQLite 的嵌套事务限制。
 */
const TAG: string = 'LianHost';

export class LianHost {
  private static instance: LianHost | null = null;

  private context: common.Context | null = null;
  private rdb: RdbManager = new RdbManager();
  private writeBatcher: WriteBatcher | null = null;
  private appRegistry: AppRegistry | null = null;
  private assets: AssetApi | null = null;
  private meta: MetaApi | null = null;
  /** 权限。字段名和 getter 拉开距离（权限是 permissions()）。 */
  private perms: Permissions | null = null;
  private collections: CollectionApi | null = null;
  private localStore: LocalStorageApi | null = null;
  private importer: CapsuleImporter | null = null;
  /** 名字不能叫 bentoImporter —— 会和同名的方法冲突（ArkTS 不区分字段与方法） */
  private bento: BentoImporter | null = null;
  private html: HtmlImporter | null = null;
  private opener: FileOpener | null = null;
  private bentoUpdate: BentoUpdater | null = null;
  /** 胶囊自升级。字段名避开同名的 getter（ArkTS 共用一个命名空间）。 */
  private capsuleUpdate: CapsuleUpdater | null = null;
  /** 导出器。字段名去掉 er 后缀，和同名的 getter 拉开距离 —— ArkTS 里
   *  字段和方法共用一个命名空间，撞了会报 Duplicate identifier。 */
  private exporter: FileExporter | null = null;
  /** 打包器。字段名同样去掉 er 后缀。 */
  private packager: CapsuleExporter | null = null;
  /** 同步引擎。字段名不能和 `syncEngine()` 这个 getter 撞（ArkTS 共用一个命名空间） */
  private engine: SyncEngine | null = null;
  /** 本机数据备份（导出 / 导入）。字段名同样避开 `dataExport()` */
  private backup: DataExport | null = null;
  private ready: boolean = false;

  static get(): LianHost {
    if (LianHost.instance === null) {
      LianHost.instance = new LianHost();
    }
    return LianHost.instance;
  }

  async init(context: common.Context): Promise<void> {
    if (this.ready) {
      return;
    }
    this.context = context;
    await this.rdb.init(context);
    this.writeBatcher = new WriteBatcher(this.rdb.require());
    this.collections = new CollectionApi(this.rdb, this.writeBatcher);
    this.assets = new AssetApi(this.rdb, context.filesDir);
    this.perms = new Permissions(this.rdb);
    this.localStore = new LocalStorageApi(this.rdb, this.writeBatcher);
    this.appRegistry = new AppRegistry(context);
    // MetaApi 要 registry —— 它承载的 meta.injectUi 会把界面写回应用目录，
    // 所以必须在 appRegistry 之后构造
    this.meta = new MetaApi(context, this.appRegistry, this.perms);
    this.importer = new CapsuleImporter(context, this.appRegistry, this.localStore,
      this.rdb, this.writeBatcher);
    this.bento = new BentoImporter(context, this.appRegistry);
    this.html = new HtmlImporter(context, this.appRegistry);
    this.opener = new FileOpener(context, this.importer, this.bento, this.html);
    this.bentoUpdate = new BentoUpdater(this.appRegistry, this.appContext());
    this.capsuleUpdate = new CapsuleUpdater(this.appRegistry, this.importer,
      this.appContext());
    this.exporter = new FileExporter(context);
    this.packager = new CapsuleExporter(context, this.appRegistry, this.rdb);
    // 同步配置。**必须在任何 load/save 之前** —— 它自己会检查并抛异常，
    // 而不是返回一组看起来正常的默认值（咿呀毅芽在这上面栽过，见 SyncConfig 注释）
    await SyncConfig.init(context);
    // LocalStore 是无状态的读写包装，两条路**共用同一个实例**：
    // 网盘同步（engine）和本机备份（dataExport）必须用同一套读法 ——
    // 各自 new 一份的话，两边对"一行算不算变了"的判断迟早会岔开
    const local: LocalStore = new LocalStore(this.rdb, this.writeBatcher, this.meta,
      this.appRegistry, context.filesDir);
    this.engine = new SyncEngine(local, this.appRegistry);
    this.backup = new DataExport(context, local, this.appRegistry, this.exporter);
    await this.appRegistry.seedBuiltins();
    // 清退"随过旧版本包、现已退出随包"的示例。必须在导入器和首页 scan() 之前：
    // 升级不清沙箱，旧示例（电梯游戏带着开发存档）会留在首页上，审核判测试数据
    // （3.4，1.0.0 与 1.0.1 两轮同因被打回）。细节见 RetiredSamples 的注释。
    try {
      const swept: string[] = await RetiredSamples.sweep(context, this.appRegistry);
      for (let i = 0; i < swept.length; i++) {
        hilog.info(0x0000, TAG, '清退旧随包示例: %{public}s', swept[i]);
      }
    } catch (err) {
      // sweep 自己吞异常，这里只兜住"连它都挂了"的情况。清退失败不挡启动 ——
      // 下次冷启还会再扫（旗标没记上）
      hilog.error(0x0000, TAG, '清退旧随包示例失败: %{public}s', JSON.stringify(err));
    }
    // 自动导入 filesDir/import/ 与 rawfile/samples/ 下待处理的外来应用。
    // 放在启动时而不是只在点按钮时跑，用户就只需要把文件放进去再重开应用。
    try {
      const outcomes = await this.importer.importPending();
      for (let i = 0; i < outcomes.length; i++) {
        hilog.info(0x0000, TAG, '导入 .capsule: %{public}s', outcomes[i].message);
      }
      const bentos: ImportOutcome[] = await this.bento.importPending();
      for (let i = 0; i < bentos.length; i++) {
        hilog.info(0x0000, TAG, '导入 .bento.html: %{public}s', bentos[i].message);
      }
      // 三个导入器在这一步是同等的 —— 之前漏了 html 这一路，症状是
      // 随手记这个示例只在用户手点「扫描 import/ 目录」之后才出现。
      // isPlainHtml() 会排掉 .bento.html，所以这里不会和上面那条重复导。
      const htmls: ImportOutcome[] = await this.html.importPending();
      for (let i = 0; i < htmls.length; i++) {
        hilog.info(0x0000, TAG, '导入 .html: %{public}s', htmls[i].message);
      }
    } catch (err) {
      hilog.error(0x0000, TAG, '自动导入失败: %{public}s', JSON.stringify(err));
    }
    this.ready = true;
  }

  isReady(): boolean {
    return this.ready;
  }

  registry(): AppRegistry {
    if (this.appRegistry === null) {
      throw new Error('LianHost 尚未初始化');
    }
    return this.appRegistry;
  }

  batcher(): WriteBatcher {
    if (this.writeBatcher === null) {
      throw new Error('LianHost 尚未初始化');
    }
    return this.writeBatcher;
  }

  filesDir(): string {
    return this.appContext().filesDir;
  }

  /** 名字不能叫 context —— 会和同名的私有字段冲突。 */
  appContext(): common.Context {
    if (this.context === null) {
      throw new Error('LianHost 尚未初始化');
    }
    return this.context;
  }

  /** .capsule 导入器。首页的"导入"按钮用它。 */
  capsuleImporter(): CapsuleImporter {
    if (this.importer === null) {
      throw new Error('LianHost 尚未初始化');
    }
    return this.importer;
  }

  /** .bento.html 导入器。 */
  bentoImporter(): BentoImporter {
    if (this.bento === null) {
      throw new Error('LianHost 尚未初始化');
    }
    return this.bento;
  }

  /** bento 运行时更新器。 */
  /** 普通单文件 HTML 的导入器。 */
  htmlImporter(): HtmlImporter {
    if (this.html === null) {
      throw new Error('LianHost 尚未初始化');
    }
    return this.html;
  }

  /** 胶囊自升级。应用菜单里的「检查更新」用它。 */
  capsuleUpdater(): CapsuleUpdater {
    if (this.capsuleUpdate === null) {
      throw new Error('LianHost 尚未初始化');
    }
    return this.capsuleUpdate;
  }

  bentoUpdater(): BentoUpdater {
    if (this.bentoUpdate === null) {
      throw new Error('LianHost 尚未初始化');
    }
    return this.bentoUpdate;
  }

  /** 「打开文件」—— 系统文件选择器 + 格式判定 + 分派。 */
  fileOpener(): FileOpener {
    if (this.opener === null) {
      throw new Error('LianHost 尚未初始化');
    }
    return this.opener;
  }

  /** localStorage 的存储层。AppRunner 要用它的同步 dump 来做种子注入。 */
  localStorage(): LocalStorageApi {
    if (this.localStore === null) {
      throw new Error('LianHost 尚未初始化');
    }
    return this.localStore;
  }

  /** 把 H5 产生的文件导出到用户选的位置。 */
  fileExporter(): FileExporter {
    if (this.exporter === null) {
      throw new Error('LianHost 尚未初始化');
    }
    return this.exporter;
  }

  /** 应用的权限状态。授权界面和 CSP 生成都用它。 */
  permissions(): Permissions {
    if (this.perms === null) {
      throw new Error('LianHost 尚未初始化');
    }
    return this.perms;
  }

  /** 把一个应用连同数据打包成 `.capsule`。 */
  capsuleExporter(): CapsuleExporter {
    if (this.packager === null) {
      throw new Error('LianHost 尚未初始化');
    }
    return this.packager;
  }

  /**
   * 同步引擎。
   *
   * **应用侧拿不到它** —— 这是有意的。同步是宿主级的事：什么时候推、推哪些、
   * 怎么解冲突，都是容器决定的，应用不该知道也不该驱动（垫片里那句注释承诺的
   * 就是这件事）。所以它只挂在这里给设置界面用，不进 `makeBridge`。
   */
  syncEngine(): SyncEngine {
    if (this.engine === null) {
      throw new Error('LianHost 尚未初始化');
    }
    return this.engine;
  }

  /**
   * 本机数据备份（导出 / 从文件导入）。**不经过网络**。
   *
   * 纯本地回退线（`Cap.ONLINE = false`）里这是数据唯一的搬迁通道；
   * 1.1.0 起的市场版和自用版里它和网盘同步并存 —— 各自的意义见
   * `DataExport` 的类注释。
   */
  dataExport(): DataExport {
    if (this.backup === null) {
      throw new Error('LianHost 尚未初始化');
    }
    return this.backup;
  }

  /** 为某个应用造一个桥接实例。appId 是唯一可信来源，H5 无法覆盖。 */
  makeBridge(appId: string): CapsuleBridge {
    if (this.collections === null || this.assets === null || this.meta === null ||
      this.localStore === null || this.exporter === null) {
      throw new Error('LianHost 尚未初始化');
    }
    // 应用名传给桥接：导出时 H5 报"没有标题"，容器这边有 —— 见 betterName
    let name: string = '';
    let format: string = '';
    if (this.appRegistry !== null) {
      const m: AppManifest | null = this.appRegistry.readManifest(appId);
      if (m !== null) {
        name = m.name;
        format = m.format;
      }
    }
    return new CapsuleBridge(appId, this.rdb, this.collections, this.assets,
      this.meta, this.localStore, this.exporter, name, format, this.bentoUpdater());
  }
}
