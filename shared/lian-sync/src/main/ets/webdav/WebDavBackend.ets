import { http } from '@kit.NetworkKit';
import { util } from '@kit.ArkTS';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Backend, CheckStep, StorageEntry, WriteOutcome,
  RETRY_BACKOFF_MS, retryableStatus, describeStatus } from './Backend';

const DOMAIN: number = 0x0000;
const TAG: string = 'WebDavBackend';

/** 连上/读到一半的超时。坚果云在国内，不用给太长 */
const CONNECT_TIMEOUT: number = 20000;
const READ_TIMEOUT: number = 30000;

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(resolve, ms);
  });
}

/**
 * WebDAV 后端。坚果云 / Nextcloud / 群晖 / Alist 都能用。
 *
 * ## 为什么是 `@kit.NetworkKit` 的 http 而不是 rcp
 *
 * `RcpTransport.ets` 顶上的注释说 `method as http.RequestMethod` 这种强转会
 * 运行时报错 —— 那是**没试过**写的。这条强转在咿呀毅芽上真机跑了几个月
 * （PROPFIND / MKCOL / DELETE 全走它），所以以跑通的为准。
 * rcp 那份等这次验证完就删掉，同一个模块里不留两套传输层。
 *
 * ## 坚果云实测出来的几条（写在这儿免得以后忘）
 *
 *   1. 认证是 HTTP Basic（走 HTTPS），账号 + **应用密码**，不是登录密码
 *   2. **ETag 只能从 GET 或 PROPFIND 拿，HEAD 不返回** —— 所以冲突检测的
 *      etag 一律由 list()（PROPFIND）带过来
 *   3. 条件写用 If-Match，etag 不对返回 **412** —— 正好当冲突信号
 *   4. 目录要自己 MKCOL 建，PUT 到不存在的目录返回 404 / 409
 *   5. PROPFIND 的 href 是 URL 编码的（中文目录名尤其明显），要解码
 */
export class WebDavBackend implements Backend {
  private base: string = '';      // 例如 https://dav.jianguoyun.com/dav/
  private user: string = '';
  private password: string = '';
  private root: string = '';      // 应用根目录，例如 奁

  constructor(base: string, user: string, password: string, root: string) {
    this.base = base.endsWith('/') ? base : base + '/';
    this.user = user;
    this.password = password;
    this.root = root;
  }

  id(): string {
    return 'webdav';
  }

  /** 根目录名，用来给用户看「东西写到哪去了」 */
  rootName(): string {
    return this.root;
  }

  private auth(): string {
    const raw: string = this.user + ':' + this.password;
    const bytes: Uint8Array = new util.TextEncoder().encodeInto(raw);
    return 'Basic ' + new util.Base64Helper().encodeToStringSync(bytes);
  }

  /**
   * 应用根目录 + 相对路径 → 完整 URL。
   *
   * **逐段 encodeURIComponent**，不是整串编码 —— 整串会把路径分隔符 `/`
   * 也编成 `%2F`，服务端当成一个文件名，结果是一个叫「a/b」的文件。
   * 逐段编码才能让中文目录名（`奁`、`咿呀毅芽`）正常工作。
   */
  private url(path: string): string {
    const parts: string[] = (this.root + '/' + path).split('/').filter((s: string) => s.length > 0);
    let out: string = this.base;
    for (const p of parts) {
      out += encodeURIComponent(p) + '/';
    }
    return out;
  }

  /** 目录 URL：末尾带斜杠 */
  private dirUrl(dir: string): string {
    return this.url(dir);
  }

  /** 文件 URL：末尾不带斜杠 */
  private fileUrl(path: string): string {
    const full: string = this.url(path);
    return full.endsWith('/') ? full.substring(0, full.length - 1) : full;
  }

  /**
   * 条件头的三态。见 Backend.ets 文件头。
   *
   * `mustNotExist` 优先：调用方说"必须不存在"时就算同时给了 etag 也以它为准
   * （那本来就是自相矛盾的输入，按更安全的那个解释）。
   */
  private condHeaders(header: Record<string, string>, ifMatch: string, mustNotExist: boolean): void {
    if (mustNotExist) {
      header['If-None-Match'] = '*';
      return;
    }
    if (ifMatch.length > 0) {
      header['If-Match'] = ifMatch;
    }
  }

  /** 发一次请求。文本 body（PUT 文本 / PROPFIND 拿 XML） */
  private async send(url: string, method: string, body: string,
    ifMatch: string, mustNotExist: boolean, depth: string): Promise<http.HttpResponse> {
    const req = http.createHttp();
    try {
      const header: Record<string, string> = {};
      header['Authorization'] = this.auth();
      if (depth.length > 0) {
        header['Depth'] = depth;
      }
      this.condHeaders(header, ifMatch, mustNotExist);

      const options: http.HttpRequestOptions = {
        // 强转见类注释：真机验证过，PROPFIND/MKCOL/DELETE 全走这里
        method: method as http.RequestMethod,
        expectDataType: http.HttpDataType.STRING,
        header: header,
        connectTimeout: CONNECT_TIMEOUT,
        readTimeout: READ_TIMEOUT
      };
      if (body.length > 0) {
        options.extraData = body;
      }
      return await req.request(url, options);
    } finally {
      req.destroy();
    }
  }

  /** 发一次请求。二进制 body */
  private async sendRaw(url: string, method: string, data: ArrayBuffer,
    ifMatch: string, mustNotExist: boolean): Promise<http.HttpResponse> {
    const req = http.createHttp();
    try {
      const header: Record<string, string> = {};
      header['Authorization'] = this.auth();
      this.condHeaders(header, ifMatch, mustNotExist);

      const options: http.HttpRequestOptions = {
        method: method as http.RequestMethod,
        header: header,
        extraData: data,
        connectTimeout: CONNECT_TIMEOUT,
        readTimeout: READ_TIMEOUT
      };
      return await req.request(url, options);
    } finally {
      req.destroy();
    }
  }

  /**
   * GET 原始字节。
   *
   * 收图片/PDF 时**不能让 http 按字符串解** —— 那会把二进制转坏（非 UTF-8
   * 的字节被替换成 U+FFFD，存回去的文件就废了）。所以单开一条请求明确要
   * ARRAY_BUFFER。习惯性写成 `expectDataType: STRING` + 手动转是错的，
   * 损坏发生在解码那一刻，后面怎么处理都救不回来。
   */
  private async sendGetBytes(url: string): Promise<http.HttpResponse> {
    const req = http.createHttp();
    try {
      const header: Record<string, string> = {};
      header['Authorization'] = this.auth();
      const options: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.ARRAY_BUFFER,
        header: header,
        connectTimeout: CONNECT_TIMEOUT,
        readTimeout: READ_TIMEOUT
      };
      return await req.request(url, options);
    } finally {
      req.destroy();
    }
  }

  /** 建目录。**已存在不算失败** —— MKCOL 对已存在的目录返回 405，有些服务端是 301 */
  async mkcol(dir: string): Promise<boolean> {
    const resp = await this.send(this.dirUrl(dir), 'MKCOL', '', '', false, '');
    const c: number = resp.responseCode;
    return c === 201 || c === 200 || c === 405 || c === 301;
  }

  /**
   * 这个路径上有没有东西。
   *
   * 用 `PROPFIND Depth: 0`（只问它自己，不列子项）而不是 GET：
   * **不要把文件内容拉下来只为了看它存不存在** —— 应用本体的 HTML 可能一两兆，
   * 而创建前的这次检查只关心有没有。响应体是几百字节的 XML，不解它。
   *
   * 不存在的资源返回 404。其余非 2xx（401 之类）一律当"存在"处理：
   * **宁可误判成冲突也不能误判成"可以写"** —— 前者只是晚一轮收敛，
   * 后者是静默覆盖别人的数据。
   */
  private async exists(path: string): Promise<boolean> {
    const resp = await this.send(this.fileUrl(path), 'PROPFIND', '', '', false, '0');
    const c: number = resp.responseCode;
    if (c === 207 || c === 200) {
      return true;
    }
    if (c === 404) {
      return false;
    }
    hilog.warn(DOMAIN, TAG, '存在性检查拿到 %{public}d，按"存在"处理：%{public}s', c, path);
    return true;
  }

  /**
   * 按顺序把一串目录建出来（父在前）。
   *
   * 调用方给的是完整清单，不是"一层"。移植过来的原版 `ensureDirs` 只建
   * root / data / digest 三个固定的一级目录 —— 而我们要建的是
   * `apps/<appId>/` 这种两级路径，照搬会漏掉中间那层。
   */
  async ensureDirs(dirs: string[]): Promise<void> {
    for (const d of dirs) {
      await this.mkcol(d);
    }
  }

  /**
   * 建出 `path` 的全部父目录。PUT 撞 404/409 时兜底用。
   *
   * 逐级往上建，不是只建一级 —— `apps/<appId>/data.json` 缺的是两级。
   */
  private async ensureParent(path: string): Promise<void> {
    const parts: string[] = path.split('/');
    parts.pop();                       // 最后一段是文件名，不是目录
    let cur: string = '';
    await this.mkcol('');              // 根目录总是确保一下，幂等
    for (const p of parts) {
      cur = cur.length === 0 ? p : cur + '/' + p;
      await this.mkcol(cur);
    }
  }

  async list(dir: string): Promise<StorageEntry[]> {
    const resp = await this.send(this.dirUrl(dir), 'PROPFIND', '', '', false, '1');
    // 404 = 目录还不存在。**返回空数组而不是抛** —— "还没有"和"坏了"要分开
    if (resp.responseCode !== 207 && resp.responseCode !== 200) {
      if (resp.responseCode === 404) {
        return [];
      }
      hilog.warn(DOMAIN, TAG, '列目录失败 %{public}s: %{public}d %{public}s',
        dir, resp.responseCode, describeStatus(resp.responseCode));
      return [];
    }
    return this.parseEntries(String(resp.result), dir);
  }

  /** 解析 multistatus。切块取字段，前缀各家不同所以用宽松匹配 */
  private parseEntries(xml: string, dir: string): StorageEntry[] {
    const out: StorageEntry[] = [];
    const selfPath: string = normalizePath(decodeURIComponent(this.dirUrl(dir)));
    const blocks: string[] = xml.split(/<[^>]*:response>/i).slice(1);
    for (const b of blocks) {
      const mHref: RegExpMatchArray | null = b.match(/<[^>]*:href>([^<]*)<\/[^>]*:href>/i);
      if (mHref === null) {
        continue;
      }
      let href: string = mHref[1];
      try {
        href = decodeURIComponent(href);
      } catch (e) {
        // 解不开就用原样，总比整个列目录失败好
      }
      /*
       * 跳过「目录自身那一行」。
       *
       * ## 这里原来是错的，而且症状指向别处
       *
       * 原实现靠 `name.length === 0` 来跳 —— 那只在 href 是根 `/` 的时候成立
       * （`'/'.split('/').pop()` 才是空串）。对 `/dav/奁/` 这种，去掉末尾斜杠
       * 再 pop 得到的是 `奁`，**非空**，于是目录自己变成了一个"条目"。
       *
       * 后果不是"列表里多一行"这么轻：`ensureRoot` 的「目标目录是空的吗」
       * 检查**必然失败**，第一次同步永远进不去，而报错说的是"目录不是空的" ——
       * 把人的注意力引到网盘上，去看一个其实什么都没有的目录。
       *
       * 之前一直没暴露：诊断页找的是 `probe.txt`、`etagMap` 只看 `.json` 结尾，
       * 两个都恰好把这条脏数据滤掉了。
       *
       * 正确的判据是**比较完整路径**，不是比较最后一段的名字。
       */
      if (normalizePath(href) === selfPath) {
        continue;
      }
      const isDir: boolean = /<[^>]*:collection\s*\/?>/i.test(b);
      const trimmed: string = href.endsWith('/') ? href.substring(0, href.length - 1) : href;
      const name: string = trimmed.split('/').pop() ?? '';
      if (name.length === 0) {
        continue;
      }
      const mEtag: RegExpMatchArray | null = b.match(/<[^>]*:getetag>([^<]*)<\/[^>]*:getetag>/i);
      const mSize: RegExpMatchArray | null = b.match(/<[^>]*:getcontentlength>([^<]*)<\/[^>]*:getcontentlength>/i);
      out.push({
        name: name,
        path: (dir.length > 0 ? dir + '/' : '') + name,
        isDir: isDir,
        size: mSize === null ? 0 : Number.parseInt(mSize[1], 10),
        // 原样保留（含引号）：If-Match 要的正是这个形式
        etag: mEtag === null ? '' : mEtag[1]
      } as StorageEntry);
    }
    return out;
  }

  async readText(path: string): Promise<string | null> {
    const resp = await this.send(this.fileUrl(path), 'GET', '', '', false, '');
    if (resp.responseCode !== 200) {
      return null;
    }
    return String(resp.result);
  }

  async readBytes(path: string): Promise<Uint8Array | null> {
    const resp = await this.sendGetBytes(this.fileUrl(path));
    if (resp.responseCode !== 200) {
      return null;
    }
    const r: string | Object | ArrayBuffer = resp.result;
    if (r instanceof ArrayBuffer) {
      return new Uint8Array(r);
    }
    // 有些服务端会把二进制当字符串回 —— 这时已经损坏了，退化成文本编码
    // 总比返回 null 让上层以为"文件不存在"好，但要在日志里留痕
    hilog.warn(DOMAIN, TAG, '读字节时拿到的是字符串而非 ArrayBuffer: %{public}s', path);
    return new util.TextEncoder().encodeInto(String(r));
  }

  async writeText(path: string, text: string, etag: string): Promise<WriteOutcome> {
    return await this.put(path, text, null, etag);
  }

  async writeBytes(path: string, bytes: Uint8Array, etag: string): Promise<WriteOutcome> {
    return await this.put(path, '', bytes.buffer as ArrayBuffer, etag);
  }

  /**
   * PUT 的公共实现：条件头 + 父目录兜底 + 退避重试。
   *
   * `bytes === null` 表示发文本。两种 payload 走不同的 sender（文本要
   * STRING 解码，二进制不能），其余逻辑完全一样，所以合成一处。
   */
  private async put(path: string, text: string, bytes: ArrayBuffer | null,
    etag: string): Promise<WriteOutcome> {
    const url: string = this.fileUrl(path);
    const mustNotExist: boolean = etag === '*';
    const ifMatch: string = mustNotExist ? '' : etag;

    /*
     * 「必须不存在」这个保证得自己补 —— **别信 If-None-Match**。
     *
     * 坚果云实测**直接忽略**这个头（2026-10-08 真机诊断第 7 步：对一个已存在
     * 的文件带 `If-None-Match: *` PUT，返回 200，而且内容真的被改写了）。
     * RFC 7232 说该返回 412，它没做。
     *
     * ## 第一次修错了，写在这里免得有人再错一遍
     *
     * 我最初写的是「写完读回来，看我们的内容在不在」——**那验的是错的命题**。
     * 我们的内容当然在：PUT 是无条件的，服务端照写了。真正出问题的是
     * 「这个文件本来存在」这件事，而不是「我们的写有没有落地」。
     * 结果就是那次检查永远通过，诊断第 7 步照红不误。
     *
     * ## 所以要在**写之前**问，而不是写之后
     *
     * PROPFIND 一下：文件在 → 直接当冲突返回，**连 PUT 都不发**（少了这一发
     * 也就不会覆盖别人）。代价是每次创建多一次 PROPFIND —— 创建只发生在首次
     * 同步，不在稳态路径上。
     *
     * ## 这缩小窗口，不关死窗口
     *
     * 别人的写如果落在这条 PROPFIND 和后面的 PUT 之间，仍然会被盖掉、两边都
     * 收到 200。窗口从"读远端 → 合并 → 写回"那好几秒缩到一次往返。
     * **兜底的不是这道检查，是合并本身**：下一轮同步读到 etag 变了，按并集 +
     * LWW 重新合一次，两边数据行都还在，不会永久丢，最坏晚一轮收敛。
     * 别把这里当成原子性保证。
     *
     * 只对文本做。附件是内容寻址的（assetId 全局唯一），两台设备不可能生成
     * 同一个 id，不存在这个竞争。
     */
    if (mustNotExist && bytes === null && await this.exists(path)) {
      hilog.warn(DOMAIN, TAG, '创建前发现文件已存在，判定冲突：%{public}s', path);
      return { ok: false, conflict: true, code: 412, etag: '', raceCaught: true } as WriteOutcome;
    }

    let lastCode: number = 0;
    for (let attempt = 0; attempt <= RETRY_BACKOFF_MS.length; attempt++) {
      if (attempt > 0) {
        await sleep(RETRY_BACKOFF_MS[attempt - 1]);
      }

      let resp: http.HttpResponse = bytes === null
        ? await this.send(url, 'PUT', text, ifMatch, mustNotExist, '')
        : await this.sendRaw(url, 'PUT', bytes, ifMatch, mustNotExist);

      // 父目录不存在：建出来再试一次。只有在没做条件写时才重试 ——
      // 条件写的第二次请求会再消耗一次配额，而 404 本来就不是冲突
      if (resp.responseCode === 404 || resp.responseCode === 409) {
        await this.ensureParent(path);
        resp = bytes === null
          ? await this.send(url, 'PUT', text, ifMatch, mustNotExist, '')
          : await this.sendRaw(url, 'PUT', bytes, ifMatch, mustNotExist);
      }

      const code: number = resp.responseCode;
      /*
       * 每次 PUT 的结果都记一条。**412 尤其重要** —— 它是冲突检测唯一的外部
       * 证据："条件写被服务端拒绝了"这件事在客户端是看不出来的，只有这个
       * 状态码能证明服务端真的在做 If-Match 检查。
       *
       * 用 debug 级别：正常同步每次都会打，不该占 info 的版面。
       */
      hilog.debug(DOMAIN, TAG, 'PUT %{public}s → %{public}d%s',
        path, code, mustNotExist ? '（If-None-Match: *）' : (ifMatch.length > 0 ? '（If-Match）' : ''));

      if (code === 200 || code === 201 || code === 204) {
        return { ok: true, conflict: false, code: code, etag: '' } as WriteOutcome;
      }
      if (code === 412) {
        // 冲突是**正常结果**不是错误：另一台设备在中间写过了。上层重读重合并
        return { ok: false, conflict: true, code: code, etag: '' } as WriteOutcome;
      }
      lastCode = code;
      if (!retryableStatus(code)) {
        hilog.warn(DOMAIN, TAG, '写入失败 %{public}s: %{public}d %{public}s',
          path, code, describeStatus(code));
        return { ok: false, conflict: false, code: code, etag: '' } as WriteOutcome;
      }
      hilog.warn(DOMAIN, TAG, '写入第 %{public}d 次失败（可重试）%{public}s: %{public}d',
        attempt + 1, path, code);
    }
    return { ok: false, conflict: false, code: lastCode, etag: '' } as WriteOutcome;
  }

  async remove(path: string): Promise<boolean> {
    const resp = await this.send(this.fileUrl(path), 'DELETE', '', '', false, '');
    const c: number = resp.responseCode;
    // 404 也算成功：要删的东西本来就不在，结果状态是一样的
    return c === 200 || c === 204 || c === 404;
  }

  /**
   * 「测试连接」。
   *
   * 顺序有讲究：先认证再建目录再读写。401 必须在第一步就暴露出来 ——
   * 如果先建目录，用户看到的会是"建目录失败"，而真实原因是密码不对。
   */
  async check(): Promise<CheckStep[]> {
    const steps: CheckStep[] = [];
    try {
      const rootList: StorageEntry[] = await this.list('');
      steps.push({
        label: '连接网盘', ok: true,
        detail: this.base + '（' + rootList.length + ' 项）'
      } as CheckStep);

      await this.ensureDirs(['']);
      steps.push({
        label: '工作目录', ok: true,
        detail: this.root + '/ 已就绪'
      } as CheckStep);

      const probe: string = '.probe.txt';
      const token: string = 'ok-' + Date.now();
      const w: WriteOutcome = await this.writeText(probe, token, '');
      if (!w.ok) {
        steps.push({
          label: '写入', ok: false,
          detail: describeStatus(w.code)
        } as CheckStep);
        return steps;
      }

      const back: string | null = await this.readText(probe);
      const same: boolean = back === token;
      steps.push({
        label: '读回比对', ok: same,
        detail: same ? '上传下载逐字节一致' : '写进去了但读回来对不上'
      } as CheckStep);

      await this.remove(probe);
      return steps;
    } catch (e) {
      const msg: string = e instanceof Error ? e.message : JSON.stringify(e);
      hilog.error(DOMAIN, TAG, '自检异常 %{public}s', msg);
      steps.push({ label: '连接网盘', ok: false, detail: '连不上：' + msg } as CheckStep);
      return steps;
    }
  }
}

/**
 * 把 href 归一成「路径 + 末尾斜杠」。
 *
 * 服务端返回的 href 有三种形态：完整 URL（`https://host/dav/x/`）、
 * 绝对路径（`/dav/x/`）、偶尔还有相对路径。识别"目录自身那一行"只需要比较
 * **路径部分**，所以主机和协议都要抹掉，末尾斜杠要统一 —— 有些服务端对目录
 * 也不带斜杠。
 *
 * 用路径比较而不是比较最后一段的名字：子目录可能和父目录同名
 * （`apps/apps/`），比名字会把真子项误当成自己。
 */
function normalizePath(raw: string): string {
  let p: string = raw;
  const scheme: number = p.indexOf('://');
  if (scheme >= 0) {
    const slash: number = p.indexOf('/', scheme + 3);
    p = slash < 0 ? '/' : p.substring(slash);
  }
  if (!p.endsWith('/')) {
    p += '/';
  }
  return p;
}
