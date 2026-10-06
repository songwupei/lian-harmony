import { util } from '@kit.ArkTS';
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

function toText(buf: ArrayBuffer): string {
  if (buf.byteLength === 0) {
    return '';
  }
  return new util.TextDecoder().decodeToString(new Uint8Array(buf));
}

function head(s: string, n: number): string {
  return s.length <= n ? s : `${s.substring(0, n)}\n…（共 ${s.length} 字符，已截断）`;
}
