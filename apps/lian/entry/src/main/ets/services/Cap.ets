/**
 * 构建能力位：**这个包带不带联网能力**。
 *
 * 这是两条分支唯一的长期代码差异 —— 其余全部代码两分支共用，
 * 提审分支定期从主线 merge，只有这个文件保持自己的值。
 *
 *   主线 `harmony`（自用版）= **true**
 *     家里两台设备走坚果云 WebDAV；「设置 → 网盘同步」整条路都在；
 *     `module.json5` 声明 INTERNET 权限。
 *
 *   提审分支 `harmony-market`（应用市场版）= **false**
 *     提审包是**纯本地单机**：
 *       · 设置里没有「网盘同步」入口，那一页只剩「数据备份」（导出 / 导入）
 *       · 打开应用时不自动同步（`SyncEngine.maybeAutoSync` 直接返回）
 *       · 长按 bento 文档不再有「更新运行时」—— 它要从 bento.page 下载运行时
 *       · 按应用权限里「访问网络」显示为"容器给不了"（INTERNET 都没有，
 *         给了权限也发不出请求，留着开关就是撒谎）
 *       · `module.json5` 里**不声明 INTERNET 权限**
 *       · 数据搬迁走「设置 → 数据备份 → 导出 / 从文件导入」（services/DataExport）
 *     原因见 `replay/1.0.4.md`：审核员在断网状态点「网盘同步 → 测试连接」
 *     用不了，据此判定"不是单机却按单机申报"。市场版不带这条路，
 *     断网实测就没有任何可被点到的联网入口。
 *
 * **翻转这个常量时，`entry/src/main/module.json5` 的 INTERNET 权限要一起改**
 * （市场分支去掉、加回来时同理）。`tools/build-and-sign.sh --release` 会同时
 * 做两道闸门：这个常量必须是 false、打出来的包里不能有 INTERNET 权限 ——
 * 防止误把一个带网盘入口的包提审。
 *
 * 名字为什么不是 `NETDISK`：咿呀毅芽那边这个位只管网盘同步，所以叫 NETDISK。
 * 奁这里它管的是**全部联网能力** —— 网盘同步、bento 运行时更新、按应用的
 * 联网权限开关、以及 INTERNET 权限本身。叫 NETDISK 会漏掉后面三项。
 */
export const ONLINE: boolean = true;
