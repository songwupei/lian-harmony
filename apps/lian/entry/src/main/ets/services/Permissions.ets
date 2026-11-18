import { relationalStore } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { RdbManager } from '../db/RdbManager';
import { nowIso } from '../bridge/IdGen';
import { ONLINE } from './Cap';

const TAG: string = 'Permissions';

/** 权限表名。 */
export const PERMISSIONS_TABLE: string = 'lian_permissions';

/**
 * 容器已知的权限项。
 *
 * ## 为什么是这个形状
 *
 * 真版 Capsule 的 `.capsule` 文件里有一张 `app_permissions(permission, reason)`，
 * 拆二进制时看到它种下的两条就是 `network` 和 `ai` —— 所以这两个名字是
 * **格式的一部分**，不是随便起的。
 *
 * `available` 是**容器自己的**能力声明，和应用无关：应用可以要 `ai`，
 * 但当前容器提供不了（HarmonyOS 不向三方应用提供文本生成）。区分开的原因是
 * 界面上要能说清"你拒绝了它"和"这个容器给不了"——那是两回事。
 */
export interface PermissionInfo {
  id: string;
  /** 在授权界面上给用户看的一句话。 */
  reason: string;
  /** 容器能不能真的提供这项能力。 */
  available: boolean;
}

/**
 * `network` 的可用性跟着**构建能力位**走（见 `services/Cap.ets`）。
 *
 * 纯本地回退线（`ONLINE = false`，1.0.5 的 harmony-market）没有 INTERNET
 * 权限 —— 页面里的请求一个都发不出去。这时候还把「访问网络」显示成一个
 * 能拨的开关，等于对用户撒谎：拨过去也不会发生任何事。显示成"容器提供不了"
 * 才是实话，和 `ai` 同一个形制。1.1.0 起市场版是 ONLINE=true，这个开关
 * 真实可用（默认关闭，由用户逐项授予）。
 *
 * 它同时也是**审计口径**：提审包里这张表的 available 位和 `module.json5`
 * 的权限清单必须对得上，两边一起看才是"这个容器能做什么"。
 */
export const KNOWN_PERMISSIONS: PermissionInfo[] = [
  { id: 'network', reason: '访问网络', available: ONLINE },
  { id: 'ai', reason: '使用 AI 功能', available: false }
];

/** 权限 id → 中文说明。未知权限原样返回 id。 */
export function describePermission(id: string): string {
  for (let i = 0; i < KNOWN_PERMISSIONS.length; i++) {
    if (KNOWN_PERMISSIONS[i].id === id) {
      return KNOWN_PERMISSIONS[i].reason;
    }
  }
  return id;
}

/** 容器能不能提供这项能力。未知权限一律"不能"——不认识的就不该放行。 */
export function isAvailable(id: string): boolean {
  for (let i = 0; i < KNOWN_PERMISSIONS.length; i++) {
    if (KNOWN_PERMISSIONS[i].id === id) {
      return KNOWN_PERMISSIONS[i].available;
    }
  }
  return false;
}

/** 某个应用当前的一条权限。 */
export interface GrantRow {
  permission: string;
  reason: string;
  granted: boolean;
  /** 空串表示还没问过用户 */
  askedAt: string;
}

/**
 * 应用的权限状态。
 *
 * ## 一条规则贯穿全局：**用户做过的决定，应用改不了**
 *
 * 应用通过 `meta.injectUi(html, permissions)` 声明它要什么。这个声明只能
 * **新增**行，**不能**把一条已经问过用户的权限改回 `granted = 0`（那是
 * "撤回"）也不能改成 `1`（那是"自己给自己授权"）。所以写入一律走
 * `INSERT OR IGNORE`，和真版对 `app_permissions` 的处理一致。
 *
 * ## 为什么查询要同步
 *
 * CSP 是在 `onInterceptRequest` 里拼进响应的，那个回调**必须同步返回** ——
 * 异步拿不到值就没法拼响应头。所以读权限走 `querySqlSync`。
 */
export class Permissions {
  private db: RdbManager;

  constructor(db: RdbManager) {
    this.db = db;
  }

  /**
   * 记下应用声明的权限。**已存在的一行不动。**
   *
   * 返回本次**新增**的权限 id（需要问用户的那些）。
   */
  async declare(appId: string, ids: string[], reason: string): Promise<string[]> {
    const added: string[] = [];
    for (let i = 0; i < ids.length; i++) {
      const id: string = ids[i];
      if (id.length === 0) {
        continue;
      }
      try {
        const before: number = await this.countOf(appId, id);
        await this.db.require().executeSql(
          `INSERT OR IGNORE INTO ${PERMISSIONS_TABLE} ` +
          `(app_id, permission, reason, granted, asked_at) VALUES (?, ?, ?, 0, NULL)`,
          [appId, id, reason.length > 0 ? reason : describePermission(id)]);
        if (before === 0) {
          added.push(id);
        }
      } catch (err) {
        hilog.warn(0x0000, TAG, '记录权限失败 %{public}s/%{public}s: %{public}s',
          appId, id, JSON.stringify(err));
      }
    }
    return added;
  }

  /**
   * 用户做了决定。这是**唯一**能改 `granted` 的入口。
   *
   * ## 必须是 UPSERT，不能是 UPDATE
   *
   * 从没声明过的权限**在表里没有行** —— 而界面上它是显示出来的：应用没调过
   * `injectUi`，但 `network` 默认放行，`AppPermissions.merge()` 会合成一行
   * 给它看（界面和 `grantedSync` 的语义必须一致，否则开关的位置就是假的）。
   *
   * 这种情况下 `UPDATE` 匹配 0 行、**静默什么都不做**。用户点了开关、
   * 界面刷新、开关又弹回去 —— 真机上就是这么表现的，而且不看数据库
   * 完全不知道是哪一层的问题（没有报错、没有日志）。
   *
   * 所以走 `ON CONFLICT DO UPDATE`：有行就改，没行就建。
   */
  async decide(appId: string, permission: string, granted: boolean): Promise<void> {
    await this.db.require().executeSql(
      `INSERT INTO ${PERMISSIONS_TABLE} ` +
      `(app_id, permission, reason, granted, asked_at) VALUES (?, ?, ?, ?, ?) ` +
      `ON CONFLICT(app_id, permission) DO UPDATE SET ` +
      `granted = excluded.granted, asked_at = excluded.asked_at`,
      [appId, permission, describePermission(permission),
        granted ? 1 : 0, nowIso()]);
  }

  /** 全部权限行，按权限名排序。授权界面和"应用信息"用它。 */
  async listOf(appId: string): Promise<GrantRow[]> {
    const out: GrantRow[] = [];
    try {
      const rs: relationalStore.ResultSet = await this.db.require().querySql(
        `SELECT permission, reason, granted, asked_at FROM ${PERMISSIONS_TABLE} ` +
        `WHERE app_id = ? ORDER BY permission`, [appId]);
      try {
        while (rs.goToNextRow()) {
          const asked: string = rs.getString(rs.getColumnIndex('asked_at'));
          out.push({
            permission: rs.getString(rs.getColumnIndex('permission')),
            reason: rs.getString(rs.getColumnIndex('reason')),
            granted: rs.getLong(rs.getColumnIndex('granted')) !== 0,
            askedAt: asked === null ? '' : asked
          });
        }
      } finally {
        rs.close();
      }
    } catch (err) {
      hilog.warn(0x0000, TAG, '读权限失败 %{public}s: %{public}s',
        appId, JSON.stringify(err));
    }
    return out;
  }

  /**
   * 实际生效的权限集合。**同步** —— CSP 在 `onInterceptRequest` 里拼，
   * 那个回调必须同步返回，异步拿不到值就拼不了响应头。
   *
   * ## 「没问过的算给」是**有意的宽松**，不是疏忽
   *
   * 这套机制是后加的。已经装在设备上的应用 —— 电梯游戏、Capsule Notes、
   * 两份 bento 文档 —— 权限表里**一行都没有**。默认拒绝的话，它们会在
   * 这次更新后**突然断网**，而且是"以前好好的，更新完就打不开了"这种
   * 最难查的回归。
   *
   * 所以规则是：**显式拒绝过的才算拒绝，没问过的一律放行。**
   *
   * 代价要说清楚：**在用户真的做过一次选择之前，`network` 上的 CSP 约束
   * 是空转的。** 它现在保证的是"用户拒绝之后真的会断"，不是"默认就断"。
   * 等授权界面做出来、用户点过一次，这个默认值的影响就自然消失了。
   *
   * **要收紧成"默认拒绝"只需改这个函数** —— 但必须同时做迁移
   * （给已装应用补上授权），否则就是上面那个回归。
   *
   * 另外：`available === false` 的权限永远不放行。应用可以要 `ai`，
   * 但容器提供不了 —— 给了等于开一张空头支票，比拒绝更糟。
   */
  grantedSync(appId: string): Set<string> {
    const denied: Set<string> = new Set<string>();
    try {
      const rs: relationalStore.ResultSet = this.db.require().querySqlSync(
        `SELECT permission FROM ${PERMISSIONS_TABLE} ` +
        `WHERE app_id = ? AND granted = 0 AND asked_at IS NOT NULL`, [appId]);
      try {
        while (rs.goToNextRow()) {
          denied.add(rs.getString(rs.getColumnIndex('permission')));
        }
      } finally {
        rs.close();
      }
    } catch (err) {
      // 读不出来时**不**拒绝任何权限 —— 权限查询失败不该让应用断网。
      // 反过来（失败即拒绝）会把一次数据库抖动放大成"应用突然打不开"。
      hilog.warn(0x0000, TAG, '同步读权限失败 %{public}s: %{public}s',
        appId, JSON.stringify(err));
    }

    const out: Set<string> = new Set<string>();
    for (let i = 0; i < KNOWN_PERMISSIONS.length; i++) {
      const p: PermissionInfo = KNOWN_PERMISSIONS[i];
      if (p.available && !denied.has(p.id)) {
        out.add(p.id);
      }
    }
    return out;
  }

  private async countOf(appId: string, permission: string): Promise<number> {
    const rs: relationalStore.ResultSet = await this.db.require().querySql(
      `SELECT COUNT(*) AS n FROM ${PERMISSIONS_TABLE} ` +
      `WHERE app_id = ? AND permission = ?`, [appId, permission]);
    try {
      return rs.goToNextRow() ? rs.getLong(rs.getColumnIndex('n')) : 0;
    } finally {
      rs.close();
    }
  }
}
