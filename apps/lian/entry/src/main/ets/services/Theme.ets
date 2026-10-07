import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';

const TAG: string = 'Theme';
const STORE: string = 'lian-settings';
const KEY: string = 'colorMode';

/** 用户没选过时的值：跟随系统 */
const FOLLOW_SYSTEM: string = 'auto';

/** 三个配色选择。设置页和首页按钮共用，避免字符串散落在各处。 */
export const THEME_AUTO: string = 'auto';
export const THEME_LIGHT: string = 'light';
export const THEME_DARK: string = 'dark';

/**
 * 深浅色切换。
 *
 * ## 三态，但按钮只做两态
 *
 * 实际有三种状态：**跟随系统**（初始）、**固定浅色**、**固定深色**。
 * 首次启动跟随系统 —— 这是大多数人的期望，不该一上来就覆盖掉。
 * 用户点一下之后就被固定住，不再跟系统走。
 *
 * 没有把"跟随系统"做成按钮上的第三态：一个循环三态的按钮，用户看不出
 * 当前在哪一档、下一次会变成什么。**按钮上写的是"点了会得到什么"**，
 * 这个规则两态时最清楚，三态就糊了。想回到跟随系统就长按。
 *
 * ## 关于 Web 内容
 *
 * 用 `setColorMode` 改的是整个应用（含 ArkWeb），应用里的 H5 靠
 * `prefers-color-scheme` 跟着变 —— design-system.css 的深色分支就是这么生效的。
 * 这是**待真机确认**的一条：如果 ArkWeb 不吃这个设置，就得改用 Web 组件的
 * `darkMode()` 单独控制。
 */
export class Theme {
  /**
   * 存的是 UIAbilityContext 而不是 common.Context —— `config`（读系统当前配色）
   * 只在 UIAbilityContext / AbilityStageContext / ExtensionContext 上，
   * common.Context 没有。
   */
  private static ctx: common.UIAbilityContext | null = null;
  private static mode: string = FOLLOW_SYSTEM;

  /** 在 EntryAbility.onCreate 里调用：读回上次的选择并应用。 */
  static async init(context: common.UIAbilityContext): Promise<void> {
    Theme.ctx = context;
    try {
      const store: preferences.Preferences =
        await preferences.getPreferences(context, { name: STORE });
      const saved: preferences.ValueType = await store.get(KEY, FOLLOW_SYSTEM);
      Theme.mode = typeof saved === 'string' ? saved as string : FOLLOW_SYSTEM;
      Theme.apply();
      hilog.info(0x0000, TAG, '配色模式: %{public}s', Theme.mode);
    } catch (err) {
      hilog.error(0x0000, TAG, '读取配色设置失败: %{public}s', JSON.stringify(err));
    }
  }

  /** 当前是不是深色。跟随系统时按系统当前值算。 */
  static isDark(): boolean {
    if (Theme.mode === 'dark') {
      return true;
    }
    if (Theme.mode === 'light') {
      return false;
    }
    return Theme.systemIsDark();
  }

  /** 系统当前是不是深色。 */
  private static systemIsDark(): boolean {
    if (Theme.ctx === null) {
      return false;
    }
    try {
      return Theme.ctx.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    } catch (err) {
      return false;
    }
  }

  /** 切到另一种模式并记住。 */
  static toggle(): void {
    Theme.mode = Theme.isDark() ? 'light' : 'dark';
    Theme.apply();
    Theme.persist();
  }

  /** 回到跟随系统。 */
  static followSystem(): void {
    Theme.mode = FOLLOW_SYSTEM;
    Theme.apply();
    Theme.persist();
  }

  /**
   * 当前的配色选择。
   *
   * 设置页要做"三选一"，就得知道现在选的是哪一个 —— `isDark()` 只回答
   * 当前**渲染**成什么，回答不了"用户选的是跟随系统还是恰好系统就是深色"。
   * 首页那个两态按钮够用是因为它写的是"点了会得到什么"，不显示当前状态。
   */
  static current(): string {
    return Theme.mode;
  }

  /**
   * 直接选一个模式。
   *
   * 和 `toggle()` 的区别是语义：toggle 是"换成另一个"（首页按钮要的），
   * set 是"就这个"（设置页三选一要的）。用 toggle 实现三选一会在
   * 点已选中项时把它切走 —— 那是个很别扭的 bug。
   */
  static set(mode: string): void {
    Theme.mode = mode;
    Theme.apply();
    Theme.persist();
  }

  private static apply(): void {
    if (Theme.ctx === null) {
      return;
    }
    try {
      // 用 ability context 的 setColorMode（不是 applicationContext 的）——
      // 奁只有一个 ability，两者效果一样，少一跳
      Theme.ctx.setColorMode(Theme.toConstant());
    } catch (err) {
      hilog.error(0x0000, TAG, '设置配色失败: %{public}s', JSON.stringify(err));
    }
  }

  private static toConstant(): ConfigurationConstant.ColorMode {
    if (Theme.mode === 'dark') {
      return ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    }
    if (Theme.mode === 'light') {
      return ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT;
    }
    return ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET;
  }

  private static persist(): void {
    if (Theme.ctx === null) {
      return;
    }
    preferences.getPreferences(Theme.ctx, { name: STORE }).then(
      (store: preferences.Preferences) => {
        store.put(KEY, Theme.mode).then(() => {
          store.flush();
        }).catch((err: Object) => {
          hilog.error(0x0000, TAG, '保存配色设置失败: %{public}s', JSON.stringify(err));
        });
      }).catch((err: Object) => {
        hilog.error(0x0000, TAG, '打开设置失败: %{public}s', JSON.stringify(err));
      });
  }
}
