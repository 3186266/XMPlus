#!/usr/bin/env bash
# XMPlus iOS 构建预处理：生成 ios/ 平台骨架 + 打好全部配置/代码补丁。
# 只应在仓库根目录执行（脚本会自行定位到根目录）。
#
# 可用环境变量：
#   FLUTTER_BIN        flutter 可执行文件（默认 flutter）
#   BUNDLE_ID          iOS Bundle ID（默认 tkstudio.xmplus）
#   MIN_IOS            最低 iOS 版本（默认 15.0，Flutter 3.50 强制下限）
#   DISPLAY_NAME       桌面图标名称（默认 XMPlus）
#   PATCH_AUDIO        1=应用音频会话补丁（默认 1），0=跳过（若启动崩溃可先关掉）
#   SKIP_PUB_GET       1=跳过 flutter pub get
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
cd "$ROOT"

FLUTTER_BIN="${FLUTTER_BIN:-flutter}"
BUNDLE_ID="${BUNDLE_ID:-tkstudio.xmplus}"
MIN_IOS="${MIN_IOS:-15.0}"
DISPLAY_NAME="${DISPLAY_NAME:-XMPlus}"
PATCH_AUDIO="${PATCH_AUDIO:-1}"
SKIP_PUB_GET="${SKIP_PUB_GET:-0}"
ORG="${BUNDLE_ID%.*}"

say() { printf '\033[1;36m[ios]\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m[ios]\033[0m %s\n' "$*" >&2; exit 1; }

command -v "$FLUTTER_BIN" >/dev/null 2>&1 || die "找不到 flutter，请先安装 Flutter SDK 并加入 PATH"
[ -f pubspec.yaml ] || die "当前目录不是 XMPlus 仓库根目录：$ROOT"
[ -d lib ] || die "缺少 lib/，请确认在仓库根目录执行"

PY=""
for candidate in python3 python; do
  if command -v "$candidate" >/dev/null 2>&1; then PY="$candidate"; break; fi
done
[ -n "$PY" ] || die "需要 python3（处理 plist / pbxproj / 代码补丁）"

# ------------------------------------------------------------------ 1. 骨架 --
if [ ! -d ios ]; then
  say "生成 ios/ 平台骨架（上游仓库没有 iOS target，必须先生成）"
  SEED="$(mktemp -d)"
  trap 'rm -rf "$SEED"' EXIT
  "$FLUTTER_BIN" create \
    --platforms=ios \
    --org "$ORG" \
    --project-name xmly_flutter \
    --no-pub \
    "$SEED/seed" >/dev/null
  cp -R "$SEED/seed/ios" "$ROOT/ios"
  rm -rf "$SEED"
  trap - EXIT
else
  say "ios/ 已存在，跳过骨架生成"
fi

# ------------------------------------------------------------- 2. 版本号同步 --
VERSION_LINE="$(grep -E '^version:' pubspec.yaml | head -1 | sed 's/^version:[[:space:]]*//')"
BUILD_NAME="${VERSION_LINE%%+*}"
BUILD_NUMBER="1"
case "$VERSION_LINE" in
  *+*) BUILD_NUMBER="${VERSION_LINE##*+}" ;;
esac
[ -n "$BUILD_NAME" ] || BUILD_NAME="1.0.0"
say "版本 $BUILD_NAME ($BUILD_NUMBER)"

# -------------------------------------------------------------- 3. Podfile --
say "写入 Podfile（platform :ios, '$MIN_IOS'，强制全部 pod 使用同一部署目标）"
cat > ios/Podfile <<EOF
platform :ios, '$MIN_IOS'

ENV['COCOAPODS_DISABLE_STATS'] = 'true'

project 'Runner', {
  'Debug'   => :debug,
  'Profile' => :release,
  'Release' => :release,
}

def flutter_root
  generated_xcode_build_settings_path = File.expand_path(File.join('..', 'Flutter', 'Generated.xcconfig'), __FILE__)
  unless File.exist?(generated_xcode_build_settings_path)
    raise "#{generated_xcode_build_settings_path} must exist. Run flutter pub get first."
  end

  File.foreach(generated_xcode_build_settings_path) do |line|
    matches = line.match(/FLUTTER_ROOT\=(.*)/)
    return matches[1].strip if matches
  end
  raise "FLUTTER_ROOT not found in #{generated_xcode_build_settings_path}."
end

require File.expand_path(File.join('packages', 'flutter_tools', 'bin', 'podhelper'), flutter_root)

flutter_ios_podfile_setup

target 'Runner' do
  flutter_install_all_ios_pods File.dirname(File.realpath(__FILE__))
  target 'RunnerTests' do
    inherit! :search_paths
  end
end

post_install do |installer|
  installer.pods_project.targets.each do |target|
    flutter_additional_ios_build_settings(target)
    target.build_configurations.each do |config|
      config.build_settings['IPHONEOS_DEPLOYMENT_TARGET'] = '$MIN_IOS'
      config.build_settings['ENABLE_BITCODE'] = 'NO'
      config.build_settings['ENABLE_USER_SCRIPT_SANDBOXING'] = 'NO'
    end
  end
end
EOF

# ------------------------------------------- 4. Xcode 工程：Bundle ID / 版本 ---
say "修正 Xcode 工程：Bundle ID=${BUNDLE_ID}，部署目标=${MIN_IOS}，版本=${BUILD_NAME}(${BUILD_NUMBER})"
PBX="ios/Runner.xcodeproj/project.pbxproj"
[ -f "$PBX" ] || die "缺少 ${PBX}，ios 骨架生成失败"
"$PY" - "$PBX" "$BUNDLE_ID" "$MIN_IOS" "$BUILD_NAME" "$BUILD_NUMBER" <<'PYEOF'
import re, sys, pathlib
pbx, bundle_id, min_ios, name, number = sys.argv[1:6]
p = pathlib.Path(pbx)
text = p.read_text(encoding="utf-8")

def fix_bundle(match):
    value = match.group(1)
    suffix = ".RunnerTests" if "RunnerTests" in value else ""
    # 顺手关掉 Xcode 15+ 的 Run Script 沙箱，否则 Flutter 的构建脚本会被拦
    return (
        'PRODUCT_BUNDLE_IDENTIFIER = %s%s;\n'
        '\t\t\t\tENABLE_USER_SCRIPT_SANDBOXING = NO;'
        % (bundle_id, suffix)
    )

text = re.sub(r'PRODUCT_BUNDLE_IDENTIFIER = ([^;]+);', fix_bundle, text)
text = re.sub(r'MARKETING_VERSION = [^;]+;', 'MARKETING_VERSION = %s;' % name, text)
text = re.sub(r'CURRENT_PROJECT_VERSION = [^;]+;', 'CURRENT_PROJECT_VERSION = %s;' % number, text)
text = re.sub(r'IPHONEOS_DEPLOYMENT_TARGET = [^;]+;', 'IPHONEOS_DEPLOYMENT_TARGET = %s;' % min_ios, text)
text = re.sub(r'DEVELOPMENT_TEAM = [^;]*;', 'DEVELOPMENT_TEAM = "";', text)
p.write_text(text, encoding="utf-8")
print("pbxproj patched")
PYEOF

# ------------------------------------------------------------ 5. Info.plist ---
say "写入 Info.plist（后台音频 / ATS / 文件共享 / 查询白名单）"
"$PY" - "ios/Runner/Info.plist" "$BUNDLE_ID" "$DISPLAY_NAME" <<'PYEOF'
import plistlib, sys, pathlib
path, bundle_id, display = sys.argv[1:4]
p = pathlib.Path(path)
with p.open("rb") as fh:
    data = plistlib.load(fh)

data["CFBundleDisplayName"] = display
data["CFBundleName"] = display
data["CFBundleIdentifier"] = "$(PRODUCT_BUNDLE_IDENTIFIER)"
data.setdefault("CFBundleShortVersionString", "$(MARKETING_VERSION)")
data.setdefault("CFBundleVersion", "$(CURRENT_PROJECT_VERSION)")

# 后台播放（audio_service / media_kit 需要）
modes = data.get("UIBackgroundModes") or []
if "audio" not in modes:
    modes.append("audio")
data["UIBackgroundModes"] = modes

# 喜马拉雅接口/图片/CDN 存在 http 与自签域名，放开 ATS
data["NSAppTransportSecurity"] = {
    "NSAllowsArbitraryLoads": True,
    "NSAllowsArbitraryLoadsInWebContent": True,
    "NSAllowsLocalNetworking": True,
}

# 让「文件」App 能看到下载目录
data["UIFileSharingEnabled"] = True
data["LSSupportsOpeningDocumentsInPlace"] = True
data["ITSAppUsesNonExemptEncryption"] = False
data["LSApplicationQueriesSchemes"] = ["http", "https", "itms-apps", "mailto"]
data["UIRequiresFullScreen"] = False

with p.open("wb") as fh:
    plistlib.dump(data, fh, sort_keys=False)
print("Info.plist patched")
PYEOF

# ------------------------------------------------- 5.1 Flutter 框架最低版本 ----
if [ -f ios/Flutter/AppFrameworkInfo.plist ]; then
  "$PY" - "ios/Flutter/AppFrameworkInfo.plist" "$MIN_IOS" <<'PYEOF'
import plistlib, sys, pathlib
path, min_ios = sys.argv[1:3]
p = pathlib.Path(path)
with p.open("rb") as fh:
    data = plistlib.load(fh)
data["MinimumOSVersion"] = min_ios
with p.open("wb") as fh:
    plistlib.dump(data, fh, sort_keys=False)
print("AppFrameworkInfo.plist patched")
PYEOF
fi

# ------------------------------------- 5.2 AppDelegate（媒体控制 / 通知授权）---
# Flutter 模板的 AppDelegate 只有 register 插件，这里换成带通知授权通道的版本；
# 系统媒体控制本身由 audio_service 插件的 MPRemoteCommandCenter 负责。
if [ -f "$HERE/ios_assets/AppDelegate.swift" ] && [ -d ios/Runner ]; then
  say "写入 AppDelegate.swift（通知授权通道）"
  cp "$HERE/ios_assets/AppDelegate.swift" ios/Runner/AppDelegate.swift
else
  die "缺少 ios_assets/AppDelegate.swift，无法接入通知授权"
fi

# ------------------------------------------------------------- 6. 应用图标 ---
ICON_SRC="$HERE/ios_assets/AppIcon.appiconset"
ICON_DST="ios/Runner/Assets.xcassets/AppIcon.appiconset"
if [ -d "$ICON_SRC" ] && [ -d "$(dirname "$ICON_DST")" ]; then
  say "替换应用图标为 assets/branding/xmplus.png 生成的 1024 图"
  rm -rf "$ICON_DST"
  mkdir -p "$ICON_DST"
  cp -R "$ICON_SRC/." "$ICON_DST/"
fi

# --------------------------------------------- 7. 去掉 Sentry 符号上传 ---------
if grep -q '^sentry:' pubspec.yaml; then
  say "移除 pubspec 中的 sentry 上传配置（无 token 时会导致构建失败）"
  "$PY" - <<'PYEOF'
import pathlib
p = pathlib.Path("pubspec.yaml")
lines = p.read_text(encoding="utf-8").splitlines()
out, skipping = [], False
for line in lines:
    if line.startswith("sentry:"):
        skipping = True          # 丢掉顶层 sentry: 配置块
        continue
    if skipping:
        if line and not line[0].isspace():
            skipping = False     # 遇到下一个顶层键，恢复
        else:
            continue
    if line.lstrip().startswith("sentry_dart_plugin:"):
        continue                 # 丢了配置就不要再留上传插件
    out.append(line)
p.write_text("\n".join(out) + "\n", encoding="utf-8")
print("pubspec cleaned")
PYEOF
fi

# --------------------------------------------------------- 8. Dart 代码补丁 ---
say "应用 Dart 兼容补丁"
PATCH_ARGS=""
if [ "$PATCH_AUDIO" = "0" ]; then PATCH_ARGS="--no-audio"; fi
"$PY" "$HERE/dart_patches.py" $PATCH_ARGS

# ------------------------------------------------------------- 9. 依赖解析 ---
if [ "$SKIP_PUB_GET" != "1" ]; then
  say "flutter pub get（移除 dev 依赖后 lockfile 会有少量差异，属正常）"
  "$FLUTTER_BIN" pub get
else
  say "跳过 flutter pub get"
fi

# ------------------------------- 9.1 修 pub 缓存里的未来-SDK 依赖 ------------
"$PY" "$HERE/pub_patches.py"

say "预处理完成。下一步：bash tool/ios/build_ipa.sh"
