import { router } from '@kit.ArkUI';
import { bundleManager, common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { Lacquer } from '../components/Tokens';
import { LianHost } from '../services/LianHost';
import { Theme, THEME_AUTO, THEME_LIGHT, THEME_DARK } from '../services/Theme';
import { openUrl, PRIVACY_URL } from '../services/Links';
import { SUPPORTED_API_VERSION } from '../web/ShimInjector';

const TAG: string = 'Settings';

/**
 * 设置。
 *
 * ## 这一页是**上架必需**的，不是"锦上添花"
 *
 * 应用市场审核要求应用内能读到隐私政策。而隐私政策要写得**具体**才有用 ——
 * "我们重视您的隐私"那种模板话术既不诚实也没有信息量。
 *
 * 所以下面那份是按奁**实际**的数据流写的，逐条对着代码：什么存在本地、
 * 什么会联网、什么时候联网。**改代码时要回来改它** —— 一份和实现不符的
 * 隐私政策比没有更糟。
 *
 * ## 面板样式为什么用 @Styles 而不是 @Builder
 *
 * `@Builder` 拿不到"一段 UI"当参数（那是 `@BuilderParam` 的活，而且只用于
 * 组件）。写成 `this.panel(() => { ... })` 编译期就报 `';' expected` ——
 * 报错位置指向调用行，看不出是"这种写法根本不支持"。
 * `@Styles` 是 ArkUI 里复用**样式**的正规做法。
 */
@Entry
@Component
struct Settings {
  @State versionName: string = '';
  @State versionCode: number = 0;
  /** 容器支持的 capsule API 版本。垫片那边是同一个常量。 */
  readonly apiVersion: number = SUPPORTED_API_VERSION;
  @State appCount: number = 0;
  @State mode: string = Theme.current();

  aboutToAppear(): void {
    this.readVersion();
    try {
      this.appCount = LianHost.get().registry().scan().length;
    } catch (err) {
      hilog.warn(0x0000, TAG, '扫描应用失败: %{public}s', JSON.stringify(err));
    }
  }

  private readVersion(): void {
    try {
      const info: bundleManager.BundleInfo = bundleManager.getBundleInfoForSelfSync(
        bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
      this.versionName = info.versionName;
      this.versionCode = info.versionCode;
    } catch (err) {
      hilog.warn(0x0000, TAG, '读版本失败: %{public}s',
        JSON.stringify(err as BusinessError));
    }
  }

  /** 面板外观。四节共用。 */
  @Styles
  panelStyle() {
    .width('100%')
    .padding(Lacquer.PANEL_PAD)
    .backgroundColor(Lacquer.SURFACE)
    .borderRadius(Lacquer.RADIUS_PANEL)
    .border({ width: 1, color: Lacquer.HAIRLINE })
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
      Text('设置')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor(Lacquer.INK)
        .layoutWeight(1)
      Text('  ').width(48)
    }
    .width('100%')
    .margin({ bottom: 8 })
  }

  @Builder
  sectionTitle(text: string) {
    Text(text)
      .fontSize(Lacquer.SIZE_LABEL)
      .letterSpacing(1.2)
      .fontColor(Lacquer.INK_FAINT)
      .margin({ top: 22, bottom: 8 })
  }

  /** 一行「标签 — 值」。 */
  @Builder
  infoRow(label: string, value: string) {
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

  /** 配色三选一。 */
  @Builder
  themeOption(label: string, value: string) {
    Row() {
      Text(label)
        .fontSize(Lacquer.SIZE_BODY)
        .fontColor(Lacquer.INK)
        .layoutWeight(1)
      if (this.mode === value) {
        Text('✓')
          .fontSize(16)
          .fontColor(Lacquer.GILT)
      }
    }
    .width('100%')
    .padding({ top: 10, bottom: 10 })
    .onClick(() => {
      this.mode = value;
      Theme.set(value);
    })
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

  build() {
    Column() {
      this.header()

      Scroll() {
        Column() {
          /*
           * ── 名字 ──
           *
           * 放在最前面，因为它回答的是"这是个什么东西"。后面几节都是
           * 次要问题（配色、版本）。
           *
           * 几乎没人认识「奁」这个字 —— 不说清楚的话，用户在桌面看到的
           * 是一个念不出来的方块，也不知道它是干什么的。这不是"解释一下
           * 品牌"的锦上添花，是**应用名的可读性**问题。
           */
          this.sectionTitle('这个名字')
          Column() {
            Row() {
              Text('奁')
                .fontSize(40)
                .fontColor(Lacquer.ACCENT)
                .width(64)
                .textAlign(TextAlign.Center)
              Column() {
                Text('lián · 第二声')
                  .fontSize(Lacquer.SIZE_BODY)
                  .fontColor(Lacquer.INK)
                Text('古代的一种漆器盒子')
                  .fontSize(13)
                  .fontColor(Lacquer.INK_MUTED)
                  .margin({ top: 4 })
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
            .margin({ bottom: 12 })

            this.paragraph('盒子本身不重要，装进去的东西才重要。')
            this.paragraph('这个应用做的也是同一件事：它是一只盒子，装的是应用。' +
              '你导入的每个 .capsule、.bento.html、.html 都放进这只盒子里，' +
              '它们的数据也留在盒子里 —— 不会散落到别处。')
          }
          .panelStyle()

          // ── 外观 ──
          this.sectionTitle('外观')
          Column() {
            this.themeOption('跟随系统', THEME_AUTO)
            Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
            this.themeOption('浅色', THEME_LIGHT)
            Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
            this.themeOption('深色', THEME_DARK)
          }
          .panelStyle()

          // ── 关于 ──
          this.sectionTitle('关于')
          Column() {
            this.infoRow('版本', this.versionName.length > 0
              ? `${this.versionName}（${this.versionCode}）` : '—')
            Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
            this.infoRow('容器 API', `v${this.apiVersion}`)
            Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
            this.infoRow('已装应用', `${this.appCount} 件`)
          }
          .panelStyle()

          // ── 隐私 ──
          this.sectionTitle('隐私')
          Column() {
            this.paragraph('奁不收集任何个人信息。')
            this.paragraph('· 你导入的文件（.capsule / .bento.html）以及它们的全部数据，' +
              '只存在这台设备上，不会上传到任何服务器。\n\n' +
              '· 应用运行时的数据（文档、资产、设置）落在应用自己的私有目录里，' +
              '别的应用读不到。\n\n' +
              '· 奁本身不主动联网。')
            this.paragraph('只有两处会联网，而且都由你主动触发：\n\n' +
              '·「更新 bento 运行时」会从 bento.page 下载最新运行时。\n\n' +
              '· 坚果云同步（尚未发布）会把数据上传到你自己配置的 WebDAV 服务器。')
            this.paragraph('每个应用的联网能力可以在「长按应用 → 权限」里单独关掉。' +
              '关掉之后它在系统层面就发不出请求 —— 不是「建议它别连」，' +
              '是浏览器直接拦住。')

            /*
             * 完整版的入口。这一节是**摘要**；完整版有权限逐条说明、第三方
             * 组件清单、政策变更条款 —— 那些是应用市场要看的细节，全塞进
             * 设置页会把这一屏撑成一篇长文。
             *
             * 用系统浏览器打开而不是应用内嵌 Web：隐私政策是用户要能自己
             * 核对的东西，地址栏该看得见，链接该能复制。
             */
            Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
              .margin({ top: 4, bottom: 4 })
            Row() {
              Text('阅读完整版隐私政策')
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
          }
          .panelStyle()

          // ── 开源 ──
          this.sectionTitle('开源组件')
          Column() {
            this.infoRow('bento', '应用运行时（随文档分发）')
            Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
            this.infoRow('html-anything', '排版模板 · Apache-2.0')
          }
          .panelStyle()

          Text('奁 · 漆器盒子，装的是应用')
            .fontSize(Lacquer.SIZE_LABEL)
            .fontColor(Lacquer.INK_FAINT)
            .width('100%')
            .textAlign(TextAlign.Center)
            .margin({ top: 26, bottom: 30 })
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
    .padding({ left: Lacquer.GUTTER, right: Lacquer.GUTTER, top: 20 })
  }
}
