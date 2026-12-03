use std::path::Path;

/// 三样运行时资源是 `include_bytes!` 编进二进制的，所以编译前必须存在。
///
/// 这里**主动抛错**而不是让 `include_bytes!` 自己报「找不到文件」：后者只会
/// 打印一行绝对路径，看不出该跑哪个脚本。缺 design-system.css 尤其容易
/// 被忽略 —— 编出来的包能开，但所有应用的样式会整片失效。
fn main() {
    // build.rs 的工作目录是 src-tauri/，资源在上一层的 resources/
    let required = [
        ("../resources/v1/capsule-shim.js", "桥接垫片"),
        ("../resources/v1/design-system.css", "设计系统"),
        ("../resources/bento/Bento_Slides.bento.html", "Bento 运行时快照"),
    ];

    for (rel, what) in required {
        let path = Path::new(rel);
        if !path.exists() {
            panic!(
                "缺{what}：{}\n先跑一次：node tools/sync-resources.mjs（在 desktop/ 下）",
                path.display()
            );
        }
        println!("cargo:rerun-if-changed={}", path.display());
    }

    println!("cargo:rerun-if-changed=tauri.conf.json");
    tauri_build::build()
}
