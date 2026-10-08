import { bundleManager } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { BUILD_STAMP, BUILD_COMMIT } from './BuildStamp';

const TAG: string = 'BuildInfo';

/**
 * 这个应用自己是谁、是哪一次构建出来的。
 *
 * ## 两个来源，各管一半
 *
 * **版本号**（`0.1.16`）来自 `bundleManager` —— 这个接口没问题，读得准。
 * 它回答"这是哪个发布版本"。
 *
 * **构建戳**来自 `./BuildStamp`，那是 `tools/build-and-sign.sh` 在编译前
 * 生成的源文件。它回答"这是哪一次构建"。
 *
 * ## 为什么构建戳不能用 BundleInfo.updateTime
 *
 * 2026-10-08 真机实测：它返回 **1796425260**，而当时的真实时间戳是
 * **1791423484** —— 晚了 58 天。**不是单位问题**（单位搞错会差 1000 倍，
 * 而这是差 58 天），是那个值本身不对。SDK 的注释只有一句
 * "Indicates the hap update time"，连单位都没写。
 *
 * 一个读不准、文档又说不清含义的字段，不该拿它当一个"要能对上号"的功能的
 * 依据 —— 对不上号比没有更糟：你会开始怀疑是别的地方错了。
 *
 * ## 开发期为什么需要它
 *
 * 版本号只在发版时变，而一个下午能装十几次。真机上行为不对时，你分不清是
 * "新代码有问题"还是"装的是上一版"—— 两边都是白花时间，而且都会把人引到
 * 错的方向上去查。
 */
export interface BuildInfo {
  versionName: string;
  versionCode: number;
  /** 构建时刻，`YYYY-MM-DD HH:mm`。由构建脚本写入 */
  stamp: string;
  /** 短 commit。工作区脏时带一个 `+` 后缀 */
  commit: string;
}

let cached: BuildInfo | null = null;

/**
 * 读一次，之后走缓存。
 *
 * `getBundleInfoForSelfSync` 有系统调用，而设置页和诊断页都会读它。
 * 版本和构建戳在**一个进程的生命周期里都不会变**（装新版本会重启进程），
 * 所以缓存是安全的。
 */
export function buildInfo(): BuildInfo {
  if (cached !== null) {
    return cached;
  }
  const info: BuildInfo = {
    versionName: '',
    versionCode: 0,
    stamp: BUILD_STAMP,
    commit: BUILD_COMMIT
  };
  try {
    const bundle: bundleManager.BundleInfo = bundleManager.getBundleInfoForSelfSync(
      bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT);
    info.versionName = bundle.versionName;
    info.versionCode = bundle.versionCode;
  } catch (err) {
    // 读不到不该让页面挂掉 —— 版本是辅助信息，不是功能本身
    hilog.warn(0x0000, TAG, '读版本失败: %{public}s',
      JSON.stringify(err as BusinessError));
  }
  cached = info;
  return info;
}
