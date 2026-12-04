import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    self.tabbingMode = .disallowed

    let flutterViewController = FlutterViewController()
    self.contentViewController = flutterViewController

    // In points, for the Flutter content. Keep in step with
    // desktopDefaultWindowSize and desktopMinWindowSize in
    // lib/desktop/desktop_layout.dart: below the minimum, parts of the
    // desktop layout would be cut off.
    self.setContentSize(NSSize(width: 1280, height: 800))
    self.contentMinSize = NSSize(width: 1140, height: 600)
    self.center()

    RegisterGeneratedPlugins(registry: flutterViewController)
    DesktopFiles.shared.attach(to: flutterViewController)
    PaymentNotifications.shared.attach(to: flutterViewController)
    // The Flutter view takes no file drags, so a file dropped anywhere on it comes to the
    // window.
    self.registerForDraggedTypes([.fileURL])

    super.awakeFromNib()
  }
}

// A window takes a drag that no view under the pointer takes. AppKit sends these to the window
// itself, so implementing them here is enough.
extension MainFlutterWindow: NSDraggingDestination {
  private func droppedPaths(_ sender: NSDraggingInfo) -> [String] {
    let urls = sender.draggingPasteboard.readObjects(
      forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
    return (urls ?? []).map { $0.path }
  }

  func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
    guard DesktopFiles.shared.canTakeDrop, !droppedPaths(sender).isEmpty else { return [] }
    DesktopFiles.shared.dragEntered()
    return .copy
  }

  func draggingExited(_ sender: NSDraggingInfo?) {
    DesktopFiles.shared.dragExited()
  }

  // A drag that ends over the window without a drop gets no draggingExited.
  func draggingEnded(_ sender: NSDraggingInfo) {
    DesktopFiles.shared.dragExited()
  }

  func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
    let paths = droppedPaths(sender)
    guard DesktopFiles.shared.canTakeDrop, !paths.isEmpty else { return false }
    DesktopFiles.shared.open(paths)
    return true
  }
}
