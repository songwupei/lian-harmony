import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { downloadText, DavError } from 'lianSync';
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
  /** 读随包运行时要用 resourceManager */
  private context: common.Context;
  /** 这一轮用的是线上还是随包；只用于消息 */
  private source: string = 'network';

  constructor(registry: AppRegistry, context: common.Context) {
    this.registry = registry;
    this.context = context;
  }

  /** 更新某个 bento 应用的运行时。 */
  async update(appId: string): Promise<UpdateResult> {
    const path: string = `${this.registry.appDirOf(appId)}/index.html`;
    this.source = 'network';
    hilog.info(0x0000, TAG, '开始更新 %{public}s', appId);

    if (!fs.accessSync(path)) {
      return this.fail('找不到文档文件');
    }

    let html: string = '';
    try {
      html = fs.readTextSync(path);
    } catch (err) {
      return this.fail(`读文档失败：${describe(err)}`);
    }

    const myDoc: string = extractBlock(html, 'bento-doc');
    const myRt: string = extractBlock(html, 'bento-rt');
    const myCss: string = extractBlock(html, 'bento-rt-css');
    hilog.info(0x0000, TAG, '本文件块: doc=%{public}d rt=%{public}d css=%{public}d',
      myDoc.length, myRt.length, myCss.length);
    if (myDoc.length === 0 || myRt.length === 0) {
      return this.fail('这个文件不像 bento 文档，没有做任何改动');
    }

    // ---- 下载最新运行时 ----
    let latest: string = '';
    try {
      latest = await this.download();
    } catch (err) {
      // 下载失败最常见的原因是网络或 rcp —— 把原始错误也带上，
      // 因为 describe() 只给一句话，排查时不够
      return this.fail(`下载失败：${describe(err)}`, err);
    }
    hilog.info(0x0000, TAG, '下载完成 %{public}d 字符', latest.length);

    const newRt: string = extractBlock(latest, 'bento-rt');
    const newCss: string = extractBlock(latest, 'bento-rt-css');
    hilog.info(0x0000, TAG, '远端块: rt=%{public}d css=%{public}d',
      newRt.length, newCss.length);
    if (newRt.length === 0) {
      return this.fail('下载到的不是一份 bento 应用，已放弃（没动你的文件）');
    }
    if (!isSafeBlock(newRt) || (newCss.length > 0 && !isSafeBlock(newCss))) {
      return this.fail('下载内容的格式不对，已放弃（没动你的文件）');
    }

    const before: number = attrLen(myRt);
    const after: number = attrLen(newRt);
    if (before > 0 && before === after && myCss.length > 0 && newCss.length > 0 &&
      attrLen(myCss) === attrLen(newCss)) {
      return { ok: true, changed: false,
        message: this.source === 'bundled' ? '随包运行时已经是最新的' : '运行时已经是最新的' };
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
        return this.fail('替换失败，已放弃（没动你的文件）');
      }
      out = out.substring(0, at) + jobs[i][1] + out.substring(at + jobs[i][0].length);
    }

    // ---- 写完之前先验产物 ----
    // 这在纸上看是多余的（我们就是拼了个字符串），但"把别人的二进制数据
    // 嵌进 HTML"这件事没有类型系统兜底，值得花几行确认结果还成立
    /*
     * 不要用 countOf(out, 'id="bento-rt"') 数原始字符串：文档脚本/JSON 里
     * 完全可能出现这个字符串（测试文档里就有一份待写入的新 HTML），会被
     * 误判成"结构不对"。用 extractBlock 取第一个真实块来比对。
     */
    if (extractBlock(out, 'bento-doc') !== myDoc) {
      return this.fail('校验没过：文档数据丢了，已放弃');
    }
    if (extractBlock(out, 'bento-rt') !== newRt) {
      return this.fail('校验没过：新运行时没写进去，已放弃');
    }
    if (myCss.length > 0 && newCss.length > 0 &&
      extractBlock(out, 'bento-rt-css') !== newCss) {
      return this.fail('校验没过：新运行时 CSS 没写进去，已放弃');
    }

    try {
      this.writeText(path, out);
    } catch (err) {
      return this.fail(`写回失败：${describe(err)}`, err);
    }

    hilog.info(0x0000, TAG, '运行时已更新 %{public}s: %{public}d → %{public}d',
      appId, before, after);
    const sourceHint: string = this.source === 'bundled' ? '，用的是随包运行时' : '';
    return { ok: true, changed: true,
      message: `运行时已更新（${before} → ${after}）${sourceHint}，文档内容没动` };
  }

  /**
   * 用 Bento 文档自己下载的运行时块原地替换当前文档。
   *
   * 这是给「文档内更新」垫片用的：Bento 自己下载完整 .bento.html 后，垫片
   * 从里面抽出 #bento-rt / #bento-rt-css，交给这里写回当前文件。文档数据
   * (#bento-doc) 仍然原样保留。
   *
   * 和 update() 的区别：不联网、不比对线上版本；新运行时块是调用方给的。
   */
  async applyRuntime(appId: string, newRt: string, newCss: string): Promise<UpdateResult> {
    const path: string = `${this.registry.appDirOf(appId)}/index.html`;
    if (!fs.accessSync(path)) {
      return this.fail('找不到文档文件');
    }

    let html: string = '';
    try {
      html = fs.readTextSync(path);
    } catch (err) {
      return this.fail(`读文档失败：${describe(err)}`);
    }

    const myDoc: string = extractBlock(html, 'bento-doc');
    const myRt: string = extractBlock(html, 'bento-rt');
    const myCss: string = extractBlock(html, 'bento-rt-css');
    if (myDoc.length === 0 || myRt.length === 0) {
      return this.fail('这个文件不像 bento 文档，没有做任何改动');
    }
    if (newRt.length === 0 || newRt.indexOf('id="bento-rt"') < 0) {
      return this.fail('新运行时块缺失，已放弃');
    }
    if (!isSafeBlock(newRt)) {
      return this.fail('新运行时格式不对，已放弃');
    }
    if (newCss.length > 0 && !isSafeBlock(newCss)) {
      return this.fail('新运行时 CSS 格式不对，已放弃');
    }

    const before: number = attrLen(myRt);
    const after: number = attrLen(newRt);
    if (before > 0 && before === after && myCss.length > 0 && newCss.length > 0 &&
      attrLen(myCss) === attrLen(newCss)) {
      return { ok: true, changed: false, message: '运行时已经是最新的' };
    }

    let out: string = html;
    const jobs: string[][] = [];
    if (myCss.length > 0 && newCss.length > 0) {
      jobs.push([myCss, newCss]);
    }
    jobs.push([myRt, newRt]);
    for (let i = 0; i < jobs.length; i++) {
      const at: number = out.indexOf(jobs[i][0]);
      if (at < 0) {
        return this.fail('替换失败，已放弃（没动你的文件）');
      }
      out = out.substring(0, at) + jobs[i][1] + out.substring(at + jobs[i][0].length);
    }

    /*
     * 不要用 countOf(out, 'id="bento-rt"') 数原始字符串：文档脚本/JSON 里
     * 完全可能出现这个字符串（测试文档里就有一份待写入的新 HTML），会被
     * 误判成"结构不对"。用 extractBlock 取第一个真实块来比对。
     */
    if (extractBlock(out, 'bento-doc') !== myDoc) {
      return this.fail('校验没过：文档数据丢了，已放弃');
    }
    if (extractBlock(out, 'bento-rt') !== newRt) {
      return this.fail('校验没过：新运行时没写进去，已放弃');
    }
    if (myCss.length > 0 && newCss.length > 0 &&
      extractBlock(out, 'bento-rt-css') !== newCss) {
      return this.fail('校验没过：新运行时 CSS 没写进去，已放弃');
    }

    try {
      this.writeText(path, out);
    } catch (err) {
      return this.fail(`写回失败：${describe(err)}`, err);
    }

    hilog.info(0x0000, TAG, '文档内更新已应用 %{public}s: %{public}d → %{public}d',
      appId, before, after);
    return { ok: true, changed: true,
      message: `运行时已更新（${before} → ${after}），文档内容没动` };
  }

  /**
   * 下载最新运行时，**连接层失败时重试**。
   *
   * ## 为什么必须重试
   *
   * 真机上撞到过：更新报"连不上 bento.page"，日志里 connectMs 整整用完 10 秒
   * 才失败。当时以为是 rcp 或权限的问题，查了一圈 —— 结果手动再跑一次
   * 立刻就好了，1.5 秒下完 696KB。**那次是瞬时的网络故障**（手机在热点上，
   * 那会儿正好没路由）。
   *
   * 这类失败（TCP 都建不起来、429 限流、5xx）的共同点是**等一会儿就好**，
   * 为一次抖动让用户重新点一遍不值得。而且用户看到的是一句"下载失败"，
   * 他不知道再点一次就行 —— 他会以为这功能坏了。
   *
   * ## 只重试该重试的
   *
   * 判据用 `DavError.retryable`（0 / 429 / 5xx），不是无差别重试：
   * 401、404 重试三遍只是让用户多等几秒，还会把真正的问题盖住。
   *
   * 间隔递增（0 / 800 / 2500ms）—— 网络刚切换时立刻重试大概率还是失败。
   */
  private async download(): Promise<string> {
    const DELAYS: number[] = [0, 800, 2500];
    let lastError: Error = new Error('下载失败');

    for (let i = 0; i < DELAYS.length; i++) {
      if (DELAYS[i] > 0) {
        await sleep(DELAYS[i]);
      }
      try {
        return await downloadText(RELEASE_URL);
      } catch (err) {
        lastError = err instanceof Error ? (err as Error) : new Error(describe(err as Object));
        const retryable: boolean = err instanceof DavError && err.retryable;
        const isLast: boolean = i === DELAYS.length - 1;
        hilog.warn(0x0000, TAG, '下载第 %{public}d 次失败（%{public}s）: %{public}s',
          i + 1, retryable ? '可重试' : '不可重试', describe(err as Object));
        if (!retryable) {
          break;
        }
        if (isLast) {
          break;
        }
      }
    }

    /*
     * 线上拿不到时的兜底：HAP 里随包带了一份已知可用的 Bento_Slides.bento.html。
     * 它可能不是最新版，但至少能完成一次"只换运行时、不碰文档"的升级；
     * 下次联网时还会再试着走线上。
     *
     * 这不是缓存 —— 它只读不写，也不会覆盖用户文档。
     */
    try {
      const bytes: Uint8Array = this.context.resourceManager
        .getRawFileContentSync('bento/Bento_Slides.bento.html');
      const text: string = new util.TextDecoder().decodeToString(bytes);
      this.source = 'bundled';
      hilog.warn(0x0000, TAG, '线上运行时不可用，改用随包运行时（%{public}d 字符）',
        text.length);
      return text;
    } catch (fallbackErr) {
      hilog.error(0x0000, TAG, '随包运行时也读不到: %{public}s',
        describe(fallbackErr as Object));
      throw lastError;
    }
  }

  /**
   * 所有失败路径都走这里。
   *
   * 之前失败是静默 return 的，出问题时日志里什么都看不到 —— 等于只能靠用户
   * 描述现象反推。失败必须留痕，而且要带上原始错误对象。
   */
  private fail(message: string, err?: Object): UpdateResult {
    hilog.error(0x0000, TAG, '更新失败: %{public}s%{public}s',
      message, err !== undefined ? ` | ${describe(err)}` : '');
    return { ok: false, changed: false, message: message };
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

  /**
   * 写回文档 —— **先写临时文件再改名**。
   *
   * ## 为什么不能直接写原文件
   *
   * 原来是用 `TRUNC` 打开原文件直接写。这在正常情况下没问题，但写到一半
   * 进程被杀、或磁盘满了，**用户的文档就变成半截**了 —— 而这是一份可能有
   * 几万个字的内容，不是缓存，丢了就没了。
   *
   * `rename` 在同一个文件系统内是原子的：要么还是那份完整的旧文件，
   * 要么是完整的新文件，**不存在中间态**。
   *
   * `fsync` 不能省。rename 只保证目录项切换是原子的，不保证数据已经落盘 ——
   * 少了这一步，改名之后、数据真正写下去之前掉电，换来的是一个**空文件**，
   * 比截断还糟。
   */
  private writeText(path: string, text: string): void {
    const tmp: string = `${path}.tmp`;
    const f = fs.openSync(tmp, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(f.fd, text);
      fs.fsyncSync(f.fd);
    } finally {
      fs.closeSync(f);
    }
    fs.renameSync(tmp, path);
  }
}

/** setTimeout 的 Promise 版。ArkTS 没有现成的。 */
function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(() => {
      resolve();
    }, ms);
  });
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
