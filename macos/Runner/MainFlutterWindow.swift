import Cocoa
import FlutterMacOS

class MainFlutterWindow: NSWindow, NSWindowDelegate {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    // 強制啟用 macOS 深色外觀 (Dark Aqua)
    self.appearance = NSAppearance(named: .darkAqua)

    // 設定沉浸式透明標題列與科技深色背景
    self.titlebarAppearsTransparent = true
    self.titleVisibility = .hidden
    self.styleMask.insert(.fullSizeContentView)
    self.backgroundColor = NSColor(red: 0.04, green: 0.06, blue: 0.11, alpha: 1.0)

    // 鎖定初始視窗尺寸為 1200 x 780 並置中，設定最小邊界 1120 x 740
    self.setContentSize(NSSize(width: 1200, height: 780))
    self.minSize = NSSize(width: 1120, height: 740)
    self.center()
    self.delegate = self

    RegisterGeneratedPlugins(registry: flutterViewController)

    let windowChannel = FlutterMethodChannel(
      name: "tianhe/window",
      binaryMessenger: flutterViewController.engine.binaryMessenger
    )
    if let appDelegate = NSApp.delegate as? AppDelegate {
      appDelegate.windowChannel = windowChannel
    }

    windowChannel.setMethodCallHandler { [weak self] (call, result) in
      let appDelegate = NSApp.delegate as? AppDelegate
      switch call.method {
      case "setWindowTitle":
        if let title = call.arguments as? String {
          self?.title = title
        }
        result(nil)
      case "showWindow":
        appDelegate?.showMainWindow()
        result(nil)
      case "setCloseToTray":
        if let enabled = call.arguments as? Bool {
          appDelegate?.closeToTray = enabled
        }
        result(nil)
      case "updateTrayState":
        if let args = call.arguments as? [String: Any] {
          let connected = args["connected"] as? Bool ?? false
          let nodeName = args["nodeName"] as? String ?? ""
          let mode = args["mode"] as? String ?? "rule"
          appDelegate?.updateTrayState(connected: connected, nodeName: nodeName, mode: mode)
        }
        result(nil)
      case "setLaunchAtLogin":
        if let enabled = call.arguments as? Bool {
          let ok = appDelegate?.setLaunchAtLogin(enabled) ?? false
          result(ok)
        } else {
          result(false)
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }

    super.awakeFromNib()
  }

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    if let appDelegate = NSApp.delegate as? AppDelegate {
      if appDelegate.closeToTray && !appDelegate.isQuitting {
        sender.orderOut(nil)
        return false
      }
    }
    return true
  }
}
