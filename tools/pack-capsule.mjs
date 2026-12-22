#!/usr/bin/env node
/*
 * 把一份 HTML 打成 `.capsule`。
 *
 *   tools/pack-capsule.mjs <example.html> --id com.lian.tpl.x --name "会议纪要" [-o 输出]
 *   tools/pack-capsule.mjs <skill目录>          # 自动从 SKILL.md 读名字
 *   tools/pack-capsule.mjs <a> <b> <c> -o <目录>  # 批量
 *
 * ## 为什么要有这个
 *
 * `.capsule` 是一个 SQLite 库，不是 zip —— 所以"打包"意味着建库、建表、灌行。
 * 这件事在设备上做有两个问题：慢（编译装机一轮），而且没法批量。
 *
 * 这里用 Node 内置的 `node:sqlite`（v22+ 自带，不需要装 anything），
 * 把同样的活搬到电脑上。产出的文件可以直接用 `sqlite3` 打开检查 ——
 * 和 `CapsuleExporter` 产出的是同一种东西，同一个 schema。
 *
 * ## schema 是抄的，不是设计的
 *
 * 下面的 DDL 逐字来自真实的 `电梯小司机.capsule`（`schema_version = 9`），
 * 和 `apps/lian/.../services/CapsuleExporter.ets` 里那一份是同一套。
 * **改动必须两边同步** —— 否则同样两个 `.capsule`，一个能被桌面版读、
 * 另一个不能。
 *
 * `STRICT` 和 `WITHOUT ROWID` 都保留：它们只是约束，对读取没有影响，
 * 但少了就等于导出了一个"长得像但不是"的文件。
 *
 * ## 关于 journal mode
 *
 * 默认走 WAL 的话数据会先落在 `-wal` 里，主文件要等 checkpoint 才更新 ——
 * 于是产出的 `.capsule` 可能**只有建表语句没有内容，而且打开不报错**。
 * 这里显式用 DELETE 模式，数据直接写进主文件，不走旁路。
 */
import { DatabaseSync } from 'node:sqlite';
import { readFileSync, writeFileSync, existsSync, mkdirSync, statSync } from 'node:fs';
import { basename, dirname, join, resolve } from 'node:path';

const SCHEMA_VERSION = '9';

const DDL = [
  `CREATE TABLE app_meta (key TEXT PRIMARY KEY, value TEXT) STRICT, WITHOUT ROWID`,
  `CREATE TABLE app_permissions (permission TEXT PRIMARY KEY, reason TEXT) STRICT, WITHOUT ROWID`,
  `CREATE TABLE app_ui (
     id INTEGER PRIMARY KEY AUTOINCREMENT,
     version INTEGER NOT NULL DEFAULT 1,
     html TEXT NOT NULL,
     source_bundle TEXT,
     source_framework TEXT,
     created_at TEXT DEFAULT (datetime('now')),
     is_active INTEGER DEFAULT 1
   ) STRICT`,
  `CREATE UNIQUE INDEX idx_app_ui_single_active ON app_ui(is_active) WHERE is_active = 1`,
  `CREATE TABLE doc_records (
     collection TEXT NOT NULL, _id TEXT NOT NULL, data_json TEXT NOT NULL,
     PRIMARY KEY (collection, _id)
   ) STRICT`,
  `CREATE TABLE doc_storage (key TEXT PRIMARY KEY, value TEXT NOT NULL) STRICT`,
  `CREATE TABLE app_assets (
     id INTEGER PRIMARY KEY AUTOINCREMENT, filename TEXT NOT NULL UNIQUE,
     mime_type TEXT NOT NULL, data BLOB NOT NULL, size_bytes INTEGER,
     hash_sha256 TEXT, created_at TEXT DEFAULT (datetime('now'))
   ) STRICT`,
  `CREATE TABLE doc_assets (
     id TEXT PRIMARY KEY, display_name TEXT, belongs_to TEXT,
     mime_type TEXT NOT NULL, size_bytes INTEGER, hash_sha256 TEXT,
     created_at TEXT DEFAULT (datetime('now'))
   ) STRICT, WITHOUT ROWID`,
  `CREATE INDEX idx_doc_assets_belongs_to ON doc_assets(belongs_to)`,
  `CREATE TABLE doc_asset_blobs (id TEXT PRIMARY KEY, data BLOB NOT NULL) STRICT`
];

/**
 * 从 html-anything 的 SKILL.md frontmatter 里读名字和描述。
 *
 * 只认那三个字段，不解析 YAML —— 引入一个 YAML 依赖来读三行字不值得。
 */
function readSkillMeta(skillDir) {
  const p = join(skillDir, 'SKILL.md');
  if (!existsSync(p)) return null;
  const text = readFileSync(p, 'utf8').slice(0, 2000);
  const pick = (key) => {
    const m = text.match(new RegExp(`^${key}:\\s*(.+)$`, 'm'));
    return m ? m[1].trim().replace(/^["']|["']$/g, '') : '';
  };
  const slug = basename(skillDir);
  return {
    name: pick('zh_name') || pick('name') || slug,
    description: pick('description') || '',
    slug
  };
}

/**
 * 从扩展名推 MIME。表里 mime_type 是 NOT NULL，所以推不出来时给一个通用的 ——
 * **不能空着**，导入器会按它决定 `lian://` 路由怎么解。
 */
function mimeOf(name) {
  const ext = name.toLowerCase().split('.').pop();
  const map = {
    png: 'image/png', jpg: 'image/jpeg', jpeg: 'image/jpeg',
    gif: 'image/gif', webp: 'image/webp', svg: 'image/svg+xml',
    avif: 'image/avif', pdf: 'application/pdf'
  };
  return map[ext] || 'application/octet-stream';
}

function packOne(htmlPath, id, name, description, outPath, assets = [], seed = null,
                 version = '1.0.0') {
  const html = readFileSync(htmlPath, 'utf8');
  if (!html.trim()) throw new Error(`${htmlPath} 是空的`);

  // 每次重来：目标存在就删掉，避免上一次的残留混进来
  if (existsSync(outPath)) {
    writeFileSync(outPath, Buffer.alloc(0));
  }

  const db = new DatabaseSync(outPath);
  try {
    db.exec('PRAGMA journal_mode = DELETE');
    /*
     * Capsule 桌面端（Windows）按 SQLite 的 application_id 识别 .capsule：
     * 0x43415053 = "CAPS" = 1128353875。官方导出的胶囊都带这个标记；少了
     * 这一行，文件在奁里能导入，但 Windows 版 Capsule 打开会报错。
     */
    db.exec('PRAGMA application_id = 1128353875');

    for (const sql of DDL) db.exec(sql);

    // ---- app_meta ----
    const meta = db.prepare('INSERT INTO app_meta (key, value) VALUES (?, ?)');
    meta.run('app_name', name);
    /*
     * **改内容就要改版本号。**
     *
     * 同步引擎对齐应用本体时先比 `version`：相同就认为内容相同、谁也不用动
     * （见 SyncEngine.syncCode）。版本号不变而内容变了的话，云端那份永远
     * 更新不了 —— 而且两台设备会各自以为自己是对的。
     */
    meta.run('app_version', version);
    /* 自升级源放这里而不是应用代码里：换托管、换分支重打包即可，
       应用本身一行都不用改。 */
    if (updateUrl.length > 0) {
      meta.run('update_url', updateUrl);
    }
    meta.run('schema_version', SCHEMA_VERSION);
    meta.run('ui_version', '1');
    db.exec(`INSERT INTO app_meta (key, value)
             VALUES ('created_at', datetime('now')), ('updated_at', datetime('now'))`);

    // ---- app_ui ----
    db.prepare('INSERT INTO app_ui (version, html, is_active) VALUES (1, ?, 1)').run(html);

    /*
     * ---- app_assets ----
     *
     * 随应用一起分发的图片之类。**BLOB 直接进库**，不是外部路径 ——
     * `.capsule` 是自包含的单文件，引用外部路径等于导进去就断。
     *
     * `filename` 有 UNIQUE 约束，重名会在建库时报错。这比默默覆盖好：
     * 两个不同内容用同一个名字，多半是打包命令写错了。
     */
    if (assets.length > 0) {
      const ins = db.prepare(
        'INSERT INTO app_assets (filename, mime_type, data, size_bytes) VALUES (?, ?, ?, ?)');
      for (const a of assets) {
        const buf = readFileSync(a);
        if (buf.length === 0) throw new Error(`资产是空文件：${a}`);
        ins.run(basename(a), mimeOf(a), buf, buf.length);
      }
    }

    /*
     * ---- doc_storage ----
     *
     * 应用**导入时就带着的那份存档**。`CapsuleImporter` 只在应用第一次出现时
     * 把它灌进 localStorage —— 之后归应用自己管，重导不会覆盖用户改过的数据。
     *
     * 这就是 `.capsule` 和普通 `.html` 最大的区别：**导进来就是能用的状态**，
     * 不用自己先录一遍数据。
     */
    if (seed && Object.keys(seed).length > 0) {
      const ins = db.prepare('INSERT INTO doc_storage (key, value) VALUES (?, ?)');
      for (const [k, v] of Object.entries(seed)) {
        ins.run(k, typeof v === 'string' ? v : JSON.stringify(v));
      }
    }

    // ---- 权限 ----
    // 不给任何声明。`app_permissions` 是**应用声明它要什么**的地方，
    // 不是"我替它要什么"。空着 = 不声明，由宿主决定给不给。
    // （外链模板会需要 network，但那是**离线化之后**才该考虑的事 ——
    //  自包含的模板根本不需要网络。）
  } finally {
    db.close();
  }

  const size = statSync(outPath).size;
  const htmlBytes = Buffer.byteLength(html, 'utf8');
  // 自查：和 CapsuleExporter 里同一个判据 —— 文件装不下 HTML 就说明数据
  // 没落进主文件（通常会是被 WAL 吞了）
  if (size <= htmlBytes) {
    throw new Error(`打包结果不完整：文件 ${size} 字节，装不下 ${htmlBytes} 字节的内容`);
  }
  return { size, htmlBytes, id, assets: assets.length, seed: seed ? Object.keys(seed).length : 0 };
}

// ---------------------------------------------------------------- CLI

const args = process.argv.slice(2);
const flag = (n) => {
  const i = args.indexOf(n);
  return i >= 0 ? args[i + 1] : undefined;
};

/*
 * 取位置参数：既排除 `-x` 本身，也排除**紧跟在这些开关后面的那个值**。
 * 只排除前者的话 `-o /tmp/out` 里的 `/tmp/out` 会被当成输入路径，
 * 于是"批量输出到目录"这个用法会报 EISDIR。
 */
const VALUE_FLAGS = ['-o', '--id', '--name', '--asset', '--seed', '--version',
  '--update-url'];
const inputs = [];
for (let i = 0; i < args.length; i++) {
  const a = args[i];
  if (VALUE_FLAGS.includes(a)) {
    i++;              // 跳过它的值
    continue;
  }
  if (a.startsWith('-')) {
    continue;
  }
  inputs.push(a);
}

if (inputs.length === 0) {
  console.error(`用法:
  pack-capsule.mjs <example.html> --id <appId> --name "<名字>" \
                    [--version 1.0.1] \
                    [--asset 图1.png --asset 图2.jpg ...] \
                    [--seed 预置数据.json] \
                    [--update-url https://.../apps/<slug>] [-o 输出.capsule]
  pack-capsule.mjs <skill目录>...
  pack-capsule.mjs <skill目录>... -o <输出目录>

skill 目录指 html-anything 的 src/lib/templates/skills/<名字>/，
名字从它的 SKILL.md 里读。`);
  process.exit(1);
}

/* `--asset` 可以给多次 —— 每次一张图。`flag()` 只取第一个，所以单独收 */
const assetPaths = [];
for (let i = 0; i < args.length; i++) {
  if (args[i] === '--asset' && i + 1 < args.length) {
    assetPaths.push(resolve(args[i + 1]));
  }
}

/*
 * `--seed <file.json>`：预置的 localStorage 存档。
 * 值给对象/数组的话会 JSON.stringify —— 应用那边读到的仍是字符串，
 * 和它自己 `localStorage.setItem(k, JSON.stringify(x))` 存进去的一样。
 */
const seedArg = flag('--seed');
const seed = seedArg ? JSON.parse(readFileSync(resolve(seedArg), 'utf8')) : null;

const outArg = flag('-o');
const explicitId = flag('--id');
const explicitName = flag('--name');
/* 换了内容就得给个新版本号 —— 同步引擎靠它判断应用本体有没有变（见 packOne） */
const version = flag('--version') || '1.0.0';
/*
 * 自升级源。给了就写进 app_meta.update_url，容器据此决定菜单里出不出现
 * 「检查更新」。约定见 STD-002；空着 = 这个应用不支持自升级。
 */
const updateUrl = flag('--update-url') || '';
const batch = inputs.length > 1 || (!explicitId && inputs[0] && existsSync(join(inputs[0], 'SKILL.md')));

const jobs = [];
for (const input of inputs) {
  const abs = resolve(input);
  let htmlPath = abs;
  let name = explicitName;
  let description = '';
  let slug = basename(abs).replace(/\.html?$/i, '');

  if (existsSync(join(abs, 'SKILL.md'))) {
    const meta = readSkillMeta(abs);
    htmlPath = join(abs, 'example.html');
    name = name || meta.name;
    description = meta.description;
    slug = meta.slug;
    if (!existsSync(htmlPath)) {
      console.error(`跳过 ${input}：没有 example.html`);
      continue;
    }
  }

  const id = explicitId || `com.lian.tpl.${slug.replace(/[^a-z0-9.-]/gi, '-').toLowerCase()}`;
  const out = batch && outArg && !outArg.endsWith('.capsule')
    ? join(outArg, `${slug}.capsule`)
    : (outArg || `${slug}.capsule`);

  jobs.push({ htmlPath, id, name: name || slug, description, out, slug });
}

let ok = 0;
for (const job of jobs) {
  try {
    const dir = dirname(job.out);
    if (dir && !existsSync(dir)) mkdirSync(dir, { recursive: true });
    const r = packOne(job.htmlPath, job.id, job.name, job.description, job.out, assetPaths, seed,
      version);
    console.log(`✓ ${job.out}  ${job.name}  ${r.size} 字节（HTML ${r.htmlBytes}${r.assets ? `，资产 ${r.assets} 张` : ''}${r.seed ? `，存档 ${r.seed} 键` : ''}）`);
    ok++;
  } catch (err) {
    console.error(`✗ ${job.htmlPath}: ${err.message}`);
    process.exitCode = 1;
  }
}
console.log(`\n${ok}/${jobs.length} 个打包完成`);
