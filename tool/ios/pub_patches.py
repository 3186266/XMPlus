#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""修补 pub 缓存里第三方插件源码在 Xcode 16 / iOS 18 SDK 下的编译问题。

这些包声明了未来 SDK 的 API（如 isiOSAppOnVision 需要 iOS 26 SDK），
在 GitHub 的 macos-15 镜像（Xcode 16.4）上会直接编译失败。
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
    return [pathlib.Path(p) for p in glob.glob(os.path.join(base, pattern))]


# ---------------------------------------------------------------- 补丁定义 --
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
            msgs.append(f"{f.parent.name}: 已打过或无需补丁")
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


PATCHES = [("device_info_plus", patch_device_info_plus)]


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
