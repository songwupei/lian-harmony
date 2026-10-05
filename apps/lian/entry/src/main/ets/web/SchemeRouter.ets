import { HOST_ASSET, LIAN_SCHEME, V1_PREFIX } from './LianScheme';

/** 一次 lian:// 请求该被解析成什么。 */
export enum RouteKind {
  /** 当前应用目录里的文件（含入口 HTML） */
  APP_FILE = 0,
  /** 随包分发的平台资源，来自 resources/rawfile/v1/ */
  PLATFORM_FILE = 1,
  /** 资产文件，来自 filesDir/assets/ */
  ASSET_FILE = 2,
  /** 越界、格式错误或不属于本次会话 → 一律 404 */
  REJECTED = 3
}

export interface RouteResult {
  kind: RouteKind;
  /**
   * APP_FILE / ASSET_FILE：沙箱内的绝对路径
   * PLATFORM_FILE：相对 rawfile 的路径（如 v1/design-system.css）
   */
  target: string;
  /** 拒绝原因，仅用于日志 */
  reason: string;
}

const MIME_TABLE: Map<string, string> = new Map<string, string>([
  ['html', 'text/html'],
  ['htm', 'text/html'],
  ['js', 'application/javascript'],
  ['mjs', 'application/javascript'],
  ['css', 'text/css'],
  ['json', 'application/json'],
  ['txt', 'text/plain'],
  ['md', 'text/plain'],
  ['png', 'image/png'],
  ['jpg', 'image/jpeg'],
  ['jpeg', 'image/jpeg'],
  ['gif', 'image/gif'],
  ['webp', 'image/webp'],
  ['svg', 'image/svg+xml'],
  ['ico', 'image/x-icon'],
  ['woff', 'font/woff'],
  ['woff2', 'font/woff2'],
  ['ttf', 'font/ttf'],
  ['otf', 'font/otf'],
  ['mp3', 'audio/mpeg'],
  ['mp4', 'video/mp4'],
  ['pdf', 'application/pdf'],
  ['wasm', 'application/wasm']
]);

export function mimeOf(path: string): string {
  const dot: number = path.lastIndexOf('.');
  if (dot < 0) {
    return 'application/octet-stream';
  }
  const ext: string = path.substring(dot + 1).toLowerCase();
  const hit: string | undefined = MIME_TABLE.get(ext);
  return hit === undefined ? 'application/octet-stream' : hit;
}

/**
 * 把相对路径安全地拼到 base 下。
 *
 * 这是整个资源服务的安全边界：应用可以请求 `assets/a.png`，但绝不能
 * 用 `../../assets/{别的appId}/x` 或 `..\\..\\databases\\lian.db` 逃出
 * 自己的目录。任何 `..`、反斜杠、NUL 一律判死，不做"规范化后放行"——
 * 规范化写法在不同平台上的边界行为不一致，直接拒绝更好审计。
 */
function safeJoin(base: string, rel: string): string | null {
  if (rel.length === 0) {
    return null;
  }
  if (rel.indexOf('\\') >= 0 || rel.indexOf('\u0000') >= 0) {
    return null;
  }
  const parts: string[] = rel.split('/');
  const kept: string[] = [];
  for (let i = 0; i < parts.length; i++) {
    const p: string = parts[i];
    if (p.length === 0 || p === '.') {
      continue;
    }
    if (p === '..') {
      return null;
    }
    kept.push(p);
  }
  if (kept.length === 0) {
    return null;
  }
  return `${base}/${kept.join('/')}`;
}

/** 从 `lian://host/a/b.css` 里剥出 host 和 `/a/b.css`。 */
interface ParsedUrl {
  host: string;
  path: string;
}

function parseLianUrl(url: string): ParsedUrl | null {
  const prefix: string = `${LIAN_SCHEME}://`;
  if (!url.startsWith(prefix)) {
    return null;
  }
  let rest: string = url.substring(prefix.length);
  // 去掉 query / fragment：容器不解析它们，但必须剥掉否则会被当成文件名的一部分
  const q: number = rest.indexOf('?');
  if (q >= 0) {
    rest = rest.substring(0, q);
  }
  const h: number = rest.indexOf('#');
  if (h >= 0) {
    rest = rest.substring(0, h);
  }
  const slash: number = rest.indexOf('/');
  if (slash < 0) {
    // lian://host 没有路径：交由上层决定是否当作入口
    return null;
  }
  const host: string = rest.substring(0, slash);
  const path: string = rest.substring(slash);
  if (host.length === 0 || path.length === 0) {
    return null;
  }
  return { host: host, path: path };
}

/**
 * 决定一次请求该读哪个文件。
 *
 * @param url            onInterceptRequest 拿到的原始 URL
 * @param filesDir       应用沙箱的 filesDir
 * @param currentAppId  当前正在运行的应用 —— 唯一可信来源
 *
 * 注意 appId 只认 currentAppId，不认 URL 里的 host。这样即使应用自己拼出
 * `lian://com.别的应用/secret` 也读不到东西（§6.4 的应用间隔离）。
 */
export function routeLianUrl(url: string, filesDir: string, currentAppId: string): RouteResult {
  const parsed: ParsedUrl | null = parseLianUrl(url);
  if (parsed === null) {
    return { kind: RouteKind.REJECTED, target: '', reason: 'URL 格式非法' };
  }

  // 资产：host 固定是 asset，与 appId 不共享路径空间
  if (parsed.host === HOST_ASSET) {
    // 资产 ID 是容器自己生成的 `asset_xxx.png`，不含斜杠；拒绝嵌套路径
    const id: string = parsed.path.substring(1);
    if (id.length === 0 || id.indexOf('/') >= 0) {
      return { kind: RouteKind.REJECTED, target: '', reason: '资产 ID 非法' };
    }
    // 必须拼上 currentAppId —— AssetApi 就是写在 assets/{appId}/ 下的。
    // 少了这一段会 404，而且因为两边都"看起来合理"，很容易查半天。
    const abs: string | null = safeJoin(`${filesDir}/assets/${currentAppId}`, id);
    if (abs === null) {
      return { kind: RouteKind.REJECTED, target: '', reason: '资产 ID 非法' };
    }
    return { kind: RouteKind.ASSET_FILE, target: abs, reason: '' };
  }

  // 其余一律要求 host 就是当前应用的 appId
  if (parsed.host !== currentAppId) {
    return {
      kind: RouteKind.REJECTED,
      target: '',
      reason: `跨应用访问被拒: ${parsed.host} != ${currentAppId}`
    };
  }

  // 平台内置资源：走随包的 rawfile，不进沙箱
  if (parsed.path.startsWith(V1_PREFIX)) {
    const rel: string | null = safeJoin('v1', parsed.path.substring(V1_PREFIX.length));
    if (rel === null) {
      return { kind: RouteKind.REJECTED, target: '', reason: '平台资源路径非法' };
    }
    return { kind: RouteKind.PLATFORM_FILE, target: rel, reason: '' };
  }

  const abs: string | null = safeJoin(`${filesDir}/apps/${currentAppId}`, parsed.path);
  if (abs === null) {
    return { kind: RouteKind.REJECTED, target: '', reason: '路径越界或非法' };
  }
  return { kind: RouteKind.APP_FILE, target: abs, reason: '' };
}

/** 判断一次请求是不是应用入口页（需要注入垫片）。 */
export function isEntryDocument(url: string, entry: string): boolean {
  const parsed: ParsedUrl | null = parseLianUrl(url);
  return parsed !== null && parsed.path === `/${entry}`;
}
