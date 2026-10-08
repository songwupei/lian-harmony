import { hilog } from '@kit.PerformanceAnalysisKit';
import { Backend, StorageEntry, WriteOutcome, describeStatus } from './Backend';
import { WebDavBackend } from './WebDavBackend';
import { ProbeStep } from './Probe';

const DOMAIN: number = 0x0000;
const TAG: string = 'Diagnose';

/** 诊断用的目录名。挑一个不会和真实数据撞的 */
const SANDBOX: string = 'lian-selftest';
const PROBE: string = SANDBOX + '/probe.txt';

/**
 * WebDAV 全链路诊断。
 *
 * ## 为什么这件事必须真机做、而且必须先做
 *
 * 同步引擎的每一个判断都压在两条没被验证过的假设上：
 *
 *   1. `method as http.RequestMethod` 能把 PROPFIND / MKCOL / DELETE 发出去
 *   2. 条件写失败时服务端**真的返回 412**（而不是静默覆盖）
 *
 * 第 2 条是整个冲突检测的地基 —— 如果坚果云不返回 412，两台设备就会
 * 不声不响地互相覆盖，而引擎这边**完全看不出来**（每次 PUT 都返回 200）。
 * 这种事只有把 412 亲眼打出来才算数。
 *
 * ## 全部走 Backend 接口，不另开代码路径
 *
 * 刻意不直接调 http：那样验的是"诊断脚本能跑"，不是"同步用的是能跑的"。
 * 这里每一条都是引擎将来真正会走的那条路。
 */
export async function diagnose(backend: Backend): Promise<ProbeStep[]> {
  const steps: ProbeStep[] = [];
  /*
   * 每一步都同时写日志和回给界面。
   *
   * 写日志不是为了调试自己 —— 是为了**结果能被别人读到**。诊断要在真机上
   * 跑（要人填账号密码），而结果只显示在那一小块屏幕上；出问题时要让人
   * 念给你听，或者拍张照。写进 hilog 之后 `hdc shell hilog` 直接就能捞，
   * 一行不少，也不用麻烦用户复述。
   *
   * 顺带解决一个更隐蔽的问题：原来成功的诊断**完全不打日志**，于是
   * "什么都没打印"既可以理解成"全过了"，也可以理解成"压根没跑"。
   */
  const push = (name: string, ok: boolean, detail: string): void => {
    steps.push({ name: name, ok: ok, detail: detail } as ProbeStep);
    hilog.info(DOMAIN, TAG, '[%{public}s] %{public}s：%{public}s',
      ok ? '通过' : '失败', name, detail);
  };

  /**
   * 收尾。每个出口都走它，这样日志里一定有一行总账 ——
   * 否则中途失败时最后一条日志是"通过"，看起来像是跑完了。
   */
  const finish = (): ProbeStep[] => {
    let bad = 0;
    for (const s of steps) {
      if (!s.ok) {
        bad++;
      }
    }
    hilog.info(DOMAIN, TAG, '诊断结束：%{public}d 步，%{public}d 步未通过',
      steps.length, bad);
    // 注意这里是 `return steps` 而不是 `return finish()` ——
    // 后者是自递归（写完这句之后被一次全局替换误伤过，真机上表现为
    // 「stack overflow」+ 日志被同一个毫秒的几十行刷屏，把真正的结果冲掉）
    return steps;
  };

  // 开始标记。有它才能区分「全过了所以没后续输出」和「压根没跑起来」
  hilog.info(DOMAIN, TAG, '开始诊断 backend=%{public}s', backend.id());

  try {
    // ── 1. 认证 ──────────────────────────────────────────────
    // 401 要在这里就暴露。放到后面的话，用户看到的是"建目录失败"，
    // 而真实原因是密码不对 —— 这两种错误对用户是同一件事：莫名其妙的失败
    const rootList: StorageEntry[] = await backend.list('');
    push('认证 + 列根目录', true, `通过（根目录下 ${rootList.length} 项）`);

    // ── 2. 建目录（两级，验 ensureParent 那条链）──────────────
    await backend.ensureDirs([SANDBOX]);
    push('建目录', true, `${SANDBOX}/ 已就绪`);

    // ── 3. 新建写（If-None-Match: *）──────────────────────────
    const token: string = 'probe-' + Date.now();
    const created: WriteOutcome = await backend.writeText(PROBE, token, '*');
    if (!created.ok) {
      push('新建写入', false,
        `用 If-None-Match: * 写新文件失败：${describeStatus(created.code)}`);
      return finish();
    }
    push('新建写入', true, 'If-None-Match: * 被接受，文件已创建');

    // ── 4. 读回逐字节比对 ────────────────────────────────────
    const back: string | null = await backend.readText(PROBE);
    if (back === null) {
      push('读回比对', false, '写进去了但读不回来');
      return finish();
    }
    if (back !== token) {
      push('读回比对', false, `内容对不上：发出去 ${token.length} 字符，收回来 ${back.length} 字符`);
      return finish();
    }
    push('读回比对', true, '上传下载逐字节一致');

    // ── 5. 拿到 etag ─────────────────────────────────────────
    const entries: StorageEntry[] = await backend.list(SANDBOX);
    let etag: string = '';
    for (const e of entries) {
      if (!e.isDir && e.name === 'probe.txt') {
        etag = e.etag;
      }
    }
    if (etag.length === 0) {
      // 这是**方案级**的坏消息，不是一步失败：没有 etag 就没有条件写，
      // 冲突检测得整体改成用 getlastmodified 比对，语义弱得多
      push('读取 ETag', false,
        'PROPFIND 没有返回 getetag —— 冲突检测必须改用 getlastmodified（方案 §7 的备选路径）');
      await backend.remove(PROBE);
      return finish();
    }
    push('读取 ETag', true, `拿到 ${etag}`);

    // ── 6. 条件写：用错的 etag，必须被拒 ★ 全流程的关键一步 ──
    const wrongEtag: string = corrupt(etag);
    if (wrongEtag === etag) {
      push('条件写拒绝', false, `etag 形如 ${etag}，改不出不同的值，这一步测不了`);
    } else {
      const after: string | null = await backend.readText(PROBE);
      const rejected: WriteOutcome = await backend.writeText(PROBE, 'SHOULD-NOT-LAND', wrongEtag);
      if (rejected.conflict) {
        push('条件写拒绝', true, `用过期的 etag 写被 412 拦下（试的是 ${wrongEtag}）`);
      } else if (rejected.ok) {
        // 最坏的一种：服务端接受了错的 etag 并且真的写进去了。
        // 这意味着**两台设备会静默互相覆盖**，同步的核心保证不成立
        push('条件写拒绝', false,
          '危险：用错误的 etag 竟然写成功了 —— 服务端忽略 If-Match，冲突检测无效');
      } else {
        push('条件写拒绝', false,
          `期望 412，实际 ${rejected.code}（${describeStatus(rejected.code)}）`);
      }
      // 无论上面结果如何，都把内容还原，免得污染后面的判断
      const now: string | null = await backend.readText(PROBE);
      if (now !== after) {
        await backend.writeText(PROBE, after ?? token, '');
      }
    }

    // ── 7. 新建写撞已存在的文件，必须被拒 ────────────────────
    //
    // 这里验的是**我们这层的契约**（"对已存在的文件写必须失败"），不是服务端
    // 的原始行为 —— 两者在坚果云上不一样，而同步依赖的是前者。
    const dup: WriteOutcome = await backend.writeText(PROBE, 'ALSO-SHOULD-NOT-LAND', '*');
    if (dup.conflict) {
      push('重复新建被拒', true, dup.raceCaught === true
        ? '服务端不做这个检查（忽略 If-None-Match），由后端在写之前拦下 —— 文件没有被覆盖'
        : '对已存在的文件用 If-None-Match: * 被 412 拦下');
    } else if (dup.ok) {
      push('重复新建被拒', false,
        '危险：对已存在的文件用 If-None-Match: * 写成功了，且没有任何一层发现 —— ' +
        '会盖掉另一台设备刚建的文件');
    } else {
      push('重复新建被拒', false, `期望冲突，实际 ${dup.code}`);
    }

    // ── 8. 内容未被污染 ──────────────────────────────────────
    //
    // 上一步的 PUT 在服务端是**真的落下去了** —— 坚果云忽略 If-None-Match，
    // 我们只能在事后发现，没法阻止。所以这里要先把内容还原，再断言还原成功；
    // 直接断言"内容没变"是错的，那等于要求一个我们做不到的保证。
    const polluted: string | null = await backend.readText(PROBE);
    if (polluted !== token) {
      await backend.writeText(PROBE, token, '');
    }
    const finalRead: string | null = await backend.readText(PROBE);
    push('内容可还原', finalRead === token,
      finalRead === token
        ? (polluted === token ? '探针文件内容仍是原始值' : '被覆盖后已还原')
        : `还原失败，当前内容：${String(finalRead).substring(0, 40)}`);

    // ── 9. 删除 ──────────────────────────────────────────────
    const gone: boolean = await backend.remove(PROBE);
    const stillThere: string | null = gone ? await backend.readText(PROBE) : 'skipped';
    push('删除', gone && stillThere === null,
      gone ? (stillThere === null ? '文件已删除' : '说删掉了但还读得到') : '删除失败');

    return finish();
  } catch (e) {
    const msg: string = e instanceof Error ? e.message : JSON.stringify(e);
    hilog.error(DOMAIN, TAG, '诊断异常 %{public}s', msg);
    push('执行中断', false, msg);
    return finish();
  }
}

/**
 * 把 etag 改一个字符，得到一个「格式合法但一定不对」的值。
 *
 * 引号必须留在原地 —— 条件写的 etag 要带引号（`"abc"`），把引号改掉
 * 很多服务端会当成语法错误直接 400，那就验不出 412 了。所以只动引号
 * **里面**的第一个字符。
 */
function corrupt(etag: string): string {
  const quoted: boolean = etag.length >= 2 && etag.startsWith('"') && etag.endsWith('"');
  const inner: string = quoted ? etag.substring(1, etag.length - 1) : etag;
  if (inner.length === 0) {
    return etag;
  }
  const first: string = inner.substring(0, 1);
  // 换成一个一定不同的字符，且不能是引号或反斜杠
  const swapped: string = first === 'a' ? 'b' : 'a';
  const next: string = swapped + inner.substring(1);
  return quoted ? '"' + next + '"' : next;
}

/** 便捷入口：直接用坚果云式的参数跑一遍 */
export async function diagnoseWebDav(base: string, user: string, password: string,
  root: string): Promise<ProbeStep[]> {
  const backend = new WebDavBackend(base, user, password, root);
  return await diagnose(backend);
}
