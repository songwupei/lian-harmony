import { window, display, UIContext } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { Lacquer } from '../components/Tokens';

const TAG: string = 'Breakpoints';

/**
 * 窗口断点：把「这个窗口够不够宽」广播进 `AppStorage`，各处用
 * `@StorageProp` 消费 —— 跟 `lianNotice` / `lianReloadApps` 是同一套约定。
 *
 * ## 为什么不用 mediaquery
 *
 * 字苗 2026-10-12 实测踩过：`UIContext.getMediaQuery().matchMediaSync(
 * '(min-width: 600vp)')` 在平板上（窗口实测 1440×960vp）**恒为 false**，
 * 换五种条件串写法全部一样，之后也没有 change 回调。原因是 `matches` 是
 * **注册那一刻的快照**，而注册时 UI 还没排布、量到的是 0×0。
 * 那条路在本工程下不可靠，不用。
 *
 * ## 为什么挂在 window 上、而不是某个页面里
 *
 * 由 `EntryAbility.onWindowStageCreate` 用 `getMainWindowSync()` 在
 * `loadContent` **之前**调用。晚一步的话，平板上的首页会先按窄屏画一帧
 * 再抖成宽屏 —— 那一帧很显眼。挂在这里还有个好处：没有"谁负责注销"的
 * 页面生命周期问题。
 *
 * ## 三个量，各管一件事
 *
 * | 键 | 判定 | 谁用 |
 * |---|---|---|
 * | `lianLayoutWide` | `w ≥ 600 && h ≥ 600` | 版式：限宽居中、列数之外的宽屏分支 |
 * | `lianDeviceWide` | `min(w,h) ≥ 600` | **朝向**：AppRunner 判断"要不要收回竖屏" |
 * | `lianWindowVpWidth` | `w` | 版心居中时算左右留白 |
 *
 * `lianDeviceWide` 用**短边**，是因为它要回答的不是"这个窗口现在宽不宽"，
 * 而是"**这台设备**是不是大屏"。手机在应用里横过来时窗口是宽的，但那台
 * 设备的短边还是 360vp —— 拿 `lianLayoutWide` 去判断朝向，
 * 手机横屏退出应用就会**留在横屏**，正好把 AppRunner 里防的那个 bug 放回来。
 *
 * ## 折叠屏：只有一条布局通路
 *
 * 展开 / 合上 / 转屏 / 分屏拖拽，**全部**表现为 `windowSizeChange`。
 * `foldStatusChange` 只用来打日志 —— 出问题时能从 hilog 一眼看出当时是什么
 * 形态，但**布局不走它**。两个真值来源迟早会打架，所以刻意只留一个。
 */
export class Breakpoints {
  /** 版式宽屏（宽、高都达标） */
  static readonly KEY_WIDE: string = 'lianLayoutWide';
  /** 设备大屏（短边达标，与怎么拿着无关） */
  static readonly KEY_DEVICE_WIDE: string = 'lianDeviceWide';
  /** 当前窗口宽度（vp），版心居中算留白用 */
  static readonly KEY_VP_WIDTH: string = 'lianWindowVpWidth';

  private static win: window.Window | undefined = undefined;
  private static onSize: ((size: window.Size) => void) | undefined = undefined;
  private static onFold: ((status: display.FoldStatus) => void) | undefined = undefined;

  /**
   * 注册并广播当前断点。
   *
   * **幂等**：重复调用只注册一次监听，但每次都会重新广播一遍当前值 ——
   * 重进页面时拿到的要是准的。`then` 之后再判一次是有意的：两个 attach
   * 并发进来时，晚那个不能把监听挂两遍。
   */
  static attach(win: window.Window): void {
    if (Breakpoints.win !== undefined) {
      Breakpoints.publishFrom(Breakpoints.win);
      return;
    }
    Breakpoints.win = win;

    const cb: (size: window.Size) => void = (size: window.Size) => {
      // 直接用回调带过来的尺寸，不再回查一次 windowRect
      Breakpoints.publishPx(win, size.width, size.height);
    };
    Breakpoints.onSize = cb;
    try {
      win.on('windowSizeChange', cb);
    } catch (err) {
      hilog.warn(0x0000, TAG, '监听窗口尺寸失败: %{public}s', JSON.stringify(err));
    }

    Breakpoints.publishFrom(win);
    Breakpoints.watchFold();
  }

  /** 注销。和 attach 成对，在 `EntryAbility.onWindowStageDestroy` 里调。 */
  static detach(): void {
    const w: window.Window | undefined = Breakpoints.win;
    const cb: ((size: window.Size) => void) | undefined = Breakpoints.onSize;
    if (w !== undefined && cb !== undefined) {
      try {
        w.off('windowSizeChange', cb);
      } catch (err) {
        hilog.warn(0x0000, TAG, '注销窗口尺寸监听失败: %{public}s', JSON.stringify(err));
      }
    }
    const fc: ((status: display.FoldStatus) => void) | undefined = Breakpoints.onFold;
    if (fc !== undefined) {
      try {
        display.off('foldStatusChange', fc);
      } catch (err) {
        hilog.warn(0x0000, TAG, '注销折叠状态监听失败: %{public}s', JSON.stringify(err));
      }
    }
    Breakpoints.win = undefined;
    Breakpoints.onSize = undefined;
    Breakpoints.onFold = undefined;
  }

  /** 当前是不是宽屏版式。读不到一律当窄屏 —— 见下面 publish 的注释。 */
  static isWide(): boolean {
    return AppStorage.get<boolean>(Breakpoints.KEY_WIDE) === true;
  }

  /**
   * 读窗口属性并广播。
   *
   * 用 `win.getUIContext().px2vp()`，**不用全局 `px2vp()`** ——
   * 全局那个在 API 18 已废弃（正好是本工程的 compatibleSdkVersion），
   * 替换在 `UIContext` 上。UIContext 直接从窗口拿，不用额外参数。
   *
   * **幂等、随时可调**：从 `onPageShow` 之类的时机再调一次是安全的，
   * 值没变就不会有任何副作用（日志也只在翻转时打）。
   */
  static refresh(): void {
    if (Breakpoints.win !== undefined) {
      Breakpoints.publishFrom(Breakpoints.win);
    }
  }

  private static publishFrom(win: window.Window): void {
    let rect: window.Rect;
    try {
      rect = win.getWindowProperties().windowRect;
    } catch (err) {
      // 量不到就当窄屏：退化成改动前的版式，而不是退化成坏的宽屏版式
      hilog.warn(0x0000, TAG, '读窗口尺寸失败，按窄屏处理: %{public}s',
        JSON.stringify(err));
      Breakpoints.set(false, false, 0, 0);
      return;
    }
    Breakpoints.publishPx(win, rect.width, rect.height);
  }

  /** px 尺寸 → vp → 判定并广播。两个入口（主动查 / 变化回调）都走这里。 */
  private static publishPx(win: window.Window, pxW: number, pxH: number): void {
    const vpW: number | null = Breakpoints.toVp(win, pxW);
    const vpH: number | null = Breakpoints.toVp(win, pxH);
    if (vpW === null || vpH === null) {
      hilog.warn(0x0000, TAG, '换算 vp 失败，按窄屏处理（窗口 %{public}d×%{public}d px）',
        pxW, pxH);
      Breakpoints.set(false, false, 0, 0);
      return;
    }

    const wide: boolean = vpW >= Lacquer.BP_WIDE_VP && vpH >= Lacquer.BP_MIN_HEIGHT_VP;
    const deviceWide: boolean = Math.min(vpW, vpH) >= Lacquer.BP_WIDE_VP;
    Breakpoints.set(wide, deviceWide, vpW, vpH);
  }

  /**
   * px → vp，两条路。
   *
   * ## 为什么必须有第二条
   *
   * attach 发生在 `loadContent` **之前** —— 那正是为了避免首帧按窄屏画。
   * 但那个时刻 `win.getUIContext()` 还没就绪，**必抛 1300002**
   * （真机上实测：`{"code":1300002}`）。所以只走 UIContext 的话第一次广播
   * 一定失败，首帧仍然是窄屏 —— 等于 attach 提前没有任何意义。
   *
   * 退路用 display 的密度自己算：那个不依赖 UI 上下文。两条路的结果在单窗口
   * 默认屏下是一致的；真机上核对过，平板报 1440×960vp（2880×1920 px，密度 2）。
   *
   * 两条都不行返回 null —— 调用方按窄屏处理。**不要在这里"猜"密度**：
   * 猜大了会把手机判成宽屏，那比不判定更糟。
   */
  private static toVp(win: window.Window, px: number): number | null {
    try {
      const ui: UIContext = win.getUIContext();
      return Math.round(ui.px2vp(px));
    } catch (err) {
      // UI 上下文还没就绪 —— 正常路径，不用报警
    }
    try {
      const density: number = display.getDefaultDisplaySync().densityPixels;
      if (density > 0) {
        return Math.round(px / density);
      }
    } catch (err) {
      hilog.warn(0x0000, TAG, '读屏幕密度失败: %{public}s', JSON.stringify(err));
    }
    return null;
  }

  /**
   * 写进 AppStorage；**只在翻转时打日志，但每次都把真实尺寸带上**。
   *
   * 断点不对的时候，第一个要回答的问题是"到底量到了多少" ——
   * 日志里没有尺寸的话，就只能靠猜是尺寸没拿到、还是判定写错了。
   * 两个维度都要打（宽和高各自决定不同的事，只打一个等于没打）。
   */
  private static set(wide: boolean, deviceWide: boolean, vpW: number,
                     vpH: number): void {
    const prevWide: boolean | undefined = AppStorage.get<boolean>(Breakpoints.KEY_WIDE);
    const prevDevice: boolean | undefined =
      AppStorage.get<boolean>(Breakpoints.KEY_DEVICE_WIDE);

    if (prevWide !== wide || prevDevice !== deviceWide) {
      hilog.info(0x0000, TAG,
        '断点：窗口 %{public}d×%{public}dvp → 版式%{public}s / 设备%{public}s',
        vpW, vpH, wide ? '宽屏' : '窄屏', deviceWide ? '大屏' : '小屏');
    }

    AppStorage.setOrCreate<boolean>(Breakpoints.KEY_WIDE, wide);
    AppStorage.setOrCreate<boolean>(Breakpoints.KEY_DEVICE_WIDE, deviceWide);
    AppStorage.setOrCreate<number>(Breakpoints.KEY_VP_WIDTH, vpW);
  }

  /**
   * 折叠状态：**只打日志**，不参与布局（理由见类注释）。
   *
   * 三重护栏，因为这个函数的职责是"帮忙查问题"，它自己绝不能变成问题：
   * ① `canIUse` 查 syscap（这几个 API 都标着
   *    `SystemCapability.Window.SessionManager`，不是处处都有）；
   * ② 整体 try/catch（它们都标了 `@throws 1400003`）；
   * ③ 只在 `isFoldable()` 为真时挂监听。
   *
   * 权限：不需要。`@ohos.display` 里的 `@permission` 标记全属于虚拟屏那一组
   * （`createVirtualScreen` 之类），折叠状态这几个没有。
   */
  private static watchFold(): void {
    if (!canIUse('SystemCapability.Window.SessionManager')) {
      hilog.info(0x0000, TAG, '折叠状态：本设备不支持（无 SessionManager syscap）');
      return;
    }
    try {
      const foldable: boolean = display.isFoldable();
      const status: display.FoldStatus = display.getFoldStatus();
      hilog.info(0x0000, TAG, '折叠状态：foldable=%{public}s status=%{public}d',
        String(foldable), status);
      if (!foldable) {
        return;
      }
      const cb: (s: display.FoldStatus) => void = (s: display.FoldStatus) => {
        hilog.info(0x0000, TAG,
          '折叠状态变化：%{public}d（布局不走这里，见 windowSizeChange）', s);
      };
      Breakpoints.onFold = cb;
      display.on('foldStatusChange', cb);
    } catch (err) {
      const e: BusinessError = err as BusinessError;
      hilog.warn(0x0000, TAG, '读折叠状态失败: %{public}s', e.message);
    }
  }
}
