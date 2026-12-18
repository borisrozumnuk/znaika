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
              let state = args["state"] as? String,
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
        self.show(state: state, tooltip: tooltip)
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

  /// Показан ли значок: тогда закрытое окно только прячется (MainFlutterWindow).
  var isShown: Bool { statusItem != nil }

  private func show(state: String, tooltip: String) {
    if statusItem == nil {
      let menu = NSMenu()
      menu.autoenablesItems = false
      menu.delegate = self
      let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
      // Место, куда значок перетащили с ⌘, сохраняется между запусками.
      item.autosaveName = "ZnaikaRecording"
      item.isVisible = true
      item.menu = menu
      statusItem = item
    }
    statusItem?.button?.toolTip = tooltip
    statusItem?.button?.image = RecordingMenuBar.icon(state: state)
  }

  /// Знак Znaika, как на иконке приложения: волна и справа строки текста. Справа же
  /// состояние: идёт запись — вместо строк круг, пауза — две полоски. Картинка шаблонная:
  /// macOS сама красит её под строку меню, как значки системы.
  static func icon(state: String) -> NSImage {
    let image = NSImage(size: NSSize(width: 21, height: 16), flipped: false) { _ in
      NSColor.black.setFill()
      // Волна: высоты столбиков — как на иконке приложения.
      for (i, height) in [5.0, 13, 8, 15, 7].enumerated() {
        let bar = NSRect(x: 0.5 + Double(i) * 2.6, y: (16 - height) / 2, width: 1.6, height: height)
        NSBezierPath(roundedRect: bar, xRadius: 0.8, yRadius: 0.8).fill()
      }
      switch state {
      case "recording":
        NSBezierPath(ovalIn: NSRect(x: 14.5, y: 4.75, width: 6.5, height: 6.5)).fill()
      case "paused":
        // Короче и шире столбиков волны, чтобы не сливаться с ней.
        for x in [15.0, 18.6] {
          NSBezierPath(roundedRect: NSRect(x: x, y: 4.75, width: 2.4, height: 6.5), xRadius: 0.5, yRadius: 0.5).fill()
        }
      default:
        for (y, width) in [(11.0, 5.5), (7.25, 4.0), (3.5, 5.5)] {
          NSBezierPath(roundedRect: NSRect(x: 15, y: y, width: width, height: 1.5), xRadius: 0.75, yRadius: 0.75).fill()
        }
      }
      return true
    }
    image.isTemplate = true
    image.accessibilityDescription = "Znaika"
    return image
  }

  // Пункты и номер меню фиксируются при открытии и не меняются до выбора.
  // Под командами записи — окно и выход: без них при спрятанном окне Znaika не открыть
  // и не завершить (её нет в Dock).
  func menuNeedsUpdate(_ menu: NSMenu) {
    let open = NSMenuItem(title: "Открыть Znaika", action: #selector(openWindow), keyEquivalent: "")
    open.target = self
    let quit = NSMenuItem(title: "Завершить Znaika", action: #selector(quitApp), keyEquivalent: "")
    quit.target = self
    menu.items = items + [.separator(), open, .separator(), quit]
  }

  @objc private func openWindow() {
    MainFlutterWindow.showMain()
  }

  // Выход идёт через Flutter: во время записи он спросит, остановить ли её (lib/main.dart).
  @objc private func quitApp() {
    NSApp.terminate(nil)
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
