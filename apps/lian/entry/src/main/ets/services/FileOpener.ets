// ReadOptions 是 kit 的顶层导出，不在 fileIo 命名空间里 —— 写 fs.ReadOptions 会编译不过
import { picker } from '@kit.CoreFileKit';
import { readHead } from './FileAccess';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppFormat } from './AppRegistry';
import { CapsuleImporter, ImportOutcome } from './CapsuleImporter';
import { BentoImporter } from './BentoImporter';
import { HtmlImporter } from './HtmlImporter';

const TAG: string = 'FileOpener';

/**
 * 读文件头判断格式时的字节数。
 *
 * ## 为什么是 16KB 而不是 1KB
 *
 * 原来是 1024，注释还写着"bento 的标记也在开头"—— **那是错的**。
 * 实测 `第三课-汉字笔画与运笔方法.bento.html`：
 *
 *     总大小 1089616 字节
 *     `application/bento+json` 第一次出现在第 3559 字节
 *
 * 也就是说 1KB 的窗口**永远看不到它**，内容嗅探这条路对 bento 是死的。
 * 症状很隐蔽：`.bento.html` 靠扩展名匹配能过，所以平时看不出来；
 * 只有文件名被改过（微信转存、下载器改名）时才会被误判成"不支持的格式"，
 * 而那时用户只会觉得"这个文件奁打不开"，不会想到是嗅探窗口的问题。
 *
 * 标记的位置取决于 `<head>` 有多长（内联样式多就往后推），所以不能按
 * 实测的 3559 卡着来。16KB 覆盖任何正常的 `<head>`，代价可以忽略 ——
 * 一次读 16KB 对比一次解析 1MB 的文档，根本不在一个量级。
 *
 * SQLite 的魔数 `SQLite format 3\0` 确实在前 16 字节，这个窗口绰绰有余。
 */
const SNIFF_BYTES: number = 16 * 1024;

export interface OpenResult {
  ok: boolean;
  appId: string;
  message: string;
}

/**
 * 「打开文件」—— 让用户从手机里挑一个 .capsule 或 .bento.html。
 *
 * 这是导入的**正式入口**。之前只有 filesDir/import/ 和 rawfile/samples/ 两条
 * 来源，前者在真机上根本放不进去（hdc 以 shell 身份运行，能读沙箱但不能写），
 * 所以那个"扫描导入"按钮实际上只对随包示例有效。
 *
 * 系统文件选择器返回的是 URI，**不需要声明任何权限** —— 用户在选择器里挑中
 * 哪个文件，就授予了那个文件的临时读权限。这比申请
 * READ_WRITE_DOWNLOAD_DIRECTORY 之类的宽权限好得多：权限范围就是用户点的那一下。
 */
export class FileOpener {
  private context: common.Context;
  private capsule: CapsuleImporter;
  private bento: BentoImporter;
  private html: HtmlImporter;

  constructor(context: common.Context, capsule: CapsuleImporter,
    bento: BentoImporter, html: HtmlImporter) {
    this.context = context;
    this.capsule = capsule;
    this.bento = bento;
    this.html = html;
  }

  /**
   * 打开选择器并导入用户选中的文件。
   * 用户取消时返回 null —— 调用方据此区分"取消"和"失败"，不要弹错误提示。
   */
  async pickAndOpen(): Promise<OpenResult | null> {
    let uris: string[] = [];
    try {
      const viewPicker: picker.DocumentViewPicker = new picker.DocumentViewPicker(this.context);
      const opts: picker.DocumentSelectOptions = new picker.DocumentSelectOptions();
      opts.maxSelectNumber = 1;
      // 后缀筛选只能做粗筛：`.bento.html` 是复合后缀，选择器未必认，
      // 所以把 `.html` 一起放进来，真正的判定交给 detect()。
      //
      // 注意 `.html` 放进来**只对内容嗅探有意义** —— 它不匹配文件名后缀，
      // 所以 detect() 里走的是"读文件头找标记"那条路。那条路曾经因为
      // SNIFF_BYTES 太小而永远失败（见上面那个常量的注释）。
      opts.fileSuffixFilters = ['.capsule', '.html'];
      uris = await viewPicker.select(opts);
    } catch (err) {
      hilog.error(0x0000, TAG, '选择器失败: %{public}s', JSON.stringify(err));
      return { ok: false, appId: '', message: '打不开文件选择器' };
    }

    if (uris === undefined || uris === null || uris.length === 0) {
      return null;   // 用户取消
    }

    const uri: string = uris[0];
    hilog.info(0x0000, TAG, '用户选择: %{public}s', fileNameOf(uri));
    return this.openUri(uri, '');
  }

  /**
   * 按 URI 导入一个文件。**「＋ 打开文件」和系统分享走的是同一条路。**
   *
   * 拆成公开方法是因为入口不止一个：
   *
   *   · 「＋ 打开文件」→ 用户先进奁，选择器给出 URI
   *   · 系统分享 / 打开方式 → 用户先在文件管理器找到文件，want 里带 URI
   *
   * 两条入口的差别**只在"URI 怎么来的"**，之后的格式判定和分派完全一样。
   * 那部分写两遍就会有一天只改了一边 —— 而"某种文件从某个入口进不来"
   * 是那种要用户报上来才发现的 bug。
   *
   * `nameHint` 为空时从 URI 自己取文件名。
   */
  async openUri(uri: string, nameHint: string): Promise<OpenResult> {
    const name: string = nameHint.length > 0 ? nameHint : fileNameOf(uri);
    const format: AppFormat | null = await this.detect(uri, name);
    if (format === null) {
      return { ok: false, appId: '',
        message: `「${name}」不是奁能打开的格式。支持 .capsule 和 .bento.html` };
    }

    let outcome: ImportOutcome;
    if (format === AppFormat.CAPSULE) {
      outcome = await this.capsule.importFile(uri);
    } else if (format === AppFormat.BENTO) {
      outcome = await this.bento.importFile(uri);
    } else {
      outcome = await this.html.importFile(uri);
    }
    return { ok: outcome.ok, appId: outcome.appId, message: outcome.message };
  }

  /**
   * 判断这是什么文件。
   *
   * 扩展名优先，**内容嗅探兜底** —— 用户从微信／邮件里存下来的文件常被改名或
   * 加上 (1) 之类的后缀，只认扩展名会把这些挡在外面。SQLite 的魔数
   * `SQLite format 3\0` 和 bento 的 `application/bento+json` 标记都足够可靠。
   */
  private async detect(uri: string, name: string): Promise<AppFormat | null> {
    const lower: string = name.toLowerCase();
    if (lower.endsWith('.capsule')) {
      return AppFormat.CAPSULE;
    }
    // **`.bento.html` 必须排在 `.html` 前面。** 它俩都以 .html 结尾，
    // 顺序反了的话 bento 文档会被当成普通 HTML 导入 —— 能打开，但用的是
    // 另一套 manifest 和 appId 规则，之前导入过的文档数据就成了孤儿。
    if (lower.endsWith('.bento.html')) {
      return AppFormat.BENTO;
    }
    // 普通 HTML。**不要求它声明 capsule-api-version** —— 一个不知道容器的
    // 网页在奁里照样能跑（奁就是个浏览器），只是拿不到 window.capsule。
    // 要求先声明等于要求用户先知道这个约定。
    //
    // 但 `.html` 里也可能是一份被下载器改了名的 bento 文档：浏览器/微信
    // 转存常把 `.bento.html` 存成 `.html`，只按扩展名会把它当普通网页导入，
    // 于是没有「更新运行时」菜单。这里先嗅 16KB，看到
    // `application/bento+json` 就按 BENTO 走；普通网页只多读 16KB。
    if (lower.endsWith('.html') || lower.endsWith('.htm')) {
      try {
        const head: string = await this.readHead(uri);
        if (head.indexOf('application/bento+json') >= 0) {
          return AppFormat.BENTO;
        }
      } catch (err) {
        hilog.error(0x0000, TAG, 'HTML 嗅探失败: %{public}s', JSON.stringify(err));
      }
      return AppFormat.HTML;
    }
    try {
      const head: string = await this.readHead(uri);
      if (head.startsWith('SQLite format 3')) {
        return AppFormat.CAPSULE;
      }
      if (head.indexOf('application/bento+json') >= 0) {
        return AppFormat.BENTO;
      }
      // 改了名的 HTML：看到容器标记就认。这条顺带把"只有内容能证明身份"
      // 的情况也覆盖了 —— 下载器改名、微信转存都会走到这儿
      if (head.indexOf('capsule-api-version') >= 0 ||
        head.indexOf('capsule-theme-color') >= 0 || head.indexOf('<html') >= 0) {
        return AppFormat.HTML;
      }
    } catch (err) {
      hilog.error(0x0000, TAG, '嗅探失败: %{public}s', JSON.stringify(err));
    }
    return null;
  }

  private async readHead(uri: string): Promise<string> {
    return readHead(uri, SNIFF_BYTES);
  }
}

/** 从 URI 取文件名用于提示。取不到就返回一个中性说法。 */
function fileNameOf(uri: string): string {
  const clean: string = uri.split('?')[0];
  const slash: number = clean.lastIndexOf('/');
  const name: string = slash >= 0 ? clean.substring(slash + 1) : clean;
  try {
    return decodeURIComponent(name);
  } catch (err) {
    return name.length > 0 ? name : '所选文件';
  }
}
