import { router } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { AppManifest } from '../services/AppRegistry';
import { LianHost } from '../services/LianHost';
import { ImportOutcome } from '../services/CapsuleImporter';

const TAG: string = 'Index';

/**
 * 奁的首页：列出已安装的应用。
 *
 * 沙箱里的数据是异步就绪的（RDB 初始化 + 首次运行铺内置应用），所以这里
 * 用轮询等待而不是一次性读取 —— 首帧就 scan 只会拿到空列表。
 */
@Entry
@Component
struct Index {
  @State apps: AppManifest[] = [];
  @State loading: boolean = true;
  @State importStatus: string = '';

  /**
   * 两种格式都扫一遍。
   *
   * 拆成一个 async 方法而不是在 then 里嵌套：ArkTS 对箭头函数的返回类型
   * 推断很严格（arkts-no-implicit-return-types），链式 then 里再返回 Promise
   * 会直接编译不过。
   */
  private async importAll(): Promise<ImportOutcome[]> {
    const capsules: ImportOutcome[] = await LianHost.get().capsuleImporter().importPending();
    const bentos: ImportOutcome[] = await LianHost.get().bentoImporter().importPending();
    const all: ImportOutcome[] = [];
    for (let i = 0; i < capsules.length; i++) {
      all.push(capsules[i]);
    }
    for (let i = 0; i < bentos.length; i++) {
      all.push(bentos[i]);
    }
    return all;
  }

  /** 扫描并导入待处理的 .capsule 与 .bento.html，完事刷新列表。 */
  private runImport(): void {
    this.importStatus = '正在导入…';
    this.importAll().then((outcomes: ImportOutcome[]) => {
      if (outcomes.length === 0) {
        this.importStatus = '没有找到 .capsule 或 .bento.html 文件';
        return;
      }
      const lines: string[] = [];
      for (let i = 0; i < outcomes.length; i++) {
        lines.push(outcomes[i].ok ? `✓ ${outcomes[i].message}` : `✗ ${outcomes[i].message}`);
      }
      this.importStatus = lines.join('\n');
      this.refresh();
    }).catch((err: BusinessError) => {
      this.importStatus = `导入出错：${err.message}`;
    });
  }

  aboutToAppear(): void {
    this.waitForHost(0);
  }

  private waitForHost(attempt: number): void {
    const host: LianHost = LianHost.get();
    if (host.isReady()) {
      this.refresh();
      return;
    }
    if (attempt > 50) {          // ≈5 秒还没就绪，放弃并提示
      this.loading = false;
      return;
    }
    setTimeout(() => {
      this.waitForHost(attempt + 1);
    }, 100);
  }

  private refresh(): void {
    try {
      this.apps = LianHost.get().registry().scan();
    } catch (err) {
      hilog.error(0x0000, TAG, '扫描应用失败: %{public}s', JSON.stringify(err));
      this.apps = [];
    }
    this.loading = false;
  }

  build() {
    Column() {
      Row() {
        Text('奁')
          .fontSize(28)
          .fontWeight(FontWeight.Bold)
        Blank()
        Text(`${this.apps.length} 个应用`)
          .fontSize(13)
          .fontColor('#8A8A8E')
      }
      .width('100%')
      .padding({ left: 20, right: 20, top: 20, bottom: 4 })

      // 导入入口。.capsule 放在 filesDir/import/ 下，启动时会自动导入；
      // 这个按钮是给"不想重开应用"的场合用的。
      Row() {
        Text(this.importStatus.length > 0 ? this.importStatus : '把 .capsule 放进 import/ 目录可导入')
          .fontSize(12)
          .fontColor(this.importStatus.length > 0 ? '#2F6FEB' : '#A1A1A6')
          .layoutWeight(1)
        Text('扫描导入')
          .fontSize(13)
          .fontColor('#2F6FEB')
          .padding({ left: 12, right: 12, top: 6, bottom: 6 })
          .onClick(() => {
            this.runImport();
          })
      }
      .width('100%')
      .padding({ left: 20, right: 20, bottom: 12 })

      if (this.loading) {
        Column() {
          LoadingProgress().width(48).height(48)
          Text('正在准备…').fontSize(13).fontColor('#8A8A8E').margin({ top: 12 })
        }
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else if (this.apps.length === 0) {
        Column() {
          Text('还没有应用').fontSize(15).fontColor('#8A8A8E')
          Text('把 .lian 装进 filesDir/apps/ 后回到这里')
            .fontSize(12).fontColor('#B0B0B5').margin({ top: 8 })
        }
        .layoutWeight(1)
        .justifyContent(FlexAlign.Center)
      } else {
        List({ space: 10 }) {
          ForEach(this.apps, (app: AppManifest) => {
            ListItem() {
              Row() {
                Column() {
                  Text(app.name).fontSize(16).fontWeight(FontWeight.Medium)
                  Text(`${app.appId} · v${app.version}`)
                    .fontSize(12).fontColor('#8A8A8E').margin({ top: 4 })
                  if (app.description.length > 0) {
                    Text(app.description)
                      .fontSize(12).fontColor('#B0B0B5').margin({ top: 2 })
                  }
                }
                .alignItems(HorizontalAlign.Start)
                .layoutWeight(1)

                Text('›').fontSize(22).fontColor('#C7C7CC')
              }
              .width('100%')
              .padding(16)
              .backgroundColor('#FFFFFF')
              .borderRadius(12)
            }
            .onClick(() => {
              router.pushUrl({
                url: 'pages/AppRunner',
                params: { appId: app.appId, name: app.name }
              }).catch((err: BusinessError) => {
                hilog.error(0x0000, TAG, '打开应用失败: %{public}s', JSON.stringify(err));
              });
            })
          }, (app: AppManifest) => app.appId)
        }
        .layoutWeight(1)
        .width('100%')
        .padding({ left: 16, right: 16 })
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor('#F5F5F7')
  }
}
