import { router } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Lacquer } from '../components/Tokens';
import { probeJianguoyun, probeConnectivity, diagnoseWebDav, ProbeReport, ProbeStep,
  TransportEntry, NetCheck, JIANGUOYUN_DAV } from 'lianSync';
import { buildInfo, BuildInfo } from '../services/BuildInfo';
import { ONLINE } from '../services/Cap';

const TAG: string = 'DavProbe';

/**
 * WebDAV 诊断页。同步的**前置关卡** —— 这里不通过，后面全部白做。
 *
 * 放在页面上而不是脚本里，是因为验证需要人填账号密码，命令行代不了。
 *
 * ## 两个按钮是有分工的，不是重复的
 *
 * 「测试坚果云」走 **rcp**（`RcpTransport`），是原有那条路，只发
 * PROPFIND/GET。
 *
 * 「全链路诊断」走 **net.http**（`WebDavBackend`），是同步将来真正用的那条。
 * 它多验四件 rcp 那条完全不碰的事：非标准方法（PROPFIND/MKCOL/DELETE）能
 * 不能强转发出去、**条件写失败真的返回 412 吗**、`If-None-Match: *` 管不管用、
 * 建多级目录成不成立。
 *
 * 两个都留着是为了**对照**：只跑一个的话，失败了分不清是"这台设备连不上网盘"
 * 还是"这条传输路径不行"。两条一起看，答案直接分流。
 *
 * 验完就该收进设置页（或删掉），不再是常驻入口。
 */
@Entry
@Component
struct DavProbe {
  @State account: string = '';
  @State password: string = '';
  @State running: boolean = false;
  @State report: ProbeReport | null = null;
  @State error: string = '';
  @State checking: boolean = false;
  @State netChecks: NetCheck[] = [];
  /** net.http 全链路诊断的逐步结果 */
  @State httpSteps: ProbeStep[] = [];
  @State httpRunning: boolean = false;
  /**
   * 当前这份构建是谁。
   *
   * 诊断结果必须能对上构建 —— 不然"这个 412 是通过了还是没测到"会变成
   * 悬案：结果对着屏幕念完，人已经分不清那次跑的是哪一版了。
   *
   * 名字不能叫 `build` —— 那是 `@Component` 的保留成员（渲染入口方法），
   * 撞上会报 "Duplicate identifier" 而且报错位置指向基类，看不出是重名。
   */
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
   * 和设置 / 权限 / 同步三页同一套做法，理由见 Settings.sidePad 的注释。
   * 这一页的表格是把结果拼成一整段 `\n` 分隔的文本，不限宽的话在平板上
   * 会变成一行长得读不下去的诊断输出。
   */
  private sidePad(): number {
    if (!this.layoutWide) {
      return Lacquer.GUTTER;
    }
    return Math.max(Lacquer.GUTTER,
      Math.round((this.vpWidth - Lacquer.CONTENT_MAX) / 2));
  }

  /** 网络自检：不需要账号，用来把"rcp 坏了"和"域名到不了"分开。 */
  private runNetCheck(): void {
    if (this.checking) {
      return;
    }
    this.checking = true;
    this.netChecks = [];
    probeConnectivity().then((r: NetCheck[]) => {
      this.checking = false;
      this.netChecks = r;
    }).catch((err: Object) => {
      this.checking = false;
      this.error = err instanceof Error ? err.message : JSON.stringify(err);
    });
  }

  private run(): void {
    if (this.running) {
      return;
    }
    if (this.account.length === 0 || this.password.length === 0) {
      this.error = '账号和应用密码都要填';
      return;
    }
    this.running = true;
    this.error = '';
    this.report = null;
    probeJianguoyun(this.account.trim(), this.password.trim())
      .then((r: ProbeReport) => {
        this.running = false;
        this.report = r;
      })
      .catch((err: Object) => {
        this.running = false;
        this.error = err instanceof Error ? err.message : JSON.stringify(err);
        hilog.error(0x0000, TAG, '探针异常: %{public}s', JSON.stringify(err));
      });
  }

  /**
   * net.http 全链路诊断。
   *
   * root 传空串而不是「奁」：诊断要**自成一体**，东西全落在一个一眼能看出
   * 是测试的目录里（`lian-selftest/`）。用真实根目录的话，中途失败会在用户
   * 网盘里留下一个半成品的「奁」文件夹，下一次真实同步又会撞上它。
   */
  private runHttp(): void {
    if (this.httpRunning) {
      return;
    }
    if (this.account.length === 0 || this.password.length === 0) {
      this.error = '账号和应用密码都要填';
      return;
    }
    this.httpRunning = true;
    this.error = '';
    this.httpSteps = [];
    diagnoseWebDav(JIANGUOYUN_DAV, this.account.trim(), this.password.trim(), '')
      .then((steps: ProbeStep[]) => {
        this.httpRunning = false;
        this.httpSteps = steps;
      })
      .catch((err: Object) => {
        this.httpRunning = false;
        this.error = err instanceof Error ? err.message : JSON.stringify(err);
        hilog.error(0x0000, TAG, 'http 诊断异常: %{public}s', JSON.stringify(err));
      });
  }

  @Builder
  field(label: string, value: string, isPassword: boolean, onChange: (v: string) => void) {
    Column() {
      Text(label)
        .fontSize(Lacquer.SIZE_LABEL)
        .fontColor(Lacquer.INK_MUTED)
        .margin({ bottom: 6 })
      TextInput({ text: value })
        .type(isPassword ? InputType.Password : InputType.Normal)
        .fontSize(15)
        .fontColor(Lacquer.INK)
        .backgroundColor(Lacquer.SURFACE)
        .borderRadius(Lacquer.RADIUS_PANEL)
        .border({ width: 1, color: Lacquer.HAIRLINE })
        .padding({ left: 12, right: 12 })
        .height(46)
        .onChange((v: string) => {
          onChange(v);
        })
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .margin({ bottom: 14 })
  }

  @Builder
  stepRow(s: ProbeStep) {
    Row() {
      Text(s.ok ? '✓' : '✗')
        .fontSize(15)
        .fontColor(s.ok ? Lacquer.GILT : Lacquer.ACCENT)
        .width(24)
      Column() {
        Text(s.name)
          .fontSize(Lacquer.SIZE_BODY)
          .fontColor(Lacquer.INK)
        Text(s.detail)
          .fontSize(13)
          .fontColor(Lacquer.INK_MUTED)
          .margin({ top: 2 })
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)
    }
    .width('100%')
    .alignItems(VerticalAlign.Top)
    .padding({ top: 8, bottom: 8 })
  }

  @Builder
  section(title: string, body: string) {
    Column() {
      Text(title)
        .fontSize(Lacquer.SIZE_LABEL)
        .fontColor(Lacquer.INK_MUTED)
        .margin({ bottom: 6 })
      Text(body)
        .fontSize(12)
        .fontColor(Lacquer.INK)
        .width('100%')
    }
    .alignItems(HorizontalAlign.Start)
    .width('100%')
    .padding(Lacquer.PANEL_PAD)
    .backgroundColor(Lacquer.SURFACE)
    .borderRadius(Lacquer.RADIUS_PANEL)
    .border({ width: 1, color: Lacquer.HAIRLINE })
    .margin({ top: 12 })
  }

  /**
   * 纯本地回退线（ONLINE=false，1.0.5 的 harmony-market）没有网盘这条路。
   *
   * 这一页在包里的**入口已经没有了**（SyncPage 里那个链接在 ONLINE 分支里），
   * 但页面本身还注册在 `main_pages.json`（那是第三个文件差异，不值得为它破
   * "两分支只差一个常量"的规矩）。所以加这道兜底：万一被什么方式打开，
   * 立刻退回去 —— 免得露一个"填账号密码、测坚果云"的页面出来。
   *
   * 就算真停在这一页也什么都做不了：包没有 INTERNET 权限，请求发不出去。
   */
  aboutToAppear(): void {
    if (!ONLINE) {
      router.back();
    }
  }

  build() {
    Column() {
      Row() {
        Text('‹ 返回')
          .fontSize(16)
          .fontColor(Lacquer.INK)
          .padding({ right: 16, top: 12, bottom: 12 })
          .onClick(() => {
            router.back();
          })
        Text('坚果云连接测试')
          .fontSize(16)
          .fontWeight(FontWeight.Medium)
          .fontColor(Lacquer.INK)
          .layoutWeight(1)
        Text('  ').width(48)
      }
      .width('100%')
      .margin({ bottom: 2 })

      Text(`v${this.buildId.versionName}（${this.buildId.versionCode}）` +
        ` · 构建 ${this.buildId.stamp}` +
        (this.buildId.commit.length > 0 && this.buildId.commit !== 'nogit'
          ? ` · ${this.buildId.commit}` : ''))
        .fontSize(12)
        .fontColor(Lacquer.INK_FAINT)
        .width('100%')
        .margin({ bottom: 8 })

      Scroll() {
        Column() {
          Text('应用密码不是登录密码 —— 在坚果云网页版「账户信息 → 安全选项」里单独生成。')
            .fontSize(13)
            .fontColor(Lacquer.INK_MUTED)
            .width('100%')
            .margin({ bottom: 18 })

          this.field('账号（邮箱）', this.account, false, (v: string) => {
            this.account = v;
          })
          this.field('应用密码', this.password, true, (v: string) => {
            this.password = v;
          })

          Row() {
            Text(this.running ? '测试中…' : '测试坚果云')
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor('#FFFFFF')
          }
          .width('100%')
          .height(50)
          .justifyContent(FlexAlign.Center)
          .backgroundColor(Lacquer.ACCENT)
          .borderRadius(Lacquer.RADIUS_PILL)
          .opacity(this.running ? 0.6 : 1)
          .onClick(() => {
            this.run();
          })

          // 同步真正要走的那条路。上面那个走 rcp，这个走 net.http ——
          // 两个一起跑才能把「路径不行」和「网络不行」分开
          Row() {
            Text(this.httpRunning ? '诊断中…' : '全链路诊断（同步用的这条路）')
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor(Lacquer.INK)
          }
          .width('100%')
          .height(50)
          .justifyContent(FlexAlign.Center)
          .borderRadius(Lacquer.RADIUS_PILL)
          .border({ width: 1, color: Lacquer.GILT })
          .margin({ top: 12 })
          .opacity(this.httpRunning ? 0.6 : 1)
          .onClick(() => {
            this.runHttp();
          })

          if (this.httpSteps.length > 0) {
            Column() {
              ForEach(this.httpSteps, (s: ProbeStep) => {
                this.stepRow(s)
              }, (s: ProbeStep) => s.name)
            }
            .width('100%')
            .padding(Lacquer.PANEL_PAD)
            .backgroundColor(Lacquer.SURFACE)
            .borderRadius(Lacquer.RADIUS_PANEL)
            .border({ width: 1, color: Lacquer.HAIRLINE })
            .margin({ top: 12 })
          }

          // 网络自检不需要账号 —— 用来把"rcp 坏了"和"这个域名到不了"分开
          Row() {
            Text(this.checking ? '自检中…' : '网络自检（不需要账号）')
              .fontSize(15)
              .fontColor(Lacquer.INK)
          }
          .width('100%')
          .height(46)
          .justifyContent(FlexAlign.Center)
          .borderRadius(Lacquer.RADIUS_PILL)
          .border({ width: 1, color: Lacquer.HAIRLINE })
          .margin({ top: 12 })
          .opacity(this.checking ? 0.6 : 1)
          .onClick(() => {
            this.runNetCheck();
          })

          if (this.netChecks.length > 0) {
            Column() {
              ForEach(this.netChecks, (c: NetCheck) => {
                Row() {
                  Text(c.ok ? '✓' : '✗')
                    .fontSize(15)
                    .fontColor(c.ok ? Lacquer.GILT : Lacquer.ACCENT)
                    .width(24)
                  Column() {
                    // 两臂是各测一遍同一个 URL，所以先写"哪条路"再写地址 ——
                    // 不然六行里三对长得一模一样，看不出来哪行是哪条路
                    Row() {
                      Text(c.via)
                        .fontSize(12)
                        .fontColor(Lacquer.INK)
                        .fontWeight(FontWeight.Medium)
                      Text(c.url)
                        .fontSize(12)
                        .fontColor(Lacquer.INK_MUTED)
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                        .layoutWeight(1)
                        .margin({ left: 8 })
                    }
                    .width('100%')
                    // 错误详情会很长（原始错误里带着 code），不截断 ——
                    // 这个页面存在的意义就是把那句话完整显示出来
                    Text(c.detail)
                      .fontSize(12)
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
              }, (c: NetCheck) => `${c.via}|${c.url}`)
            }
            .width('100%')
            .padding(Lacquer.PANEL_PAD)
            .backgroundColor(Lacquer.SURFACE)
            .borderRadius(Lacquer.RADIUS_PANEL)
            .border({ width: 1, color: Lacquer.HAIRLINE })
            .margin({ top: 12 })
          }

          if (this.error.length > 0) {
            Text(this.error)
              .fontSize(14)
              .fontColor(Lacquer.ACCENT)
              .width('100%')
              .margin({ top: 16 })
          }

          if (this.report !== null) {
            this.renderReport(this.report)
          }
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding({ bottom: 40 })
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

  @Builder
  renderReport(r: ProbeReport) {
    Column() {
      Text(r.ok ? '通了' : '没通')
        .fontSize(Lacquer.SIZE_NAME)
        .fontWeight(FontWeight.Medium)
        .fontColor(r.ok ? Lacquer.GILT : Lacquer.ACCENT)
        .margin({ top: 22, bottom: 4 })

      Column() {
        ForEach(r.steps, (s: ProbeStep) => {
          this.stepRow(s)
        }, (s: ProbeStep) => s.name)
      }
      .width('100%')
      .padding(Lacquer.PANEL_PAD)
      .backgroundColor(Lacquer.SURFACE)
      .borderRadius(Lacquer.RADIUS_PANEL)
      .border({ width: 1, color: Lacquer.HAIRLINE })

      if (r.entries.length > 0) {
        this.section('列出的条目',
          r.entries.map((e: TransportEntry) =>
            `${e.isCollection ? '▸' : ' '} ${e.href}` +
            (e.isCollection ? '' : `  (${e.size} 字节)`)).join('\n'))
      }

      if (r.rawXml.length > 0) {
        this.section('原始响应（出错时最有用的是这段）', r.rawXml)
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}
