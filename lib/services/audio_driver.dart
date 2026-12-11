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
  /// [interrupt-fix] 打断了之后的恢复重试计时器（见 _attemptInterruptResume）。
  Timer? _resumeTimer;
  /// [interrupt-fix] iOS 原生中断通道是否已接管（见 _installNativeInterruptChannel）。
  bool _nativeInterrupts = false;
  /// [interrupt-fix] 最近一次原生中断事件的时间戳（毫秒），用于给插件那条
  /// 有损路径去重；为 0 表示原生通道一次事件都没来过（通道没装上），
  /// 此时插件路径照常工作，不会把中断彻底丢掉。
  int _nativeEventAt = 0;
  final Stopwatch _interruptClock = Stopwatch()..start();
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
    // [interrupt-fix] 尽早接管中断事件：播放开始前就开始打断（比如刚打开
    // 就收到微信语音）也要能记下恢复意图。
    _installNativeInterruptChannel();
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

  /// [interrupt-fix] 静默入队：与 [_run] 同样的串行队列，但不经过 _perform，
  /// 因此失败不会弹「运行出错」、也不会记 ERROR —— 打断恢复的重试失败是常态。
  Future<void> _enqueueQuiet(Future<void> Function() action) {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver._enqueueQuiet",
    );

    final result = _commands.then((_) async {
      if (!_closed) await action();
    });
    _commands = result.then<void>(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    return result;
  }

  int _cancelResume({bool playRequested = false}) {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver._cancelResume",
    );

    // [interrupt-fix] 用户主动操作（暂停 / 切集 / 拖动）必须立刻掐掉恢复重试，
    // 否则重试会在几百毫秒后把刚暂停的播放重新拉起来。
    _resumeTimer?.cancel();
    _resumeTimer = null;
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
      session.interruptionEventStream.listen((event) {
        // [interrupt-fix] 原生通道已接管时，插件这条路径只做兜底：它会把
        // began(wasSuspended) 直接丢弃、把不带 ShouldResume 的 ended 映射成
        // unknown。原生通道刚上报过（2s 内）就跳过，避免同一次打断被处理两遍；
        // 原生通道一直没上报（没装成功）则继续用插件的结果。
        if (_nativeInterrupts &&
            _nativeEventAt > 0 &&
            _interruptClock.elapsedMilliseconds - _nativeEventAt < 2000) return;
        _interrupt(event);
      }, onError: _streamError),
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
    _installNativeInterruptChannel();
    return session;
  }

  /// [interrupt-fix] iOS 原生中断通道（AppDelegate 里的
  /// `teikengstudio.xmplus/audio`）。装不上（桌面端 / 通道未注册）就静默返回，
  /// 继续用 audio_session 插件那条有损但可用的路径。
  void _installNativeInterruptChannel() {
    if (!Platform.isIOS || _nativeInterrupts) return;
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver._installNativeInterruptChannel",
    );

    const channel = MethodChannel('teikengstudio.xmplus/audio');
    channel.setMethodCallHandler((call) async {
      AppLog.instance.trace(
        "lib/services/audio_driver.dart::MediaKitAudioDriver._installNativeInterruptChannel.closure#1",
      );
      if (call.method != 'audioInterruption') {
        // [interrupt-fix] 回前台兜底：被中断期间系统可能没送 ended，
        // 这里补一次「该不该续播」的判定。
        if (call.method == 'appActive') _resumeIfInterrupted();
        return null;
      }
      final args = call.arguments;
      if (args is! Map) return null;
      final begin = args['begin'] == true;
      final shouldResume = args['shouldResume'] == true;
      _interruptNative(begin: begin, shouldResume: shouldResume);
      return null;
    });
    _nativeInterrupts = true;
  }

  /// 原生中断入口。与 [_interrupt] 的差别：
  /// - 不看 AudioInterruptionType（iOS 的 begun 永远是 unknown，ended 的
  ///   shouldResume 也经常是 false）；
  /// - ended 时只要「打断前我们想播」，就重试恢复，不看系统给的标志。
  void _interruptNative({required bool begin, required bool shouldResume}) {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver._interruptNative",
    );

    if (_closed) return;
    final player = _player;
    _nativeEventAt = _interruptClock.elapsedMilliseconds;
    if (begin) {
      // 新的打断开始时，上一轮恢复重试必须停掉。
      _resumeTimer?.cancel();
      _resumeTimer = null;
      final wasPlaying =
          _playRequested &&
          (player?.state.playing == true || _resumeIntent != null);
      final intent = ++_intent;
      _resumeIntent = wasPlaying ? intent : null;
      AppLog.instance.write(
        AppLogLevel.info,
        'audio',
        'Audio interrupted (native)',
        data: {'wasPlaying': wasPlaying},
        localOnly: true,
      );
      _event('pause', () async {
        if (intent != _intent) return;
        await player?.pause();
        _emit();
      });
      return;
    }

    final pending = _resumeIntent;
    _resumeIntent = null;
    // began 被系统吞掉（wasSuspended）时 pending 为空，但 _playRequested 仍为
    // true 且播放器已停 —— 只可能是被打断，不是用户暂停（暂停会清标志）。
    final stopped = player != null && player.state.playing == false;
    final interruptedPause = pending != null || (_playRequested && stopped);
    if (!interruptedPause) return;
    AppLog.instance.write(
      AppLogLevel.info,
      'audio',
      'Audio interruption ended (native)',
      data: {'shouldResume': shouldResume},
      localOnly: true,
    );
    unawaited(
      _attemptInterruptResume(_intent, 0).catchError((
        Object error,
        StackTrace stack,
      ) {
        AppLog.instance.trace(
          "lib/services/audio_driver.dart::MediaKitAudioDriver._interruptNative.closure#1",
        );

        AppLog.instance.write(
          AppLogLevel.warning,
          'audio',
          '自动续播失败',
          error: error,
          stackTrace: stack,
          localOnly: true,
        );
      }),
    );
  }

  /// [interrupt-fix] 回前台兜底：被打断后 App 被挂起过，系统那次 ended 没送到。
  /// 判定条件与 ended 相同：本来想播、但播放器停着，就续播。
  void _resumeIfInterrupted() {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver._resumeIfInterrupted",
    );

    if (_closed || !Platform.isIOS) return;
    final player = _player;
    if (player == null || !_playRequested) return;
    if (player.state.playing) return;
    // 正在重试就不重复排队。
    if (_resumeTimer != null) return;
    AppLog.instance.write(
      AppLogLevel.info,
      'audio',
      'Resume probe on foreground',
      localOnly: true,
    );
    unawaited(
      _attemptInterruptResume(_intent, 0).catchError((
        Object error,
        StackTrace stack,
      ) {
        AppLog.instance.trace(
          "lib/services/audio_driver.dart::MediaKitAudioDriver._resumeIfInterrupted.closure#1",
        );
      }),
    );
  }

  /// [interrupt-fix] 其它 App 抢占音频（微信语音、短视频、来电）结束后自动续播。
  ///
  /// iOS 的 AVAudioSession 只给两种 event：began 一律是 unknown，ended 是否带
  /// shouldResume 也经常是 false（微信语音就不带）。上游把 unknown 当成
  /// 「永久放弃」，把 _playRequested 清掉，于是每次被打断都要用户手动点播放。
  /// 现在改成：只要打断发生时我们本来是「想播」的状态，ended 之后就重试恢复。
  void _interrupt(AudioInterruptionEvent event) {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver._interrupt",
    );

    if (_closed) return;
    final player = _player;
    if (event.begin) {
      // Android 的 unknown 表示永久失去焦点（来电 / 其它播放器长期占用），
      // iOS 的 unknown 只是普通的「被打断」，不能一律放弃恢复。
      final permanentLoss =
          event.type == AudioInterruptionType.unknown && Platform.isAndroid;
      if (permanentLoss) _playRequested = false;
      final wasPlaying =
          _playRequested &&
          (player?.state.playing == true || _resumeIntent != null);
      final intent = ++_intent;
      _resumeIntent = (wasPlaying && !permanentLoss) ? intent : null;
      AppLog.instance.write(
        AppLogLevel.info,
        'audio',
        'Audio interrupted',
        data: {
          'type': event.type.name,
          'wasPlaying': wasPlaying,
          'resume': _resumeIntent != null,
        },
        localOnly: true,
      );
      _event('pause', () async {
        AppLog.instance.trace(
          "lib/services/audio_driver.dart::MediaKitAudioDriver._interrupt.closure#1",
        );

        if (intent != _intent) return;
        await player?.pause();
        _emit();
        // 必须保留瞬时焦点请求，Android 才能把 gain 事件送回来。
        if (permanentLoss) await _releaseFocus();
      });
      return;
    }

    final pending = _resumeIntent;
    _resumeIntent = null;
    // 两种「被打断后该恢复」的情形：
    // 1) began 时记下了恢复意图（正常路径）；
    // 2) began 被系统吞掉（AVAudioSessionInterruptionWasSuspendedKey 为 true 时
    //    audio_session 不发 began），但 _playRequested 仍为 true 且播放器已停 ——
    //    除了打断没有别的路径能造成「想播却没在播」，手动暂停会先清 _playRequested。
    final stopped = player != null && player.state.playing == false;
    final interruptedPause =
        pending != null || (Platform.isIOS && _playRequested && stopped);
    if (!interruptedPause) return;
    // Android 的 unknown 表示焦点没拿回来，恢复了也没声音。
    if (event.type == AudioInterruptionType.unknown && Platform.isAndroid) return;
    final intent = _intent;
    AppLog.instance.write(
      AppLogLevel.info,
      'audio',
      'Audio interruption ended',
      data: {'type': event.type.name},
      localOnly: true,
    );
    // 重试不能包在 _event 里：命令队列不可重入，而每次尝试内部还要入队。
    unawaited(
      _attemptInterruptResume(intent, 0).catchError((
        Object error,
        StackTrace stack,
      ) {
        AppLog.instance.trace(
          "lib/services/audio_driver.dart::MediaKitAudioDriver._interrupt.closure#2",
        );
      }),
    );
  }

  /// [interrupt-fix] 打断结束后重试恢复：微信语音刚挂断时会话还被它占着几百
  /// 毫秒，立刻 setActive 会抛 560557684。这里分次重试约 2.5 秒。
  ///
  /// 每次尝试单独排进命令队列（用 Timer 隔开），而不是在一个命令里 sleep 轮询：
  /// 否则用户在这几秒内点暂停/切集，要等整轮重试跑完才轮到他的命令（表现为点
  /// 了没反应）。用户任何操作都会 ++_intent，_canPlay 立刻变 false 终止重试。
  Future<void> _attemptInterruptResume(int intent, int attempt) async {
    AppLog.instance.trace(
      "lib/services/audio_driver.dart::MediaKitAudioDriver._attemptInterruptResume",
    );

    if (!_canPlay(intent)) return;
    final player = _player;
    if (player == null) return;
    var done = false;
    try {
      // [interrupt-fix] 走静默入队：_run 内部的 _perform 会把失败记成 ERROR
      // 并弹「运行出错」，而这里失败只是「会话还没还回来」，属于正常重试过程。
      await _enqueueQuiet(() async {
        if (!_canPlay(intent)) return;
        if (Platform.isAndroid || Platform.isIOS) {
          final session = await _audioSession();
          if (!_canPlay(intent)) return;
          final granted = await session.setActive(true);
          // Android 拿不到焦点就别硬播，下一轮再试。
          if (!granted && Platform.isAndroid) return;
        }
        if (!_canPlay(intent)) return;
        if (player.state.playing) {
          // began 被系统吞掉的场景：mpv 仍以为自己还在播，但音频设备已断，
          // 同位置 seek 一次让 libmpv 重建 audio output。
          await player.seek(player.state.position);
        } else {
          await player.play();
        }
        done = true;
        _emit();
      });
    } catch (failure, stack) {
      // 会话仍被抢占 / mpv 尚未就绪：留给下一轮重试，不改界面状态。
      AppLog.instance.write(
        AppLogLevel.warning,
        'audio',
        '打断后恢复播放尝试失败，继续重试',
        data: {'attempt': attempt},
        error: failure,
        stackTrace: stack,
        localOnly: true,
      );
    }
    if (done) {
      AppLog.instance.write(
        AppLogLevel.info,
        'audio',
        'Audio resumed after interruption',
        data: {'attempt': attempt},
        localOnly: true,
      );
      return;
    }
    if (!_canPlay(intent)) return;
    const maxAttempts = 10;
    if (attempt + 1 >= maxAttempts) {
      // 全部重试失败：界面回到暂停态，别显示「正在播放」却没声音。
      AppLog.instance.write(
        AppLogLevel.warning,
        'audio',
        '打断后自动恢复失败，等待手动播放',
        localOnly: true,
      );
      _playRequested = false;
      _emit();
      return;
    }
    _resumeTimer?.cancel();
    _resumeTimer = Timer(const Duration(milliseconds: 250), () {
      _resumeTimer = null;
      unawaited(_attemptInterruptResume(intent, attempt + 1));
    });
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
