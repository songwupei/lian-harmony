import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { registerLianScheme } from '../web/LianScheme';
import { LianHost } from '../services/LianHost';
import { Theme } from '../services/Theme';

const TAG: string = 'EntryAbility';

/**
 * 这里挂过两轮临时诊断，都已删：
 *
 * 1. **网络自检**（查"bento 更新失败"）—— 结论是 rcp 正常、`bento.page`
 *    可达，那次失败是瞬时的网络故障。自检本身留在 `pages/DavProbe.ets`。
 * 2. **导出承重假设**（查 `DocumentViewPicker.save()` 要不要用户手势）——
 *    结论是**不要**，从 `onCreate` 直接调都能弹出保存框。这个结论让
 *    "H5 调用 → 过桥 → 弹框"这条链成立，见 `FileExporter` 的类注释。
 *
 * 两次都是**先验假设再写代码**。这个项目里凡是有"某条 API 到底能不能用"
 * 的疑问，装机成本远低于猜错方向后返工的成本。
 */
export default class EntryAbility extends UIAbility {
  onCreate(_want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    // 必须在任何 Web 组件被创建之前 —— customizeSchemes 只对之后创建的
    // Web 组件生效，晚一步 lian:// 就整个不可用。
    registerLianScheme();

    // 配色要尽早应用，晚于 loadContent 会先闪一下默认配色
    Theme.init(this.context).catch((err: BusinessError) => {
      hilog.error(0x0000, TAG, '配色初始化失败: %{public}s', JSON.stringify(err));
    });

    LianHost.get().init(this.context).then(() => {
      hilog.info(0x0000, TAG, '容器就绪');
    }).catch((err: BusinessError) => {
      hilog.error(0x0000, TAG, '容器初始化失败: %{public}s', JSON.stringify(err));
    });
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (err: BusinessError) => {
      if (err.code) {
        hilog.error(0x0000, TAG, '加载首页失败: %{public}s', JSON.stringify(err));
        return;
      }
      hilog.info(0x0000, TAG, '首页已加载');
    });
  }

  onWindowStageDestroy(): void {
    // 退出前把攒着的写操作落盘，否则最后几个操作会随进程一起消失
    LianHost.get().batcher().flush().catch((err: BusinessError) => {
      hilog.error(0x0000, TAG, '退出前 flush 失败: %{public}s', JSON.stringify(err));
    });
  }
}
