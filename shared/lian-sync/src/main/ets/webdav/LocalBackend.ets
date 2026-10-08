import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Backend, CheckStep, StorageEntry, WriteOutcome } from './Backend';

const DOMAIN: number = 0x0000;
const TAG: string = 'LocalBackend';

/**
 * 把本机目录当成网盘用。
 *
 * ## 它的用途是**测试替身**，不是给用户的功能
 *
 * 在咿呀毅芽那边这是"数据完全不出门"的隐私模式。搬到奁这里真正的价值变了：
 * 它是一个**能直接用文件管理器打开、手改、再点同步**的假网盘。
 *
 * 有了它，同步引擎里最容易出错的那部分 —— 合并、冲突判定、墓碑传播 ——
 * 可以在桌面上验完，不必每次都经历"编译 → 装机 → 输密码 → 看屏幕"。
 * 网络、认证、限流这些不确定因素在这里全部消失，剩下的才是逻辑本身。
 *
 * ## 替身要**比真服务端严格**，不能更宽松
 *
 * 这是测试替身最容易做错的地方：如果它在条件写上敷衍了事（永远返回成功），
 * 那用它跑出来的"全过"什么也没证明 —— 真机上第一次并发写就会出问题。
 * 所以这里的 etag 和 412 是**真的实现**的，不是桩。
 *
 * 而且因为坚果云实测**忽略 `If-None-Match`**（见 WebDavBackend 里那段），
 * 这里留了一个 `strictIfNoneMatch` 开关：置 false 就模拟那台服务端的行为，
 * 用来在桌面上把**补偿路径**也跑到，而不是只在真机上试一次。
 */
export class LocalBackend implements Backend {
  private base: string = '';

  /**
   * `If-None-Match: *` 要不要真的检查。
   *
   * true（默认）—— 正确的服务端行为，该冲突就冲突。
   * false        —— 模拟坚果云：**忽略这个头**，照写不误。
   *                 用它来验"后端自己补的那道拦"有没有生效。
   */
  strictIfNoneMatch: boolean = true;

  constructor(baseDir: string) {
    this.base = baseDir;
  }

  id(): string {
    return 'local';
  }

  private abs(path: string): string {
    return this.base + '/' + path;
  }

  /**
   * etag 用**内容的哈希**，不用 mtime。
   *
   * mtime 在鸿蒙上是秒级的：同一秒里写两次、内容长度又一样的话，etag 不变 ——
   * 而条件写就靠它判冲突，于是**一次真实的冲突会被漏掉**。一个会漏判冲突的
   * 替身比没有替身更糟，它会让人以为冲突处理已经验过了。
   *
   * FNV-1a 32 位就够：这里只要求"内容变了 etag 就变"，不要求抗碰撞攻击。
   */
  private etagOf(text: string): string {
    let h: number = 0x811c9dc5;
    for (let i = 0; i < text.length; i++) {
      h = h ^ text.charCodeAt(i);
      // 乘 16777619 用移位加避免溢出成浮点
      h = (h + ((h << 1) + (h << 4) + (h << 7) + (h << 8) + (h << 24))) >>> 0;
    }
    return h.toString(16);
  }

  private currentEtag(path: string): string {
    const text: string | null = this.readTextSync(path);
    return text === null ? '' : this.etagOf(text);
  }

  private readTextSync(path: string): string | null {
    try {
      return fs.readTextSync(this.abs(path));
    } catch (e) {
      return null;
    }
  }

  async ensureDirs(dirs: string[]): Promise<void> {
    for (const d of dirs) {
      if (d.length === 0) {
        continue;
      }
      try {
        fs.mkdirSync(this.abs(d), true);
      } catch (e) {
        // 已存在会抛，忽略
      }
    }
  }

  private ensureParent(path: string): void {
    const idx: number = path.lastIndexOf('/');
    if (idx > 0) {
      try {
        fs.mkdirSync(this.abs(path.substring(0, idx)), true);
      } catch (e) {
        // 已存在会抛，忽略
      }
    }
  }

  async list(dir: string): Promise<StorageEntry[]> {
    const out: StorageEntry[] = [];
    const full: string = this.abs(dir);
    try {
      fs.mkdirSync(full, true);
    } catch (e) {
      // 已存在，忽略
    }
    try {
      const names: string[] = fs.listFileSync(full);
      for (const n of names) {
        const p: string = full + '/' + n;
        let isDir: boolean = false;
        let size: number = 0;
        try {
          const st = fs.statSync(p);
          isDir = st.isDirectory();
          size = st.size;
        } catch (e) {
          continue;
        }
        const rel: string = (dir.length > 0 ? dir + '/' : '') + n;
        out.push({
          name: n,
          path: rel,
          isDir: isDir,
          size: size,
          etag: isDir ? '' : this.etagOf(this.readTextSync(rel) ?? '')
        } as StorageEntry);
      }
    } catch (e) {
      hilog.error(DOMAIN, TAG, '列目录失败 %{public}s', JSON.stringify(e));
    }
    return out;
  }

  async readText(path: string): Promise<string | null> {
    return this.readTextSync(path);
  }

  async readBytes(path: string): Promise<Uint8Array | null> {
    try {
      const f = fs.openSync(this.abs(path), fs.OpenMode.READ_ONLY);
      try {
        const size: number = fs.statSync(f.fd).size;
        const buf: ArrayBuffer = new ArrayBuffer(size);
        fs.readSync(f.fd, buf);
        return new Uint8Array(buf);
      } finally {
        fs.closeSync(f);
      }
    } catch (e) {
      return null;
    }
  }

  /**
   * 条件写的判定 —— 和真服务端同一套规则。
   *
   *   `'*'`  必须不存在（`strictIfNoneMatch` 为 false 时跳过这个检查，模拟坚果云）
   *   `''`   无条件
   *   其他   必须和当前 etag 相同，否则 412
   */
  private write(path: string, text: string | null, bytes: ArrayBuffer | null,
    etag: string): WriteOutcome {
    const existing: string = this.currentEtag(path);

    if (etag === '*' && this.strictIfNoneMatch && existing.length > 0) {
      return { ok: false, conflict: true, code: 412, etag: existing } as WriteOutcome;
    }
    if (etag.length > 0 && etag !== '*' && etag !== existing) {
      return { ok: false, conflict: true, code: 412, etag: existing } as WriteOutcome;
    }

    try {
      this.ensureParent(path);
      const f = fs.openSync(this.abs(path),
        fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
      try {
        fs.writeSync(f.fd, bytes === null ? (text ?? '') : bytes);
      } finally {
        fs.closeSync(f);
      }
      return { ok: true, conflict: false, code: 200, etag: this.currentEtag(path) } as WriteOutcome;
    } catch (e) {
      hilog.error(DOMAIN, TAG, '写入失败 %{public}s: %{public}s', path, JSON.stringify(e));
      return { ok: false, conflict: false, code: 0, etag: '' } as WriteOutcome;
    }
  }

  async writeText(path: string, text: string, etag: string): Promise<WriteOutcome> {
    return this.write(path, text, null, etag);
  }

  async writeBytes(path: string, bytes: Uint8Array, etag: string): Promise<WriteOutcome> {
    return this.write(path, null, bytes.buffer as ArrayBuffer, etag);
  }

  async remove(path: string): Promise<boolean> {
    try {
      fs.unlinkSync(this.abs(path));
      return true;
    } catch (e) {
      return false;     // 不存在也算成功，和 WebDavBackend 一致
    }
  }

  async check(): Promise<CheckStep[]> {
    const steps: CheckStep[] = [];
    const w: WriteOutcome = await this.writeText('.probe.txt', 'ok-' + Date.now(), '');
    if (!w.ok) {
      steps.push({ label: '本机目录', ok: false, detail: '写入失败：' + this.base } as CheckStep);
      return steps;
    }
    const back: string | null = await this.readText('.probe.txt');
    steps.push({
      label: '本机目录', ok: back !== null,
      detail: back === null ? '写进去了但读不回来' : this.base
    } as CheckStep);
    await this.remove('.probe.txt');
    return steps;
  }
}
