import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { registerLianScheme } from '../web/LianScheme';
import { LianHost } from '../services/LianHost';
import { Theme } from '../services/Theme';

const TAG: string = 'EntryAbility';

/**
 * 网络诊断曾经临时挂在这里（启动即跑，结果进 hilog）。
 *
 * 那是为了查"bento 更新失败" —— 走界面要长按进探针页再点按钮，而真机在两步
 * 之间被拿起来一次，应用就被切到后台，自检根本没跑成。**依赖"人不去碰手机"
 * 的验证方式本身就是不可靠的**，所以改成启动即跑。
 *
 * 查完了，结论是：rcp 正常、bento.page 可达、`update()` 全路径正确，
 * 那次失败是**瞬时的网络故障**。诊断代码已删 —— 网络自检本身留在
 * `pages/DavProbe.ets` 里（那里是它该待的地方）。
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
