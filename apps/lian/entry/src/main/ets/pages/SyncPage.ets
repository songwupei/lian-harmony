import { router } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Lacquer } from '../components/Tokens';
import { buildInfo, BuildInfo } from '../services/BuildInfo';
import { SyncConfig, DavConfig, DEFAULT_BASE, DEFAULT_ROOT } from '../services/sync/SyncConfig';
import { WebDavBackend, SecretStore, CheckStep } from 'lianSync';
import { LianHost } from '../services/LianHost';
import { ONLINE } from '../services/Cap';
import { ExportOutcome, ImportOutcome } from '../services/DataExport';
import { SyncReport, HistoryEntry } from '../services/sync/SyncEngine';

const TAG: string = 'SyncPage';

/**
 * 网盘同步设置 / 数据备份。
 *
 * ## 两分支共用这一页，内容按 `ONLINE` 出两份
 *
 *   联网版（ONLINE=true，1.1.0 起含市场版）：整页都是网盘同步 —— 配置、
 *     测试连接、立即同步、历史版本回滚、全链路诊断（pages/DavProbe 挂在
 *     这一页底部）。底部多一节「本机数据备份」：网盘账号被回收、或者只想
 *     留一份离线底时用它。
 *   纯本地回退线（ONLINE=false，1.0.5 的 harmony-market，已退役）：没有
 *     网盘这条路。整页只剩「本机数据备份」—— 导出成一个文件 / 从文件导入，
 *     全程不经过网络（services/DataExport）。
 *
 * **每一节都按能力出现，不是按分支名**：纯本地版里如果还渲染出"服务器 /
 * 账号"那一节，用户填了也连不出去 —— 那比没有更糟。
 *
 * ## 密码不回显
 *
 * 已经存过密码时，输入框是空的、下面写「留空则不修改」。**不是**把明文塞回
 * 输入框里 —— 那一屏是给人看的，旁边站着谁不知道。要改就重新输一遍。
 *
 * ## 两件事必须让用户看见（网盘那一半）
 *
 * 1. **Huks 可不可用**。不可用时会退回明文存（功能不受影响），但
 *    "用户以为加密了而其实没有"比不加密更糟，所以这一条要显式说出来。
 * 2. **数据在网盘上是明文**。凭据加密了，同步上去的内容没有。
 */
@Entry
@Component
struct SyncPage {
  @State base: string = DEFAULT_BASE;
  @State user: string = '';
  @State root: string = DEFAULT_ROOT;
  /** 输入框里的新密码。留空 = 不改已存的 */
  @State secretInput: string = '';
  /** 已存过密码（只用来决定显示哪句提示，值本身在 storedSecret 里） */
  @State hasStoredSecret: boolean = false;
  @State checks: CheckStep[] = [];
  @State notice: string = '';
  @State noticeOk: boolean = false;
  @State busy: boolean = false;
  @State huksOk: boolean = true;
  @State lastSyncAt: string = '';
  @State report: SyncReport | null = null;
  /** 能回滚到的版本。没点「查看历史版本」之前是空的 */
  @State history: HistoryEntry[] = [];
  @State historyBusy: boolean = false;
  @State historyLoaded: boolean = false;
  /** 正在确认回滚的那一条。空串 = 没有 */
  @State pendingRollback: string = '';
  /** 「本机数据备份」的结果行与忙碌标记（导出/导入各自独立于同步的 busy） */
  @State dataMsg: string = '';
  @State dataOk: boolean = true;
  @State dataBusy: boolean = false;

  /** 已存的密码。**不是 @State** —— 它不需要参与渲染，越少地方经手越好 */
  private storedSecret: string = '';
  private buildId: BuildInfo = buildInfo();

  /**
   * 宽屏版心。两个默认值都是窄屏 —— 万一断点没广播到，退化成**改动前的版式**，
   * 而不是退化成坏的平板版式。
   *
   * `vpWidth` 必须由 @StorageProp 持有，不能只在 sidePad() 里现读 AppStorage：
   * 得有人通知这次重绘，折叠展开/转屏时留白才会当场跟着变。
   */
  @StorageProp('lianLayoutWide') layoutWide: boolean = false;
  @StorageProp('lianWindowVpWidth') vpWidth: number = 0;

  /**
   * 根节点的左右留白：宽屏时加大到「版心居中」的宽度，窄屏原样返回 GUTTER。
   *
   * ## 为什么改 padding，而不是加一层限宽容器
   *
   * ① **零结构改动** —— 不新增包裹 Column、不动根的 alignItems，将来有人加一个
   *    不是 width('100%') 的子节点，也不会在手机上突然跑到中间；
   * ② **表头顺带一起限宽**，后退按钮落在版心边上而不是窗口边上；
   * ③ **背景仍然满出血** —— 根还是 width('100%')，漆底色铺满平板，
   *    不会在限宽容器外围留一圈没上色的边；
   * ④ **手机上算术上完全相同** —— layoutWide 为假时返回 GUTTER，
   *    就是改动前那个对象字面量。
   *
   * 这一页尤其需要：四个 TextInput 和「保存 / 测试连接」那一对按钮都是
   * `width('100%')`，不限宽的话在平板上会拉成一条几乎按不动的长条。
   */
  private sidePad(): number {
    if (!this.layoutWide) {
      return Lacquer.GUTTER;
    }
    return Math.max(Lacquer.GUTTER,
      Math.round((this.vpWidth - Lacquer.CONTENT_MAX) / 2));
  }

  aboutToAppear(): void {
    // 纯本地回退线没有网盘这条路：连配置都不去读 —— 读了也只是给一个没人
    // 会看的表单填上值，而且失败时还会在这一页顶上留一条"读取配置失败"的红字
    if (!ONLINE) {
      return;
    }
    this.huksOk = SecretStore.available;
    SyncConfig.load().then((cfg: DavConfig | null) => {
      if (cfg !== null) {
        this.base = cfg.base;
        this.user = cfg.user;
        this.root = cfg.root;
        this.storedSecret = cfg.secret;
        this.hasStoredSecret = cfg.secret.length > 0;
      }
      return SyncConfig.lastSyncAt();
    }).then((at: string) => {
      this.lastSyncAt = at;
    }).catch((err: Object) => {
      // load() 会抛 —— 见 SyncConfig 的类注释，它故意不降级。
      // 这里要把原因显示出来，而不是显示一个空表单让人以为没配过
      this.notice = '读取配置失败：' + describe(err);
      this.noticeOk = false;
    });
  }

  /* ---------------- 本机数据备份 ----------------
   *
   * 全程不经过网络（services/DataExport）。**两个分支都显示** ——
   * 这是"数据属于你"的功能，不跟同步绑在一起：网盘用户也能拿它做离线备份，
   * 没有网盘的用户也只有这一条换设备的路。
   */

  private async doExport(): Promise<void> {
    if (this.dataBusy) {
      return;
    }
    this.dataBusy = true;
    this.dataOk = true;
    this.dataMsg = '正在导出…';
    const r: ExportOutcome = await LianHost.get().dataExport()
      .exportAll(this.buildId.versionName);
    this.dataBusy = false;
    this.dataOk = r.ok;
    this.dataMsg = r.msg;
  }

  /**
   * 导入。**合并，不覆盖**（见 DataExport 的类注释）—— 所以不需要二次确认：
   * 最坏的结果是"多了一些本机没有的记录"，而不是"本机的没了"。
   */
  private async doImport(): Promise<void> {
    if (this.dataBusy) {
      return;
    }
    this.dataBusy = true;
    this.dataOk = true;
    this.dataMsg = '选择备份文件…';
    const r: ImportOutcome = await LianHost.get().dataExport().pickAndImport();
    this.dataBusy = false;
    this.dataOk = r.ok;
    this.dataMsg = r.msg;
    // 导入动了本机数据：如果这台设备开着网盘同步，下一次自动同步会把它推上去
    // （指纹变了，不需要在这里额外触发）；首页的应用列表回来时会自己重扫
  }

  /** 当前生效的密码：输入框里有就用新的，没有就用存着的 */
  private effectiveSecret(): string {
    return this.secretInput.length > 0 ? this.secretInput : this.storedSecret;
  }

  private backend(): WebDavBackend {
    return new WebDavBackend(this.base.trim(), this.user.trim(),
      this.effectiveSecret(), this.root.trim());
  }

  private save(): void {
    if (this.busy) {
      return;
    }
    if (this.base.trim().length === 0 || this.user.trim().length === 0) {
      this.notice = '服务器和账号都要填';
      this.noticeOk = false;
      return;
    }
    this.busy = true;
    const cfg: DavConfig = {
      base: this.base.trim(),
      user: this.user.trim(),
      secret: this.effectiveSecret(),
      root: this.root.trim().length > 0 ? this.root.trim() : DEFAULT_ROOT
    };
    SyncConfig.save(cfg).then(() => {
      this.busy = false;
      this.storedSecret = cfg.secret;
      this.hasStoredSecret = cfg.secret.length > 0;
      this.secretInput = '';
      this.notice = '已保存';
      this.noticeOk = true;
    }).catch((err: Object) => {
      this.busy = false;
      this.notice = '保存失败：' + describe(err);
      this.noticeOk = false;
    });
  }

  private test(): void {
    if (this.busy) {
      return;
    }
    if (this.base.trim().length === 0 || this.user.trim().length === 0
      || this.effectiveSecret().length === 0) {
      this.notice = '服务器、账号、应用密码都要填';
      this.noticeOk = false;
      return;
    }
    this.busy = true;
    this.checks = [];
    this.notice = '';
    // 用**表单里当前的值**去测，不是存过的值 —— 用户改了地址就该测新的，
    // 否则"测试通过"测的是上一次保存的配置，会把人选进坑里
    this.backend().check().then((steps: CheckStep[]) => {
      this.busy = false;
      this.checks = steps;
      let bad: number = 0;
      for (const s of steps) {
        if (!s.ok) {
          bad++;
        }
      }
      this.noticeOk = bad === 0;
      this.notice = bad === 0 ? '连接正常' : `${bad} 项没通过`;
    }).catch((err: Object) => {
      this.busy = false;
      this.notice = '测试失败：' + describe(err);
      this.noticeOk = false;
    });
  }

  /**
   * 立刻跑一轮同步。
   *
   * 用**已经存下的配置**，不是表单里当前的值 —— 没保存的改动不该被
   * 同步悄悄用上。要改配置就先点「保存」。
   */
  private syncNow(): void {
    if (this.busy) {
      return;
    }
    this.busy = true;
    this.report = null;
    this.notice = '';
    LianHost.get().syncEngine().sync().then((r: SyncReport) => {
      this.busy = false;
      this.report = r;
      this.noticeOk = r.ok;
      this.notice = r.ok
        ? `同步完成：${r.appsChanged} 个应用有变化，${r.appsSkipped} 个未变`
        : r.reason;
      return SyncConfig.lastSyncAt();
    }).then((at: string) => {
      this.lastSyncAt = at;
    }).catch((err: Object) => {
      this.busy = false;
      this.notice = '同步失败：' + describe(err);
      this.noticeOk = false;
    });
  }

  /**
   * 拉一次历史列表。
   *
   * **按需加载**，不在 `aboutToAppear` 里做 —— 它要发 N+1 次请求（列
   * `.history/`，再每个应用列一次）。打开页面就发的话，用户只是来看看同步
   * 状态也会白白消耗一次配额。
   */
  private loadHistory(): void {
    if (this.historyBusy) {
      return;
    }
    this.historyBusy = true;
    this.history = [];
    this.historyLoaded = false;
    LianHost.get().syncEngine().historyIndex().then((list: HistoryEntry[]) => {
      this.historyBusy = false;
      this.history = list;
      this.historyLoaded = true;
    }).catch((err: Object) => {
      this.historyBusy = false;
      this.historyLoaded = true;
      this.notice = '读历史失败：' + describe(err);
      this.noticeOk = false;
    });
  }

  /**
   * 把某个应用还原到某一版。
   *
   * **两步确认**：先点条目 → 出现确认行 → 再点「确认还原」。误触一次就改掉
   * 一个应用的全部数据，这个代价太大了，值得多一次点击。
   */
  private doRollback(entry: HistoryEntry): void {
    if (this.historyBusy) {
      return;
    }
    this.historyBusy = true;
    this.notice = '';
    LianHost.get().syncEngine().rollbackData(entry.appId, entry.name)
      .then((n: number) => {
        this.historyBusy = false;
        this.pendingRollback = '';
        this.noticeOk = true;
        this.notice = `已还原 ${n} 行。点「立即同步」把这一版推上去。`;
      })
      .catch((err: Object) => {
        this.historyBusy = false;
        this.pendingRollback = '';
        this.notice = '还原失败：' + describe(err);
        this.noticeOk = false;
      });
  }

  /** 确认条上点「确认还原」：把 `pendingRollback` 对应的那一条找出来执行 */
  private confirmRollback(): void {
    const key: string = this.pendingRollback;
    for (const e of this.history) {
      if (`${e.appId}/${e.name}` === key) {
        this.doRollback(e);
        return;
      }
    }
    // 列表刷新过、这条已经不在了 —— 清掉确认条，别让用户对着一个点不动的按钮
    this.pendingRollback = '';
  }

  /**
   * 历史列表里的一行。
   *
   * 参数只有 `e`，而 `e` 一旦进列表就不会变 —— 所以这里的**按值传递**
   * 没有副作用（换成读 `pendingRollback` 就不行了，见确认条那段注释）。
   */
  @Builder
  historyRow(e: HistoryEntry) {
    Row() {
      Column() {
        Text(stampLabel(e.name))
          .fontSize(Lacquer.SIZE_BODY)
          .fontColor(Lacquer.INK)
        Text(e.appId + (e.isCode ? ' · 应用本体' : ' · 数据'))
          .fontSize(12)
          .fontColor(Lacquer.INK_MUTED)
          .margin({ top: 2 })
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
          .width('100%')
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
      Text('›')
        .fontSize(18)
        .fontColor(Lacquer.INK_FAINT)
    }
    .width('100%')
    .padding({ top: 10, bottom: 10 })
    .onClick(() => {
      this.pendingRollback = `${e.appId}/${e.name}`;
    })
  }

  @Builder
  header() {
    Row() {
      Text('‹ 返回')
        .fontSize(16)
        .fontColor(Lacquer.INK)
        .padding({ right: 16, top: 12, bottom: 12 })
        .onClick(() => {
          router.back();
        })
      /* 纯本地回退线（ONLINE=false）这一页只剩本地备份 —— 标题跟着能力改 */
      Text(ONLINE ? '网盘同步' : '数据备份')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor(Lacquer.INK)
        .layoutWeight(1)
      Text('  ').width(48)
    }
    .width('100%')
    .margin({ bottom: 2 })
  }

  @Styles
  panelStyle() {
    .width('100%')
    .padding(Lacquer.PANEL_PAD)
    .backgroundColor(Lacquer.SURFACE)
    .borderRadius(Lacquer.RADIUS_PANEL)
    .border({ width: 1, color: Lacquer.HAIRLINE })
  }

  @Builder
  sectionTitle(text: string) {
    Text(text)
      .fontSize(Lacquer.SIZE_LABEL)
      .letterSpacing(1.2)
      .fontColor(Lacquer.INK_FAINT)
      .margin({ top: 22, bottom: 8 })
  }

  /*
   * ── 四个输入框 ──
   *
   * ## 为什么不写成一个通用的 `field(label, value, onChange)`
   *
   * 因为那样**填过的账号不会显示出来**，而且一点报错都没有。
   *
   * `@Builder` 的**参数是按值传递**的：状态变量改变时，带参数的 @Builder
   * 内部的 UI 不会刷新（ArkUI 的规则，只有"按引用传递"才会）。而配置是
   * 异步读出来的（`preferences` 是异步接口），读完时首屏早渲染过了 ——
   * `this.user` 确实变成有值了，但输入框永远停在第一次渲染的那个空串上。
   *
   * 表现就是"每次打开都要重新填账号"，而代码里每一步看起来都对。
   *
   * 所以每个框单独写，**builder 里直接读 `this.xxx`** —— 不是参数，
   * 是状态引用，这样才会跟着刷新。重复一点，但不会错。
   */
  /** 输入框上面那行小标签。参数都是常量字符串，按值传递没有副作用 */
  @Builder
  inputLabel(label: string) {
    Text(label)
      .fontSize(Lacquer.SIZE_LABEL)
      .fontColor(Lacquer.INK_MUTED)
      .margin({ bottom: 6 })
  }

  @Builder
  serverField() {
    Column() {
      this.inputLabel('地址')
      TextInput({ text: this.base, placeholder: DEFAULT_BASE })
        .fontSize(15)
        .fontColor(Lacquer.INK)
        .backgroundColor(Lacquer.SURFACE)
        .borderRadius(Lacquer.RADIUS_PANEL)
        .border({ width: 1, color: Lacquer.HAIRLINE })
        .padding({ left: 12, right: 12 })
        .height(46)
        .onChange((v: string) => {
          this.base = v;
        })
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .margin({ bottom: 14 })
  }

  @Builder
  rootField() {
    Column() {
      this.inputLabel('目录名')
      TextInput({ text: this.root, placeholder: DEFAULT_ROOT })
        .fontSize(15)
        .fontColor(Lacquer.INK)
        .backgroundColor(Lacquer.SURFACE)
        .borderRadius(Lacquer.RADIUS_PANEL)
        .border({ width: 1, color: Lacquer.HAIRLINE })
        .padding({ left: 12, right: 12 })
        .height(46)
        .onChange((v: string) => {
          this.root = v;
        })
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .margin({ bottom: 14 })
  }

  @Builder
  accountField() {
    Column() {
      this.inputLabel('账号')
      TextInput({ text: this.user, placeholder: '通常是邮箱' })
        .fontSize(15)
        .fontColor(Lacquer.INK)
        .backgroundColor(Lacquer.SURFACE)
        .borderRadius(Lacquer.RADIUS_PANEL)
        .border({ width: 1, color: Lacquer.HAIRLINE })
        .padding({ left: 12, right: 12 })
        .height(46)
        .onChange((v: string) => {
          this.user = v;
        })
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .margin({ bottom: 14 })
  }

  /**
   * 密码框。
   *
   * **`text` 恒为空串，不回显已存的密码。** 那一屏是给人看的，旁边站着谁
   * 不知道；要改就重新输一遍。已存过时 placeholder 会说明「留空则不修改」。
   * 清空输入框时 `hasStoredSecret` 保持不变 —— 它描述的是"存过没有"，
   * 不是"输入框里有没有东西"。
   */
  @Builder
  secretField() {
    Column() {
      this.inputLabel('应用密码')
      TextInput({
        text: this.secretInput,
        placeholder: this.hasStoredSecret ? '已保存 · 留空则不修改' : '不是登录密码'
      })
        .type(InputType.Password)
        .fontSize(15)
        .fontColor(Lacquer.INK)
        .backgroundColor(Lacquer.SURFACE)
        .borderRadius(Lacquer.RADIUS_PANEL)
        .border({ width: 1, color: Lacquer.HAIRLINE })
        .padding({ left: 12, right: 12 })
        .height(46)
        .onChange((v: string) => {
          this.secretInput = v;
        })
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .margin({ bottom: 14 })
  }

  /** 一行「标签 — 值」，和设置页那个同一个形状 */
  @Builder
  infoLine(label: string, value: string) {
    Row() {
      Text(label)
        .fontSize(Lacquer.SIZE_BODY)
        .fontColor(Lacquer.INK_MUTED)
      Blank()
      Text(value)
        .fontSize(Lacquer.SIZE_BODY)
        .fontColor(Lacquer.INK)
    }
    .width('100%')
    .padding({ top: 7, bottom: 7 })
  }

  @Builder
  stepRow(s: CheckStep) {
    Row() {
      Text(s.ok ? '✓' : '✗')
        .fontSize(15)
        .fontColor(s.ok ? Lacquer.GILT : Lacquer.ACCENT)
        .width(24)
      Column() {
        Text(s.label)
          .fontSize(Lacquer.SIZE_BODY)
          .fontColor(Lacquer.INK)
        Text(s.detail)
          .fontSize(13)
          .fontColor(Lacquer.INK_MUTED)
          .margin({ top: 2 })
          .width('100%')
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)
    .padding({ top: 8, bottom: 8 })
  }

  @Builder
  paragraph(text: string) {
    Text(text)
      .fontSize(13)
      .lineHeight(21)
      .fontColor(Lacquer.INK_MUTED)
      .width('100%')
      .margin({ bottom: 10 })
  }

  @Builder
  button(label: string, primary: boolean, action: () => void) {
    Row() {
      Text(this.busy ? '请稍候…' : label)
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor(primary ? '#FFFFFF' : Lacquer.INK)
    }
    .layoutWeight(1)
    .height(50)
    .justifyContent(FlexAlign.Center)
    .backgroundColor(primary ? Lacquer.ACCENT : Lacquer.SURFACE)
    .borderRadius(Lacquer.RADIUS_PILL)
    .border({ width: primary ? 0 : 1, color: Lacquer.HAIRLINE })
    .opacity(this.busy ? 0.6 : 1)
    .onClick(() => {
      action();
    })
  }

  /**
   * 「本机数据备份」：把全部应用和数据存成一个文件 / 从文件并回来。
   * **不经过网络，两个分支都显示**（理由见页头注释）。
   *
   * 忙碌标记用独立的 `dataBusy`，不复用同步那个 `busy`：导出要等用户选位置，
   * 中途去点「立即同步」不该被挡住，反过来也一样。
   */
  @Builder
  backupSection() {
    this.sectionTitle('本机数据备份')
    Column() {
      Row({ space: 12 }) {
        Row() {
          Text(this.dataBusy ? '请稍候…' : '导出到文件')
            .fontSize(16)
            .fontWeight(FontWeight.Medium)
            .fontColor('#FFFFFF')
        }
        .layoutWeight(1)
        .height(50)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(Lacquer.ACCENT)
        .borderRadius(Lacquer.RADIUS_PILL)
        .onClick(() => {
          this.doExport();
        })

        Row() {
          Text('从文件导入')
            .fontSize(16)
            .fontColor(Lacquer.INK)
        }
        .layoutWeight(1)
        .height(50)
        .justifyContent(FlexAlign.Center)
        .backgroundColor(Lacquer.SURFACE)
        .borderRadius(Lacquer.RADIUS_PILL)
        .border({ width: 1, color: Lacquer.HAIRLINE })
        .onClick(() => {
          this.doImport();
        })
      }
      .width('100%')
      .opacity(this.dataBusy ? 0.6 : 1)

      if (this.dataMsg.length > 0) {
        Text(this.dataMsg)
          .fontSize(14)
          .fontColor(this.dataOk ? Lacquer.GILT : Lacquer.ACCENT)
          .width('100%')
          .margin({ top: 12 })
      }

      this.paragraph(ONLINE
        ? ('把全部应用和数据（含图片附件）存成一个 JSON 文件，存到哪由你在系统' +
          '面板里选。全程不经过网络 —— 网盘账号被回收、或者只想留一份离线底，' +
          '用它。')
        : ('把全部应用和数据（含图片附件）存成一个 JSON 文件 —— 换设备时' +
          '在新设备上选它「从文件导入」即可。全程不经过网络，这是这个版本' +
          '搬数据的通道。'))
      this.paragraph('导入是合并，不是覆盖：本机已有的记录不会被改动，重复导入也不会重复。' +
        '备份里带着应用本体，新设备上导入完就能直接打开。')
    }
    .panelStyle()
    .margin({ top: 0 })
  }

  build() {
    Column() {
      this.header()

      Text(`v${this.buildId.versionName}（${this.buildId.versionCode}）· 构建 ${this.buildId.stamp}`)
        .fontSize(12)
        .fontColor(Lacquer.INK_FAINT)
        .width('100%')
        .margin({ bottom: 8 })

      Scroll() {
        Column() {
          /*
           * ── 整页按能力出两份（见 services/Cap.ets）──
           *
           * 纯本地回退线（ONLINE=false）：这一页只剩「本机数据备份」，而且
           * 它是**第一屏** —— 用户进这一页就是为了搬数据，别的都没有。
           */
          if (!ONLINE) {
            this.backupSection()
          }

          /*
           * 以下全部是网盘同步那半，纯本地回退线整段不出现 ——
           * 包括成功/失败提示行（`notice`）和测试连接的逐步结果（`checks`）：
           * 它们都只由网盘动作写，留着只是死代码渲染。
           */
          if (ONLINE) {
          /*
           * 这一节回答"它到底动了什么"。
           *
           * 同步是这个应用里唯一会把数据送出设备的功能，用户点之前该知道
           * 会送出去什么、多久送一次、送错了怎么捞回来。
           */
          this.sectionTitle('同步做什么')
          Column() {
            this.paragraph('填好服务器和账号 → 保存 → 测试连接 → 立即同步。')
            this.paragraph('同步会把每个应用的「文档、设置、附件和应用本体」和你网盘上的那一份' +
              '合并。两台设备各改各的不会互相覆盖：按每条记录的时间戳取新的那一版，' +
              '被覆盖掉的旧版存进网盘的 .history/ 里，能捞回来。')
            this.paragraph('第一次同步会把本机的东西全传上去，之后只传变化的。' +
              '第一次之前留意一下待上传的量 —— 免费版网盘每月有流量上限。')
          }
          .panelStyle()

          // ── 服务器 ──
          this.sectionTitle('服务器')
          Column() {
            this.serverField()
            this.rootField()
            this.paragraph('坚果云、Nextcloud、群晖、自建都行。目录名是奁在网盘里占的那一块，' +
              '不存在会自动创建。')
          }
          .panelStyle()

          // ── 账号 ──
          this.sectionTitle('账号')
          Column() {
            this.accountField()
            this.secretField()
            this.paragraph('坚果云要的是「应用密码」，不是登录密码：在网页版「账户信息 → 安全选项」里' +
              '单独生成一个。两者填错时的报错长得一样（都是认证失败），所以别混。')

            if (!this.huksOk) {
              Text('⚠ 这台设备上 Huks 不可用，密码会以明文存在应用目录里。' +
                '功能不受影响，但请知悉这一点。')
                .fontSize(13)
                .lineHeight(21)
                .fontColor(Lacquer.ACCENT)
                .width('100%')
                .margin({ bottom: 10 })
            } else {
              this.paragraph('密码用系统的 Huks 加密后存放，密钥不在应用目录里 —— ' +
                '只拷走应用数据是解不开的。')
            }
          }
          .panelStyle()

          // ── 操作 ──
          Row({ space: 12 }) {
            this.button('保存', false, () => {
              this.save();
            })
            this.button('测试连接', true, () => {
              this.test();
            })
          }
          .width('100%')
          .margin({ top: 20 })

          /*
           * 「立即同步」单独一行、而且比上面两个显眼：它是这一页真正的动作。
           * 保存和测试连接都是为它做准备的。
           */
          Row() {
            Text(this.busy ? '同步中…' : '立即同步')
              .fontSize(17)
              .fontWeight(FontWeight.Medium)
              .fontColor('#FFFFFF')
          }
          .width('100%')
          .height(54)
          .justifyContent(FlexAlign.Center)
          .backgroundColor(Lacquer.GILT)
          .borderRadius(Lacquer.RADIUS_PILL)
          .opacity(this.busy ? 0.6 : 1)
          .margin({ top: 12 })
          .onClick(() => {
            this.syncNow();
          })

          if (this.report !== null) {
            Column() {
              this.infoLine('应用', `${this.report.appsTotal} 个`)
              Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
              this.infoLine('有变化 / 未变',
                `${this.report.appsChanged} / ${this.report.appsSkipped}`)
              Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
              this.infoLine('写回本机', `${this.report.rowsApplied} 行`)
              Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
              this.infoLine('附件',
                `传上去 ${this.report.assetsUp} · 拉下来 ${this.report.assetsDown}`)
              Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
              this.infoLine('冲突', this.report.conflicts > 0
                ? `${this.report.conflicts} 处（已按时间取新的那一版）` : '无')
            }
            .panelStyle()
            .margin({ top: 12 })
          }

          // ── 历史版本 ──
          this.sectionTitle('历史版本')
          Column() {
            Row() {
              Text(this.historyBusy ? '读取中…' : '查看能回滚到的版本')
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
              this.loadHistory();
            })

            if (this.historyLoaded) {
              if (this.history.length === 0) {
                this.paragraph('还没有可回滚的版本。快照是在覆盖网盘上的数据之前存下来的，' +
                  '所以只有某个应用被改过、又同步过之后才会有。')
              } else {
                Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
                  .margin({ top: 4, bottom: 4 })
                this.paragraph('每个应用保留最近 3 版。点一条可以还原 —— ' +
                  '还原只改本机，要让它生效得再点一次「立即同步」。')
                ForEach(this.history, (e: HistoryEntry) => {
                  this.historyRow(e)
                }, (e: HistoryEntry) => `${e.appId}/${e.name}`)
              }
            }

            /*
             * 确认条放在**列表外面**，不在行里面。
             *
             * 原因是 ArkUI 的 `@Builder` **参数按值传递** —— 行内如果读了
             * `pendingRollback` 这个状态来决定显不显示确认按钮，那个状态变了
             * 行也不会刷新（`SyncPage` 那次"账号每次都要重填"就是这个坑）。
             * 放外面、直接读状态，就没有这个问题。
             */
            if (this.pendingRollback.length > 0) {
              Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
                .margin({ top: 8, bottom: 8 })
              Text(`把 ${this.pendingRollback.replace('/', '  ') } 还原？` +
                '这个应用当前的数据会被这一版覆盖。')
                .fontSize(13)
                .lineHeight(21)
                .fontColor(Lacquer.ACCENT)
                .width('100%')
                .margin({ bottom: 10 })
              Row({ space: 12 }) {
                this.button('取消', false, () => {
                  this.pendingRollback = '';
                })
                this.button('确认还原', true, () => {
                  this.confirmRollback();
                })
              }
              .width('100%')
            }
          }
          .panelStyle()

          if (this.notice.length > 0) {
            Text(this.notice)
              .fontSize(14)
              .fontColor(this.noticeOk ? Lacquer.GILT : Lacquer.ACCENT)
              .width('100%')
              .margin({ top: 14 })
          }

          if (this.checks.length > 0) {
            Column() {
              ForEach(this.checks, (s: CheckStep) => {
                this.stepRow(s)
              }, (s: CheckStep) => s.label)
            }
            .panelStyle()
            .margin({ top: 12 })
          }

          // ── 诊断 ──
          this.sectionTitle('诊断')
          Column() {
            Row() {
              Text('全链路诊断')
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
              router.pushUrl({ url: 'pages/DavProbe' }).catch((err: Object) => {
                hilog.error(0x0000, TAG, '打开诊断页失败: %{public}s', JSON.stringify(err));
              });
            })
            this.paragraph('比「测试连接」多验几件事：条件写失败是不是真的返回 412、' +
              '创建时会不会覆盖别人的文件。同步引擎的判断压在这些上面。')
          }
          .panelStyle()

          // ── 两个必须说清楚的事实 ──
          this.sectionTitle('要知道的两件事')
          Column() {
            this.paragraph('· 同步上去的内容在网盘上是明文。加密的只有你填的这个密码 —— ' +
              '数据本身没加密，网盘服务商和任何能登进你网盘的人都看得到。' +
              '要的是"存在自己盘里"，不是"端到端加密"。')
            this.paragraph('· Huks 密钥不跟着数据走，一台设备一把。所以换设备之后' +
              '必须重新填一次账号密码 —— 这是对的，凭据本来就不该进网盘。')
          }
          .panelStyle()

          if (this.lastSyncAt.length > 0) {
            this.sectionTitle('上次同步')
            Column() {
              this.paragraph(this.lastSyncAt)
            }
            .panelStyle()
          }
          }   // ← ONLINE 那半到此为止

          /*
           * 自用版把备份放在**最后**：网盘是这一页的主角，离线备份是顺带 ——
           * 放在中间会把"填服务器 → 测试连接 → 立即同步"这条主动线打断。
           * （纯本地回退线在开头，见上面那段。）
           */
          if (ONLINE) {
            this.backupSection()
          }

          Text('  ')
            .height(30)
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
      }
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Lacquer.GROUND)
    // 宽屏时限宽居中（见 sidePad 的注释）；窄屏与改动前逐字相同
    .padding({ left: this.sidePad(), right: this.sidePad(), top: 20 })
  }
}

/**
 * 把异常翻成人话。
 *
 * `JSON.stringify(new Error('x'))` 得到的是 `{}` —— Error 的属性不可枚举。
 * 这个坑在咿呀毅芽那边让一整轮排查走在错方向上（日志里只有一个 `{}`），
 * 所以凡是要记错误的地方都走这个。
 */
function describe(e: Object): string {
  if (e instanceof Error) {
    return e.message;
  }
  return JSON.stringify(e);
}

/**
 * 把条目名里的时间戳翻成人看的样子。
 *
 * 条目名形如 `2026-10-08T02-56-50-536Z.json`（存的时候把 `:` 和 `.` 换成
 * 了 `-`，因为有些系统不认带冒号的文件名）。这里只取 `月-日 时:分`，
 * 年份和秒对人判断"是哪一版"没有帮助。
 *
 * **解不出来就原样返回** —— 这是个显示函数，不该因为一个奇怪的条目名
 * 让整行显示不出来。
 */
function stampLabel(name: string): string {
  const m: RegExpMatchArray | null =
    name.match(/^(\d{4})-(\d{2})-(\d{2})T(\d{2})-(\d{2})/);
  if (m === null) {
    return name;
  }
  return `${m[2]}-${m[3]} ${m[4]}:${m[5]}`;
}
