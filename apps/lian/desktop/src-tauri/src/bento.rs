/// Bento 文档的运行时块。
///
/// 文档结构（见 `capsule-shim.js` 的 `scriptBlock`）：
///
/// ```html
/// <script id="bento-rt" data-len="735819">…运行时…</script>
/// <style id="bento-rt-css">…</style>
/// <script id="bento-doc" type="application/bento+json">…内容…</script>
/// ```
///
/// 「文档内更新」只换前两块，`#bento-doc` 一个字节都不动 —— 那是用户的文档。
pub const RT_ID: &str = "bento-rt";
pub const RT_CSS_ID: &str = "bento-rt-css";
pub const DOC_TYPE: &str = "application/bento+json";

/// 运行时块声明的大小。垫片拿它和下载到的文档比：比当前新才当作「更新」。
pub fn runtime_size(html: &str) -> i64 {
    let Some(pos) = html.find(&format!("id=\"{RT_ID}\"")) else {
        return 0;
    };
    let start = html[..pos].rfind("<script").unwrap_or(0);
    let end = html[pos..].find('>').map(|i| pos + i).unwrap_or(pos);
    let tag = &html[start..end];
    parse_attr(tag, "data-len")
}

fn parse_attr(tag: &str, name: &str) -> i64 {
    let needle = format!("{name}=\"");
    let Some(pos) = tag.find(&needle) else {
        return 0;
    };
    let rest = &tag[pos + needle.len()..];
    let digits: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
    digits.parse().unwrap_or(0)
}

/// 原地替换运行时块。成功返回替换后的字节数。
pub fn apply_runtime(html: &str, rt: &str, css: &str) -> Result<(String, usize), String> {
    let (out, replaced) = replace_block(html, RT_ID, rt)
        .ok_or_else(|| "文档里找不到运行时块（#bento-rt）".to_string())?;
    let (out, _) = if css.is_empty() {
        (out, 0)
    } else {
        replace_block(&out, RT_CSS_ID, css).unwrap_or((out, 0))
    };
    Ok((out, replaced + rt.len()))
}

/// 把 `<script|style id="<id>">…</script|style>` 的**内容**换成新的，
/// 同时更新 `data-len` —— 内容变了长度不变的话，下次打开会把旧长度当基准，
/// 「这是更新还是普通另存为」就判错了。
fn replace_block(html: &str, id: &str, content: &str) -> Option<(String, usize)> {
    let needle = format!("id=\"{id}\"");
    let pos = html.find(&needle)?;
    let open = html[..pos].rfind('<')?;
    let tag_end = html[pos..].find('>')? + pos + 1;
    let tag = &html[open..tag_end];
    let tag_name = if tag.starts_with("<style") { "style" } else { "script" };
    let close = html[tag_end..].find(&format!("</{tag_name}>"))? + tag_end;
    let new_tag = set_len_attr(tag, content.len());
    let mut out = String::with_capacity(html.len() + content.len());
    out.push_str(&html[..open]);
    out.push_str(&new_tag);
    out.push_str(content);
    out.push_str(&html[close..]);
    Some((out, content.len()))
}

/// 把标签里的 `data-len="N"` 改成新长度；没有这个属性就原样返回。
fn set_len_attr(tag: &str, len: usize) -> String {
    let Some(pos) = tag.find("data-len=\"") else {
        return tag.to_string();
    };
    let after = pos + "data-len=\"".len();
    let Some(end_rel) = tag[after..].find('"') else {
        return tag.to_string();
    };
    let end = after + end_rel;
    format!("{}data-len=\"{}\"{}", &tag[..pos], len, &tag[end + 1..])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_runtime_size() {
        let html = r#"<script id="bento-rt" data-len="123">x</script>"#;
        assert_eq!(runtime_size(html), 123);
    }

    #[test]
    fn replaces_content() {
        let html = r#"<script id="bento-rt" data-len="1">old</script><style id="bento-rt-css">c</style>"#;
        let (out, _) = apply_runtime(html, "new", "css2").unwrap();
        assert!(out.contains(">new</script>"));
        assert!(out.contains(">css2</style>"));
    }
}
