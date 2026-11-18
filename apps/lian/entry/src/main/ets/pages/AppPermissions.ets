import { router } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { Lacquer } from '../components/Tokens';
import { LianHost } from '../services/LianHost';
import { ONLINE } from '../services/Cap';
import { GrantRow, KNOWN_PERMISSIONS, PermissionInfo, isAvailable } from '../services/Permissions';

const TAG: string = 'AppPermissions';

/**
 * 一个应用的权限开关。
 *
 * ## 这个页面为什么必须存在
 *
 * CSP 那套机制是真在跑的（真机验过：`network` 关掉 → `connect-src 'none'`
 * → 应用在浏览器层面发不出请求）。但**在做出这个页面之前，用户没有任何
 * 办法关掉它** —— 等于装了个断路器却没装拉杆。
 *
 * 所以这一页不是"设置界面"，它是让权限模型**完整**的那一半。
 *
 * ## 文案要诚实
 *
 * 说"关闭后应用将无法访问网络"是不够的 —— 用户没法判断这是"建议"
 * 还是"真的"。这里写清楚是**浏览器层面拦截**，因为那正是实现方式，
 * 也是用户唯一需要知道的区别。
 */
@Entry
@Component
struct AppPermissions {
  @State appId: string = '';
  @State appName: string = '';
  @State rows: GrantRow[] = [];
  @State loading: boolean = true;

  /**
   * 宽屏版心。两个默认值都是窄屏 —— 万一断点没广播到，退化成**改动前的版式**，
   * 而不是退化成坏的平板版式。
   *
   * `vpWidth` 必须由 @StorageProp 持有，不能只在 sidePad() 里现读 AppStorage：
   * 得有人通知这次重绘，折叠展开/转屏时留白才会当场跟着变。
   */
  @StorageProp('lianLayoutWide') layoutWide: boolean = false;
  @StorageProp('lianWindowVpWidth') vpWidth: number = 0;

  /**
   * 根节点的左右留白：宽屏时加大到「版心居中」的宽度，窄屏原样返回 GUTTER。
   *
   * ## 为什么改 padding，而不是加一层限宽容器
   *
   * ① **零结构改动** —— 不新增包裹 Column、不动根的 alignItems，将来有人加一个
   *    不是 width('100%') 的子节点，也不会在手机上突然跑到中间；
   * ② **表头顺带一起限宽**，后退按钮落在版心边上而不是窗口边上；
   * ③ **背景仍然满出血** —— 根还是 width('100%')，漆底色铺满平板，
   *    不会在限宽容器外围留一圈没上色的边；
   * ④ **手机上算术上完全相同** —— layoutWide 为假时返回 GUTTER，
   *    就是改动前那个对象字面量。
   *
   * 这一页宽屏下**仍然是单列**：一行权限的右边那个开关如果被推到
   * 1440vp 之外，用户根本看不出它属于哪一行。限宽正是为了这个。
   */
  private sidePad(): number {
    if (!this.layoutWide) {
      return Lacquer.GUTTER;
    }
    return Math.max(Lacquer.GUTTER,
      Math.round((this.vpWidth - Lacquer.CONTENT_MAX) / 2));
  }

  aboutToAppear(): void {
    const raw: Object | undefined = router.getParams() as Record<string, Object>;
    const params: Record<string, Object> | null =
      (raw === undefined || raw === null) ? null : raw as Record<string, Object>;
    if (params === null) {
      this.loading = false;
      return;
    }
    const id: Object | undefined = params['appId'];
    const name: Object | undefined = params['name'];
    this.appId = typeof id === 'string' ? id as string : '';
    this.appName = typeof name === 'string' ? name as string : '';
    this.reload();
  }

  /**
   * 读出当前的权限行。
   *
   * 先把**容器已知的**权限铺全，再盖上已经记过的状态 —— 而不是只显示
   * 数据库里有的行。理由是：一个从没调用过 `injectUi` 的应用，
   * 表里一行都没有，只按行显示的话这个页面会是空的，用户以为没东西可管，
   * 实际 `network` 正开着。
   */
  private reload(): void {
    if (this.appId.length === 0) {
      this.loading = false;
      return;
    }
    LianHost.get().permissions().listOf(this.appId).then((stored: GrantRow[]) => {
      this.rows = this.merge(stored);
      this.loading = false;
    }).catch((err: BusinessError) => {
      hilog.error(0x0000, TAG, '读权限失败: %{public}s', JSON.stringify(err));
      this.loading = false;
    });
  }

  private merge(stored: GrantRow[]): GrantRow[] {
    const out: GrantRow[] = [];
    for (let i = 0; i < KNOWN_PERMISSIONS.length; i++) {
      const known: PermissionInfo = KNOWN_PERMISSIONS[i];
      let hit: GrantRow | null = null;
      for (let j = 0; j < stored.length; j++) {
        if (stored[j].permission === known.id) {
          hit = stored[j];
          break;
        }
      }
      if (hit !== null) {
        out.push(hit);
      } else {
        // 从没问过 —— 按"默认放行"显示，和 grantedSync 的语义保持一致。
        // 界面和实现不一致的话，用户看到的开关位置就是假的。
        out.push({
          permission: known.id,
          reason: known.reason,
          granted: known.available,
          askedAt: ''
        });
      }
    }
    return out;
  }

  private toggle(row: GrantRow, on: boolean): void {
    LianHost.get().permissions().decide(this.appId, row.permission, on)
      .then(() => {
        this.reload();
      })
      .catch((err: BusinessError) => {
        hilog.error(0x0000, TAG, '写权限失败: %{public}s', JSON.stringify(err));
      });
  }

  @Builder
  header() {
    Row() {
      Text('‹ 返回')
        .fontSize(16)
        .fontColor(Lacquer.INK)
        .padding({ right: 16, top: 12, bottom: 12 })
        .onClick(() => {
          router.back();
        })
      Text(this.appName.length > 0 ? this.appName : '权限')
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor(Lacquer.INK)
        .layoutWeight(1)
        .maxLines(1)
        .textOverflow({ overflow: TextOverflow.Ellipsis })
      Text('  ').width(48)
    }
    .width('100%')
    .margin({ bottom: 8 })
  }

  /** 一条权限：名字 + 说明 + 开关。 */
  @Builder
  row(r: GrantRow) {
    Row() {
      Column() {
        Text(r.permission)
          .fontSize(Lacquer.SIZE_NAME)
          .fontColor(Lacquer.INK)
          .fontWeight(FontWeight.Medium)
        Text(this.reasonOf(r))
          .fontSize(Lacquer.SIZE_BODY)
          .fontColor(Lacquer.INK_MUTED)
          .margin({ top: 4 })
          .width('100%')
      }
      .alignItems(HorizontalAlign.Start)
      .layoutWeight(1)

      if (isAvailable(r.permission)) {
        Toggle({ type: ToggleType.Switch, isOn: r.granted })
          .selectedColor(Lacquer.GILT)
          .onChange((on: boolean) => {
            this.toggle(r, on);
          })
      } else {
        // 容器给不了的：显示成一句话而不是一个永远打不开的开关。
        // 一个点不动的开关只会让人以为是 bug。
        Text('容器提供不了')
          .fontSize(Lacquer.SIZE_LABEL)
          .fontColor(Lacquer.INK_FAINT)
          .margin({ left: 12 })
      }
    }
    .width('100%')
    .alignItems(VerticalAlign.Center)
    .padding(Lacquer.PANEL_PAD)
    .backgroundColor(Lacquer.SURFACE)
    .borderRadius(Lacquer.RADIUS_PANEL)
    .border({ width: 1, color: Lacquer.HAIRLINE })
  }

  /** 说明文案。可用和不可用要说清是两回事。 */
  private reasonOf(r: GrantRow): string {
    if (!isAvailable(r.permission)) {
      return `${r.reason} —— 当前容器不提供这项能力，应用会走降级路径`;
    }
    if (r.permission === 'network') {
      // 不用 markdown 星号强调：ArkUI 的 Text 不渲染 markdown，
      // 写上去只会原样显示一对方括号里的星星
      return '关掉之后应用发不出任何网络请求 —— 容器在浏览器层面拦截，' +
        '不是"建议它别连"。';
    }
    return r.reason;
  }

  build() {
    Column() {
      this.header()

      Scroll() {
        Column() {
          /* 纯本地回退线（ONLINE=false）没有网络能力，那句"关掉网络"不成立
             —— 这一页要说的变成"这个容器不提供它"，见 Permissions 里的注释 */
          Text(ONLINE
            ? ('权限由容器执行，不是靠应用自觉。关掉网络之后，' +
              '应用连一个请求都发不出去。')
            : ('权限由容器执行。这个版本是纯本地单机：容器不带网络能力，' +
              '应用也发不出请求。'))
            .fontSize(13)
            .fontColor(Lacquer.INK_MUTED)
            .width('100%')
            .margin({ bottom: 18 })

          if (this.loading) {
            Row() {
              LoadingProgress().width(28).height(28).color(Lacquer.INK_MUTED)
            }
            .width('100%')
            .height(120)
            .justifyContent(FlexAlign.Center)
          } else {
            Column({ space: Lacquer.PANEL_GAP }) {
              ForEach(this.rows, (r: GrantRow) => {
                this.row(r)
              }, (r: GrantRow) => r.permission)
            }
            .width('100%')
          }
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding({ bottom: 40 })
      }
      .layoutWeight(1)
      .width('100%')
      .scrollBar(BarState.Off)
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Lacquer.GROUND)
    // 宽屏时限宽居中（见 sidePad 的注释）；窄屏与改动前逐字相同
    .padding({ left: this.sidePad(), right: this.sidePad(), top: 20 })
  }
}
