/*
 * 应用本体的**身份**：怎么算出它的内容指纹，以及怎么判断两份是不是同一份。
 *
 * 这个文件是 `.ts` 不是 `.ets`，**是为了能被 Node 直接 import 去对拍**
 * （`tools/verify-sync-merge.mjs`）。判断"是不是同一份"这种事，判错了不会
 * 崩溃、只会静默地不更新，正是最该有离线测试的那一类 —— 和 `SyncMerge.ts`
 * 同一个理由。
 *
 * ## 它是干什么用的
 *
 * 同步引擎对齐应用本体时，需要回答一个问题：**两边这份代码是不是同一份东西？**
 *
 * 原来的答案是"比 `version` 字段"（见 SyncEngine.syncCode，以及计划里 §3.4）。
 * 那个想法本身是对的 —— 版本号相同就是同一份，这个判断便宜到不要钱，不用把
 * 文件下下来比。**错的是喂给它的版本号**：三个导入器写 manifest 时都硬编码
 * `version: '1.0.0'`，永远不变。于是那条规则对每个导入的应用永远成立，
 * 结果是**应用第一次传上云端之后，代码再也不会更新** —— 用户改了 `.html`
 * 重新导入，本机是新版、云端永远是旧版，而且两台设备各自以为自己是对的。
 *
 * 修法不是把那条规则废掉（它省下的是一次下载），是**换一个真正会变的凭据**：
 * 内容本身的指纹。改了内容指纹就变，规则照旧成立，而且比版本号更准 ——
 * 版本号是作者声明的，指纹是算出来的。
 *
 * ## 为什么不用标准的 FNV / djb2
 *
 * ArkTS 的 `number` 是 double，安全整数上限 2^53。标准 FNV-1a 的
 * `h * 16777619`：h 接近 2^32 时乘积约 7.2e16，**越过 2^53，低位被舍入掉**。
 *
 * 这不会让结果变得不确定（IEEE754 是确定的，同样输入永远得同样值），
 * 但它**让这个函数不再是从输入到状态的单射**：低位被扔掉之后，不同的输入
 * 更容易落到同一个状态上。对"判断两份代码是不是同一份"来说，撞一次的后果是
 * **静默地不更新** —— 比崩溃难查得多。
 *
 * 所以下面整个过程只用**移位、减法、加法和一次 7 倍**，全都落在 32 位里，
 * 靠 `>>> 0` 归一。两个独立的累加器拼成 64 位，末尾再带上原文长度 ——
 * 长度能把最容易撞的那一类（前缀相同、只差结尾）直接分开。
 */
export function contentHash(text: string): string {
  let a: number = 0x811c9dc5;
  let b: number = 0x9e3779b9;
  for (let i = 0; i < text.length; i++) {
    const c: number = text.charCodeAt(i);
    // a = a * 31 + c，b = b * 8191 + c * 7。乘法都写成移位相减，
    // 保证中间结果不越过 2^53。
    a = (((a << 5) - a) + c) >>> 0;
    b = (((b << 13) - b) + c * 7) >>> 0;
  }
  return `${hex8(a)}${hex8(b)}${text.length.toString(16)}`;
}

function hex8(n: number): string {
  return n.toString(16).padStart(8, '0');
}

/**
 * 从 manifest 原文里读内容指纹。**读不到返回空串**（老 manifest、内置应用、
 * 以及任何不是我们写的 manifest 都算读不到）。
 *
 * 用正则抓字段而不是 `JSON.parse`：这里拿到的是**远端**的原文，可能被手改坏。
 * 解析失败必须能继续，不能把整轮同步带崩 —— 和 `versionOf` 同一个理由。
 */
export function hashOf(manifest: string): string {
  const m: RegExpMatchArray | null = manifest.match(/"contentHash"\s*:\s*"([^"]*)"/);
  return m === null ? '' : m[1];
}

/**
 * 两侧的应用本体是不是**同一份**。
 *
 * 这是同步里最容易搞错的一个判断，所以单独拎出来、单独测 —— 判错的后果
 * 不是崩溃，是**静默地不更新**（或者静默地互相覆盖），发生在几百行之外。
 *
 * 规则：
 *
 * - 两侧都有指纹 → 比指纹。这是精确判断，也是常规路径。
 * - 两侧都没有指纹 → 比版本号。这是升级之前的唯一判据，只对"装上新版本
 *   之前就同步上去、之后没再重新导入过"的应用生效。
 * - **只有一侧有** → 返回 false（判为"不是同一份"）。
 *
 * 最后那条是关键，别改成"有指纹的那侧为准"或者"退回比版本号"：
 *
 * 远端没有指纹意味着它是在新版本之前传上去的。退回比版本号的话，
 * 版本号相等 → 判为同一份 → 不更新 → 远端永远拿不到指纹 → 下次还是比版本号。
 * **这是个死锁，云端那份代码会被永久冻结在升级那一刻。** 判为 false 让它
 * 往下走时间仲裁，最多多传一次，之后就自描述了。
 */
export function sameCode(localHash: string, remoteHash: string,
  localVersion: string, remoteVersion: string): boolean {
  if (localHash.length > 0 && remoteHash.length > 0) {
    return localHash === remoteHash;
  }
  if (localHash.length === 0 && remoteHash.length === 0) {
    return localVersion.length > 0 && localVersion === remoteVersion;
  }
  return false;
}
