import { router } from '@kit.ArkUI';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { Lacquer } from '../components/Tokens';
import { LianHost } from '../services/LianHost';
import { Theme, THEME_AUTO, THEME_LIGHT, THEME_DARK } from '../services/Theme';
import { UiPrefs } from '../services/UiPrefs';
import { ONLINE } from '../services/Cap';
import { BEIAN_NO, BEIAN_URL } from '../services/Beian';
import { openUrl, PRIVACY_URL } from '../services/Links';
import { SUPPORTED_API_VERSION } from '../web/ShimInjector';
import { buildInfo, BuildInfo } from '../services/BuildInfo';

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
  /** 这次构建是什么时候、哪个提交做的 —— 开发期用来分辨设备上装的是哪一版 */
  @State buildStamp: string = '';
  /** 容器支持的 capsule API 版本。垫片那边是同一个常量。 */
  readonly apiVersion: number = SUPPORTED_API_VERSION;
  @State appCount: number = 0;
  @State mode: string = Theme.current();
  /**
   * 运行页顶栏自动收起。设置页和 AppRunner 绑同一个 AppStorage 键：
   * 这里一拨，下一次打开应用就按新值走。
   */
  @StorageLink('lianAutoHideAppBar') autoHideBar: boolean = true;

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
   */
  private sidePad(): number {
    if (!this.layoutWide) {
      return Lacquer.GUTTER;
    }
    return Math.max(Lacquer.GUTTER,
      Math.round((this.vpWidth - Lacquer.CONTENT_MAX) / 2));
  }

  aboutToAppear(): void {
    this.readVersion();
    this.autoHideBar = UiPrefs.autoHideAppBar();
    try {
      this.appCount = LianHost.get().registry().scan().length;
    } catch (err) {
      hilog.warn(0x0000, TAG, '扫描应用失败: %{public}s', JSON.stringify(err));
    }
  }

  private readVersion(): void {
    const info: BuildInfo = buildInfo();
    this.versionName = info.versionName;
    this.versionCode = info.versionCode;
    // 提交号并进同一行。它只在"构建戳对上了但代码看着不对"时才需要看 ——
    // 那种时候需要判断工作区是不是脏的，`+` 后缀就是标这个的
    this.buildStamp = (info.commit.length > 0 && info.commit !== 'nogit')
      ? `${info.stamp} · ${info.commit}` : info.stamp;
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
            Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
            /*
             * 这一条是运行页的行为，不是配色 —— 但都属于「看起来怎么样」，
             * 放在外观这一节比单开一节合适。默认开：用户要的是可视面积。
             */
            Row() {
              Column() {
                Text('打开应用时自动隐藏顶栏')
                  .fontSize(Lacquer.SIZE_BODY)
                  .fontColor(Lacquer.INK)
                Text('把 44vp 还给应用；点屏幕顶部可召回')
                  .fontSize(12)
                  .fontColor(Lacquer.INK_MUTED)
                  .margin({ top: 3 })
              }
              .alignItems(HorizontalAlign.Start)
              .layoutWeight(1)
              Toggle({ type: ToggleType.Switch, isOn: this.autoHideBar })
                .selectedColor(Lacquer.ACCENT)
                .onChange((isOn: boolean) => {
                  this.autoHideBar = isOn;
                  UiPrefs.setAutoHide(isOn);
                })
            }
            .width('100%')
            .alignItems(VerticalAlign.Center)
            .padding({ top: 10, bottom: 10 })
          }
          .panelStyle()

          /*
           * ── 关于 ──
           *
           * 「开源组件」原来是单独一节，只有两行，占一节太碎。并进来了 ——
           * 它们回答的本来就是同一个问题："这个应用里有什么、是哪来的"。
           */
          this.sectionTitle('关于')
          Column() {
            this.infoRow('版本', this.versionName.length > 0
              ? `${this.versionName}（${this.versionCode}）` : '—')
            Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
            /*
             * 「构建」这一行是**开发期用来分辨构建**的，不是给用户看的信息。
             * 版本号只在发版时变，而一个下午能装十几次 —— 真机上行为不对时，
             * 你分不清是"新代码有问题"还是"装的是上一版"。
             * 发布版稳定之后可以拿掉。
             */
            this.infoRow('构建', this.buildStamp.length > 0 ? this.buildStamp : '—')
            Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
            this.infoRow('容器 API', `v${this.apiVersion}`)
            Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
            this.infoRow('已装应用', `${this.appCount} 件`)
            Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
            // 第三方组件。**不写版本号** —— 理由见 README/listing：
            // bento 是运行时按文档下载的，容器报不出一个固定版本；写一个
            // 猜的号码比不写更糟，那是把版权声明变成了不实陈述
            this.infoRow('bento', '应用运行时 · 随文档分发')
            Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
            this.infoRow('html-anything', '排版模板 · Apache-2.0')
            Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
            /*
             * design-system.css **确实在这个包里**（`rawfile/v1/`，约 22KB），
             * 而它不是开源的 —— 是从 Capsule 桌面版安装包里提取的样式变量。
             *
             * 之所以必须列出来：应用内不声明，用户和审核就无从知道这个包里
             * 含有别人的资源。这一行不加"版本号"（本来就不知道），也不写
             * "开源"（它不是）—— 只说明**它是什么、从哪来**。
             */
            this.infoRow('design-system', '来自 Capsule · 非开源')
            this.paragraph('奁里的应用按 design-system 这套样式变量编写，所以它随容器一起分发。' +
              '它提取自 Capsule 桌面版，不是开源组件 —— 列在这里是为了说明来源。')
            /*
             * APP 核准（备案）号。**只在填了的时候出现** —— 空串留一行
             * "待备案"既不好看，也是在应用里公开一个未完成的上架状态。
             * 值来自 services/Beian.ets（只此一处，改动见那里）。
             *
             * 备案要求"在显著位置标注编号 + 工信部备案系统链接"，关于页
             * 是通行位置；点这一行用系统浏览器打开工信部网站，地址栏可见。
             */
            if (BEIAN_NO.length > 0) {
              Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
              Row() {
                Text('备案号')
                  .fontSize(Lacquer.SIZE_BODY)
                  .fontColor(Lacquer.INK_MUTED)
                Blank()
                Text(BEIAN_NO)
                  .fontSize(Lacquer.SIZE_BODY)
                  .fontColor(Lacquer.INK)
                Text('›')
                  .fontSize(18)
                  .fontColor(Lacquer.INK_FAINT)
                  .margin({ left: 6 })
              }
              .width('100%')
              .padding({ top: 7, bottom: 7 })
              .onClick(() => {
                openUrl(this.getUIContext().getHostContext() as common.UIAbilityContext,
                  BEIAN_URL);
              })
            }
          }
          .panelStyle()

          /*
           * ── 网盘同步 / 数据备份 ──
           *
           * 1.1.0 起市场版也是联网版（默认本地 + 可选网盘同步），和自用版
           * 走同一套；`ONLINE = false` 只剩已退役的 1.0.5 纯本地回退线
           * （harmony-market）。文案仍按能力出两份 —— 那条线若被重新启用，
           * 说的必须是实话。
           *
           * 两分支共用同一个入口页（pages/SyncPage）：
           *
           *   联网版：整节讲网盘同步（填服务器和账号、测连接、立即同步、
           *           历史版本回滚、全链路诊断 —— 诊断页挂在这一页底部）。
           *   纯本地：没有网盘这条路，这一节只剩「数据备份」——
           *           导出成一个文件 / 从文件导入，不经过网络。
           *
           * **入口文案必须跟着能力走**：纯本地版还写"填服务器和账号"的话，
           * 用户进去找不到那个东西，等于自曝包和文案对不上。
           */
          this.sectionTitle(ONLINE ? '网盘同步' : '数据备份')
          Column() {
            /*
             * **能点的那个放最前面。**
             *
             * 初版把「尚未发布」写在第一行，结果整节看起来像个占位符 ——
             * 入口被埋在一段说明下面，用户根本找不到。先说这一节能做什么，
             * "还没发布"是补充信息，不是标题。
             */
            Row() {
              Text(ONLINE ? '同步设置' : '导出 / 导入')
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
              router.pushUrl({ url: 'pages/SyncPage' }).catch((err: BusinessError) => {
                hilog.error(0x0000, TAG, '打开同步设置失败: %{public}s', JSON.stringify(err));
              });
            })
            Divider().color(Lacquer.HAIRLINE).strokeWidth(1)
              .margin({ top: 4, bottom: 4 })
            this.paragraph(ONLINE
              ? ('默认本地：不填服务器和账号就不会有任何联网。想多设备同步时' +
                '再填 —— 配好之后「立即同步」会把应用本体、数据和图片传到你' +
                '自己的网盘，换台设备装回来就行。')
              : ('把全部应用和数据导出成一个文件（存哪由你在系统面板里选），' +
                '换设备时在新设备上选它导入即可。全程不经过网络。'))
          }
          .panelStyle()

          // ── 隐私 ──
          this.sectionTitle('隐私')
          Column() {
            this.paragraph('奁不收集任何个人信息。')
            this.paragraph('· 你导入的文件（.capsule / .bento.html）以及它们的全部数据，' +
              '默认只存在这台设备上 —— 不会上传到任何属于奁的服务器（奁根本没有）。\n\n' +
              '· 应用运行时的数据（文档、资产、设置）落在应用自己的私有目录里，' +
              '别的应用读不到。\n\n' +
              '· 默认本地存储：不配置网盘同步、也不点「更新运行时」「检查更新」时，' +
              '容器自己不会发出网络请求；应用联网还要你逐项授权。')
            /*
             * ⚠️ **这段必须跟着实现走，改代码就要回来改它。**
             *
             * 原文写的是"两处会联网，而且**都由你主动触发**"—— 加了自动同步
             * 之后这句话就不成立了。一份和实现不符的隐私政策比没有更糟：
             * 它是给用户和审核看的，而它说的不是真的。
             */
            /*
             * ⚠️ 这段是**纯文本**，`paragraph()` 不做 markdown —— 写 `**粗体**`
             * 会连同星号一起显示出来。要强调就用「」。
             */
            this.paragraph(ONLINE
              ? ('联网只发生在下面几处：\n\n' +
                '·「更新 bento 运行时」从 bento.page 下载运行时 —— 你点了才下载。\n\n' +
                '·「检查更新」只对自带更新地址的胶囊应用出现：你点了之后，容器去' +
                '那个应用声明的地址取清单和新版本，校验通过才换代码 —— 你的数据不动。\n\n' +
                '·「网盘同步」把应用本体、应用数据和附件上传到你自己配置的 WebDAV ' +
                '服务器（坚果云等）。这一项默认关闭；配好之后，打开奁时会自动拉一次' +
                '（距上次超过十分钟才做），设置页里也有「立即同步」。数据由这台设备' +
                '直传你的网盘，不经过我们。\n\n' +
                '· 你导入的应用请求联网 —— 只有你在「长按应用 → 权限」里逐项同意' +
                '之后才发得出去。\n\n' +
                '· 网盘账号密码用系统密钥库（Huks）加密；同步到网盘的内容本身是明文。')
              : ('这个应用不联网：包里没有网络功能，也不会发出任何网络请求。\n\n' +
                '应用运行时想联网也连不出去 —— 容器不带网络能力，' +
                '浏览器层面直接拦住。\n\n' +
                '换设备、备份：用上面「数据备份」导出成一个文件带走。'))
            this.paragraph(ONLINE
              ? ('每个应用的联网能力「默认关闭」，在「长按应用 → 权限」里逐项开启。' +
                '没开启时它在系统层面就发不出请求 —— 不是「建议它别连」，' +
                '是浏览器直接拦住。')
              : ('「长按应用 → 权限」里能看到这个容器不提供的能力：' +
                '联网和 AI 都显示为「容器提供不了」—— 不是被关掉了，' +
                '是这个版本根本没有这项能力。'))

            /* 备案号只在填了之后出现。完整版（线上隐私页）里也会带同一个号。 */
            if (BEIAN_NO.length > 0) {
              this.paragraph(`APP 核准（备案）号：${BEIAN_NO}`)
            }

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
    // 宽屏时限宽居中（见 sidePad 的注释）；窄屏与改动前逐字相同
    .padding({ left: this.sidePad(), right: this.sidePad(), top: 20 })
  }
}
