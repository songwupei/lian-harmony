import { fileIo as fs } from '@kit.CoreFileKit';
import { util } from '@kit.ArkTS';
import { BusinessError } from '@kit.BasicServicesKit';

/**
 * 既能读沙箱路径、也能读系统选择器给的 URI。
 *
 * ## 为什么要单独做这一层
 *
 * 系统文件选择器返回的是 **URI**（形如
 * `file://docs/storage/Users/currentUser/Download/x.bento.html`），不是路径。
 * 用户在选择器里点中哪个文件，系统就只把那个文件的临时读权限授予本应用 ——
 * 而这个权限是**挂在打开后的文件描述符上的**。
 *
 * 所以像 `fs.readTextSync(uri)`、`fs.statSync(uri)` 这类直接吃路径的接口
 * 喂 URI 会报 13900002（ENOENT，没有那个文件），看起来像是"文件不存在"，
 * 实际上是"这条路径对应用不可见"—— 一个很容易查错方向的报错。
 *
 * 正确做法一律是：`openSync(uri)` 拿到 fd，之后所有操作走 fd。
 * 下面两个函数把这件事收在一处，调用方不需要记得区分路径和 URI。
 */
export function isUri(s: string): boolean {
  return s.indexOf('://') > 0;
}

/** 读出一个文件的全部字节。传路径或 URI 都行。 */
export function readAllBytes(pathOrUri: string): ArrayBuffer {
  const file = fs.openSync(pathOrUri, fs.OpenMode.READ_ONLY);
  try {
    // 用 fd 取大小 —— statSync 同样不接受 URI
    const size: number = fs.statSync(file.fd).size;
    if (size <= 0) {
      return new ArrayBuffer(0);
    }
    const buf: ArrayBuffer = new ArrayBuffer(size);
    fs.readSync(file.fd, buf);
    return buf;
  } finally {
    fs.closeSync(file);
  }
}

/** 读出文本内容（UTF-8）。传路径或 URI 都行。 */
export function readAllText(pathOrUri: string): string {
  const bytes: ArrayBuffer = readAllBytes(pathOrUri);
  if (bytes.byteLength === 0) {
    return '';
  }
  return decodeUtf8(new Uint8Array(bytes));
}

/**
 * 复制到沙箱内的一条路径。
 *
 * 不用 `fs.copyFile(src, dest)` —— 它是否接受 URI 取决于版本和权限路径，
 * 而 open+read+write 在所有情况下都成立。
 */
export function copyInto(srcPathOrUri: string, destPath: string): void {
  const bytes: ArrayBuffer = readAllBytes(srcPathOrUri);
  const out = fs.openSync(destPath,
    fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
  try {
    if (bytes.byteLength > 0) {
      fs.writeSync(out.fd, bytes);
    }
  } finally {
    fs.closeSync(out);
  }
}

/** 只读文件头若干字节，用于格式嗅探。 */
export function readHead(pathOrUri: string, maxBytes: number): string {
  const file = fs.openSync(pathOrUri, fs.OpenMode.READ_ONLY);
  try {
    const size: number = fs.statSync(file.fd).size;
    const want: number = Math.min(size, maxBytes);
    if (want <= 0) {
      return '';
    }
    const buf: ArrayBuffer = new ArrayBuffer(want);
    fs.readSync(file.fd, buf, { offset: 0, length: want });
    return decodeUtf8(new Uint8Array(buf));
  } finally {
    fs.closeSync(file);
  }
}

function decodeUtf8(bytes: Uint8Array): string {
  return new util.TextDecoder().decodeToString(bytes);
}

/**
 * 把系统错误码翻译成人话。
 *
 * 原始错误长这样：`{"code":13900002}` —— 用户看不懂，而且"没有那个文件"
 * 这个措辞在 URI 场景下还会把人带偏（文件其实在，只是那条路径对应用不可见）。
 * 界面上不该出现裸错误码。
 */
export function explainFsError(err: Object): string {
  const code: number = (err as BusinessError).code;
  if (code === 13900002) {
    return '读不到这个文件，它可能已被移动或删除';
  }
  if (code === 13900012) {
    return '没有权限读这个文件';
  }
  if (code === 13900011) {
    return '文件太大，内存不够读进来';
  }
  if (code === 13900020) {
    return '文件内容不是有效的格式';
  }
  if (err instanceof Error) {
    return err.message;
  }
  return JSON.stringify(err);
}
