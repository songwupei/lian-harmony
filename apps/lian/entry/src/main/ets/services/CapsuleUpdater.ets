import { fileIo as fs } from '@kit.CoreFileKit';
import { common } from '@kit.AbilityKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { downloadText, downloadBytes, DavError, WebDavBackend } from 'lianSync';
import { AppRegistry, AppManifest } from './AppRegistry';
import { CapsuleImporter, ImportOutcome } from './CapsuleImporter';
import { SyncConfig, DavConfig } from './sync/SyncConfig';

const TAG: string = 'CapsuleUpdater';

/** 下载下来的胶囊先落在这里，交给导入器之后立刻删。 */
const STAGE_DIR: string = 'update-stage';

/**
 * 更新清单（`manifest.json`）。字段全可选 —— 缺什么由 update() 逐项报，
 * 不要用一个「看起来完整」的默认值把缺失遮掉。
 *
 * 约定见 STD-002。和 `capsules` 仓库里每个应用目录的那份是同一个文件。
 */
interface UpdateManifest {
  version?: string;
  file?: string;
  sha256?: string;
}

export interface CapsuleUpdateResult {
  ok: boolean;
  changed: boolean;
  message: string;
}

/**
 * 胶囊应用的自升级。
 *
 * ## 和 BentoUpdater 的区别
 *
 * bento 是「文档 + 运行时」混在一个文件里，更新时必须抽块、拼接、再验文档没丢。
 * 胶囊不是：**代码在文件里，数据在容器里**（`doc_storage` / `doc_records`）。
 * 所以这里整份换掉就行 —— `CapsuleImporter.importFile()` 本来就是「只换代码、
 * 保留用户数据」的语义，和用户手动重新导入走的是同一条路。
 *
 * ## 顺序
 *
 * 先下载、先校验、**最后才碰应用目录**。任何一步失败都停在原地，
 * 用户的旧版本必须还能打开 —— 这是这套东西唯一不能妥协的一条。
 */
export class CapsuleUpdater {
  private registry: AppRegistry;
  private importer: CapsuleImporter;
  private context: common.Context;

  constructor(registry: AppRegistry, importer: CapsuleImporter, context: common.Context) {
    this.registry = registry;
    this.importer = importer;
    this.context = context;
  }

  /** 检查并安装更新。`appId` 对应的应用必须声明过 `updateUrl`。 */
  async update(appId: string): Promise<CapsuleUpdateResult> {
    const app: AppManifest | null = this.registry.readManifest(appId);
    if (app === null) {
      return this.fail('找不到这个应用');
    }
    if (app.updateUrl.length === 0) {
      return this.fail('这个应用没有声明更新地址');
    }
    const base: string = trimTrailingSlash(app.updateUrl.trim());
    const useDav: boolean = base.startsWith('dav://');
    let davBackend: WebDavBackend | null = null;
    let davPath: string = '';
    if (useDav) {
      /*
       * 私有/作者自测更新源：`dav://updates/<slug>` 相对奁的网盘同步根目录，
       * 用设备上已经配置好的 WebDAV 凭据鉴权下载。这样私有更新包不用暴露到
       * 公网；公开源继续用 HTTPS，团队日常仍走 sync。
       */
      davPath = base.substring('dav://'.length).replace(/^\/+/, '');
      if (!isSafeRelativePath(davPath)) {
        return this.fail('更新地址里的网盘路径不合法，已放弃');
      }
      let cfg: DavConfig | null = null;
      try {
        cfg = await SyncConfig.load();
      } catch (err) {
        return this.fail(`读取网盘配置失败：${describe(err as Object)}`, err as Object);
      }
      if (cfg === null || cfg.base.length === 0 || cfg.user.length === 0 || cfg.secret.length === 0) {
        return this.fail('这个应用的更新源在网盘里，请先在「设置 → 网盘同步」配置网盘');
      }
      davBackend = new WebDavBackend(cfg.base, cfg.user, cfg.secret, cfg.root);
    }

    // ---- 1. 远端清单 ----
    let manifestText: string = '';
    try {
      if (davBackend !== null) {
        const text: string | null = await davBackend.readText(`${davPath}/manifest.json`);
        if (text === null) {
          return this.fail('读取更新清单失败：网盘上没有这份清单');
        }
        manifestText = text;
      } else {
        manifestText = await downloadText(`${base}/manifest.json`);
      }
    } catch (err) {
      return this.fail(`读取更新清单失败：${describe(err as Object)}`, err as Object);
    }

    let remote: UpdateManifest = {};
    try {
      remote = JSON.parse(manifestText) as UpdateManifest;
    } catch (err) {
      return this.fail('更新清单不是合法 JSON，已放弃');
    }

    const version: string = remote.version !== undefined ? remote.version : '';
    const file: string = remote.file !== undefined ? remote.file : '';
    const sha: string = (remote.sha256 !== undefined ? remote.sha256 : '').toLowerCase();
    if (version.length === 0 || file.length === 0) {
      return this.fail('更新清单缺 version 或 file，已放弃');
    }
    if (!isSafeFileName(file)) {
      return this.fail('更新清单的 file 不合法，已放弃');
    }

    // ---- 2. 版本相同就不下载 ----
    if (version === app.version) {
      return { ok: true, changed: false, message: `已经是最新的（v${version}）` };
    }

    // ---- 3. 下载胶囊 ----
    let bytes: ArrayBuffer = new ArrayBuffer(0);
    try {
      if (davBackend !== null) {
        const data: Uint8Array | null = await davBackend.readBytes(`${davPath}/${file}`);
        if (data === null) {
          return this.fail('下载失败：网盘上没有这个文件');
        }
        bytes = data.buffer.slice(data.byteOffset, data.byteOffset + data.byteLength) as ArrayBuffer;
      } else {
        bytes = await downloadBytes(`${base}/${file}`, 120000);
      }
    } catch (err) {
      return this.fail(`下载失败：${describe(err as Object)}`, err as Object);
    }
    if (bytes.byteLength === 0) {
      return this.fail('下载到的是空文件，已放弃');
    }

    // ---- 4. 校验 ----
    if (sha.length > 0) {
      const actual: string = await sha256Hex(bytes);
      if (actual !== sha) {
        return this.fail('校验和不匹配，已放弃（没动你的应用）');
      }
      hilog.info(0x0000, TAG, '校验通过 %{public}s → v%{public}s', appId, version);
    } else {
      /*
       * 清单没给 sha256。不拦 —— 托管在 HTTPS 上、清单和文件同源，
       * 不校验的后果是"被篡改的托管"才能利用，而那已经超出这个功能的防线。
       * 但要留痕：排查"为什么这个应用更新过却没人发现被改"时，这条是起点。
       */
      hilog.warn(0x0000, TAG, '清单没有 sha256，跳过完整性校验: %{public}s', appId);
    }

    // ---- 5. 落暂存，交给导入器 ----
    let staged: string = '';
    try {
      staged = this.stage(appId, bytes);
    } catch (err) {
      return this.fail(`写临时文件失败：${describe(err as Object)}`, err as Object);
    }

    let outcome: ImportOutcome | null = null;
    try {
      outcome = await this.importer.importFile(staged);
    } catch (err) {
      return this.fail(`导入失败：${describe(err as Object)}`, err as Object);
    } finally {
      /* 删不掉不影响结果：下次同名覆盖。失败只记一笔。 */
      this.discard(staged);
    }

    if (outcome === null) {
      return this.fail('导入器没有返回结果');
    }
    if (!outcome.ok) {
      return { ok: false, changed: false, message: outcome.message };
    }
    hilog.info(0x0000, TAG, '更新完成 %{public}s，%{public}s', appId, outcome.message);
    return { ok: true, changed: true, message: outcome.message };
  }

  /** 把下载到的字节落到暂存目录。导入器只认路径，不认内存。 */
  private stage(appId: string, bytes: ArrayBuffer): string {
    const dir: string = `${this.context.filesDir}/${STAGE_DIR}`;
    if (!fs.accessSync(dir)) {
      fs.mkdirSync(dir, true);
    }
    const path: string = `${dir}/${safeName(appId)}.capsule`;
    const file = fs.openSync(path,
      fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
    try {
      fs.writeSync(file.fd, bytes);
    } finally {
      fs.closeSync(file);
    }
    return path;
  }

  private discard(path: string): void {
    if (path.length === 0 || !fs.accessSync(path)) {
      return;
    }
    try {
      fs.unlinkSync(path);
    } catch (err) {
      hilog.warn(0x0000, TAG, '删暂存文件失败: %{public}s', describe(err as Object));
    }
  }

  /** 所有失败路径都走这里 —— 失败必须留痕，否则只能靠用户描述现象反推。 */
  private fail(message: string, err?: Object): CapsuleUpdateResult {
    hilog.error(0x0000, TAG, '更新失败: %{public}s%{public}s',
      message, err !== undefined ? ` | ${describe(err)}` : '');
    return { ok: false, changed: false, message: message };
  }
}

/** 去掉末尾的斜杠。清单和胶囊都拼在它后面，多一个斜杠就是 `//`。 */
function trimTrailingSlash(url: string): string {
  let s: string = url;
  while (s.length > 0 && s.charAt(s.length - 1) === '/') {
    s = s.substring(0, s.length - 1);
  }
  return s;
}

/**
 * `dav://` 后面的相对目录：不能为空、不能逃出网盘同步根目录。
 * 允许 `updates/weekly-report` 这种多级目录。
 */
function isSafeRelativePath(path: string): boolean {
  if (path.length === 0) {
    return false;
  }
  const parts: string[] = path.split('/');
  for (const p of parts) {
    if (p.length === 0 || p === '.' || p === '..') {
      return false;
    }
  }
  return true;
}

/** STD-002 R2：清单里的 file 只能是同目录下的纯文件名。 */
function isSafeFileName(name: string): boolean {
  if (name.length === 0) {
    return false;
  }
  return name.indexOf('/') < 0 && name.indexOf('\\') < 0
    && name.indexOf('..') < 0 && name.indexOf('://') < 0 && name.indexOf('?') < 0;
}

/** appId 含点号，落到文件名上收敛成安全字符。 */
function safeName(id: string): string {
  let out: string = '';
  for (let i = 0; i < id.length; i++) {
    const c: string = id.charAt(i);
    const ok: boolean = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
      || (c >= '0' && c <= '9') || c === '-' || c === '_' || c === '.';
    out += ok ? c : '-';
  }
  return out.length > 0 ? out : 'app';
}

function describe(err: Object): string {
  if (err instanceof Error) {
    return err.message;
  }
  return JSON.stringify(err);
}

/** 胶囊的 SHA-256，小写十六进制。清单里的 `sha256` 就是它。 */
async function sha256Hex(buf: ArrayBuffer): Promise<string> {
  const md: cryptoFramework.Md = cryptoFramework.createMd('SHA256');
  await md.update({ data: new Uint8Array(buf) });
  const digest: cryptoFramework.DataBlob = await md.digest();
  const bytes: Uint8Array = digest.data;
  let hex: string = '';
  for (let i = 0; i < bytes.length; i++) {
    const v: number = bytes[i];
    hex += (v < 16 ? '0' : '') + v.toString(16);
  }
  return hex;
}
