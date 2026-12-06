#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""修补 pub 缓存里第三方包在 Xcode 16 / iOS 18 SDK / Dart 3.14 下的编译问题。

两类问题：
1. device_info_plus 13.3.0 调用 isiOSAppOnVision（需 iOS 26 SDK），Xcode 16 编不过；
2. nativeapi 0.5.10 的 run_native_app.dart 使用 Isolate.create 等 Dart 3.13
   实验 VM API，Dart 3.14 已移除，kernel_snapshot 直接报错。

补丁只改本地 pub 缓存副本，幂等，可重复执行。
"""
from __future__ import annotations

import glob
import os
import pathlib
import re
import sys


def cache_root() -> str:
    return os.environ.get("PUB_CACHE") or os.path.expanduser("~/.pub-cache")


def hosted(pattern: str) -> list[pathlib.Path]:
    base = os.path.join(cache_root(), "hosted", "pub.dev")
    return [pathlib.Path(p) for p in sorted(glob.glob(os.path.join(base, pattern)))]


# ------------------------------------------------------------ device_info_plus
VISION_RE = re.compile(
    r"\n[ \t]*if \(@available\(iOS 26\.[0-9]+, \*\)\) \{\n"
    r"[ \t]*isiOSAppOnVision = \[NSNumber numberWithBool:\[info isiOSAppOnVision\]\];\n"
    r"[ \t]*\}",
)


def patch_device_info_plus() -> str:
    files = hosted("device_info_plus-*/ios/device_info_plus/Sources/"
                   "device_info_plus/FPPDeviceInfoPlusPlugin.m")
    if not files:
        return "device_info_plus: 未找到插件源码，跳过"
    msgs = []
    for f in files:
        text = f.read_text(encoding="utf-8")
        if "isiOSAppOnVision]" not in text:
            msgs.append(f"{f.name}: 已打过或无需补丁")
            continue
        new, n = VISION_RE.subn(
            "\n    // xmplus-ios-patch: isiOSAppOnVision 依赖 iOS 26 SDK，Xcode 16 无法编译",
            text,
        )
        if n:
            f.write_text(new, encoding="utf-8")
            msgs.append(f"{f.name}: 移除 {n} 处 isiOSAppOnVision 调用")
        else:
            msgs.append(f"{f.name}: 锚点未命中，请人工检查 {f}")
    return "device_info_plus: " + "; ".join(msgs)


# ------------------------------------------------------------------- nativeapi
RUN_NATIVE_RE = re.compile(r"void runNativeApp\(void Function\(\) main\) \{.*?\n\}", re.S)

RUN_NATIVE_STUB = (
    "void runNativeApp(void Function() main) {\n"
    "  // xmplus-ios-patch: Isolate.create / runEventLoopSync 属 Dart 3.13 实验 VM API，\n"
    "  // Dart 3.14 已移除；Flutter 应用不会走这个入口，直接拒绝执行以保证编译通过。\n"
    "  throw UnsupportedError('runNativeApp 不支持当前 Dart SDK');\n"
    "}"
)


def patch_nativeapi() -> str:
    """nativeapi.dart 导出了 src/run_native_app.dart，所以它一定进编译单元。"""
    files = hosted("nativeapi-*/lib/src/run_native_app.dart")
    if not files:
        return "nativeapi: 未找到源码，跳过"
    msgs = []
    for f in files:
        text = f.read_text(encoding="utf-8")
        if "xmplus-ios-patch: Isolate.create" in text:
            msgs.append(f"{f.parent.parent.parent.name}: 已打过")
            continue
        new, n = RUN_NATIVE_RE.subn(RUN_NATIVE_STUB, text, count=1)
        if n:
            f.write_text(new, encoding="utf-8")
            msgs.append(f"{f.name}: runNativeApp 已桩化")
        else:
            msgs.append(f"{f.name}: 锚点未命中，请人工检查")
    return "nativeapi: " + "; ".join(msgs)


# --------------------------------------------------------------- audio_service
# audio_service 0.18.19 的 AudioServicePlugin.m 只在 macOS 分支设置
# MPNowPlayingInfoCenter.playbackState；iOS 13+ 若缺这个值，控制中心/锁屏的
# Now Playing 卡片不会出现，表现就是「系统播放器识别不到这个 App」。
PLAYBACK_STATE_OLD = (
    "#if TARGET_OS_OSX\n"
    "    if (@available(iOS 13.0, macOS 10.12.2, *)) {\n"
    "        center.playbackState ="
)
PLAYBACK_STATE_NEW = (
    "#if TARGET_OS_OSX || TARGET_OS_IPHONE\n"
    "    if (@available(iOS 13.0, macOS 10.12.2, *)) {\n"
    "        center.playbackState ="
)


def patch_audio_service() -> str:
    files = hosted("audio_service-*/darwin/audio_service/Sources/"
                   "audio_service/AudioServicePlugin.m")
    if not files:
        return "audio_service: 未找到插件源码，跳过"
    msgs = []
    for f in files:
        text = f.read_text(encoding="utf-8")
        if PLAYBACK_STATE_OLD not in text:
            msgs.append(f"{f.parent.parent.parent.parent.parent.name}: 无需补丁/已打过")
            continue
        if "TARGET_OS_OSX || TARGET_OS_IPHONE" in text:
            msgs.append(f"{f.name}: 已打过")
            continue
        f.write_text(text.replace(PLAYBACK_STATE_OLD, PLAYBACK_STATE_NEW, 1),
                     encoding="utf-8")
        msgs.append(f"{f.name}: iOS 也设置 playbackState")
    return "audio_service: " + "; ".join(msgs)


PATCHES = [
    ("device_info_plus", patch_device_info_plus),
    ("nativeapi", patch_nativeapi),
    ("audio_service", patch_audio_service),
]


def main() -> int:
    print(f"pub cache: {cache_root()}", flush=True)
    for name, fn in PATCHES:
        try:
            print(fn(), flush=True)
        except Exception as exc:  # noqa: BLE001 - 补丁失败不应中断构建，交由后续编译暴露
            print(f"{name}: 补丁异常 {exc!r}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
