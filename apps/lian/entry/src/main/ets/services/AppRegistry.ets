import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { assertAppId } from '../db/RdbManager';

const TAG: string = 'AppRegistry';

/** 每个应用根目录下的 manifest.json（§9 的 .lian 解包后留下的那份）。 */
const MANIFEST: string = 'manifest.json';

/**
 * 应用的来源格式。首页的徽章直接读它 —— 不靠解析 description 里的自然语言，
 * 那种做法一旦文案调整就会悄悄失效。
 */
export enum AppFormat {
  /** 奁自己的应用（随包或用 .lian 装的） */
  BUILTIN = 'builtin',
  /** 从桌面版 Capsule 的 .capsule 导入 */
  CAPSULE = 'capsule',
  /** 从 Bento 的 .bento.html 导入 */
  BENTO = 'bento',
  /**
   * 普通单文件 HTML。
   *
   * 和上面两种走**完全一样**的渲染路径，区别只在数据：`.capsule` 的存档
   * 在文件里，`.bento.html` 的内容就是数据，而这种**文件里没有数据的位置** ——
   * 运行时存储跟着 appId 落在容器这边。换设备只拷文件的话存档不跟着走。
   *
   * 界面上的徽章要能说清这件事。
   */
  HTML = 'html'
}

export interface AppManifest {
  appId: string;
  name: string;
  version: string;
  entry: string;
  description: string;
  /** 缺失时按 BUILTIN 处理（老的应用目录没有这个字段） */
  format: AppFormat;
  /** 导入时间，ISO 8601。内置应用没有。 */
  importedAt: string;
  /**
   * 应用**本体内容**的指纹（`index.html` 的哈希，见 CodeIdentity.ts）。
   *
   * **判断"这份代码变没变"要用它，不要用 `version`**：版本号是作者声明的，
   * 而且三个导入器写的是常量 `1.0.0`，永远不变。同步曾经只看版本号，
   * 后果是应用第一次上传之后代码再也不会更新。
   *
   * 老的应用目录没有这个字段 → 空串。内置应用也没有（它们不参与本体同步）。
   */
  contentHash: string;
  /**
   * 自升级源（`app.json` 的 `updateUrl`，经 `app_meta.update_url` 带下来）。
   *
   * 空串 = 这个应用不支持「检查更新」，菜单里不会出现那一项。
   * 约定见 STD-002；换了托管地址重打包即可，应用代码不用动。
   */
  updateUrl: string;
  /**
   * 来源：`user` = 用户导入，`sample` = 随包示例，空串 = 老目录。
   *
   * `RetiredSamples` 只清退非 `user` 的旧示例。没有这个字段的话，
   * 用户自己重新导入的同名应用（比如电梯游戏）会被当成 1.0.0 的测试示例
   * 再清一次 —— 那个名单靠一次性旗标才没出事，换机/恢复备份就不保证了。
   */
  origin: string;
}

/** 徽章上显示的文字。 */
export function formatLabel(f: AppFormat): string {
  if (f === AppFormat.CAPSULE) {
    return 'CAPSULE';
  }
  if (f === AppFormat.BENTO) {
    return 'BENTO';
  }
  if (f === AppFormat.HTML) {
    return 'HTML';
  }
  return '应用';
}

/**
 * 徽章下面那句补充说明。
 *
 * 三种格式在**渲染上没有任何区别**，差别全在"数据在哪"。用户看到三个不同的
 * 徽章会想知道区别是什么 —— 与其让他去猜，不如直说。
 */
export function formatNote(f: AppFormat): string {
  if (f === AppFormat.HTML) {
    return '数据不在文件里';
  }
  return '';
}

/** 把 manifest 里的字符串收敛成枚举，认不出的当 BUILTIN。 */
export function parseFormat(v: Object): AppFormat {
  if (v === AppFormat.CAPSULE || v === 'capsule') {
    return AppFormat.CAPSULE;
  }
  if (v === AppFormat.BENTO || v === 'bento') {
    return AppFormat.BENTO;
  }
  if (v === AppFormat.HTML || v === 'html') {
    return AppFormat.HTML;
  }
  return AppFormat.BUILTIN;
}

function versionOfJson(text: string): string | null {
  try {
    const o: Record<string, Object> = JSON.parse(text) as Record<string, Object>;
    const v: Object = o['version'];
    return typeof v === 'string' ? v as string : null;
  } catch (err) {
    return null;
  }
}

/** 版本号比较。按点分段，缺位当 0；只认数字段，遇到非数字就当 0。 */
function compareVersion(a: string, b: string): number {
  const pa: string[] = a.split('.');
  const pb: string[] = b.split('.');
  const n: number = Math.max(pa.length, pb.length);
  for (let i = 0; i < n; i++) {
    const va: number = i < pa.length ? (parseInt(pa[i], 10) || 0) : 0;
    const vb: number = i < pb.length ? (parseInt(pb[i], 10) || 0) : 0;
    if (va !== vb) {
      return va > vb ? 1 : -1;
    }
  }
  return 0;
}

/** 目录里没写 manifest 时的兜底值。 */
function fallbackManifest(appId: string): AppManifest {
  return {
    appId: appId,
    name: appId,
    version: '0.0.0',
    entry: 'index.html',
    description: '',
    format: AppFormat.BUILTIN,
    importedAt: '',
    contentHash: '',
    updateUrl: '',
    origin: ''
  };
}

/**
 * 应用仓库：扫描沙箱里已安装的应用，并在首次运行时把随包的示例铺进去。
 *
 * 目录约定（§7.1）：代码放 `filesDir/apps/{appId}/`，更新应用只动这里。
 * 数据在 databases/ 和 assets/，两者永不随更新删除 —— 这是"代码与数据分离"
 * 这条决策的落点。
 */
export class AppRegistry {
  private context: common.Context;
  private filesDir: string;
  private cache: AppManifest[] | null = null;

  constructor(context: common.Context) {
    this.context = context;
    this.filesDir = context.filesDir;
  }

  private appsDir(): string {
    return `${this.filesDir}/apps`;
  }

  appDirOf(appId: string): string {
    return `${this.appsDir()}/${appId}`;
  }

  /**
   * 把随包的 rawfile/apps/** 铺到 filesDir/apps/**。
   *
   * 只在**目标不存在**或**随包版本更新**时才复制。数据在 databases/ 和
   * assets/ 里，重铺 apps/ 不会碰到它们 —— 这正是"代码与数据分离"那条
   * 决策的兑现点。
   *
   * 版本比较是必须的：没有它的话，改了内置应用重新装机也不会生效
   * （目标已存在就跳过），调试时会得到一个"代码明明改了却没变化"的假象。
   *
   * 1.0.1 起包里**没有**内置应用（唯一的「清单」示例移出随包，见
   * `sample-src/README.md`）—— `rawfile/apps` 不存在时安静返回，那不是错误。
   */
  async seedBuiltins(): Promise<void> {
    const root: string = this.appsDir();
    if (!fs.accessSync(root)) {
      fs.mkdirSync(root, true);
    }
    let top: string[] = [];
    try {
      top = await this.context.resourceManager.getRawFileList('apps');
    } catch (err) {
      // 包里没有 rawfile/apps = 这个包不带内置应用。1.0.1 起这是常态。
      return;
    }
    try {
      for (let i = 0; i < top.length; i++) {
        const appId: string = top[i];
        const dest: string = `${root}/${appId}`;
        if (fs.accessSync(dest)) {
          const installed: string | null = this.readManifestVersion(dest);
          const bundled: string | null = await this.readRawVersion(appId);
          if (installed !== null && bundled !== null && compareVersion(bundled, installed) <= 0) {
            continue;   // 已装的不比随包的旧，保持不动
          }
          hilog.info(0x0000, TAG, '内置应用有更新，重铺: %{public}s (%{public}s → %{public}s)',
            appId, installed, bundled);
        }
        await this.copyRawTree(`apps/${appId}`, dest);
        hilog.info(0x0000, TAG, '内置应用已安装: %{public}s', appId);
      }
    } catch (err) {
      hilog.error(0x0000, TAG, '铺内置应用失败: %{public}s', JSON.stringify(err));
    }
  }

  private readManifestVersion(dir: string): string | null {
    return this.versionOfFile(`${dir}/${MANIFEST}`);
  }

  private async readRawVersion(appId: string): Promise<string | null> {
    try {
      const bytes: Uint8Array = await this.context.resourceManager
        .getRawFileContent(`apps/${appId}/${MANIFEST}`);
      const text: string = new util.TextDecoder().decodeToString(bytes);
      return versionOfJson(text);
    } catch (err) {
      return null;
    }
  }

  private versionOfFile(path: string): string | null {
    try {
      return versionOfJson(fs.readTextSync(path));
    } catch (err) {
      return null;
    }
  }

  /**
   * 递归复制 rawfile 下的一棵子树。
   *
   * getRawFileList 只给名字，不区分文件和目录。这里用"能不能当文件读出来"
   * 来判断 —— 读成功是文件，抛异常就按目录处理再递归。
   */
  private async copyRawTree(relSrc: string, absDest: string): Promise<void> {
    if (!fs.accessSync(absDest)) {
      fs.mkdirSync(absDest, true);
    }
    const names: string[] = await this.context.resourceManager.getRawFileList(relSrc);
    for (let i = 0; i < names.length; i++) {
      const name: string = names[i];
      const childSrc: string = `${relSrc}/${name}`;
      const childDest: string = `${absDest}/${name}`;
      let content: Uint8Array | null = null;
      try {
        content = await this.context.resourceManager.getRawFileContent(childSrc);
      } catch (err) {
        content = null;   // 不是文件 → 当成目录
      }
      if (content !== null) {
        const ab: ArrayBuffer = content.buffer.slice(
          content.byteOffset, content.byteOffset + content.byteLength);
        const f = fs.openSync(childDest,
          fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
        try {
          fs.writeSync(f.fd, ab);
        } finally {
          fs.closeSync(f);
        }
      } else {
        await this.copyRawTree(childSrc, childDest);
      }
    }
  }

  /**
   * 移除一个应用：删掉 `filesDir/apps/{appId}/` 整棵目录树。
   *
   * ## 数据是故意留下的
   *
   * 只删代码，`databases/` 和 `assets/` 里的东西一个都不动 —— 这不是偷懒，
   * 是"代码与数据分离"这条决策的兑现点（§7.1）。把电梯游戏移除再重新导入，
   * 它会从上次的分数接着玩，而不是回到 71。
   *
   * 这也是文档 §13.2 第 6 条的倾向。真要连数据一起清，那是另一个动作，
   * 语义不同、风险也大得多，不该混进同一个按钮。
   */
  remove(appId: string): boolean {
    assertAppId(appId);
    const dir: string = this.appDirOf(appId);
    if (!fs.accessSync(dir)) {
      return false;
    }
    this.removeTree(dir);
    hilog.info(0x0000, TAG, '已移除应用: %{public}s（数据保留）', appId);
    return true;
  }

  /**
   * 递归删目录。
   *
   * `rmdirSync` **不是递归的** —— 遇到非空目录直接抛 13900032
   * （Directory not empty）。所以得自己走到叶子：先删文件，再删空目录。
   */
  private removeTree(path: string): void {
    const names: string[] = fs.listFileSync(path);
    for (let i = 0; i < names.length; i++) {
      const child: string = `${path}/${names[i]}`;
      if (fs.statSync(child).isDirectory()) {
        this.removeTree(child);
      } else {
        fs.unlinkSync(child);
      }
    }
    fs.rmdirSync(path);
  }

  /** 扫描已安装的应用。manifest 读不出来就跳过 —— 半个应用不该出现在列表里。 */
  scan(): AppManifest[] {
    const dir: string = this.appsDir();
    if (!fs.accessSync(dir)) {
      return [];
    }
    const found: AppManifest[] = [];
    const names: string[] = fs.listFileSync(dir);
    for (let i = 0; i < names.length; i++) {
      const appId: string = names[i];
      if (appId.startsWith('_')) {
        continue;   // 下划线开头是容器内部目录（更新中转、备份），不是应用
      }
      const m: AppManifest | null = this.readManifest(appId);
      if (m !== null) {
        found.push(m);
      }
    }
    found.sort((a: AppManifest, b: AppManifest): number => a.name.localeCompare(b.name));
    this.cache = found;
    return found;
  }

  /**
   * 读一个应用的 manifest。**读不到返回 null，这本身不是错误。**
   *
   * ## 为什么"没有这个应用"不该报警告
   *
   * 这个方法被当成"本机装没装这个应用"的**探针**用 —— `SyncEngine` 有四处
   * 拿远端的 appId 直接问它（`appIds()` 的集合是
   * `本机装了的 ∪ 本机有数据的 ∪ 远端有的`）。远端有、本机没装，
   * 是**完全正常**的一种状态，而它在总数里往往占多数。
   *
   * 判据写成"manifest 文件在不在"的话，每次同步都会为每一个"远端有本机没有"
   * 的应用打一条 `缺少 manifest.json，跳过`。真机上实测：6 个本机应用 +
   * 16 个仅远端的，一轮自动同步刷 16 条警告 —— 看起来像"磁盘上有一堆坏掉的
   * 目录"，会把人（**包括我自己**）引去查一个并不存在的问题。
   *
   * ## 正确的判据：目录在不在
   *
   * - **目录都不存在** → 这个应用没装在这台设备上。正常，不响。
   * - **目录在、manifest 不在** → 那才是"半个应用"（写到一半被杀、
   *   文件被外部删掉）。`scan()` 防的就是这个，值得一条警告。
   *
   * 这条判据成立的前提是 `remove()` 删的是**整棵目录**（`removeTree`），
   * 所以"移除过的应用"不会留下空目录来冒充"半个应用"。见 remove() 的注释。
   */
  readManifest(appId: string): AppManifest | null {
    const dir: string = this.appDirOf(appId);
    const path: string = `${dir}/${MANIFEST}`;
    if (!fs.accessSync(path)) {
      // 只有"目录还在、manifest 没了"才算异常 —— 见上面的判据
      if (fs.accessSync(dir)) {
        hilog.warn(0x0000, TAG, '应用目录里没有 manifest.json，跳过: %{public}s',
          appId);
      }
      return null;
    }
    try {
      const raw: string = fs.readTextSync(path);
      const o: Record<string, Object> = JSON.parse(raw) as Record<string, Object>;
      const entry: Object = o['entry'];
      const base: AppManifest = fallbackManifest(appId);
      return {
        appId: appId,
        name: typeof o['name'] === 'string' ? o['name'] as string : base.name,
        version: typeof o['version'] === 'string' ? o['version'] as string : base.version,
        entry: typeof entry === 'string' ? entry as string : base.entry,
        description: typeof o['description'] === 'string' ? o['description'] as string : '',
        format: parseFormat(o['format']),
        importedAt: typeof o['importedAt'] === 'string' ? o['importedAt'] as string : '',
        // 老目录没有这个字段 → 空串，同步那边会退回老判断
        contentHash: typeof o['contentHash'] === 'string' ? o['contentHash'] as string : '',
        // 老应用目录没有这个字段 → 空串，菜单里不出现「检查更新」
        updateUrl: typeof o['updateUrl'] === 'string' ? o['updateUrl'] as string : '',
        // 老目录没有这个字段 → 空串，清退逻辑按旧示例处理
        origin: typeof o['origin'] === 'string' ? o['origin'] as string : ''
      };
    } catch (err) {
      hilog.error(0x0000, TAG, 'manifest 解析失败 %{public}s: %{public}s',
        appId, JSON.stringify(err));
      return null;
    }
  }
}
