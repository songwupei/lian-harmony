/**
 * 把垫片脚本注入应用入口 HTML。
 *
 * 为什么在"读文件"这一步注入，而不是用 controller.runJavaScript：
 * 应用的业务脚本是内联在 index.html 里的，页面一开始解析就会执行。而
 * onPageBegin / onPageEnd 触发的时机不保证早于内联脚本 —— 用错时机的话
 * 应用第一行 `await window.capsule.collection(...)` 拿到的就是 undefined。
 *
 * 在响应体里插 <script src> 是唯一能保证"垫片先执行"的位置：浏览器解析到
 * 这一行时会阻塞等待脚本加载完，之后才轮到应用自己的脚本。
 *
 * 对应偏离文档 §12.2（那里写的是 onPageEnd → registerJavaScriptProxy，
 * 后者要 refresh() 才对页面可见，等于永远晚一步）。
 */

const SHIM_TAG: string = '<script src="/v1/capsule-shim.js"></script>';

/**
 * localStorage 的影子副本要**在垫片之前**注入。
 *
 * 垫片会把 window.localStorage 换成走容器的实现，而应用的第一行脚本可能在
 * 垫片执行完的同一轮就调用 localStorage.getItem()。种子数据必须是同步可得的
 * 字面量，不能等桥接的异步回调 —— 否则应用会先读到空的 localStorage，
 * 拿默认值渲染甚至写回去，把真实数据覆盖掉。
 *
 * 所以这里把内容直接拼成一段内联脚本插到最前面。内容是 JSON 文本，
 * `</script>` 的转义见 escapeForInlineScript。
 */
function seedScript(lsJson: string): string {
  return `<script>window.__capsuleLSSeed=${lsJson};</script>`;
}

/**
 * 内联脚本里的 `</script>` 会提前结束标签 —— 应用存的数据里完全可能含这个串
 * （比如存了一段 HTML）。拆成 `<\/script>` 是 JS 字符串里等价、但不会被
 * 解析器认成结束标签的写法。
 */
function escapeForInlineScript(json: string): string {
  return json.replace(/<\/script/gi, '<\\/script');
}

/** 应用可声明的最低 API 版本，容器据此决定行为（§2.1 的约束之一）。 */
export const API_VERSION_META: string = 'capsule-api-version';

/** 容器当前支持的 API 版本。 */
export const SUPPORTED_API_VERSION: number = 1;

/**
 * 读应用声明的 capsule-api-version。读不到按 1 处理（文档里 1 是第一个版本）。
 */
export function readApiVersion(html: string): number {
  const probe: string = `name="${API_VERSION_META}"`;
  const at: number = html.indexOf(probe);
  if (at < 0) {
    return SUPPORTED_API_VERSION;
  }
  const close: number = html.indexOf('>', at);
  const seg: string = close < 0 ? html.substring(at) : html.substring(at, close);
  const m: RegExpMatchArray | null = seg.match(/content\s*=\s*["']?(\d+)/);
  if (m === null || m.length < 2) {
    return SUPPORTED_API_VERSION;
  }
  const v: number = parseInt(m[1], 10);
  return isNaN(v) ? SUPPORTED_API_VERSION : v;
}

function insertAfterHead(html: string, tag: string): string {
  const lower: string = html.toLowerCase();
  // <head> 可能带属性，先找 <head
  const headAt: number = lower.indexOf('<head');
  if (headAt >= 0) {
    const gt: number = html.indexOf('>', headAt);
    if (gt >= 0) {
      const at: number = gt + 1;
      return html.substring(0, at) + '\n' + tag + html.substring(at);
    }
  }
  // 没有 head：插到最前面，浏览器会自动提升到 head
  return tag + '\n' + html;
}

/**
 * 注入垫片（可选带上 localStorage 的种子）。
 *
 * 版本高于容器支持的上限时不注入，并返回一段提示脚本 —— 让应用看到明确的
 * "需要更新奁"而不是莫名其妙的 undefined。
 *
 * @param lsJson localStorage 的影子副本，JSON 对象文本。传 '{}' 表示没有。
 */
export function injectShim(html: string, lsJson: string): string {
  const declared: number = readApiVersion(html);
  if (declared > SUPPORTED_API_VERSION) {
    const tip: string =
      `<script>document.addEventListener('DOMContentLoaded',function(){` +
      `document.body.innerHTML='<div style="padding:2rem;font:14px/1.6 system-ui">` +
      `这个应用需要奁 v${declared}，当前版本只支持 v${SUPPORTED_API_VERSION}，请先更新奁。` +
      `</div>';});</script>`;
    return insertAfterHead(html, tip);
  }
  const seed: string = seedScript(escapeForInlineScript(lsJson));
  // 种子在前、垫片在后 —— 顺序不能反
  return insertAfterHead(html, `${seed}\n${SHIM_TAG}`);
}
