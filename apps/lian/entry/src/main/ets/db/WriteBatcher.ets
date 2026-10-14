import { relationalStore } from '@kit.ArkData';
import { hilog } from '@kit.PerformanceAnalysisKit';

const TAG: string = 'WriteBatcher';

interface PendingOp {
  sql: string;
  args: relationalStore.ValueType[];
  resolve: (n: number) => void;
  reject: (e: Error) => void;
}

/** changes() 读不到时用它表示"影响行数未知"。 */
export const ROWS_UNKNOWN: number = -1;

/**
 * 把同一微任务内的多个写操作合并成一个事务。
 *
 * ## 事务不变量（重要）
 *
 * RdbStore 底下是 SQLite，**不支持嵌套事务** —— 在外层事务里再
 * beginTransaction() 会直接报 "cannot start a transaction within a transaction"。
 * 所以约定：**整个进程里只有 WriteBatcher 有开事务的权力**，其余任何路径
 * 都不许调 beginTransaction / commit。CollectionApi 的所有写操作必须走 submit()。
 *
 * 文档 §13.1.4 把这条列为待验证的开放问题，答案是确定的不支持。
 *
 * ## 影响行数
 *
 * `changes()` 返回的是**最近一条** DML 影响的行数，不是事务累计值。所以必须在
 * 每条语句执行后立刻读一次，不能在事务末尾统一读。RdbStore 的 update/delete
 * 方法本身会返回行数，但它们只接受 RdbPredicates（列名=值），表达不了
 * json_extract 条件，所以这里只能走裸 SQL + changes()。
 */
export class WriteBatcher {
  private store: relationalStore.RdbStore;
  private queue: PendingOp[] = [];
  private scheduled: boolean = false;
  /** 串行链：保证批次之间不交叉，flush 等它就是等到落盘 */
  private active: Promise<void> = Promise.resolve();
  private changesUnsupported: boolean = false;
  private committedBatches: number = 0;

  constructor(store: relationalStore.RdbStore) {
    this.store = store;
  }

  /** 已提交的批次数，用于验证合并是否生效（真机断言用）。 */
  get batchCount(): number {
    return this.committedBatches;
  }

  /**
   * 提交一个写操作，返回影响行数。
   * 不立刻执行 —— 攒到当前微任务结束再一起进事务。
   */
  submit(sql: string, args: relationalStore.ValueType[]): Promise<number> {
    const p: Promise<number> = new Promise<number>(
      (resolve: (n: number) => void, reject: (e: Error) => void) => {
        this.queue.push({ sql: sql, args: args, resolve: resolve, reject: reject });
      });
    if (!this.scheduled) {
      this.scheduled = true;
      // ArkTS 没有 queueMicrotask，但空 resolve 的 then 回调本身就是在
      // 微任务队列里跑的 —— 语义等价：当前同步代码块里的所有 submit 都会
      // 先入队，等这一轮同步执行结束才合并成一批。
      Promise.resolve().then(() => {
        this.runBatch();
      });
    }
    return p;
  }

  /**
   * 读操作前调用：把还在队列里的写操作推下去并等它落盘。
   * 不 flush 的话，应用"写一条马上读列表"会读到旧数据。
   */
  async flush(): Promise<void> {
    while (this.queue.length > 0) {
      this.runBatch();
      await this.active;
    }
    await this.active;
  }

  private runBatch(): void {
    this.scheduled = false;
    if (this.queue.length === 0) {
      return;
    }
    const batch: PendingOp[] = this.queue;
    this.queue = [];
    // 链在后面，而不是替换：否则 flush 会丢掉对前一批的等待
    this.active = this.active.then(() => this.execute(batch));
  }

  private async execute(batch: PendingOp[]): Promise<void> {
    let begun: boolean = false;
    try {
      this.store.beginTransaction();
      begun = true;
      for (let i = 0; i < batch.length; i++) {
        const op: PendingOp = batch[i];
        await this.store.executeSql(op.sql, op.args);
        op.resolve(await this.readChanges());
      }
      this.store.commit();
      this.committedBatches++;
    } catch (err) {
      if (begun) {
        try {
          this.store.rollBack();
        } catch (rbErr) {
          hilog.error(0x0000, TAG, '回滚失败: %{public}s', JSON.stringify(rbErr));
        }
      }
      const e: Error = err instanceof Error ? err : new Error(JSON.stringify(err));
      hilog.error(0x0000, TAG, '批次失败，已回滚 %{public}d 条: %{public}s',
        batch.length, e.message);
      for (let i = 0; i < batch.length; i++) {
        batch[i].reject(e);
      }
    }
  }

  /**
   * 读最近一条 DML 的影响行数。
   * 若这台设备的 SQLite 不可用（理论上不会），退化成 ROWS_UNKNOWN 而不是让整个
   * 批次回滚 —— 行数不准总好过写不进去。
   *
   * ## ⚠️ 2026-10-14 模拟器实测：这个数**恒为 0**
   *
   * 下面 `querySql('SELECT changes() AS n')` 在真机上拿到的是 0，而同一批里
   * 的 INSERT 明明写进去了（证据：全新沙箱导入 7 行 → 库里 7 行、计数 0）。
   * 原因：`changes()` 是**按连接**计的，而 RDB 的读走连接池里另一条连接 ——
   * 它上面没有刚发生的那条 DML。
   *
   * 所以**别拿这个返回值做判断**。同步与备份两条路已经改成"提交了多少行"
   * （见 `LocalStore.applyRows`）；这里保留原样是因为
   * `CollectionApi.update/remove` 还在把它回给 H5 应用，那两处的修正要先
   * 定下"匹配行数 vs 实际改动行数"的口径（记在 TODO.md 的 1.0.5 一节）。
   */
  private async readChanges(): Promise<number> {
    if (this.changesUnsupported) {
      return ROWS_UNKNOWN;
    }
    try {
      const rs: relationalStore.ResultSet = await this.store.querySql('SELECT changes() AS n');
      try {
        if (rs.goToFirstRow()) {
          return rs.getLong(rs.getColumnIndex('n'));
        }
        return ROWS_UNKNOWN;
      } finally {
        rs.close();
      }
    } catch (err) {
      this.changesUnsupported = true;
      hilog.warn(0x0000, TAG, 'changes() 不可用，影响行数将返回 -1: %{public}s',
        JSON.stringify(err));
      return ROWS_UNKNOWN;
    }
  }
}
