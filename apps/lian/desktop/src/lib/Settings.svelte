<script lang="ts">
  import {
    envInfo,
    openExternal,
    exportBackup,
    importBackup,
    type EnvInfo
  } from './api';

  let { onclose }: { onclose: () => void } = $props();

  let env = $state<EnvInfo | null>(null);
  let copied = $state(false);
  let backupBusy = $state(false);
  let backupMessage = $state<{ text: string; bad: boolean } | null>(null);

  envInfo().then((v) => (env = v));

  async function doExport() {
    if (backupBusy) return;
    backupBusy = true;
    backupMessage = null;
    try {
      const r = await exportBackup();
      backupMessage = r.saved
        ? { text: `已导出 ${r.apps} 个应用到 ${r.path}`, bad: false }
        : { text: '已取消', bad: false };
    } catch (e) {
      backupMessage = { text: String(e), bad: true };
    } finally {
      backupBusy = false;
    }
  }

  async function doImport() {
    if (backupBusy) return;
    backupBusy = true;
    backupMessage = null;
    try {
      const r = await importBackup();
      const parts: string[] = [];
      if (r.apps > 0) parts.push(`${r.apps} 个应用有变化 · ${r.rows} 行记录 · ${r.assets} 个附件`);
      if (r.failed.length > 0) parts.push(`${r.failed.length} 个应用没导成`);
      backupMessage = {
        text: parts.length ? `已导入：${parts.join('；')}` : '没有新数据（这份备份本机都已经有了）',
        bad: r.failed.length > 0
      };
    } catch (e) {
      backupMessage = { text: String(e), bad: true };
    } finally {
      backupBusy = false;
    }
  }

  async function copyDir() {
    if (!env) return;
    try {
      await navigator.clipboard.writeText(env.dataDir);
      copied = true;
      setTimeout(() => (copied = false), 1600);
    } catch {
      /* 剪贴板不可用时静默 —— 路径就在屏幕上，用户能手动选 */
    }
  }
</script>

<div class="scrim" role="presentation" onclick={onclose}></div>

<div class="panel" role="dialog" aria-label="设置">
  <header>
    <h2>设置</h2>
    <button class="icon" onclick={onclose} aria-label="关闭">×</button>
  </header>

  <section>
    <h3>数据</h3>
    {#if env}
      <div class="row">
        <span class="label">位置</span>
        <code class="path" title={env.dataDir}>{env.dataDir}</code>
        <button class="mini" onclick={copyDir}>{copied ? '已复制' : '复制'}</button>
      </div>
      <p class="hint">
        应用代码、附件和数据库都在这里。备份这个目录等于备份整个盒子；
        删除应用只删代码，数据和附件保留。
      </p>
    {:else}
      <p class="hint">读取中…</p>
    {/if}
  </section>

  <section>
    <h3>备份</h3>
    <div class="row">
      <button class="mini" onclick={doExport} disabled={backupBusy}>导出备份</button>
      <button class="mini" onclick={doImport} disabled={backupBusy}>从备份恢复</button>
    </div>
    <p class="hint">
      标准 JSON（STD-001），手机端也能恢复。包含应用代码、数据、meta 和附件字节；
      导入时走和网盘同步同一套合并规则，不会覆盖本机更新的版本。
    </p>
    {#if backupMessage}
      <p class="hint" class:bad={backupMessage.bad}>{backupMessage.text}</p>
    {/if}
  </section>

  <section>
    <h3>关于</h3>
    <div class="row">
      <span class="label">版本</span>
      <span class="value">奁 {env?.version ?? '—'}</span>
    </div>
    <div class="row">
      <span class="label">平台</span>
      <span class="value">{env ? `${env.os} / ${env.arch}` : '—'}</span>
    </div>
    <p class="hint">
      奁把单文件 HTML 应用装进一只盒子：统一地存、统一地跑、数据留在本地。
      应用检测 <code>window.capsule</code> 是否存在，不存在就降级成普通网页。
    </p>
    <button
      class="link"
      onclick={() =>
        openExternal('https://songwupei.codeberg.page/lian-harmony/privacy/')}
    >
      隐私政策
    </button>
  </section>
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
    max-height: 82vh;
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
    margin-bottom: 6px;
  }

  h2 {
    margin: 0;
    font-size: 16px;
  }

  h3 {
    margin: 18px 0 10px;
    font-size: 12px;
    font-weight: 600;
    color: var(--text-faint);
    letter-spacing: 0.05em;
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

  .row {
    display: flex;
    align-items: center;
    gap: 10px;
    padding: 7px 0;
    font-size: 13px;
  }

  .label {
    flex: none;
    width: 48px;
    color: var(--text-faint);
  }

  .value {
    color: var(--text-dim);
  }

  .path {
    flex: 1;
    min-width: 0;
    overflow: hidden;
    text-overflow: ellipsis;
    white-space: nowrap;
    font-family: var(--mono);
    font-size: 11.5px;
    color: var(--text-dim);
    background: var(--bg);
    border: 1px solid var(--line);
    border-radius: 7px;
    padding: 5px 8px;
  }

  .mini {
    flex: none;
    padding: 4px 10px;
    border-radius: 7px;
    border: 1px solid var(--line);
    color: var(--text-dim);
    font-size: 12px;
  }

  .mini:hover {
    background: var(--bg-hover);
    color: var(--text);
  }

  .hint {
    margin: 6px 0 0;
    font-size: 12px;
    line-height: 1.6;
    color: var(--text-faint);
  }

  .hint.bad {
    color: var(--danger);
  }

  .mini:disabled {
    opacity: 0.55;
    cursor: default;
  }

  .hint code {
    font-family: var(--mono);
    font-size: 11px;
    padding: 1px 4px;
    border-radius: 4px;
    background: var(--bg-hover);
  }

  .link {
    display: inline-block;
    margin-top: 10px;
    padding: 0;
    color: var(--accent);
    font-size: 12.5px;
  }

  .link:hover {
    text-decoration: underline;
  }
</style>
