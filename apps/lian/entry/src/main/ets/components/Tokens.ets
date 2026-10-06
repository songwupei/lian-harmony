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
}
