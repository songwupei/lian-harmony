import { common, Want } from '@kit.AbilityKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { BusinessError } from '@kit.BasicServicesKit';

const TAG: string = 'Links';

/**
 * 隐私政策的线上地址（Codeberg Pages）。
 *
 * **这份内容有第二个副本**：设置页里内联的那一段。两者必须一致 ——
 * 一份和实现不符的隐私政策比没有更糟。
 *
 * 现在的分工是：**应用内是摘要，线上是完整版**（含权限说明、第三方组件、
 * 政策变更条款这些商店要看的细节）。设置页末尾有入口指向这里。
 *
 * 改的时候：Markdown 源在 `~/harmony/apps/lian/store/privacy.md`，
 * 跑 `~/harmony/bin/build-pages.sh lian` 推上去。**默认约 3～5 分钟才可见**
 * （Pages 前面有 CDN），推完立刻打开看到旧内容不是失败。
 */
export const PRIVACY_URL: string =
  'https://songwupei.codeberg.page/lian-harmony/privacy/';

/** 源代码仓库。 */
export const SOURCE_URL: string = 'https://codeberg.org/songwupei/lian-harmony';

/**
 * 用系统浏览器打开一个网址。
 *
 * 用 `startAbility` + `viewData` 交给系统，而不是在应用内嵌 Web 组件 ——
 * 隐私政策是**用户要能自己核对**的东西，应该在真正的浏览器里打开：
 * 地址栏可见、可以收藏、可以复制链接。
 *
 * 不 await 也不向上抛：跳转失败不该让设置页崩掉，记一条日志就够了。
 */
export function openUrl(context: common.UIAbilityContext, url: string): void {
  const want: Want = {
    action: 'ohos.want.action.viewData',
    entities: ['entity.system.browsable'],
    uri: url,
  };
  context.startAbility(want).catch((err: BusinessError) => {
    hilog.warn(0x0000, TAG, '打不开链接 %{public}s: %{public}s',
      url, JSON.stringify(err));
  });
}
