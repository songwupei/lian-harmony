/**
 * WebDAV 传输层的接口与类型。
 *
 * 按 `ARCHITECTURE.md` §4.2 的 `WebDavTransport` 定义，但实现层换了人：
 * 文档原计划用第三方包 `@ya520/webdav`，实际用不了（ArkTS 里跑不了，而且
 * 根本不需要）—— 鸿蒙的 `rcp` 直接就能发 PROPFIND。
 *
 * ## 为什么要有这层抽象
 *
 * 文档 §4.2 说得很清楚，理由也成立：测试可以注入 MockTransport，**把所有
 * 错误分支离线跑完**（429 限流、401 认证失败、409 父目录不存在、网络超时……）。
 * 这些分支靠真机去试，一个要几分钟，还很难复现。
 */

/** 一次请求的原始结果。尽量贴近 HTTP 本身，不掺业务含义。 */
export interface DavResponse {
  /** HTTP 状态码 */
  status: number;
  /** 响应头。键统一转小写，取值时不用管服务端怎么写的 */
  headers: Map<string, string>;
  /** 响应体。PROPFIND 返回的是 XML */
  body: ArrayBuffer;
}

/** PROPFIND 列出来的一个条目。 */
export interface TransportEntry {
  /** 服务器返回的完整路径（通常是 URL 编码过的） */
  href: string;
  /** 是目录还是文件 */
  isCollection: boolean;
  /** 字节数。目录恒为 0 */
  size: number;
  /** ETag，乐观锁用（文档 §5.2 的 ETagCache） */
  etag: string;
  lastModified: string;
}

/** 请求的可选参数。 */
export interface RequestOptions {
  /** 附加请求头。认证头由传输层统一加，不用在这里传 */
  headers?: Map<string, string>;
  /** 请求体 */
  content?: ArrayBuffer;
  /** 超时毫秒数 */
  timeoutMs?: number;
}

/**
 * 传输层接口。任何 WebDAV 后端（坚果云、Nextcloud、自建）都实现这一组。
 */
export interface WebDavTransport {
  /** 连通性 + 认证自检。失败时抛出的错误要能区分"连不上"和"认证不过" */
  test(): Promise<void>;

  /** 建目录。已存在时不算失败 */
  mkcol(path: string): Promise<void>;

  /** 上传 */
  put(path: string, data: ArrayBuffer): Promise<void>;

  /** 下载 */
  get(path: string): Promise<ArrayBuffer>;

  /** 列目录。depth=0 只看自己，depth=1 看直接子项 */
  propfind(path: string, depth: number): Promise<TransportEntry[]>;
}

/** WebDAV 路径拼接：保证中间正好一个斜杠，别出现 `//` 或漏掉。 */
export function joinPath(base: string, rel: string): string {
  let b: string = base;
  while (b.endsWith('/')) {
    b = b.substring(0, b.length - 1);
  }
  let r: string = rel;
  while (r.startsWith('/')) {
    r = r.substring(1);
  }
  return r.length === 0 ? `${b}/` : `${b}/${r}`;
}

/**
 * 从 PROPFIND 的 XML 里抽条目。
 *
 * 用正则而不是真正的 XML 解析器：WebDAV 的 multistatus 结构非常规整
 * （一堆平铺的 `<d:response>`），而且命名空间前缀各家不同（`d:` / `D:` /
 * `lp1:`），用 DOM 反而要先处理命名空间。这里只做一件事：按 `<response>`
 * 切块，再从每块里取几个已知字段。
 *
 * 代价是遇到 CDATA 或注释里恰好出现这些标签会误判 —— 对"列自己的网盘目录"
 * 这个用途，可以接受；真要更严，换成 DOM 解析器就行，接口不用动。
 */
export function parseMultiStatus(xml: string): TransportEntry[] {
  const out: TransportEntry[] = [];
  const blocks: string[] = splitResponses(xml);
  for (let i = 0; i < blocks.length; i++) {
    const b: string = blocks[i];
    const href: string = pick(b, 'href');
    if (href.length === 0) {
      continue;
    }
    out.push({
      href: href,
      isCollection: /<(?:[A-Za-z0-9]+:)?collection\s*\/?>/.test(b),
      size: parseInt(pick(b, 'getcontentlength') || '0', 10) || 0,
      etag: stripQuotes(pick(b, 'getetag')),
      lastModified: pick(b, 'getlastmodified')
    });
  }
  return out;
}

/** 按 `<response>` 标签切块。前缀不固定，所以用宽松匹配。 */
function splitResponses(xml: string): string[] {
  const out: string[] = [];
  const openRe: RegExp = /<(?:[A-Za-z0-9]+:)?response[\s>]/g;
  const positions: number[] = [];
  let m: RegExpExecArray | null = openRe.exec(xml);
  while (m !== null) {
    positions.push(m.index);
    m = openRe.exec(xml);
  }
  for (let i = 0; i < positions.length; i++) {
    const end: number = i + 1 < positions.length ? positions[i + 1] : xml.length;
    out.push(xml.substring(positions[i], end));
  }
  return out;
}

/** 取某个标签的文本内容。取不到返回空串。 */
function pick(block: string, tag: string): string {
  const re: RegExp = new RegExp(
    `<(?:[A-Za-z0-9]+:)?${tag}[^>]*>([\\s\\S]*?)</(?:[A-Za-z0-9]+:)?${tag}>`, 'i');
  const m: RegExpMatchArray | null = block.match(re);
  if (m === null || m.length < 2) {
    return '';
  }
  return decodeXmlEntities(m[1].trim());
}

/** ETag 通常带引号，去掉再比较 */
function stripQuotes(s: string): string {
  let t: string = s;
  if (t.startsWith('"')) {
    t = t.substring(1);
  }
  if (t.endsWith('"')) {
    t = t.substring(0, t.length - 1);
  }
  return t;
}

function decodeXmlEntities(s: string): string {
  return s.replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&quot;/g, '"')
    .replace(/&apos;/g, "'")
    .replace(/&amp;/g, '&');
}
