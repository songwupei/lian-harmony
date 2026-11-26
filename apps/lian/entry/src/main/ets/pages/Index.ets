import { promptAction, router } from '@kit.ArkUI';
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
import { ONLINE } from '../services/Cap';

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
    /*
     * 这里**不再做任何隐私同意检查**。
     *
     * 2026-11-26 审核打回：「应用出现两个隐私弹窗」—— 应用市场侧的标准化
     * 隐私声明托管服务已经在首次启动时弹了一次系统弹窗，应用自己再做一个
     * 首启门槛就是第二次。FAQ（agc-help-privacy-policy-faq-0000002342315628）
     * 的要求是：**删除自行构建的隐私声明弹窗**，同意/拒绝与重新签署都交给
     * 托管服务；应用内只保留用户主动查看的政策正文（设置 → 隐私）。
     *
     * 所以这里没有「读同意状态 → 决定渲染哪一屏」的等待：首页直接出来。
     * 别再加回来 —— 加了就是第三次审核打回。历史实现见 1.1.5 及以前的
     * `services/Privacy.ets`（已删除）。
     */
    this.waitForHost(0);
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

  build() {
    /*
     * 首页直接渲染，不再有隐私弹窗分流。
     *
     * 首次启动的隐私声明与同意由应用市场侧的**标准化隐私声明托管服务**
     * 统一展示；应用自己再弹一次（首启门槛）或再拦一次（政策版本更新）
     * 就是「应用出现两个隐私弹窗」，2026-11-26 审核已因此打回。
     * 应用内只保留「设置 → 隐私」里用户主动查看的摘要和完整版链接。
     *
     * 外面这层 Column 只是 `build()` 的根容器 —— @Builder 不能直接当
     * @Entry 的根节点（编译器要求根是容器组件），所以包一层，样式和
     * home() 自己的底色一致，不会多出一块可见区域。
     */
    Column() {
      this.home()
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Lacquer.GROUND)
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
