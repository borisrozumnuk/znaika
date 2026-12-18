import Cocoa
import FlutterMacOS
import UserNotifications

@MainActor
final class RecordingMenuBar: NSObject, NSMenuDelegate, UNUserNotificationCenterDelegate {
  private var channel: FlutterMethodChannel?
  private var statusItem: NSStatusItem?
  private var items: [NSMenuItem] = []
  private var session = UUID().uuidString

  func register(messenger: FlutterBinaryMessenger) {
    UNUserNotificationCenter.current().delegate = self
    let channel = FlutterMethodChannel(name: "znaika/menuBar", binaryMessenger: messenger)
    self.channel = channel
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(nil) }
      switch call.method {
      case "show":
        guard let args = call.arguments as? [String: Any],
              let version = args["version"] as? Int,
              let dot = args["dot"] as? String,
              let tooltip = args["tooltip"] as? String,
              let rows = args["items"] as? [[String: Any]] else {
          return result(FlutterError(code: "args", message: "неверные параметры меню", details: nil))
        }
        self.items = rows.compactMap { row in
          guard let label = row["label"] as? String,
                let action = row["action"] as? String,
                let enabled = row["enabled"] as? Bool else { return nil }
          let item = NSMenuItem(title: label, action: #selector(self.selectItem(_:)), keyEquivalent: "")
          item.target = self
          item.isEnabled = enabled
          item.representedObject = ["action": action, "version": version]
          return item
        }
        self.show(dot: dot, tooltip: tooltip)
      case "tooltip":
        self.statusItem?.button?.toolTip = call.arguments as? String
      case "hide":
        if let item = self.statusItem {
          self.statusItem = nil
          self.items = []
          self.session = UUID().uuidString
          item.menu?.cancelTrackingWithoutAnimation()
          NSStatusBar.system.removeStatusItem(item)
        }
      case "requestPermission":
        // Первое включение запрашивает разрешение один раз, даже если значок уже скрыли.
        Task {
          let center = UNUserNotificationCenter.current()
          let settings = await center.notificationSettings()
          if settings.authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert])
          }
        }
      case "notify":
        guard let args = call.arguments as? [String: String],
              let title = args["title"], let body = args["body"] else {
          return result(FlutterError(code: "args", message: "нужны title и body", details: nil))
        }
        guard let item = self.statusItem else { return result(nil) }
        Task {
          let center = UNUserNotificationCenter.current()
          let status = await center.notificationSettings().authorizationStatus
          guard item === self.statusItem, status == .authorized || status == .provisional else { return }
          let content = UNMutableNotificationContent()
          content.title = title
          content.body = body
          let id = self.session + UUID().uuidString
          try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
        }
      default:
        return result(FlutterMethodNotImplemented)
      }
      result(nil)
    }
  }

  private func show(dot: String, tooltip: String) {
    if statusItem == nil {
      let menu = NSMenu()
      menu.autoenablesItems = false
      menu.delegate = self
      let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
      item.menu = menu
      statusItem = item
    }
    statusItem?.button?.toolTip = tooltip
    let color: NSColor = dot == "red" ? .systemRed : dot == "yellow" ? .systemYellow : .white
    // Пауза отличается от записи не только цветом, но и формой — двумя полосками:
    // красный и жёлтый различают не все.
    let paused = dot == "yellow"
    statusItem?.button?.image = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { rect in
      NSApp.applicationIconImage.draw(in: rect)
      let mark = NSBezierPath()
      if paused {
        mark.appendRect(NSRect(x: 12, y: 0.5, width: 3, height: 8))
        mark.appendRect(NSRect(x: 16, y: 0.5, width: 3, height: 8))
      } else {
        mark.appendOval(in: NSRect(x: 12, y: 1, width: 7, height: 7))
      }
      color.setFill()
      mark.fill()
      NSColor.black.setStroke()
      mark.stroke()
      return true
    }
  }

  // Пункты и номер меню фиксируются при открытии и не меняются до выбора.
  func menuNeedsUpdate(_ menu: NSMenu) {
    menu.items = items
  }

  @objc private func selectItem(_ sender: NSMenuItem) {
    guard let statusItem, sender.menu === statusItem.menu else { return }
    channel?.invokeMethod("select", arguments: sender.representedObject)
  }

  nonisolated func userNotificationCenter(
    _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    let id = notification.request.identifier
    Task { @MainActor in
      completionHandler(id.hasPrefix(session) ? [.banner, .list] : [])
    }
  }
}
