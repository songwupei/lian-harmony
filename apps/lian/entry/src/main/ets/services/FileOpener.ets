// ReadOptions 是 kit 的顶层导出，不在 fileIo 命名空间里 —— 写 fs.ReadOptions 会编译不过
import { picker, fileIo as fs, ReadOptions } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppFormat } from './AppRegistry';
import { CapsuleImporter, ImportOutcome } from './CapsuleImporter';
import { BentoImporter } from './BentoImporter';

const TAG: string = 'FileOpener';

/** 读文件头判断格式时的字节数。SQLite 的魔数在前 16 字节，bento 的标记也在开头。 */
const SNIFF_BYTES: number = 1024;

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

  constructor(context: common.Context, capsule: CapsuleImporter, bento: BentoImporter) {
    this.context = context;
    this.capsule = capsule;
    this.bento = bento;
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
      // 后缀筛选只能做粗筛：.bento.html 是复合后缀，选择器未必认，
      // 所以把 .html 也放进来，真正的判定交给下面的内容嗅探。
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
    const name: string = fileNameOf(uri);
    hilog.info(0x0000, TAG, '用户选择: %{public}s', name);

    const format: AppFormat | null = await this.detect(uri, name);
    if (format === null) {
      return { ok: false, appId: '',
        message: `「${name}」不是奁能打开的格式。支持 .capsule 和 .bento.html` };
    }

    const outcome: ImportOutcome = format === AppFormat.CAPSULE
      ? await this.capsule.importFile(uri)
      : await this.bento.importFile(uri);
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
    if (lower.endsWith('.bento.html')) {
      return AppFormat.BENTO;
    }
    try {
      const head: string = await this.readHead(uri);
      if (head.startsWith('SQLite format 3')) {
        return AppFormat.CAPSULE;
      }
      if (head.indexOf('application/bento+json') >= 0) {
        return AppFormat.BENTO;
      }
    } catch (err) {
      hilog.error(0x0000, TAG, '嗅探失败: %{public}s', JSON.stringify(err));
    }
    return null;
  }

  private async readHead(uri: string): Promise<string> {
    const file = fs.openSync(uri, fs.OpenMode.READ_ONLY);
    try {
      const buf: ArrayBuffer = new ArrayBuffer(SNIFF_BYTES);
      const readOpts: ReadOptions = { offset: 0, length: SNIFF_BYTES };
      const read: number = fs.readSync(file.fd, buf, readOpts);
      const bytes: Uint8Array = new Uint8Array(buf, 0, read);
      return new util.TextDecoder().decodeToString(bytes);
    } finally {
      fs.closeSync(file);
    }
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
