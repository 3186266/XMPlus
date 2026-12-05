#!/usr/bin/env bash
# XMPlus iOS 编译 + 打包未签名 IPA。
# 必须在 macOS + Xcode 环境下运行（Windows/Linux 无法产出 IPA）。
#
# 说明：Flutter 3.50 的 `flutter build ios --no-codesign` 在 CI 上会被
# “requires a selected Development Team” 卡住，因此这里改为
# flutter --config-only 生成配置 + xcodebuild 显式关闭签名，稳定出包。
#
# 环境变量：
#   FLUTTER_BIN    默认 flutter
#   BUILD_MODE     默认 release
#   SKIP_BUILD     1=跳过编译（只重新打包已有 Runner.app）
#   APP_PATH       指定已编译的 Runner.app 路径
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
cd "$ROOT"

FLUTTER_BIN="${FLUTTER_BIN:-flutter}"
BUILD_MODE="${BUILD_MODE:-release}"
SKIP_BUILD="${SKIP_BUILD:-0}"
APP_PATH="${APP_PATH:-build/ios/iphoneos/Runner.app}"

say() { printf '\033[1;36m[ipa]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[ipa]\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = "Darwin" ] || die "生成 IPA 需要 macOS + Xcode；当前系统是 $(uname -s)。请用 GitHub Actions 流水线（见 README）。"
[ -d ios ] || die "缺少 ios/，先执行 bash tool/ios/prepare_ios.sh"

VERSION_LINE="$(grep -E '^version:' pubspec.yaml | head -1 | sed 's/^version:[[:space:]]*//')"
VERSION="${VERSION_LINE%%+*}"
[ -n "$VERSION" ] || VERSION="1.0.0"

CONFIG="Release"
[ "$BUILD_MODE" = "debug" ] && CONFIG="Debug"
[ "$BUILD_MODE" = "profile" ] && CONFIG="Profile"

if [ "$SKIP_BUILD" != "1" ]; then
  say "生成 Flutter iOS 配置（xcconfig / Pods）"
  "$FLUTTER_BIN" build ios "--$BUILD_MODE" --config-only --no-codesign --no-pub

  if [ ! -d ios/Pods ]; then
    say "pod install"
    ( cd ios && pod install )
  fi

  say "xcodebuild 编译（显式关闭代码签名）"
  set -o pipefail
  xcodebuild \
    -workspace ios/Runner.xcworkspace \
    -scheme Runner \
    -configuration "$CONFIG" \
    -sdk iphoneos \
    -destination 'generic/platform=iOS' \
    -derivedDataPath build/ios_dd \
    CODE_SIGN_IDENTITY="" \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGN_ENTITLEMENTS="" \
    build 2>&1 | tee /tmp/xmplus_xcodebuild.log | tail -n 120

  APP="build/ios_dd/Build/Products/${CONFIG}-iphoneos/Runner.app"
  if [ ! -d "$APP" ]; then
    APP_PATH="$APP"
    die "编译未产出 ${APP}，请查看 /tmp/xmplus_xcodebuild.log"
  fi
  say "编译产物：${APP}"
  rm -rf build/ios/iphoneos
  mkdir -p build/ios/iphoneos
  cp -R "$APP" build/ios/iphoneos/Runner.app
  APP_PATH="build/ios/iphoneos/Runner.app"
fi

[ -d "$APP_PATH" ] || die "找不到 ${APP_PATH}，构建未产出 app bundle"

OUT_DIR="build/ipa"
IPA="$OUT_DIR/XMPlus-${VERSION}-ios-unsigned.ipa"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR/Payload"
say "拷贝 app bundle"
cp -R "$APP_PATH" "$OUT_DIR/Payload/Runner.app"
# 去掉残留签名，避免安装工具误判
rm -rf "$OUT_DIR/Payload/Runner.app/_CodeSignature"
find "$OUT_DIR/Payload/Runner.app" -maxdepth 3 -name "_CodeSignature" -type d -exec rm -rf {} + 2>/dev/null || true
find "$OUT_DIR/Payload/Runner.app" -maxdepth 1 -name "embedded.mobileprovision" -delete 2>/dev/null || true
command -v xattr >/dev/null 2>&1 && xattr -cr "$OUT_DIR/Payload" || true

say "打包 IPA"
( cd "$OUT_DIR" && zip -qry "$(basename "$IPA")" Payload )
rm -rf "$OUT_DIR/Payload"

[ -f "$IPA" ] || die "IPA 打包失败"
SIZE="$(du -h "$IPA" | awk '{print $1}')"
if command -v shasum >/dev/null 2>&1; then
  SUM="$(shasum -a 256 "$IPA" | awk '{print $1}')"
else
  SUM="$(md5sum "$IPA" | awk '{print $1}')"
fi
say "完成: ${IPA}"
say "大小: ${SIZE}"
say "SHA256: ${SUM}"
say "未签名 IPA 需要用 Sideloadly / AltStore / TrollStore 自行签名安装"
