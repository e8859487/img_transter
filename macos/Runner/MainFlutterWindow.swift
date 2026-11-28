import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = NSRect(x: 0, y: 0, width: 900, height: 760)
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    self.center()
    self.title = "照片檔案搬移工具"
    self.minSize = NSSize(width: 600, height: 480)

    RegisterGeneratedPlugins(registry: flutterViewController)
    registerTrashChannel(messenger: flutterViewController.engine.binaryMessenger)

    super.awakeFromNib()
  }
}

/// 移到垃圾桶：Dart 端見 lib/trash.dart。用 NSFileManager.trashItem，可到垃圾桶還原。
private func registerTrashChannel(messenger: FlutterBinaryMessenger) {
  let channel = FlutterMethodChannel(name: "img_transfer/trash", binaryMessenger: messenger)
  channel.setMethodCallHandler { call, result in
    guard call.method == "trashItem" else {
      result(FlutterMethodNotImplemented)
      return
    }
    guard let args = call.arguments as? [String: Any], let path = args["path"] as? String else {
      result(FlutterError(code: "bad_args", message: "缺少 path", details: nil))
      return
    }
    do {
      try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
      result(nil)
    } catch {
      result(FlutterError(code: "trash_failed", message: error.localizedDescription, details: path))
    }
  }
}
