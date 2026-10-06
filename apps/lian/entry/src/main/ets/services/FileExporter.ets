import { fileIo as fs, picker } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { readAllBytes, explainFsError } from './FileAccess';

const TAG: string = 'FileExporter';

/**
 * 单次导出的体积上限。
 *
 * 内容要 base64 过桥（桥接只能传基础类型），base64 是原体积的 4/3，而且
 * 编解码各要一份内存 —— 实际峰值大约是原文件的 3 倍。64MB 的文件意味着
 * 接近 200MB 峰值，已经到危险区了。**超限要直接报错，不能让它 OOM**：
 * 崩溃对用户是"这软件有问题"，报错才是"这个文件太大了"。
 */
const MAX_BYTES: number = 64 * 1024 * 1024;

export interface SaveOutcome {
  /** 用户真的把文件存下去了。选择器里点取消时为 false */
  saved: boolean;
  /** 实际落盘的文件名（清洗过的） */
  name: string;
  /** 用户选定的位置。取消时为空串 */
  uri: string;
  size: number;
}

/**
 * 把 H5 产生的文件导出到用户指定的位置。
 *
 * ## 为什么必须经过一个暂存目录
 *
 * 这是用户提的思路（"利用 tmp 临时文件夹"），它解决的是一个**顺序矛盾**：
 *
 *   要写文件，得先知道写到哪 → 位置只有系统保存框能问出来 → 但保存框必须先
 *   有内容才好弹（要拿文件名和大小去填）。
 *
 * 绕开它的办法是把两件事拆开：**数据先落到自己的暂存目录**（这一步不需要
 * 任何权限、不需要用户手势、随时可做），**再把暂存文件拷到用户选的位置**。
 * 位置是在数据已经安全落地之后才问的，于是顺序不再打架。
 *
 * 附带的好处：H5 侧的保存流程可以立刻返回，不用卡在系统 UI 上等。
 *
 * ## 这一层要验的承重假设
 *
 * 浏览器的 `showSaveFilePicker` 规定**必须在真实用户手势里调用**（bento 就是
 * 因为这个报错的：它先 await 一个下载，手势在那个 await 里被消耗掉了）。
 *
 * HarmonyOS 的 `DocumentViewPicker.save()` **有没有同样的限制，SDK 文档里
 * 没写**。如果有，那"H5 调用 → 过桥 → 弹框"这条链就不成立，得改成让用户在
 * 容器 UI 上主动点一下。所以这个方法是**设计成可以被独立调用**的 ——
 * 不依赖任何手势上下文，好让真机测试能把它单独拎出来验。
 */
export class FileExporter {
  private context: common.Context;

  constructor(context: common.Context) {
    this.context = context;
  }

  /**
   * 存一段 base64 内容到用户选的位置。
   *
   * 失败抛异常（由桥接层转成 `{ok:false}` 信封）；用户取消**不抛**，
   * 返回 `saved:false` —— 取消是正常操作，不是错误。
   */
  async saveBase64(name: string, base64: string): Promise<SaveOutcome> {
    // 先按 base64 长度估算，避免为了检查体积反而先把大文件解出来
    const approx: number = Math.floor(base64.length * 3 / 4);
    if (approx > MAX_BYTES) {
      throw new Error(`文件太大（约 ${mb(approx)}MB），单次导出上限 ${mb(MAX_BYTES)}MB`);
    }
    return this.saveBytes(name, new util.Base64Helper().decodeSync(base64));
  }

  /**
   * 存一段字节到用户选的位置。
   *
   * 这是真正干活的那个；`saveBase64` 只是先解码再转过来。
   * 容器自己生成内容时（比如打包 `.capsule`）直接走这条，**不必绕 base64** ——
   * 那层编解码是为了过桥传二进制才存在的，本地生成的数据没有过桥这一步。
   */
  async saveBytes(name: string, bytes: Uint8Array): Promise<SaveOutcome> {
    if (bytes.byteLength > MAX_BYTES) {
      throw new Error(
        `文件太大（${mb(bytes.byteLength)}MB），单次导出上限 ${mb(MAX_BYTES)}MB`);
    }
    const safe: string = safeName(name);
    const dir: string = `${this.context.cacheDir}/export`;
    mkdirs(dir);
    const tmp: string = `${dir}/${safe}`;
    writeAll(tmp, bytes.buffer as ArrayBuffer);
    hilog.info(0x0000, TAG, '已暂存 %{public}s（%{public}d 字节）',
      safe, bytes.byteLength);
    return this.place(safe, tmp, bytes.byteLength);
  }

  /**
   * 把一个**已经在容器沙箱里**的文件存到用户选的位置。
   *
   * 给下载接管用：原生下载器已经把文件写到沙箱了，再拷进暂存目录纯属浪费
   * （大文件就是两倍磁盘流量）。所以这条直接拿现成的路径去问位置。
   *
   * 那个文件**用完会被删掉** —— 它是容器自己下载的中间产物，不是用户的。
   */
  async saveExisting(name: string, srcPath: string): Promise<SaveOutcome> {
    const safe: string = safeName(name);
    let size: number = 0;
    try {
      size = fs.statSync(srcPath).size;
    } catch (err) {
      throw new Error(`读不到下载好的文件：${explainFsError(err as Object)}`);
    }
    if (size > MAX_BYTES) {
      removeQuietly(srcPath);
      throw new Error(`文件太大（${mb(size)}MB），单次导出上限 ${mb(MAX_BYTES)}MB`);
    }
    return this.place(safe, srcPath, size);
  }

  /**
   * 问用户存到哪，然后把准备好的文件拷过去。两条入口共用这一段。
   *
   * `source` 用完就删 —— 它要么是暂存副本，要么是下载的中间产物，
   * 都不是用户的文件。删不掉只记日志：文件已经安全落到用户选的位置了，
   * 沙箱里多一个残file不该让整次导出看起来失败。
   */
  private async place(safe: string, source: string, size: number): Promise<SaveOutcome> {
    let uri: string = '';
    try {
      const opts: picker.DocumentSaveOptions = new picker.DocumentSaveOptions();
      opts.newFileNames = [safe];
      const dot: number = safe.lastIndexOf('.');
      if (dot > 0) {
        // 让保存框默认按这个后缀过滤，用户改名字时不容易存成错的格式
        opts.fileSuffixChoices = [safe.substring(dot)];
      }
      const uris: string[] = await new picker.DocumentViewPicker(this.context).save(opts);
      if (uris !== undefined && uris !== null && uris.length > 0) {
        uri = uris[0];
      }
    } catch (err) {
      removeQuietly(source);
      hilog.error(0x0000, TAG, '保存框失败: %{public}s', describe(err));
      throw new Error(`打不开保存位置：${explainFsError(err as Object)}`);
    }

    if (uri.length === 0) {
      removeQuietly(source);
      hilog.info(0x0000, TAG, '用户取消了保存');
      return { saved: false, name: safe, uri: '', size: size };
    }

    // ---- 拷到用户选的位置 ----
    // 必须走 openSync(uri) + fd：选择器给的是 URI，fs 的路径接口喂 URI 会
    // 报 13900002（"没有那个文件"），而文件其实在，只是那条路径对应用不可见。
    try {
      writeAll(uri, readAllBytes(source));
    } catch (err) {
      removeQuietly(source);
      hilog.error(0x0000, TAG, '写入目标失败: %{public}s', describe(err));
      throw new Error(`写入失败：${explainFsError(err as Object)}`);
    }

    removeQuietly(source);
    hilog.info(0x0000, TAG, '已导出 %{public}s（%{public}d 字节）', safe, size);
    return { saved: true, name: safe, uri: uri, size: size };
  }
}

/**
 * 清洗 H5 传来的文件名。
 *
 * **这个名字完全不可信** —— 它可能来自文档标题、用户输入、或者别的什么。
 * 里面出现 `../` 就能写到暂存目录外面去，出现 `/` 会让 openSync 失败，
 * 出现 NUL 在某些实现下会截断字符串。而且它最终会显示在系统保存框里、
 * 并成为文件名出现在用户的文件管理器中。
 */
function safeName(name: string): string {
  let s: string = (name === undefined || name === null) ? '' : `${name}`;

  // 只取最后一段，挡掉路径穿越（`/` 和 `\` 两种分隔符都算）
  const slash: number = Math.max(s.lastIndexOf('/'), s.lastIndexOf('\\'));
  if (slash >= 0) {
    s = s.substring(slash + 1);
  }

  // 控制字符 + Windows/HarmonyOS 文件名的保留字符
  s = s.replace(/[\u0000-\u001f<>:"|?*]/g, '_').trim();

  // 结尾的点和空格在部分文件系统上会被静默吃掉，导致"存了但名字不对"
  s = s.replace(/[. ]+$/, '');

  if (s.length === 0 || s === '.' || s === '..') {
    return 'export.bin';
  }
  if (s.length > 100) {
    // 太长要截，但**保住后缀** —— 后缀决定系统怎么打开它
    const dot: number = s.lastIndexOf('.');
    if (dot > 0 && s.length - dot <= 16) {
      return s.substring(0, 100 - (s.length - dot)) + s.substring(dot);
    }
    return s.substring(0, 100);
  }
  return s;
}

/** 递归建目录。已存在不算错。 */
function mkdirs(dir: string): void {
  try {
    fs.mkdirSync(dir, true);
  } catch (err) {
    // 已存在（13900015）是正常的，其余情况交给后面的 openSync 报出来
  }
}

/** 用 fd 写，路径和 URI 都吃。 */
function writeAll(pathOrUri: string, bytes: ArrayBuffer): void {
  const f = fs.openSync(pathOrUri,
    fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
  try {
    if (bytes.byteLength > 0) {
      fs.writeSync(f.fd, bytes);
    }
  } finally {
    fs.closeSync(f);
  }
}

/** 删暂存文件。删不掉不影响结果，只留个日志。 */
function removeQuietly(path: string): void {
  try {
    fs.unlinkSync(path);
  } catch (err) {
    hilog.warn(0x0000, TAG, '暂存文件没删掉 %{public}s: %{public}s',
      path, describe(err));
  }
}

function mb(bytes: number): number {
  return Math.round(bytes / 1048576);
}

function describe(err: Object): string {
  if (err instanceof Error) {
    return err.message;
  }
  return JSON.stringify(err);
}
