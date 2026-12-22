mod apps;
mod backup;
mod capsule_export;
mod assets;
mod bento;
mod bridge;
mod db;
mod docs;
mod ids;
mod import;
mod inject;
mod meta;
mod paths;
mod resources;
mod scheme;
mod state;
mod sync;

use std::path::{Path, PathBuf};
use std::time::Duration;

use tauri::{AppHandle, Emitter, Manager, WebviewUrl, WebviewWindowBuilder};
use tauri_plugin_dialog::DialogExt;

use apps::AppView;
use paths::Paths;
use state::AppState;

/// 本机状态里的一个键值（同步的 etag 账本、meta 影子时间戳等）。
pub fn sync_state_set(
    conn: &rusqlite::Connection,
    key: &str,
    value: &str,
) -> rusqlite::Result<()> {
    conn.execute(
        "INSERT INTO sync_state (key, value) VALUES (?1, ?2)
         ON CONFLICT(key) DO UPDATE SET value = ?2",
        rusqlite::params![key, value],
    )?;
    Ok(())
}

fn view_of(state: &AppState, manifest: apps::Manifest) -> AppView {
    let permissions = match state.db.lock() {
        Ok(conn) => db::granted_permissions(&conn, &manifest.app_id),
        Err(_) => Vec::new(),
    };
    AppView {
        manifest,
        permissions,
    }
}

#[tauri::command]
fn list_apps(state: tauri::State<'_, AppState>) -> Result<Vec<AppView>, String> {
    Ok(apps::scan(&state.paths)
        .into_iter()
        .map(|m| view_of(&state, m))
        .collect())
}

#[tauri::command]
fn import_file(
    app: AppHandle,
    state: tauri::State<'_, AppState>,
    path: String,
) -> Result<AppView, String> {
    let file = Path::new(&path);
    let display_name = file
        .file_name()
        .and_then(|s| s.to_str())
        .unwrap_or("导入的文件")
        .to_string();
    let conn = state.db.lock().map_err(|_| "数据库不可用".to_string())?;
    let manifest = import::import_file(&conn, &state.paths, file, &display_name)?;
    drop(conn);
    let _ = app.emit("lian://apps-changed", ());
    Ok(view_of(&state, manifest))
}



/// 双击 `.capsule` / `.html` 启动时的路径：导入，然后打开。
fn start_open_file(app: AppHandle, file: PathBuf) {
    tauri::async_runtime::spawn(async move {
        let state = app.state::<AppState>();
        let name = file
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("打开的文件")
            .to_string();
        let result = {
            let Ok(conn) = state.db.lock() else {
                return;
            };
            import::import_file(&conn, &state.paths, &file, &name)
        };
        match result {
            Ok(manifest) => {
                let _ = app.emit("lian://apps-changed", ());
                if let Err(e) = build_app_window(&app, &manifest) {
                    eprintln!("[lian] 打开失败: {e}");
                }
            }
            Err(e) => eprintln!("[lian] 导入 {} 失败: {e}", file.display()),
        }
    });
}

/// 启动时扫 `<data>/import/`，把文件导进来，成功的移到 `import/done/`。
///
/// 这是「不用打开文件选择框也能导入」的入口：脚本、CI、或者从别的设备同步
/// 过来的文件都可以直接投递到这里。**成功才移动** —— 失败了留在原地，
/// 下次启动还会再试，而不是悄悄消失在 done 里。
fn start_pending_import(app: AppHandle) {
    tauri::async_runtime::spawn(async move {
        let state = app.state::<AppState>();
        let dir = state.paths.import_dir();
        let Ok(entries) = std::fs::read_dir(&dir) else {
            return;
        };
        let done = dir.join("done");
        let _ = std::fs::create_dir_all(&done);

        let files: Vec<PathBuf> = entries
            .flatten()
            .map(|e| e.path())
            .filter(|p| p.is_file())
            .filter(|p| {
                !p.file_name()
                    .and_then(|s| s.to_str())
                    .map(|s| s.starts_with('.'))
                    .unwrap_or(false)
            })
            .collect();
        if files.is_empty() {
            return;
        }

        let mut imported = false;
        for file in files {
            let name = file
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("imported")
                .to_string();
            let result = {
                let Ok(conn) = state.db.lock() else { break };
                import::import_file(&conn, &state.paths, &file, &name)
            };
            match result {
                Ok(m) => {
                    imported = true;
                    let _ = std::fs::rename(&file, done.join(file.file_name().unwrap()));
                    eprintln!("[lian] 已导入 {} ({})", m.name, m.app_id);
                }
                Err(e) => eprintln!("[lian] 导入 {} 失败: {e}", file.display()),
            }
        }
        if imported {
            let _ = app.emit("lian://apps-changed", ());
        }
    });
}

/// 建一个应用窗口并把 label 绑定到 appId。
///
/// 桥接的 appId 归属就靠这一处绑定 —— 之后无论页面说什么，宿主只认 label。
fn build_app_window(
    app: &AppHandle,
    manifest: &apps::Manifest,
) -> Result<tauri::WebviewWindow, String> {
    let label = format!("app-{}", ids::short_hash(&manifest.app_id));
    if let Some(existing) = app.get_webview_window(&label) {
        let _ = existing.set_focus();
        return Ok(existing);
    }

    // 路径结构与 `scheme.rs` 的解析一一对应
    let url = format!(
        "lian://localhost/app/{}/{}",
        manifest.app_id, manifest.entry
    );
    let parsed = tauri::Url::parse(&url).map_err(|e| format!("应用地址非法: {e}"))?;

    // **先绑定再建窗**：窗口一创建就会开始加载 lian://，协议层要靠这张表
    // 判断「这个窗口能不能读这个应用」。晚一行绑定，首屏就是 403。
    app.state::<AppState>()
        .bind_window(&label, &manifest.app_id);

    let window = match WebviewWindowBuilder::new(app, &label, WebviewUrl::CustomProtocol(parsed))
        .title(format!("{} · 奁", manifest.name))
        .inner_size(1100.0, 780.0)
        .min_inner_size(360.0, 320.0)
        .build()
    {
        Ok(w) => w,
        Err(e) => {
            app.state::<AppState>().unbind_window(&label);
            return Err(format!("开不了这个应用: {e}"));
        }
    };

    // 窗口关掉时解绑，别让桥接在窗口消失之后还能查到 appId
    let handle = app.clone();
    let closing = label.clone();
    window.on_window_event(move |event| {
        if let tauri::WindowEvent::Destroyed = event {
            handle.state::<AppState>().unbind_window(&closing);
        }
    });

    Ok(window)
}

#[tauri::command]
async fn open_app(
    app: AppHandle,
    state: tauri::State<'_, AppState>,
    app_id: String,
) -> Result<(), String> {
    let manifest = apps::read(&state.paths, &app_id).ok_or_else(|| "应用不存在".to_string())?;
    build_app_window(&app, &manifest)?;
    Ok(())
}

/// 在后台线程打开应用（`--open` 等非 UI 入口）。
///
/// **不能在同步命令、setup 或事件循环线程里直接调
/// `WebviewWindowBuilder::build()`**：Windows 的 WebView2 会死锁
/// （tauri-apps/wry#583），表现为主窗口正常、应用窗口白屏且整个进程关不掉。
/// 所有创建应用窗口的入口都必须离开主线程。
fn open_app_in_background(app: AppHandle, app_id: String) {
    tauri::async_runtime::spawn(async move {
        // 和 start_selftest 一样：窗口系统刚起来时太早建窗会在部分合成器上白屏
        let _ = tauri::async_runtime::spawn_blocking(|| {
            std::thread::sleep(Duration::from_millis(200));
        })
        .await;
        let state = app.state::<AppState>();
        let Some(manifest) = apps::read(&state.paths, &app_id) else {
            eprintln!("[lian] 找不到应用: {app_id}");
            return;
        };
        if let Err(e) = build_app_window(&app, &manifest) {
            eprintln!("[lian] 打开失败: {e}");
        }
    });
}

#[tauri::command]
fn remove_app(
    app: AppHandle,
    state: tauri::State<'_, AppState>,
    app_id: String,
) -> Result<(), String> {
    let label = format!("app-{}", ids::short_hash(&app_id));
    if let Some(window) = app.get_webview_window(&label) {
        let _ = window.close();
    }
    apps::remove_code(&state.paths, &app_id).map_err(|e| format!("移除失败: {e}"))?;
    let _ = app.emit("lian://apps-changed", ());
    Ok(())
}

#[tauri::command]
fn rename_app(
    app: AppHandle,
    state: tauri::State<'_, AppState>,
    app_id: String,
    name: String,
) -> Result<(), String> {
    let mut manifest =
        apps::read(&state.paths, &app_id).ok_or_else(|| "应用不存在".to_string())?;
    let trimmed = name.trim();
    if trimmed.is_empty() {
        return Err("名字不能为空".into());
    }
    manifest.name = trimmed.to_string();
    apps::write(&state.paths, &manifest).map_err(|e| format!("写 manifest 失败: {e}"))?;
    let _ = app.emit("lian://apps-changed", ());
    Ok(())
}

#[tauri::command]
fn set_permission(
    state: tauri::State<'_, AppState>,
    app_id: String,
    permission: String,
    granted: bool,
) -> Result<(), String> {
    let conn = state.db.lock().map_err(|_| "数据库不可用".to_string())?;
    db::set_permission(&conn, &app_id, &permission, granted)
        .map_err(|e| format!("写权限失败: {e}"))?;
    drop(conn);
    // 权限在 CSP 层面生效，下一次打开应用才看得到 —— 运行中换策略会让
    // 页面手里的连接全部失效，应用看到的是随机的网络错误。
    Ok(())
}

#[tauri::command]
fn app_diagnostics(
    state: tauri::State<'_, AppState>,
    app_id: String,
) -> Result<String, String> {
    let conn = state.db.lock().map_err(|_| "数据库不可用".to_string())?;
    Ok(bridge::dispatch(
        &conn,
        &state.paths,
        &app_id,
        "diagnostics",
        "{}",
    ))
}


/* ---------------- 网盘同步 ---------------- */

#[derive(serde::Serialize)]
#[serde(rename_all = "camelCase")]
struct SyncConfigView {
    configured: bool,
    url: String,
    user: String,
    dir: String,
    has_password: bool,
}

#[tauri::command]
fn sync_config_get(state: tauri::State<'_, AppState>) -> SyncConfigView {
    match sync::config::load(&state.paths) {
        Some((cfg, pass)) => SyncConfigView {
            configured: true,
            url: cfg.url,
            user: cfg.user,
            dir: cfg.dir,
            has_password: !pass.is_empty(),
        },
        None => SyncConfigView {
            configured: false,
            url: String::new(),
            user: String::new(),
            dir: "奁".into(),
            has_password: false,
        },
    }
}

#[tauri::command]
fn sync_config_set(
    state: tauri::State<'_, AppState>,
    url: String,
    user: String,
    dir: String,
    password: String,
) -> Result<(), String> {
    let cfg = sync::config::DavConfig { url, user, dir };
    // 密码框留空 = 保持原密码。直接写空会把已存的密码冲掉，
    // 表现是「改了个目录名，同步突然 401」。
    let password = if password.is_empty() {
        sync::config::load(&state.paths)
            .map(|(_, p)| p)
            .unwrap_or_default()
    } else {
        password
    };
    sync::config::save(&state.paths, &cfg, &password)
}

#[tauri::command]
async fn sync_test(url: String, user: String, password: String) -> Result<(), String> {
    let cfg = sync::config::DavConfig {
        url,
        user,
        dir: "奁".into(),
    }
    .normalize();
    cfg.validate()?;
    let client = sync::webdav::DavClient::new(&cfg.url, &cfg.user, &password)?;
    client.test().await
}

/// 用已保存的密码测连接（界面上密码框留空时走这条）。
#[tauri::command]
async fn sync_test_saved(state: tauri::State<'_, AppState>) -> Result<(), String> {
    let Some((cfg, pass)) = sync::config::load(&state.paths) else {
        return Err("还没有配置网盘".into());
    };
    let client = sync::webdav::DavClient::new(&cfg.url, &cfg.user, &pass)?;
    client.test().await
}

#[tauri::command]
async fn sync_now(app: AppHandle) -> Result<sync::engine::SyncSummary, String> {
    let state = app.state::<AppState>();
    let Some((cfg, pass)) = sync::config::load(&state.paths) else {
        return Err("还没有配置网盘".into());
    };
    let summary = sync::engine::run(&state, &cfg, &pass).await?;
    let _ = app.emit("lian://sync-done", &summary);
    Ok(summary)
}

#[tauri::command]
fn sync_clear(state: tauri::State<'_, AppState>) {
    sync::config::clear(&state.paths);
}


/* ---------------- 备份（STD-001） ---------------- */

#[derive(serde::Serialize)]
#[serde(rename_all = "camelCase")]
struct ExportOutcome {
    saved: bool,
    path: String,
    apps: usize,
}

#[tauri::command]
async fn export_backup(app: AppHandle) -> Result<ExportOutcome, String> {
    let state = app.state::<AppState>();
    let (text, apps) = backup::build(&state)?;
    let name = backup::file_name();

    let handle = app.clone();
    let picked = tauri::async_runtime::spawn_blocking(move || {
        handle
            .dialog()
            .file()
            .set_file_name(&name)
            .add_filter("奁备份", &["json"])
            .blocking_save_file()
    })
    .await
    .ok()
    .flatten();

    let Some(path) = picked.and_then(|p| p.into_path().ok()) else {
        return Ok(ExportOutcome {
            saved: false,
            path: String::new(),
            apps,
        });
    };
    std::fs::write(&path, text.as_bytes()).map_err(|e| format!("写备份失败: {e}"))?;
    Ok(ExportOutcome {
        saved: true,
        path: path.to_string_lossy().to_string(),
        apps,
    })
}

#[tauri::command]
async fn import_backup(app: AppHandle) -> Result<backup::BackupSummary, String> {
    let handle = app.clone();
    let picked = tauri::async_runtime::spawn_blocking(move || {
        handle
            .dialog()
            .file()
            .add_filter("奁备份", &["json"])
            .blocking_pick_file()
    })
    .await
    .ok()
    .flatten();

    let Some(path) = picked.and_then(|p| p.into_path().ok()) else {
        return Ok(backup::BackupSummary::default());
    };
    let text = std::fs::read_to_string(&path).map_err(|e| format!("读不了这个文件: {e}"))?;
    let state = app.state::<AppState>();
    let summary = backup::import_text(&state, &text)?;
    let _ = app.emit("lian://apps-changed", ());
    Ok(summary)
}


#[derive(serde::Serialize)]
#[serde(rename_all = "camelCase")]
struct CapsuleOutcome {
    saved: bool,
    path: String,
    summary: String,
}

#[tauri::command]
async fn export_capsule(app: AppHandle, app_id: String) -> Result<CapsuleOutcome, String> {
    let state = app.state::<AppState>();
    let (bytes, summary, file_name) = {
        let conn = state.db.lock().map_err(|_| "数据库不可用".to_string())?;
        let manifest = apps::read(&state.paths, &app_id).ok_or_else(|| "应用不存在".to_string())?;
        let (bytes, summary) = capsule_export::build(&conn, &state.paths, &app_id)?;
        (bytes, summary, format!("{}.capsule", manifest.name))
    };

    let handle = app.clone();
    let suggested = file_name.clone();
    let picked = tauri::async_runtime::spawn_blocking(move || {
        handle
            .dialog()
            .file()
            .set_file_name(&suggested)
            .add_filter("Capsule 应用", &["capsule"])
            .blocking_save_file()
    })
    .await
    .ok()
    .flatten();

    let Some(path) = picked.and_then(|p| p.into_path().ok()) else {
        return Ok(CapsuleOutcome {
            saved: false,
            path: String::new(),
            summary,
        });
    };
    std::fs::write(&path, &bytes).map_err(|e| format!("写 .capsule 失败: {e}"))?;
    Ok(CapsuleOutcome {
        saved: true,
        path: path.to_string_lossy().to_string(),
        summary,
    })
}


#[tauri::command]
async fn sync_history(
    app: AppHandle,
    app_id: String,
) -> Result<Vec<sync::history::HistoryEntry>, String> {
    let state = app.state::<AppState>();
    let Some((cfg, pass)) = sync::config::load(&state.paths) else {
        return Err("还没有配置网盘".into());
    };
    let client = sync::webdav::DavClient::new(&cfg.url, &cfg.user, &pass)?;
    sync::history::list(&client, &cfg.dir, &app_id).await
}

#[tauri::command]
async fn sync_restore(
    app: AppHandle,
    app_id: String,
    name: String,
) -> Result<sync::history::RestoreOutcome, String> {
    let state = app.state::<AppState>();
    let Some((cfg, pass)) = sync::config::load(&state.paths) else {
        return Err("还没有配置网盘".into());
    };
    let client = sync::webdav::DavClient::new(&cfg.url, &cfg.user, &pass)?;
    let outcome = sync::history::restore(&client, &state, &cfg.dir, &app_id, &name).await?;
    let _ = app.emit("lian://apps-changed", ());
    Ok(outcome)
}

/// 关于页要的宿主信息。数据目录直接给用户看 —— 出问题时他得能找得到。
#[derive(serde::Serialize)]
#[serde(rename_all = "camelCase")]
struct EnvInfo {
    version: String,
    data_dir: String,
    os: String,
    arch: String,
    apps: usize,
}

#[tauri::command]
fn env_info(state: tauri::State<'_, AppState>) -> EnvInfo {
    EnvInfo {
        version: env!("CARGO_PKG_VERSION").to_string(),
        data_dir: state.paths.root().to_string_lossy().to_string(),
        os: std::env::consts::OS.to_string(),
        arch: std::env::consts::ARCH.to_string(),
        apps: apps::scan(&state.paths).len(),
    }
}

#[tauri::command]
fn open_external(app: AppHandle, url: String) -> Result<(), String> {
    use tauri_plugin_opener::OpenerExt;
    app.opener()
        .open_url(url, None::<&str>)
        .map_err(|e| format!("打不开链接: {e}"))
}

/// 应用窗口的桥接入口。
///
/// **appId 只从窗口 label 推**，页面传上来的任何标识都不作数 —— 那是应用
/// 可控的输入，认它就等于把隔离交给应用自己执行。
#[tauri::command]
async fn bridge_call(
    window: tauri::WebviewWindow,
    app: AppHandle,
    method: String,
    payload: String,
) -> String {
    let state = app.state::<AppState>();
    let Some(app_id) = state.app_of_window(window.label()) else {
        return format!(
            "{{\"ok\":false,\"error\":\"bridge\",\"message\":{}}}",
            serde_json::to_string("这个窗口没有绑定应用").unwrap_or_default()
        );
    };

    match method.as_str() {
        "fileSave" => return bridge::file_save(&app, &payload).await,
        "bentoApplyRuntime" => {
            let result = bridge::bento_apply(&state.paths, &app_id, &payload);
            return match result {
                Ok(data) => format!("{{\"ok\":true,\"data\":{data}}}"),
                Err(message) => format!(
                    "{{\"ok\":false,\"error\":\"bento.apply\",\"message\":{}}}",
                    serde_json::to_string(&message).unwrap_or_default()
                ),
            };
        }
        _ => {}
    }

    let Ok(conn) = state.db.lock() else {
        return "{\"ok\":false,\"error\":\"db\",\"message\":\"数据库不可用\"}".to_string();
    };
    bridge::dispatch(&conn, &state.paths, &app_id, &method, &payload)
}


/* ---------------- 自检模式 ----------------
 *
 * `lian --data-dir <dir> --selftest <html>`：导入一个测试页、打开它、
 * 等页面把结果写进 `#out`，然后把文本打到 stdout 并按结果退出。
 *
 * 存在的理由：桥接是「页面里的 JS ↔ Rust ↔ SQLite」三者一起才成立的东西，
 * 单元测试只能覆盖到中间一段。真机上手机端靠 `test-lian.html` + 肉眼看，
 * 桌面端没有屏幕可看，所以让它自己汇报、自己退出 —— CI 里也能跑。
 */

fn arg_value(args: &[String], flag: &str) -> Option<String> {
    let i = args.iter().position(|a| a == flag)?;
    args.get(i + 1).cloned()
}

/// 第一个「不是我们自己的参数」的位置参数。
///
/// 双击 `.capsule` 时，文件管理器会把路径作为普通参数传进来；这也是
/// 文件关联（`bundle.fileAssociations`）真正生效的地方。跳过已知带值参数，
/// 别把 `--data-dir` 的路径当成要导入的文件。
fn first_file_arg(args: &[String]) -> Option<String> {
    const VALUE_FLAGS: [&str; 12] = [
        "--data-dir",
        "--selftest",
        "--import",
        "--open",
        "--dav-sync",
        "--export-backup",
        "--import-backup",
        "--export-capsule",
        "--out",
        "--dav-history",
        "--dav-restore",
        "--history",
    ];
    let mut i = 1usize;
    while i < args.len() {
        let a = &args[i];
        if VALUE_FLAGS.contains(&a.as_str()) {
            i += 2;
            continue;
        }
        if a.starts_with("--") || a.starts_with("-psn_") {
            i += 1;
            continue;
        }
        return Some(a.clone());
    }
    None
}

fn start_selftest(app: AppHandle, file: PathBuf) {
    tauri::async_runtime::spawn(async move {
        // 窗口系统起来需要一点时间，太早建窗会在部分合成器上白屏
        let _ = tauri::async_runtime::spawn_blocking(|| std::thread::sleep(Duration::from_millis(500))).await;
        let state = app.state::<AppState>();
        let result = {
            let conn = match state.db.lock() {
                Ok(c) => c,
                Err(_) => {
                    eprintln!("selftest: 数据库不可用");
                    std::process::exit(2);
                }
            };
            import::import_file(&conn, &state.paths, &file, "bridge.html")
        };
        let manifest = match result {
            Ok(m) => m,
            Err(e) => {
                eprintln!("selftest: 导入失败: {e}");
                std::process::exit(2);
            }
        };
        let window = match build_app_window(&app, &manifest) {
            Ok(w) => w,
            Err(e) => {
                eprintln!("selftest: 开窗失败: {e}");
                std::process::exit(2);
            }
        };
        // 采集器由 Builder::on_page_load 注入（见 run）—— 窗口级没有这个钩子
        let _ = window;
    });
}

static SELFTEST_ACTIVE: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

const SELFTEST_COLLECTOR: &str = r#"
(function(){
  var deadline = Date.now() + 25000;
  function report(text){ window.__TAURI_INTERNALS__.invoke('selftest_report', { text: String(text) }); }
  function grab(){
    var el = document.getElementById('out');
    return el ? el.textContent : '';
  }
  function finished(){
    var text = grab();
    if (text.indexOf('passed') >= 0) { report(text); return true; }
    return false;
  }
  if (finished()) { return; }
  var t = setInterval(function(){
    if (finished()) { clearInterval(t); return; }
    if (Date.now() > deadline) {
      clearInterval(t);
      report('TIMEOUT: ' + (grab() || '[没有 #out，页面可能没加载]'));
    }
  }, 250);
})();
"#;

#[tauri::command]
fn selftest_report(text: String) {
    println!("---- selftest ----");
    println!("{text}");
    let ok = text.contains("passed") && text.contains(" 0 failed");
    std::process::exit(if ok { 0 } else { 1 });
}

const HELP: &str = "\
奁（lian）· 单文件 HTML 应用容器

用法：
  lian-desktop                            打开盒子
  lian-desktop <文件>                     导入并打开
  lian-desktop --import <文件>            只导入，打印 manifest 后退出
  lian-desktop --export-capsule <appId> --out <路径>
  lian-desktop --export-backup <路径>     整盒备份（STD-001）
  lian-desktop --import-backup <路径>
  lian-desktop --dav-sync <配置.json>     网盘同步（配置含 url/user/password/dir）
  lian-desktop --dav-history <appId>      列出网盘历史版本
  lian-desktop --dav-restore <appId> --history <名称>
  lian-desktop --selftest <html>          桥接自检
  lian-desktop --version

通用参数：
  --data-dir <目录>   数据目录（默认用系统应用数据目录）
";

pub fn run() {
    let args: Vec<String> = std::env::args().collect();

    if args.iter().any(|a| a == "--version" || a == "-V") {
        println!("lian-desktop {}", env!("CARGO_PKG_VERSION"));
        return;
    }
    if args.iter().any(|a| a == "--help" || a == "-h") {
        print!("{HELP}");
        return;
    }

    let selftest = arg_value(&args, "--selftest");
    let data_dir = arg_value(&args, "--data-dir");
    let import_once = arg_value(&args, "--import");
    let launch_file = first_file_arg(&args);
    let open_app_id = arg_value(&args, "--open");
    let dav_sync = arg_value(&args, "--dav-sync");
    let open_sync = args.iter().any(|a| a == "--open-sync");
    let export_backup_path = arg_value(&args, "--export-backup");
    let export_capsule_id = arg_value(&args, "--export-capsule");
    let export_capsule_out = arg_value(&args, "--out");
    let dav_history_id = arg_value(&args, "--dav-history");
    let dav_restore_id = arg_value(&args, "--dav-restore");
    let history_name = arg_value(&args, "--history");
    let import_backup_path = arg_value(&args, "--import-backup");
    SELFTEST_ACTIVE.store(selftest.is_some(), std::sync::atomic::Ordering::Relaxed);

    tauri::Builder::default()
        // **必须第一个注册**：第二个实例起来时，交给已运行的实例处理，
        // 而不是自己再开一个盒子（两个进程同时写一个库是麻烦的开始）。
        .plugin(tauri_plugin_single_instance::init(|app, argv, _cwd| {
            if let Some(w) = app.get_webview_window("main") {
                let _ = w.unminimize();
                let _ = w.set_focus();
            }
            // 第二个实例的命令行里通常就是双击的那个文件
            if let Some(file) = first_file_arg(&argv) {
                start_open_file(app.clone(), PathBuf::from(file));
            }
        }))
        .plugin(tauri_plugin_window_state::Builder::default().build())
        // 自检采集器：页面加载完成后注入，等页面把结果写进 #out
        .on_page_load(|webview, payload| {
            if payload.event() != tauri::webview::PageLoadEvent::Finished {
                return;
            }
            if !SELFTEST_ACTIVE.load(std::sync::atomic::Ordering::Relaxed) {
                return;
            }
            if webview.label().starts_with("app-") {
                let _ = webview.eval(SELFTEST_COLLECTOR);
            }
        })
        .plugin(tauri_plugin_dialog::init())
        .plugin(tauri_plugin_opener::init())
        .setup(move |app| {
            // 自检时用独立的 data 目录，别把测试数据写进真实的应用库
            let root = match &data_dir {
                Some(dir) => PathBuf::from(dir),
                None => app.path().app_data_dir()?,
            };
            let paths = Paths::new(root.clone())
                .map_err(|e| format!("建数据目录失败 {}: {e}", root.display()))?;
            let conn = db::open(&paths.db_file()).map_err(|e| {
                format!("打开数据库失败 {}: {e}", paths.db_file().display())
            })?;
            app.manage(AppState::new(paths, conn));
            if let Some(file) = import_once.clone() {
                // 单次导入：给脚本和 CI 用。导入完直接退出，省掉开窗和事件循环。
                let path = PathBuf::from(&file);
                let display = path
                    .file_name()
                    .and_then(|s| s.to_str())
                    .unwrap_or("imported")
                    .to_string();
                let result = {
                    let state = app.state::<AppState>();
                    let conn = state.db.lock().expect("数据库不可用");
                    import::import_file(&conn, &state.paths, &path, &display)
                };
                match result {
                    Ok(m) => {
                        println!("{}", serde_json::to_string_pretty(&m).unwrap_or_default());
                        std::process::exit(0);
                    }
                    Err(e) => {
                        eprintln!("导入失败: {e}");
                        std::process::exit(1);
                    }
                }
            }
            if open_sync {
                // 冒烟/截图用：页面加载完再打开同步面板
                let handle = app.handle().clone();
                std::thread::spawn(move || {
                    std::thread::sleep(std::time::Duration::from_millis(1600));
                    if let Some(w) = handle.get_webview_window("main") {
                        let _ = w.eval("window.dispatchEvent(new Event('lian:open-sync'))");
                    }
                });
            }

            // 历史列表 / 回滚：同样是无界面模式，跑完打印结果退出
            if dav_history_id.is_some() || dav_restore_id.is_some() {
                let handle = app.handle().clone();
                std::thread::spawn(move || {
                    let result = tauri::async_runtime::block_on(async move {
                        let state = handle.state::<AppState>();
                        let Some((cfg, pass)) = sync::config::load(&state.paths) else {
                            return Err("还没有配置网盘".to_string());
                        };
                        let client =
                            sync::webdav::DavClient::new(&cfg.url, &cfg.user, &pass)?;
                        if let Some(app_id) = dav_history_id {
                            let list = sync::history::list(&client, &cfg.dir, &app_id).await?;
                            return Ok::<serde_json::Value, String>(serde_json::json!({
                                "history": list
                            }));
                        }
                        let app_id = dav_restore_id.unwrap();
                        let name = history_name.ok_or_else(|| "缺 --history <name>".to_string())?;
                        let outcome = sync::history::restore(
                            &client, &state, &cfg.dir, &app_id, &name,
                        )
                        .await?;
                        Ok(serde_json::json!({ "restored": outcome }))
                    });
                    match result {
                        Ok(v) => {
                            println!("{}", serde_json::to_string_pretty(&v).unwrap_or_default());
                            std::process::exit(0);
                        }
                        Err(e) => {
                            eprintln!("失败: {e}");
                            std::process::exit(2);
                        }
                    }
                });
            }

            if let Some(app_id) = export_capsule_id.clone() {
                let state = app.state::<AppState>();
                let result = {
                    let conn = match state.db.lock() {
                        Ok(c) => c,
                        Err(_) => {
                            eprintln!("数据库不可用");
                            std::process::exit(2);
                        }
                    };
                    capsule_export::build(&conn, &state.paths, &app_id)
                };
                match result {
                    Ok((bytes, summary)) => {
                        let out = export_capsule_out.clone().unwrap_or_else(|| {
                            let name = apps::read(&state.paths, &app_id)
                                .map(|m| m.name)
                                .unwrap_or_else(|| app_id.clone());
                            format!("{name}.capsule")
                        });
                        if let Err(e) = std::fs::write(&out, &bytes) {
                            eprintln!("写 .capsule 失败: {e}");
                            std::process::exit(2);
                        }
                        println!(
                            "{}",
                            serde_json::json!({
                                "saved": true,
                                "path": out,
                                "bytes": bytes.len(),
                                "summary": summary
                            })
                        );
                        std::process::exit(0);
                    }
                    Err(e) => {
                        eprintln!("导出失败: {e}");
                        std::process::exit(2);
                    }
                }
            }
            if let Some(out) = export_backup_path.clone() {
                let state = app.state::<AppState>();
                match backup::build(&state) {
                    Ok((text, apps)) => {
                        if let Err(e) = std::fs::write(&out, text.as_bytes()) {
                            eprintln!("写备份失败: {e}");
                            std::process::exit(2);
                        }
                        println!(
                            "{}",
                            serde_json::json!({"saved": true, "path": out, "apps": apps})
                        );
                        std::process::exit(0);
                    }
                    Err(e) => {
                        eprintln!("导出失败: {e}");
                        std::process::exit(2);
                    }
                }
            }
            if let Some(input) = import_backup_path.clone() {
                let state = app.state::<AppState>();
                let text = match std::fs::read_to_string(&input) {
                    Ok(t) => t,
                    Err(e) => {
                        eprintln!("读不了这个文件: {e}");
                        std::process::exit(2);
                    }
                };
                match backup::import_text(&state, &text) {
                    Ok(summary) => {
                        println!("{}", serde_json::to_string_pretty(&summary).unwrap_or_default());
                        std::process::exit(if summary.failed.is_empty() { 0 } else { 1 });
                    }
                    Err(e) => {
                        eprintln!("导入失败: {e}");
                        std::process::exit(2);
                    }
                }
            }
            if let Some(cfg_path) = dav_sync.clone() {
                // 脚本/CI 用的无界面同步：跑完打印摘要并退出
                let handle = app.handle().clone();
                std::thread::spawn(move || {
                    let result = tauri::async_runtime::block_on(async move {
                        let raw = std::fs::read_to_string(&cfg_path)
                            .map_err(|e| format!("读配置失败: {e}"))?;
                        let v: serde_json::Value = serde_json::from_str(&raw)
                            .map_err(|e| format!("配置不是 JSON: {e}"))?;
                        let cfg = sync::config::DavConfig {
                            url: v["url"].as_str().unwrap_or("").to_string(),
                            user: v["user"].as_str().unwrap_or("").to_string(),
                            dir: v["dir"].as_str().unwrap_or("奁").to_string(),
                        }
                        .normalize();
                        let pass = v["password"].as_str().unwrap_or("").to_string();
                        let state = handle.state::<AppState>();
                        sync::engine::run(&state, &cfg, &pass).await
                    });
                    match result {
                        Ok(s) => {
                            println!(
                                "{}",
                                serde_json::to_string_pretty(&s).unwrap_or_default()
                            );
                            std::process::exit(if s.errors.is_empty() { 0 } else { 1 });
                        }
                        Err(e) => {
                            eprintln!("同步失败: {e}");
                            std::process::exit(2);
                        }
                    }
                });
            }
            if let Some(app_id) = open_app_id.clone() {
                // 调试/脚本用：直接把某个应用开起来，不经过首页点击
                open_app_in_background(app.handle().clone(), app_id);
            }
            if let Some(file) = selftest.clone() {
                start_selftest(app.handle().clone(), PathBuf::from(file));
            } else {
                // 双击文件启动：先导入再打开它。普通启动就只扫 import/ 目录。
                if let Some(file) = launch_file.clone() {
                    start_open_file(app.handle().clone(), PathBuf::from(file));
                }
                start_pending_import(app.handle().clone());
            }
            Ok(())
        })
        .register_asynchronous_uri_scheme_protocol("lian", |ctx, request, responder| {
            responder.respond(scheme::handle(
                ctx.app_handle(),
                ctx.webview_label(),
                request,
            ));
        })
        .invoke_handler(tauri::generate_handler![
            list_apps,
            import_file,
            open_app,
            remove_app,
            rename_app,
            set_permission,
            app_diagnostics,
            env_info,
            sync_config_get,
            sync_config_set,
            sync_test,
            sync_test_saved,
            sync_now,
            sync_clear,
            sync_history,
            sync_restore,
            export_backup,
            import_backup,
            export_capsule,
            open_external,
            bridge_call,
            selftest_report
        ])
        .run(tauri::generate_context!())
        .expect("奁启动失败");
}
