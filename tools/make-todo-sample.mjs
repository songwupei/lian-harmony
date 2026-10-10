#!/usr/bin/env node
/*
 * 从桌面版 Capsule 导出的 `Todo List.capsule` 打出**随包示例**。
 *
 *   node tools/make-todo-sample.mjs <导出的 .capsule> -o <输出 .capsule> [--keep-records]
 *
 * 做四件事，每一件都写着为什么：
 *
 *  1. **删 `doc_records`**（默认；`--keep-records` 保留）—— 随包示例不带
 *     预置数据（《审核指南》3.4，1.0.0 / 1.0.1 两轮打回都是这条）。
 *     打验证版才加 `--keep-records`，产物只进模拟器，不进包。
 *  2. **删 `app_permissions`** —— 导出的应用声明了 `ai`，但 HarmonyOS 没有
 *     给三方应用的文本生成能力、奁也没有这个 API，留着是一句空话。
 *  3. **删界面里的 ✨「AI 拆分」按钮及其监听和实现** —— 同上：不给一个
 *     按下去只会报"不可用"的按钮。
 *  4. 写盘时 `journal_mode=DELETE` + `VACUUM` —— 和 `pack-capsule.mjs` 同一条
 *     教训：WAL 下内容会先落在 `-wal` 里，产出的 `.capsule` 可能
 *     "只有建表语句没有内容，而且打开不报错"。
 *
 * 脚本对桌面版模板的依赖是**有意为之**：三处删改都用 find + 断言钉住，
 * 模板一变（按钮改了 class、注释改了措辞）就直接报错退出，而不是悄悄产出
 * 一个还带着 AI 按钮的包。2026-10-10 的模板来自 Capsule 0.5.2。
 */
import { DatabaseSync } from 'node:sqlite';
import { readFileSync, writeFileSync, unlinkSync, existsSync } from 'node:fs';

const args = process.argv.slice(2);
const base = args[0];
const keepRecords = args.includes('--keep-records');
const outIdx = args.indexOf('-o');
const out = outIdx >= 0 ? args[outIdx + 1] : null;

if (!base || !out) {
  console.error('用法: node tools/make-todo-sample.mjs <导出的.capsule> -o <输出.capsule> [--keep-records]');
  process.exit(1);
}

/** 删掉 [start, end) 这一段（start 取整行开头，避免留下空行）。 */
function cutBetween(html, startMarker, endMarker) {
  const start = html.indexOf(startMarker);
  const end = html.indexOf(endMarker);
  if (start < 0) throw new Error(`模板变了：找不到起点「${startMarker}」`);
  if (end < 0 || end <= start) throw new Error(`模板变了：找不到终点「${endMarker}」`);
  return html.slice(0, start) + html.slice(end);
}

// 就地改：先复制一份再打开，base 保持原样（它是源，可复现）
const tmp = `${out}.tmp`;
writeFileSync(tmp, readFileSync(base));

const db = new DatabaseSync(tmp);

// ---- 1. 记录 ----
const before = db.prepare('SELECT count(*) AS n FROM doc_records').get().n;
if (!keepRecords) {
  db.exec('DELETE FROM doc_records');
  console.log(`删记录：${before} 条 → ${db.prepare('SELECT count(*) AS n FROM doc_records').get().n} 条`);
} else {
  console.log(`保留记录：${before} 条（验证版，别把产物拷进 rawfile/samples/）`);
}

// ---- 2. 权限声明 ----
const perms = db.prepare('SELECT permission FROM app_permissions').all();
db.exec('DELETE FROM app_permissions');
console.log(`删权限声明：${perms.map((p) => p.permission).join(', ') || '（本来就是空的）'}`);

// ---- 3. 界面里的 AI ----
const row = db.prepare('SELECT id, html FROM app_ui WHERE is_active = 1').get();
if (!row) throw new Error('app_ui 里没有 is_active=1 的行');

let html = row.html;

// 3a. ✨ 按钮（模板字面量里那一行）
const btnLine = /^[ \t]*<button class="magic-btn".*<\/button>\n/m;
if (!btnLine.test(html)) throw new Error('模板变了：找不到 magic-btn 那一行');
html = html.replace(btnLine, '');

// 3b. 事件监听（从注释到 appendChild 之前）
html = cutBetween(html, '// AI breakdown event', 'todoList.appendChild(li);');

// 3c. 实现函数（从注释到下一个函数的注释之前）
html = cutBetween(html, '// Break a task down into subtasks with AI', '// Add new todo');

// 3d. 样式（.magic-btn 四条规则 + @keyframes magic-spin，到下一个选择器之前）
html = cutBetween(html, '.magic-btn {', '.footer-info {');

// 断言真的干净了 —— 任何一处漏网都不许出包
for (const bad of ['magic-btn', 'magic-spin', 'generateText', 'capsule.ai']) {
  if (html.includes(bad)) throw new Error(`删改不完整：界面里还有「${bad}」`);
}
const cut = row.html.length - html.length;
console.log(`清 AI：界面 ${row.html.length} → ${html.length} 字符（-${cut}）`);

db.prepare('UPDATE app_ui SET html = ? WHERE id = ?').run(html, row.id);

// ---- 4. 落盘 ----
db.exec('PRAGMA journal_mode = DELETE');
db.exec('VACUUM');
db.close();

// node:sqlite 不会写 -wal/-journal，但保险起见清理一下
for (const side of ['-wal', '-shm', '-journal']) {
  if (existsSync(tmp + side)) unlinkSync(tmp + side);
}
writeFileSync(out, readFileSync(tmp));
unlinkSync(tmp);

const size = readFileSync(out).length;
console.log(`✓ ${out}  ${size} 字节`);
