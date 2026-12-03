/// 三样运行时资源编进二进制。
///
/// 为什么 `include_bytes!` 而不是从 resources 目录读：桌面版没有「安装目录
/// 里带一份 rawfile」这种约定，打包后资源路径在三个平台上各不相同，dev 和
/// release 又会再差一层。编进来就没有路径问题，也保证「随包的垫片」和
/// 「编译时的垫片」永远是同一份 —— 和 Android 把 assets 打进 APK 同理。
pub const SHIM_JS: &[u8] = include_bytes!("../../resources/v1/capsule-shim.js");
pub const DESIGN_CSS: &[u8] = include_bytes!("../../resources/v1/design-system.css");
/// 随包的 Bento 运行时快照。目前只在导入/更新运行时里用得到，先留着。
#[allow(dead_code)]
pub const BENTO_RUNTIME: &[u8] = include_bytes!("../../resources/bento/Bento_Slides.bento.html");
