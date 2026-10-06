import { util } from '@kit.ArkTS';
import { rcp } from '@kit.RemoteCommunicationKit';
import { http } from '@kit.NetworkKit';
import { DavResponse, TransportEntry, parseMultiStatus } from './Transport';
import { RcpTransport, DavError, basicAuth, describeStatus } from './RcpTransport';

/** 坚果云的 WebDAV 入口。路径是 `/dav/`，不是根 —— 填错会一直 404。 */
export const JIANGUOYUN_DAV: string = 'https://dav.jianguoyun.com/dav';

/** 探针每一步的结果。 */
export interface ProbeStep {
  name: string;
  ok: boolean;
  detail: string;
}

export interface ProbeReport {
  /** 三步都过才是真的通 */
  ok: boolean;
  steps: ProbeStep[];
  /** 列出来的条目（深度 1），最多 20 条 */
  entries: TransportEntry[];
  /** 原始响应，截断到 1500 字符 —— 出错时最有用的就是它 */
  rawXml: string;
}

/**
 * 连通性探针。
 *
 * ## 它要验的三条假设
 *
 * 这三条**任何一条不成立，整个同步层就要换方案**，所以在写任何业务逻辑
 * 之前先花一次装机成本验完：
 *
 *   1. `rcp` 在这台设备上能用（API 存在 ≠ 设备可用）
 *   2. 坚果云接受 PROPFIND（服务端可能对非标准方法有别的限制）
 *   3. 认证头格式对（应用密码 vs 登录密码，报错都长一样）
 *
 * ## 为什么拆成三步而不是一个请求
 *
 * 一个请求失败时，看到的是"HTTP 401" —— 但你不知道是 rcp 没发出去、
 * 还是发出去了被拒、还是发出去了但认证不对。拆成三步，
 * **失败落在哪一步就直接指向原因**。
 */
export async function probeJianguoyun(email: string, appPassword: string): Promise<ProbeReport> {
  const steps: ProbeStep[] = [];
  const transport: RcpTransport = new RcpTransport(
    JIANGUOYUN_DAV, basicAuth(email, appPassword));

  try {
    // ── 第 1 步：能不能把请求发出去并拿到 HTTP 响应 ──
    // 这一步和认证无关：就算账号密码是错的，也应该拿到 401 而不是连不上。
    let alive: DavResponse | null = null;
    try {
      alive = await transport.request('PROPFIND', '/', {
        headers: new Map<string, string>([['Depth', '0']])
      });
      steps.push({
        name: 'rcp 发出 PROPFIND',
        ok: true,
        detail: `拿到响应 HTTP ${alive.status}`
      });
    } catch (err) {
      steps.push({
        name: 'rcp 发出 PROPFIND',
        ok: false,
        detail: err instanceof DavError
          ? err.message
          : `连接层异常：${JSON.stringify(err)}`
      });
      return { ok: false, steps: steps, entries: [], rawXml: '' };
    }

    // ── 第 2 步：认证过不过 ──
    const authOk: boolean = alive.status === 207 || alive.status === 200;
    steps.push({
      name: '认证',
      ok: authOk,
      detail: authOk ? '通过' : describeStatus(alive.status)
    });
    if (!authOk) {
      return {
        ok: false, steps: steps, entries: [],
        rawXml: head(toText(alive.body), 1500)
      };
    }

    // ── 第 3 步：能不能解析出条目 ──
    // Depth: 1 才是真正要用的那个请求（列目录）。深度 0 只看自己，
    // 一个 href 也能返回 207，所以必须再发一次深度 1 才算验完。
    const listing: DavResponse = await transport.request('PROPFIND', '/', {
      headers: new Map<string, string>([['Depth', '1']])
    });
    const xml: string = toText(listing.body);
    const entries: TransportEntry[] = parseMultiStatus(xml);
    steps.push({
      name: '列出目录条目',
      ok: entries.length > 0,
      detail: entries.length > 0
        ? `解析出 ${entries.length} 项`
        : `状态 ${listing.status}，但没能从响应里解析出条目`
    });

    return {
      ok: entries.length > 0,
      steps: steps,
      entries: entries.slice(0, 20),
      rawXml: head(xml, 1500)
    };
  } finally {
    transport.close();
  }
}

/** 网络自检里的一条结果。 */
export interface NetCheck {
  /** 走的哪条路（rcp / net.http）—— 对照实验的两臂 */
  via: string;
  url: string;
  ok: boolean;
  detail: string;
}

/**
 * 网络自检：不需要账号，直接 GET 几个 URL，看 `rcp` 到底能不能用。
 *
 * ## 为什么是**对照实验**而不是单测
 *
 * bento 更新失败时报"连不上 bento.page"，但设备能 ping 通那个域名
 * （172.67.194.108，211ms），权限也声明了 INTERNET，耗时又正好等于我设的
 * connectMs=10000。三条线索指向"rcp 发出的包没能连上"，但都**指向不了原因**。
 *
 * 所以这里同时跑两臂：
 *
 *   · `rcp`         —— Remote Communication Kit，PROPFIND/MKCOL 只能用它
 *   · `net.http`    —— 标准 HTTP 模块，只能发标准方法，但成熟的对照
 *
 * 两臂对着**同一个 URL**跑，结果直接分流：
 *
 *   都不通          → 网络/沙箱层的问题，与 rcp 无关
 *   http 通 rcp 不通 → rcp 自己的问题，那就把 downloadText 换成 http
 *   都通            → 那 bento 更新失败另有原因，得回去再看
 *
 * 再配合两个不同域名（国内 baidu / 目标 bento.page）排除"只是这个域名到不了"。
 */
export async function probeConnectivity(): Promise<NetCheck[]> {
  const targets: string[] = [
    'https://www.baidu.com/',
    'https://bento.page/releases/slides/Bento_Slides.bento.html',
    'https://dav.jianguoyun.com/dav/'
  ];
  const out: NetCheck[] = [];
  for (let i = 0; i < targets.length; i++) {
    const url: string = targets[i];
    out.push(await viaRcp(url));
    out.push(await viaHttp(url));
  }
  return out;
}

/** 对照实验的第一臂：rcp。 */
async function viaRcp(url: string): Promise<NetCheck> {
  const started: number = Date.now();
  let session: rcp.Session | null = null;
  try {
    session = rcp.createSession({
      requestConfiguration: {
        transfer: {
          timeout: { connectMs: 12000, transferMs: 20000 },
          // 自检要看见**第一跳**的状态码。跟着重定向走的话，
          // 一个 301 会被藏起来，而那正是"其实连上了"的证据。
          autoRedirect: false
        }
      }
    });
    const req: rcp.Request = new rcp.Request(url, 'GET');
    req.destination = 'array-buffer';
    const resp: rcp.Response = await session.fetch(req);
    const body: ArrayBuffer = resp.body !== undefined ? resp.body : new ArrayBuffer(0);
    return {
      via: 'rcp', url: url, ok: resp.statusCode > 0,
      detail: `HTTP ${resp.statusCode}，${body.byteLength} 字节，${Date.now() - started}ms`
    };
  } catch (err) {
    // **原始错误必须整条留下**。之前 DavError 把底层错误吃成了"连不上"三个字，
    // 于是所有排查都在猜 —— rcp 的错误里带 code，那才是能查的东西。
    return {
      via: 'rcp', url: url, ok: false,
      detail: `${rawError(err)}（${Date.now() - started}ms）`
    };
  } finally {
    if (session !== null) {
      session.close();
    }
  }
}

/** 对照实验的第二臂：标准 HTTP 模块。方法名受限，但只发 GET 够用了。 */
async function viaHttp(url: string): Promise<NetCheck> {
  const started: number = Date.now();
  const req: http.HttpRequest = http.createHttp();
  try {
    const resp: http.HttpResponse = await req.request(url, {
      method: http.RequestMethod.GET,
      connectTimeout: 12000,
      readTimeout: 20000,
      expectDataType: http.HttpDataType.STRING
    });
    const n: number = typeof resp.result === 'string' ? resp.result.length : 0;
    return {
      via: 'net.http', url: url, ok: resp.responseCode > 0,
      detail: `HTTP ${resp.responseCode}，${n} 字符，${Date.now() - started}ms`
    };
  } catch (err) {
    return {
      via: 'net.http', url: url, ok: false,
      detail: `${rawError(err)}（${Date.now() - started}ms）`
    };
  } finally {
    req.destroy();
  }
}

/**
 * 把一个错误对象的**全部自有字段**拼成一行。
 *
 * 不用 `err.message` —— rcp 和 net.http 的错误都带 `code`（数字），
 * 而 `message` 往往只有一句笼统的话。排查要的是那个码。
 */
function rawError(err: Object): string {
  const parts: string[] = [];
  if (err instanceof Error) {
    parts.push(`${err.name}: ${err.message}`);
  }
  const bag: Record<string, Object> = err as Record<string, Object>;
  const keys: string[] = Object.keys(bag);
  for (let i = 0; i < keys.length; i++) {
    const k: string = keys[i];
    if (k === 'stack' || k === 'name' || k === 'message') {
      continue;
    }
    const v: Object = bag[k];
    if (v === undefined || v === null) {
      continue;
    }
    parts.push(`${k}=${typeof v === 'string' ? v as string : JSON.stringify(v)}`);
  }
  return parts.length > 0 ? parts.join(' | ') : JSON.stringify(err);
}

function toText(buf: ArrayBuffer): string {
  if (buf.byteLength === 0) {
    return '';
  }
  return new util.TextDecoder().decodeToString(new Uint8Array(buf));
}

function head(s: string, n: number): string {
  return s.length <= n ? s : `${s.substring(0, n)}\n…（共 ${s.length} 字符，已截断）`;
}
