import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';

const TAG: string = 'Privacy';

/** 和 Theme 用同一个 preferences 库 —— 一个应用一个设置库就够了 */
const STORE: string = 'lian-settings';
const KEY: string = 'privacy.agreed';

/**
 * 首次启动的隐私政策同意（《审核指南》7.5）。
 *
 * ## 为什么要有这个
 *
 * 1.0.0 提审被打回："应用在首次启动时未以显著方式提示用户阅读隐私政策"。
 * 设置页里一直有「隐私」一节和完整版链接，但**首启那一下没有任何提示** ——
 * 审核看的正是首次进入。
 *
 * ## 三个决定
 *
 * 1. **弹窗挡在首页之上，不同意就退出应用**。7.5 的通行做法：提示要在
 *    用户能用到任何功能之前出现，而且「不同意」要有实际后果 ——
 *    没有后果的同意页等于没有门槛。
 *
 * 2. **存在 preferences，不在应用数据里**。"这台设备上的人表过态"这件事
 *    属于宿主自己，和浏览器 localStorage 里那些应用数据不是一回事。
 *    和 Theme 共用一个库（`lian-settings`）。
 *
 * 3. **读失败 = 当作没同意**。弹窗再出现一次只是多一次打扰；反过来
 *    （没同意却当成同意）就是 7.5 打回的那条。出错时朝安全的方向倒。
 *
 * 弹窗本身在 `pages/Index` 的 `privacyGate()`；政策摘要的第二份副本在
 * `pages/Settings` 的隐私一节；完整版在 `services/Links` 的 PRIVACY_URL。
 * 改内容三处要一起改。
 */
export class Privacy {
  private static ctx: common.UIAbilityContext | null = null;
  private static agreed: boolean = false;

  /**
   * 读回同意状态。**不抛异常** —— 读失败按"没同意"处理并记日志。
   * 调用方（首页）只需要知道"读完了没有"，失败方向的选择在这里做掉。
   */
  static async init(context: common.UIAbilityContext): Promise<void> {
    Privacy.ctx = context;
    try {
      const store: preferences.Preferences =
        await preferences.getPreferences(context, { name: STORE });
      const saved: preferences.ValueType = await store.get(KEY, false);
      Privacy.agreed = saved === true;
      hilog.info(0x0000, TAG, '隐私同意状态: %{public}s', String(Privacy.agreed));
    } catch (err) {
      Privacy.agreed = false;
      hilog.error(0x0000, TAG, '读取隐私同意状态失败: %{public}s', JSON.stringify(err));
    }
  }

  static isAgreed(): boolean {
    return Privacy.agreed;
  }

  /**
   * 记下同意。
   *
   * 先改内存、再落盘：内存态决定**这个会话里**弹窗退不退，要立刻生效；
   * 落盘失败只影响"下次启动还要不要再问一遍"，不值得让按钮卡住。
   */
  static agree(): void {
    Privacy.agreed = true;
    if (Privacy.ctx === null) {
      return;
    }
    preferences.getPreferences(Privacy.ctx, { name: STORE }).then(
      (store: preferences.Preferences) => {
        store.put(KEY, true).then(() => {
          store.flush();
        }).catch((err: Object) => {
          hilog.error(0x0000, TAG, '保存隐私同意状态失败: %{public}s', JSON.stringify(err));
        });
      }).catch((err: Object) => {
        hilog.error(0x0000, TAG, '打开设置库失败: %{public}s', JSON.stringify(err));
      });
  }
}
