/**
 * 隐私政策版本 —— 政策有**实质变化**时改这里（只改这一处）。
 *
 * 老用户升级后，`Privacy.init()` 会比对 preferences 里的 `privacy.version`：
 * 不一致就先进首页的 `privacyUpdate` 那一屏看一次新版说明，同意后才进主界面。
 * 首启用户走 `privacyGate`（首启隐私门槛），同意时直接记成当前版本，不会再弹
 * 一次更新页。
 *
 * 2026-11-10（1.1.0）：市场版从 1.0.5 的「纯本地单机」切到「默认本地 +
 * 可选网盘同步」。新增了可选的网络传输与 INTERNET 权限，属于处理方式的
 * 变化 —— 按《个人信息保护法》重新告知并取得同意。用户可以选
 * 「仅使用本地功能」，那会清掉本机的网盘配置（**云端数据不动**）。
 *
 * 与 `pages/Settings` 隐私一节的日期、线上 `store/privacy.md` 的生效日期
 * 保持一致。只改文字、不改处理方式时**不必**改这个版本号 —— 不然每次
 * 改个标点都要打扰一遍所有老用户。
 */
export const PRIVACY_VERSION: string = '2026-11-10-online';

/** 应用内「隐私政策更新」屏显示的更新日期 */
export const PRIVACY_UPDATED_AT: string = '2026-11-10';

/** preferences 里记录「用户已同意到哪个版本」的键 */
export const PRIVACY_VERSION_KEY: string = 'privacy.version';
