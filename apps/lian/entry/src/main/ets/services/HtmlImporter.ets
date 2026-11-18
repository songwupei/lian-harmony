import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppFormat, AppRegistry } from './AppRegistry';
import { ImportOutcome } from './CapsuleImporter';
import { readAllText, explainFsError } from './FileAccess';
import { nowIso } from '../bridge/IdGen';
import { contentHash } from './CodeIdentity';

const TAG: string = 'HtmlImporter';

/** 随包样品里的 HTML 放这儿。和 bento 共用目录。 */
export const RAW_SAMPLE_DIR: string = 'samples';

/**
 * 导入**普通单文件 HTML**。
 *
 * ## 为什么要有这第三种格式
 *
 * 之前奁只认 `.capsule` 和 `.bento.html`，普通 HTML 一律被拒
 * （"不是奁能打开的格式"）。但奁本来就是个浏览器 —— 拒绝一个能正常渲染的
 * HTML 文件没有任何道理，用户从 html-anything 生成一份报告就丢不进来。
 *
 * ## 和另外两种的区别，划在**数据**上而不是渲染上
 *
 * 三种格式走**完全一样**的渲染路径（同一个 `lian://`、同一个垫片、
 * 同一份设计系统）。差别只在文件能不能带走数据：
 *
 *   `.capsule`    数据在文件里（SQLite 的 doc_storage / doc_records），
 *                 换台设备拷过去存档还在
 *   `.bento.html` 数据和排版本来就是一回事（文档内容内嵌在 HTML 里）
 *   普通 `.html`   **文件里没有数据的位置** —— 运行时的存储落在容器这边，
 *                 跟着 appId 走。换设备只拷文件的话，存档不跟着走
 *
 * 最后一条不是缺陷，是这类文件的固有性质。界面上要用不同的徽章说清楚，
 * 让用户知道"这个应用的数据不在文件里"。
 *
 * ## 不收"声明了容器的 HTML"以外的？不 —— 全都收
 *
 * 只认带 `capsule-api-version` 标记的页面看起来更"安全"，但那等于要求
 * 用户先知道这个约定。而一个不知道容器存在的 HTML，在奁里照样能正常跑
 * （它就是个网页），只是拿不到 `window.capsule`。**能跑的东西不该拒绝。**
 */
export class HtmlImporter {
  private context: common.Context;
  private registry: AppRegistry;

  constructor(context: common.Context, registry: AppRegistry) {
    this.context = context;
    this.registry = registry;
  }

  /** 导入随包样品里的普通 HTML。 */
  async importPending(): Promise<ImportOutcome[]> {
    const results: ImportOutcome[] = [];
    try {
      const names: string[] = await this.context.resourceManager
        .getRawFileList(RAW_SAMPLE_DIR);
      for (let i = 0; i < names.length; i++) {
        const n: string = names[i];
        if (!isPlainHtml(n)) {
          continue;
        }
        try {
          const bytes: Uint8Array = await this.context.resourceManager
            .getRawFileContent(`${RAW_SAMPLE_DIR}/${n}`);
          const html: string = new util.TextDecoder().decodeToString(bytes);
          results.push(await this.install(html, n.replace(/\.html?$/i, '')));
        } catch (err) {
          hilog.warn(0x0000, TAG, '读样品失败 %{public}s: %{public}s',
            n, JSON.stringify(err));
        }
      }
    } catch (err) {
      // 没有 samples/ 是常态
      hilog.debug(0x0000, TAG, '没有随包 HTML 样品');
    }
    return results;
  }

  /** 从路径或 URI 导入一个 HTML 文件。 */
  async importFile(path: string): Promise<ImportOutcome> {
    const fileName: string = fileNameOf(path);
    try {
      // 走 readAllText 而不是 fs.readTextSync —— 来源可能是选择器给的 URI
      const html: string = readAllText(path);
      return await this.install(html, fileName.replace(/\.html?$/i, ''));
    } catch (err) {
      hilog.error(0x0000, TAG, '导入失败 %{public}s: %{public}s',
        fileName, JSON.stringify(err));
      return { ok: false, appId: '', name: fileName,
        message: `打不开「${fileName}」：${explainFsError(err)}` };
    }
  }

  /**
   * 装成一个应用。
   *
   * appId 从**标题**派生，和 bento 一样的理由：同一个文件反复导入应该落到
   * 同一个目录，否则每导一次就多一个应用、而且上次的数据成了孤儿。
   * 标题读不到就退回文件名。
   */
  private async install(html: string, fallbackName: string): Promise<ImportOutcome> {
    const title: string = readTitle(html);
    const name: string = title.length > 0 ? title : fallbackName;
    const appId: string = `html.app-${shortHash(name)}`;

    const dir: string = this.registry.appDirOf(appId);
    const isFirst: boolean = !fs.accessSync(`${dir}/manifest.json`);
    if (!fs.accessSync(dir)) {
      fs.mkdirSync(dir, true);
    }
    writeText(`${dir}/index.html`, html);
    writeText(`${dir}/manifest.json`, JSON.stringify({
      appId: appId,
      name: name,
      /*
       * 这个版本号**没有任何信息量**，别拿它判断"代码变没变" ——
       * 它是常量，永远不变。（同步曾经因此永远推不上新代码，
       * 详见 CodeIdentity.ts 开头那段。）
       */
      version: '1.0.0',
      entry: 'index.html',
      // 卡片上徽章已经写了 HTML，这里只补体积
      description: humanSize(html.length),
      format: AppFormat.HTML,
      importedAt: nowIso(),
      // 同步靠它判断"这份代码变没变"
      contentHash: contentHash(html),
      // 用户手动导入的文件，不是随包示例；清退逻辑不能碰
      origin: 'user'
    }, null, 2));

    hilog.info(0x0000, TAG, '%{public}s %{public}s → %{public}s (%{public}d 字节)',
      isFirst ? '已导入' : '已更新', name, appId, html.length);
    return { ok: true, appId: appId, name: name,
      message: `${isFirst ? '已导入' : '已更新'}「${name}」` };
  }
}

/**
 * 是不是一个"普通 HTML"（而不是 bento 文档）。
 *
 * `.bento.html` 也是 `.html` 结尾，所以这里必须排掉它 —— 两个导入器
 * 都认 `.html` 的话，谁先跑谁赢，而结果是随机的。
 */
export function isPlainHtml(name: string): boolean {
  const lower: string = name.toLowerCase();
  if (!lower.endsWith('.html') && !lower.endsWith('.htm')) {
    return false;
  }
  return !lower.endsWith('.bento.html');
}

/**
 * 读 `<title>`。
 *
 * 和 bento 那边相反：**普通 HTML 的 `<title>` 就是标题**，可以直接用。
 * （bento 文档里 `<title>` 是个占位值，真正的标题在文档数据里 ——
 * 所以在那个文件里不能这么读。）
 */
function readTitle(html: string): string {
  const m: RegExpMatchArray | null = html.match(/<title[^>]*>([\s\S]{0,200}?)<\/title>/i);
  if (m === null || m.length < 2) {
    return '';
  }
  return m[1].replace(/\s+/g, ' ').trim();
}

/** 从路径或 URI 取文件名。 */
function fileNameOf(pathOrUri: string): string {
  const clean: string = pathOrUri.split('?')[0];
  const slash: number = Math.max(clean.lastIndexOf('/'), clean.lastIndexOf('\\'));
  const name: string = slash >= 0 ? clean.substring(slash + 1) : clean;
  try {
    return decodeURIComponent(name);
  } catch (err) {
    return name;
  }
}

/** djb2，取 8 位十六进制。和另外两个导入器同一套。 */
function shortHash(s: string): string {
  let h: number = 5381;
  for (let i = 0; i < s.length; i++) {
    h = ((h * 33) ^ s.charCodeAt(i)) >>> 0;
  }
  return h.toString(16).padStart(8, '0');
}

function humanSize(bytes: number): string {
  if (bytes < 1024) {
    return `${bytes} B`;
  }
  if (bytes < 1024 * 1024) {
    return `${Math.round(bytes / 1024)} KB`;
  }
  return `${(bytes / 1048576).toFixed(1)} MB`;
}

function writeText(path: string, text: string): void {
  const f = fs.openSync(path, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(f.fd, text);
  } finally {
    fs.closeSync(f);
  }
}
