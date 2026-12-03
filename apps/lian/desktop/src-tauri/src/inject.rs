/// 把垫片和桥接适配层注入入口 HTML。
///
/// 顺序是**硬约束**，不能调换：
///
/// 1. `__capsuleLSSeed` —— 垫片会把 `localStorage` 换成走容器的实现，而应用
///    第一行脚本就可能 `getItem()`。种子必须是同步可得的字面量，晚一轮就会
///    让应用读到空值、拿默认值渲染，甚至把真实数据覆盖回去。
/// 2. `capsuleBridge` 适配层 —— 垫片执行时会读它，必须是同步存在的对象。
/// 3. `capsule-shim.js` —— 它负责把平铺方法包装成 `window.capsule`。
pub fn inject(html: &str, ls_json: &str, info_json: &str, asset_base: &str) -> String {
    let viewport = if has_viewport(html) {
        ""
    } else {
        "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">\n"
    };

    let seed = format!(
        "<script>window.__capsuleLSSeed={};</script>\n",
        escape_inline(ls_json)
    );
    let env = format!(
        "<script>window.__capsuleInfo={};window.__capsuleAssetBase={};</script>\n",
        serde_json::to_string(info_json).unwrap_or_else(|_| "\"{}\"".into()),
        serde_json::to_string(asset_base).unwrap_or_else(|_| "\"lian://asset/\"".into())
    );
    let adapter = format!("<script>{}</script>\n", ADAPTER);
    let shim = "<script src=\"/v1/capsule-shim.js\"></script>\n";

    insert_after_head(html, &format!("{viewport}{seed}{env}{adapter}{shim}"))
}

fn has_viewport(html: &str) -> bool {
    let lower = html.to_ascii_lowercase();
    lower.contains("name=\"viewport\"") || lower.contains("name='viewport'")
}

/// 内联脚本里的 `</script>` 会提前结束标签 —— 应用存的数据里完全可能含这个串。
fn escape_inline(json: &str) -> String {
    let lower = json.to_ascii_lowercase();
    if !lower.contains("</script") {
        return json.to_string();
    }
    let mut out = String::with_capacity(json.len() + 8);
    let mut rest = json;
    loop {
        let lower_rest = rest.to_ascii_lowercase();
        let Some(pos) = lower_rest.find("</script") else {
            out.push_str(rest);
            break;
        };
        out.push_str(&rest[..pos]);
        out.push_str("<\\/script");
        rest = &rest[pos + "</script".len()..];
    }
    out
}

/// 插到 `<head ...>` 之后。没有 head 就退到 `<html ...>` 之后，再没有就放最前。
fn insert_after_head(html: &str, snippet: &str) -> String {
    let lower = html.to_ascii_lowercase();

    if let Some(pos) = lower.find("<head") {
        if let Some(gt) = html[pos..].find('>') {
            let at = pos + gt + 1;
            return format!("{}{}{}", &html[..at], snippet, &html[at..]);
        }
    }
    if let Some(pos) = lower.find("<html") {
        if let Some(gt) = html[pos..].find('>') {
            let at = pos + gt + 1;
            return format!("{}{}{}", &html[..at], snippet, &html[at..]);
        }
    }
    format!("{snippet}{html}")
}

/// 给应用页面生成的 CSP。
///
/// 和手机端 `Csp.build` 同一条思路：`script-src` 必须放开内联和 eval（单文件
/// 应用的业务代码就是内联脚本），所以真正有约束力的是 `connect-src`。
/// `network` 权限没给时它是 `'none'` —— 应用在浏览器层面真的发不出请求，
/// 不是「约定你别联网」。
///
/// 桌面端多出两个必须放行的源：Tauri 自己的 IPC（`ipc:` /
/// `http://ipc.localhost`）和协议自己。它们不是网络出口，是宿主与页面之间的
/// 通道 —— 不放行的话 `window.capsule` 所有调用都会失败。
pub fn csp(network: bool) -> String {
    // `lian:` 必须显式写出来：自定义 scheme 在 WebKitGTK 上的 origin 可能是
    // 不透明的，`'self'` 不一定能匹配到 `lian://localhost`。写 scheme 源更稳。
    let connect = if network {
        "connect-src 'self' lian: ipc: http://ipc.localhost https: http: wss: ws:".to_string()
    } else {
        // 注意：这里不能写 'none'，否则连桥接都调不通
        "connect-src 'self' lian: ipc: http://ipc.localhost".to_string()
    };

    [
        "default-src 'self' lian:".to_string(),
        "img-src 'self' lian: data: blob:".to_string(),
        "media-src 'self' lian: data: blob:".to_string(),
        "font-src 'self' lian: data:".to_string(),
        "style-src 'self' 'unsafe-inline'".to_string(),
        "script-src 'self' 'unsafe-inline' 'unsafe-eval'".to_string(),
        connect,
        "object-src 'none'".to_string(),
        "base-uri 'none'".to_string(),
        "frame-ancestors 'none'".to_string(),
        "form-action 'self' lian:".to_string(),
    ]
    .join("; ")
}

/// `native.getInfo()` 的载荷。
pub fn info_json(app_id: &str, format: &str, bento_runtime_size: i64) -> String {
    // platform 是**宿主类型**，不是操作系统：应用据此做平台分支，
    // 想知道具体系统可以看 navigator.userAgent。三端取值：harmony / android / desktop。
    let platform = "desktop";
    format!(
        "{{\"appId\":{},\"apiVersion\":1,\"platform\":{},\"format\":{},\"bentoRuntimeSize\":{}}}",
        serde_json::to_string(app_id).unwrap_or_default(),
        serde_json::to_string(platform).unwrap_or_default(),
        serde_json::to_string(format).unwrap_or_default(),
        bento_runtime_size
    )
}

pub fn asset_base(app_id: &str) -> String {
    format!("lian://localhost/asset/{app_id}/")
}

/// 桥接适配层。
///
/// 垫片用的是「同步方法 + 回调 ID」协议：`bridge[method](payloadJson, id)` 立刻
/// 返回，结果通过 `window.__capsuleDeliver(id, json)` 送回。Tauri 的 IPC 本身
/// 是异步的，所以这里就是在两者之间搭一座桥 —— **垫片一行都不用改**。
///
/// 这也是三端共用同一份 `capsule-shim.js` 的原因：差异全部收敛在适配层。
const ADAPTER: &str = r#"
(function(){
  if (window.capsuleBridge && window.capsuleBridge.infoSync) { return; }
  var methods = [
    'collectionInsert','collectionFind','collectionFindOne','collectionUpdate',
    'collectionDelete','collectionCount',
    'assetAdd','assetList','assetGetMeta','assetReadBytes','assetDelete','assetDeleteAll',
    'metaGetAll','metaSet','metaRemove','metaInjectUi',
    'lsSet','lsRemove','lsClear',
    'fileSave','bentoApplyRuntime','pageError','diagnostics'
  ];
  function deliver(cb, json) {
    try {
      window.__capsuleDeliver(cb, typeof json === 'string' ? json : JSON.stringify(json));
    } catch (e) {
      console.warn('[lian] 回传失败: ' + (e && e.message));
    }
  }
  function call(method, payload, cb) {
    var text = (payload === undefined || payload === null) ? '{}' : payload;
    var internals = window.__TAURI_INTERNALS__;
    if (!internals || typeof internals.invoke !== 'function') {
      deliver(cb, { ok: false, error: 'ipc_unavailable', message: '宿主 IPC 未就绪' });
      return;
    }
    internals.invoke('bridge_call', { method: method, payload: text })
      .then(function(json){ deliver(cb, json); })
      .catch(function(e){
        deliver(cb, { ok: false, error: 'ipc_error', message: String((e && e.message) || e) });
      });
  }
  var bridge = {};
  for (var i = 0; i < methods.length; i++) {
    (function(m){ bridge[m] = function(payload, cb){ call(m, payload, cb); }; })(methods[i]);
  }
  // 同步方法，不走回调通道：桥接就绪检测用它，不该依赖一个可能还没接上的异步通道
  bridge.infoSync = function(){ return window.__capsuleInfo || '{}'; };
  window.capsuleBridge = bridge;
})();
"#;

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn injects_after_head() {
        let out = inject("<html><head><title>x</title></head><body></body></html>", "{}", "{}", "lian://a/");
        assert!(out.contains("__capsuleLSSeed"));
        assert!(out.contains("/v1/capsule-shim.js"));
        assert!(out.find("__capsuleLSSeed").unwrap() < out.find("capsule-shim.js").unwrap());
    }

    #[test]
    fn escapes_closing_script() {
        let out = inject("<head></head>", "{\"k\":\"</script>\"}", "{}", "x");
        assert!(out.contains("<\\/script"));
        assert!(!out.contains("__capsuleLSSeed={\"k\":\"</script>\"}"));
    }

    #[test]
    fn no_network_blocks_connect() {
        let c = csp(false);
        assert!(c.contains("connect-src 'self' lian: ipc: http://ipc.localhost"));
        assert!(!c.contains("https:"));
    }
}
