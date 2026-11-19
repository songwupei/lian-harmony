import { rcp } from '@kit.RemoteCommunicationKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import {
  DavResponse, TransportEntry, RequestOptions, WebDavTransport, joinPath, parseMultiStatus
} from './Transport';

const TAG: string = 'RcpTransport';

/**
 * 用 `rcp`（Remote Communication Kit）实现的 WebDAV 传输。
 *
 * ## 为什么是 rcp 而不是 @ohos.net.http
 *
 * `@ohos.net.http` 的 `RequestMethod` 是**封闭枚举**，只有 8 个标准方法，
 * 没有 PROPFIND 也没有 MKCOL，官方明确回复"暂不支持，后续也未有规划"。
 * 强转（`'PROPFIND' as http.RequestMethod`）会运行时报错 —— 社区里有人试过。
 *
 * `rcp` 的 `HttpMethod` 是**开放的字符串联合类型**：
 *
 *     type HttpMethod = 'GET' | ... | (string & NonNullable<unknown>);
 *
 * 最后那一项意味着任意方法名都能传进来。权限同样只要 `ohos.permission.INTERNET`。
 *
 * ## 这一层负责什么
 *
 * · 认证头的构造与附加（业务侧不用每次自己拼）
 * · 超时
 * · HTTP 状态码 → 可重试 / 不可重试 的分类（文档 §4.3）
 * · PROPFIND 的 XML → TransportEntry
 *
 * 不做重试本身 —— 退避和限流在 WebDavClient 里，因为那需要跨请求的状态。
 */
export class RcpTransport implements WebDavTransport {
  private baseUrl: string;
  private authHeader: string;
  private timeoutMs: number;
  private session: rcp.Session | null = null;

  constructor(baseUrl: string, authHeader: string, timeoutMs: number = 20000) {
    this.baseUrl = baseUrl;
    this.authHeader = authHeader;
    this.timeoutMs = timeoutMs;
  }

  /** 复用同一个 session：rcp 的 session 带连接池，每次新建等于丢掉复用。 */
  private sessionOf(): rcp.Session {
    if (this.session === null) {
      const conf: rcp.SessionConfiguration = {
        // 超时挂在 requestConfiguration.transfer 下，不是 connectionConfiguration ——
        // 后者只有 url 和 skipCertificatesValidation 两个字段
        requestConfiguration: {
          transfer: {
            timeout: { connectMs: 8000, transferMs: this.timeoutMs },
            // 坚果云偶尔会 302 到别的节点，跟着走
            autoRedirect: true,
            maxAutoRedirects: 3
          }
        }
      };
      this.session = rcp.createSession(conf);
    }
    return this.session;
  }

  /**
   * 发一个任意方法的请求。**这是整个传输层的核心** ——
   * PROPFIND 和 MKCOL 就是从这里进去的。
   */
  async request(method: string, path: string, opts?: RequestOptions): Promise<DavResponse> {
    const url: string = path.startsWith('http') ? path : joinPath(this.baseUrl, path);
    const headers: rcp.RequestHeaders = { 'Authorization': this.authHeader };
    if (opts !== undefined && opts.headers !== undefined) {
      opts.headers.forEach((v: string, k: string) => {
        headers[k] = v;
      });
    }

    const req: rcp.Request = new rcp.Request(url, method, headers,
      opts !== undefined ? opts.content : undefined);
    // 必须显式指定，否则 body 是 undefined（默认走回调式接收）
    req.destination = 'array-buffer';

    try {
      const resp: rcp.Response = await this.sessionOf().fetch(req);
      return {
        status: resp.statusCode,
        headers: toMap(resp.headers),
        body: resp.body !== undefined ? resp.body : new ArrayBuffer(0)
      };
    } catch (err) {
      // rcp 在连接层失败时抛异常而不是返回状态码 —— 归一成 0，
      // 让上层的错误分类只需要看 status 一处
      hilog.error(0x0000, TAG, '%{public}s %{public}s 连接层失败: %{public}s',
        method, path, JSON.stringify(err));
      throw new DavError(0, `${method} ${path} 连不上服务器`, err);
    }
  }

  // ---------- WebDavTransport ----------

  async test(): Promise<void> {
    const resp: DavResponse = await this.request('PROPFIND', '/', {
      headers: new Map<string, string>([['Depth', '0']])
    });
    if (resp.status !== 207 && resp.status !== 200) {
      throw new DavError(resp.status, describeStatus(resp.status));
    }
  }

  async mkcol(path: string): Promise<void> {
    const resp: DavResponse = await this.request('MKCOL', path);
    // 405 = 已存在。目标状态已经达成，不算失败。
    if (resp.status !== 201 && resp.status !== 405) {
      throw new DavError(resp.status, `建目录失败：${describeStatus(resp.status)}`);
    }
  }

  async put(path: string, data: ArrayBuffer): Promise<void> {
    const resp: DavResponse = await this.request('PUT', path, { content: data });
    if (resp.status !== 201 && resp.status !== 204 && resp.status !== 200) {
      throw new DavError(resp.status, `上传失败：${describeStatus(resp.status)}`);
    }
  }

  async get(path: string): Promise<ArrayBuffer> {
    const resp: DavResponse = await this.request('GET', path);
    if (resp.status !== 200) {
      throw new DavError(resp.status, `下载失败：${describeStatus(resp.status)}`);
    }
    return resp.body;
  }

  async propfind(path: string, depth: number): Promise<TransportEntry[]> {
    const resp: DavResponse = await this.request('PROPFIND', path, {
      headers: new Map<string, string>([['Depth', `${depth}`]])
    });
    if (resp.status !== 207) {
      throw new DavError(resp.status, `列目录失败：${describeStatus(resp.status)}`);
    }
    return parseMultiStatus(new util.TextDecoder().decodeToString(
      new Uint8Array(resp.body)));
  }

  /** 关掉 session。传输层用完后调一次，别让连接池挂着。 */
  close(): void {
    if (this.session !== null) {
      this.session.close();
      this.session = null;
    }
  }
}

/** 带状态码的错误。上层据此决定重不重试（文档 §4.3）。 */
export class DavError extends Error {
  status: number;
  cause: Object | null;

  constructor(status: number, message: string, cause?: Object) {
    super(message);
    this.status = status;
    this.cause = cause !== undefined ? cause : null;
  }

  /**
   * 值不值得重试。文档 §4.3 的规则：
   *   可重试：429（限流）、5xx（服务端错误）、0（网络错误）
   *   不可重试：401/403（认证）、404（不存在）、409（父目录不存在）
   *
   * 把这条判断放在错误类型上而不是散在各处 —— 重试策略只有一个地方需要它，
   * 但"这个错误能不能重试"是错误本身的属性。
   */
  get retryable(): boolean {
    return this.status === 0 || this.status === 429 ||
      (this.status >= 500 && this.status < 600);
  }
}

/** 把状态码翻成人话。界面上不该出现裸的 401。 */
export function describeStatus(status: number): string {
  if (status === 0) {
    return '网络不通，检查一下有没有连网';
  }
  if (status === 401) {
    return '账号或应用密码不对';
  }
  if (status === 403) {
    return '这个账号没有权限访问';
  }
  if (status === 404) {
    return '路径不存在';
  }
  if (status === 409) {
    return '父目录不存在，先在网盘里建好文件夹';
  }
  if (status === 429) {
    return '请求太频繁了，坚果云限流（600 次 / 30 分钟）';
  }
  if (status >= 500) {
    return `服务端出错（${status}），稍后再试`;
  }
  return `HTTP ${status}`;
}

/**
 * rcp 的响应头每个值可能是 `string | string[] | undefined`（同名头可以出现多次，
 * 比如 `Set-Cookie`）。这里拼成逗号分隔的单串 —— 我们只关心 `etag`、`content-length`
 * 这类单值头，多值头拼起来也够看。
 */
function toMap(h: rcp.ResponseHeaders): Map<string, string> {
  const out: Map<string, string> = new Map<string, string>();
  if (h === undefined || h === null) {
    return out;
  }
  Object.keys(h).forEach((k: string) => {
    const v: string | string[] | undefined = h[k];
    let s: string = '';
    if (typeof v === 'string') {
      s = v;
    } else if (Array.isArray(v)) {
      s = v.join(', ');
    }
    out.set(k.toLowerCase(), s);
  });
  return out;
}

/**
 * 下载一个公开 URL 的文本内容。
 *
 * **不走 `RcpTransport` 那条路** —— 那个类是给 WebDAV 用的，构造时就绑定了
 * baseUrl 和认证头。这个函数是普通匿名 GET，两者混在一起会让"要不要带认证"
 * 变成看调用方式，而不是看类型。
 *
 * 典型用途：拉 bento 的最新运行时（`https://bento.page/releases/...`）。
 */
export async function downloadText(url: string, timeoutMs: number = 60000): Promise<string> {
  const session: rcp.Session = rcp.createSession({
    requestConfiguration: {
      transfer: {
        timeout: { connectMs: 10000, transferMs: timeoutMs },
        autoRedirect: true,
        maxAutoRedirects: 3
      }
    }
  });
  try {
    const req: rcp.Request = new rcp.Request(url, 'GET');
    req.destination = 'array-buffer';
    const resp: rcp.Response = await session.fetch(req);
    if (resp.statusCode !== 200) {
      throw new DavError(resp.statusCode, `下载失败：${describeStatus(resp.statusCode)}`);
    }
    const body: ArrayBuffer = resp.body !== undefined ? resp.body : new ArrayBuffer(0);
    return new util.TextDecoder().decodeToString(new Uint8Array(body));
  } catch (err) {
    if (err instanceof DavError) {
      throw err;
    }
    throw new DavError(0, `连不上 ${url}`, err);
  } finally {
    session.close();
  }
}

/**
 * 下载一个公开 URL 的**字节**内容。
 *
 * 和 `downloadText` 同一条路，只是不解码 —— `.capsule` 是 SQLite 二进制，
 * 当文本解出来再拼回去必然坏掉。
 */
export async function downloadBytes(url: string,
  timeoutMs: number = 60000): Promise<ArrayBuffer> {
  const session: rcp.Session = rcp.createSession({
    requestConfiguration: {
      transfer: {
        timeout: { connectMs: 10000, transferMs: timeoutMs },
        autoRedirect: true,
        maxAutoRedirects: 3
      }
    }
  });
  try {
    const req: rcp.Request = new rcp.Request(url, 'GET');
    req.destination = 'array-buffer';
    const resp: rcp.Response = await session.fetch(req);
    if (resp.statusCode !== 200) {
      throw new DavError(resp.statusCode, `下载失败：${describeStatus(resp.statusCode)}`);
    }
    return resp.body !== undefined ? resp.body : new ArrayBuffer(0);
  } catch (err) {
    if (err instanceof DavError) {
      throw err;
    }
    throw new DavError(0, `连不上 ${url}`, err);
  } finally {
    session.close();
  }
}

/**
 * 把 `邮箱:应用密码` 编成 Basic 认证头。
 *
 * 坚果云只认这种形式 —— **不是登录密码**，是在网页版「账户信息 → 安全选项」
 * 里单独生成的「应用密码」。用登录密码会一直 401，而且报错信息不会告诉
 * 你原因，很容易以为是代码写错了。
 */
export function basicAuth(user: string, appPassword: string): string {
  const raw: Uint8Array = new util.TextEncoder().encodeInto(`${user}:${appPassword}`);
  return `Basic ${new util.Base64Helper().encodeToStringSync(raw)}`;
}
