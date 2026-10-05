import { webview } from '@kit.ArkWeb';
import { hilog } from '@kit.PerformanceAnalysisKit';

const TAG: string = 'LianScheme';

/**
 * 容器为 H5 提供的私有 scheme。
 *
 * 为什么不用 file://（偏离 ARCHITECTURE.md §3.1）：
 *  1. `/v1/design-system.css` 这类根绝对路径在 file:// 下会解析到文件系统根，必然 404
 *  2. file:// + fileAccess(true) 时，应用能用 ../../assets/{别的appId}/ 读到别人的文件
 *  3. assets.getUrl() 返回的 file:// URL 能不能被 <img> 加载不确定
 * 换成自定义 scheme 后，容器是唯一的资源出口，上面三条同时解决。
 */
export const LIAN_SCHEME: string = 'lian';

/** 资产保留 host。appId 是反向域名（带点），不会与它撞名。 */
export const HOST_ASSET: string = 'asset';

/** 平台内置资源的虚拟目录前缀，映射到 rawfile/v1/。 */
export const V1_PREFIX: string = '/v1/';

let registered: boolean = false;

/**
 * 注册 lian:// scheme。
 *
 * 必须在任何 Web 组件初始化之前调用 —— 放在 EntryAbility.onCreate 里。
 * customizeSchemes 是 WebviewController 的静态方法，全局生效。
 *
 * isStandard: true 是关键：让 lian:// 走 RFC 1738 的 URL 规范化 + 同源策略，
 * 这样 `/v1/x.css`、`assets/y.png` 这类相对/绝对路径才能正确解析成
 * `lian://{appId}/v1/x.css`。不加这个标志，相对路径会解析失败。
 */
export function registerLianScheme(): void {
  if (registered) {
    return;
  }
  const schemes: webview.WebCustomScheme[] = [
    {
      schemeName: LIAN_SCHEME,
      // 应用之间不需要跨域请求（§6.4 的 peer 走桥接，不走网络），关掉更安全
      isSupportCORS: false,
      isSupportFetch: false,
      isStandard: true,
      // 当作安全上下文处理，避免被当成不安全来源限制部分 Web API
      isSecure: true,
      // 只有 lian:// 的内容能引用 lian:// 的内容
      isDisplayIsolated: true,
      isCodeCacheSupported: true
    }
  ];
  try {
    webview.WebviewController.customizeSchemes(schemes);
    registered = true;
    hilog.info(0x0000, TAG, 'customizeSchemes 成功: %{public}s://', LIAN_SCHEME);
  } catch (err) {
    // 注册失败不致命，但自定义 scheme 一定不可用，页面会加载失败。
    // 这里只记录，让上层看到明确的错误原因而不是白屏。
    hilog.error(0x0000, TAG, 'customizeSchemes 失败: %{public}s',
      JSON.stringify(err));
  }
}

/** 组装某个应用入口页的 URL。 */
export function appEntryUrl(appId: string, entry: string): string {
  return `${LIAN_SCHEME}://${appId}/${entry}`;
}

/** 组装某个资产的 URL，供 H5 的 <img src> 直接用。 */
export function assetUrl(assetId: string): string {
  return `${LIAN_SCHEME}://${HOST_ASSET}/${assetId}`;
}
