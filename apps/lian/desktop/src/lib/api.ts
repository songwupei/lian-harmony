import { invoke } from '@tauri-apps/api/core';

/** 应用格式。与鸿蒙 AppFormat 一一对应。 */
export type AppFormat = 'builtin' | 'capsule' | 'bento' | 'html';

/** 首页列表里的一行。字段来源是应用目录下的 manifest.json。 */
export interface AppEntry {
  appId: string;
  name: string;
  version: string;
  description: string;
  format: AppFormat;
  entry: string;
  importedAt: string;
  /** 应用本体的内容指纹，判断"代码变没变"用它，不用 version */
  contentHash: string;
  /** 导入时的原始文件名 */
  origin?: string;
  updateUrl?: string;
  /** 已授予的权限名 */
  permissions: string[];
}

/** 关于页/设置页要的宿主信息。 */
export interface EnvInfo {
  version: string;
  dataDir: string;
  os: string;
  arch: string;
  apps: number;
}

/**
 * 容器认识、并且**真能落到执行层**的权限。
 *
 * 只列 `network` 是有意的：别的权限名现在接受了声明也没有任何效果，
 * 摆在界面上让人以为能开，比不显示更糟。
 */
export const KNOWN_PERMISSIONS = [
  {
    id: 'network',
    label: '访问网络',
    desc: '关掉时页面在浏览器层面就发不出请求（CSP connect-src），不是靠自觉。'
  }
] as const;

export const listApps = (): Promise<AppEntry[]> => invoke('list_apps');

export const importFile = (path: string): Promise<AppEntry> =>
  invoke('import_file', { path });

export const openApp = (appId: string): Promise<void> =>
  invoke('open_app', { appId });

export const removeApp = (appId: string): Promise<void> =>
  invoke('remove_app', { appId });

export const renameApp = (appId: string, name: string): Promise<void> =>
  invoke('rename_app', { appId, name });

export const setPermission = (
  appId: string,
  permission: string,
  granted: boolean
): Promise<void> => invoke('set_permission', { appId, permission, granted });

/** 返回桥接信封原文（`{"ok":true,"data":{...}}`），调用方自己解。 */
export const appDiagnostics = (appId: string): Promise<string> =>
  invoke('app_diagnostics', { appId });

export const envInfo = (): Promise<EnvInfo> => invoke('env_info');

export const openExternal = (url: string): Promise<void> =>
  invoke('open_external', { url });

/* ---------------- 网盘同步 ---------------- */

export interface SyncConfigView {
  configured: boolean;
  url: string;
  user: string;
  dir: string;
  hasPassword: boolean;
}

export interface SyncSummary {
  apps: number;
  uploaded: number;
  skipped: number;
  conflicts: number;
  errors: string[];
}

export const syncConfigGet = (): Promise<SyncConfigView> =>
  invoke('sync_config_get');

export const syncConfigSet = (args: {
  url: string;
  user: string;
  dir: string;
  password: string;
}): Promise<void> => invoke('sync_config_set', args);

export const syncTest = (args: {
  url: string;
  user: string;
  password: string;
}): Promise<void> => invoke('sync_test', args);

export const syncTestSaved = (): Promise<void> => invoke('sync_test_saved');

export const syncNow = (): Promise<SyncSummary> => invoke('sync_now');

export const syncClear = (): Promise<void> => invoke('sync_clear');

/* ---------------- 备份（STD-001） ---------------- */

export interface ExportOutcome {
  saved: boolean;
  path: string;
  apps: number;
}

export interface BackupSummary {
  apps: number;
  rows: number;
  assets: number;
  failed: string[];
}

export const exportBackup = (): Promise<ExportOutcome> =>
  invoke('export_backup');

export const importBackup = (): Promise<BackupSummary> =>
  invoke('import_backup');

export interface CapsuleOutcome {
  saved: boolean;
  path: string;
  summary: string;
}

export const exportCapsule = (appId: string): Promise<CapsuleOutcome> =>
  invoke('export_capsule', { appId });

/* ---------------- 胶囊自升级（STD-002） ---------------- */

export interface UpdateOutcome {
  ok: boolean;
  changed: boolean;
  message: string;
}

export const updateApp = (appId: string): Promise<UpdateOutcome> =>
  invoke('update_app', { appId });

/* ---------------- 历史版本 ---------------- */

export interface HistoryEntry {
  name: string;
  bytes: number;
}

export interface RestoreOutcome {
  rows: number;
  tombstones: number;
  meta: number;
  removedMeta: number;
}

export const syncHistory = (appId: string): Promise<HistoryEntry[]> =>
  invoke('sync_history', { appId });

export const syncRestore = (
  appId: string,
  name: string
): Promise<RestoreOutcome> => invoke('sync_restore', { appId, name });
