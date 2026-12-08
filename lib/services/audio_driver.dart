import 'dart:async';
import 'dart:io';

import 'package:audio_session/audio_session.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';

import '../models/xmly_models.dart';
import 'app_log.dart';
import 'close_sequence.dart';

/// [crashfix] 播放链路上「重试就能好」的失败：不该升级成「运行出错」提示打断用户。
///
/// 依据 报错日志.txt：
/// - MissingPluginException：平台没实现该方法（通道未注册 / 桌面端无此能力）；
/// - PlatformException(560557684)：iOS AVAudioSession 被后台限制或其它 App 抢占；
/// - XmlyException 的授权过期 / 限速 / 缓存源切换：播放层自己会重新取地址重试。
bool isExpectedAudioFailure(Object error) {
  if (error is MissingPluginException) return true;
  if (error is PlatformException) return error.code == '560557684';
  if (error is XmlyException) {
    return const {
      'media_unauthorized',
      'rate_limited',
      'cache_source_changed',
      'cache_identity',
      'cache_paused',
      'cache_closed',
    }.contains(error.code);
  }
  return false;
}

/// Device observations, not requested commands. Epoch rejects old-source events.
class AudioSnapshot {
  const AudioSnapshot({
    required this.epoch,
    this.playing = false,
    this.buffering = false,
    this.completed = false,
    this.position = 0,
    this.duration = 0,
    this.error,
    this.failure,
    this.stackTrace,
    this.failureRecorded = false,
  });
  final int epoch;
  final bool playing, buffering, completed;
  final double position, duration;
  final String? error;
  final Object? failure;
  final StackTrace? stackTrace;
  final bool failureRecorded;
}

/// The only sound-device boundary. Tests implement this with recorded commands.
abstract class AudioDriver {
  Stream<AudioSnapshot> get snapshots;
  Future<void> open(
    Uri localUri, {
    required int epoch,
    double startPosition = 0,
  });
  Future<void> play();
  Future<void> pause();
  Future<void> stop();
  Future<void> seek(double seconds);
  Future<void> setRate(double rate);
  Future<void> setVolume(double volume);
  Future<void> close();
}

void requireLocalAudio(Uri uri) {
  AppLog.instance.trace("lib/services/audio_driver.dart::requireLocalAudio");

  if (uri.scheme == 'file' &&
      (uri.host.isEmpty || Platform.isWindows) &&
      uri.userInfo.isEmpty &&
      !uri.hasPort &&
      uri.hasAbsolutePath &&
      !uri.hasQuery &&
      !uri.hasFragment) {
    try {
      // Windows file hosts are UNC shares already supported by downloads.
      uri.toFilePath(windows: Platform.isWindows);
      return;
    } on UnsupportedError {
      // Malformed file URIs must not become a different native media resource.
    }
  }
  if (uri.scheme == 'http' &&
      uri.host == '127.0.0.1' &&
      uri.hasPort &&
      uri.userInfo.isEmpty &&
      !uri.hasQuery &&
      !uri.hasFragment)
    return;
  throw ArgumentError('播放器仅接受本机缓存或已下载文件');
}

/// Constructing this adapter never initializes media_kit or a sound device.
class MediaKitAudioDriver implements AudioDriver {
  Player? _player;
  final _events = StreamController<AudioSnapshot>.broadcast();
  final List<StreamSubscription<dynamic>> _subscriptions = [];
  int _epoch = 0;
  bool _opening = false;
  bool _closed = false;
  AudioSession? _session;
  Future<void> _commands = Future<void>.value();
  late final _closeSteps = CloseSequence([
    () async {
      AppLog.instance.trace(
        "lib/services/audio_driver.dart::MediaKitAudioDriver._closeSteps.closure#1",
      );

      _closed = true;
      _positionTrailing?.cancel();
      _positionTrailing = null;
      _cancelResume();
      await _commands;
    },
    () async {
      AppLog.instance.trace(
        "lib/services/audio_driver.dart::MediaKitAudioDriver._closeSteps.closure#2",
      );

      while (_subscriptions.isNotEmpty) {
        await _subscriptions.last.cancel();
        _subscriptions.removeLast();
      }
    },
    () => _releaseFocus(force: true),
    () async {
      AppLog.instance.trace(
        "lib/services/audio_driver.dart::MediaKitAudioDriver._closeSteps.closure#3",
      );

      await _player?.dispose();
      _player = null;
    },
    () async {
      AppLog.instance.trace(
        "lib/services/audio_driver.dart::MediaKitAudioDriver._closeSteps.closure#4",
      );

      await _events.close();
    },
  ]);
  int _intent = 0;
  int? _resumeIntent;
  // Native state can still be playing while a pause/open command is queued.
  // Focus callbacks must respect the requested state from command admission.
  bool _playRequested = false;
  final Stopwatch _positionClock = Stopwatch()..start();
  Timer? _positionTrailing;
  int _lastPositionEmitAt = 0;
  @override
  Stream<AudioSnapshot> get snapshots {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver.snapshots.get",
    );
    return _events.stream;
  }

  void _emit({
    String? error,
    Object? failure,
    StackTrace? stackTrace,
    bool failureRecorded = false,
  }) {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver._emit",
    );

    final player = _player;
    if (player == null || _opening || _closed) return;
    final state = player.state;
    _events.add(
      AudioSnapshot(
        epoch: _epoch,
        playing: state.playing,
        buffering: state.buffering,
        completed: state.completed,
        position: state.position.inMicroseconds / 1000000,
        duration: state.duration.inMicroseconds / 1000000,
        error: error,
        failure: failure,
        stackTrace: stackTrace,
        failureRecorded: failureRecorded,
      ),
    );
  }

  Player _create() {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver._create",
    );

    if (_closed) throw StateError('播放器已关闭');
    MediaKit.ensureInitialized();
    // Independent pitch remains 1.0 while scaletempo changes playback rate.
    final player = Player(
      configuration: const PlayerConfiguration(pitch: true, title: 'XMPlus'),
    );
    _player = player;
    _subscriptions.addAll([
      player.stream.playing.listen((_) {
        AppLog.instance.trace(
          "lib/services/audio_driver.dart::MediaKitAudioDriver._create.closure#1",
        );
        _emit();
      }),
      player.stream.buffering.listen((_) {
        AppLog.instance.trace(
          "lib/services/audio_driver.dart::MediaKitAudioDriver._create.closure#2",
        );
        _emit();
      }),
      player.stream.position.listen((_) {
        AppLog.instance.trace(
          "lib/services/audio_driver.dart::MediaKitAudioDriver._create.closure#3",
        );
        // 位置事件限流：上游可能 25ms 一次，全量透传会把命令队列顶住，
        // 用户点暂停/切集要排在一堆观察任务后面，表现为「卡住不动」。
        final now = _positionClock.elapsedMilliseconds;
        final wait = 250 - (now - _lastPositionEmitAt);
        if (wait > 0) {
          _positionTrailing ??= Timer(
            Duration(milliseconds: wait),
            () {
              _positionTrailing = null;
              _emit();
            },
          );
          return;
        }
        _lastPositionEmitAt = now;
        _emit();
      }),
      player.stream.duration.listen((_) {
        AppLog.instance.trace(
          "lib/services/audio_driver.dart::MediaKitAudioDriver._create.closure#4",
        );
        _emit();
      }),
      player.stream.completed.listen((_) {
        AppLog.instance.trace(
          "lib/services/audio_driver.dart::MediaKitAudioDriver._create.closure#5",
        );
        _emit();
      }),
      player.stream.error.listen(_streamError, onError: _streamError),
    ]);
    return player;
  }

  void _streamError(Object error, [StackTrace? stack]) {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver._streamError",
    );

    AppLog.instance.write(
      AppLogLevel.error,
      'audio',
      'Audio stream failed',
      data: {'epoch': _epoch},
      error: error,
      stackTrace: stack,
      promptUser: true,
    );
    _emit(
      error: '音频播放失败，请重试',
      failure: error,
      stackTrace: stack,
      failureRecorded: true,
    );
  }

  Future<void> _perform(
    String operation,
    Future<void> Function() action, [
    Map<String, Object?>? arguments,
  ]) {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver._perform",
    );
    return AppLog.instance.runWithErrorScope(() async {
      AppLog.instance.trace(
        "lib/services/audio_driver.dart::MediaKitAudioDriver._perform.closure#1",
      );

      if (AppLog.instance.level == AppLogLevel.debug) {
        AppLog.instance.write(
          AppLogLevel.debug,
          'audio',
          'Audio operation',
          data: {
            'operation': operation,
            'epoch': _epoch,
            'arguments': arguments,
          },
        );
      }
      try {
        await action();
        if (AppLog.instance.level == AppLogLevel.debug) {
          AppLog.instance.write(
            AppLogLevel.debug,
            'audio',
            'Audio operation result',
            data: {'operation': operation, 'epoch': _epoch, 'result': null},
          );
        }
      } catch (error, stack) {
        // [crashfix] 预期内的失败（授权过期 / 限速 / 平台未实现 / 会话被占用）
        // 不再弹「运行出错」，只记一条本地日志；播放层自己会降级或重试。
        final expected = isExpectedAudioFailure(error);
        if (!expected) AppLog.instance.requestUploadPrompt();
        if (AppLog.instance.errorWasRecorded(error)) rethrow;
        AppLog.instance.write(
          expected ? AppLogLevel.warning : AppLogLevel.error,
          'audio',
          expected ? 'Audio operation degraded' : 'Audio operation failed',
          data: {
            'operation': operation,
            'epoch': _epoch,
            'arguments': arguments,
          },
          error: error,
          stackTrace: stack,
          promptUser: !expected,
          localOnly: expected,
        );
        rethrow;
      }
    });
  }

  // Serialize Android device/session operations, including disposal. The returned
  // future still reports command failures; only the queue tail handles its copy.
  Future<void> _run(
    Future<void> Function() action, {
    required String operation,
    Map<String, Object?>? arguments,
  }) {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver._run",
    );

    // 串行化必须覆盖 iOS：close() 里的 dispose 与在飞的 open() 并发时，
    // mpv 正在 loadfile 的上下文中被释放，是线上「播着播着闪退」的主要来源。
    if (!Platform.isAndroid && !Platform.isIOS) {
      return _perform(operation, action, arguments);
    }
    final result = _commands.then((_) async {
      AppLog.instance.trace(
        "lib/services/audio_driver.dart::MediaKitAudioDriver._run.closure#1",
      );

      if (!_closed) await _perform(operation, action, arguments);
    });
    _commands = result.then<void>(
      (_) {
        AppLog.instance.trace(
          "lib/services/audio_driver.dart::MediaKitAudioDriver._run.closure#2",
        );
      },
      onError: (Object _, StackTrace __) {
        AppLog.instance.trace(
          "lib/services/audio_driver.dart::MediaKitAudioDriver._run.closure#3",
        );
      },
    );
    return result;
  }

  int _cancelResume({bool playRequested = false}) {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver._cancelResume",
    );

    _playRequested = playRequested;
    _resumeIntent = null;
    return ++_intent;
  }

  bool _canPlay(int intent) {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver._canPlay",
    );
    return !_closed && _playRequested && intent == _intent;
  }

  void _event(String operation, Future<void> Function() action) {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver._event",
    );

    if (_closed) return;
    unawaited(
      _run(action, operation: operation).catchError((
        Object error,
        StackTrace stack,
      ) {
        AppLog.instance.trace(
          "lib/services/audio_driver.dart::MediaKitAudioDriver._event.closure#1",
        );

        // _perform recorded the original failure before this friendly callback.
        _emit(
          error: '音频播放失败，请重试',
          failure: error,
          stackTrace: stack,
          failureRecorded: true,
        );
      }),
    );
  }

  Future<AudioSession> _audioSession() async {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver._audioSession",
    );

    if (_session case final session?) return session;
    final session = await AudioSession.instance;
    try {
      await session.configure(
        // [ios-patch] iOS 用 playback 类别才能持续后台播放；Android 保持语音优化配置。
        Platform.isIOS
            ? AudioSessionConfiguration.music()
            : const AudioSessionConfiguration.speech(),
      );
    } catch (failure, stack) {
      // [crashfix] 会话配置失败（560557684 等）以前会让整条播放链失效；
      // 现在保持系统默认会话继续，mpv 播放时会自己激活。
      AppLog.instance.write(
        AppLogLevel.warning,
        'audio',
        '音频会话配置失败，使用系统默认会话',
        error: failure,
        stackTrace: stack,
        localOnly: true,
      );
    }
    if (_closed) return session;
    _session = session;
    _subscriptions.addAll([
      session.interruptionEventStream.listen(_interrupt, onError: _streamError),
      session.becomingNoisyEventStream.listen((_) {
        AppLog.instance.trace(
          "lib/services/audio_driver.dart::MediaKitAudioDriver._audioSession.closure#1",
        );

        final intent = _cancelResume();
        _event('pause', () async {
          AppLog.instance.trace(
            "lib/services/audio_driver.dart::MediaKitAudioDriver._audioSession.closure#1.closure#1",
          );

          if (intent == _intent) await _pause();
        });
      }, onError: _streamError),
    ]);
    return session;
  }

  void _interrupt(AudioInterruptionEvent event) {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver._interrupt",
    );

    if (_closed) return;
    if (event.type == AudioInterruptionType.unknown) _playRequested = false;
    if (event.begin) {
      final resume =
          _playRequested &&
          event.type != AudioInterruptionType.unknown &&
          (_player?.state.playing == true || _resumeIntent != null);
      final intent = ++_intent;
      _resumeIntent = resume ? intent : null;
      _event('pause', () async {
        AppLog.instance.trace(
          "lib/services/audio_driver.dart::MediaKitAudioDriver._interrupt.closure#1",
        );

        if (intent != _intent) return;
        await _player?.pause();
        _emit();
        // Keep transient focus requests registered so Android can send gain.
        if (event.type == AudioInterruptionType.unknown) await _releaseFocus();
      });
    } else {
      final intent = _resumeIntent;
      _resumeIntent = null;
      if (event.type != AudioInterruptionType.unknown && intent != null) {
        _event('play', () {
          AppLog.instance.trace(
            "lib/services/audio_driver.dart::MediaKitAudioDriver._interrupt.closure#2",
          );
          return _play(intent);
        });
      }
    }
  }

  Future<void> _releaseFocus({bool force = false}) async {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver._releaseFocus",
    );

    // [media-patch] iOS 暂停时不能 deactivate AVAudioSession，否则控制中心/锁屏
    // 的播放控件会跟着会话一起消失（表现为「系统播放器识别不到这个软件」）。
    // 只有真正关闭播放器（close）才强制释放。
    if (Platform.isIOS && !force) return;
    try {
      await _session?.setActive(false);
    } catch (failure, stack) {
      // [crashfix] 关闭/释放时会话可能已被系统回收，deactivate 失败不该影响退出。
      AppLog.instance.write(
        AppLogLevel.warning,
        'audio',
        '音频会话释放失败',
        error: failure,
        stackTrace: stack,
        localOnly: true,
      );
    }
  }

  Future<void> _play(int intent) async {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver._play",
    );

    final player = _player;
    if (player == null || !_canPlay(intent)) return;
    if (Platform.isAndroid || Platform.isIOS) {
      final session = await _audioSession();
      if (!_canPlay(intent)) return;
      if (Platform.isIOS) {
        // [crashfix] iOS 的 AVAudioSession.setActive 会直接抛 PlatformException
        // (560557684 = 后台限制 / 被其它 App 占用)。原来这一抛就把整集播放打断，
        // 还弹「运行出错」；现在重试一次，仍失败就让 mpv 自己激活会话继续播。
        try {
          await session.setActive(true);
        } catch (failure, stack) {
          AppLog.instance.write(
            AppLogLevel.warning,
            'audio',
            'iOS 音频会话激活失败，降级继续播放',
            error: failure,
            stackTrace: stack,
            localOnly: true,
          );
          try {
            await Future<void>.delayed(const Duration(milliseconds: 150));
            if (_canPlay(intent)) await session.setActive(true);
          } catch (_) {
            // 二次失败也不再阻断：mpv 播放时会自行激活。
          }
        }
        if (!_canPlay(intent)) return;
      } else {
        final granted = await session.setActive(true);
        if (!granted) {
          await player.pause();
          throw StateError('无法获取音频焦点，请稍后重试');
        }
        if (!_canPlay(intent)) return;
      }
    }
    await player.play();
    if (Platform.isAndroid && !_canPlay(intent)) {
      await player.pause();
    }
  }

  Future<void> _pause() async {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver._pause",
    );

    try {
      await _player?.pause();
      _emit();
    } finally {
      await _releaseFocus();
    }
  }

  @override
  Future<void> open(
    Uri localUri, {
    required int epoch,
    double startPosition = 0,
  }) async {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver.open",
    );

    requireLocalAudio(localUri);
    // media_kit's file URI sanitizer can turn a named UNC host into a local
    // directory. Give it the native file path to preserve the share and escapes.
    final resource = localUri.scheme == 'file'
        ? localUri.toFilePath(windows: Platform.isWindows)
        : localUri.toString();
    _cancelResume();
    await _run(
      () async {
        AppLog.instance.trace(
          "lib/services/audio_driver.dart::MediaKitAudioDriver.open.closure#1",
        );

        _opening = true;
        try {
          final player = _player ?? _create();
          await player.stop();
          await _releaseFocus();
          _epoch = epoch;
          final native = player.platform;
          if (native is NativePlayer) {
            // mpv 默认预读 150MiB，音频用不到，压到 32MiB 显著降低常驻内存。
            await native.setProperty('demuxer-max-bytes', '33554432');
            await native.setProperty('demuxer-max-back-bytes', '8388608');
            if (localUri.scheme == 'http') {
              // 本地代理负责重试，但上游彻底没数据时必须让 mpv 自己报错，
              // 设成 0 会让播放无限期停在同一帧（用户看到的「卡住」）。
              await native.setProperty('network-timeout', '45');
            }
          }
          // open completes before mpv finishes loading. Media.start is applied
          // by its load hook; an immediate standalone seek can be lost.
          await player.open(
            Media(
              resource,
              start: Duration(microseconds: (startPosition * 1000000).round()),
            ),
            play: false,
          );
          await player.setPitch(1.0);
        } finally {
          _opening = false;
        }
        _emit();
      },
      operation: 'open',
      arguments: AppLog.instance.level == AppLogLevel.debug
          ? {
              'uri': localUri.toString(),
              'epoch': epoch,
              'startPosition': startPosition,
            }
          : null,
    );
  }

  @override
  Future<void> play() {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver.play",
    );

    final intent = _cancelResume(playRequested: true);
    return _run(() {
      AppLog.instance.trace(
        "lib/services/audio_driver.dart::MediaKitAudioDriver.play.closure#1",
      );
      return _play(intent);
    }, operation: 'play');
  }

  @override
  Future<void> pause() {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver.pause",
    );

    _cancelResume();
    return _run(_pause, operation: 'pause');
  }

  @override
  Future<void> stop() {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver.stop",
    );

    _cancelResume();
    return _run(() async {
      AppLog.instance.trace(
        "lib/services/audio_driver.dart::MediaKitAudioDriver.stop.closure#1",
      );

      try {
        await _player?.stop();
        _emit();
      } finally {
        await _releaseFocus();
      }
    }, operation: 'stop');
  }

  @override
  Future<void> seek(double seconds) {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver.seek",
    );
    return _run(
      () async {
        AppLog.instance.trace(
          "lib/services/audio_driver.dart::MediaKitAudioDriver.seek.closure#1",
        );

        await _player?.seek(
          Duration(microseconds: (seconds * 1000000).round()),
        );
      },
      operation: 'seek',
      arguments: AppLog.instance.level == AppLogLevel.debug
          ? {'seconds': seconds}
          : null,
    );
  }

  @override
  Future<void> setRate(double rate) {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver.setRate",
    );
    return _run(
      () async {
        AppLog.instance.trace(
          "lib/services/audio_driver.dart::MediaKitAudioDriver.setRate.closure#1",
        );

        await _player?.setRate(rate);
      },
      operation: 'setRate',
      arguments: AppLog.instance.level == AppLogLevel.debug
          ? {'rate': rate}
          : null,
    );
  }

  @override
  Future<void> setVolume(double volume) {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver.setVolume",
    );
    return _run(
      () async {
        AppLog.instance.trace(
          "lib/services/audio_driver.dart::MediaKitAudioDriver.setVolume.closure#1",
        );

        await _player?.setVolume(volume);
      },
      operation: 'setVolume',
      arguments: AppLog.instance.level == AppLogLevel.debug
          ? {'volume': volume}
          : null,
    );
  }

  @override
  Future<void> close() {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver.close",
    );
    return _perform('close', _closeSteps.run);
  }
}
