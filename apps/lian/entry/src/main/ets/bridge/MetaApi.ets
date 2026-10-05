import { preferences } from '@kit.ArkData';
import { common } from '@kit.AbilityKit';
import { errMessage, fail, ok, optString, parseEnvelope, reqString } from './Payload';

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
  private cache: Map<string, preferences.Preferences> = new Map<string, preferences.Preferences>();

  constructor(context: common.Context) {
    this.context = context;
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

  /** 读一个键。payload: `{ key }`，不存在返回 null。 */
  async get(appId: string, payloadJson: string): Promise<string> {
    try {
      const p: Record<string, Object> = parseEnvelope(payloadJson);
      const key: string = reqString(p, 'key');
      const store: preferences.Preferences = await this.storeOf(appId);
      const exists: boolean = await store.has(key);
      if (!exists) {
        return ok('null');
      }
      const v: preferences.ValueType = await store.get(key, '');
      return ok(JSON.stringify(typeof v === 'string' ? v : String(v)));
    } catch (err) {
      return fail('meta.get', errMessage(err));
    }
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
      return ok('true');
    } catch (err) {
      return fail('meta.set', errMessage(err));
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
      return ok('true');
    } catch (err) {
      return fail('meta.remove', errMessage(err));
    }
  }
}
