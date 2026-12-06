# XMPlus → iOS / IPA 构建包

面向 [teikengstudio/XMPlus](https://github.com/teikengstudio/XMPlus)（Flutter 版喜马拉雅第三方客户端）的 iOS 编译流水线。
解压后把 `tool/` 和 `.github/` 两个目录放进仓库根目录即可使用。

---

## 0. 先说结论（重要）

| 事项 | 状态 |
|---|---|
| 上游仓库有没有 iOS 工程 | **没有**。仓库只有 `android/`、`windows/`，`pubspec` 里也没有 iOS 相关配置，官方 Release 只有 APK + Windows ZIP |
| 能不能直接 `flutter build ipa` | **不能**，必须先 `flutter create --platforms=ios` 生成 iOS target，再补 Pudfile / Info.plist / 代码兼容点 |
| 本流水线做什么 | 自动生成 iOS target → 打配置补丁 → 打 5 处 Dart 兼容补丁 → 编译 → 打包**未签名 IPA** |
| 为什么需要 macOS | iOS 只能在 Xcode 工具链下编译；本机是 Windows，无法本地出包。用 GitHub Actions 的 macOS 机器（公开仓库免费）即可 |

未签名 IPA 用途：Sideloadly / AltStore / Scarlet / TrollStore 自签安装。**不能直接上 App Store**（喜马拉雅第三方客户端本身也不符合上架规则）。

---

## 1. 最快路径：GitHub Actions 出包（推荐）

### 1.1 Fork 仓库
打开 <https://github.com/teikengstudio/XMPlus/fork> → 创建 fork（保持 public，public 仓库的 macOS 构建额度免费）。

### 1.2 把本构建包的文件传上去
Fork 后进入仓库首页 → **Add file → Upload files** → 把解压出来的 `tool` 文件夹和 `.github` 文件夹整体拖进去 → Commit。
（GitHub 网页支持拖入文件夹，会自动保留目录结构。若网页上传不了 `.github`，就用「Add file → Create new file」，文件名填 `.github/workflows/ios-unsigned.yml` 再粘贴本包里的同名文件内容。）

### 1.3 跑流水线
- 进 **Actions** 标签页 → 首次会提示启用工作流，点 **I understand my workflows, go ahead and enable them**
- 左侧选 **iOS Unsigned IPA** → 右侧 **Run workflow**
- 参数默认即可：
  - `flutter_version` 留空（= 最新 stable；仓库 `pubspec` 要求 `>= 3.47.9`，若报 SDK 版本不满足，这里填 `3.47.9`）
  - `bundle_id` 默认 `tkstudio.xmplus`
  - `min_ios` 默认 `15.0`（Flutter 3.50 强制下限）
  - `patch_audio` 默认 `1`
- 单次约 15–30 分钟（首次 cocoapods 拉依赖较慢）

### 1.4 取 IPA
构建完成后进入该次运行页面，底部 **Artifacts → XMPlus-ios-unsigned**，下载后解压得到 `XMPlus-<版本>-ios-unsigned.ipa`。

### 1.5 安装
- **Windows/Linux**：用 [Sideloadly](https://sideloadly.io/)，填自己的 Apple ID，7 天有效期（免费账号）或 1 年（付费开发者）
- **iOS 设备**：AltStore / Scarlet 重签安装；越狱或 TrollStore 设备可直接安装未签名包
- 首次启动如提示「不受信任的开发者」，到 设置 → 通用 → VPN与设备管理 里信任证书

---

## 2. 本地 macOS 出包（有 Mac 就走这条）

```bash
# 1) 环境：Xcode 15+（建议 16）、Flutter stable（>=3.47.9）、CocoaPods
xcode-select -p && flutter --version && pod --version

# 2) 把本包的 tool/ 和 .github/ 放进仓库根目录后：
cd /path/to/XMPlus
bash tool/ios/prepare_ios.sh          # 生成 ios/ + 全部补丁 + pub get
bash tool/ios/build_ipa.sh            # flutter --config-only + xcodebuild + 打包未签名 IPA
# 产物：build/ipa/XMPlus-1.2.6-ios-unsigned.ipa
```

常用开关：

```bash
MIN_IOS=15.0 BUNDLE_ID=com.you.xmplus bash tool/ios/prepare_ios.sh   # 改部署目标/Bundle ID
PATCH_AUDIO=0 bash tool/ios/prepare_ios.sh                           # 跳过音频会话补丁（启动崩溃时先试这个）
SKIP_BUILD=1 bash tool/ios/build_ipa.sh                              # 只重新打包已编译的 Runner.app
```

想直接出**已签名** IPA（有付费开发者账号）：

```bash
# 在 Xcode 里对 Runner target 选好 Team，然后：
flutter build ipa --release --export-method development
# 产物：build/ios/ipa/*.ipa（可直接装自己设备）
```

---

## 3. 流水线具体做了什么

### 3.1 生成 iOS target
在临时目录执行 `flutter create --platforms=ios --org <org> --project-name xmly_flutter`，只把生成出来的 `ios/` 拷进仓库，**不动**根目录的 README / pubspec / lib 等文件。

### 3.2 配置补丁
| 文件 | 改动 |
|---|---|
| `ios/Podfile` | `platform :ios, '15.0'`；`post_install` 把所有 pod 的部署目标统一抬到 15.0，并关闭 Bitcode / Xcode 15+ 的 Run Script 沙箱 |
| `ios/Runner.xcodeproj/project.pbxproj` | Bundle ID → `tkstudio.xmplus`（含 RunnerTests）、`DEVELOPMENT_TEAM` 置空、版本号取自 pubspec |
| `ios/Runner/Info.plist` | `UIBackgroundModes: audio`（后台播放）、`NSAppTransportSecurity` 全放开（接口含 http / 自签域名）、`UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace`（下载目录在「文件」App 可见）、`ITSAppUsesNonExemptEncryption=false`、`LSApplicationQueriesSchemes` |
| `ios/Runner/Assets.xcassets/AppIcon.appiconset` | 用 `assets/branding/xmplus.png` 生成的 1024 单尺寸图标（Xcode 14+ universal 格式）替换 Flutter 默认图标 |
| `pubspec.yaml` | 移除 `sentry:` 上传配置与 `sentry_dart_plugin`（无 `SENTRY_AUTH_TOKEN` 会让 `flutter build` 直接失败）；`sentry_flutter` 运行时依赖保留 |

### 3.3 Dart 代码补丁（5 处，均带 `[ios-patch]` 注释，可 `--revert`）
1. `lib/services/app_runtime.dart` — `downloadRoot()`：iOS 没有 Downloads 目录，`getDownloadsDirectory()` 会抛 `UnsupportedError`，改走 Documents。
2. `lib/services/download_paths.dart` — `_availableBytes()`：iOS 禁止 `fork/exec`，`df` 拉不起来，新增 libc `statvfs` 分支。
3. 同上文件 — 新增 `_darwinAvailableBytes()` 静态方法（`dart:ffi` 读 `f_bavail × f_frsize`）。
4. `lib/services/audio_driver.dart` — `_audioSession()`：iOS 改用 playback 类别（`AudioSessionConfiguration.music()`），否则后台被掐；Android 保持语音优化配置。
5. 同上文件 — `_play()`：原实现只在 Android `setActive(true)`，iOS 会因会话未激活而无声；改为 iOS 也激活，但拿不到焦点时不阻断播放。

### 3.4 pub 缓存补丁（`tool/ios/pub_patches.py`，已在 CI 实测必要）

| 包 | 问题 | 处理 |
|---|---|---|
| `device_info_plus 13.3.0` | 插件源码调用 `isiOSAppOnVision`（`@available(iOS 26.1)`），Xcode 16.4 / iOS 18 SDK 无该 selector → `ARC Semantic Issue` | 删掉该 `@available(iOS 26.1)` 分支，值恒为 NO |
| `nativeapi 0.5.10` | `run_native_app.dart` 使用 Dart 3.13 实验 VM API `Isolate.create` / `runEventLoopSync`，Dart 3.14 已移除 → `Target kernel_snapshot_program failed` | 把 `runNativeApp()` 函数体换成 `throw UnsupportedError`（Flutter 应用不会调用该入口） |

### 3.5 为什么不直接用 `flutter build ios --no-codesign`

Flutter 3.50 在无签名证书的机器上会卡在 "requires a selected Development Team" / "No valid code signing certificates"，并把 `build/ios/iphoneos` 清空。所以 `build_ipa.sh` 改为三步：

1. `flutter build ios --release --config-only --no-codesign`（只生成 xcconfig / Pods）
2. `xcodebuild -workspace ios/Runner.xcworkspace -scheme Runner -sdk iphoneos -destination 'generic/platform=iOS' -derivedDataPath build/ios_dd CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO build`
3. `Payload/Runner.app` → zip 成 IPA

### 3.6 系统媒体控制 + 通知权限（媒体卡片不出现的根因）

| 层 | 改动 | 为什么 |
|---|---|---|
| Dart 平台准入 | `SystemMediaService.start` 的守卫放行 `Platform.isIOS` | 原来硬限制 Android/Windows，iOS 直接抛 `UnsupportedError`，控制中心/锁屏永远没有播控卡片 |
| 音频会话 | `_releaseFocus` 在 iOS 上暂停不再 `setActive(false)`（仅 close 强制释放） | 一暂停就 deactivate，控制中心的播放按钮会随会话消失，等于「系统识别不到这个 App」 |
| 锁屏封面 | `MediaItem` 增加 `extras: {'artCacheFile': <本地封面绝对路径>}` | audio_service 的 iOS 端只读 `extras.artCacheFile`，`artUri` 在 iOS 被忽略，封面因此空白 |
| 原生插件 | `pub_patches.py` 把 `AudioServicePlugin.m` 里 `#if TARGET_OS_OSX` 的 `MPNowPlayingInfoCenter.playbackState` 分支扩到 iOS | 上游只在 macOS 分支设置该值；iOS 13+ 缺 `playbackState` 时 Now Playing 卡片不会出现 |
| 通知授权 | 新增 `tool/ios/ios_assets/AppDelegate.swift`，注册 `teikengstudio.xmplus/platform` 的 `requestNotifications` | iOS 若不发起授权请求，App 在「设置 → 通知」里根本不出现，也就谈不上通知栏权限 |
| Android 同步 | `MainActivity.kt` 增加 `requestNotifications`（Android 13+ `POST_NOTIFICATIONS` 运行时申请） | 清单里虽已声明，但 targetSdk ≥ 33 不运行时申请会被静默忽略，媒体通知同样不显示 |

对应 Dart 侧补丁在仓库根目录 `media_patches.py`（11 条，幂等，支持 `--check` / `--revert`），执行顺序：先 `flutter pub get` 再 `pub_patches.py`，最后 `pod install`，这样 CocoaPods 才会用到打过补丁的插件源码。

审阅/回滚：

```bash
python3 tool/ios/dart_patches.py --check     # 只检查
python3 tool/ios/dart_patches.py --revert    # 全部回滚
git diff lib/                                # 看改动（约 +42 行）
```

---

## 4. 已知限制（照实说）

| 功能 | iOS 现状 | 原因 |
|---|---|---|
| 浏览 / 搜索 / 榜单 / 登录 / 收藏 / 历史 | ✅ 预期可用 | 纯 Dart + https |
| 在线播放 / 倍速 / 后台音频 | ✅ 预期可用（已补音频会话） | media_kit + audio_session |
| 锁屏 / 控制中心的媒体控制 | ⚠️ 未启用 | 上游 `SystemMediaService` 只放行 Android / Windows；iOS 要接 `audio_service` 还得补 `MPNowPlayingInfo` 细节，未验证前不放开以免启动即崩 |
| 下载 + 转码 / 打标签 | ❌ 不可用 | `MediaProcessor` 依赖外部 `ffmpeg`/`ffprobe` 可执行文件；iOS 沙箱不允许 `Process.start` 执行 app 内二进制，必须换成 FFmpeg xcframework + ffi 或改走「原文件直存」旁路 |
| 后台下载 | ❌ 不可用 | `android_background_service` 是 Android 前台服务（pubspec 里只声明 android 平台） |
| 应用内更新 | ❌ 不适用 | 只认 `*-android-*.apk` / `*-windows-x64*` 资产 |
| 目录选择器 | ⚠️ 降级 | `file_picker` 的 `getDirectoryPath` 在 iOS 不支持，异常已被上游 try/catch 兜住，只影响「手动换下载目录」 |

要在 iOS 上恢复下载，工作量最大的一块是 ffmpeg：可选方案
1. 纯 Dart 旁路：直接存原始 m4a/mp3，跳过 probe/转码/打标签（最省事，但丢元数据）；
2. 集成 FFmpegKit / 自编 ffmpeg xcframework，用 `dart:ffi` 调（体积 +40MB 起，工作量大）；
3. 服务端转码（需要自建后端，不符合本项目定位）。

---

## 5. 排错

| 现象 | 处理 |
|---|---|
| `The current Flutter SDK version is 3.x.x` 不满足 `>=3.47.9` | Run workflow 时把 `flutter_version` 填成满足要求的版本号 |
| `pod install` 卡住 / 超时 | 重跑一次；或在 `ios/Podfile` 顶部加 `source 'https://cdn.cocoapods.org/'` |
| `media_kit_libs_ios_audio` 下载失败 | 网络问题，重跑；或在 workflow 里加 `env: PUB_HOSTED_URL` / 走代理 |
| 编译报 `Multiple commands produce Info.plist` | 删掉 `ios/Runner/Info.plist` 的 target membership 重复项，或执行 `flutter clean` 后重来 |
| 真机启动闪退（音频相关） | 用 `PATCH_AUDIO=0` 重跑，先确认是音频会话补丁导致 |
| 装不上 / 提示签名无效 | 未签名包必须自行重签；确认设备已信任证书 |
| 构建失败在 `sentry` 相关步骤 | 确认 `pubspec.yaml` 里已无 `sentry:` 块（脚本会自动删） |
| `ARC Semantic Issue ... isiOSAppOnVision` | `pub_patches.py` 未生效：确认它在 `flutter pub get` 之后执行（顺序不能反） |
| `Member not found: 'Isolate.create'` | 同上，`nativeapi` 桩化补丁未生效 |

---

## 6. 目录结构

```
tool/ios/
├── prepare_ios.sh              # 生成 ios target + 全部补丁（macOS / CI 主入口）
├── build_ipa.sh                # flutter build ios --no-codesign + 打包 IPA
├── dart_patches.py             # 5 处 Dart 兼容补丁（幂等 / 可回滚）
└── ios_assets/
    └── AppIcon.appiconset/     # 1024 单尺寸应用图标 + Contents.json
.github/workflows/
└── ios-unsigned.yml            # GitHub Actions：macOS 出未签名 IPA
```

许可提醒：XMPlus 是 AGPL-3.0-or-later，二次分发（含你 fork 出来的 IPA）需保留 LICENSE / NOTICE，并同样以 AGPL 开源你的修改。
