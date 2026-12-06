// XMPlus iOS Runner 入口
//
// 相比 Flutter 模板只多做一件事：向 Dart 暴露通知授权通道
// `teikengstudio.xmplus/platform` 的 `requestNotifications` / `notificationStatus`。
// 系统媒体控制（控制中心 / 锁屏 / AirPods）由 audio_service 插件的
// MPRemoteCommandCenter + MPNowPlayingInfoCenter 实现，不需要在这里重复写。
import Flutter
import UIKit
import UserNotifications

@main
@objc class AppDelegate: FlutterAppDelegate {
  private var platformChannel: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    GeneratedPluginRegistrant.register(with: self)

    if let controller = window?.rootViewController as? FlutterViewController {
      let channel = FlutterMethodChannel(
        name: "teikengstudio.xmplus/platform",
        binaryMessenger: controller.binaryMessenger
      )
      platformChannel = channel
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

    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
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
