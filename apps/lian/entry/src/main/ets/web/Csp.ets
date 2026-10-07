/**
 * 给应用页面生成内容安全策略。
 *
 * ## 为什么容器必须做这件事
 *
 * `.capsule` 应用是**单文件 HTML** —— 它把业务代码内联在页面里，所以
 * `script-src` 必须放开 `'unsafe-inline'` 和 `'unsafe-eval'`。放开了这两条，
 * 脚本层面就没有任何隔离可言了。
 *
 * 于是剩下的隔离手段只有两个：进程沙箱（`lian://` 已经把应用关在自己的
 * 目录里）和 **CSP**。CSP 是唯一能限制"这个页面能连到哪、能嵌什么"的东西。
 *
 * ## 权限在这里落地 —— 它是执行机制，不是记录
 *
 * `network` 权限不给，`connect-src` 就是 `'none'`。应用在**浏览器层面**
 * 发不出请求 —— 不是"约定你别联网然后相信它"，是 `fetch` 真的会失败。
 *
 * 这是整套权限模型里唯一有约束力的部分。授权界面上那个开关之所以有意义，
 * 就是因为关掉它真的会断网。
 *
 * ## 无条件生效的那几条
 *
 * 这三条和应用声明什么无关，永远加上：
 *
 *   object-src  'none'  —— 禁止 <object>/<embed> 加载插件内容
 *   base-uri    'none'  —— 禁止 <base> 改写相对路径的基准
 *   frame-ancestors 'none' —— 禁止被别的页面嵌（lian:// 本就嵌不了，
 *                             这条是补上"万一将来换了 scheme"的洞）
 *
 * `base-uri` 尤其重要：应用如果能插一个 `<base href="lian://别的应用/">`，
 * 页面上所有相对路径的请求就都跑到别的应用那儿去了。
 *
 * 这几条和真版 Capsule 挖出来的那份 CSP 是对齐的。
 */
export class Csp {
  /**
   * 拼一份策略。
   *
   * @param granted 已授予的权限集合（`Permissions.grantedSync()`）。
   */
  static build(granted: Set<string>): string {
    const net: boolean = granted.has('network');
    const parts: string[] = [
      // 页面自己和我们自己的资源。lian: 是容器的 scheme —— 应用引用的
      // 资产（assets.getUrl()）走的就是它
      `default-src 'self' lian:`,

      // 资产大多是图片/音视频，data: 和 blob: 都要给 —— 应用常用
      // canvas.toBlob() 和 dataURL 做即时预览
      `img-src 'self' lian: data: blob:`,
      `media-src 'self' lian: data: blob:`,
      `font-src 'self' lian: data:`,

      // 内联样式必须放开：单文件应用的样式全在 <style> 里。
      // 样式没有"能读数据"的能力，这一条的代价比 script-src 小得多
      `style-src 'self' 'unsafe-inline'`,

      // **这是整个 CSP 里最弱的一环，也是没办法的一环。**
      // 应用的业务代码就是内联脚本，两条都得放开。
      // 真正拦住恶意行为的是 connect-src 和文件系统隔离，不是这条。
      `script-src 'self' 'unsafe-inline' 'unsafe-eval'`,

      net
        ? `connect-src 'self' lian: https: http: wss: ws:`
        : `connect-src 'none'`,

      `object-src 'none'`,
      `base-uri 'none'`,
      `frame-ancestors 'none'`,
      `form-action 'self' lian:`
    ];
    return parts.join('; ');
  }
}
