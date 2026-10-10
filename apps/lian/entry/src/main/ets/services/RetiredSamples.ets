import { common } from '@kit.AbilityKit';
import { preferences } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppManifest, AppRegistry } from './AppRegistry';

const TAG: string = 'RetiredSamples';

/** 和 Theme / Privacy 共用同一个设置库 —— 一个应用一个设置库就够了 */
const STORE: string = 'lian-settings';
const KEY: string = 'retired.samples.cleaned';

/**
 * 曾经随包、后来退出随包的示例。
 *
 * ## 为什么要清
 *
 * **装机升级不清沙箱。** 装过 1.0.0 的设备再装新版本，旧示例的**代码目录
 * 还留在沙箱里**（`AppRegistry.scan()` 扫的是沙箱，不是包），于是首启首页
 * 上继续躺着「电梯游戏」—— 它还带着开发时打出来的那份存档（71 分、徽章、
 * 人员列表）。审核把这类东西判为「应用含有测试数据」（《审核指南》3.4），
 * 1.0.0 和 1.0.1 **两轮都因同一条被打回**：1.0.1 做到的是"不再随包"，
 * 但已铺进沙箱的旧副本不会自己消失 —— 这一条补的就是这个缺口。
 *
 * ## 两条边界
 *
 * 1. **只删代码目录，数据一个不动** —— 和「移除应用」的语义保持一致
 *    （见 `AppRegistry.remove` 的注释）。审核看到的是首页卡片，代码没了
 *    卡片就没了；万一用户真在里面玩出过成绩，重新导入同名 `.capsule`
 *    会得到同一个 appId（id 由应用名派生），存档原样回来。
 * 2. **只扫一次**（preferences 记旗标）。不记的话，用户以后自己再导入
 *    电梯游戏，下次冷启就被这里悄悄吃掉 —— 那才是真的数据事故。
 *
 * ## 清单的收录规则
 *
 * 只收**随过已提交市场的构建**的示例 —— 目前是 1.0.0 的「电梯游戏」
 * （`samples/demo-capsule.capsule`）与内置「示例 · 清单」
 * （`rawfile/apps/com.example.demo`）。0.1.x 开发期随过包的四种 HTML 示例
 * （海报 / 便签 / 看板 / 发票）从未出过市场，留在设备上的长按移除即可，
 * 不在这里代劳 —— 免得动到用户自己导入的同名应用。
 *
 * `name` 是护栏：appId 撞上了但名字对不上，说明那是用户自己导入的另一个
 * 应用，跳过。
 */
interface RetiredSample {
  /**
   * `capsule.app-` 开头的 id 由应用名 djb2 派生（`CapsuleImporter.shortHash`），
   * 这里是**当年实际写进沙箱的值**，写死。不现算：哈希函数一旦调整，
   * 现算出来的就不是旧设备上那个目录名了。
   */
  appId: string;
  /** 当年的应用名，护栏用 */
  name: string;
  /** 随包出处，排障时对照 */
  shippedIn: string;
}

const RETIRED: RetiredSample[] = [
  { appId: 'capsule.app-81ff9308', name: '电梯游戏', shippedIn: '1.0.0 的 samples/demo-capsule.capsule' },
  { appId: 'com.example.demo', name: '示例 · 清单', shippedIn: '≤1.0.0 的 rawfile/apps/' }
];

/**
 * 清退旧随包示例。在 `LianHost.init()` 里、三个导入器之前跑一次。
 *
 * 时序上有讲究：必须在首页 `scan()` 之前 —— 审核看的就是首启那一眼，
 * 晚一步清掉，卡片已经画出来了。
 */
export class RetiredSamples {
  /**
   * 扫一遍。返回被清掉的名字（空数组 = 本来就没有遗留，或者已经清过了）。
   * **不抛异常** —— 清退失败只记日志、不记旗标，下次冷启再试一遍即可，
   * 不值得让启动流程挂掉。
   */
  static async sweep(context: common.Context, registry: AppRegistry): Promise<string[]> {
    const removed: string[] = [];
    let store: preferences.Preferences | null = null;
    try {
      store = await preferences.getPreferences(context, { name: STORE });
      const done: preferences.ValueType = await store.get(KEY, false);
      if (done === true) {
        return removed;   // 已经扫过了。用户此后自己导入的同名应用不受影响
      }
    } catch (err) {
      // 旗标读不出来 = 当作没扫过。朝"再扫一遍"的方向倒：扫是幂等的，
      // 而漏扫的代价是审核再打回一次
      hilog.error(0x0000, TAG, '读清退旗标失败，按未清退处理: %{public}s', JSON.stringify(err));
      store = null;
    }

    let failed: number = 0;
    for (let i = 0; i < RETIRED.length; i++) {
      const s: RetiredSample = RETIRED[i];
      const m: AppManifest | null = registry.readManifest(s.appId);
      if (m === null) {
        continue;   // 沙箱里没有 —— 没装过旧版本，常见情况
      }
      if (m.name !== s.name) {
        hilog.warn(0x0000, TAG,
          'id %{public}s 上的应用叫「%{public}s」而不是「%{public}s」—— 像是用户自己导入的，跳过',
          s.appId, m.name, s.name);
        continue;
      }
      try {
        if (registry.remove(s.appId)) {
          removed.push(m.name);
          hilog.info(0x0000, TAG, '已清退旧随包示例「%{public}s」（%{public}s，数据保留）',
            m.name, s.shippedIn);
        }
      } catch (err) {
        failed++;
        hilog.error(0x0000, TAG, '清退「%{public}s」失败: %{public}s',
          s.name, JSON.stringify(err));
      }
    }

    // 有失败的（目录删到一半抛了）就不记旗标 —— 下次冷启重试。
    // 其余情况（不存在、名字对不上、删除成功）都算这一项已经归位。
    if (store !== null && failed === 0) {
      try {
        await store.put(KEY, true);
        await store.flush();
      } catch (err) {
        // 旗标写不进去只是下次多扫一遍，无副作用
        hilog.error(0x0000, TAG, '写清退旗标失败: %{public}s', JSON.stringify(err));
      }
    }
    return removed;
  }
}
