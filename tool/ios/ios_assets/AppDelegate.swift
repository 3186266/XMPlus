// XMPlus iOS Runner 入口
//
// 向 Dart 暴露两个通道：
//   1) `teikengstudio.xmplus/platform` —— 通知授权
//      `requestNotifications` / `notificationStatus`
//   2) `teikengstudio.xmplus/audio`    —— 音频中断转发
//      `audioInterruption` {begin, shouldResume, wasSuspended}
//
// 系统媒体控制（控制中心 / 锁屏 / AirPods）由 audio_service 插件的
// MPRemoteCommandCenter + MPNowPlayingInfoCenter 实现，不需要在这里重复写。
//
// [crashfix] Flutter 3.35+ 起 iOS 走 UIScene 生命周期，didFinishLaunchingWithOptions
// 执行时 window 往往还是 nil。原来 `window?.rootViewController as? FlutterViewController`
// 的写法会静默拿不到 controller，通道因此从未注册，Dart 侧调用直接抛
// MissingPluginException(No implementation found for method requestNotifications ...)。
// 现在改用 FlutterPluginRegistry.registrar(forPlugin:) 取 binaryMessenger（与 window
// 无关），并在 applicationDidBecomeActive 再兜底安装一次。
//
// [interrupt-fix] audio_session 插件在 iOS 上的中断映射是有损的：
//   - began 且 WasSuspendedKey == true 时它直接丢弃事件（App 在后台被其它 App
//     抢走音频就是这种情况）；
//   - ended 只有带 AVAudioSessionInterruptionOptionShouldResume 才映射成 pause，
//     微信语音结束时不带这个 option，被映射成 unknown，Dart 侧据此判定「放弃恢复」。
// 结果：微信发完语音回到 App 必须手动点播放。这里自己监听原生通知，把「开始/结束」
// 原样转给 Dart，由 Dart 决定是否续播（不依赖 ShouldResume 这个不可靠的标志）。
import Flutter
import UIKit
import UserNotifications
import AVFoundation

@main
@objc class AppDelegate: FlutterAppDelegate {
  private var platformChannel: FlutterMethodChannel?
  private var audioChannel: FlutterMethodChannel?
  private var channelInstalled = false
  private var observingInterruptions = false

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)
    installPlatformChannel()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func applicationDidBecomeActive(_ application: UIApplication) {
    // UIScene 场景可能晚于 didFinishLaunching 建立，这里补一次安装。
    installPlatformChannel()
    // [interrupt-fix] 回到前台兜底：微信语音结束后 App 可能还被挂起过，
    // 系统那次 interruption ended 根本没送到；到这里让 Dart 自己判断要不要续播。
    audioChannel?.invokeMethod("appActive", arguments: nil)
    super.applicationDidBecomeActive(application)
  }

  /// 只装一次：窗口里的 FlutterViewController 优先，其次活动场景的 key window，
  /// 最后退回 registrar(forPlugin:) 的 messenger。
  private func installPlatformChannel() {
    if channelInstalled { return }

    let messenger = resolveMessenger()
    guard let binaryMessenger = messenger else { return }

    let channel = FlutterMethodChannel(
      name: "teikengstudio.xmplus/platform",
      binaryMessenger: binaryMessenger
    )
    platformChannel = channel
    channelInstalled = true
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "requestNotifications":
        self?.requestNotificationAuthorization { granted in
          result(granted)
        }
      case "notificationStatus":
        UNUserNotificationCenter.current().getNotificationSettings { settings in
          DispatchQueue.main.async {
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
              result(true)
            case .denied:
              result(false)
            default:
              result(false)
            }
          }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    let audio = FlutterMethodChannel(
      name: "teikengstudio.xmplus/audio",
      binaryMessenger: binaryMessenger
    )
    audioChannel = audio
    audio.setMethodCallHandler { call, result in
      // Dart 只会调 `setHandler` 之类的探活方法，不需要原生动作。
      if call.method == "ping" {
        result(true)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }
    observeInterruptions()
  }

  private func resolveMessenger() -> FlutterBinaryMessenger? {
    var controller = window?.rootViewController as? FlutterViewController
    if controller == nil {
      // UIScene 生命周期下 AppDelegate.window 常为 nil，从活动场景里找窗口。
      let windows = UIApplication.shared.connectedScenes
        .compactMap { $0 as? UIWindowScene }
        .flatMap { $0.windows }
      controller =
        windows.first(where: { $0.isKeyWindow })?.rootViewController as? FlutterViewController
      if controller == nil {
        controller = windows.compactMap { $0.rootViewController as? FlutterViewController }.first
      }
    }
    return controller?.binaryMessenger
      ?? registrar(forPlugin: "XMPlusPlatformChannel")?.messenger()
  }

  /// 原生监听 AVAudioSession 中断，绕开 audio_session 的有损映射。
  private func observeInterruptions() {
    if observingInterruptions { return }
    observingInterruptions = true
    NotificationCenter.default.addObserver(
      self,
      selector: #selector(handleAudioInterruption(_:)),
      name: AVAudioSession.interruptionNotification,
      object: nil
    )
  }

  @objc private func handleAudioInterruption(_ notification: Notification) {
    guard
      let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
      let type = AVAudioSession.InterruptionType(rawValue: raw)
    else { return }

    let optionsRaw =
      (notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
    let options = AVAudioSession.InterruptionOptions(rawValue: optionsRaw)
    var wasSuspended = false
    if let suspended =
      notification.userInfo?[AVAudioSessionInterruptionWasSuspendedKey] as? NSNumber {
      wasSuspended = suspended.boolValue
    }

    let begin = (type == .began)
    DispatchQueue.main.async { [weak self] in
      self?.audioChannel?.invokeMethod(
        "audioInterruption",
        arguments: [
          "begin": begin,
          "shouldResume": options.contains(.shouldResume),
          "wasSuspended": wasSuspended,
        ]
      )
    }
  }


  /// 已授权直接回调 true；未决定才弹系统授权框；被拒绝返回 false。
  /// 用 task 里的 completion 保证一定回到主线程，Dart 侧才不会丢结果。
  private func requestNotificationAuthorization(_ completion: @escaping (Bool) -> Void) {
    let center = UNUserNotificationCenter.current()
    center.getNotificationSettings { settings in
      switch settings.authorizationStatus {
      case .authorized, .provisional, .ephemeral:
        DispatchQueue.main.async { completion(true) }
      case .denied:
        DispatchQueue.main.async { completion(false) }
      default:
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
          DispatchQueue.main.async { completion(granted) }
        }
      }
    }
  }
}
