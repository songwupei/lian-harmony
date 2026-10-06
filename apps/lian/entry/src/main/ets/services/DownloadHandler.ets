import { webview } from '@kit.ArkWeb';
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { FileExporter, SaveOutcome } from './FileExporter';

const TAG: string = 'DownloadHandler';

/** 给界面报个信。AppRunner 用 toast 显示。 */
export type DownloadNotice = (message: string, ok: boolean) => void;

/**
 * 接管页面发起的下载。
 *
 * ## 为什么必须有这一层
 *
 * 网页里 `<a download>`、`URL.createObjectURL(blob)` 这些**根本不会碰到
 * 我们的桥接** —— ArkWeb 自己就把它们当成下载处理了。不接管的话，用户点了
 * "导出"什么都没发生（或者落到一个他找不到的地方）。这是最后一条导出口。
 *
 * ## 为什么用原生下载器，而不是自己用 rcp 抓
 *
 * `WebDownloadDelegate` 拿到的是 ArkWeb 已经解析好的请求：cookie、referer、
 * 重定向、`blob:` URL 它都能处理。用 rcp 自己抓做不到这些 ——
 * 尤其 `blob:` 的内容**只存在于渲染进程里**，容器侧根本没有地址可抓。
 *
 * 所以流程是：**让原生下载器去下，我们只负责把它下到哪、下完之后交给谁。**
 *
 * ## 又用到了一次"先落暂存"
 *
 *   要存文件 → 得先问用户存哪 → 但问之前最好已经有内容（保存框要显示文件名和大小）
 *
 * 和 `FileExporter` 里是同一个顺序矛盾，解法也一样：先下到容器自己的暂存目录
 * （不需要问任何人），下完再拿现成的文件去问位置。
 *
 * 顺带的好处：下载是异步的、可能很慢，而用户在下载期间不该被一个保存框拦住。
 */
export class DownloadHandler {
  private context: common.Context;
  private exporter: FileExporter;
  /** 用 appId 分目录 —— 两个应用同时下载，同名文件不会互相覆盖。 */
  private appId: string;
  /** guid → 我们给它定的落盘路径。下完要拿它去读文件。 */
  private paths: Map<string, string> = new Map<string, string>();
  /** guid → 要显示给用户的名字。和落盘路径分开：落盘的要唯一，显示的要好看。 */
  private names: Map<string, string> = new Map<string, string>();
  private notify: DownloadNotice = (_m: string, _ok: boolean): void => {};

  constructor(context: common.Context, exporter: FileExporter, appId: string) {
    this.context = context;
    this.exporter = exporter;
    this.appId = appId;
  }

  setNotify(fn: DownloadNotice): void {
    this.notify = fn;
  }

  /**
   * 造一个接好线的 delegate。AppRunner 在 `onControllerAttached` 里
   * `controller.setDownloadDelegate(handler.delegate())` 即可。
   *
   * 每次现造而不是缓存：controller 是每个 AppRunner 一个，delegate 跟着走，
   * 缓存反而要在销毁时记得清。
   */
  delegate(): webview.WebDownloadDelegate {
    const d: webview.WebDownloadDelegate = new webview.WebDownloadDelegate();
    d.onBeforeDownload((item: webview.WebDownloadItem): void => {
      this.before(item);
    });
    d.onDownloadFinish((item: webview.WebDownloadItem): void => {
      this.finish(item);
    });
    d.onDownloadFailed((item: webview.WebDownloadItem): void => {
      this.failed(item);
    });
    return d;
  }

  /**
   * 下载开始。**这里必须调 `start()`**，否则任务就停在这儿了 ——
   * `onBeforeDownload` 是个"要不要下、下到哪"的钩子，不表态等于放弃。
   */
  private before(item: webview.WebDownloadItem): void {
    const guid: string = item.getGuid();
    const shown: string = item.getSuggestedFileName();
    const dir: string = `${this.context.cacheDir}/download/${this.appId}`;
    mkdirs(dir);

    // 落盘名要唯一（同一页连点两次导出会撞），显示名保持原始
    const stamp: string = Date.now().toString(36) + '_' + guid.substring(0, 8);
    const path: string = `${dir}/${stamp}`;
    this.paths.set(guid, path);
    this.names.set(guid, shown.length > 0 ? shown : 'download.bin');

    try {
      item.start(path);
      hilog.info(0x0000, TAG, '下载开始 %{public}s → %{public}s', shown, path);
    } catch (err) {
      this.paths.delete(guid);
      this.names.delete(guid);
      hilog.error(0x0000, TAG, '启动下载失败: %{public}s', describe(err));
      this.notify('下载没能开始', false);
    }
  }

  private finish(item: webview.WebDownloadItem): void {
    const guid: string = item.getGuid();
    const path: string = this.paths.get(guid) ?? '';
    const name: string = this.names.get(guid) ?? 'download.bin';
    this.paths.delete(guid);
    this.names.delete(guid);

    if (path.length === 0) {
      // before 阶段就没起来，已经报过错了
      return;
    }
    this.deliver(path, name);
  }

  private failed(item: webview.WebDownloadItem): void {
    const guid: string = item.getGuid();
    const path: string = this.paths.get(guid) ?? '';
    this.paths.delete(guid);
    this.names.delete(guid);
    if (path.length > 0) {
      removeQuietly(path);
    }
    hilog.error(0x0000, TAG, '下载失败 guid=%{public}s code=%{public}d',
      guid, item.getLastErrorCode());
    this.notify('下载失败', false);
  }

  /**
   * 下完了 —— 现在才去问用户存哪。
   *
   * 把 ask-then-copy 交给 `FileExporter.saveExisting()`：它已经处理了
   * URI 要用 fd 读、取消不算错误、目标写不进去怎么报这些事。这里不重复实现。
   */
  private deliver(path: string, name: string): void {
    this.exporter.saveExisting(name, path)
      .then((r: SaveOutcome) => {
        if (r.saved) {
          this.notify(`已导出「${r.name}」`, true);
        } else {
          // 取消是正常操作，不该和失败用同一种提示
          this.notify('已取消导出', true);
        }
      })
      .catch((err: Object) => {
        hilog.error(0x0000, TAG, '保存下载内容失败: %{public}s', describe(err));
        // saveExisting 失败时自己会清掉源文件；这里只保证一定不残留
        removeQuietly(path);
        this.notify(err instanceof Error ? err.message : '导出失败', false);
      });
  }
}

function mkdirs(dir: string): void {
  try {
    fs.mkdirSync(dir, true);
  } catch (err) {
    // 已存在是正常的，其余情况交给下载器自己去报
  }
}

function removeQuietly(path: string): void {
  try {
    if (fs.accessSync(path)) {
      fs.unlinkSync(path);
    }
  } catch (err) {
    hilog.warn(0x0000, TAG, '残file没删掉 %{public}s: %{public}s', path, describe(err));
  }
}

function describe(err: Object): string {
  if (err instanceof Error) {
    return err.message;
  }
  return JSON.stringify(err);
}
