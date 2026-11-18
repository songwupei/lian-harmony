import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';

const TAG: string = 'UiPrefs';
/** 和 Theme / Privacy / RetiredSamples 共用同一个设置库 */
const STORE: string = 'lian-settings';
const KEY_AUTO_HIDE: string = 'autoHideAppBar';

/**
 * AppRunner 读取这个 AppStorage 键决定要不要自动收顶栏。
 * 设置页用 @StorageLink 绑同一个键，改完立即生效。
 */
export const AUTO_HIDE_APP_BAR_KEY: string = 'lianAutoHideAppBar';

/**
 * 容器级的界面偏好。
 *
 * 目前只有一条：打开应用时自动隐藏顶栏。默认 **true** —— 用户要的是
 * 更大的可视面积；不想要的人可以在设置里关掉。
 *
 * 放在 `lian-settings` 这个已有的 preferences 库，不再开新库：一个应用
 * 一个设置库，和 Theme / Privacy / RetiredSamples 保持一致。
 */
export class UiPrefs {
  private static ctx: common.UIAbilityContext | null = null;
  private static autoHide: boolean = true;

  /** 在 EntryAbility.onCreate 里调用。读回上次的选择并广播到 AppStorage。 */
  static async init(context: common.UIAbilityContext): Promise<void> {
    UiPrefs.ctx = context;
    try {
      const store: preferences.Preferences =
        await preferences.getPreferences(context, { name: STORE });
      const saved: preferences.ValueType = await store.get(KEY_AUTO_HIDE, true);
      UiPrefs.autoHide = saved === true;
    } catch (err) {
      hilog.error(0x0000, TAG, '读取界面偏好失败: %{public}s', JSON.stringify(err));
    }
    AppStorage.setOrCreate(AUTO_HIDE_APP_BAR_KEY, UiPrefs.autoHide);
  }

  static autoHideAppBar(): boolean {
    return UiPrefs.autoHide;
  }

  /** 设置页调用。先改内存和 AppStorage，再异步落盘 —— 失败也不挡当前操作。 */
  static setAutoHide(value: boolean): void {
    UiPrefs.autoHide = value;
    AppStorage.setOrCreate(AUTO_HIDE_APP_BAR_KEY, value);
    if (UiPrefs.ctx === null) {
      return;
    }
    preferences.getPreferences(UiPrefs.ctx, { name: STORE }).then(
      (store: preferences.Preferences) => {
        store.put(KEY_AUTO_HIDE, value).then(() => {
          store.flush();
        }).catch((err: Object) => {
          hilog.error(0x0000, TAG, '保存界面偏好失败: %{public}s', JSON.stringify(err));
        });
      }).catch((err: Object) => {
        hilog.error(0x0000, TAG, '打开设置库失败: %{public}s', JSON.stringify(err));
      });
  }
}
