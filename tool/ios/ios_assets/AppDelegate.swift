// XMPlus iOS Runner 入口
//
// 向 Dart 暴露通知授权通道 `teikengstudio.xmplus/platform` 的
// `requestNotifications` / `notificationStatus`。
// 系统媒体控制（控制中心 / 锁屏 / AirPods）由 audio_service 插件的
// MPRemoteCommandCenter + MPNowPlayingInfoCenter 实现，不需要在这里重复写。
//
// [crashfix] Flutter 3.35+ 起 iOS 走 UIScene 生命周期，didFinishLaunchingWithOptions
// 执行时 window 往往还是 nil。原来 `window?.rootViewController as? FlutterViewController`
// 的写法会静默拿不到 controller，通道因此从未注册，Dart 侧调用直接抛
// MissingPluginException(No implementation found for method requestNotifications ...)。
// 现在改用 FlutterPluginRegistry.registrar(forPlugin:) 取 binaryMessenger（与 window
// 无关），并在 applicationDidBecomeActive 再兜底安装一次。
import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate {
  private var platformChannel: FlutterMethodChannel?
  private var channelInstalled = false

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
    super.applicationDidBecomeActive(application)
  }

  /// 只装一次：窗口里的 FlutterViewController 优先，其次活动场景的 key window，
  /// 最后退回 registrar(forPlugin:) 的 messenger。
  private func installPlatformChannel() {
    if channelInstalled { return }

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
    let messenger =
      controller?.binaryMessenger
      ?? registrar(forPlugin: "XMPlusPlatformChannel")?.messenger()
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
