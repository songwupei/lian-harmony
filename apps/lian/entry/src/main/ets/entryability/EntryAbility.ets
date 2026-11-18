import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { systemShare } from '@kit.ShareKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { registerLianScheme } from '../web/LianScheme';
import { LianHost } from '../services/LianHost';
import { Theme } from '../services/Theme';
import { UiPrefs } from '../services/UiPrefs';
import { Breakpoints } from '../services/Breakpoints';
import { OpenResult } from '../services/FileOpener';

const TAG: string = 'EntryAbility';

/*
 * 这里挂过一轮 UTD 探针，已删。它当时查到的东西值得留个记录，因为
 * `flex.*` 那个信号很容易被误读：
 *
 *   [UTD] .capsule     → flex.zh45depjomnqxa43vnrsq    ← 自定义声明没生效
 *   [UTD] .bento.html  → flex.zh45depjomjsw45dpfzuhi3lm
 *   [UTD] .html        → general.html
 *
 * `getUniformDataTypeByFilenameExtension()` 在**查不到类型时不报错**，
 * 而是按入参生成一个 `flex.` 前缀的动态类型返回。所以"返回了东西"不等于
 * "类型存在" —— 看到 `flex.` 就说明声明那一环没成，skill 里写的 utd
 * 是在匹配一个不存在的类型。
 *
 * 修好之后是：
 *   [UTD] .capsule     → com.songwupei.lian.capsule
 *   [UTD] .bento.html  → com.songwupei.lian.bento
 */

/**
 * 这里挂过三轮临时诊断，都已删：
 *
 * 1. **网络自检**（查"bento 更新失败"）—— 结论是 rcp 正常、`bento.page`
 *    可达，那次失败是瞬时的网络故障。自检本身留在 `pages/DavProbe.ets`。
 * 2. **导出承重假设**（查 `DocumentViewPicker.save()` 要不要用户手势）——
 *    结论是**不要**，从 `onCreate` 直接调都能弹出保存框。
 * 3. **`.capsule` 打包自查**（把结果写进沙箱好拉回来验）—— 用 sqlite3 对照
 *    原文件验的，schema 逐字一致、HTML 逐字节相同。
 *
 * 这个项目里凡是有"某条 API 到底能不能用""产物到底对不对"的疑问，
 * 装机成本远低于猜错方向后返工的成本。三轮下来每次都是这个账划算。
 */
export default class EntryAbility extends UIAbility {
  /**
   * 外部递进来的文件（分享 / 打开方式）。
   *
   * 要存着是因为**时序**：`onCreate` 的时候 `LianHost.init()` 还没跑完
   * （它是异步的），这时读不到应用注册表也开不了文件。所以先记下 URI，
   * 等 init 的回调里再处理。
   */
  private incomingUri: string = '';

  onCreate(_want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    // 必须在任何 Web 组件被创建之前 —— customizeSchemes 只对之后创建的
    // Web 组件生效，晚一步 lian:// 就整个不可用。
    registerLianScheme();

    // 配色要尽早应用，晚于 loadContent 会先闪一下默认配色
    Theme.init(this.context).catch((err: BusinessError) => {
      hilog.error(0x0000, TAG, '配色初始化失败: %{public}s', JSON.stringify(err));
    });

    // 界面偏好：自动收顶栏。和 Theme 并行，不挡 loadContent。
    UiPrefs.init(this.context).catch((err: BusinessError) => {
      hilog.error(0x0000, TAG, '界面偏好初始化失败: %{public}s', JSON.stringify(err));
    });

    // 解析和初始化并行跑 —— 两个都不快，串起来会白等一轮
    this.resolveIncoming(_want);

    LianHost.get().init(this.context).then(() => {
      hilog.info(0x0000, TAG, '容器就绪');
      this.drainIncoming();
    }).catch((err: BusinessError) => {
      hilog.error(0x0000, TAG, '容器初始化失败: %{public}s', JSON.stringify(err));
    });
  }

  /**
   * 应用**已经在后台**时又被递进来一个文件 —— 走这里，不走 `onCreate`。
   *
   * 少了这个回调，第二次以后的分享会"打开奁但什么都不发生"：
   * 应用是复用的，不会再走一遍创建流程。这个症状很容易被当成
   * "分享功能只有第一次好使"。
   */
  onNewWant(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    this.resolveIncoming(want);
  }

  /**
   * 从 want 里把文件的 URI 解出来。
   *
   * ## 两个入口，URI 在两个完全不同的地方
   *
   * **「打开方式」**（`viewData`）：uri 直接就在 `want.uri` 里，同步可得。
   *
   * **「分享面板」**（`sendData`）：`want.uri` 是**空的**。文件在
   * `systemShare.getSharedData(want)` 返回的 `SharedRecord` 列表里，
   * 而且这个调用是**异步**的。
   *
   * 只处理前一种的话，分享进来的文件会"打开了奁但什么都没发生" ——
   * 而且日志里连 uri 都是空的，很容易往"skill 没配好"的方向查。
   */
  private resolveIncoming(want: Want): void {
    const direct: string = want.uri !== undefined ? want.uri : '';
    hilog.info(0x0000, TAG, '[分享] action=%{public}s uri=%{public}s type=%{public}s',
      want.action !== undefined ? want.action : '(无)', direct,
      want.type !== undefined ? want.type : '(无)');

    if (direct.length > 0) {
      this.incomingUri = direct;
      this.drainIncoming();
      return;
    }

    systemShare.getSharedData(want).then((data: systemShare.SharedData) => {
      const records: systemShare.SharedRecord[] = data.getRecords();
      hilog.info(0x0000, TAG, '[分享] getSharedData 拿到 %{public}d 条记录',
        records.length);
      for (let i = 0; i < records.length; i++) {
        // 先取到局部变量再判空：ArkTS 不会跨三元表达式保留
        // `records[i].uri` 这种索引访问的类型收窄，写成一句会报
        // "Type 'string | undefined' is not assignable to type 'string'"
        const raw: string | undefined = records[i].uri;
        const u: string = raw !== undefined ? raw : '';
        hilog.info(0x0000, TAG, '[分享] 记录 %{public}d: utd=%{public}s uri=%{public}s',
          i, records[i].utd, u);
        if (u.length > 0) {
          this.incomingUri = u;
          this.drainIncoming();
          return;
        }
      }
    }).catch((err: BusinessError) => {
      // 不是分享进来的 want 时这里会抛 —— 那是正常启动，不是错误。
      // 用 info 而不是 error：把正常情况记成错误会淹没真正的问题。
      hilog.info(0x0000, TAG, '[分享] 没有分享数据（正常启动）');
    });
  }

  /**
   * 处理攒下的分享请求。
   *
   * 没就绪就直接返回 —— `onNewWant` 可能在 `init` 完成前被调到，
   * 那时不该消费掉 URI（消费了就永远丢了），留给 `init` 的回调再处理。
   */
  private drainIncoming(): void {
    if (this.incomingUri.length === 0) {
      return;
    }
    if (!LianHost.get().isReady()) {
      hilog.info(0x0000, TAG, '[分享] 容器还没就绪，等 init 回调再处理');
      return;
    }
    const uri: string = this.incomingUri;
    this.incomingUri = '';
    hilog.info(0x0000, TAG, '[分享] 开始导入: %{public}s', uri);

    LianHost.get().fileOpener().openUri(uri, '').then((r: OpenResult) => {
      // 结果交给首页显示。Index 用 @StorageLink 绑着这两个键 ——
      // 它可能已经画出来了，也可能还没，AppStorage 两种时序都对。
      AppStorage.setOrCreate('lianNotice', r.message);
      AppStorage.setOrCreate('lianNoticeOk', r.ok);
      // 自增信号：首页据此重扫应用列表。新应用是刚出现的，
      // 首页不知道，得有人推它一下。
      AppStorage.setOrCreate('lianReloadApps',
        (AppStorage.get<number>('lianReloadApps') ?? 0) + 1);
      hilog.info(0x0000, TAG, '[分享] 结果: %{public}s', r.message);
    }).catch((err: BusinessError) => {
      AppStorage.setOrCreate('lianNotice', `打开失败：${err.message}`);
      AppStorage.setOrCreate('lianNoticeOk', false);
      hilog.error(0x0000, TAG, '[分享] 异常: %{public}s', JSON.stringify(err));
    });
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    /*
     * 断点必须在 loadContent **之前**广播。
     *
     * 晚一步的话，平板上的首页会先按窄屏画一帧、再抖成宽屏 —— 那一帧很显眼，
     * 而且很容易被当成"布局不对"。用 getMainWindowSync 而不是
     * getLastWindow(异步)：同步、不可能 race。
     */
    try {
      Breakpoints.attach(windowStage.getMainWindowSync());
    } catch (err) {
      // 断点拿不到不是致命错误：所有消费端默认窄屏，退化成改动前的版式
      hilog.warn(0x0000, TAG, '窗口断点注册失败: %{public}s', JSON.stringify(err));
    }

    windowStage.loadContent('pages/Index', (err: BusinessError) => {
      if (err.code) {
        hilog.error(0x0000, TAG, '加载首页失败: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(0x0000, TAG, '首页已加载');
    });
  }

  onWindowStageDestroy(): void {
    Breakpoints.detach();

    // 退出前把攒着的写操作落盘，否则最后几个操作会随进程一起消失
    LianHost.get().batcher().flush().catch((err: BusinessError) => {
      hilog.error(0x0000, TAG, '退出前 flush 失败: %{public}s', JSON.stringify(err));
    });
  }
}
