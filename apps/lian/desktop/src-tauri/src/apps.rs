use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::paths::{valid_app_id, Paths};

pub const MANIFEST: &str = "manifest.json";

fn default_version() -> String {
    "0.0.0".into()
}
fn default_entry() -> String {
    "index.html".into()
}
fn default_format() -> String {
    "builtin".into()
}

/// 应用目录下的 `manifest.json`。字段与手机端 `AppManifest` 一一对应，
/// 序列化用 camelCase —— 两端的 manifest 要能互相读懂（同步会传它）。
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct Manifest {
    /// 缺省时以目录名为准；不要因为 manifest 少一个展示字段就判定应用不存在
    #[serde(default)]
    pub app_id: String,
    #[serde(default)]
    pub name: String,
    #[serde(default = "default_version")]
    pub version: String,
    #[serde(default = "default_entry")]
    pub entry: String,
    #[serde(default)]
    pub description: String,
    #[serde(default = "default_format")]
    pub format: String,
    #[serde(default)]
    pub imported_at: String,
    /// 应用本体的内容指纹。**判断代码变没变要用它，不要用 version** ——
    /// 三个导入器写的 version 都是常量 `1.0.0`，永远不变。
    #[serde(default)]
    pub content_hash: String,
    #[serde(default)]
    pub update_url: String,
    /// 应用来源（`builtin` / 导入时记的文件名）。手机端十个字段之一。
    #[serde(default)]
    pub origin: String,
}

/// 首页一行：manifest + 已授予的权限。
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AppView {
    #[serde(flatten)]
    pub manifest: Manifest,
    pub permissions: Vec<String>,
}

pub fn manifest_path(paths: &Paths, app_id: &str) -> PathBuf {
    paths.app_dir(app_id).join(MANIFEST)
}

pub fn is_installed(paths: &Paths, app_id: &str) -> bool {
    manifest_path(paths, app_id).is_file()
}

pub fn read(paths: &Paths, app_id: &str) -> Option<Manifest> {
    if !valid_app_id(app_id) {
        return None;
    }
    let raw = fs::read_to_string(manifest_path(paths, app_id)).ok()?;
    let mut manifest: Manifest = serde_json::from_str(&raw).ok()?;
    // 目录名是身份的唯一来源，manifest 里写错也不用
    if manifest.app_id != app_id {
        manifest.app_id = app_id.to_string();
    }
    if manifest.name.trim().is_empty() {
        manifest.name = app_id.to_string();
    }
    Some(manifest)
}

pub fn write(paths: &Paths, manifest: &Manifest) -> io::Result<()> {
    let dir = paths.app_dir(&manifest.app_id);
    fs::create_dir_all(&dir)?;
    let raw = serde_json::to_string_pretty(manifest).unwrap_or_default();
    write_atomic(&dir.join(MANIFEST), raw.as_bytes())
}

/// 先写临时文件再 rename。中途断电不会留下半份 manifest —— 它坏了，
/// 这个应用就从首页消失了，而数据其实还在。
pub fn write_atomic(path: &Path, bytes: &[u8]) -> io::Result<()> {
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir)?;
    }
    let tmp = path.with_extension(format!(
        "{}.tmp",
        path.extension().and_then(|e| e.to_str()).unwrap_or("")
    ));
    fs::write(&tmp, bytes)?;
    fs::rename(&tmp, path)
}

pub fn scan(paths: &Paths) -> Vec<Manifest> {
    let mut out = Vec::new();
    let Ok(entries) = fs::read_dir(paths.apps_dir()) else {
        return out;
    };
    for entry in entries.flatten() {
        if !entry.path().is_dir() {
            continue;
        }
        let Some(name) = entry.file_name().to_str().map(str::to_string) else {
            continue;
        };
        if let Some(m) = read(paths, &name) {
            out.push(m);
        }
    }
    // 最近导入的在前；同一时刻按名字排，保证刷新前后顺序稳定
    out.sort_by(|a, b| b.imported_at.cmp(&a.imported_at).then(a.name.cmp(&b.name)));
    out
}

/// 移除应用**代码**。数据和附件不删 —— 重新导入同一个应用时它们应该还在。
pub fn remove_code(paths: &Paths, app_id: &str) -> io::Result<()> {
    let dir = paths.app_dir(app_id);
    if dir.exists() {
        fs::remove_dir_all(dir)?;
    }
    Ok(())
}
