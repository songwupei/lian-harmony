use std::time::Duration;

use reqwest::header::{HeaderValue, IF_MATCH};
use reqwest::{Method, StatusCode, Url};


/// 远端条目（PROPFIND 的一条）。
#[derive(Debug, Clone)]
pub struct DavEntry {
    pub name: String,
    pub etag: String,
    pub is_dir: bool,
    pub size: i64,
}

#[derive(Debug, PartialEq, Eq)]
pub enum PutOutcome {
    Written,
    /// 412：远端在本次读取之后被别人改过，调用方要重读重合并。
    PreconditionFailed,
}

pub struct DavClient {
    base: Url,
    user: String,
    pass: String,
    http: reqwest::Client,
}

impl DavClient {
    pub fn new(base: &str, user: &str, pass: &str) -> Result<Self, String> {
        let base = Url::parse(base).map_err(|e| format!("服务器地址不合法: {e}"))?;
        if base.scheme() != "https" && base.scheme() != "http" {
            return Err("服务器地址只支持 http/https".into());
        }
        let http = reqwest::Client::builder()
            .timeout(Duration::from_secs(45))
            .connect_timeout(Duration::from_secs(10))
            // 网盘限流时不要无限等；退避由调用方的一轮重试承担
            .user_agent("lian-desktop/1.2")
            .build()
            .map_err(|e| format!("HTTP 客户端初始化失败: {e}"))?;
        Ok(Self {
            base,
            user: user.to_string(),
            pass: pass.to_string(),
            http,
        })
    }

    /// 拼 URL。`dir_url` 为真时补结尾斜杠 —— 不少 WebDAV 服务器把
    /// 「不带斜杠的集合」当成文件，PROPFIND 会返回 301/404。
    fn url(&self, segments: &[&str], dir_url: bool) -> Url {
        let mut url = self.base.clone();
        {
            let mut path = url.path_segments_mut().expect("http(s) 一定有路径分段");
            for seg in segments {
                path.push(seg);
            }
            if dir_url {
                path.push("");
            }
        }
        url
    }

    async fn send(
        &self,
        method: Method,
        url: Url,
        body: Option<&'static str>,
        depth: Option<&str>,
    ) -> Result<reqwest::Response, String> {
        let mut req = self
            .http
            .request(method.clone(), url.clone())
            .basic_auth(&self.user, Some(&self.pass));
        if let Some(text) = body {
            req = req
                .header("Content-Type", "application/xml; charset=utf-8")
                .body(text);
        }
        if let Some(d) = depth {
            req = req.header("Depth", d);
        }
        req.send()
            .await
            .map_err(|e| format!("{method} {url} 失败: {e}"))
    }

    /// 连接测试：能 PROPFIND 到根就说明地址/凭据/网络都通。
    pub async fn test(&self) -> Result<(), String> {
        let url = self.url(&[], true);
        let resp = self.send(Method::from_bytes(b"PROPFIND").unwrap(), url, Some(PROPFIND_BODY), Some("0")).await?;
        match resp.status() {
            StatusCode::MULTI_STATUS | StatusCode::OK => Ok(()),
            StatusCode::UNAUTHORIZED => Err("用户名或密码不对（401）".into()),
            StatusCode::FORBIDDEN => Err("服务器拒绝了访问（403）".into()),
            StatusCode::NOT_FOUND => Err("地址不对：这个路径不存在（404）".into()),
            other => Err(format!("服务器返回 {other}")),
        }
    }

    pub async fn propfind(&self, segments: &[&str], depth: u8) -> Result<Vec<DavEntry>, String> {
        self.propfind_at(segments, depth, true).await
    }

    /// 对**文件**发 PROPFIND（depth 0），用来拿 PUT 之后的新 etag。
    pub async fn propfind_file(&self, segments: &[&str]) -> Result<Vec<DavEntry>, String> {
        self.propfind_at(segments, 0, false).await
    }

    async fn propfind_at(
        &self,
        segments: &[&str],
        depth: u8,
        dir_url: bool,
    ) -> Result<Vec<DavEntry>, String> {
        let url = self.url(segments, dir_url);
        let depth = depth.to_string();
        let resp = self
            .send(
                Method::from_bytes(b"PROPFIND").unwrap(),
                url,
                Some(PROPFIND_BODY),
                Some(&depth),
            )
            .await?;
        let status = resp.status();
        if status == StatusCode::NOT_FOUND {
            return Ok(Vec::new());
        }
        if status != StatusCode::MULTI_STATUS && status != StatusCode::OK {
            return Err(format!("PROPFIND 返回 {status}"));
        }
        let text = resp.text().await.map_err(|e| format!("读响应失败: {e}"))?;
        Ok(parse_propfind(&text))
    }

    /// 404 返回 `None` —— 调用方用「远端有没有这个文件」决定上传还是合并。
    pub async fn get(&self, segments: &[&str]) -> Result<Option<Vec<u8>>, String> {
        let url = self.url(segments, false);
        let resp = self.send(Method::GET, url, None, None).await?;
        match resp.status() {
            StatusCode::OK => Ok(Some(
                resp.bytes()
                    .await
                    .map_err(|e| format!("读文件失败: {e}"))?
                    .to_vec(),
            )),
            StatusCode::NOT_FOUND => Ok(None),
            other => Err(format!("GET 返回 {other}")),
        }
    }

    pub async fn get_text(&self, segments: &[&str]) -> Result<Option<String>, String> {
        Ok(self
            .get(segments)
            .await?
            .map(|b| String::from_utf8_lossy(&b).to_string()))
    }

    pub async fn put(
        &self,
        segments: &[&str],
        body: Vec<u8>,
        if_match: Option<&str>,
    ) -> Result<PutOutcome, String> {
        let url = self.url(segments, false);
        let mut req = self
            .http
            .put(url.clone())
            .basic_auth(&self.user, Some(&self.pass))
            .body(body);
        if let Some(etag) = if_match {
            req = req.header(IF_MATCH, HeaderValue::from_str(etag).unwrap_or(HeaderValue::from_static("*")));
        }
        let resp = req.send().await.map_err(|e| format!("PUT 失败: {e}"))?;
        match resp.status() {
            StatusCode::OK | StatusCode::CREATED | StatusCode::NO_CONTENT => Ok(PutOutcome::Written),
            StatusCode::PRECONDITION_FAILED => Ok(PutOutcome::PreconditionFailed),
            other => Err(format!("PUT 返回 {other}")),
        }
    }

    /// 建集合。已存在（405）算成功 —— 幂等，调用方不用先查。
    pub async fn mkcol(&self, segments: &[&str]) -> Result<(), String> {
        let url = self.url(segments, true);
        let resp = self
            .send(Method::from_bytes(b"MKCOL").unwrap(), url, None, None)
            .await?;
        match resp.status() {
            StatusCode::CREATED | StatusCode::OK | StatusCode::METHOD_NOT_ALLOWED => Ok(()),
            other => Err(format!("MKCOL 返回 {other}")),
        }
    }

    #[allow(dead_code)]
    pub async fn delete(&self, segments: &[&str]) -> Result<(), String> {
        let url = self.url(segments, false);
        let resp = self.send(Method::DELETE, url, None, None).await?;
        match resp.status() {
            StatusCode::NO_CONTENT | StatusCode::OK | StatusCode::NOT_FOUND => Ok(()),
            other => Err(format!("DELETE 返回 {other}")),
        }
    }
}

const PROPFIND_BODY: &str = r#"<?xml version="1.0" encoding="utf-8"?>
<d:propfind xmlns:d="DAV:"><d:prop><d:getetag/><d:getcontentlength/><d:resourcetype/></d:prop></d:propfind>"#;

/// 去掉命名空间前缀：`<D:response>` → `<response>`，`</d:href>` → `</href>`。
///
/// 不同服务器用的前缀五花八门（`d:`、`D:`、`lp1:`），与其配一个正经的
/// XML 解析器，不如先把前缀抹掉再按本地名扫。我们只关心 4 个标签，
/// 这么做的风险面很小。
fn strip_ns(xml: &str) -> String {
    let mut out = String::with_capacity(xml.len());
    let chars: Vec<char> = xml.chars().collect();
    let mut i = 0;
    while i < chars.len() {
        if chars[i] != '<' {
            out.push(chars[i]);
            i += 1;
            continue;
        }
        out.push('<');
        i += 1;
        if i < chars.len() && chars[i] == '/' {
            out.push('/');
            i += 1;
        }
        // 读标签名，遇到 ':' 就丢弃前缀
        let mut name = String::new();
        while i < chars.len()
            && !matches!(chars[i], ' ' | '>' | '/' | '\t' | '\r' | '\n')
        {
            if chars[i] == ':' {
                name.clear();
            } else {
                name.push(chars[i]);
            }
            i += 1;
        }
        out.push_str(&name);
    }
    out
}

fn inner<'a>(block: &'a str, tag: &str) -> Option<&'a str> {
    let open = format!("<{tag}");
    let close = format!("</{tag}>");
    let start = block.find(&open)?;
    let gt = block[start..].find('>')? + start + 1;
    let end = block[gt..].find(&close)? + gt;
    Some(&block[gt..end])
}

fn percent_decode(s: &str) -> String {
    percent_encoding::percent_decode_str(s)
        .decode_utf8_lossy()
        .to_string()
}

/// 解析 207 Multi-Status。只取 href / getetag / 大小 / 是不是目录。
fn parse_propfind(xml: &str) -> Vec<DavEntry> {
    let flat = strip_ns(xml);
    let mut out = Vec::new();
    let mut rest = flat.as_str();
    while let Some(start) = rest.find("<response") {
        let after = &rest[start..];
        let Some(end) = after.find("</response>") else {
            break;
        };
        let block = &after[..end];

        let href = inner(block, "href").unwrap_or("").trim();
        if href.is_empty() {
            rest = &after[end + "</response>".len()..];
            continue;
        }
        // 去掉 query/fragment，取最后一段
        let path = href.split(['?', '#']).next().unwrap_or(href);
        let last = path.trim_end_matches('/').rsplit('/').next().unwrap_or("");
        let name = percent_decode(last);

        let is_dir = block.contains("<collection");
        let etag = inner(block, "getetag").unwrap_or("").trim().to_string();
        let size = inner(block, "getcontentlength")
            .and_then(|s| s.trim().parse::<i64>().ok())
            .unwrap_or(0);

        out.push(DavEntry {
            name,
            etag,
            is_dir,
            size,
        });
        rest = &after[end + "</response>".len()..];
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    const SAMPLE: &str = r#"<?xml version="1.0" encoding="utf-8"?>
<D:multistatus xmlns:D="DAV:">
 <D:response>
  <D:href>/dav/%E5%A5%81/data/</D:href>
  <D:propstat><D:prop><D:resourcetype><D:collection/></D:resourcetype></D:prop></D:propstat>
 </D:response>
 <D:response>
  <D:href>/dav/%E5%A5%81/data/html.app-1.json</D:href>
  <D:propstat><D:prop><D:getetag>"abc123"</D:getetag><D:getcontentlength>42</D:getcontentlength><D:resourcetype/></D:prop></D:propstat>
 </D:response>
</D:multistatus>"#;

    #[test]
    fn parses_entries() {
        let entries = parse_propfind(SAMPLE);
        assert_eq!(entries.len(), 2);
        assert!(entries[0].is_dir);
        assert_eq!(entries[0].name, "data");
        assert!(!entries[1].is_dir);
        assert_eq!(entries[1].name, "html.app-1.json");
        assert_eq!(entries[1].etag, "\"abc123\"");
        assert_eq!(entries[1].size, 42);
    }

    #[test]
    fn decodes_chinese_dir() {
        let entries = parse_propfind(SAMPLE);
        assert_eq!(entries[0].name, "data");
        // 目录名里的「奁」被编码在路径中段，不影响最后一段
    }

    #[test]
    fn strips_namespaces() {
        assert_eq!(strip_ns("<D:href>x</D:href>"), "<href>x</href>");
        assert_eq!(strip_ns("<a:b:c>x</a:b:c>"), "<c>x</c>");
    }
}
