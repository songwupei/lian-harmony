<script lang="ts">
  import {
    KNOWN_PERMISSIONS,
    syncHistory,
    syncRestore,
    updateApp,
    type AppEntry,
    type AppFormat,
    type HistoryEntry,
    type RestoreOutcome,
    type UpdateOutcome
  } from './api';

  let {
    app,
    onclose,
    onopen,
    onremove,
    onrename,
    ontoggle,
    onexport,
    onchanged
  }: {
    app: AppEntry;
    onclose: () => void;
    onopen: (app: AppEntry) => void;
    onremove: (app: AppEntry) => void;
    onrename: (appId: string, name: string) => Promise<void>;
    ontoggle: (permission: string, granted: boolean) => Promise<void>;
    onexport: (app: AppEntry) => void;
    onchanged: () => void;
  } = $props();

  const FORMAT_LABEL: Record<AppFormat, string> = {
    builtin: '内置',
    capsule: 'Capsule',
    bento: 'Bento',
    html: 'HTML'
  };

  let editing = $state(false);
  let draft = $state(app.name);
  let confirmingRemove = $state(false);
  let toggling = $state<string | null>(null);

  let history = $state<HistoryEntry[] | null>(null);
  let historyError = $state('');
  let historyBusy = $state(false);
  let restoring = $state<string | null>(null);
  let confirmingRestore = $state<string | null>(null);
  let restoreNote = $state('');
  let updating = $state(false);
  let updateNote = $state('');
  let updateErr = $state('');

  // 抽屉换应用时把临时状态清掉，否则上一个应用的确认状态会串过来
  $effect(() => {
    draft = app.name;
    editing = false;
    confirmingRemove = false;
    history = null;
    historyError = '';
    restoreNote = '';
    confirmingRestore = null;
    updating = false;
    updateNote = '';
    updateErr = '';
  });

  function granted(id: string): boolean {
    return app.permissions.includes(id);
  }

  async function saveName() {
    const name = draft.trim();
    editing = false;
    if (!name || name === app.name) {
      draft = app.name;
      return;
    }
    await onrename(app.appId, name);
  }

  function stampText(name: string): string {
    const m = name
      .replace(/\.json$/, '')
      .match(/^(\d{4}-\d{2}-\d{2})T(\d{2})-(\d{2})-(\d{2})/);
    return m ? `${m[1]} ${m[2]}:${m[3]}:${m[4]}` : name;
  }

  async function loadHistory() {
    historyBusy = true;
    historyError = '';
    restoreNote = '';
    try {
      history = await syncHistory(app.appId);
    } catch (e) {
      historyError = String(e);
    } finally {
      historyBusy = false;
    }
  }

  async function doRestore(entry: HistoryEntry) {
    if (confirmingRestore !== entry.name) {
      confirmingRestore = entry.name;
      return;
    }
    restoring = entry.name;
    confirmingRestore = null;
    try {
      const r: RestoreOutcome = await syncRestore(app.appId, entry.name);
      restoreNote = `已恢复：${r.rows} 行、删除 ${r.tombstones} 行、${r.meta} 个 meta。下次同步会推到网盘。`;
      onchanged();
    } catch (e) {
      historyError = String(e);
    } finally {
      restoring = null;
    }
  }

  async function checkUpdate() {
    updating = true;
    updateNote = '';
    updateErr = '';
    try {
      const r: UpdateOutcome = await updateApp(app.appId);
      updateNote = r.message;
      if (r.changed) onchanged();
    } catch (e) {
      updateErr = String(e);
    } finally {
      updating = false;
    }
  }

  async function toggle(id: string) {
    toggling = id;
    try {
      await ontoggle(id, !granted(id));
    } finally {
      toggling = null;
    }
  }
</script>

<div class="scrim" role="presentation" onclick={onclose}></div>

<aside class="drawer" role="dialog" aria-label="应用详情">
  <header>
    <span class="badge" data-format={app.format}>
      {FORMAT_LABEL[app.format] ?? app.format}
    </span>
    <button class="icon" onclick={onclose} title="关闭" aria-label="关闭">×</button>
  </header>

  {#if editing}
    <input
      class="name-input"
      bind:value={draft}
      onblur={saveName}
      onkeydown={(e) => {
        if (e.key === 'Enter') saveName();
        if (e.key === 'Escape') {
          editing = false;
          draft = app.name;
        }
      }}
      maxlength="60"
    />
  {:else}
    <button class="name" title="点击重命名" onclick={() => (editing = true)}>
      {app.name}
      <span class="pencil" aria-hidden="true">✎</span>
    </button>
  {/if}

  <p class="desc">{app.description}</p>

  <dl class="meta">
    <dt>应用 ID</dt>
    <dd class="mono">{app.appId}</dd>
    <dt>版本</dt>
    <dd>{app.version}</dd>
    <dt>导入</dt>
    <dd>{app.importedAt ? new Date(app.importedAt).toLocaleString('zh-CN') : '—'}</dd>
    {#if app.origin}
      <dt>来源</dt>
      <dd class="mono ellipsis" title={app.origin}>{app.origin}</dd>
    {/if}
  </dl>

  <section class="perms">
    <h3>权限</h3>
    {#each KNOWN_PERMISSIONS as perm (perm.id)}
      <div class="perm" class:on={granted(perm.id)}>
        <div class="perm-text">
          <span class="perm-name">{perm.label}</span>
          <span class="perm-desc">{perm.desc}</span>
        </div>
        <button
          class="switch"
          class:on={granted(perm.id)}
          role="switch"
          aria-checked={granted(perm.id)}
          aria-label={perm.label}
          disabled={toggling === perm.id}
          onclick={() => toggle(perm.id)}
        >
          <span></span>
        </button>
      </div>
    {/each}
    <p class="note">改完下次打开应用生效 —— 运行中换策略会让页面手里的连接全部失效。</p>
  </section>

  {#if app.updateUrl}
    <section class="history">
      <h3>
        应用更新
        <button class="mini" onclick={checkUpdate} disabled={updating}>
          {updating ? '检查中…' : '检查更新'}
        </button>
      </h3>
      {#if updateErr}
        <p class="note bad">{updateErr}</p>
      {:else if updateNote}
        <p class="note good">{updateNote}</p>
      {:else}
        <p class="note">更新只替换界面代码，保留应用数据（{app.updateUrl.startsWith('dav://') ? '鉴权网盘源' : '公开源'}）。</p>
      {/if}
    </section>
  {/if}

  <section class="history">
    <h3>
      历史版本
      <button class="mini" onclick={loadHistory} disabled={historyBusy}>
        {historyBusy ? '读取中…' : history ? '刷新' : '查看网盘历史'}
      </button>
    </h3>
    {#if historyError}
      <p class="note bad">{historyError}</p>
    {:else if history}
      {#if history.length === 0}
        <p class="note">网盘上还没有历史版本。每次覆盖远端之前会先留一版，最多 3 版。</p>
      {:else}
        {#each history.slice(0, 5) as entry (entry.name)}
          <div class="hist-row">
            <span class="hist-time">{stampText(entry.name)}</span>
            <span class="hist-size">{Math.round(entry.bytes / 1024)} KB</span>
            <button
              class="mini"
              class:danger={confirmingRestore === entry.name}
              disabled={restoring !== null}
              onclick={() => doRestore(entry)}
            >
              {restoring === entry.name
                ? '恢复中…'
                : confirmingRestore === entry.name
                  ? '确认恢复'
                  : '恢复'}
            </button>
          </div>
        {/each}
      {/if}
      {#if restoreNote}
        <p class="note good">{restoreNote}</p>
      {/if}
    {:else}
      <p class="note">恢复只改本机；下次同步才会覆盖网盘。恢复前的数据仍在网盘历史里。</p>
    {/if}
  </section>

  <div class="actions">
    <button class="primary" onclick={() => onopen(app)}>打开应用</button>
    <button class="secondary" onclick={() => onexport(app)}>导出为 .capsule</button>
    {#if confirmingRemove}
      <button class="danger solid" onclick={() => onremove(app)}>
        确认移除（数据保留）
      </button>
    {:else}
      <button class="ghost-danger" onclick={() => (confirmingRemove = true)}>
        移除
      </button>
    {/if}
  </div>
</aside>

<style>
  .scrim {
    position: fixed;
    inset: 0;
    background: rgba(0, 0, 0, 0.42);
    z-index: 20;
  }

  .drawer {
    position: fixed;
    top: 0;
    right: 0;
    bottom: 0;
    width: min(380px, 92vw);
    z-index: 21;
    display: flex;
    flex-direction: column;
    gap: 10px;
    padding: 18px 20px 20px;
    background: var(--bg-raised);
    border-left: 1px solid var(--line);
    box-shadow: -24px 0 48px rgba(0, 0, 0, 0.28);
    overflow: auto;
  }

  header {
    display: flex;
    align-items: center;
    justify-content: space-between;
  }

  .badge {
    font-size: 11px;
    padding: 1px 8px;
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

  .icon {
    width: 26px;
    height: 26px;
    border-radius: 7px;
    color: var(--text-dim);
    font-size: 18px;
    line-height: 1;
  }

  .icon:hover {
    background: var(--bg-hover);
    color: var(--text);
  }

  .name {
    margin: 2px 0 0;
    padding: 0;
    font: inherit;
    font-size: 19px;
    font-weight: 650;
    text-align: left;
    cursor: text;
    display: flex;
    align-items: center;
    gap: 8px;
  }

  .pencil {
    font-size: 12px;
    color: var(--text-faint);
    opacity: 0;
    transition: opacity 0.15s;
  }

  .name:hover .pencil {
    opacity: 1;
  }

  .name-input {
    margin-top: 2px;
    padding: 6px 9px;
    font-size: 18px;
    font-weight: 600;
    border-radius: 8px;
    border: 1px solid var(--accent);
    background: var(--bg);
    outline: none;
  }

  .desc {
    margin: 0;
    color: var(--text-dim);
    font-size: 12.5px;
  }

  .meta {
    display: grid;
    grid-template-columns: 58px 1fr;
    gap: 6px 12px;
    margin: 8px 0 4px;
    font-size: 12.5px;
  }

  .meta dt {
    color: var(--text-faint);
  }

  .meta dd {
    margin: 0;
    color: var(--text-dim);
  }

  .mono {
    font-family: var(--mono);
    font-size: 11.5px;
  }

  .ellipsis {
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .perms {
    margin-top: 8px;
    border-top: 1px solid var(--line);
    padding-top: 12px;
  }

  .perms h3 {
    margin: 0 0 8px;
    font-size: 12px;
    font-weight: 600;
    color: var(--text-faint);
    letter-spacing: 0.04em;
  }

  .perm {
    display: flex;
    align-items: center;
    gap: 12px;
    padding: 9px 0;
    border-bottom: 1px dashed color-mix(in oklab, var(--line) 70%, transparent);
  }

  .perm-text {
    display: flex;
    flex-direction: column;
    gap: 2px;
    flex: 1;
  }

  .perm-name {
    font-size: 13px;
  }

  .perm-desc {
    font-size: 11.5px;
    color: var(--text-faint);
    line-height: 1.45;
  }

  .switch {
    flex: none;
    width: 38px;
    height: 22px;
    border-radius: 999px;
    background: var(--bg-hover);
    border: 1px solid var(--line);
    position: relative;
    transition: background 0.15s, border-color 0.15s;
  }

  .switch span {
    position: absolute;
    top: 2px;
    left: 2px;
    width: 16px;
    height: 16px;
    border-radius: 50%;
    background: var(--text-faint);
    transition: transform 0.15s, background 0.15s;
  }

  .switch.on {
    background: color-mix(in oklab, var(--accent) 30%, transparent);
    border-color: var(--accent);
  }

  .switch.on span {
    transform: translateX(16px);
    background: var(--accent);
  }

  .history {
    margin-top: 10px;
    border-top: 1px solid var(--line);
    padding-top: 12px;
  }

  .history h3 {
    display: flex;
    align-items: center;
    justify-content: space-between;
    margin: 0 0 8px;
    font-size: 12px;
    font-weight: 600;
    color: var(--text-faint);
    letter-spacing: 0.04em;
  }

  .mini {
    padding: 3px 9px;
    border-radius: 7px;
    border: 1px solid var(--line);
    color: var(--text-dim);
    font-size: 11.5px;
  }

  .mini:hover:not(:disabled) {
    background: var(--bg-hover);
    color: var(--text);
  }

  .mini:disabled {
    opacity: 0.55;
    cursor: default;
  }

  .mini.danger {
    border-color: var(--danger);
    color: var(--danger);
  }

  .hist-row {
    display: flex;
    align-items: center;
    gap: 8px;
    padding: 5px 0;
    font-size: 12px;
    color: var(--text-dim);
  }

  .hist-time {
    flex: 1;
    font-family: var(--mono);
    font-size: 11.5px;
  }

  .hist-size {
    color: var(--text-faint);
    font-size: 11px;
  }

  .note.good {
    color: var(--accent);
  }

  .note.bad {
    color: var(--danger);
  }

  .note {
    margin: 8px 0 0;
    font-size: 11px;
    color: var(--text-faint);
    line-height: 1.5;
  }

  .actions {
    margin-top: auto;
    display: flex;
    flex-direction: column;
    gap: 8px;
    padding-top: 14px;
  }

  .primary {
    padding: 9px;
    border-radius: 9px;
    background: var(--accent);
    color: var(--accent-ink);
    font-weight: 600;
    text-align: center;
  }

  .secondary {
    padding: 8px;
    border-radius: 9px;
    border: 1px solid var(--line);
    color: var(--text-dim);
  }

  .secondary:hover {
    background: var(--bg-hover);
    color: var(--text);
  }

  .ghost-danger {
    padding: 8px;
    border-radius: 9px;
    color: var(--text-dim);
    border: 1px solid var(--line);
  }

  .ghost-danger:hover {
    color: var(--danger);
    border-color: color-mix(in oklab, var(--danger) 45%, transparent);
  }

  .danger.solid {
    padding: 9px;
    border-radius: 9px;
    background: color-mix(in oklab, var(--danger) 22%, transparent);
    border: 1px solid var(--danger);
    color: var(--danger);
    font-weight: 600;
  }
</style>
