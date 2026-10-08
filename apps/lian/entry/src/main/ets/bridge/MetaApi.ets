import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { fileIo as fs } from '@kit.CoreFileKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { errMessage, fail, ok, optString, parseEnvelope, reqString } from './Payload';
import { newId, nowIso } from './IdGen';
import { AppRegistry } from '../services/AppRegistry';
import { Permissions, isAvailable } from '../services/Permissions';
import { SyncState, metaTsKey } from '../services/sync/SyncState';

const TAG: string = 'MetaApi';

/**
 * 原子写一个文本文件（临时文件 + fsync + rename）。
 *
 * 和 `BentoUpdater.writeText` 同一个理由：直接 TRUNC 写原文件的话，写到一半
 * 进程被杀或磁盘满，**应用的界面就变成半截**。`injectUi` 写入的正是应用
 * 的入口 HTML，截断之后它连打开都打不开了。
 *
 * `fsync` 不能省 —— rename 只保证目录项切换原子，不保证数据落盘。
 */
function writeAtomic(path: string, text: string): void {
  const tmp: string = `${path}.tmp`;
  const f = fs.openSync(tmp, fs.OpenMode.READ_WRITE | fs.OpenMode.CREATE | fs.OpenMode.TRUNC);
  try {
    fs.writeSync(f.fd, text);
    fs.fsyncSync(f.fd);
  } finally {
    fs.closeSync(f);
  }
  fs.renameSync(tmp, path);
}

/**
 * 应用的键值对存储（界面偏好、schema 版本这类零散状态）。
 *
 * 每个应用一个 Preferences 文件，文件名就是 appId —— 天然隔离，
 * 且不需要自己处理命名冲突。
 *
 * 存的一律是字符串。`meta.get('schemaVersion')` 拿到的是 `'2'` 不是 `2`，
 * 应用要比较时自己 parseInt —— 文档 §7.3 的迁移示例里就是这么写的。
 */
export class MetaApi {
  private context: common.Context;
  private registry: AppRegistry;
  private perms: Permissions;
  private cache: Map<string, preferences.Preferences> = new Map<string, preferences.Preferences>();

  constructor(context: common.Context, registry: AppRegistry, perms: Permissions) {
    this.context = context;
    this.registry = registry;
    this.perms = perms;
  }

  private async storeOf(appId: string): Promise<preferences.Preferences> {
    const hit: preferences.Preferences | undefined = this.cache.get(appId);
    if (hit !== undefined) {
      return hit;
    }
    const opts: preferences.Options = { name: appId };
    const store: preferences.Preferences = await preferences.getPreferences(this.context, opts);
    this.cache.set(appId, store);
    return store;
  }

  /**
   * 读出**全部**键值，返回一个对象。
   *
   * 这一条是照真 API 改的：`capsule.meta.get()` **不收参数**，一次给整个
   * 对象。原来那个要求必传 key 的版本会让按真 API 写的应用直接报错，
   * 而报错信息指向"参数不对"，看不出是签名本身不一样。
   *
   * 需要单个键的旧写法（`meta.get('schemaVersion')`）在垫片层已经改成
   * 取整个对象再读字段 —— 应用侧不用改。
   */
  async getAll(appId: string): Promise<string> {
    try {
      return ok(JSON.stringify(await this.readAll(appId)));
    } catch (err) {
      return fail('meta.get', errMessage(err));
    }
  }

  /** 读出全部键值，原样给一个字符串映射。`getAll` 和同步都走它 */
  private async readAll(appId: string): Promise<Record<string, string>> {
    const store: preferences.Preferences = await this.storeOf(appId);
    // getAll 声明返回 Object（SDK 里就是这么写的），实际是一个键值映射。
    // 不强转的话 ArkTS 不会让我们索引它。
    const all: Record<string, preferences.ValueType> =
      await store.getAll() as Record<string, preferences.ValueType>;
    const out: Record<string, string> = {};
    const keys: string[] = Object.keys(all);
    for (let i = 0; i < keys.length; i++) {
      const v: preferences.ValueType = all[keys[i]];
      out[keys[i]] = typeof v === 'string' ? v as string : String(v);
    }
    return out;
  }

  /* ---------------- 同步用的入口 ----------------
   *
   * 同步引擎**必须**通过这些方法读写 meta，不要自己去
   * `preferences.getPreferences()` 开一份。
   *
   * 原因是上面那个 `cache`：`storeOf` 把每个应用的 Preferences 实例缓存在
   * 一个 Map 里。同步引擎另开一个实例去写，**缓存里那份不会更新** ——
   * 于是应用调 `meta.get()` 会一直读到旧值，直到进程重启。
   * 表现是"同步完了，应用还是按老设置跑"，而且重启一次就好了，极难归因。
   */

  /** 同步用：拿全部键值（原始映射，不套信封） */
  async rawGetAll(appId: string): Promise<Record<string, string>> {
    return await this.readAll(appId);
  }

  /**
   * 同步用：批量落地。`puts` 要写的，`deletes` 要删的。
   *
   * 一次 flush 而不是每个键一次 —— 合并的结果可能有几十个键，
   * 每个都 flush 一遍既慢又没必要。
   */
  async rawApply(appId: string, puts: Record<string, string>, deletes: string[]): Promise<void> {
    const store: preferences.Preferences = await this.storeOf(appId);
    const putKeys: string[] = Object.keys(puts);
    for (let i = 0; i < putKeys.length; i++) {
      await store.put(putKeys[i], puts[putKeys[i]]);
    }
    for (let i = 0; i < deletes.length; i++) {
      await store.delete(deletes[i]);
    }
    await store.flush();
  }

  /** 写一个键。payload: `{ key, value }`，value 非字符串时会被转成字符串。 */
  async set(appId: string, payloadJson: string): Promise<string> {
    try {
      const p: Record<string, Object> = parseEnvelope(payloadJson);
      const key: string = reqString(p, 'key');
      const raw: Object = p['value'];
      const value: string = typeof raw === 'string' ? raw as string : JSON.stringify(raw);
      const store: preferences.Preferences = await this.storeOf(appId);
      await store.put(key, value);
      await store.flush();          // 不 flush 的话进程被杀就丢了

      /*
       * 记影子时间戳。
       *
       * 应用自己的 preferences 里**没有任何时间信息** —— 同步层拿不到
       * "这个键是什么时候写的"，LWW 就无从谈起（两边都有这个键时判不出谁新）。
       * 所以容器另存一份，放在自己的 store 里。
       *
       * **绝不能塞进应用那个 preferences 文件**（比如造一个 `_t:key`）——
       * `meta.get()` 是把整个对象交给应用的，多出来的键应用看得见，
       * 有把应用写挂的风险。
       */
      await SyncState.put(metaTsKey(appId, key), nowIso());
      return ok('true');
    } catch (err) {
      return fail('meta.set', errMessage(err));
    }
  }

  /**
   * 应用把自己的界面交给宿主，同时声明它需要哪些权限。
   * payload: `{ html, permissions: string[] }`
   *
   * ## 界面写入后**下次打开生效**
   *
   * 不立刻替换当前页面：调用它的应用正在运行，当场换掉 DOM 会让它手里的
   * 元素引用全部失效 —— 那是一种"函数返回成功、应用接着就崩"的失败。
   *
   * ## 权限只增不改
   *
   * 走 `Permissions.declare()`，它对已存在的行不动作。应用**不能**通过
   * 反复调用把自己"授权"，也不能把用户拒绝过的权限撤回重问 ——
   * 那两件事都只能由用户做。
   *
   * ## 返回值
   *
   * `{ newPermissions, unavailable }`：
   *   · `newPermissions` —— 这次新声明、需要问用户的
   *   · `unavailable` —— 应用要了但**容器根本给不了**的
   *
   * 分开返回是因为应用该做的反应不一样：前者是"等用户点"，后者是
   * "现在就该走降级路径，别等了"。
   */
  async injectUi(appId: string, payloadJson: string): Promise<string> {
    try {
      const p: Record<string, Object> = parseEnvelope(payloadJson);
      const html: string = reqString(p, 'html');
      if (html.length === 0) {
        return fail('meta.injectUi', '界面内容是空的');
      }

      // ---- 1. 写界面 ----
      const path: string = `${this.registry.appDirOf(appId)}/index.html`;
      writeAtomic(path, html);

      // ---- 2. 记权限（只增不改）----
      const raw: Object = p['permissions'];
      const ids: string[] = [];
      if (Array.isArray(raw)) {
        const arr: Object[] = raw as Object[];
        for (let i = 0; i < arr.length; i++) {
          if (typeof arr[i] === 'string') {
            ids.push(arr[i] as string);
          }
        }
      }
      const added: string[] = await this.perms.declare(appId, ids, '');

      // ---- 3. 挑出容器给不了的 ----
      const unavailable: string[] = [];
      for (let i = 0; i < ids.length; i++) {
        if (!isAvailable(ids[i])) {
          unavailable.push(ids[i]);
        }
      }

      hilog.info(0x0000, TAG,
        'injectUi %{public}s: 新权限 %{public}d 项，容器给不了 %{public}d 项',
        appId, added.length, unavailable.length);
      return ok(JSON.stringify({
        newPermissions: added,
        unavailable: unavailable
      }));
    } catch (err) {
      return fail('meta.injectUi', errMessage(err));
    }
  }

  /** 删一个键。payload: `{ key }` */
  async remove(appId: string, payloadJson: string): Promise<string> {
    try {
      const p: Record<string, Object> = parseEnvelope(payloadJson);
      const key: string = reqString(p, 'key');
      const store: preferences.Preferences = await this.storeOf(appId);
      await store.delete(key);
      await store.flush();
      // 删也要记时间戳：**这个键的墓碑靠它传播**。
      // 值没了但时间戳还在，另一台设备才不会拿它自己那份旧值把它覆盖回来。
      // 见 SyncMerge.parseSnapshot 里还原删除键那一段。
      await SyncState.put(metaTsKey(appId, key), nowIso());
      return ok('true');
    } catch (err) {
      return fail('meta.remove', errMessage(err));
    }
  }
}
