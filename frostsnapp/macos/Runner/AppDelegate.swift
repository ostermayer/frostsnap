import Cocoa
import FlutterMacOS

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
