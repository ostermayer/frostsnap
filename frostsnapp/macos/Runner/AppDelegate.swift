import Cocoa
import FlutterMacOS
import UserNotifications

@main
class AppDelegate: FlutterAppDelegate {
  override func applicationDidFinishLaunching(_ notification: Notification) {
    NSWindow.allowsAutomaticWindowTabbing = false
    super.applicationDidFinishLaunching(notification)
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  // A .psbt file opened with the app, or a bitcoin: link, from Finder, a browser or `open`.
  // The app may still be starting, so DesktopFiles holds them until Flutter is ready.
  override func application(_ application: NSApplication, open urls: [URL]) {
    DesktopFiles.shared.open(urls.map { url in url.isFileURL ? url.path : url.absoluteString })
  }
}

/// Hands Flutter what the app is asked to open: files dropped on the window, and files and
/// links the system opens with the app. Only paths and link text cross the channel. The app
/// reads the files itself and Rust decides what they hold.
final class DesktopFiles {
  static let shared = DesktopFiles()

  private var channel: FlutterMethodChannel?
  private var ready = false
  private var pending: [String] = []

  func attach(to controller: FlutterViewController) {
    let channel = FlutterMethodChannel(
      name: "frostsnap/desktop_files", binaryMessenger: controller.engine.binaryMessenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "ready" else {
        result(FlutterMethodNotImplemented)
        return
      }
      self?.ready = true
      self?.flush()
      result(nil)
    }
    self.channel = channel
  }

  /// Whether Flutter can take a drop now. Before it's ready, a drop is refused rather than held.
  var canTakeDrop: Bool { ready }

  func open(_ items: [String]) {
    pending.append(contentsOf: items)
    flush()
  }

  func dragEntered() {
    if ready { channel?.invokeMethod("dragEntered", arguments: nil) }
  }

  func dragExited() {
    if ready { channel?.invokeMethod("dragExited", arguments: nil) }
  }

  private func flush() {
    guard ready, let channel = channel, !pending.isEmpty else { return }
    let items = pending
    pending = []
    channel.invokeMethod("open", arguments: items)
  }
}

/// Shows the notifications Flutter asks for (see lib/desktop/payment_notifications.dart). The
/// system asks the user once, when they turn notifications on.
final class PaymentNotifications: NSObject, UNUserNotificationCenterDelegate {
  static let shared = PaymentNotifications()

  private var channel: FlutterMethodChannel?

  func attach(to controller: FlutterViewController) {
    let channel = FlutterMethodChannel(
      name: "frostsnap/notifications", binaryMessenger: controller.engine.binaryMessenger)
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "request": self?.request(result)
      case "show": self?.show(call.arguments, result)
      case "clear":
        // Pending requests can move to delivered, so drop pending ones first.
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
        result(nil)
      default: result(FlutterMethodNotImplemented)
      }
    }
    self.channel = channel
    UNUserNotificationCenter.current().delegate = self
  }

  private func request(_ result: @escaping FlutterResult) {
    // Banners only, without sound: a payment needn't call out across the room.
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) {
      granted, _ in
      DispatchQueue.main.async { result(granted) }
    }
  }

  private func show(_ arguments: Any?, _ result: @escaping FlutterResult) {
    guard let fields = arguments as? [String: String] else {
      result(FlutterError(code: "bad_arguments", message: nil, details: nil))
      return
    }
    let content = UNMutableNotificationContent()
    content.title = fields["title"] ?? ""
    content.body = fields["body"] ?? ""
    let request = UNNotificationRequest(
      identifier: UUID().uuidString, content: content, trigger: nil)
    // A failure, as when the user has since turned notifications off for the app, reaches
    // Flutter, which logs it.
    UNUserNotificationCenter.current().add(request) { error in
      DispatchQueue.main.async {
        if let error = error {
          result(
            FlutterError(code: "not_shown", message: error.localizedDescription, details: nil))
        } else {
          result(nil)
        }
      }
    }
  }

  // A payment that arrives while the app is in front still shows.
  func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    if #available(macOS 11.0, *) {
      completionHandler([.banner, .list])
    } else {
      completionHandler([.alert])
    }
  }
}
