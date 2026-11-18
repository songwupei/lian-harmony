import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { webview } from '@kit.ArkWeb';
import { promptAction, router, window } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { CapsuleBridge, BRIDGE_ASYNC_METHODS, BRIDGE_SYNC_METHODS } from '../bridge/CapsuleBridge';
import { LianHost } from '../services/LianHost';
import { DownloadHandler } from '../services/DownloadHandler';
import { Csp } from '../web/Csp';
import { appEntryUrl } from '../web/LianScheme';
import { mimeOf, RouteKind, RouteResult, routeLianUrl, isEntryDocument } from '../web/SchemeRouter';
import { injectShim } from '../web/ShimInjector';
import { Lacquer } from '../components/Tokens';

const TAG: string = 'AppRunner';

/** 这些类型按文本读，其余按二进制读。 */
function isTextMime(mime: string): boolean {
  return mime.startsWith('text/') || mime === 'application/javascript' ||
    mime === 'application/json' || mime === 'image/svg+xml';
}

/**
 * 运行一个单文件 HTML 应用。
 *
 * 三件事必须同时成立，应用才能跑起来：
 *  1. Web 组件声明期就挂上 .javaScriptProxy —— 保证 window.capsuleBridge 在
 *     应用第一行脚本执行前就存在（用 registerJavaScriptProxy 会晚一整轮加载）
 *  2. onInterceptRequest 接管 lian:// —— 应用的全部资源（页面、样式、资产）都
 *     从这里出去，应用没有别的读文件途径
 *  3. 入口 HTML 在响应体里注入垫片 —— 见 ShimInjector 的注释
 */
@Entry
@Component
struct AppRunner {
  @State appId: string = '';
  @State appName: string = '';
  @State entry: string = 'index.html';
  @State loadError: string = '';
  /**
   * 这台**设备**是不是大屏（窗口短边 ≥ 600vp）。
   *
   * 注意读的不是"当前窗口宽不宽"：手机在应用里横过来时窗口也是宽的，但那台
   * 设备的短边还是 360vp。离开应用时该不该收回竖屏，问的是设备。
   * 见 services/Breakpoints 的类注释。默认 false = 手机行为。
   */
  @StorageProp('lianDeviceWide') deviceWide: boolean = false;
  /**
   * 顶栏是否展开。进入应用时先显示，约 2 秒后收起，把 44vp 还给 WebView。
   * 收起后屏幕最上方 18vp 是召回热区；点热区展开顶栏，再点「‹ 返回」。
   * 用户可以在「设置 → 外观」里关掉自动收起。
   */
  @State barVisible: boolean = true;
  /** 自动收顶栏的偏好，由 UiPrefs 初始化后写进 AppStorage */
  @StorageProp('lianAutoHideAppBar') autoHideBar: boolean = true;
  /** 收起定时器；-1 表示没有在等 */
  private barTimer: number = -1;
  private controller: webview.WebviewController = new webview.WebviewController();
  /**
   * 桥接实例。**必须持有强引用**。
   *
   * ArkWeb 对注册进去的对象只持弱引用：一旦 ArkTS 侧不再有强引用指向它，
   * 原生代理就会被回收，之后每次 JS 调用都报
   * `native proxy object not found, name:capsuleBridge`。
   *
   * 所以这里既不能临时构造、也不能做强转 —— `this.bridge as Object` 会产生一个
   * 立刻失去引用的包装对象，正是这个坑。传进去的必须是这个字段本身。
   */
  private bridge: CapsuleBridge | null = null;
  /**
   * 下载接管用的两个对象，**同样必须持有强引用**（理由见上面 bridge 那段）。
   *
   * delegate 本身是 ArkWeb 那边的对象，但它的回调闭包指着 handler，
   * 两个都得活着下载链路才在。
   */
  private downloads: DownloadHandler | null = null;
  private downloadDelegate: webview.WebDownloadDelegate | null = null;
  private ready: boolean = false;
  /** 标记是否已经完成一次"注册后的重新加载"，避免 onControllerAttached 重复触发时反复刷新。 */
  private reloadedAfterRegister: boolean = false;

  /**
   * 进出这个页面时切换窗口朝向。
   *
   * ## 为什么只在应用运行页允许横屏
   *
   * **容器不该替应用决定朝向** —— 它根本不知道一个 HTML 应用是竖屏还是横屏
   * 设计的。幻灯片（bento）本来就是横向的；看板、表格也一样。竖屏设计的应用
   * 转过去会难看，但用户自己转回来就行，这比"永远转不了"好。
   *
   * 奁自己的界面（首页、设置）仍然是竖屏 —— 那是按手机竖屏排的。
   *
   * ## 离开时必须收回来
   *
   * `setPreferredOrientation` 是**对窗口**设的，而窗口是共享的。不收的话
   * 用户在应用里横过来、返回首页，首页也跟着横着 —— 那个页面从没按横屏排过。
   *
   * ## 为什么吞掉异常
   *
   * 朝向是锦上添花，不是功能本身。拿不到窗口（极罕见）时**不该让应用打不开**。
   */
  private setOrientation(o: window.Orientation): void {
    try {
      const ctx: common.UIAbilityContext =
        this.getUIContext().getHostContext() as common.UIAbilityContext;
      window.getLastWindow(ctx).then((w: window.Window) => {
        w.setPreferredOrientation(o).catch((err: BusinessError) => {
          hilog.warn(0x0000, TAG, '设置朝向失败: %{public}s', JSON.stringify(err));
        });
      }).catch((err: BusinessError) => {
        hilog.warn(0x0000, TAG, '取窗口失败: %{public}s', JSON.stringify(err));
      });
    } catch (err) {
      hilog.warn(0x0000, TAG, '设置朝向异常: %{public}s', JSON.stringify(err));
    }
  }

  aboutToAppear(): void {
    // 应用跑起来就允许旋转（跟随系统自动旋转开关）
    this.setOrientation(window.Orientation.AUTO_ROTATION);
    const raw: Object | undefined = router.getParams() as Record<string, Object>;
    const params: Record<string, Object> | null =
      (raw === undefined || raw === null) ? null : raw as Record<string, Object>;
    if (params === null) {
      this.loadError = '缺少 appId 参数';
      return;
    }
    const id: Object | undefined = params['appId'];
    if (typeof id !== 'string' || (id as string).length === 0) {
      this.loadError = '缺少 appId 参数';
      return;
    }
    this.appId = id as string;
    this.appName = typeof params['name'] === 'string' ? params['name'] as string : this.appId;

    const manifest = LianHost.get().registry().readManifest(this.appId);
    if (manifest === null) {
      this.loadError = `应用不存在或 manifest 损坏: ${this.appId}`;
      return;
    }
    this.entry = manifest.entry;
    // appId 由宿主从参数取，桥接实例也因此被钉死在这个应用上 ——
    // H5 无论怎么构造 URL 都读不到别的应用的数据。
    this.bridge = LianHost.get().makeBridge(this.appId);
    this.ready = true;
    // 页面加载完 onPageEnd 会再排一次；这里排在前面，防止某些内核不回调 onPageEnd
    this.scheduleBarHide(2600);
  }

  aboutToDisappear(): void {
    this.clearBarTimer();
    /*
     * **收回竖屏**：窗口是共享的，不收的话返回到首页也还是横的，
     * 而首页从没按横屏排过。
     *
     * ## 但大屏设备上"收回竖屏"是错的
     *
     * 平板和展开态的折叠屏**本来就该横着用** —— 对它们设 PORTRAIT 会把整台
     * 设备拧 90°，首页也跟着立起来。那才是真的难看。
     *
     * ## 判据必须是**短边**（deviceWide），不是"当前窗口宽不宽"
     *
     * 手机在应用里横过来时，当前宽高看着也是"宽屏"。要是拿那个当判据，
     * 手机横屏退出应用就**留在横屏**了 —— 正好把上面防的那个 bug 放回来。
     * 短边与"怎么拿着"无关：手机横竖都是 360vp，平板都是 ≥600vp。
     *
     * 大屏上交给系统（AUTO_ROTATION_RESTRICTED 跟随传感器，但尊重用户的
     * 旋转锁）—— 容器不替用户决定拿着平板的姿势。
     */
    this.setOrientation(this.deviceWide
      ? window.Orientation.AUTO_ROTATION_RESTRICTED
      : window.Orientation.PORTRAIT);
    // 页面关闭前落盘，避免最后几次写操作随页面一起消失
    LianHost.get().batcher().flush().catch((err: BusinessError) => {
      hilog.error(0x0000, TAG, '离开应用前 flush 失败: %{public}s', JSON.stringify(err));
    });
    // SDK 明确要求 registerJavaScriptProxy 与释放接口配对，
    // 否则 ArkWeb 持有的那份引用不会释放。
    // 方法名是 deleteJavaScriptRegister（不是 deleteJavaScriptProxy）。
    try {
      this.controller.deleteJavaScriptRegister('capsuleBridge');
    } catch (err) {
      hilog.warn(0x0000, TAG, '注销桥接失败（可能尚未注册）: %{public}s', JSON.stringify(err));
    }
  }

  /**
   * 取桥接实例，顺带做非空收窄。
   *
   * 不能在 build() 里写局部变量，也不指望 ArkTS 对 this.bridge 做跨字段收窄，
   * 所以统一从这里拿 —— 拿不到就是真的没准备好，抛出来比传个半成品强。
   */
  private requireBridge(): CapsuleBridge {
    if (this.bridge === null) {
      throw new Error('桥接尚未就绪');
    }
    return this.bridge;
  }

  private clearBarTimer(): void {
    if (this.barTimer !== -1) {
      clearTimeout(this.barTimer);
      this.barTimer = -1;
    }
  }

  /**
   * 安排一次自动收起。
   *
   * 延迟是给用户看清「这是哪个应用、返回在哪」的，不是动画时长 ——
   * 动画本身 180ms。页面加载完会重新排一次，所以读得慢也不会空等。
   */
  private scheduleBarHide(ms: number): void {
    this.clearBarTimer();
    if (!this.autoHideBar || this.loadError.length > 0) {
      return;
    }
    this.barTimer = setTimeout(() => {
      this.barTimer = -1;
      animateTo({ duration: 180, curve: Curve.EaseOut }, () => {
        this.barVisible = false;
      });
    }, ms);
  }

  /** 点屏幕最上方的热区：把整条栏召回来，4 秒后再收。 */
  private showAppBar(): void {
    this.clearBarTimer();
    animateTo({ duration: 180, curve: Curve.EaseOut }, () => {
      this.barVisible = true;
    });
    this.scheduleBarHide(4200);
  }

  /**
   * 顶栏。高度参与动画，收起时整行压到 0 并裁掉 —— WebView 会跟着重排，
   * 应用里的 `resize` 监听（比如电梯游戏）能收到新的画布尺寸。
   */
  @Builder
  appBar() {
    Row() {
      Text('‹ 返回')
        .fontSize(16)
        .fontColor(Lacquer.INK)
        .padding({ left: 16, right: 16, top: 12, bottom: 12 })
        .onClick(() => {
          this.clearBarTimer();
          router.back();
        })
      Text(this.appName)
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor(Lacquer.INK)
        .layoutWeight(1)
        .textAlign(TextAlign.Center)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text('  ').width(60)
    }
    .width('100%')
    .height(this.barVisible ? 44 : 0)
    .opacity(this.barVisible ? 1 : 0)
    .clip(true)
    .backgroundColor(Lacquer.SURFACE)
  }

  /** 收起后的召回热区：18vp，很淡的一个小箭头，不挡内容。 */
  @Builder
  appBarHandle() {
    Row() {
      Text('⌄')
        .fontSize(13)
        .fontColor(Lacquer.INK_FAINT)
        .opacity(0.7)
    }
    .width('100%')
    .height(18)
    .justifyContent(FlexAlign.Center)
    .onClick(() => {
      this.showAppBar();
    })
  }

  /**
   * Web 宿主。
   *
   * 抽成 @Builder 而不是写在 build() 里，是为了让 bridge 以**方法参数**的形式
   * 传进来 —— 参数类型是非空的 CapsuleBridge，也就不需要在调用点多做一次类型
   * 转换，从根上避免"强转产生临时对象被回收"那个坑。
   */
  @Builder
  appWebView(bridge: CapsuleBridge) {
    /**
     * 初始地址必须是 about:blank —— 这是整个注入方案的关键。
     *
     * `registerJavaScriptProxy` **只对"下一次加载"的页面生效**。ArkWeb 的组件
     * 初始化和页面加载是并行的，注册不阻塞加载；页面解析可能在微秒级完成，
     * 注入慢于加载，H5 首段脚本调用时对象还不存在。
     *
     * 真机实测（Mate 60 Pro / API 26）三种写法的结果：
     *  1. `.javaScriptProxy()` 属性 + 直接加载真实页 —— JS 上 20 个方法全在、
     *     typeof 都是 function，但一调用原生侧报
     *     `native proxy object not found, name:capsuleBridge`，返回 null。
     *     对象只剩空壳，ArkWeb 没持有它。
     *  2. `registerJavaScriptProxy` 放在 onControllerAttached 里、同时直接加载
     *     真实页 —— 同样失败，因为这一次加载早于注册生效。
     *  3. **本方案**：先 about:blank，在 onControllerAttached（控制器已绑定、
     *     注册接口可用）里注册，注册完成后手动 loadUrl 真实地址。真实页面因此
     *     是"注册之后的那一次加载"，H5 首行脚本就能拿到可用的桥接对象。
     */
    Web({ src: appEntryUrl(this.appId, this.entry), controller: this.controller })
      .onControllerAttached(() => {
        try {
          // 接上回传通道：桥接方法算完之后，靠这条路径把结果送回页面。
          // runJavaScript 执行的是页面里的全局函数 __capsuleDeliver（垫片提供）。
          bridge.setDelivery((callbackId: string, json: string): void => {
            // JSON.stringify 会把结果里的引号、换行等转义好，拼出来的是一段
            // 合法的 JS 字符串字面量 —— 不能让裸 JSON 直接拼进脚本
            const script: string =
              `window.__capsuleDeliver(${JSON.stringify(callbackId)},${JSON.stringify(json)})`;
            this.controller.runJavaScript(script).catch((err: BusinessError) => {
              hilog.error(0x0000, TAG, '回传结果失败: %{public}s', JSON.stringify(err));
            });
          });
          this.controller.registerJavaScriptProxy(
            bridge, 'capsuleBridge', BRIDGE_SYNC_METHODS, BRIDGE_ASYNC_METHODS);

          /*
           * 接管下载 —— 最后一条导出口。
           *
           * 网页里 `<a download>`、`URL.createObjectURL(blob)` 这类**根本不会碰到
           * 桥接**：ArkWeb 自己就把它们当下载处理了。不接管的话，用户点了导出
           * 什么都不会发生。原生下载器负责传输（cookie、重定向、blob URL 它
           * 都处理得了，而这些 rcp 做不到），我们只负责下到哪、下完交给谁。
           *
           * 提示用 toast 而不是对话框：下载是用户主动触发的一次性动作，
           * 不该再拦一个需要点击的框。
           */
          const downloads: DownloadHandler = new DownloadHandler(
            LianHost.get().appContext(), LianHost.get().fileExporter(), this.appId);
          downloads.setNotify((message: string, ok: boolean): void => {
            promptAction.showToast({ message: message, duration: 2200 });
          });
          this.downloads = downloads;
          this.downloadDelegate = downloads.delegate();
          this.controller.setDownloadDelegate(this.downloadDelegate);
          hilog.info(0x0000, TAG, '下载接管已挂上: %{public}s', this.appId);
          /**
           * 注册完之后必须让页面再加载一次。
           *
           * `registerJavaScriptProxy` 只对**下一次加载**生效 —— 组件绑定
           * 时那次初始加载早就跑在注册前面了。真机日志能看到初始加载时
           * `RegisterArkJSfunction name : capsuleBridge` 已经打出、JS 侧
           * 20 个方法也都在（typeof 都是 function），但一调用原生侧就报
           * `native proxy object not found` —— 对象是在这次加载之后才被
           * ArkWeb 持有的。
           *
           * 这里用 loadUrl 重新导航而不是把 src 设成 about:blank 再切回来：
           * Web 的 src 是数据绑定的，ArkUI 在绑定时会把 src 值再应用一次，
           * 那一下会盖掉 loadUrl 的结果 —— 试过，结果是白屏（日志里
           * `LoadUrl url:lian://...` 后同一毫秒紧跟 `LoadUrl url:about:blank`）。
           * 让 src 和目标地址一致，这个"再应用"就是无害的。
           */
          if (!this.reloadedAfterRegister) {
            this.reloadedAfterRegister = true;
            this.controller.loadUrl(appEntryUrl(this.appId, this.entry));
            hilog.info(0x0000, TAG, '桥接已注册，重新加载以生效: %{public}s', this.appId);
          }
        } catch (err) {
          hilog.error(0x0000, TAG, '桥接注册失败: %{public}s', JSON.stringify(err));
        }
      })
      /**
       * JS 对话框必须显式接管。
       *
       * 不注册这三个回调时，ArkWeb **静默丢弃** alert/confirm/prompt ——
       * confirm() 直接返回 false、alert() 什么都不显示。真机上表现为：
       * 应用弹的二次确认框根本没出现，用户点"删除"像是没反应（实测踩到）。
       * 任何用原生对话框的应用都会中招。
       *
       * 回调返回 true 表示"应用自己处理了，不要走 ArkWeb 的默认对话框"，
       * 由我们用 ArkUI 的原生弹窗接管 —— 这样外观和容器一致，也才谈得上
       * 在确认框里做 §11.4 要求的破坏性操作二次确认。
       */
      .onAlert((event: OnAlertEvent): boolean => {
        promptAction.showDialog({
          title: '来自应用的消息',
          message: event.message,
          buttons: [{ text: '知道了', color: Lacquer.ACCENT }]
        }).then(() => {
          event.result.handleConfirm();
        }).catch(() => {
          event.result.handleConfirm();
        });
        return true;
      })
      .onConfirm((event: OnConfirmEvent): boolean => {
        promptAction.showDialog({
          message: event.message,
          buttons: [
            { text: '取消', color: Lacquer.INK_MUTED },
            { text: '确定', color: Lacquer.ACCENT }
          ]
        }).then((res: promptAction.ShowDialogSuccessResponse) => {
          if (res.index === 1) {
            event.result.handleConfirm();
          } else {
            event.result.handleCancel();
          }
        }).catch(() => {
          // 弹窗失败按"取消"处理：破坏性操作宁可不做
          event.result.handleCancel();
        });
        return true;
      })
      .onPrompt((event: OnPromptEvent): boolean => {
        // 输入框还没做。明确取消而不是返回空串 —— 返回空串会让应用以为
        // 用户提交了一个空值，比"用户取消"更糟。
        hilog.warn(0x0000, TAG, '应用调用了 prompt()，容器暂未实现输入框，按取消处理');
        promptAction.showDialog({
          title: '暂不支持输入框',
          message: `${event.message}\n\n（奁当前版本还不支持 prompt，这次操作已取消）`,
          buttons: [{ text: '知道了', color: Lacquer.ACCENT }]
        }).then(() => {
          event.result.handleCancel();
        }).catch(() => {
          event.result.handleCancel();
        });
        return true;
      })
      // —— 接管 lian://
      .onInterceptRequest((event: OnInterceptRequestEvent): WebResourceResponse | null => {
        return this.serve(event);
      })
      .javaScriptAccess(true)
      .domStorageAccess(true)     // 应用降级到 localStorage 时需要
      .fileAccess(false)          // 不需要：所有文件都由 lian:// 出口
      .imageAccess(true)
      /*
       * 必须显式打开 —— **这一条决定"宽屏上应用能不能用满画布"**。
       *
       * ArkWeb 解析不解析页面里的 viewport meta，看的是 UA 里有没有
       * `"Mobile"`：手机上默认解析，**平板上默认不解析**（UA 是
       * `(Tablet; OpenHarmony…)`）。不打开的话，应用自己声明的
       * `width=device-width` 会被**静默忽略**，页面按默认布局宽度排版，
       * 多出来的那几百 vp 就只是一片留白 —— 而且页面上看不出任何错误。
       *
       * 换句话说：容器这边再怎么把 Web 撑满，应用那边也感觉不到。
       * 这条是"应用吃满画布"那个决策的**前提**，不是优化。
       *
       * 手机上行为不变（UA 含 Mobile，本来就是解析的）。
       *
       * 别用 initialScale()：那是钉死一个缩放比例，会把 meta 直接盖掉。
       */
      .metaViewport(true)
      .onPageEnd(() => {
        hilog.info(0x0000, TAG, '页面加载完成: %{public}s', this.appId);
        // 加载慢的时候 aboutToAppear 那次可能已经在页面出来前烧完了，重排一次
        this.scheduleBarHide(2200);
      })
      .onErrorReceive((e: OnErrorReceiveEvent) => {
        hilog.error(0x0000, TAG, '资源加载失败: %{public}s',
          e.request ? e.request.getRequestUrl() : '?');
      })
      .width('100%')
      .layoutWeight(1)
  }

  build() {
    Stack({ alignContent: Alignment.TopStart }) {
      Column() {
        /*
         * 顶栏：应用名 + 返回。
         * 用漆奁的配色而不是浅色 —— 运行页和首页是一体的，顶栏跳成白底会很割裂。
         * 应用自己的页面有 design-system.css，那是另一套，互不干扰。
         *
         * 自动收起后整行高度归零，WebView 自己会重排；见 appBar()。
         */
        this.appBar()

        if (this.loadError.length > 0) {
          Column() {
            Text(this.loadError)
              .fontSize(14)
              .fontColor(Lacquer.ACCENT)
              .padding(24)
          }
          .layoutWeight(1)
          .justifyContent(FlexAlign.Center)
        } else if (this.ready) {
          this.appWebView(this.requireBridge())
        }
      }
      .width('100%')
      .height('100%')

      /*
       * 收起后只留顶部召回热区，不盖应用自己的左上角标题。
       * 返回靠顶部热区召回顶栏；不依赖系统返回手势 —— ArkWeb 可能自己消费掉。
       */
      if (!this.barVisible && this.loadError.length === 0) {
        this.appBarHandle()
      }
    }
    .width('100%')
    .height('100%')
  }

  /**
   * lian:// 的唯一出口。
   *
   * 返回 null 表示"这次请求不归我管"，ArkWeb 会按常规继续加载 ——
   * about:blank、data: 这类内部请求必须放行，全拦会白屏。
   */
  private serve(event: OnInterceptRequestEvent): WebResourceResponse | null {
    const url: string = event.request.getRequestUrl();
    if (!url.startsWith('lian://')) {
      return null;
    }

    const route: RouteResult = routeLianUrl(url, LianHost.get().filesDir(), this.appId);
    if (route.kind === RouteKind.REJECTED) {
      hilog.warn(0x0000, TAG, '拒绝请求 %{public}s：%{public}s', url, route.reason);
      return this.plainResponse(403, `403 ${route.reason}`);
    }

    try {
      const mime: string = mimeOf(route.target);
      if (route.kind === RouteKind.PLATFORM_FILE) {
        return this.serveRawfile(route.target, mime);
      }
      // 入口页要注入垫片；其他文件原样发出
      const wantShim: boolean =
        route.kind === RouteKind.APP_FILE && isEntryDocument(url, this.entry);
      return this.serveSandbox(route.target, mime, wantShim);
    } catch (err) {
      hilog.error(0x0000, TAG, '读取失败 %{public}s: %{public}s', url, JSON.stringify(err));
      return this.plainResponse(404, '404 Not Found');
    }
  }

  private serveSandbox(path: string, mime: string, withShim: boolean): WebResourceResponse {
    const resp: WebResourceResponse = new WebResourceResponse();
    resp.setResponseCode(fs.accessSync(path) ? 200 : 404);
    resp.setResponseMimeType(mime);
    if (withShim) {
      const html: string = fs.readTextSync(path);
      // localStorage 的影子副本必须在这里同步取出来一起注入 ——
      // 异步读会晚一整轮，应用会先看到空的 localStorage（见 ShimInjector）
      const lsSeed: string = LianHost.get().localStorage().dumpSync(this.appId);
      resp.setResponseEncoding('utf-8');
      resp.setResponseData(injectShim(html, lsSeed));

      /*
       * CSP 只加在**入口文档**上。
       *
       * 文档的 CSP 约束它发起的全部子资源请求，所以 JS/CSS/图片不必各自
       * 再带一份；反过来，只给某个 JS 文件加 CSP 是没用的 —— 策略是跟着
       * 文档走的。
       *
       * **权限在这里真正落地**：`network` 没给 → `connect-src 'none'` →
       * 应用在浏览器层面发不出请求。授权界面上那个开关之所以不是装饰，
       * 就是因为关掉它真的会断网。
       *
       * 必须同步取权限：这个回调要同步返回响应，异步拿到值时响应早发出去了。
       */
      const granted: Set<string> =
        LianHost.get().permissions().grantedSync(this.appId);
      const headers: Header[] = [{
        headerKey: 'Content-Security-Policy',
        headerValue: Csp.build(granted)
      }];
      resp.setResponseHeader(headers);
    } else if (isTextMime(mime)) {
      resp.setResponseEncoding('utf-8');
      resp.setResponseData(fs.readTextSync(path));
    } else {
      resp.setResponseData(this.readBytes(path));
    }
    resp.setResponseIsReady(true);
    return resp;
  }

  private serveRawfile(rel: string, mime: string): WebResourceResponse {
    // rawfile 只能在构造响应时用同步接口读；这里用 getRawFileContentSync
    const bytes: Uint8Array = LianHost.get().appContext().resourceManager
      .getRawFileContentSync(rel);
    const resp: WebResourceResponse = new WebResourceResponse();
    resp.setResponseCode(200);
    resp.setResponseMimeType(mime);
    if (isTextMime(mime)) {
      resp.setResponseEncoding('utf-8');
      resp.setResponseData(new util.TextDecoder().decodeToString(bytes));
    } else {
      resp.setResponseData(bytes.buffer.slice(bytes.byteOffset,
        bytes.byteOffset + bytes.byteLength));
    }
    resp.setResponseIsReady(true);
    return resp;
  }

  private readBytes(path: string): ArrayBuffer {
    const stat = fs.statSync(path);
    const buf: ArrayBuffer = new ArrayBuffer(stat.size);
    const f = fs.openSync(path, fs.OpenMode.READ_ONLY);
    try {
      fs.readSync(f.fd, buf);
    } finally {
      fs.closeSync(f);
    }
    return buf;
  }

  private plainResponse(code: number, body: string): WebResourceResponse {
    const resp: WebResourceResponse = new WebResourceResponse();
    resp.setResponseCode(code);
    resp.setResponseMimeType('text/plain');
    resp.setResponseEncoding('utf-8');
    resp.setResponseData(body);
    resp.setResponseIsReady(true);
    return resp;
  }
}
