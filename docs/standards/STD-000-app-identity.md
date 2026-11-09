# STD-000 · 应用身份与命名

**文档版本**：1.1 · **协议版本（wire）**：不适用 · **状态**：生效（2026-10-20）
**正本**：`~/harmony/standards/STD-000-app-identity.md`
**写法**：`必须` = MUST（不满足就不算符合）；`应该` = SHOULD（偏离要登记）；`可以` = MAY

---

## §1 摘要

约束「一个应用在各种地方分别叫什么」：机器之间用哪个 id、给人看用哪个名字、源码仓库和工程在哪。
任何跨应用的东西（备份文件、同步文件夹、脚本、上架材料）引用某个应用时，都按这份标准来。

## §2 术语

| 词 | 一句话 |
|---|---|
| `SLUG` | 机器用的稳定英文 id，小写 ASCII，**永不因改名而变** |
| 显示名 | 中文名，给人看的，可以改 |
| `BUNDLE` | 应用包名，形如 `com.songwupei.<app>` |

## §3 规范要求

- **R1** 被机器比较的标识符一律用 `SLUG`：小写 ASCII，只含 `a-z0-9` 与 `-`。
  显示名**不许**出现在机器比较的位置。（备份文件名里的应用名是例外，那是给人看的，见 STD-001 R1。）
- **R2** 事实来源是各应用的 `app.conf`（`~/harmony/apps/<app>/app.conf`）里的 `SLUG` / `NAME` / `BUNDLE`。
  本文件的注册表是**索引**；两者冲突时以 `app.conf` 为准，并回来把这张表改对。
- **R3** 改显示名时 `SLUG` 不动 —— 改名那天，网盘里躺着的旧文件必须还能被认出来。
- **R4** 源码仓库的目录名**不要求**等于 `SLUG`（历史遗留允许），但必须在注册表里登记清楚。
- **R5** 新应用要在这里登记一行；跨应用的东西不许出现表外的应用 id。

## §4 注册表

| `SLUG` | 显示名 | `BUNDLE` | 源码仓库 | 工程根 | 应用声明 |
|---|---|---|---|---|---|
| `lian` | 奁 | `com.songwupei.lian` | `~/harmony/apps/lian/source` | `apps/lian` | `~/harmony/apps/lian/app.conf` |
| `yiyayiya` | 咿呀毅芽 | `com.songwupei.habitracetrack` | `~/harmony/apps/yiyayiya/source` | `.` | `~/harmony/apps/yiyayiya/app.conf` |
| `zimiao` | 字苗 | `com.songwupei.zimiao` | `~/harmony/apps/zimiao/source` | `.` | `~/harmony/apps/zimiao/app.conf` |

`工程根` 是相对源码目录的路径（`release.sh` / `store-check.sh` 用它定位工程）。

源码目录 2026-10-20 已从坚果云整体迁入各 `apps/<slug>/` 下，跨机同步改走
Codeberg（`git push` / `git pull`）；Syncthing 仍有意排除这些目录。

咿呀毅芽另有 `source-web`（网页版）。`source-market`（`harmony-market` 1.0.10
回退线）已于 2026-11-03 退役，源码保留在 tag `harmony-market-1.0.10-final`。

> 咿呀毅芽就是「名字和工程名不一样」的例子：`SLUG=yiyayiya`，仓库叫 `habit-racetrack-harmony`，
> `BUNDLE` 里却是 `habitracetrack`。查东西时两套名字都要想到 —— 这张表就是为这个存在的。

## §5 变更记录

| 日期 | 文档版本 | 改了什么 | 为什么 |
|---|---|---|---|
| 2026-10-15 | 1.0 | 建标准：先收编三个应用的既有习惯，未新增约束 | 「机器标识 vs 显示名」这条来自 STD-001 评审第 1 条（`payloadKind` 曾误用中文显示名），抽成通则放到这里 |
| 2026-10-20 | 1.1 | 注册表源码路径从坚果云改为 `~/harmony/apps/<slug>/source` | 源码整体迁入工作区，跨机同步改走 Codeberg |
