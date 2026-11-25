import { promptAction, router } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { AppFormat, AppManifest, formatLabel } from '../services/AppRegistry';
import { LianHost } from '../services/LianHost';
import { Breakpoints } from '../services/Breakpoints';
import { ImportOutcome } from '../services/CapsuleImporter';
import { OpenResult } from '../services/FileOpener';
import { Lacquer } from '../components/Tokens';
import { Theme } from '../services/Theme';
import { UpdateResult } from '../services/BentoUpdater';
import { CapsuleUpdateResult } from '../services/CapsuleUpdater';
import { PackedApp } from '../services/CapsuleExporter';
import { SaveOutcome } from '../services/FileExporter';
import { readAllBytes } from '../services/FileAccess';
import { Privacy } from '../services/Privacy';
import { PRIVACY_UPDATED_AT } from '../services/PrivacyMeta';
import { SyncConfig } from '../services/sync/SyncConfig';
import { ONLINE } from '../services/Cap';
import { openUrl, PRIVACY_URL } from '../services/Links';

const TAG: string = 'Index';

/** 长按菜单里的一项要执行的动作。见 showAppMenu 里两张平行数组的说明。 */
type MenuAction = () => void;

/**
 * 奁 · 首页
 *
 * ## 设计说明
 *
 * 「奁」是古代的漆器盒子 —— 一个装东西的容器，装的是应用。所以视觉从漆器
 * 取：暖黑的漆底、内壁的朱红、铜鎏金的配件、螺钿镶嵌的暖白。完整理由和
 * token 表见 components/Tokens.ets。
 *
 * 两处刻意的克制：
 *
 * 1. **圆角是分的**。面板 8（漆盒是硬边的）、徽章 3、按钮全圆 —— 唯一的圆是
 *    打开按钮，那是漆盒上的铜扣。参考站点那种"所有东西一个圆角值 + 同一种
 *    柔和阴影"是最容易认出的模板感来源。
 *
 * 2. **只做一处动效**：导入完成时新条目"落"进列表并短暂亮起，像把东西放进
 *    盒子。不做逐项淡入、不做每张卡片的按压缩放 —— 那些是"任何页面都能加"
 *    的效果，加了反而更像自动生成的。
 *
 * ## 格式徽章
 *
 * 两种格式 = 两种把材料嵌进漆里的工艺：
 *   capsule → 螺钿（贝壳嵌片的暖白）
 *   bento   → 描金（金色勾线）
 *
 * 徽章写小写，因为它就是文件后缀本身 —— 写 "CAPSULE" 反而丢了这个信息，
 * 而且全大写标签是个很常见的模板特征。
 */
@Entry
@Component
struct Index {
  @State apps: AppManifest[] = [];
  @State loading: boolean = true;
  @State busy: boolean = false;
  /**
   * 提示条。**绑 AppStorage 而不是 @State** —— 因为写它的不止这个页面。
   *
   * 从系统分享面板把文件递给奁时，导入是 `EntryAbility` 做的，结果也由它写。
   * 那一刻首页可能已经画出来了、也可能还没有，@State 只能接住后一种情况。
   * AppStorage 两种时序都对：早写了首页读得到，晚写了首页会被通知。
   */
  @StorageLink('lianNotice') notice: string = '';
  @StorageLink('lianNoticeOk') noticeOk: boolean = true;
  /**
   * 应用列表的重扫信号。
   *
   * 分享导入成功后新应用是**刚出现的**，首页不知道，得有人推它一下。
   * 用一个自增计数而不是复用 notice：notice 首页自己也写（导出、移除都会写），
   * 拿它当信号会在那些时候白白重扫一遍。这个键只有 EntryAbility 写。
   */
  @StorageLink('lianReloadApps') @Watch('onReloadApps') reloadApps: number = 0;
  /** 刚导入的应用 id —— 它会被短暂点亮，然后落回常态 */
  @State litId: string = '';
  /**
   * 首启隐私门槛的两个状态（弹窗见 privacyGate 那段注释）。
   *
   * 两个分开而不是合成一个，是因为**读 preferences 需要时间**：读出来
   * 之前既不能渲染首页（万一是"没同意"，用户不该看到任何内容），也不能
   * 弹窗（万一是"同意过"，不该闪一下）。读完了才知道该走哪条路。
   */
  @State privacyChecked: boolean = false;
  @State privacyAgreed: boolean = false;
  /**
   * 同意过旧版政策、需要看一次「隐私政策更新」吗？
   *
   * 1.0.x 老用户的 preferences 里只有 `privacy.agreed`、没有政策版本号，
   * 升级到 1.1.0 后会命中这里。首次安装的人同意首启门槛时已经记下了
   * 当前版本，不会再看到这一屏（见 services/Privacy 的类注释）。
   */
  @State privacyNeedsUpdate: boolean = false;
  /** 更新屏上「仅使用本地功能」失败时的提示。空串 = 没有错误 */
  @State privacyMsg: string = '';
  /**
   * 当前是不是深色。
   *
   * 必须是 @State：Theme 是普通类，改它不会触发 UI 重建，按钮上的字就不会变。
   * 样式本身（背景、文字色）走的是资源限定符，会跟着 setColorMode 自动刷；
   * 只有这**一个字符串**需要手动同步。
   */
  @State isDark: boolean = Theme.isDark();
  /**
   * 窗口够不够宽（宽、高都 ≥ 600vp）。决定首页排一列还是多列。
   * 默认 false = 窄屏 = 改动前的单列版式（断点没广播到时也退化成这个）。
   */
  @StorageProp('lianLayoutWide') layoutWide: boolean = false;

  aboutToAppear(): void {
    this.waitForHost(0);
    this.readPrivacy();
  }

  /**
   * 每次首页露出来：补量一次窗口 + 重扫一次应用列表。
   *
   * ## 窗口断点
   *
   * 断点主要在 `EntryAbility` 里挂（那里能赶在首帧之前），但**只靠那一次不够**：
   * 返回首页时窗口可能已经变了（在应用里转过屏、从别的页面退回来），
   * 而"变化"事件未必每次都补得上初始那一次。这里是幂等的，值没变就没有副作用。
   *
   * ## 重扫应用列表
   *
   * 2026-10-14 模拟器实测：从「设置 → 数据备份」导入一份备份**回到首页，
   * 首页还写着「盒子里还是空的」** —— 库里、沙箱里都装好了，只是没人叫它
   * 重扫。用户看到的就是"导入没生效"，多半会再导一次。
   *
   * 导入发生在别的页面上，首页接不到任何通知；`scan()` 只列目录、很便宜，
   * 所以回来就重扫，简单且不会漏。放在 `refresh()` 里会重复的地方不放 ——
   * 这个函数只在页面露出来时跑一次。
   */
  onPageShow(): void {
    Breakpoints.refresh();
    try {
      this.refresh();
    } catch (err) {
      // refresh() 自己吞 scan 的异常；这里只兜"连它都挂了"
      hilog.error(0x0000, TAG, '回首页重扫应用失败: %{public}s', JSON.stringify(err));
    }
  }

  /**
   * 读「隐私政策同意过没有」。**不挡首屏、不等在这里** —— 它毫秒级返回，
   * 而真正让首屏等待的是容器初始化（`waitForHost` 那 50×100ms 的轮询）。
   * 两边并发跑，谁慢等谁。
   */
  private readPrivacy(): void {
    const ctx: common.UIAbilityContext =
      this.getUIContext().getHostContext() as common.UIAbilityContext;
    Privacy.init(ctx).then(() => {
      this.privacyAgreed = Privacy.isAgreed();
      // 纯本地回退线（ONLINE=false）没有新增联网能力，不需要为 1.1.0 的
      // 网盘变化打扰老用户；市场版和自用版（ONLINE=true）要。
      this.privacyNeedsUpdate = ONLINE && Privacy.needsUpdate();
      this.privacyChecked = true;
    }).catch((err: BusinessError) => {
      // Privacy.init 自己吞异常，这里只兜住"连它都挂了"的情况。
      // 朝安全方向倒：保持 agreed=false（弹窗再出现一次只是多一次打扰，
      // 反过来就是 7.5 打回的那条）。
      this.privacyChecked = true;
      hilog.error(0x0000, TAG, '读隐私同意状态失败: %{public}s', JSON.stringify(err));
    });
  }

  private waitForHost(attempt: number): void {
    if (LianHost.get().isReady()) {
      this.refresh();
      /*
       * 打开奁时顺手拉一次网盘。
       *
       * **不 await、不挡首屏** —— 它可能要跑好几秒，而用户此刻要做的是打开
       * 某个应用。绝大多数情况下这个方法立刻返回（没配网盘、或者十分钟内
       * 刚同步过），真跑起来的那次也是背景进行。
       *
       * 它内部自己吞掉异常，所以这里不用 catch。**纯本地回退线
       * （ONLINE=false）由引擎自己直接返回**（那里也有一道判断，两处都写
       * 不是重复 —— 一条是"这个包没有这条路"，一条是"这个调用点别去碰它"）。
       */
      if (ONLINE) {
        LianHost.get().syncEngine().maybeAutoSync();
      }
      return;
    }
    if (attempt > 50) {
      this.loading = false;
      this.notice = '容器启动失败';
      this.noticeOk = false;
      return;
    }
    setTimeout(() => {
      this.waitForHost(attempt + 1);
    }, 100);
  }

  private refresh(): void {
    try {
      this.apps = LianHost.get().registry().scan();
    } catch (err) {
      hilog.error(0x0000, TAG, '扫描应用失败: %{public}s', JSON.stringify(err));
      this.apps = [];
    }
    this.loading = false;
  }

  /** 容器从分享面板导入了东西 —— 新应用已经在磁盘上，重扫一遍。 */
  private onReloadApps(): void {
    if (LianHost.get().isReady()) {
      this.refresh();
    }
  }

  /** 打开系统文件选择器，选中的文件按格式分派给对应的导入器。 */
  private openFile(): void {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.notice = '';
    LianHost.get().fileOpener().pickAndOpen().then((res: OpenResult | null) => {
      this.busy = false;
      if (res === null) {
        return;   // 用户取消，不提示
      }
      this.noticeOk = res.ok;
      this.notice = res.message;
      if (res.ok) {
        this.refresh();
        this.lightUp(res.appId);
      }
    }).catch((err: BusinessError) => {
      this.busy = false;
      this.noticeOk = false;
      this.notice = `打开失败：${err.message}`;
    });
  }

  /** 兼容旧的「扫描 import/ 目录」路径，调试时不用拔插设备。 */
  private scanImport(): void {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.importAll().then((outcomes: ImportOutcome[]) => {
      this.busy = false;
      if (outcomes.length === 0) {
        this.noticeOk = true;
        this.notice = 'import/ 目录里没有待导入的文件';
        return;
      }
      this.noticeOk = true;
      this.notice = outcomes[0].message;
      this.refresh();
    }).catch((err: BusinessError) => {
      this.busy = false;
      this.noticeOk = false;
      this.notice = `导入失败：${err.message}`;
    });
  }

  private async importAll(): Promise<ImportOutcome[]> {
    const capsules: ImportOutcome[] = await LianHost.get().capsuleImporter().importPending();
    const bentos: ImportOutcome[] = await LianHost.get().bentoImporter().importPending();
    const htmls: ImportOutcome[] = await LianHost.get().htmlImporter().importPending();
    const all: ImportOutcome[] = [];
    for (let i = 0; i < capsules.length; i++) {
      all.push(capsules[i]);
    }
    for (let i = 0; i < bentos.length; i++) {
      all.push(bentos[i]);
    }
    for (let i = 0; i < htmls.length; i++) {
      all.push(htmls[i]);
    }
    return all;
  }

  /**
   * 长按应用卡片弹出的操作菜单。
   *
   * ## 为什么用两张平行数组，而不是按下标 if/else
   *
   * 原来是一串 `res.index === 1 / === 2`，靠人肉数下标。菜单项一多
   * （现在最多四项）就特别容易错位，而且**错位是静默的** —— 点"导出"
   * 执行了"移除"，用户的东西就没了。按钮和动作放进两张平行数组之后，
   * 增删一项只需要在同一个地方改一次，下标由 push 自己维护。
   *
   * 顺序是刻意的：取消在最前（默认什么都不做），移除在最后（唯一不可逆的）。
   *
   * bento 文档多一项"更新运行时"—— 它的渲染器内嵌在文件里，会过时。
   * 更新由容器做（下载 + 换块 + 写回），不经过 bento 自己的保存流程。
   */
  private showAppMenu(app: AppManifest): void {
    const buttons: promptAction.Button[] = [
      { text: '取消', color: Lacquer.INK_MUTED },
      { text: '导出', color: Lacquer.INK },
      { text: '权限', color: Lacquer.INK }
    ];
    const actions: MenuAction[] = [
      () => {},
      () => {
        this.exportApp(app);
      },
      () => {
        this.openPermissions(app);
      }
    ];
    /*
     * 「更新运行时」要联网（从 bento.page 下载约 700KB）。纯本地回退线
     * （ONLINE=false）没有 INTERNET 权限，留着它就是一个**点了必然失败**的
     * 按钮 —— 审核断网试一下就能得到一条新的审核意见。整项不出现。
     */
    if (ONLINE && app.format === AppFormat.BENTO) {
      buttons.push({ text: '更新运行时', color: Lacquer.GILT });
      actions.push(() => {
        this.updateRuntime(app);
      });
    }
    /*
     * 胶囊的「检查更新」。只在应用**自己声明过** updateUrl 时出现 ——
     * 没有更新源的应用，这个按钮点了必然失败，就不该给用户看。
     * 和 bento 那条一样，纯本地回退线（ONLINE=false）整项不出现。
     */
    if (ONLINE && app.format === AppFormat.CAPSULE && app.updateUrl.length > 0) {
      buttons.push({ text: '检查更新', color: Lacquer.GILT });
      actions.push(() => {
        this.updateCapsule(app);
      });
    }
    buttons.push({ text: '移除', color: Lacquer.ACCENT });
    actions.push(() => {
      this.removeApp(app);
    });

    promptAction.showDialog({
      title: app.name,
      message: this.menuHint(app),
      buttons: buttons
    }).then((res: promptAction.ShowDialogSuccessResponse) => {
      if (res.index >= 0 && res.index < actions.length) {
        actions[res.index]();
      }
    }).catch(() => {
      // 弹窗本身失败（极少见）当作取消 —— 这里的操作都不可逆，宁可不做
    });
  }

  /**
   * 菜单上那句话。
   *
   * 每个操作会**造成什么**必须写清楚：这三个词（导出/更新/移除）都太中性了，
   * 尤其是"移除"—— 说清楚数据会留下，用户才敢点。
   */
  /**
   * 打开权限页。
   *
   * 权限不是"应用信息"里的一段文字，是**用户能改的东西** —— 容器用 CSP
   * 真的执行它（关掉 network 就真断网，已真机验证）。所以入口放在长按菜单
   * 里和应用并列，而不是藏进某个设置页。
   */
  private openPermissions(app: AppManifest): void {
    router.pushUrl({
      url: 'pages/AppPermissions',
      params: { appId: app.appId, name: app.name }
    }).catch((err: BusinessError) => {
      hilog.error(0x0000, TAG, '打开权限页失败: %{public}s', JSON.stringify(err));
    });
  }

  private menuHint(app: AppManifest): string {
    if (app.format === AppFormat.BENTO) {
      // 纯本地回退线没有「更新运行时」这一项（见 showAppMenu），提示里也不提它
      return ONLINE
        ? '导出会存成一份 .bento.html；更新运行时不会动文档内容。'
        : '导出会存成一份 .bento.html。移除会删掉应用，数据留在奁里。';
    }
    if (app.format === AppFormat.CAPSULE) {
      return app.updateUrl.length > 0
        ? '导出会把界面和存档打包回一个 .capsule；「检查更新」只换代码，存档不动。'
        : '导出会把界面和存档打包回一个 .capsule。移除会删掉应用，数据留在奁里。';
    }
    if (app.format === AppFormat.HTML) {
      // 说清"数据不在文件里"—— 这是用户唯一会踩到的坑：
      // 把导出的 html 拷到另一台设备，发现存档没了
      return '导出只存界面，不含存档。移除会删掉应用，数据留在奁里。';
    }
    return '移除会删掉应用，数据留在奁里。';
  }

  /**
   * 导出：把这个应用变回一个文件。
   *
   * 规则是**"导出给你的是你当初导入的那种文件"** ——
   *
   *   `.capsule`   → `.capsule`（界面 + 存档打包回一个 SQLite 库）
   *   `.bento.html` → `.bento.html`（就是它自己那份自包含文档）
   *   内置应用      → `.html`
   *
   * 这样用户只需要记一件事：导入什么，就能导出什么。搞两套命名规则
   * （比如导出一律叫 .zip）反而要解释。
   */
  private exportApp(app: AppManifest): void {
    this.noticeOk = true;
    this.notice = `正在打包「${app.name}」…`;
    this.doExport(app).catch((err: BusinessError) => {
      this.noticeOk = false;
      this.notice = `导出失败：${err.message}`;
    });
  }

  private async doExport(app: AppManifest): Promise<void> {
    // ---- 1. 生成字节 ----
    let packed: PackedApp;
    if (app.format === AppFormat.CAPSULE) {
      packed = await LianHost.get().capsuleExporter().pack(app.appId);
    } else {
      // bento 文档和内置应用本来就是单个 HTML 文件，原样给它 ——
      // 包一层反而会让它没法再被导入回来
      const path: string = `${LianHost.get().registry().appDirOf(app.appId)}/index.html`;
      // bento 要保持双后缀才能被重新导入；html 和内置应用都是单后缀
      const suffix: string = app.format === AppFormat.BENTO ? '.bento.html' : '.html';
      packed = {
        name: `${app.name}${suffix}`,
        bytes: new Uint8Array(readAllBytes(path)),
        summary: ''
      };
    }

    // ---- 2. 让用户挑存哪 ----
    const r: SaveOutcome = await LianHost.get().fileExporter()
      .saveBytes(packed.name, packed.bytes);

    if (!r.saved) {
      this.noticeOk = true;
      this.notice = '已取消导出';
      return;
    }
    this.noticeOk = true;
    this.notice = packed.summary.length > 0
      ? `已导出「${r.name}」（${packed.summary}）`
      : `已导出「${r.name}」`;
  }

  /**
   * 检查并安装胶囊应用的更新。
   *
   * 下载 → 校验 → 交给导入器换代码，全程不碰用户数据。
   * 逻辑在 CapsuleUpdater 里；这里只管提示和刷新列表。
   */
  private updateCapsule(app: AppManifest): void {
    this.noticeOk = true;
    this.notice = `正在检查「${app.name}」的更新…`;
    LianHost.get().capsuleUpdater().update(app.appId).then((r: CapsuleUpdateResult) => {
      this.noticeOk = r.ok;
      this.notice = `「${app.name}」${r.message}`;
      if (r.changed) {
        /* 版本号变了，卡片上那行要跟着变 */
        this.refresh();
        this.lightUp(app.appId);
      }
    }).catch((err: BusinessError) => {
      this.noticeOk = false;
      this.notice = `更新失败：${err.message}`;
    });
  }

  /**
   * 更新 bento 文档内嵌的运行时。
   *
   * 要联网下载（约 700KB），所以先说清楚在干什么 —— 用户点了之后可能等几秒，
   * 界面上没有任何提示的话会以为卡住了。
   */
  private updateRuntime(app: AppManifest): void {
    this.noticeOk = true;
    this.notice = `正在下载最新运行时…`;
    LianHost.get().bentoUpdater().update(app.appId).then((r: UpdateResult) => {
      this.noticeOk = r.ok;
      this.notice = `「${app.name}」${r.message}`;
      if (r.changed) {
        this.lightUp(app.appId);
      }
    }).catch((err: BusinessError) => {
      this.noticeOk = false;
      this.notice = `更新失败：${err.message}`;
    });
  }

  /**
   * 移除一个应用。
   *
   * 措辞是"移除"而不是"删除"，因为**只删代码、不删数据** —— 按钮上的字要和
   * 实际发生的事一致，不然用户以为清干净了，重装回来发现存档还在，就会觉得
   * 这个软件行为古怪。
   */
  private removeApp(app: AppManifest): void {
    try {
      const removed: boolean = LianHost.get().registry().remove(app.appId);
      if (!removed) {
        this.noticeOk = false;
        this.notice = `没找到「${app.name}」的目录，可能是已经移除了`;
        this.refresh();
        return;
      }
      if (this.litId === app.appId) {
        this.litId = '';
      }
      this.noticeOk = true;
      this.notice = `已移除「${app.name}」，数据保留`;
      this.refresh();
    } catch (err) {
      this.noticeOk = false;
      this.notice = `移除失败：${err instanceof Error ? err.message : JSON.stringify(err)}`;
    }
  }

  /**
   * 唯一的动效：新条目亮起再落回。
   *
   * 用 animateTo 而不是逐帧做位移 —— 这里的意图是"提示刚发生了什么"，
   * 不是表演。亮一下 + 轻微上浮就够了，1.4 秒后自动收回。
   */
  private lightUp(appId: string): void {
    if (appId.length === 0) {
      return;
    }
    animateTo({ duration: 260, curve: Curve.EaseOut }, () => {
      this.litId = appId;
    });
    setTimeout(() => {
      animateTo({ duration: 620, curve: Curve.EaseInOut }, () => {
        this.litId = '';
      });
    }, 1400);
  }

  // ────────────────────────── 片段 ──────────────────────────

  /**
   * 印章式标记：把「奁」这个字本身当标识，而不是另画一个图标。
   *
   * 长按它是调试用的目录导入 —— 正常用户不该看到这条路径（它在真机上只对
   * 随包示例有效，因为 hdc 以 shell 身份运行推不进沙箱），但开发时要能用。
   * 挂在印章上而不是列表上，是为了把列表的长按让给"移除应用"。
   */
  @Builder
  seal() {
    Text('奁')
      .fontSize(Lacquer.SIZE_SEAL)
      .fontWeight(FontWeight.Medium)
      .fontColor(Lacquer.INK)
      .width(52)
      .height(52)
      .textAlign(TextAlign.Center)
      .backgroundColor(Lacquer.SURFACE)
      .borderRadius(Lacquer.RADIUS_SEAL)
      .border({ width: 1, color: Lacquer.HAIRLINE })
      .gesture(LongPressGesture().onAction(() => {
        this.scanImport();
      }))
  }

  @Builder
  header() {
    Row() {
      this.seal()
      Blank()
      Text(this.apps.length > 0 ? `${this.apps.length} 件` : '')
        .fontSize(Lacquer.SIZE_BODY)
        .fontColor(Lacquer.INK_MUTED)
        .letterSpacing(0.5)
      this.themeToggle()
      this.settingsButton()
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .padding({ bottom: 18 })
  }

  /**
   * 设置入口。
   *
   * 主题切换**不搬进设置页** —— 那是个高频的临时动作（晚上想调暗一下），
   * 埋进设置里要多点两次。设置页里也有一份三选一，两处都能改，
   * 面向的是不同的使用节奏。
   */
  @Builder
  settingsButton() {
    Text('设置')
      .fontSize(Lacquer.SIZE_LABEL)
      .letterSpacing(1)
      .fontColor(Lacquer.INK_MUTED)
      .padding({ left: 10, right: 10, top: 5, bottom: 5 })
      .borderRadius(Lacquer.RADIUS_BADGE)
      .border({ width: 1, color: Lacquer.HAIRLINE })
      .margin({ left: 8 })
      .onClick(() => {
        router.pushUrl({ url: 'pages/Settings' }).catch((err: BusinessError) => {
          hilog.error(0x0000, TAG, '打开设置失败: %{public}s', JSON.stringify(err));
        });
      })
  }

  /**
   * 深浅色切换。
   *
   * 按钮上写的是**点了会得到什么**（当前深色就写"浅色"），不是当前状态 ——
   * 写当前状态的话，用户得先想"那按下去会变成什么"，多一步。
   *
   * 长按回到跟随系统：这是个低频但需要的操作，不适合占一个可见位置，
   * 也不该完全没有入口。
   */
  @Builder
  themeToggle() {
    Text(this.isDark ? '浅色' : '深色')
      .fontSize(Lacquer.SIZE_LABEL)
      .letterSpacing(1)
      .fontColor(Lacquer.INK_MUTED)
      .padding({ left: 10, right: 10, top: 5, bottom: 5 })
      .borderRadius(Lacquer.RADIUS_BADGE)
      .border({ width: 1, color: Lacquer.HAIRLINE })
      .margin({ left: 12 })
      .onClick(() => {
        Theme.toggle();
        this.isDark = Theme.isDark();
      })
      .gesture(LongPressGesture().onAction(() => {
        Theme.followSystem();
        this.isDark = Theme.isDark();
        this.noticeOk = true;
        this.notice = '配色已改为跟随系统';
      }))
  }

  @Builder
  openButton() {
    Row() {
      Text('＋')
        .fontSize(19)
        .fontColor(Lacquer.INK)
        .margin({ right: 8 })
      Text(this.busy ? '正在打开…' : '打开文件')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor(Lacquer.INK)
        .letterSpacing(0.4)
    }
    .width('100%')
    .height(52)
    .justifyContent(FlexAlign.Center)
    .backgroundColor(Lacquer.ACCENT)
    .borderRadius(Lacquer.RADIUS_PILL)
    .opacity(this.busy ? 0.6 : 1)
    .onClick(() => {
      this.openFile();
    })
    /*
     * 这里原来挂过一个隐藏手势，长按进「坚果云连通性探针」。
     *
     * 上架前拿掉了：一个藏起来的调试入口不该出现在发布版里 —— 用户碰到
     * 只会困惑，而且它会把账号密码填进一个尚未发布的功能。
     *
     * 探针页面（`pages/DavProbe.ets`）**文件还留着**，同步功能真正落地时
     * 它还有用；现在只是不注册进 `main_pages.json`，所以打不开也编不进包。
     */
  }

  @Builder
  noticeBar() {
    Row() {
      Text(this.notice)
        .fontSize(Lacquer.SIZE_BODY)
        .fontColor(this.noticeOk ? Lacquer.INK_MUTED : Lacquer.ACCENT)
        .layoutWeight(1)
      Text('×')
        .fontSize(17)
        .fontColor(Lacquer.INK_FAINT)
        .padding({ left: 12 })
        .onClick(() => {
          this.notice = '';
        })
    }
    .width('100%')
    .padding({ top: 12, bottom: 4 })
    .alignItems(VerticalAlign.Center)
  }

  /** 格式徽章。两种格式用两种镶嵌工艺区分。 */
  @Builder
  badge(format: AppFormat) {
    Text(formatLabel(format))
      .fontSize(Lacquer.SIZE_LABEL)
      .letterSpacing(1.1)
      .fontColor(badgeInk(format))
      .backgroundColor(badgeGround(format))
      .borderRadius(Lacquer.RADIUS_BADGE)
      .padding({ left: 7, right: 7, top: 3, bottom: 3 })
  }

  @Builder
  appRow(app: AppManifest) {
    Column() {
      Row() {
        Text(app.name)
          .fontSize(Lacquer.SIZE_NAME)
          .fontWeight(FontWeight.Medium)
          .fontColor(Lacquer.INK)
          .maxLines(2)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .layoutWeight(1)
        // @Builder 返回 void，不能链式加 .margin()，所以包一层
        Row() {
          this.badge(app.format)
        }
        .margin({ left: 12 })
      }
      .width('100%')
      .alignItems(VerticalAlign.Top)

      if (app.description.length > 0) {
        Text(app.description)
          .fontSize(Lacquer.SIZE_BODY)
          .fontColor(Lacquer.INK_MUTED)
          .margin({ top: 6 })
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding(Lacquer.PANEL_PAD)
    .backgroundColor(this.litId === app.appId ? Lacquer.ACCENT_WASH : Lacquer.SURFACE)
    .borderRadius(Lacquer.RADIUS_PANEL)
    .border({
      width: 1,
      color: this.litId === app.appId ? Lacquer.ACCENT : Lacquer.HAIRLINE
    })
  }

  @Builder
  emptyState() {
    Column() {
      Text('盒子里还是空的')
        .fontSize(Lacquer.SIZE_NAME)
        .fontColor(Lacquer.INK_MUTED)
      Text('打开一个 .capsule 或 .bento.html 放进来')
        .fontSize(Lacquer.SIZE_BODY)
        .fontColor(Lacquer.INK_FAINT)
        .margin({ top: 10 })
    }
    .width('100%')
    .layoutWeight(1)
    .justifyContent(FlexAlign.Center)
  }

  @Builder
  home() {
    Column() {
      this.header()
      this.openButton()

      if (this.notice.length > 0) {
        this.noticeBar()
      }

      if (this.loading) {
        Column() {
          LoadingProgress()
            .width(40)
            .height(40)
            .color(Lacquer.INK_MUTED)
        }
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.apps.length === 0) {
        this.emptyState()
      } else {
        List({ space: Lacquer.PANEL_GAP }) {
          ForEach(this.apps, (app: AppManifest) => {
            ListItem() {
              this.appRow(app)
            }
            /**
             * 单击打开、长按弹菜单。
             *
             * **必须用 GestureGroup(Exclusive) 包起来，不能分开写 `.onClick()` +
             * `.gesture(LongPressGesture())`** —— 那样 click 会赢，长按根本触发不了：
             * 手指按住一秒，松手时执行的是点击，直接进了应用。
             * 真机上就是这么表现的，而且看起来像"长按没反应"，
             * 很容易误以为是手势阈值的问题。
             *
             * Exclusive 模式下两者互斥：按住够久走长按，快速点走点击。
             */
            .gesture(
              GestureGroup(GestureMode.Exclusive,
                LongPressGesture({ repeat: false })
                  .onAction(() => {
                    this.showAppMenu(app);
                  }),
                TapGesture()
                  .onAction(() => {
                    router.pushUrl({
                      url: 'pages/AppRunner',
                      params: { appId: app.appId, name: app.name }
                    }).catch((err: BusinessError) => {
                      hilog.error(0x0000, TAG, '打开应用失败: %{public}s', JSON.stringify(err));
                    });
                  })
              )
            )
          }, (app: AppManifest) => app.appId)
        }
        /*
         * 列数：窄屏**钉死 1 列**（就是改动前那个版式），宽屏交给 `lanes`
         * 按 List 自己的交叉轴宽度算 —— 折叠展开、转屏、分屏拖拽都在那里
         * 自动跟上，一行 ArkTS 都不用重跑。
         *
         * ## 为什么窄屏要显式写 1，而不是让它自己算
         *
         * 让它算的话，**横过来的手机**也算得出 2 列 —— 手机横屏就成了一次
         * "没验过的改版"。显式写 1 之后，"手机上零变化"这件事对竖屏和横屏
         * 都成立，不再有例外。
         *
         * ## 两个间距是两条正交的轴，别混
         *
         *   List({ space })      主轴 = 竖直 → 行距
         *   lanes(cfg, gutter)   交叉轴 = 水平 → 列距（列数 > 1 时才有效）
         *
         * 把列距写成 `space` 的话列会贴在一起，而且手机上还看不出来。
         */
        .lanes(this.layoutWide
          ? { minLength: Lacquer.LANE_MIN, maxLength: Lacquer.LANE_MAX }
          : 1, Lacquer.LANE_GAP)
        .layoutWeight(1)
        .width('100%')
        .scrollBar(BarState.Off)
        .padding({ top: 16 })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Lacquer.GROUND)
    .padding({ left: Lacquer.GUTTER, right: Lacquer.GUTTER, top: 20 })
  }

  /**
   * 首次启动的隐私政策提示（《审核指南》7.5）。
   *
   * ## 为什么是一整页，不是普通弹窗
   *
   * 7.5 要的是"在首次启动时**以显著方式**提示"。做成能划掉、能点外部关闭的
   * 软弹窗，等于给了一条"没读过政策就用上应用"的后门。这一页铺满整屏、
   * 没有关闭路径 —— 只有「同意并继续」和「不同意（退出应用）」。
   *
   * ## 三个入口的分量和顺序是刻意的
   *
   * 「查看《隐私政策》全文」在最上面、同意之前 —— **读原文必须发生在表态
   * 之前**，顺序不能反。用系统浏览器打开（和设置页同一条路）：地址栏可见，
   * 用户能自己核对这是哪个应用的页面。
   *
   * 「同意并继续」是唯一的实心按钮，和首页的打开按钮同一形制（漆盒上的
   * 铜扣）；「不同意」是描边、次级色 —— 分量轻一档但同样看得见。
   *
   * 摘要和设置页「隐私」一节、线上完整版是同一内容的三份副本，
   * 改一处要想着另外两处（services/Privacy 的注释里也是这么写的）。
   */
  @Builder
  privacyGate() {
    Column() {
      Column() {
        Text('隐私政策提示')
          .fontSize(Lacquer.SIZE_NAME)
          .fontWeight(FontWeight.Medium)
          .fontColor(Lacquer.INK)
          .width('100%')

        Text('欢迎使用「奁 lián」。开始之前，请阅读并同意《隐私政策》。')
          .fontSize(Lacquer.SIZE_BODY)
          .lineHeight(22)
          .fontColor(Lacquer.INK)
          .width('100%')
          .margin({ top: 12 })

        /*
         * 首启这一屏的摘要**按 ONLINE 出两份**。1.1.0 起市场版与自用版都是
         * ONLINE=true（默认本地 + 可选网盘同步）；ONLINE=false 只剩下已退役的
         * 1.0.5 纯本地回退线。两边的说法都必须和实现一致 —— 隐私声明和实现
         * 不一致，本身就是审核问题（见 Settings 隐私节与线上完整版的同步要求）。
         */
        Text(ONLINE
          ? ('· 不收集任何个人信息：没有账号、没有统计、没有崩溃上报，' +
            '也没有属于奁的服务器\n\n' +
            '· 你导入的文件和它们的全部数据默认只存在这台设备上\n\n' +
            '· 奁自己联网只有两处：「更新 bento 运行时」（点了才下载）和' +
            '「网盘同步」（默认不开；你自己填了网盘账号才会发生，数据直传' +
            '你自己的网盘，不经过我们）\n\n' +
            '· 你导入的应用要联网，还需要你在「长按应用 → 权限」里逐项同意；' +
            '不同意就发不出请求')
          : ('· 不收集任何个人信息：没有账号、没有统计、没有崩溃上报，' +
            '也没有属于奁的服务器\n\n' +
            '· 你导入的文件和它们的全部数据只存在这台设备上\n\n' +
            '· 这个应用不联网：没有网络功能，也不会发出任何网络请求\n\n' +
            '· 换设备或备份：用「设置 → 数据备份」导出成一个文件带走'))
          .fontSize(13)
          .lineHeight(21)
          .fontColor(Lacquer.INK_MUTED)
          .width('100%')
          .margin({ top: 12 })

        Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
          .margin({ top: 16, bottom: 2 })
        Row() {
          Text('查看《隐私政策》全文')
            .fontSize(Lacquer.SIZE_BODY)
            .fontColor(Lacquer.GILT)
            .layoutWeight(1)
          Text('›')
            .fontSize(18)
            .fontColor(Lacquer.INK_FAINT)
        }
        .width('100%')
        .padding({ top: 12, bottom: 12 })
        .onClick(() => {
          openUrl(this.getUIContext().getHostContext() as common.UIAbilityContext,
            PRIVACY_URL);
        })

        Row() {
          Text('同意并继续')
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor(Lacquer.INK)
            .letterSpacing(0.4)
        }
        .width('100%')
        .height(50)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(Lacquer.ACCENT)
        .borderRadius(Lacquer.RADIUS_PILL)
        .onClick(() => {
          Privacy.agree();
          this.privacyAgreed = true;
        })

        Row() {
          Text('不同意')
            .fontSize(15)
            .fontColor(Lacquer.INK_MUTED)
        }
        .width('100%')
        .height(48)
        .justifyContent(FlexAlign.Center)
        .borderRadius(Lacquer.RADIUS_PILL)
        .border({ width: 1, color: Lacquer.HAIRLINE })
        .margin({ top: 10 })
        .onClick(() => {
          const ctx: common.UIAbilityContext =
            this.getUIContext().getHostContext() as common.UIAbilityContext;
          ctx.terminateSelf().catch((err: BusinessError) => {
            hilog.error(0x0000, TAG, '退出失败: %{public}s', JSON.stringify(err));
          });
        })
      }
      .width('100%')
      /*
       * 版心。平板横屏下这一屏会被拉成 1400vp 宽的一整段文字 —— 那不是
       * "更宽敞"，是根本读不下去。窄屏上这条无效（窗口本来就 < 720）。
       */
      .constraintSize({ maxWidth: Lacquer.CONTENT_MAX })
      .padding(20)
      .backgroundColor(Lacquer.SURFACE)
      .borderRadius(Lacquer.RADIUS_PANEL)
      .border({ width: 1, color: Lacquer.HAIRLINE })
    }
    .width('100%')
    .height('100%')
    /* 主轴 = 竖直，这一句是把面板**竖着**居中 */
    .justifyContent(FlexAlign.Center)
    /*
     * 交叉轴 = 水平，**这一句才管左右**。
     *
     * 写成显式的是有意的：Column 的 alignItems 默认就是 Center，所以它今天
     * 是冗余的 —— 但它紧挨着一个看起来"也在居中"的 justifyContent，
     * 少这一行的话，下一个人改这个根节点时很容易把面板弄成左对齐。
     */
    .alignItems(HorizontalAlign.Center)
    .padding({ left: Lacquer.GUTTER, right: Lacquer.GUTTER })
    .backgroundColor(Lacquer.GROUND)
  }

  /**
   * 「仅使用本地功能」：清掉本机的网盘配置，然后记下已同意当前版本。
   *
   * **只动本机** —— `SyncConfig.clear()` 的注释写明了不碰网盘上的数据。
   * 用户想表达的是"这台设备不再同步"，不是"把我的云端备份删掉"。
   *
   * 清配置失败时**不记同意**并留在这一屏：否则用户以为选了本地，实际
   * 网盘配置还在，下一次打开就会自动同步 —— 那正是这一屏要防的事。
   */
  private async chooseLocalOnly(): Promise<void> {
    try {
      await SyncConfig.clear();
    } catch (err) {
      this.privacyMsg = '清除网盘配置失败，请稍后重试';
      hilog.error(0x0000, TAG, '清除网盘配置失败: %{public}s', JSON.stringify(err));
      return;
    }
    Privacy.agreeCurrentVersion();
    this.privacyNeedsUpdate = false;
  }

  /**
   * 隐私政策更新（政策版本变了才出现，每次变化只看一次）。
   *
   * 首启用户走 `privacyGate()`，不经过这里 —— 同意时已经把版本号记成当前版。
   *
   * 1.0.5 的市场版是纯本地单机；1.1.0 起把可选的网盘同步放回市场版，
   * 并申请 INTERNET 权限。这是处理方式的变化，所以老用户启动后不能直接
   * 进主界面，要先看到「这次改了什么」，再明确表一次态：
   *
   *   · 同意并继续 —— 保持原来的设置（原来没配网盘就还是本地）
   *   · 仅使用本地功能 —— 清掉本机的网盘配置，之后不再自动同步
   *
   * 两个选项都会把 `privacy.version` 记成当前版本，所以只弹一次。
   *
   * 1.1.5 又加了一条联网路径（1.1.4 的胶囊「检查更新」），版本号随之
   * 升到 2026-11-25 —— 1.1.x 的老用户也会看到这一屏一次。
   */
  @Builder
  privacyUpdate() {
    Scroll() {
      Column() {
        Column() {
          Text('隐私政策更新')
            .fontSize(Lacquer.SIZE_NAME)
            .fontWeight(FontWeight.Medium)
            .fontColor(Lacquer.INK)
            .width('100%')

          Text(`更新日期：${PRIVACY_UPDATED_AT}`)
            .fontSize(12)
            .fontColor(Lacquer.INK_FAINT)
            .width('100%')
            .margin({ top: 4 })

          Text('「奁 lián」1.1.0 新增了可选的网盘同步，1.1.4 新增了导入应用的「检查更新」。开始使用之前，请重新阅读并同意《隐私政策》。')
            .fontSize(Lacquer.SIZE_BODY)
            .lineHeight(22)
            .fontColor(Lacquer.INK)
            .width('100%')
            .margin({ top: 12 })

          Text(ONLINE
            ? ('· 网盘同步默认不开启：只有你在「设置 → 网盘同步」里填了服务器和账号，\n' +
              '  应用和数据才会传到你自己的网盘。不填，一个网络请求都不会发出去\n\n' +
              '· 传出去的是应用本体、应用数据和附件；它们在你自己的网盘上是明文，\n' +
              '  网盘账号密码用系统密钥库加密\n\n' +
              '· 新增的「网络（INTERNET）」权限用于四处：网盘同步、\n' +
              '  「更新 bento 运行时」、胶囊应用的「检查更新」（你点了之后\n' +
              '  才去该应用声明的地址下载），以及你在「长按应用 → 权限」里\n' +
              '  逐项同意后的应用联网\n\n' +
              '· 开发者仍然没有服务器：数据由这台设备直传你的网盘，不经过我们；\n' +
              '  没有账号、没有统计、没有广告或崩溃上报')
            : ('· 本次只更新了隐私说明的文字，应用仍然不联网。'))
            .fontSize(13)
            .lineHeight(21)
            .fontColor(Lacquer.INK_MUTED)
            .width('100%')
            .margin({ top: 12 })

          Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
            .margin({ top: 16, bottom: 2 })
          Row() {
            Text('查看《隐私政策》全文')
              .fontSize(Lacquer.SIZE_BODY)
              .fontColor(Lacquer.GILT)
              .layoutWeight(1)
            Text('›')
              .fontSize(18)
              .fontColor(Lacquer.INK_FAINT)
          }
          .width('100%')
          .padding({ top: 12, bottom: 12 })
          .onClick(() => {
            openUrl(this.getUIContext().getHostContext() as common.UIAbilityContext,
              PRIVACY_URL);
          })

          Row() {
            Text('同意并继续')
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(Lacquer.INK)
              .letterSpacing(0.4)
          }
          .width('100%')
          .height(50)
          .justifyContent(FlexAlign.Center)
          .backgroundColor(Lacquer.ACCENT)
          .borderRadius(Lacquer.RADIUS_PILL)
          .onClick(() => {
            Privacy.agreeCurrentVersion();
            this.privacyNeedsUpdate = false;
          })

          if (ONLINE) {
            Row() {
              Text('仅使用本地功能（清除网盘配置）')
                .fontSize(15)
                .fontColor(Lacquer.INK_MUTED)
            }
            .width('100%')
            .height(48)
            .justifyContent(FlexAlign.Center)
            .borderRadius(Lacquer.RADIUS_PILL)
            .border({ width: 1, color: Lacquer.HAIRLINE })
            .margin({ top: 10 })
            .onClick(() => {
              this.chooseLocalOnly();
            })
          }

          Row() {
            Text('不同意，退出应用')
              .fontSize(13)
              .fontColor(Lacquer.INK_FAINT)
          }
          .width('100%')
          .height(44)
          .justifyContent(FlexAlign.Center)
          .margin({ top: 6 })
          .onClick(() => {
            const ctx: common.UIAbilityContext =
              this.getUIContext().getHostContext() as common.UIAbilityContext;
            ctx.terminateSelf().catch((err: BusinessError) => {
              hilog.error(0x0000, TAG, '退出失败: %{public}s', JSON.stringify(err));
            });
          })

          if (this.privacyMsg.length > 0) {
            Text(this.privacyMsg)
              .fontSize(12)
              .fontColor(Lacquer.ACCENT)
              .width('100%')
              .margin({ top: 8 })
          }
        }
        .width('100%')
        .constraintSize({ maxWidth: Lacquer.CONTENT_MAX })
        .padding(20)
        .backgroundColor(Lacquer.SURFACE)
        .borderRadius(Lacquer.RADIUS_PANEL)
        .border({ width: 1, color: Lacquer.HAIRLINE })
      }
      .width('100%')
      .alignItems(HorizontalAlign.Center)
      .justifyContent(FlexAlign.Center)
      .padding({ left: Lacquer.GUTTER, right: Lacquer.GUTTER, top: 20, bottom: 20 })
    }
    .width('100%')
    .height('100%')
    .scrollBar(BarState.Off)
    .backgroundColor(Lacquer.GROUND)
  }

  build() {
    /*
     * 首启隐私门槛的分流（服务见 services/Privacy，弹窗见 privacyGate）。
     *
     * 没读完（`Checked` 还是 false）时不渲染任何内容，只铺一块漆底色 ——
     * 读 preferences 是毫秒级的，正常路径几乎看不见这一帧；而它挡住的
     * 是"读出来是没同意、用户却已经看到甚至点到了首页"这种时序漏洞。
     * 同意过的人下一帧就进 home()，背景色本来就是同一块漆底，没有跳变。
     */
    if (!this.privacyChecked) {
      Column()
        .width('100%')
        .height('100%')
        .backgroundColor(Lacquer.GROUND)
    } else if (!this.privacyAgreed) {
      this.privacyGate()
    } else if (this.privacyNeedsUpdate) {
      this.privacyUpdate()
    } else {
      this.home()
    }
  }
}

/**
 * 徽章底色。三种格式 = 三种把材料嵌进漆里的工艺：
 *
 *   capsule → 螺钿（贝壳嵌片的暖白）
 *   bento   → 描金（金色勾线）
 *   html    → 素髹朱漆（最朴素的一种，不嵌任何东西）
 *
 * 这个映射不是随便配的：**html 的"素"正好对应它的性质** —— 文件里
 * 不带数据，就是一层漆。用户看久了会形成直觉，不需要每次去读说明。
 */
function badgeGround(format: AppFormat): Resource {
  if (format === AppFormat.CAPSULE) {
    return Lacquer.BADGE_NEUTRAL;
  }
  if (format === AppFormat.BENTO) {
    return Lacquer.GILT_WASH;
  }
  if (format === AppFormat.HTML) {
    return Lacquer.ACCENT_WASH;
  }
  return Lacquer.GROUND;
}

/** 徽章文字色。 */
function badgeInk(format: AppFormat): Resource {
  if (format === AppFormat.CAPSULE) {
    return Lacquer.INK;
  }
  if (format === AppFormat.BENTO) {
    return Lacquer.GILT;
  }
  if (format === AppFormat.HTML) {
    return Lacquer.ACCENT;
  }
  return Lacquer.INK_MUTED;
}
