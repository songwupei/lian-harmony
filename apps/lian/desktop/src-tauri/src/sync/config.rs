use std::fs;
use std::path::PathBuf;

use serde::{Deserialize, Serialize};

use crate::paths::Paths;

/// 网盘配置。**不含密码** —— 密码单独存在 `.davpass`（0600），
/// 这样 `sync.json` 可以放心被日志/界面读出来展示。
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DavConfig {
    /// 服务器地址，例如 `https://dav.jianguoyun.com/dav`
    pub url: String,
    pub user: String,
    /// 同步根目录名，默认「奁」。和手机端同一个默认值，两边才对得上。
    #[serde(default = "default_dir")]
    pub dir: String,
}

fn default_dir() -> String {
    "奁".into()
}

impl DavConfig {
    pub fn normalize(mut self) -> Self {
        if self.dir.trim().is_empty() {
            self.dir = default_dir();
        }
        self.url = self.url.trim().trim_end_matches('/').to_string();
        self.user = self.user.trim().to_string();
        self.dir = self.dir.trim().to_string();
        self
    }

    pub fn validate(&self) -> Result<(), String> {
        if self.url.is_empty() {
            return Err("服务器地址不能为空".into());
        }
        if !self.url.starts_with("https://") && !self.url.starts_with("http://") {
            return Err("服务器地址要以 https:// 或 http:// 开头".into());
        }
        if self.user.is_empty() {
            return Err("用户名不能为空".into());
        }
        Ok(())
    }
}

pub fn config_path(paths: &Paths) -> PathBuf {
    paths.root().join("sync.json")
}

pub fn password_path(paths: &Paths) -> PathBuf {
    paths.root().join(".davpass")
}

pub fn load(paths: &Paths) -> Option<(DavConfig, String)> {
    let raw = fs::read_to_string(config_path(paths)).ok()?;
    let config: DavConfig = serde_json::from_str(&raw).ok()?;
    let password = fs::read_to_string(password_path(paths)).unwrap_or_default();
    Some((config.normalize(), password))
}

pub fn save(paths: &Paths, config: &DavConfig, password: &str) -> Result<(), String> {
    let config = config.clone().normalize();
    config.validate()?;

    let raw = serde_json::to_string_pretty(&config).map_err(|e| e.to_string())?;
    write_private(&config_path(paths), raw.as_bytes())?;
    write_private(&password_path(paths), password.as_bytes())?;
    Ok(())
}

pub fn clear(paths: &Paths) {
    let _ = fs::remove_file(config_path(paths));
    let _ = fs::remove_file(password_path(paths));
}

/// 0600 写文件。密码文件用这个 —— 它挡不住 root，但挡得住同机其他用户
/// 和一次手滑的 `cat`。
///
/// 未接入系统钥匙串（Linux 上要 D-Bus secret-service，无头环境常常没有）。
/// 这一条是已知偏差，README 里写明了。
fn write_private(path: &std::path::Path, bytes: &[u8]) -> Result<(), String> {
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir).map_err(|e| format!("建目录失败: {e}"))?;
    }
    fs::write(path, bytes).map_err(|e| format!("写配置失败: {e}"))?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        let _ = fs::set_permissions(path, fs::Permissions::from_mode(0o600));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalize_trims_and_defaults() {
        let c = DavConfig {
            url: " https://dav.jianguoyun.com/dav/ ".into(),
            user: " me ".into(),
            dir: "  ".into(),
        }
        .normalize();
        assert_eq!(c.url, "https://dav.jianguoyun.com/dav");
        assert_eq!(c.user, "me");
        assert_eq!(c.dir, "奁");
    }

    #[test]
    fn validate_rejects_bad_url() {
        let c = DavConfig {
            url: "dav.example.com".into(),
            user: "u".into(),
            dir: "奁".into(),
        };
        assert!(c.validate().is_err());
    }
}
