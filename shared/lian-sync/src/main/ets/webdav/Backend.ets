/**
 * 存储后端抽象：列目录 / 读 / 写 / 删。
 *
 * 抽这一层是为了让**同步引擎不依赖 WebDAV**。换任何后端（坚果云、Nextcloud、
 * 自建、乃至只存本机的 LocalBackend）上层逻辑一行不改。
 *
 * ## 为什么不是用 `WebDavTransport`（Transport.ets）
 *
 * 那个接口是照 `ARCHITECTURE.md` §4.2 定的，只有 test/mkcol/put/get/propfind
 * 五个方法 —— **它表达不了条件写**。而条件写（If-Match / If-None-Match）正是
 * 两台设备不互相覆盖的全部依据，不是可选功能。所以同步走这一组接口，
 * `Transport.ets` 留给探针和将来的用途。
 *
 * ## etag 的三态 —— 这是最容易写错的地方
 *
 * `writeText` / `writeBytes` 的 `etag` 参数有三个意思，**少一个就是数据丢失**：
 *
 *   `''`   无条件写。用来覆盖一个我们已经确认存在的文件。
 *   `'*'`  **必须不存在**（`If-None-Match: *`）。用来新建。
 *   其他   条件写（`If-Match: <etag>`）。etag 不是这个值就返回 conflict。
 *
 * 中间那个 `'*'` 不能省。少了它，「本机没查到远端 → 当新建 → 无条件 PUT」
 * 会整个盖掉另一台设备几秒前刚创建的文件，**而且返回 200、没有任何信号** ——
 * 是那种同步完两边都以为自己是对的的失败。
 */

/** 列目录列出来的一项。 */
export interface StorageEntry {
  name: string;
  path: string;
  isDir: boolean;
  size: number;
  /**
   * 冲突检测用；没有就空串。
   *
   * **保留服务端返回的原始形态（含引号）** —— `If-Match` 要的正是带引号那个
   * 形式，剥掉再拼回去只是多一次出错机会。比较时也一律用它，不要临时 strip。
   */
  etag: string;
}

/** 一次写的结果。 */
export interface WriteOutcome {
  ok: boolean;
  /** 被条件写拦下（412）。上层应当重读、重合并、再写一次 */
  conflict: boolean;
  /** HTTP 状态码。网络层失败时是 0 */
  code: number;
  /**
   * 服务端回的新 etag。
   *
   * **永远可能是空串**，别拿它当"写成功了所以我有 etag 了"用。
   * 远端 etag 一律重新 PROPFIND 拿。
   */
  etag: string;

  /**
   * 这次冲突是**后端自己判出来的**，不是服务端用 412 告诉我们的。
   *
   * 意味着这个服务端不做 `If-None-Match` 检查 —— 坚果云实测直接忽略那个头，
   * 于是"文件必须不存在"这条只能由后端在写之前 PROPFIND 一次自己拦。
   *
   * 从外面看两种情况下 `conflict` 都是 true、上层行为完全一样，所以要记下来：
   * 换别的网盘时"我加的那层兜底到底有没有在起作用"是第一个要问的问题。
   */
  raceCaught?: boolean;
}

/** 自检的一步，用来给用户看人话结果（对应「测试连接」）。 */
export interface CheckStep {
  label: string;
  ok: boolean;
  detail: string;
}

export interface Backend {
  /** 'webdav' | 'local' */
  id(): string;

  /**
   * 按顺序把一串目录建出来（父在前），已存在的跳过。
   *
   * 放在接口上是因为**这是同步的必要动作**，不是某个后端的实现细节：
   * 写 `apps/<appId>/index.html` 之前得先有中间那层，而 PUT 撞 404 再兜底
   * 只是补救，正常路径应当先把目录铺好。
   */
  ensureDirs(dirs: string[]): Promise<void>;

  /** 列目录。目录不存在时返回空数组，**不要抛** —— "还没有" 和 "坏了" 要分开 */
  list(dir: string): Promise<StorageEntry[]>;

  /** 读文本。不存在返回 null */
  readText(path: string): Promise<string | null>;

  /** 读二进制。不存在返回 null */
  readBytes(path: string): Promise<Uint8Array | null>;

  /** 写文本。etag 三态见文件头 */
  writeText(path: string, text: string, etag: string): Promise<WriteOutcome>;

  /** 写二进制。etag 三态同上 */
  writeBytes(path: string, bytes: Uint8Array, etag: string): Promise<WriteOutcome>;

  remove(path: string): Promise<boolean>;

  /** 逐项自检 */
  check(): Promise<CheckStep[]>;
}

/**
 * 这个状态码值不值得重试。
 *
 * `0` 是鸿蒙 http 在网络层失败时给的状态码（不是 HTTP 语义上的 0），
 * 超时、DNS 失败、连接被拒都会落到它上面。**必须当可重试** —— 移动网络下
 * 这类失败占比很高，不重试的话同步会随机性地什么都不做。
 *
 * `429`/`5xx` 是服务端侧的临时状态。坚果云限流返回的是 **503**（30 分钟内
 * 超过 600 次请求），社区里大量被误判成"网盘不稳定"，其实就是撞了配额。
 */
export function retryableStatus(code: number): boolean {
  return code === 0 || code === 408 || code === 429 || code >= 500;
}

/** 重试的等待毫秒数。三次之后就放弃，交给用户重按 */
export const RETRY_BACKOFF_MS: number[] = [500, 1500, 4000];

/** 把状态码翻成人话。状态码是给日志的，人话是给用户的 */
export function describeStatus(code: number): string {
  if (code === 0) {
    return '网络不通，检查一下有没有连网';
  }
  if (code === 401) {
    return '账号或应用密码不对（坚果云要的是「应用密码」，不是登录密码）';
  }
  if (code === 403) {
    return '这个账号没有权限访问该目录';
  }
  if (code === 404) {
    return '目录不存在';
  }
  if (code === 412) {
    return '文件在同步过程中被别处改过';
  }
  if (code === 429) {
    return '请求太频繁，稍后再试';
  }
  if (code === 503) {
    return '网盘限流了（坚果云免费版每 30 分钟有请求次数上限），过一会儿再同步';
  }
  if (code >= 500) {
    return '网盘那边出错了（HTTP ' + code + '），过一会儿再试';
  }
  return 'HTTP ' + code;
}
