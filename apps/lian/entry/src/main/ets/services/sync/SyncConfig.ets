import { common } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { SecretStore, JIANGUOYUN_DAV } from 'lianSync';
import { SyncState } from './SyncState';

const TAG: string = 'SyncConfig';
const DOMAIN: number = 0x0000;

/**
 * 同步功能自己的 preferences 名字。
 *
 * **不和 `Theme` 的 `lian-settings` 混用** —— 那个 store 只有 `colorMode`
 * 一个键，语义干净；而同步配置的生命周期和主题完全不同，将来要"清掉网盘
 * 配置"时两件事塞在一起就只能逐键删，很容易漏掉一个。
 */
const STORE: string = 'lian-sync';

/** 默认服务器。坚果云。用户可改（Nextcloud / 群晖 / 自建都行） */
export const DEFAULT_BASE: string = JIANGUOYUN_DAV;

/** 默认目录名。奁在用户网盘里占的那一块 */
export const DEFAULT_ROOT: string = '奁';

const K_BASE: string = 'dav.base';
const K_USER: string = 'dav.user';
const K_SECRET: string = 'dav.secret';
const K_ROOT: string = 'dav.root';
const K_LAST_AT: string = 'sync.lastAt';

/**
 * 网盘配置。**`secret` 在内存里是明文**，落盘时由 `SecretStore` 加密。
 */
export interface DavConfig {
  /** 服务器地址，例如 https://dav.jianguoyun.com/dav */
  base: string;
  user: string;
  /** 应用密码（坚果云的不是登录密码）。内存中明文 */
  secret: string;
  /** 网盘上的目录名 */
  root: string;
}

/**
 * 网盘配置的存取。底层是 `SyncState` 那个 store。
 *
 * ## 一句话：读不出来的时候要**报错**，不要返回默认值
 *
 * 咿呀毅芽踩过这个坑，而且很难查：`loadDav()` 跑在 preferences 初始化之前，
 * 于是它"优雅降级"返回了一组默认值（空表单）。用户看到的是
 * **「测试连接失败」** —— 一个指向网络的错误，而真实原因是配置压根没读出来。
 *
 * 换了奁这里，同样的时序问题会表现为"明明填过账号，打开又是空的"。所以：
 *
 *   · `init()` 没跑 → **抛异常**（SyncState 负责），不返回默认值
 *   · 解密失败     → **抛异常**，不返回空密码
 */
export class SyncConfig {
  /** 由 `LianHost.init()` 调用。**必须在任何 load/save 之前** */
  static async init(context: common.Context): Promise<void> {
    await SyncState.open(context, STORE);
  }

  /**
   * 读配置。**没配过返回 null** —— 和"读了但读不出来"是两件事：
   * 前者是正常的首次使用，后者会抛。
   */
  static async load(): Promise<DavConfig | null> {
    const base: string = await SyncState.get(K_BASE);
    const user: string = await SyncState.get(K_USER);
    const root: string = await SyncState.get(K_ROOT);
    const stored: string = await SyncState.get(K_SECRET);

    // 一个都没写过 = 首次使用
    if (base.length === 0 && user.length === 0 && stored.length === 0) {
      return null;
    }

    // 解密失败会抛 —— 让它抛出去。返回空密码的话，用户看到的是"密码不对"，
    // 而真正的原因在 Huks 那边，排查方向完全错了
    const secret: string = stored.length > 0 ? await SecretStore.decrypt(stored) : '';
    return {
      base: base.length > 0 ? base : DEFAULT_BASE,
      user,
      secret,
      root: root.length > 0 ? root : DEFAULT_ROOT
    };
  }

  /** 存配置。密码在这里加密 —— 调用方只管给明文 */
  static async save(cfg: DavConfig): Promise<void> {
    await SyncState.put(K_BASE, cfg.base.trim());
    await SyncState.put(K_USER, cfg.user.trim());
    await SyncState.put(K_ROOT, cfg.root.trim().length > 0 ? cfg.root.trim() : DEFAULT_ROOT);
    await SyncState.put(K_SECRET,
      cfg.secret.length > 0 ? await SecretStore.encrypt(cfg.secret) : '');
    // **绝不把 cfg.secret 写进日志** —— 日志是要给人看、给工具抓的
    hilog.info(DOMAIN, TAG, '已保存网盘配置：%{public}s @ %{public}s/%{public}s',
      cfg.user, cfg.base, cfg.root);
  }

  /**
   * 配好了没有。
   *
   * 判据是「三个字段都非空」而不是「有 dav.base 这个键」—— 用户可能填了一半
   * 就退出去了，那种状态不该被当成"已配置"，否则自动同步会拿着空密码去连。
   */
  static async isConfigured(): Promise<boolean> {
    const cfg: DavConfig | null = await SyncConfig.load();
    if (cfg === null) {
      return false;
    }
    return cfg.base.length > 0 && cfg.user.length > 0 && cfg.secret.length > 0;
  }

  /** 上次同步完成的时间（ISO）。从没成功同步过时是空串 */
  static async lastSyncAt(): Promise<string> {
    return await SyncState.get(K_LAST_AT);
  }

  static async setLastSyncAt(iso: string): Promise<void> {
    await SyncState.put(K_LAST_AT, iso);
  }

  /**
   * 清掉全部同步状态（配置 + 影子时间戳 + 账本）。
   *
   * **不动网盘上的数据。** 用户想的是"这台设备不再同步了"，不是"把我的云端
   * 备份删了" —— 后者必须是一个明确、单独的动作，不能藏在"关闭同步"里。
   */
  static async clear(): Promise<void> {
    await SyncState.clear();
    hilog.info(DOMAIN, TAG, '已清除本机同步状态（云端数据未动）');
  }
}
