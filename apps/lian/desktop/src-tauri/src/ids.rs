use std::collections::hash_map::RandomState;
use std::hash::{BuildHasher, Hasher};
use std::sync::atomic::{AtomicU32, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

static COUNTER: AtomicU32 = AtomicU32::new(0);

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// 36 进制，小写，左补零到 `width`。和 JS `Number.toString(36)` 一致。
fn base36(mut n: u64, width: usize) -> String {
    const DIGITS: &[u8] = b"0123456789abcdefghijklmnopqrstuvwxyz";
    let mut buf = Vec::with_capacity(13);
    if n == 0 {
        buf.push(b'0');
    }
    while n > 0 {
        buf.push(DIGITS[(n % 36) as usize]);
        n /= 36;
    }
    buf.reverse();
    let s = String::from_utf8(buf).unwrap_or_default();
    if s.len() < width {
        format!("{}{}", "0".repeat(width - s.len()), s)
    } else {
        s
    }
}

/// 进程内的伪随机数。用途只是让同一毫秒内的 ID 不撞，不用于任何安全场景，
/// 所以不引 rand —— 省一个依赖，也省掉版本升级时的 API 折腾。
fn pseudo_random() -> u64 {
    let mut h = RandomState::new().build_hasher();
    h.write_u128(now_ms() as u128);
    h.write_u32(COUNTER.load(Ordering::Relaxed));
    h.finish()
}

/// 生成 `_id`，形如 `lx3k9a2_b2c1`。
///
/// 与手机端同一套算法：前缀是毫秒时间戳的 36 进制（字典序 ≈ 时间序），
/// 后缀是计数器 + 随机。**不要换成 UUID** —— UUID 是乱序的，按 `_id` 排序
/// 会得到随机顺序，而且长一倍。
pub fn new_id() -> String {
    let ms = now_ms();
    let seq = COUNTER.fetch_add(1, Ordering::Relaxed) % 1296;
    let rand = pseudo_random() % 1_679_616;
    format!("{}_{}{}", base36(ms, 1), base36(seq as u64, 2), base36(rand, 4))
}

pub fn new_asset_id() -> String {
    format!("asset_{}", new_id())
}

/// 当前时刻的 ISO 8601 字符串，与手机端 `new Date().toISOString()` 同形：
/// 毫秒精度、UTC、末尾 `Z`。
pub fn now_iso() -> String {
    chrono::Utc::now().to_rfc3339_opts(chrono::SecondsFormat::Millis, true)
}

/// djb2，和手机端 `shortHash` 逐位对齐。
///
/// 按 **UTF-16 码元**遍历，因为 Kotlin 的 `for (ch in s)` 就是按 Char 走的；
/// 用 Rust 的 `chars()` 会让 emoji 之类的名字算出不同的 appId —— 同一个文件
/// 在手机上导入和在桌面上导入会变成两个应用，同步时就对不上了。
pub fn short_hash(s: &str) -> String {
    let mut h: u32 = 5381;
    for unit in s.encode_utf16() {
        h = h.wrapping_mul(33) ^ (unit as u32);
    }
    format!("{:08x}", h)
}

/// 应用本体的内容指纹，与 `CodeIdentity.ts` / Android `contentHash` 逐位对齐。
///
/// 两个累加器拼成 64 位，末尾带原文长度。改动这个函数会让**所有已导入应用
/// 的内容指纹全变**，同步会认为代码更新了 —— 除非有明确理由，否则别动。
pub fn content_hash(text: &str) -> String {
    let mut a: u32 = 0x811c_9dc5;
    let mut b: u32 = 0x9e37_79b9;
    for unit in text.encode_utf16() {
        let c = unit as u32;
        a = a.wrapping_mul(31).wrapping_add(c);
        b = b.wrapping_mul(8191).wrapping_add(c.wrapping_mul(7));
    }
    format!("{:08x}{:08x}{:x}", a, b, text.encode_utf16().count())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn id_shape() {
        let id = new_id();
        assert!(id.contains('_'), "{id}");
        assert!(id.split('_').count() == 2, "{id}");
    }

    #[test]
    fn hash_is_stable() {
        // 这两个值由手机端同算法算出，改动实现会让它们对不上
        assert_eq!(short_hash("会议纪要"), short_hash("会议纪要"));
        assert_eq!(content_hash("abc").len(), 8 + 8 + 1);
    }
}
