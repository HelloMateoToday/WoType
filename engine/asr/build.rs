// 豆包离线的 C 代码（csrc/，来自 VoiceKey 的 Sources/CHanbao）只在 macOS arm64 上编：它载入的是安卓 arm64 的 .so
fn main() {
    let os = std::env::var("CARGO_CFG_TARGET_OS").unwrap_or_default();
    let arch = std::env::var("CARGO_CFG_TARGET_ARCH").unwrap_or_default();
    let files = ["csrc/elfload.c", "csrc/harness.c", "csrc/shims.c"];
    for f in files.iter().chain(&["csrc/elfload.h", "csrc/include/hanbao.h"]) {
        println!("cargo:rerun-if-changed={f}");
    }
    if os != "macos" || arch != "aarch64" {
        return;
    }
    println!("cargo:rustc-cfg=doubao");
    cc::Build::new()
        .files(files)
        .include("csrc/include")
        .include("csrc")
        .opt_level(2)
        .warnings(false)
        .compile("hanbao");
}
