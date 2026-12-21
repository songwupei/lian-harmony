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
 * 应用**没声明** viewport 时补这一条。
 *
 * ## 为什么这条在宽屏上是必需的
 *
 * 没有 viewport meta 的话，ArkWeb 会按一个默认的布局宽度排版，然后把整页
 * 缩放进窗口 —— 在手机上看不出来（差别很小），在平板上就是"内容缩在左边
 * 一条，右边全是留白"。宽屏上"应用吃满画布"这件事，前提是页面自己知道
 * 画布有多宽。
 *
 * 只补**缺的**：应用自己声明过就一个字都不动。判断见 hasViewport。
 */
const VIEWPORT_TAG: string =
  '<meta name="viewport" content="width=device-width, initial-scale=1">';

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

/** 应用声明的品牌色。 */
export const THEME_COLOR_META: string = 'capsule-theme-color';

/**
 * 读应用声明的主题色，读不到返回空串。
 *
 * ## 这是宿主**必须**做的一件事
 *
 * 设计系统里主色是 `--primary: var(--primary-seed)`，而 `--primary-seed`
 * 的默认值是薄荷绿 `#34d399`。应用要换自己的品牌色，只能声明这个 meta，
 * **由宿主读出来覆盖** —— 它自己改不了：设计系统在它前面加载，
 * 它写 `--primary-seed` 也改不动已经算好的 `var(--primary)`。
 *
 * 容器不读的话，所有应用都长成同一个绿色。电梯游戏声明的 `#f59e0b`、
 * Capsule Notes 声明的 `#8b5cf6` 全部被忽略 —— 而应用侧完全无从察觉，
 * 因为它们的 CSS 语法没错、值也对，只是没人去读那个 meta。
 *
 * ## 只接受纯色值
 *
 * 这个字符串是从**应用文件里读来的**，会被拼进一段 `<style>`。
 * 宽松匹配等于给应用一个 CSS 注入点（`content="</style><script>..."`）。
 * 所以只认 `#rgb` / `#rrggbb` / `#rrggbbaa` 这种形状，别的当没写。
 */
export function readThemeColor(html: string): string {
  const re: RegExp = new RegExp(
    `<meta[^>]*\\bname\\s*=\\s*["']?${THEME_COLOR_META}["']?[^>]*>`, 'i');
  const tag: RegExpMatchArray | null = html.match(re);
  if (tag === null) {
    return '';
  }
  const m: RegExpMatchArray | null =
    tag[0].match(/content\s*=\s*["']?\s*(#[0-9a-fA-F]{3,8})/);
  return m !== null && m.length > 1 ? m[1] : '';
}

/** 容器当前支持的 API 版本。 */
export const SUPPORTED_API_VERSION: number = 1;

/**
 * 页面自己声明过 viewport 没有。写法与 readThemeColor 对齐（同一条正则套路）。
 *
 * 两处刻意的选择：
 *
 * 1. **先把注释抠掉**。`<!-- <meta name="viewport" ...> -->` 这种被注释掉的
 *    声明会被下面的正则当成"已经有 viewport 了"，于是真正的注入被跳过 ——
 *    而页面上什么都没变，极难查。readThemeColor 有同样的洞，但它读错了只是
 *    颜色不对，这里读错了是整页的缩放都不对。
 *
 * 2. **不匹配 content 里的 `width=device-width`**。只声明了
 *    `initial-scale=1` 或 `user-scalable=no` 的页面**也是**"有 viewport"，
 *    再加一条就是两条 —— 两条 viewport 的行为是未定义的。
 *
 * `<meta[^>]*\bname` 也吃 `content` 写在 `name` 前面那种顺序（`[^>]*` 会把它
 * 吞掉），而且跨不过 `>`，所以前面有一条 `<meta charset>` 不会误判。
 */
export function hasViewport(html: string): boolean {
  const live: string = html.replace(/<!--[\s\S]*?-->/g, '');
  const re: RegExp = new RegExp(
    `<meta[^>]*\\bname\\s*=\\s*["']?viewport["']?[^>]*>`, 'i');
  return live.match(re) !== null;
}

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

/** 只把 ASCII 大写转小写，保持字符串长度与下标不变。 */
function asciiLower(s: string): string {
  let out: string = '';
  for (let i = 0; i < s.length; i++) {
    const code: number = s.charCodeAt(i);
    out += (code >= 65 && code <= 90) ? String.fromCharCode(code + 32) : s.charAt(i);
  }
  return out;
}

function isTagNameChar(c: string): boolean {
  return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c === '-' || c === ':' || c === '_';
}

function readTagNameEnd(lower: string, from: number): number {
  let i: number = from;
  while (i < lower.length && isTagNameChar(lower.charAt(i))) {
    i++;
  }
  return i;
}

/** 找开始标签的 `>`，跳过引号里的属性值（属性值里可以合法出现 `>`）。 */
function findTagEnd(html: string, from: number): number {
  let quote: string = '';
  for (let i = from; i < html.length; i++) {
    const c: string = html.charAt(i);
    if (quote.length > 0) {
      if (c === quote) quote = '';
    } else if (c === '"' || c === '\'') {
      quote = c;
    } else if (c === '>') {
      return i;
    }
  }
  return -1;
}

/** 内容是 raw text / RCDATA 的元素：里面的 `<` 不是标签，不能当结构解析。 */
function isRawTextTag(name: string): boolean {
  return name === 'script' || name === 'style' || name === 'title' ||
    name === 'textarea' || name === 'xmp' || name === 'iframe' ||
    name === 'noembed' || name === 'noframes';
}

function isHtmlSpace(c: string): boolean {
  return c === ' ' || c === '\t' || c === '\n' || c === '\r' || c === '\f';
}

function findRawTextEnd(lower: string, name: string, from: number): number {
  const needle: string = '</' + name;
  let pos: number = from;
  while (pos < lower.length) {
    const at: number = lower.indexOf(needle, pos);
    if (at < 0) return -1;
    const after: number = at + needle.length;
    if (after >= lower.length) return at;
    const c: string = lower.charAt(after);
    if (c === '>' || c === '/' || isHtmlSpace(c)) return at;
    pos = after;
  }
  return -1;
}

/**
 * 找文档里真正的闭合 head 标签位置。
 *
 * 不能直接 lastIndexOf('</head>')：应用脚本字符串里完全可能写着这个字面量
 * （例如应用自己拼导出 HTML 的模板），那样注入的 <style> 会落进 <script>，
 * 把整段脚本撕成语法错误，页面只剩空壳。这里按 HTML 词法跳过注释和 raw
 * text 元素，只认文档结构里的第一个闭合 head 标签。
 */
function findHeadEnd(html: string): number {
  const lower: string = asciiLower(html);
  let i: number = 0;
  while (i < lower.length) {
    const lt: number = lower.indexOf('<', i);
    if (lt < 0) return -1;
    if (lower.startsWith('<!--', lt)) {
      const endComment: number = lower.indexOf('-->', lt + 4);
      if (endComment < 0) return -1;
      i = endComment + 3;
      continue;
    }
    if (lt + 1 >= lower.length) return -1;
    const next: string = lower.charAt(lt + 1);
    if (next === '!' || next === '?') {
      const gt: number = lower.indexOf('>', lt + 2);
      if (gt < 0) return -1;
      i = gt + 1;
      continue;
    }
    if (next === '/') {
      const nameEnd: number = readTagNameEnd(lower, lt + 2);
      const name: string = lower.substring(lt + 2, nameEnd);
      if (name === 'head') return lt;
      const gt: number = findTagEnd(html, nameEnd);
      if (gt < 0) return -1;
      i = gt + 1;
      continue;
    }
    if (!(next >= 'a' && next <= 'z')) {
      i = lt + 1;
      continue;
    }
    const nameEnd: number = readTagNameEnd(lower, lt + 1);
    const name: string = lower.substring(lt + 1, nameEnd);
    const gt: number = findTagEnd(html, nameEnd);
    if (gt < 0) return -1;
    if (isRawTextTag(name)) {
      const closeAt: number = findRawTextEnd(lower, name, gt + 1);
      if (closeAt < 0) return -1;
      i = closeAt;
      continue;
    }
    i = gt + 1;
  }
  return -1;
}

/**
 * 插到 `</head>` 之前。
 *
 * 主题色覆盖必须走这个位置而不是 insertAfterHead：`<head>` 里先加载了
 * 设计系统（`<link rel="stylesheet" href="/v1/design-system.css">`），
 * 而 CSS 里同优先级的声明**后出现的赢**。插在 head 开头的话，
 * `--primary-seed` 会被设计系统里的默认值盖回去，白写。
 */
function insertBeforeHeadEnd(html: string, tag: string): string {
  const at: number = findHeadEnd(html);
  if (at < 0) {
    // 没有 head：接在最后。CSS 后出现仍然赢，行为反而更稳。
    return html + '\n' + tag;
  }
  return html.substring(0, at) + tag + '\n' + html.substring(at);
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
  /*
   * viewport 先补，而且**两条出口都要** —— 下面"版本太高"那条提示本身
   * 也得按设备宽度排版，否则在平板上它自己就缩成左边一小条。
   */
  const viewport: string = hasViewport(html) ? '' : `${VIEWPORT_TAG}\n`;

  const declared: number = readApiVersion(html);
  if (declared > SUPPORTED_API_VERSION) {
    const tip: string =
      `<script>document.addEventListener('DOMContentLoaded',function(){` +
      `document.body.innerHTML='<div style="padding:2rem;font:14px/1.6 system-ui">` +
      `这个应用需要奁 v${declared}，当前版本只支持 v${SUPPORTED_API_VERSION}，请先更新奁。` +
      `</div>';});</script>`;
    return insertAfterHead(html, `${viewport}${tip}`);
  }
  const seed: string = seedScript(escapeForInlineScript(lsJson));
  // 种子在前、垫片在后 —— 顺序不能反。
  // viewport 是同一次插入里的第一条 <meta>，不影响那两个 <script> 的相对次序。
  // 这里用 insertAfterHead（插进 head 开头）而**不是** insertBeforeHeadEnd ——
  // 后者是为了让主题色排到 design-system.css 之后才存在的，viewport 没有这个
  // 次序要求，借用它会白搭上那层耦合。
  let out: string = insertAfterHead(html, `${viewport}${seed}\n${SHIM_TAG}`);

  // 主题色覆盖：必须在设计系统之后，否则会被默认的薄荷绿盖回去
  const color: string = readThemeColor(out);
  if (color.length > 0) {
    out = insertBeforeHeadEnd(out, `<style>:root{--primary-seed:${color};}</style>`);
  }
  return out;
}
