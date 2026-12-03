<script lang="ts">
  import {
    syncConfigGet,
    syncTestSaved,
    syncConfigSet,
    syncTest,
    syncNow,
    syncClear,
    type SyncConfigView,
    type SyncSummary
  } from './api';

  let { onclose }: { onclose: () => void } = $props();

  let config = $state<SyncConfigView | null>(null);
  let editing = $state(false);
  let url = $state('');
  let user = $state('');
  let password = $state('');
  let dir = $state('奁');

  let testing = $state(false);
  let saving = $state(false);
  let syncing = $state(false);
  let message = $state<{ text: string; bad: boolean } | null>(null);
  let summary = $state<SyncSummary | null>(null);

  async function load() {
    config = await syncConfigGet();
    if (!config.configured) {
      editing = true;
      dir = config.dir || '奁';
    } else {
      url = config.url;
      user = config.user;
      dir = config.dir;
    }
  }
  load();

  function say(text: string, bad = false) {
    message = { text, bad };
  }

  async function save() {
    if (saving) return;
    saving = true;
    try {
      await syncConfigSet({ url, user, dir, password });
      password = '';
      editing = false;
      await load();
      say('已保存。可以点「立即同步」了。');
    } catch (e) {
      say(String(e), true);
    } finally {
      saving = false;
    }
  }

  async function test() {
    if (testing) return;
    testing = true;
    say('正在连接…');
    try {
      // 密码框留空且已经存过密码 → 用存的那份测
      if (!password && config?.hasPassword) {
        await syncTestSaved();
      } else {
        await syncTest({ url, user, password });
      }
      say('连接成功：地址、用户名、密码都对得上。');
    } catch (e) {
      say(String(e), true);
    } finally {
      testing = false;
    }
  }

  async function run() {
    if (syncing) return;
    syncing = true;
    summary = null;
    say('同步中…');
    try {
      summary = await syncNow();
      const bad = summary.errors.length > 0;
      say(
        bad
          ? `有 ${summary.errors.length} 个应用出错了`
          : `完成：${summary.apps} 个应用，上传 ${summary.uploaded} 个，跳过 ${summary.skipped} 个`,
        bad
      );
    } catch (e) {
      say(String(e), true);
    } finally {
      syncing = false;
    }
  }

  async function disconnect() {
    await syncClear();
    config = null;
    editing = true;
    summary = null;
    await load();
    say('已断开。云端的数据没有动。');
  }
</script>

<div class="scrim" role="presentation" onclick={onclose}></div>

<div class="panel" role="dialog" aria-label="网盘同步">
  <header>
    <h2>网盘同步</h2>
    <button class="icon" onclick={onclose} aria-label="关闭">×</button>
  </header>

  <p class="intro">
    用标准 WebDAV 把盒子同步到网盘（坚果云、Nextcloud 等）。和手机端共用同一个
    目录，两边互相同步。数据不经过任何第三方服务。
  </p>

  {#if editing}
    <div class="form">
      <label>
        <span>服务器地址</span>
        <input bind:value={url} placeholder="https://dav.jianguoyun.com/dav" spellcheck="false" />
      </label>
      <label>
        <span>用户名</span>
        <input bind:value={user} spellcheck="false" autocomplete="username" />
      </label>
      <label>
        <span>密码 / 应用密码</span>
        <input
          type="password"
          bind:value={password}
          autocomplete="current-password"
          placeholder={config?.hasPassword ? '留空则保持原密码' : ''}
        />
      </label>
      <label>
        <span>目录名</span>
        <input bind:value={dir} spellcheck="false" />
      </label>
      <p class="hint">
        目录名默认「奁」，必须和手机端填的一致，否则两边看到的是两个盒子。
      </p>
      <div class="row">
        <button class="secondary" onclick={test} disabled={testing || !url || !user}>
          {testing ? '连接中…' : '测试连接'}
        </button>
        <button class="primary" onclick={save} disabled={saving}>
          {saving ? '保存中…' : '保存'}
        </button>
        {#if config?.configured}
          <button class="ghost" onclick={() => (editing = false)}>取消</button>
        {/if}
      </div>
    </div>
  {:else if config}
    <dl class="meta">
      <dt>服务器</dt>
      <dd class="mono">{config.url}</dd>
      <dt>账号</dt>
      <dd>{config.user}</dd>
      <dt>目录</dt>
      <dd>{config.dir}</dd>
    </dl>
    <div class="row">
      <button class="primary" onclick={run} disabled={syncing}>
        {syncing ? '同步中…' : '立即同步'}
      </button>
      <button class="secondary" onclick={() => (editing = true)}>修改配置</button>
      <button class="ghost danger" onclick={disconnect}>断开</button>
    </div>
  {/if}

  {#if message}
    <p class="message" class:bad={message.bad}>{message.text}</p>
  {/if}

  {#if summary && summary.errors.length > 0}
    <ul class="errors">
      {#each summary.errors as err (err)}
        <li>{err}</li>
      {/each}
    </ul>
  {/if}
</div>

<style>
  .scrim {
    position: fixed;
    inset: 0;
    background: rgba(0, 0, 0, 0.42);
    z-index: 30;
  }

  .panel {
    position: fixed;
    z-index: 31;
    top: 50%;
    left: 50%;
    transform: translate(-50%, -50%);
    width: min(560px, 92vw);
    max-height: 84vh;
    overflow: auto;
    padding: 20px 24px 24px;
    border-radius: 16px;
    border: 1px solid var(--line);
    background: var(--bg-raised);
    box-shadow: 0 24px 80px rgba(0, 0, 0, 0.45);
  }

  header {
    display: flex;
    align-items: center;
    justify-content: space-between;
    margin-bottom: 4px;
  }

  h2 {
    margin: 0;
    font-size: 16px;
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

  .intro {
    margin: 6px 0 16px;
    font-size: 12.5px;
    line-height: 1.65;
    color: var(--text-faint);
  }

  .form {
    display: flex;
    flex-direction: column;
    gap: 12px;
  }

  label {
    display: flex;
    flex-direction: column;
    gap: 5px;
    font-size: 12px;
    color: var(--text-dim);
  }

  input {
    padding: 8px 11px;
    border-radius: 8px;
    border: 1px solid var(--line);
    background: var(--bg);
    color: var(--text);
    outline: none;
  }

  input:focus {
    border-color: var(--accent);
  }

  .hint {
    margin: -4px 0 0;
    font-size: 11.5px;
    color: var(--text-faint);
    line-height: 1.5;
  }

  .row {
    display: flex;
    align-items: center;
    gap: 10px;
    margin-top: 6px;
  }

  .primary {
    padding: 8px 16px;
    border-radius: 9px;
    background: var(--accent);
    color: var(--accent-ink);
    font-weight: 600;
  }

  .primary:disabled {
    opacity: 0.55;
    cursor: default;
  }

  .secondary {
    padding: 8px 14px;
    border-radius: 9px;
    border: 1px solid var(--line);
    color: var(--text-dim);
  }

  .secondary:hover {
    background: var(--bg-hover);
    color: var(--text);
  }

  .ghost {
    padding: 8px 10px;
    color: var(--text-faint);
  }

  .ghost:hover {
    color: var(--text);
  }

  .danger:hover {
    color: var(--danger);
  }

  .meta {
    display: grid;
    grid-template-columns: 64px 1fr;
    gap: 8px 12px;
    margin: 8px 0 4px;
    font-size: 13px;
  }

  .meta dt {
    color: var(--text-faint);
  }

  .meta dd {
    margin: 0;
    color: var(--text-dim);
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
  }

  .mono {
    font-family: var(--mono);
    font-size: 11.5px;
  }

  .message {
    margin: 14px 0 0;
    font-size: 12.5px;
    color: var(--accent);
    line-height: 1.5;
  }

  .message.bad {
    color: var(--danger);
  }

  .errors {
    margin: 10px 0 0;
    padding-left: 18px;
    font-size: 11.5px;
    color: var(--text-faint);
    line-height: 1.6;
  }
</style>
