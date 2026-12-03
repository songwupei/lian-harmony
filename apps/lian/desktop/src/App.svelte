<script lang="ts">
  import { onMount } from 'svelte';
  import { open as openDialog } from '@tauri-apps/plugin-dialog';
  import { getCurrentWebview } from '@tauri-apps/api/webview';
  import { listen } from '@tauri-apps/api/event';
  import AppDetail from './lib/AppDetail.svelte';
  import Settings from './lib/Settings.svelte';
  import Sync from './lib/Sync.svelte';
  import {
    listApps,
    importFile,
    openApp,
    removeApp,
    renameApp,
    setPermission,
    exportCapsule,
    type AppEntry,
    type AppFormat
  } from './lib/api';

  let apps = $state<AppEntry[]>([]);
  let loading = $state(true);
  let importing = $state(0);
  let query = $state('');
  let selected = $state<AppEntry | null>(null);
  let settingsOpen = $state(false);
  let syncOpen = $state(false);
  let dragging = $state(false);
  let toast = $state<{ text: string; bad: boolean } | null>(null);
  let toastTimer: ReturnType<typeof setTimeout> | null = null;

  const FORMAT_LABEL: Record<AppFormat, string> = {
    builtin: '内置',
    capsule: 'Capsule',
    bento: 'Bento',
    html: 'HTML'
  };

  const filtered = $derived(
    query.trim()
      ? apps.filter((a) =>
          (a.name + ' ' + a.description + ' ' + a.appId)
            .toLowerCase()
            .includes(query.trim().toLowerCase())
        )
      : apps
  );

  function say(text: string, bad = false) {
    toast = { text, bad };
    if (toastTimer) clearTimeout(toastTimer);
    toastTimer = setTimeout(() => (toast = null), bad ? 6000 : 2600);
  }

  async function refresh() {
    try {
      apps = await listApps();
      if (selected) {
        selected = apps.find((a) => a.appId === selected!.appId) ?? null;
      }
    } catch (e) {
      say(String(e), true);
    } finally {
      loading = false;
    }
  }

  /** 导入一批路径。失败逐条报，不因为一个坏文件把整批吞掉。 */
  async function importPaths(paths: string[]) {
    if (paths.length === 0) return;
    const failures: string[] = [];
    importing = paths.length;
    for (const p of paths) {
      try {
        await importFile(p);
      } catch (e) {
        const name = p.split(/[\\/]/).pop() ?? p;
        failures.push(`${name}：${String(e)}`);
      } finally {
        importing -= 1;
      }
    }
    await refresh();
    if (failures.length === 0) {
      say(`已导入 ${paths.length} 个应用`);
    } else {
      say(`有 ${failures.length} 个没能导入 —— ${failures[0]}`, true);
    }
  }

  async function pickAndImport() {
    try {
      const picked = await openDialog({
        multiple: true,
        filters: [
          { name: '奁应用', extensions: ['html', 'htm', 'capsule', 'lian'] }
        ]
      });
      if (!picked) return;
      await importPaths(Array.isArray(picked) ? picked : [picked]);
    } catch (e) {
      say(String(e), true);
    }
  }

  async function launch(app: AppEntry) {
    try {
      await openApp(app.appId);
      selected = null;
    } catch (e) {
      say(String(e), true);
    }
  }

  async function remove(app: AppEntry) {
    try {
      await removeApp(app.appId);
      selected = null;
      await refresh();
      say(`已移除「${app.name}」，数据保留`);
    } catch (e) {
      say(String(e), true);
    }
  }

  async function rename(appId: string, name: string) {
    try {
      await renameApp(appId, name);
      await refresh();
    } catch (e) {
      say(String(e), true);
    }
  }

  async function doExportCapsule(app: AppEntry) {
    try {
      const r = await exportCapsule(app.appId);
      if (!r.saved) return;
      say(`已导出「${app.name}」（${r.summary}）`);
    } catch (e) {
      say(String(e), true);
    }
  }

  async function toggle(permission: string, granted: boolean) {
    if (!selected) return;
    try {
      await setPermission(selected.appId, permission, granted);
      await refresh();
    } catch (e) {
      say(String(e), true);
    }
  }

  function when(iso: string): string {
    if (!iso) return '';
    const d = new Date(iso);
    if (Number.isNaN(d.getTime())) return '';
    const diff = Date.now() - d.getTime();
    const day = 86400000;
    if (diff < 60000) return '刚刚';
    if (diff < 3600000) return `${Math.floor(diff / 60000)} 分钟前`;
    if (diff < day) return `${Math.floor(diff / 3600000)} 小时前`;
    if (diff < day * 30) return `${Math.floor(diff / day)} 天前`;
    return `${d.getFullYear()}-${String(d.getMonth() + 1).padStart(2, '0')}-${String(
      d.getDate()
    ).padStart(2, '0')}`;
  }

  function onKeydown(e: KeyboardEvent) {
    if (e.key !== 'Escape') return;
    if (selected) selected = null;
    else if (settingsOpen) settingsOpen = false;
  }

  onMount(() => {
    refresh();
    // 调试/截图用：直接打开同步面板
    if (location.hash === '#sync') syncOpen = true;

    listen('lian://sync-done', () => refresh());
    window.addEventListener('lian:open-sync', () => (syncOpen = true));

    // 外部文件拖进窗口：由 Tauri 把路径递过来，不是浏览器的 DataTransfer。
    // 拖入的视觉反馈只能靠这个事件 —— HTML5 的 dragenter 收不到系统级拖拽。
    let stop: (() => void) | undefined;
    getCurrentWebview()
      .onDragDropEvent((event) => {
        const p = event.payload;
        if (p.type === 'enter' || p.type === 'over') {
          dragging = true;
        } else if (p.type === 'drop') {
          dragging = false;
          void importPaths(p.paths);
        } else {
          dragging = false;
        }
      })
      .then((un) => {
        stop = un;
      });

    window.addEventListener('keydown', onKeydown);
    return () => {
      window.removeEventListener('keydown', onKeydown);
      stop?.();
    };
  });
</script>

<div class="shell">
  <header class="topbar" data-tauri-drag-region>
    <div class="brand" data-tauri-drag-region>
      <span class="mark">奁</span>
      <span class="sub">单文件 HTML 应用容器</span>
    </div>

    <div class="tools">
      <input
        class="search"
        placeholder="搜索应用"
        bind:value={query}
        spellcheck="false"
      />
      <button class="primary" onclick={pickAndImport} disabled={importing > 0}>
        {importing > 0 ? `导入中 ${importing}…` : '导入应用'}
      </button>
      <button class="icon" title="网盘同步" aria-label="网盘同步" onclick={() => (syncOpen = true)}>
        ⇅
      </button>
      <button class="icon" title="设置" aria-label="设置" onclick={() => (settingsOpen = true)}>
        ⚙
      </button>
    </div>
  </header>

  <main class="content">
    {#if loading}
      <div class="hint">正在打开盒子…</div>
    {:else if apps.length === 0}
      <div class="empty">
        <div class="empty-mark">奁</div>
        <h2>盒子还是空的</h2>
        <p>
          把一个 <code>.html</code>、<code>.bento.html</code> 或
          <code>.capsule</code> 文件拖进窗口，它就会成为一个应用。
        </p>
        <button class="primary" onclick={pickAndImport}>选一个文件</button>
      </div>
    {:else if filtered.length === 0}
      <div class="hint">没有匹配「{query}」的应用</div>
    {:else}
      <div class="grid">
        {#each filtered as app (app.appId)}
          <article class="card">
            <button class="card-main" onclick={() => launch(app)}>
              <div class="card-head">
                <span class="name">{app.name}</span>
                <span class="badge" data-format={app.format}>
                  {FORMAT_LABEL[app.format] ?? app.format}
                </span>
              </div>
              <p class="desc">{app.description || app.appId}</p>
            </button>
            <div class="card-foot">
              <span class="stamp">{when(app.importedAt)}</span>
              <button
                class="more"
                aria-label="详情"
                title="详情"
                onclick={() => (selected = app)}
              >
                ⋯
              </button>
            </div>
          </article>
        {/each}
      </div>
    {/if}
  </main>

  {#if dragging}
    <div class="dropzone">
      <div class="dropzone-inner">
        <strong>松手就装进盒子</strong>
        <span>.html / .bento.html / .capsule</span>
      </div>
    </div>
  {/if}

  {#if toast}
    <div class="toast" class:bad={toast.bad} role="status">{toast.text}</div>
  {/if}
</div>

{#if selected}
  <AppDetail
    app={selected}
    onclose={() => (selected = null)}
    onopen={launch}
    onremove={remove}
    onrename={rename}
    ontoggle={toggle}
    onexport={doExportCapsule}
    onchanged={refresh}
  />
{/if}

{#if syncOpen}
  <Sync
    onclose={() => {
      syncOpen = false;
      refresh();
    }}
  />
{/if}

{#if settingsOpen}
  <Settings onclose={() => (settingsOpen = false)} />
{/if}

<style>
  .shell {
    height: 100%;
    display: flex;
    flex-direction: column;
  }

  .topbar {
    display: flex;
    align-items: center;
    justify-content: space-between;
    gap: 16px;
    padding: 14px 22px;
    border-bottom: 1px solid var(--line);
    background: var(--bg);
  }

  .brand {
    display: flex;
    align-items: baseline;
    gap: 10px;
  }

  .mark {
    font-size: 20px;
    font-weight: 650;
    letter-spacing: 0.02em;
  }

  .sub {
    color: var(--text-faint);
    font-size: 12px;
  }

  .tools {
    display: flex;
    align-items: center;
    gap: 10px;
  }

  .search {
    width: 190px;
    padding: 7px 11px;
    border-radius: 8px;
    border: 1px solid var(--line);
    background: var(--bg-raised);
    outline: none;
  }

  .search:focus {
    border-color: var(--accent);
  }

  .primary {
    padding: 7px 14px;
    border-radius: 8px;
    background: var(--accent);
    color: var(--accent-ink);
    font-weight: 600;
  }

  .primary:disabled {
    opacity: 0.55;
    cursor: default;
  }

  .icon {
    width: 30px;
    height: 30px;
    border-radius: 8px;
    color: var(--text-dim);
    font-size: 15px;
  }

  .icon:hover {
    background: var(--bg-hover);
    color: var(--text);
  }

  .content {
    flex: 1;
    overflow: auto;
    padding: 22px;
  }

  .grid {
    display: grid;
    grid-template-columns: repeat(auto-fill, minmax(268px, 1fr));
    gap: 14px;
  }

  .card {
    display: flex;
    flex-direction: column;
    border: 1px solid var(--line);
    border-radius: 14px;
    background: var(--bg-raised);
    overflow: hidden;
    transition: border-color 0.15s ease, transform 0.15s ease;
  }

  .card:hover {
    border-color: color-mix(in oklab, var(--accent) 45%, var(--line));
    transform: translateY(-1px);
  }

  .card-main {
    display: block;
    width: 100%;
    text-align: left;
    padding: 16px 16px 10px;
    flex: 1;
  }

  .card-head {
    display: flex;
    align-items: center;
    gap: 8px;
    justify-content: space-between;
  }

  .name {
    font-size: 15px;
    font-weight: 600;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .badge {
    flex: none;
    font-size: 11px;
    padding: 1px 7px;
    border-radius: 999px;
    border: 1px solid var(--line);
    color: var(--text-dim);
  }

  .badge[data-format='capsule'] {
    color: #7dd3fc;
    border-color: color-mix(in oklab, #7dd3fc 35%, transparent);
  }

  .badge[data-format='bento'] {
    color: #fbbf24;
    border-color: color-mix(in oklab, #fbbf24 35%, transparent);
  }

  .desc {
    margin: 8px 0 0;
    color: var(--text-dim);
    font-size: 12.5px;
    display: -webkit-box;
    -webkit-line-clamp: 2;
    -webkit-box-orient: vertical;
    overflow: hidden;
    min-height: 2.8em;
  }

  .card-foot {
    display: flex;
    align-items: center;
    justify-content: space-between;
    padding: 6px 8px 8px 16px;
    border-top: 1px solid color-mix(in oklab, var(--line) 60%, transparent);
  }

  .stamp {
    color: var(--text-faint);
    font-size: 11.5px;
  }

  .more {
    width: 26px;
    height: 24px;
    border-radius: 7px;
    color: var(--text-faint);
    font-size: 15px;
    line-height: 1;
  }

  .more:hover {
    background: var(--bg-hover);
    color: var(--text);
  }

  .empty {
    max-width: 440px;
    margin: 12vh auto 0;
    text-align: center;
  }

  .empty-mark {
    font-size: 44px;
    color: var(--accent);
    opacity: 0.9;
    margin-bottom: 6px;
  }

  .empty h2 {
    margin: 0 0 8px;
    font-size: 17px;
  }

  .empty p {
    color: var(--text-dim);
    margin: 0 0 18px;
    font-size: 13px;
    line-height: 1.6;
  }

  .empty code {
    font-family: var(--mono);
    font-size: 12px;
    padding: 1px 5px;
    border-radius: 5px;
    background: var(--bg-hover);
  }

  .hint {
    color: var(--text-faint);
    text-align: center;
    margin-top: 18vh;
  }

  .dropzone {
    position: fixed;
    inset: 0;
    z-index: 40;
    display: grid;
    place-items: center;
    background: color-mix(in oklab, var(--bg) 72%, transparent);
    backdrop-filter: blur(2px);
    pointer-events: none;
  }

  .dropzone-inner {
    display: flex;
    flex-direction: column;
    gap: 6px;
    align-items: center;
    padding: 34px 52px;
    border-radius: 18px;
    border: 2px dashed var(--accent);
    background: var(--bg-raised);
  }

  .dropzone-inner strong {
    font-size: 16px;
  }

  .dropzone-inner span {
    color: var(--text-dim);
    font-family: var(--mono);
    font-size: 12px;
  }

  .toast {
    position: fixed;
    left: 50%;
    bottom: 22px;
    transform: translateX(-50%);
    z-index: 50;
    max-width: min(680px, 90vw);
    padding: 9px 16px;
    border-radius: 10px;
    border: 1px solid var(--line);
    background: var(--bg-raised);
    box-shadow: 0 10px 30px rgba(0, 0, 0, 0.35);
    font-size: 12.5px;
    color: var(--text-dim);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .toast.bad {
    border-color: color-mix(in oklab, var(--danger) 45%, transparent);
    color: var(--danger);
  }
</style>
