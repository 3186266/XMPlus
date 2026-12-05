#!/usr/bin/env bash
# XMPlus iOS 编译 + 打包未签名 IPA。
# 必须在 macOS + Xcode 环境下运行（Windows/Linux 无法产出 IPA）。
#
# 环境变量：
#   FLUTTER_BIN   默认 flutter
#   BUILD_MODE    默认 release
#   SKIP_BUILD    1=跳过 flutter build（只重新打包）
#   FLUTTER_EXTRA 追加给 flutter build 的参数
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
cd "$ROOT"

FLUTTER_BIN="${FLUTTER_BIN:-flutter}"
BUILD_MODE="${BUILD_MODE:-release}"
SKIP_BUILD="${SKIP_BUILD:-0}"
FLUTTER_EXTRA="${FLUTTER_EXTRA:-}"

say() { printf '\033[1;36m[ipa]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[ipa]\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(uname -s)" = "Darwin" ] || die "生成 IPA 需要 macOS + Xcode；当前系统是 $(uname -s)。Windows 上请用 GitHub Actions 流水线（见 README）。"
[ -d ios ] || die "缺少 ios/，先执行 bash tool/ios/prepare_ios.sh"

VERSION_LINE="$(grep -E '^version:' pubspec.yaml | head -1 | sed 's/^version:[[:space:]]*//')"
VERSION="${VERSION_LINE%%+*}"
[ -n "$VERSION" ] || VERSION="1.0.0"

if [ "$SKIP_BUILD" != "1" ]; then
  say "flutter build ios --$BUILD_MODE --no-codesign"
  # shellcheck disable=SC2086
  "$FLUTTER_BIN" build ios "--$BUILD_MODE" --no-codesign --no-pub $FLUTTER_EXTRA
fi

APP="build/ios/iphoneos/Runner.app"
[ -d "$APP" ] || die "找不到 ${APP}，构建未产出 app bundle"

OUT_DIR="build/ipa"
IPA="$OUT_DIR/XMPlus-$VERSION-ios-unsigned.ipa"
rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR/Payload"
say "拷贝 app bundle"
cp -R "$APP" "$OUT_DIR/Payload/Runner.app"
# 去掉残留签名，避免安装工具误判
rm -rf "$OUT_DIR/Payload/Runner.app/_CodeSignature"
find "$OUT_DIR/Payload/Runner.app/Frameworks" -maxdepth 2 -name "_CodeSignature" -type d -exec rm -rf {} + 2>/dev/null || true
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
say "完成: $IPA"
say "大小: $SIZE"
say "SHA256: $SUM"
say "未签名 IPA 需要用 Sideloadly / AltStore / TrollStore 自行签名安装"
