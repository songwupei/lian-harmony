import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';

const TAG: string = 'SyncState';

/**
 * 同步功能在**本机**留的全部状态，存在一个 preferences 里。
 *
 * ## 为什么单独一个 store，不混进 `Theme` 的 `lian-settings`
 *
 * `lian-settings` 现在只有 `colorMode` 一个键，语义很干净。而同步状态的生命
 * 周期和主题完全不同：将来要"清掉网盘配置"时，两件事塞在同一个 store 里
 * 就只能逐键删，**很容易漏掉一个** —— 而漏掉的那个通常就是密钥或者凭据。
 *
 * ## 为什么这些状态在远端没有对应物
 *
 * 这里存的全是"这台设备自己的事"：
 *
 *   · 网盘凭据、服务器地址        —— 每台设备各填各的
 *   · meta 的影子时间戳           —— 应用自己的 preferences 里没有时间信息，
 *                                    这个时间戳是容器补的，属于本机
 *   · 每应用的 etag / 指纹账本     —— "我上次看到远端是什么样"，两台设备不同
 *
 * 远端放了什么、长什么样，由 `Snapshot` 那套格式说了算，和这里无关。
 */
/**
 * meta 影子时间戳在本机状态里的键名。
 *
 * 放在这里而不是 `SyncEngine` 里，是为了避免**循环依赖**：
 * `MetaApi` 要记时间戳，而 `SyncEngine` → `LocalStore` → `MetaApi`。
 * 两边都从 `SyncState` 取这个名字，谁也不依赖谁。
 */
export function metaTsKey(appId: string, key: string): string {
  return `metaTs.${appId}.${key}`;
}

export class SyncState {
  private static prefs: preferences.Preferences | null = null;

  /** 由 `SyncConfig.init()` 调用（它是最早用到这个 store 的地方） */
  static async open(context: common.Context, storeName: string): Promise<void> {
    SyncState.prefs = await preferences.getPreferences(context, { name: storeName });
  }

  /**
   * **没初始化就抛，不返回默认值。**
   *
   * 咿呀毅芽踩过这个坑，而且很难查：`loadDav()` 跑在 preferences 初始化之前，
   * 于是它"优雅降级"返回了一组空默认值，用户看到的是**「测试连接失败」** ——
   * 一个指向网络的错误，真实原因却在配置层。
   *
   * 宁可让调用方看到一个明确的异常，也不要给它一组看起来正常的空值。
   */
  private static require(): preferences.Preferences {
    if (SyncState.prefs === null) {
      throw new Error('SyncState 尚未打开（应在 LianHost.init 里调用 SyncConfig.init）');
    }
    return SyncState.prefs;
  }

  static async get(key: string): Promise<string> {
    const v: preferences.ValueType = await SyncState.require().get(key, '');
    return typeof v === 'string' ? v : '';
  }

  static async put(key: string, value: string): Promise<void> {
    const p: preferences.Preferences = SyncState.require();
    await p.put(key, value);
    await p.flush();
  }

  static async remove(key: string): Promise<void> {
    const p: preferences.Preferences = SyncState.require();
    await p.delete(key);
    await p.flush();
  }

  /** 清空整个 store。调用方要清楚这会连凭据一起清掉 */
  static async clear(): Promise<void> {
    const p: preferences.Preferences = SyncState.require();
    await p.clear();
    await p.flush();
    hilog.info(0x0000, TAG, '同步状态已清空');
  }
}
