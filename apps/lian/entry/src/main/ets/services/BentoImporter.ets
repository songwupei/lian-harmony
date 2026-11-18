import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppFormat, AppRegistry } from './AppRegistry';
import { ImportOutcome } from './CapsuleImporter';
import { nowIso } from '../bridge/IdGen';
import { explainFsError, readAllText } from './FileAccess';
import { contentHash } from './CodeIdentity';

/** 从路径或 URI 取文件名。两者都可能带 query，先剥掉。 */
function fileNameOf(pathOrUri: string): string {
  const clean: string = pathOrUri.split('?')[0];
  const slash: number = clean.lastIndexOf('/');
  const name: string = slash >= 0 ? clean.substring(slash + 1) : clean;
  try {
    return decodeURIComponent(name);
  } catch (err) {
    return name.length > 0 ? name : '未命名文档';
  }
}

/** 人类可读的体积，卡片上的状态行用。 */
function humanSize(bytes: number): string {
  if (bytes >= 1024 * 1024) {
    return `${(bytes / 1048576).toFixed(1)} MB`;
  }
  return `${Math.round(bytes / 1024)} KB`;
}

const TAG: string = 'BentoImporter';

/** 用户放文件的地方，和 .capsule 共用。 */
export const IMPORT_DIR: string = 'import';

/** 随包示例目录，和 .capsule 共用。 */
export const RAW_SAMPLE_DIR: string = 'samples';

/** `.bento.html` 的后缀。用双后缀是为了不和普通 .html 混。 */
const BENTO_SUFFIX: string = '.bento.html';

function endsWithBento(name: string): boolean {
  return name.toLowerCase().endsWith(BENTO_SUFFIX);
}

/** djb2，与 CapsuleImporter 用同一套（同名的应用会得到同一个 id）。 */
function shortHash(s: string): string {
  let h: number = 5381;
  for (let i = 0; i < s.length; i++) {
    h = ((h * 33) ^ s.charCodeAt(i)) >>> 0;
  }
  return h.toString(16).padStart(8, '0');
}

/**
 * 导入 `.bento.html`（Bento 文档格式）。
 *
 * ## 为什么几乎不用做什么
 *
 * `.bento.html` 是**完全自包含**的单文件 HTML：一个
 * `<script type="application/bento+json">` 装着文档数据，两个
 * `type="bento/deflate-b86"` 装着压缩过的运行时和样式。实测它：
 *   · 没有任何 CSP
 *   · 不引用任何外部资源（http、//、绝对路径一个都没有）
 *   · 一次都不用 localStorage / sessionStorage
 *   · 不发 fetch / XHR
 *
 * 所以它不需要任何"容器适配"—— 它本来就是一个能独立跑的浏览器文档。
 * 奁要做的事情只有一件：**把它作为应用装进去**，然后靠已有的 lian://
 * 服务链把它加载起来。
 *
 * 这和 `.capsule` 形成对照：那个是"应用 + 数据"两层（app_ui + doc_storage），
 * 所以导入时要拆开、要把数据搬进 localStorage 镜像。bento 没有数据层可拆，
 * 一个文件就是一个完整的文档。
 *
 * ## 这个决定意味着什么
 *
 * `ARCHITECTURE.md` 里把 `.bento.html` 划给"简"（文档应用）。那仍然成立 ——
 * 简 应该提供的是**编辑**能力（改文档、重新打包）。但**阅读**不需要专门的
 * 应用：奁本身就能把它渲染出来。两条路不冲突。
 */
export class BentoImporter {
  private context: common.Context;
  private registry: AppRegistry;

  constructor(context: common.Context, registry: AppRegistry) {
    this.context = context;
    this.registry = registry;
  }

  /** 导入所有待处理的 .bento.html：先是用户放进 import/ 的，再是随包的。 */
  async importPending(): Promise<ImportOutcome[]> {
    const results: ImportOutcome[] = [];
    const dir: string = `${this.context.filesDir}/${IMPORT_DIR}`;
    if (fs.accessSync(dir)) {
      const names: string[] = fs.listFileSync(dir);
      for (let i = 0; i < names.length; i++) {
        if (endsWithBento(names[i])) {
          results.push(await this.importFile(`${dir}/${names[i]}`));
        }
      }
    }
    results.push(...(await this.importBundledSamples()));
    return results;
  }

  private async importBundledSamples(): Promise<ImportOutcome[]> {
    const results: ImportOutcome[] = [];
    try {
      const names: string[] = await this.context.resourceManager
        .getRawFileList(RAW_SAMPLE_DIR);
      for (let i = 0; i < names.length; i++) {
        if (!endsWithBento(names[i])) {
          continue;
        }
        try {
          const bytes: Uint8Array = await this.context.resourceManager
            .getRawFileContent(`${RAW_SAMPLE_DIR}/${names[i]}`);
          results.push(await this.install(
            new util.TextDecoder().decodeToString(bytes),
            names[i], `随包示例 ${names[i]}`));
        } catch (err) {
          hilog.error(0x0000, TAG, '读随包示例失败 %{public}s: %{public}s',
            names[i], JSON.stringify(err));
        }
      }
    } catch (err) {
      // 没有 samples/ 目录是常态
      hilog.debug(0x0000, TAG, '没有随包示例: %{public}s', JSON.stringify(err));
    }
    return results;
  }

  async importFile(path: string): Promise<ImportOutcome> {
    const fileName: string = fileNameOf(path);
    try {
      // 走 readAllText 而不是 fs.readTextSync —— 来源可能是系统选择器给的
      // URI（file://docs/...），直接用吃路径的接口会报 13900002 ENOENT
      const html: string = readAllText(path);
      return await this.install(html, fileName, fileName);
    } catch (err) {
      hilog.error(0x0000, TAG, '导入失败 %{public}s: %{public}s',
        fileName, JSON.stringify(err));
      return { ok: false, appId: '', name: fileName,
        message: `打不开「${fileName}」：${explainFsError(err)}` };
    }
  }

  /** 从 HTML 文本装成一个应用。 */
  private async install(html: string, fileName: string,
    sourceLabel: string): Promise<ImportOutcome> {
    const fallbackName: string = fileName.replace(/\.bento\.html$/i, '');
    const title: string = readTitle(html);
    const name: string = title.length > 0 ? title : fallbackName;
    const appId: string = `bento.app-${shortHash(name)}`;

    const dir: string = this.registry.appDirOf(appId);
    const isFirstImport: boolean = !fs.accessSync(`${dir}/manifest.json`);
    if (!fs.accessSync(dir)) {
      fs.mkdirSync(dir, true);
    }
    this.writeText(`${dir}/index.html`, html);
    this.writeText(`${dir}/manifest.json`, JSON.stringify({
      appId: appId,
      name: name,
      // bento 文档里没有版本号字段，每次导入都当作最新 —— 文档是内容不是代码。
      // 这个常量**不要拿去判断代码变没变**（判断用 contentHash）
      version: '1.0.0',
      entry: 'index.html',
      // 卡片上徽章已经说明是 bento 了，这里只补体积，不重复格式名
      description: humanSize(html.length),
      format: AppFormat.BENTO,
      importedAt: nowIso(),
      contentHash: contentHash(html),
      // 用户手动导入的文件，不是随包示例；清退逻辑不能碰
      origin: 'user'
    }, null, 2));

    hilog.info(0x0000, TAG, '%{public}s %{public}s → %{public}s (%{public}d 字节)',
      isFirstImport ? '已导入' : '已更新', sourceLabel, appId, html.length);
    return { ok: true, appId: appId, name: name,
      message: `${isFirstImport ? '已导入' : '已更新'}文档「${name}」` };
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
 * 取文档的显示名。
 *
 * **不能读 `<title>`** —— bento-slides 生成器把它固定写成 `bento/slides`，
 * 是个占位值，读出来所有文档都叫同一个名字。真正的标题在文档数据里：
 *
 *   {"format":...,"version":...,"title":"认识田字格 · 一年级上册…", ...}
 *
 * 只解析开头那一小段而不是整个 JSON：文档数据可能有几百 KB（含全部幻灯片
 * 和资源），为了一个标题把它全 parse 一遍不值得。顶层字段排在最前面，
 * 取前 4KB 做正则就够。
 */
function readTitle(html: string): string {
  const marker: string = 'id="bento-doc"';
  const at: number = html.indexOf(marker);
  if (at >= 0) {
    const gt: number = html.indexOf('>', at);
    if (gt >= 0) {
      const head: string = html.substring(gt + 1, gt + 4096);
      const m: RegExpMatchArray | null =
        head.match(/"title"\s*:\s*"((?:[^"\\]|\\.)*)"/);
      if (m !== null && m.length > 1) {
        const t: string = unescapeJson(m[1]).trim();
        if (t.length > 0) {
          return t;
        }
      }
    }
  }
  // 退路：<title>，但它多半是 bento/slides 这种占位值，交给调用方用文件名兜底
  const open: number = html.toLowerCase().indexOf('<title>');
  if (open >= 0) {
    const close: number = html.indexOf('</title>', open);
    if (close > open) {
      const t: string = html.substring(open + '<title>'.length, close).trim();
      if (t.length > 0 && t !== 'bento/slides') {
        return t;
      }
    }
  }
  return '';
}

/** 把 JSON 字符串字面量里的转义还原。 */
function unescapeJson(s: string): string {
  let out: string = '';
  for (let i = 0; i < s.length; i++) {
    const c: string = s.charAt(i);
    if (c !== '\\' || i + 1 >= s.length) {
      out += c;
      continue;
    }
    const n: string = s.charAt(++i);
    if (n === 'n') {
      out += '\n';
    } else if (n === 't') {
      out += '\t';
    } else if (n === 'r') {
      out += '\r';
    } else if (n === 'u' && i + 4 < s.length) {
      const hex: string = s.substring(i + 1, i + 5);
      const code: number = parseInt(hex, 16);
      if (!isNaN(code)) {
        out += String.fromCharCode(code);
        i += 4;
      }
    } else {
      out += n;   // \" \\ \/ 等直接取原字符
    }
  }
  return out;
}
