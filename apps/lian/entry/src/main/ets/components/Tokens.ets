/**
 * 漆奁 —— 设计 token。
 *
 * ## 为什么是漆器
 *
 * 「奁」是古代盛放器具的漆器盒子 —— 不是随便的比喻，产品的形状就是它：
 * 一个装东西的容器，装的是应用。
 *
 * 漆器的物质语言很具体，颜色直接从材料取：
 *   漆底（深色模式）  暖黑 —— 漆是暖的，不是中性黑
 *   朱漆              漆器内壁的朱红，两种模式都是主强调
 *   描金              铜鎏金配件
 *   螺钿              贝壳嵌片的暖白
 *
 * ## 两套模式
 *
 * **深色模式就是漆奁本身**；浅色模式是"素漆"—— 同一套物质语言在白光下的
 * 样子：宣纸米底、白瓷面板、朱漆仍是朱漆，只是描金要压深一点才够对比。
 *
 * 实现走 HarmonyOS 的资源限定符（`resources/base` + `resources/dark`），
 * 系统切换时自动生效，**不需要写一行检测代码**。这里只做名字映射：
 * 材质名留在注释里，代码用语义名 —— 否则浅色模式下把深色文字叫 "NACRE"
 * （螺钿）会很别扭。
 *
 * ## 两条刻意的克制
 *
 * 1. **不做成 token 大全**。只有这个产品真正用到的值，多一个都不加 ——
 *    token 表越长，越容易退化成"什么都能拼"的中性系统。
 *
 * 2. **圆角是分的，不是统一的**。参考站点那种"所有东西一个圆角值 + 同一种
 *    柔和阴影"是最容易认出的模板感来源。这里面板 8（漆盒是硬边的）、
 *    徽章 3、按钮全圆 —— 唯一的圆在打开按钮上，那是漆盒的铜扣。
 */
export class Lacquer {
  // ---------- 色（跟随系统深浅色自动切换）----------

  /** 页面底：深色=漆底，浅色=宣纸米 */
  static readonly GROUND: Resource = $r('app.color.lacquer_ground');
  /** 面板：深色=胎骨，浅色=白瓷 */
  static readonly SURFACE: Resource = $r('app.color.lacquer_surface');
  static readonly SURFACE_PRESSED: Resource = $r('app.color.lacquer_surface_pressed');
  /** 发丝级分隔线 */
  static readonly HAIRLINE: Resource = $r('app.color.lacquer_hairline');

  /** 主文字：深色=螺钿暖白，浅色=深漆褐 */
  static readonly INK: Resource = $r('app.color.lacquer_ink');
  /** 次级文字：深色=影青，浅色=赭石 */
  static readonly INK_MUTED: Resource = $r('app.color.lacquer_ink_muted');
  /** 最弱一档，只用于引导文案 */
  static readonly INK_FAINT: Resource = $r('app.color.lacquer_ink_faint');

  /** 朱漆：主强调。两种模式同一个值 —— 朱红在白底和黑底上都立得住 */
  static readonly ACCENT: Resource = $r('app.color.lacquer_accent');
  static readonly ACCENT_PRESSED: Resource = $r('app.color.lacquer_accent_pressed');
  /** 朱漆的极淡底，用于"刚导入"的高亮 */
  static readonly ACCENT_WASH: Resource = $r('app.color.lacquer_accent_wash');

  /** 描金：次强调，也是 bento 徽章的色 */
  static readonly GILT: Resource = $r('app.color.lacquer_gilt');
  static readonly GILT_WASH: Resource = $r('app.color.lacquer_gilt_wash');

  /** 中性徽章底，capsule 用 */
  static readonly BADGE_NEUTRAL: Resource = $r('app.color.lacquer_badge_neutral');

  // ---------- 字 ----------

  /** 界面字体。系统自带，中文完整，也是平台自己的脸 */
  static readonly FONT: string = 'HarmonyOS Sans SC, HarmonyOS Sans, sans-serif';

  static readonly SIZE_SEAL: number = 30;
  static readonly SIZE_NAME: number = 19;
  static readonly SIZE_BODY: number = 14;
  static readonly SIZE_LABEL: number = 11;

  // ---------- 尺度 ----------

  static readonly GUTTER: number = 20;
  static readonly PANEL_PAD: number = 16;
  static readonly PANEL_GAP: number = 10;

  /** 漆盒是硬边的 */
  static readonly RADIUS_PANEL: number = 8;
  /** 嵌片很小，圆角也只给一点 */
  static readonly RADIUS_BADGE: number = 3;
  /** 印面：一点圆，像印章的边角磨损 */
  static readonly RADIUS_SEAL: number = 6;
  /** 唯一的全圆：漆盒上的铜扣 */
  static readonly RADIUS_PILL: number = 26;

  // ---------- 断点与版心（平板 / 折叠屏）----------
  //
  // 这三个数字决定的不是"好不好看"，是**手机上的版式一个字都不许变**：
  // 所有新分支都由它们守卫，窄屏走的是改动前那条路径。见 services/Breakpoints。

  /**
   * 宽屏起点。HarmonyOS 自己的断点里 md 就是 600vp —— 不另造一套，
   * 否则"系统认为这是中屏、奁认为还是窄屏"这种不一致迟早要还。
   */
  static readonly BP_WIDE_VP: number = 600;

  /**
   * 够宽但**不够高**不算宽屏 —— 横过来的手机就是这种。
   *
   * 这个值和 BP_WIDE_VP 一起用（`w ≥ 600 && h ≥ 600`），字苗在平板模拟器上
   * 实测过。它管的是**布局**：手机横屏时首页仍然是单列，不该变成两列。
   */
  static readonly BP_MIN_HEIGHT_VP: number = 600;

  /**
   * 设置类页面的版心。单栏的长文本超过这个宽度就不好读了 ——
   * 这是"限宽居中"那条决策的依据，不是审美偏好。
   */
  static readonly CONTENT_MAX: number = 720;

  /**
   * 宽屏下首页卡片的最小 / 理想宽度。`lanes()` 用这两个数自己算列数。
   *
   * ## 为什么是 320 而不是更小
   *
   * 第一版用了 260，理由是"最窄的在售手机 320vp 减两个 GUTTER 还剩 280 > 260，
   * 保证手机上恒为 1 列"。**那个理由本身没错，但它把卡片放得太小了**：
   * 1440vp 的平板会排 5 列、每列 270vp —— **比任何手机上的卡片都窄**。
   * 平板该显示更多内容或更大的内容，不该把同一个卡片压小。
   *
   * 320 是把卡片宽度**钉在手机的量级上**（手机卡片 320~440vp），
   * 于是平板 1440vp 排 4 列 × 338vp、折叠屏展开 712vp 排 2 列 × 330vp。
   *
   * ## 手机上不靠这两个数
   *
   * 手机由断点直接钉成 1 列（见 Index 的 lanes 调用），**不看**这两个值 ——
   * 所以"最窄手机"那条边界根本用不上，也就不会有 ⌊280/320⌋ = 0 这种危险情况。
   * 列数是 1 还是自适应，切换点就是 BP_WIDE_VP。
   */
  static readonly LANE_MIN: number = 320;
  static readonly LANE_MAX: number = 460;

  /** 列间距。和 PANEL_GAP 分开：横向的缝和纵向的缝看起来不是一个宽度 */
  static readonly LANE_GAP: number = 12;
}
