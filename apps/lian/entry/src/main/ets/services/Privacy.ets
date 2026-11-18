import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { PRIVACY_VERSION, PRIVACY_VERSION_KEY } from './PrivacyMeta';

const TAG: string = 'Privacy';

/** 和 Theme 用同一个 preferences 库 —— 一个应用一个设置库就够了 */
const STORE: string = 'lian-settings';
const KEY: string = 'privacy.agreed';

/**
 * 首次启动的隐私政策同意（《审核指南》7.5）+ 隐私政策的版本升级。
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
 * ## 1.1.0 起多记一个版本号
 *
 * `privacy.agreed` 只能回答"表过态没有"，回答不了"同意的是哪一版政策"。
 * 市场版从 1.0.5（纯本地）切到 1.1.0（可选网盘同步）属于处理方式的实质
 * 变化，老用户需要重新告知一次 —— 判据就是 `privacy.version` 和
 * `PrivacyMeta.PRIVACY_VERSION` 是否一致。
 *
 * 首启用户同意时直接记成当前版本；1.0.x 老用户的 preferences 里没有这个
 * 键，于是升级后会看到一次「隐私政策更新」屏（`pages/Index` 的
 * `privacyUpdate()`）。只改文字、不改处理方式时不要动版本号，否则每次
 * 改标点都会打扰一遍所有老用户。
 *
 * 弹窗本身在 `pages/Index` 的 `privacyGate()`；政策摘要的第二份副本在
 * `pages/Settings` 的隐私一节；完整版在 `services/Links` 的 PRIVACY_URL。
 * 改内容三处要一起改。
 */
export class Privacy {
  private static ctx: common.UIAbilityContext | null = null;
  private static agreed: boolean = false;
  /** 用户同意到的政策版本。空串 = 1.0.x 老用户（那时还没有这个键） */
  private static version: string = '';

  /**
   * 读回同意状态与政策版本。**不抛异常** —— 读失败按"没同意"处理并记日志。
   * 调用方（首页）只需要知道"读完了没有"，失败方向的选择在这里做掉。
   */
  static async init(context: common.UIAbilityContext): Promise<void> {
    Privacy.ctx = context;
    try {
      const store: preferences.Preferences =
        await preferences.getPreferences(context, { name: STORE });
      const saved: preferences.ValueType = await store.get(KEY, false);
      const savedVersion: preferences.ValueType =
        await store.get(PRIVACY_VERSION_KEY, '');
      Privacy.agreed = saved === true;
      Privacy.version = savedVersion === true ? '' : String(savedVersion);
      hilog.info(0x0000, TAG, '隐私同意状态: %{public}s；政策版本: %{public}s',
        String(Privacy.agreed), Privacy.version);
    } catch (err) {
      Privacy.agreed = false;
      Privacy.version = '';
      hilog.error(0x0000, TAG, '读取隐私同意状态失败: %{public}s', JSON.stringify(err));
    }
  }

  static isAgreed(): boolean {
    return Privacy.agreed;
  }

  /**
   * 同意过旧版政策、需要重新告知吗？
   *
   * 没同意过的人走首启门槛，不归这里管（返回 false）。真正的判据只有
   * 一个：两边的版本串是否相同。1.0.x 老用户的 `version` 是空串，
   * 所以升级到 1.1.0 后一定会看到一次更新屏。
   */
  static needsUpdate(): boolean {
    return Privacy.agreed && Privacy.version !== PRIVACY_VERSION;
  }

  /**
   * 首启门槛里点「同意并继续」。**当前版本一起记下** —— 新用户同意的是
   * 最新政策，不该在同一个会话里又被「更新」打扰一次。
   *
   * 先改内存、再落盘：内存态决定**这个会话里**弹窗退不退，要立刻生效；
   * 落盘失败只影响"下次启动还要不要再问一遍"，不值得让按钮卡住。
   */
  static agree(): void {
    Privacy.agreed = true;
    Privacy.version = PRIVACY_VERSION;
    Privacy.persist();
  }

  /**
   * 隐私政策更新屏里点「同意并继续」/「仅使用本地功能」。
   *
   * 与 `agree()` 的区别只在语义：这两个按钮是在 `agreed` 已经为 true 的
   * 前提下点的，这里只负责把版本号推进到当前版。
   */
  static agreeCurrentVersion(): void {
    Privacy.agreed = true;
    Privacy.version = PRIVACY_VERSION;
    Privacy.persist();
  }

  /** 把两个键一起写回。落盘失败只记日志，不阻塞用户。 */
  private static persist(): void {
    if (Privacy.ctx === null) {
      return;
    }
    preferences.getPreferences(Privacy.ctx, { name: STORE }).then(
      (store: preferences.Preferences) => {
        store.put(KEY, true).then(() => {
          return store.put(PRIVACY_VERSION_KEY, PRIVACY_VERSION);
        }).then(() => {
          store.flush();
        }).catch((err: Object) => {
          hilog.error(0x0000, TAG, '保存隐私同意状态失败: %{public}s', JSON.stringify(err));
        });
      }).catch((err: Object) => {
        hilog.error(0x0000, TAG, '打开设置库失败: %{public}s', JSON.stringify(err));
      });
  }
}
