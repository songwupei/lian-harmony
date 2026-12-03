use std::fs;
use std::io;
use std::path::{Path, PathBuf};

/// 容器的数据根目录。布局与手机端 `filesDir` 一一对应：
///
/// ```text
/// <root>/
///   apps/<appId>/            应用代码（更新时整目录替换）
///   assets/<appId>/          应用附件（永不随代码更新删除）
///   databases/lian.db        所有应用共用的 SQLite
///   .history/                同步历史快照
///   import/                  自动导入目录
/// ```
///
/// 代码和数据分开放这件事在桌面端同样成立：重新导入一个应用只动
/// `apps/`，`assets/` 和库里的行都不碰。
#[derive(Clone, Debug)]
pub struct Paths {
    root: PathBuf,
}

impl Paths {
    pub fn new(root: PathBuf) -> io::Result<Self> {
        let p = Self { root };
        for dir in [
            p.apps_dir(),
            p.assets_root(),
            p.databases_dir(),
            p.history_dir(),
            p.import_dir(),
        ] {
            fs::create_dir_all(dir)?;
        }
        Ok(p)
    }

    pub fn root(&self) -> &Path {
        &self.root
    }

    pub fn apps_dir(&self) -> PathBuf {
        self.root.join("apps")
    }

    pub fn app_dir(&self, app_id: &str) -> PathBuf {
        self.apps_dir().join(app_id)
    }

    pub fn assets_root(&self) -> PathBuf {
        self.root.join("assets")
    }

    pub fn asset_dir(&self, app_id: &str) -> PathBuf {
        self.assets_root().join(app_id)
    }

    pub fn databases_dir(&self) -> PathBuf {
        self.root.join("databases")
    }

    pub fn db_file(&self) -> PathBuf {
        self.databases_dir().join("lian.db")
    }

    pub fn history_dir(&self) -> PathBuf {
        self.root.join(".history")
    }

    pub fn import_dir(&self) -> PathBuf {
        self.root.join("import")
    }
}

/// 把相对路径安全地拼到 base 下。
///
/// 这是整个资源服务的安全边界：应用可以请求 `assets/a.png`，但绝不能
/// 用 `../../databases/lian.db` 逃出自己的目录。任何 `..`、反斜杠、NUL 一律
/// 判死，不做「规范化后放行」—— 规范化在不同平台上的边界行为不一致，
/// 直接拒绝更好审计。
pub fn safe_join(base: &Path, rel: &str) -> Option<PathBuf> {
    if rel.is_empty() || rel.contains('\\') || rel.contains('\0') {
        return None;
    }
    let mut out = base.to_path_buf();
    let mut kept = 0usize;
    for part in rel.split('/') {
        if part.is_empty() || part == "." {
            continue;
        }
        if part == ".." {
            return None;
        }
        // Windows 上 `C:` 这类段会让 join 跳到盘符，必须挡掉
        if cfg!(windows) && part.contains(':') {
            return None;
        }
        out.push(part);
        kept += 1;
    }
    if kept == 0 {
        return None;
    }
    Some(out)
}

/// appId：反向域名风格，与鸿蒙 `APP_ID_RE` 同一条白名单。
///
/// appId 只作为绑定参数进 SQL、作为目录名进文件系统，所以这条校验是
/// **第二道**防线；它同时也挡住了 `..` 这类目录名。
pub fn valid_app_id(id: &str) -> bool {
    let bytes = id.as_bytes();
    if bytes.len() < 3 || bytes.len() > 64 {
        return false;
    }
    let head = bytes[0] as char;
    if !(head.is_ascii_lowercase() || head.is_ascii_digit()) {
        return false;
    }
    bytes
        .iter()
        .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || *b == b'.' || *b == b'-')
}
