import Cocoa
import FlutterMacOS
#if canImport(ServiceManagement)
import ServiceManagement
#endif

@main
class AppDelegate: FlutterAppDelegate {
  var statusItem: NSStatusItem?
  var windowChannel: FlutterMethodChannel?
  var closeToTray: Bool = true
  var isQuitting: Bool = false

  private var statusMenuItem: NSMenuItem?
  private var toggleConnectMenuItem: NSMenuItem?
  private var modeRuleItem: NSMenuItem?
  private var modeGlobalItem: NSMenuItem?
  private var modeDirectItem: NSMenuItem?

  override func applicationDidFinishLaunching(_ notification: Notification) {
    super.applicationDidFinishLaunching(notification)
    setupMenuBarStatusItem()
  }

  private func setupMenuBarStatusItem() {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    if let btn = item.button {
      if #available(macOS 11.0, *),
         let img = NSImage(systemSymbolName: "shield.lefthalf.filled", accessibilityDescription: "Tianhe Network") {
        img.isTemplate = true
        btn.image = img
      } else {
        btn.title = "TH"
      }
      btn.toolTip = "天河網絡 (Tianhe Network)"
    }

    let menu = NSMenu()

    let statusRow = NSMenuItem(title: "未連線 · 待命中", action: nil, keyEquivalent: "")
    statusRow.isEnabled = false
    menu.addItem(statusRow)
    statusMenuItem = statusRow

    menu.addItem(NSMenuItem.separator())

    let toggleRow = NSMenuItem(title: "一鍵加速 / 斷開", action: #selector(onTrayToggleConnection), keyEquivalent: "")
    toggleRow.target = self
    menu.addItem(toggleRow)
    toggleConnectMenuItem = toggleRow

    let modeParent = NSMenuItem(title: "分流模式", action: nil, keyEquivalent: "")
    let modeSub = NSMenu()
    let rItem = NSMenuItem(title: "規則分流 (Rule)", action: #selector(onTraySelectRule), keyEquivalent: "")
    rItem.target = self
    rItem.state = .on
    let gItem = NSMenuItem(title: "全域代理 (Global)", action: #selector(onTraySelectGlobal), keyEquivalent: "")
    gItem.target = self
    let dItem = NSMenuItem(title: "直連模式 (Direct)", action: #selector(onTraySelectDirect), keyEquivalent: "")
    dItem.target = self
    modeSub.addItem(rItem)
    modeSub.addItem(gItem)
    modeSub.addItem(dItem)
    modeParent.submenu = modeSub
    menu.addItem(modeParent)
    modeRuleItem = rItem
    modeGlobalItem = gItem
    modeDirectItem = dItem

    menu.addItem(NSMenuItem.separator())

    let showItem = NSMenuItem(title: "顯示主視窗", action: #selector(onTrayShowWindow), keyEquivalent: "")
    showItem.target = self
    menu.addItem(showItem)

    let quitItem = NSMenuItem(title: "完全退出天河網絡", action: #selector(onTrayQuit), keyEquivalent: "q")
    quitItem.target = self
    menu.addItem(quitItem)

    item.menu = menu
    statusItem = item
  }

  func updateTrayState(connected: Bool, nodeName: String, mode: String) {
    let label = connected
      ? (nodeName.isEmpty ? "已連線" : "已連線 · \(nodeName)")
      : "未連線 · 待命中"
    statusMenuItem?.title = label
    toggleConnectMenuItem?.title = connected ? "斷開安全加速" : "立即一鍵加速"
    let lower = mode.lowercased()
    modeRuleItem?.state = (lower == "rule" || lower == "tun") ? .on : .off
    modeGlobalItem?.state = lower == "global" ? .on : .off
    modeDirectItem?.state = lower == "direct" ? .on : .off
  }

  func setLaunchAtLogin(_ enable: Bool) -> Bool {
    if #available(macOS 13.0, *) {
      do {
        if enable {
          try SMAppService.mainApp.register()
        } else {
          try SMAppService.mainApp.unregister()
        }
        return true
      } catch {
        return false
      }
    }
    return false
  }

  func showMainWindow() {
    if let win = mainFlutterWindow ?? NSApp.windows.first {
      win.makeKeyAndOrderFront(nil)
    }
    NSApp.activate(ignoringOtherApps: true)
  }

  @objc private func onTrayToggleConnection() {
    windowChannel?.invokeMethod("onTrayToggleConnection", arguments: nil)
  }

  @objc private func onTraySelectRule() {
    windowChannel?.invokeMethod("onTrayChangeMode", arguments: "rule")
  }

  @objc private func onTraySelectGlobal() {
    windowChannel?.invokeMethod("onTrayChangeMode", arguments: "global")
  }

  @objc private func onTraySelectDirect() {
    windowChannel?.invokeMethod("onTrayChangeMode", arguments: "direct")
  }

  @objc private func onTrayShowWindow() {
    showMainWindow()
  }

  @objc private func onTrayQuit() {
    isQuitting = true
    NSApp.terminate(nil)
  }

  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag {
      showMainWindow()
    }
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  override func applicationWillTerminate(_ notification: Notification) {
    // Fail-safe cleanup: Reset system proxy and terminate engine
    let proxyResetScript = """
    for service in $(networksetup -listallnetworkservices | tail -n +2); do
      networksetup -setsocksfirewallproxystate "$service" off 2>/dev/null || true
      networksetup -setwebproxystate "$service" off 2>/dev/null || true
      networksetup -setsecurewebproxystate "$service" off 2>/dev/null || true
    done
    killall -9 tianhe_engine 2>/dev/null || true
    """
    let task = Process()
    task.launchPath = "/bin/sh"
    task.arguments = ["-c", proxyResetScript]
    try? task.run()
    task.waitUntilExit()
  }
}
