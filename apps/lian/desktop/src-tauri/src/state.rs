use std::collections::HashMap;
use std::sync::Mutex;

use rusqlite::Connection;

use crate::paths::Paths;

/// 全局状态。三个字段都是「宿主自己的事实」，页面拿不到也不需要拿。
pub struct AppState {
    pub paths: Paths,
    pub db: Mutex<Connection>,
    /// 窗口 label → appId。桥接只认这张表。
    ///
    /// 为什么不把 appId 放在页面里让 JS 带上来：那是应用可控的输入。
    /// 应用只要能改这个值，就能读写别的应用的数据。appId 的唯一可信来源
    /// 必须是宿主的窗口句柄。
    pub windows: Mutex<HashMap<String, String>>,
}

impl AppState {
    pub fn new(paths: Paths, db: Connection) -> Self {
        Self {
            paths,
            db: Mutex::new(db),
            windows: Mutex::new(HashMap::new()),
        }
    }

    pub fn bind_window(&self, label: &str, app_id: &str) {
        if let Ok(mut map) = self.windows.lock() {
            map.insert(label.to_string(), app_id.to_string());
        }
    }

    pub fn unbind_window(&self, label: &str) {
        if let Ok(mut map) = self.windows.lock() {
            map.remove(label);
        }
    }

    pub fn app_of_window(&self, label: &str) -> Option<String> {
        self.windows.lock().ok()?.get(label).cloned()
    }
}
