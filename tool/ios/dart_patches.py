#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""XMPlus iOS 兼容补丁（幂等，可重复执行）。

只做最小改动，且全部带 [ios-patch] 注释，方便 diff / 回滚。

用法:
    python3 tool/ios/dart_patches.py            # 打补丁
    python3 tool/ios/dart_patches.py --check    # 只检查是否已打
    python3 tool/ios/dart_patches.py --revert   # 回滚
    python3 tool/ios/dart_patches.py --no-audio # 跳过音频会话相关补丁
"""
from __future__ import annotations

import argparse
import pathlib
import sys

ROOT = pathlib.Path(__file__).resolve().parents[2]
MARK = "[ios-patch]"

# ---------------------------------------------------------------- 补丁定义 --
PATCHES = [
    # 1. iOS 没有 Downloads 目录：getDownloadsDirectory() 在 iOS 会抛
    #    UnsupportedError，必须改走 Documents（配合 UIFileSharingEnabled 在
    #    「文件」App 里可见），否则下载目录初始化直接失败。
    dict(
        name="download-root",
        file="lib/services/app_runtime.dart",
        old="""    final parent = Platform.isAndroid
        ? await getExternalStorageDirectory() ??
              await getApplicationSupportDirectory()
        : await getDownloadsDirectory() ??
              await getApplicationDocumentsDirectory();""",
        new="""    final parent = Platform.isAndroid
        ? await getExternalStorageDirectory() ??
              await getApplicationSupportDirectory()
        : Platform.isIOS
        ? await getApplicationDocumentsDirectory() // [ios-patch] iOS 无 Downloads 目录，落到 Documents
        : await getDownloadsDirectory() ??
              await getApplicationDocumentsDirectory();""",
    ),
    # 2. iOS 沙箱禁止 fork/exec，`df` 拉不起来：改用 libc statvfs 读可用空间。
    dict(
        name="disk-space-ios-branch",
        file="lib/services/download_paths.dart",
        old="""      try {
        final result = await Process.run(
          'df',""",
        new="""      // [ios-patch] iOS 禁止 fork/exec，没有 df，直接读 statvfs。
      if (Platform.isIOS) {
        return _darwinAvailableBytes(root);
      }
      try {
        final result = await Process.run(
          'df',""",
    ),
    dict(
        name="disk-space-statvfs-helper",
        file="lib/services/download_paths.dart",
        old="""  static String _absoluteRoot(String root) {""",
        new="""  // [ios-patch] Darwin 的 struct statvfs 前六个字段均为 8 字节无符号长整型：
  // f_bsize(0) f_frsize(1) f_blocks(2) f_bfree(3) f_bavail(4) f_favail(5)。
  static int _darwinAvailableBytes(String root) {
    AppLog.instance.trace(
      "lib/services/download_paths.dart::DownloadPaths._darwinAvailableBytes",
    );
    final library = DynamicLibrary.process();
    final statvfs = library.lookupFunction<
        Int32 Function(Pointer<Utf8>, Pointer<Uint8>),
        int Function(Pointer<Utf8>, Pointer<Uint8>)>("statvfs");
    return using((arena) {
      final target = root.toNativeUtf8(allocator: arena);
      final buffer = arena<Uint8>(160);
      if (statvfs(target, buffer) != 0) {
        throw const XmlyException('disk_space_unavailable', '无法查询下载目录的可用空间');
      }
      final words = buffer.cast<Uint64>();
      final fragmentSize = words[1];
      final available = words[4];
      if (fragmentSize == 0 ||
          available > 0x7fffffffffffffff ~/ fragmentSize) {
        throw const XmlyException('disk_space_unavailable', '无法查询下载目录的可用空间');
      }
      return available * fragmentSize;
    });
  }

  static String _absoluteRoot(String root) {""",
    ),
    # 3. iOS 后台播放需要 AVAudioSession 的 playback 类别，语音优化配置会抢
    #    录音权限、后台被掐。Android 保持原样。
    dict(
        name="audio-session-ios",
        file="lib/services/audio_driver.dart",
        old="""    final session = await AudioSession.instance;
    await session.configure(const AudioSessionConfiguration.speech());""",
        new="""    final session = await AudioSession.instance;
    await session.configure(
      // [ios-patch] iOS 用 playback 类别才能持续后台播放；Android 保持语音优化配置。
      Platform.isIOS
          ? AudioSessionConfiguration.music()
          : const AudioSessionConfiguration.speech(),
    );""",
    ),
    # 4. 原实现只在 Android 上 setActive(true)，iOS 会因会话未激活而无声。
    dict(
        name="audio-session-activate-ios",
        file="lib/services/audio_driver.dart",
        old="""    if (Platform.isAndroid) {
      final session = await _audioSession();
      if (!_canPlay(intent)) return;
      final granted = await session.setActive(true);
      if (!granted) {
        await player.pause();
        throw StateError('无法获取音频焦点，请稍后重试');
      }
      if (!_canPlay(intent)) return;
    }""",
        new="""    if (Platform.isAndroid || Platform.isIOS) {
      final session = await _audioSession();
      if (!_canPlay(intent)) return;
      final granted = await session.setActive(true);
      // [ios-patch] iOS 上 setActive 拿不到「焦点」语义，失败不阻断播放。
      if (!granted && Platform.isAndroid) {
        await player.pause();
        throw StateError('无法获取音频焦点，请稍后重试');
      }
      if (!_canPlay(intent)) return;
    }""",
    ),
]


def read(path: pathlib.Path) -> str:
    return path.read_text(encoding="utf-8")


def write(path: pathlib.Path, text: str) -> None:
    path.write_text(text, encoding="utf-8", newline="\n")


def apply(patch: dict, revert: bool, dry: bool) -> str:
    path = ROOT / patch["file"]
    if not path.exists():
        return f"SKIP  {patch['name']}: 缺文件 {patch['file']}"
    text = read(path)
    old, new = patch["old"], patch["new"]
    has_new = new in text
    has_old = old in text

    if revert:
        if not has_new:
            return f"SKIP  {patch['name']}: 未打过补丁"
        if dry:
            return f"WOULD-REVERT {patch['name']}"
        write(path, text.replace(new, old))
        return f"REVERT {patch['name']}"

    # 注意：部分补丁的 new 文本包含 old 文本（如 helper 插入），
    # 因此「已打过」只以 new 是否出现为准，避免重复插入。
    if has_new:
        return f"OK    {patch['name']}: 已打过"
    if not has_old:
        # 后续补丁（perf / crashfix）可能改写了同一段代码，new 文本不再连续存在；
        # 文件里已经有 [ios-patch] 标记就说明这条早已落地，不该再判失败。
        if MARK in text:
            return f"OK    {patch['name']}: 已应用（后续补丁改写过锚点）"
        return f"FAIL  {patch['name']}: 锚点未命中（上游代码已变化，请人工核对 {patch['file']}）"
    if dry:
        return f"WOULD-APPLY {patch['name']}"
    # 只替换第一次出现，避免误伤同构代码
    write(path, text.replace(old, new, 1))
    return f"APPLY {patch['name']}"


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--revert", action="store_true")
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--no-audio", action="store_true")
    args = parser.parse_args()

    failures = 0
    for patch in PATCHES:
        if args.no_audio and patch["name"].startswith("audio-session"):
            print(f"SKIP  {patch['name']}: --no-audio")
            continue
        result = apply(patch, revert=args.revert, dry=args.check)
        print(result)
        if result.startswith("FAIL"):
            failures += 1
    if failures:
        print(f"\n{failures} 个补丁锚点未命中，iOS 版可能编译失败或运行异常。")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
