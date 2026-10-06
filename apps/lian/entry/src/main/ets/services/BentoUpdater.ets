import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { downloadText } from 'lian-sync';
import { AppRegistry } from './AppRegistry';

const TAG: string = 'BentoUpdater';

/** bento 的官方发布地址。每份 .bento.html 都内嵌运行时，所以要更新的是它。 */
const RELEASE_URL: string = 'https://bento.page/releases/slides/Bento_Slides.bento.html';

export interface UpdateResult {
  ok: boolean;
  /** 运行时是否真的变了。没变不算失败 */
  changed: boolean;
  message: string;
}

/**
 * 更新 bento 文档内嵌的运行时，保留文档内容。
 *
 * ## 为什么由容器做，而不是让 bento 自己保存
 *
 * bento 的自动更新流程是「点击 → 异步下载 → 弹保存框」。浏览器规定
 * `showSaveFilePicker` 必须在**真实用户手势**里调用，中间那个 await 把手势
 * 消耗掉了，于是报：
 *
 *     Fail to execute showSaveFilePicker on window,
 *     must be handling a user gesture to show a file picker
 *
 * ArkWeb **没有** File System Access API 的接管点（只有 onDownloadStart 和
 * onFileSelectorShow），所以这个限制从容器外面解决不了。
 *
 * 但换个角度：根本不需要 bento 来保存。升级这件事只涉及**换一个块**——
 *
 *     bento-rt       648067 → 650079   换运行时
 *     bento-rt-css   26923  → 26923    不变
 *     bento-doc      399193 字符       文档内容原样不动
 *
 * 容器自己下载 + 拼接 + 写回，不经过文件选择器、不需要用户手势，
 * **而且文档内容天然保留 —— 因为它压根没被碰过。**
 *
 * 拼接逻辑先在 Node 上验证过（`tools/upgrade-bento.mjs`），这里是把同一套
 * 搬进来。两处如果只改一处就会不一致，所以逻辑保持一一对应。
 */
export class BentoUpdater {
  private registry: AppRegistry;

  constructor(registry: AppRegistry) {
    this.registry = registry;
  }

  /** 更新某个 bento 应用的运行时。 */
  async update(appId: string): Promise<UpdateResult> {
    const path: string = `${this.registry.appDirOf(appId)}/index.html`;
    if (!fs.accessSync(path)) {
      return { ok: false, changed: false, message: '找不到文档文件' };
    }

    let html: string = '';
    try {
      html = fs.readTextSync(path);
    } catch (err) {
      return { ok: false, changed: false, message: `读文档失败：${describe(err)}` };
    }

    const myDoc: string = extractBlock(html, 'bento-doc');
    const myRt: string = extractBlock(html, 'bento-rt');
    const myCss: string = extractBlock(html, 'bento-rt-css');
    if (myDoc.length === 0 || myRt.length === 0) {
      return { ok: false, changed: false, message: '这个文件不像 bento 文档，没有做任何改动' };
    }

    // ---- 下载最新运行时 ----
    let latest: string = '';
    try {
      latest = await downloadText(RELEASE_URL);
    } catch (err) {
      return { ok: false, changed: false, message: describe(err) };
    }

    const newRt: string = extractBlock(latest, 'bento-rt');
    const newCss: string = extractBlock(latest, 'bento-rt-css');
    if (newRt.length === 0) {
      return { ok: false, changed: false,
        message: '下载到的不是一份 bento 应用，已放弃（没动你的文件）' };
    }
    if (!isSafeBlock(newRt) || (newCss.length > 0 && !isSafeBlock(newCss))) {
      return { ok: false, changed: false,
        message: '下载内容的格式不对，已放弃（没动你的文件）' };
    }

    const before: number = attrLen(myRt);
    const after: number = attrLen(newRt);
    if (before > 0 && before === after && myCss.length > 0 && newCss.length > 0 &&
      attrLen(myCss) === attrLen(newCss)) {
      return { ok: true, changed: false, message: '运行时已经是最新的' };
    }

    // ---- 从后往前替换，避免前面的替换让后面的索引失效 ----
    let out: string = html;
    const jobs: string[][] = [];
    if (myCss.length > 0 && newCss.length > 0) {
      jobs.push([myCss, newCss]);
    }
    jobs.push([myRt, newRt]);
    for (let i = 0; i < jobs.length; i++) {
      const at: number = out.indexOf(jobs[i][0]);
      if (at < 0) {
        return { ok: false, changed: false, message: '替换失败，已放弃（没动你的文件）' };
      }
      out = out.substring(0, at) + jobs[i][1] + out.substring(at + jobs[i][0].length);
    }

    // ---- 写完之前先验产物 ----
    // 这在纸上看是多余的（我们就是拼了个字符串），但"把别人的二进制数据
    // 嵌进 HTML"这件事没有类型系统兜底，值得花几行确认结果还成立
    if (out.indexOf(myDoc) < 0) {
      return { ok: false, changed: false, message: '校验没过：文档数据丢了，已放弃' };
    }
    if (countOf(out, 'id="bento-rt"') !== 1 || countOf(out, 'id="bento-doc"') !== 1) {
      return { ok: false, changed: false, message: '校验没过：结构不对，已放弃' };
    }

    try {
      this.writeText(path, out);
    } catch (err) {
      return { ok: false, changed: false, message: `写回失败：${describe(err)}` };
    }

    hilog.info(0x0000, TAG, '运行时已更新 %{public}s: %{public}d → %{public}d',
      appId, before, after);
    return { ok: true, changed: true,
      message: `运行时已更新（${before} → ${after}），文档内容没动` };
  }

  /** 当前文档内嵌的运行时版本号（其实是压缩后的字节数，用来判断变没变）。 */
  runtimeSize(appId: string): number {
    const path: string = `${this.registry.appDirOf(appId)}/index.html`;
    if (!fs.accessSync(path)) {
      return 0;
    }
    try {
      return attrLen(extractBlock(fs.readTextSync(path), 'bento-rt'));
    } catch (err) {
      return 0;
    }
  }

  private writeText(path: string, text: string): void {
    const f = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, text);
    } finally {
      fs.closeSync(f);
    }
  }
}

/**
 * 提取一个 `<script id="...">` 块（含标签）。
 *
 * id 不一定紧跟 `<script`：文档块是
 * `<script type="application/bento+json" id="bento-doc">`，属性顺序不固定。
 */
function extractBlock(html: string, id: string): string {
  const re: RegExp = new RegExp(`<script\\b[^>]*\\bid="${id}"[^>]*>`, 'i');
  const m: RegExpMatchArray | null = html.match(re);
  if (m === null || m.index === undefined) {
    return '';
  }
  const start: number = m.index;
  const close: number = html.indexOf('</script>', start);
  if (close < 0) {
    return '';
  }
  return html.substring(start, close + '</script>'.length);
}

/**
 * 块里不能出现 `</script`。
 *
 * b86 的字符集里没有 `<`，所以理论上不会。但这是把外部数据原样嵌进 HTML，
 * 猜错就是整页崩 —— 显式验一次，不靠"应该不会"。
 */
function isSafeBlock(block: string): boolean {
  const body: string = block.substring(block.indexOf('>') + 1,
    block.lastIndexOf('</script>'));
  return body.indexOf('</script') < 0;
}

/** 读 data-len 属性。读不到返回 0。 */
function attrLen(block: string): number {
  const m: RegExpMatchArray | null = block.match(/data-len="(\d+)"/);
  return m !== null && m.length > 1 ? (parseInt(m[1], 10) || 0) : 0;
}

function countOf(hay: string, needle: string): number {
  let n: number = 0;
  let at: number = hay.indexOf(needle);
  while (at >= 0) {
    n++;
    at = hay.indexOf(needle, at + needle.length);
  }
  return n;
}

function describe(err: Object): string {
  if (err instanceof Error) {
    return err.message;
  }
  return JSON.stringify(err);
}
