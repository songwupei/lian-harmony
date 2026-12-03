use std::fs;

use percent_encoding::percent_decode_str;
use tauri::http::{Request, Response, StatusCode};
use tauri::{AppHandle, Manager};

use crate::db;
use crate::inject;
use crate::paths::safe_join;
use crate::resources;
use crate::state::AppState;

/// `lian://localhost/<...>` 的资源出口。
///
/// URL 布局（桌面端自己的约定，与手机端等价）：
///
/// ```text
/// lian://localhost/app/<appId>/<entry>      应用代码（入口要注入垫片）
/// lian://localhost/v1/<file>                平台资源（垫片 / 设计系统）
/// lian://localhost/asset/<appId>/<assetId>  应用附件
/// ```
///
/// 手机端把 appId 放在 host 上，桌面端放在路径里 —— 因为 Windows 的 WebView2
/// 只认 `http(s)`，Tauri 会把自定义 scheme 改写成 `http://<scheme>.localhost`，
/// host 位置留不住。路径位置三端稳定，且根绝对路径 `/v1/...` 仍然能解析。
pub fn handle(app: &AppHandle, webview_label: &str, request: Request<Vec<u8>>) -> Response<Vec<u8>> {
    let raw_path = request.uri().path().to_string();
    let segments: Vec<String> = raw_path
        .trim_start_matches('/')
        .split('/')
        .map(|s| percent_decode_str(s).decode_utf8_lossy().to_string())
        .collect();

    match segments.first().map(String::as_str) {
        Some("v1") => serve_platform(&segments[1..]),
        Some("asset") => serve_asset(app, webview_label, &segments[1..]),
        Some("app") => serve_app(app, webview_label, &segments[1..]),
        _ => not_found("404 Not Found"),
    }
}

fn serve_platform(rest: &[String]) -> Response<Vec<u8>> {
    if rest.is_empty() {
        return not_found("404 Not Found");
    }
    let rel = rest.join("/");
    match rel.as_str() {
        "capsule-shim.js" => bytes_response(resources::SHIM_JS.to_vec(), "application/javascript", None),
        "design-system.css" => bytes_response(resources::DESIGN_CSS.to_vec(), "text/css", None),
        _ => not_found(&format!("404 {rel}")),
    }
}

fn serve_asset(app: &AppHandle, webview_label: &str, rest: &[String]) -> Response<Vec<u8>> {
    if rest.len() != 2 {
        return forbidden("403 Forbidden");
    }
    let (app_id, asset_id) = (&rest[0], &rest[1]);
    let state = app.state::<AppState>();
    if !crate::paths::valid_app_id(app_id) || asset_id.is_empty() || asset_id.contains('/') {
        return forbidden("403 Forbidden");
    }
    // 跨应用读取：所有应用共用 `lian://localhost` 这一个 origin，路径里的
    // appId 是**应用可控**的。真正可信的是「哪个窗口在请求」。
    if state.app_of_window(webview_label).as_deref() != Some(app_id.as_str()) {
        return forbidden("403 跨应用访问被拒");
    }
    let dir = state.paths.asset_dir(app_id);
    let Some(file) = safe_join(&dir, asset_id) else {
        return forbidden("403 Forbidden");
    };
    match fs::read(&file) {
        Ok(body) => bytes_response(body, mime_of(asset_id), None),
        Err(_) => not_found(&format!("404 {asset_id}")),
    }
}

fn serve_app(app: &AppHandle, webview_label: &str, rest: &[String]) -> Response<Vec<u8>> {
    if rest.len() < 2 {
        return not_found("404 Not Found");
    }
    let app_id = &rest[0];
    let rel = rest[1..].join("/");
    let state = app.state::<AppState>();

    // 同上：appId 来自 URL，不能作为身份凭据。窗口绑定才是。
    if state.app_of_window(webview_label).as_deref() != Some(app_id.as_str()) {
        return forbidden("403 跨应用访问被拒");
    }

    let Some(manifest) = crate::apps::read(&state.paths, app_id) else {
        return not_found("404 应用不存在");
    };
    let dir = state.paths.app_dir(app_id);
    let Some(file) = safe_join(&dir, &rel) else {
        return forbidden("403 Forbidden");
    };
    let Ok(body) = fs::read(&file) else {
        return not_found(&format!("404 {rel}"));
    };

    if rel != manifest.entry {
        return bytes_response(body, mime_of(&rel), None);
    }

    // ---- 入口页：注入垫片、给 CSP ----
    let Ok(html) = String::from_utf8(body) else {
        return bytes_response(Vec::new(), "text/html", None);
    };
    let (ls_json, network) = {
        let Ok(conn) = state.db.lock() else {
            return server_error("500 数据库不可用");
        };
        (
            crate::docs::local_storage_dump(&conn, app_id),
            db::is_granted(&conn, app_id, "network"),
        )
    };

    let info = inject::info_json(app_id, &manifest.format, bento_runtime_size(app, app_id));
    let injected = inject::inject(&html, &ls_json, &info, &inject::asset_base(app_id));
    bytes_response(
        injected.into_bytes(),
        "text/html; charset=utf-8",
        Some(inject::csp(network)),
    )
}

/// Bento 应用的随包运行时大小：垫片靠它判断「文档内更新」还是「普通另存为」。
fn bento_runtime_size(app: &AppHandle, app_id: &str) -> i64 {
    let state = app.state::<AppState>();
    let Some(manifest) = crate::apps::read(&state.paths, app_id) else {
        return 0;
    };
    if manifest.format != "bento" {
        return 0;
    }
    let Ok(html) = fs::read_to_string(state.paths.app_dir(app_id).join(&manifest.entry)) else {
        return 0;
    };
    crate::bento::runtime_size(&html)
}

fn bytes_response(body: Vec<u8>, mime: &str, csp: Option<String>) -> Response<Vec<u8>> {
    let mut builder = Response::builder()
        .status(StatusCode::OK)
        .header("Content-Type", mime)
        // 应用代码会被重新导入替换，缓存住就是「改了不生效」
        .header("Cache-Control", "no-store")
        .header("X-Content-Type-Options", "nosniff");
    if let Some(policy) = csp {
        builder = builder.header("Content-Security-Policy", policy);
    }
    builder.body(body).unwrap_or_else(|_| {
        Response::builder()
            .status(StatusCode::INTERNAL_SERVER_ERROR)
            .body(Vec::new())
            .expect("空响应不会失败")
    })
}

fn not_found(message: &str) -> Response<Vec<u8>> {
    text(StatusCode::NOT_FOUND, message)
}

fn forbidden(message: &str) -> Response<Vec<u8>> {
    text(StatusCode::FORBIDDEN, message)
}

fn server_error(message: &str) -> Response<Vec<u8>> {
    text(StatusCode::INTERNAL_SERVER_ERROR, message)
}

fn text(status: StatusCode, message: &str) -> Response<Vec<u8>> {
    Response::builder()
        .status(status)
        .header("Content-Type", "text/plain; charset=utf-8")
        .body(message.as_bytes().to_vec())
        .unwrap_or_else(|_| Response::new(Vec::new()))
}

/// MIME 表与鸿蒙 `SchemeRouter.mimeOf` 一致。
fn mime_of(path: &str) -> &'static str {
    let ext = path
        .rsplit_once('.')
        .map(|(_, e)| e.to_ascii_lowercase())
        .unwrap_or_default();
    match ext.as_str() {
        "html" | "htm" => "text/html; charset=utf-8",
        "js" | "mjs" => "application/javascript",
        "css" => "text/css",
        "json" => "application/json",
        "txt" | "md" => "text/plain; charset=utf-8",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "gif" => "image/gif",
        "webp" => "image/webp",
        "svg" => "image/svg+xml",
        "ico" => "image/x-icon",
        "woff" => "font/woff",
        "woff2" => "font/woff2",
        "ttf" => "font/ttf",
        "otf" => "font/otf",
        "mp3" => "audio/mpeg",
        "wav" => "audio/wav",
        "mp4" => "video/mp4",
        "pdf" => "application/pdf",
        "wasm" => "application/wasm",
        _ => "application/octet-stream",
    }
}
