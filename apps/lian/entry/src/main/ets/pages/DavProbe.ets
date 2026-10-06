import { router } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Lacquer } from '../components/Tokens';
import { probeJianguoyun, probeConnectivity, ProbeReport, ProbeStep,
  TransportEntry, NetCheck } from 'lianSync';

const TAG: string = 'DavProbe';

/**
 * 坚果云 WebDAV 连通性探针。
 *
 * 这是**临时页面** —— 三个假设验完就该删掉，或者收进设置里。放在这儿
 * 是因为验证需要人填账号密码，命令行代不了。
 *
 * 验的三条（任何一条不成立，同步层要换方案）：
 *   1. rcp 在这台设备上能用
 *   2. 坚果云接受 PROPFIND
 *   3. 认证头格式对（应用密码 ≠ 登录密码，两者报错长得一样）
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
    .padding({ left: Lacquer.GUTTER, right: Lacquer.GUTTER, top: 20 })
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
