#!/usr/bin/env bash
# 编离线识别小程序 wotype-asr（engine/asr/），放进 App 包的 Contents/MacOS/wotype-asr。
#
#   scripts/embed-asr.sh <App 包路径>
#
# Xcode 的「Embed wotype-asr」脚本阶段调用它。只编 arm64（豆包离线载入的是安卓 arm64 的库；WoType 只发 Apple 芯片版）。
# 签名：hardened runtime + engine/asr/wotype-asr.entitlements（豆包离线要把载入的代码页改成可执行）。
# 这里用 Xcode 这次签名的证书签（Debug 是临时签名 -），install-dev.sh、make-installer.sh 重签时再签一遍。
set -euo pipefail
cd "$(dirname "$0")/.."

APP=${1:?用法：embed-asr.sh <App 包路径>}

# Xcode 的脚本阶段继承的 PATH 里没有 cargo；Xcode 设的 SDK 变量会干扰 Rust 的链接，清掉（同 build-rust.sh）
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
unset SDKROOT MACOSX_DEPLOYMENT_TARGET LIBRARY_PATH
SDKROOT=$(xcrun --sdk macosx --show-sdk-path)
export SDKROOT

target=aarch64-apple-darwin
rustup target list --installed | grep -qx "$target" || rustup target add "$target"
cargo build --manifest-path engine/Cargo.toml --release -p wotype-asr --target "$target"

mkdir -p "$APP/Contents/MacOS"
cp -f "engine/target/$target/release/wotype-asr" "$APP/Contents/MacOS/wotype-asr"
IDENTITY=${EXPANDED_CODE_SIGN_IDENTITY:--}
[[ -n "$IDENTITY" ]] || IDENTITY=-
codesign --force --sign "$IDENTITY" --options runtime --timestamp=none \
  --entitlements engine/asr/wotype-asr.entitlements "$APP/Contents/MacOS/wotype-asr"
echo "wotype-asr -> $APP/Contents/MacOS/wotype-asr"
