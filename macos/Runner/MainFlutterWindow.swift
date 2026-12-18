import AVFoundation
import Cocoa
import FlutterMacOS
import UniformTypeIdentifiers

class MainFlutterWindow: NSWindow {
  private let player = MeetingAudioPlayer()
  private let recordingMenuBar = RecordingMenuBar()
  /// Идёт запись (сообщает Flutter): тогда закрытое окно только прячется.
  private var recording = false

  /// Закрытое окно прячется, а не закрывается, если Znaika нужна без окна: виден значок
  /// в строке меню или идёт запись. Закрытие окна завершило бы приложение, а вместе с ним
  /// и запись. При значке Znaika уходит и из Dock — остаётся только значок; без значка
  /// остаётся в Dock, щелчок по нему возвращает окно. Перехват — в close(), а не в
  /// делегате окна: делегата ставит macos_window_utils, а закрытие через Универсальный
  /// доступ идёт в close() мимо performClose.
  override func close() {
    guard keepsRunning else { return super.close() }
    orderOut(nil)
    if recordingMenuBar.isShown { NSApp.setActivationPolicy(.accessory) }
  }

  /// Znaika нужна и без окна: виден значок в строке меню или идёт запись.
  var keepsRunning: Bool { recordingMenuBar.isShown || recording }

  /// Главное окно, если оно есть.
  static var main: MainFlutterWindow? { NSApp.windows.lazy.compactMap { $0 as? MainFlutterWindow }.first }

  /// Показать спрятанное окно и вернуть Znaika в Dock.
  static func showMain() {
    guard let window = main else { return }
    NSApp.setActivationPolicy(.regular)
    window.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    // Меньше каркас окна не помещается (docs/spec/redesign.md, «Окно»).
    self.contentMinSize = NSSize(width: 760, height: 520)
    // Размер и место окна запоминаются. В первый раз — как на макетах: все колонки
    // видны (уже 1100 px расшифровка сворачивается, уже 900 — боковая панель).
    if !self.setFrameUsingName(MainFlutterWindow.frameName) {
      self.setDefaultFrame()
    }
    self.setFrameAutosaveName(MainFlutterWindow.frameName)

    RegisterGeneratedPlugins(registry: flutterViewController)
    registerFilesChannel(messenger: flutterViewController.engine.binaryMessenger)
    player.register(messenger: flutterViewController.engine.binaryMessenger)
    recordingMenuBar.register(messenger: flutterViewController.engine.binaryMessenger)
    // `znaika/system`:
    // - `physicalMemory` — объём памяти Mac в байтах (по нему выбирается рекомендованная
    //   модель для заметок);
    // - `showAbout` — стандартное окно «О приложении» с автором и ссылкой на LinkedIn;
    // - `fitHeight(height)` — высота окна под содержимое (экран первого запуска), если
    //   окно такой высоты помещается в рабочую область экрана; иначе размер не меняется.
    // - `microphoneAccess` — разрешён ли микрофон: "granted", "denied" (запрещён или
    //   ограничен) или "notDetermined" (ещё не спрашивали). Сам доступ не запрашивает.
    // - `recording(bool)` — идёт ли запись: тогда закрытие окна её не прерывает;
    // - `confirmQuit` — спросить, остановить ли запись и завершить Znaika; true — да.
    // - `contextMenu(items, x, y)` — системное контекстное меню в точке окна (x, y — точки
    //   Flutter от левого верхнего угла). items — [{label, enabled}] или {separator: true};
    //   возвращает номер выбранного пункта или nil, если меню закрыли.
    FlutterMethodChannel(name: "znaika/system", binaryMessenger: flutterViewController.engine.binaryMessenger)
      .setMethodCallHandler { [weak self] call, result in
        switch call.method {
        case "physicalMemory":
          result(Int(ProcessInfo.processInfo.physicalMemory))
        case "showAbout":
          MainFlutterWindow.showAbout()
          result(nil)
        case "microphoneAccess":
          switch AVCaptureDevice.authorizationStatus(for: .audio) {
          case .authorized: result("granted")
          case .notDetermined: result("notDetermined")
          default: result("denied")
          }
        case "recording":
          self?.recording = call.arguments as? Bool ?? false
          result(nil)
        case "confirmQuit":
          result(MainFlutterWindow.confirmQuit())
        case "contextMenu":
          guard let self, let args = call.arguments as? [String: Any] else {
            result(nil)
            return
          }
          result(self.showContextMenu(args))
        case "fitHeight":
          guard let self, let height = (call.arguments as? [String: Any])?["height"] as? Double else {
            result(false)
            return
          }
          result(self.fitHeight(CGFloat(height)))
        default:
          result(FlutterMethodNotImplemented)
        }
      }

    super.awakeFromNib()
  }

  /// Окно «О приложении»: название, версия и копирайт — из Info.plist, ниже — автор.
  private static func showAbout() {
    let center = NSMutableParagraphStyle()
    center.alignment = .center
    let base: [NSAttributedString.Key: Any] = [
      .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize),
      .foregroundColor: NSColor.labelColor,
      .paragraphStyle: center,
    ]
    let credits = NSMutableAttributedString(string: "Автор: Boris Rozumniuk\n", attributes: base)
    var link = base
    link[.link] = URL(string: "https://www.linkedin.com/in/rozumnyuk/")!
    credits.append(NSAttributedString(string: "linkedin.com/in/rozumnyuk", attributes: link))
    NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
    NSApp.activate(ignoringOtherApps: true)
  }

  /// Выход во время записи: окно может быть спрятано, поэтому вопрос — отдельным окном.
  private static func confirmQuit() -> Bool {
    NSApp.activate(ignoringOtherApps: true)
    let alert = NSAlert()
    alert.messageText = "Идёт запись встречи"
    alert.informativeText = "Остановить запись и завершить Znaika? Записанное сохранится, а заметки допишутся при следующем запуске."
    alert.addButton(withTitle: "Остановить и завершить")
    alert.addButton(withTitle: "Отмена")
    return alert.runModal() == .alertFirstButtonReturn
  }

  private static let frameName = "ZnaikaMainWindow"

  /// 1200×760 по центру экрана, но не больше его рабочей области.
  private func setDefaultFrame() {
    guard let visible = (screen ?? NSScreen.main)?.visibleFrame else { return }
    let size = NSSize(width: min(1200, visible.width), height: min(760, visible.height))
    let origin = NSPoint(x: visible.midX - size.width / 2, y: visible.midY - size.height / 2)
    setFrame(NSRect(origin: origin, size: size), display: true)
  }

  /// Высота окна под содержимое: верхний край остаётся на месте, окно целиком
  /// в рабочей области экрана (без строки меню и Dock). Не помещается — false.
  private func fitHeight(_ height: CGFloat) -> Bool {
    guard let visible = (screen ?? NSScreen.main)?.visibleFrame else { return false }
    // Содержимое Flutter занимает всё окно, включая прозрачный заголовок.
    let target = max(height.rounded(.up), minSize.height)
    if target > visible.height { return false }
    var frame = self.frame
    frame.origin.y = frame.maxY - target
    frame.size.height = target
    if frame.minY < visible.minY { frame.origin.y = visible.minY }
    if frame.maxY > visible.maxY { frame.origin.y = visible.maxY - target }
    setFrame(frame, display: true, animate: false)
    return true
  }

  /// Контекстное меню: пункты из Flutter, ответ — номер выбранного. popUp возвращается,
  /// когда меню закрыто, поэтому выбор известен сразу.
  private func showContextMenu(_ args: [String: Any]) -> Int? {
    guard let view = contentViewController?.view,
          let items = args["items"] as? [[String: Any]],
          let x = args["x"] as? Double, let y = args["y"] as? Double
    else { return nil }
    let menu = NSMenu()
    menu.autoenablesItems = false
    let picker = ContextMenuPicker()
    for (index, item) in items.enumerated() {
      if item["separator"] as? Bool == true {
        menu.addItem(.separator())
        continue
      }
      let menuItem = NSMenuItem(
        title: item["label"] as? String ?? "",
        action: #selector(ContextMenuPicker.pick(_:)),
        keyEquivalent: ""
      )
      menuItem.target = picker
      menuItem.tag = index
      menuItem.isEnabled = item["enabled"] as? Bool ?? true
      menu.addItem(menuItem)
    }
    let point = NSPoint(x: x, y: view.isFlipped ? y : view.bounds.height - y)
    menu.popUp(positioning: nil, at: point, in: view)
    return picker.picked
  }

  /// Канал `znaika/files`: действия с файлами, которые в macOS делаются через AppKit.
  /// - `trash(path)` — переместить в Корзину (встречу можно вернуть, как в Finder);
  /// - `saveCopy(name, source)` — то же для копии готового файла (звук встречи);
  /// - `saveText(name, text)` — стандартная панель «Сохранить» листом на окне;
  ///   возвращает путь сохранённого файла или nil, если пользователь отменил;
  /// - `chooseFolder(current)` — панель «Открыть» для выбора папки (можно создать новую);
  ///   возвращает путь или nil, если отменили.
  /// - `reveal(path)` — показать файл или папку в Finder.
  private func registerFilesChannel(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "znaika/files", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "reveal":
        guard let path = args["path"] as? String else {
          result(FlutterError(code: "args", message: "нужен path", details: nil))
          return
        }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
        result(nil)
      case "trash":
        guard let path = args["path"] as? String else {
          result(FlutterError(code: "args", message: "нужен path", details: nil))
          return
        }
        do {
          try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
          result(nil)
        } catch {
          result(FlutterError(code: "trash", message: error.localizedDescription, details: nil))
        }
      case "saveText":
        guard let self, let name = args["name"] as? String, let text = args["text"] as? String else {
          result(FlutterError(code: "args", message: "нужны name и text", details: nil))
          return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.canCreateDirectories = true
        if let markdown = UTType(filenameExtension: "md") {
          panel.allowedContentTypes = [markdown]
        }
        panel.beginSheetModal(for: self) { response in
          guard response == .OK, let url = panel.url else {
            result(nil)
            return
          }
          do {
            try text.write(to: url, atomically: true, encoding: .utf8)
            result(url.path)
          } catch {
            result(FlutterError(code: "save", message: error.localizedDescription, details: nil))
          }
        }
      case "chooseFolder":
        guard let self else { return result(nil) }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Выбрать"
        if let current = args["current"] as? String {
          panel.directoryURL = URL(fileURLWithPath: current, isDirectory: true)
        }
        panel.beginSheetModal(for: self) { response in
          result(response == .OK ? panel.url?.path : nil)
        }
      case "saveCopy":
        guard let self, let name = args["name"] as? String, let source = args["source"] as? String else {
          result(FlutterError(code: "args", message: "нужны name и source", details: nil))
          return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        panel.canCreateDirectories = true
        if let type = UTType(filenameExtension: (name as NSString).pathExtension) {
          panel.allowedContentTypes = [type]
        }
        panel.beginSheetModal(for: self) { response in
          guard response == .OK, let url = panel.url else {
            result(nil)
            return
          }
          do {
            // Панель уже спросила про замену существующего файла.
            if FileManager.default.fileExists(atPath: url.path) {
              try FileManager.default.removeItem(at: url)
            }
            try FileManager.default.copyItem(at: URL(fileURLWithPath: source), to: url)
            result(url.path)
          } catch {
            result(FlutterError(code: "save", message: error.localizedDescription, details: nil))
          }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }
}

/// Канал `znaika/player`: прослушивание сжатого звука встречи (audio.m4a) через AVAudioPlayer.
/// Один плеер на окно — открытие другой встречи заменяет прежний.
/// - `open(path)` → длительность в секундах; `close`;
/// - `play`, `pause`, `seek(seconds)`, `rate(rate)` (0,5–2×);
/// - `state` → `{position, duration, playing}` — Dart опрашивает, пока идёт воспроизведение;
/// - `waveform(path, bars)` → громкость по [bars] равным отрезкам записи (RMS, 0…1 от самого
///   громкого) для дорожки-«волны»; считается в фоне, декодирует AAC сам macOS.
final class MeetingAudioPlayer {
  private var player: AVAudioPlayer?

  func register(messenger: FlutterBinaryMessenger) {
    FlutterMethodChannel(name: "znaika/player", binaryMessenger: messenger).setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(nil) }
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "open":
        guard let path = args["path"] as? String else {
          return result(FlutterError(code: "args", message: "нужен path", details: nil))
        }
        self.player?.stop()
        do {
          let player = try AVAudioPlayer(contentsOf: URL(fileURLWithPath: path))
          player.enableRate = true
          player.prepareToPlay()
          self.player = player
          result(player.duration)
        } catch {
          self.player = nil
          result(FlutterError(code: "open", message: error.localizedDescription, details: nil))
        }
      case "close":
        self.player?.stop()
        self.player = nil
        result(nil)
      case "play":
        result(self.player?.play() ?? false)
      case "pause":
        self.player?.pause()
        result(nil)
      case "seek":
        if let player = self.player, let seconds = args["seconds"] as? Double {
          player.currentTime = max(0, min(seconds, player.duration))
        }
        result(nil)
      case "rate":
        if let rate = args["rate"] as? Double { self.player?.rate = Float(max(0.5, min(rate, 2))) }
        result(nil)
      case "waveform":
        guard let path = args["path"] as? String, let bars = args["bars"] as? Int, bars > 0 else {
          return result(FlutterError(code: "args", message: "нужны path и bars", details: nil))
        }
        DispatchQueue.global(qos: .userInitiated).async {
          let levels = Self.waveform(URL(fileURLWithPath: path), bars: bars)
          DispatchQueue.main.async { result(levels) }
        }
      case "state":
        guard let player = self.player else { return result(nil) }
        result(["position": player.currentTime, "duration": player.duration, "playing": player.isPlaying])
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// RMS громкости по [bars] отрезкам, нормированная к самому громкому; nil — не прочитать.
  private static func waveform(_ url: URL, bars: Int) -> [Double]? {
    guard let file = try? AVAudioFile(forReading: url), file.length > 0,
          let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1 << 16)
    else { return nil }
    let total = file.length
    var sums = [Double](repeating: 0, count: bars)
    var counts = [Int](repeating: 0, count: bars)
    var frame: Int64 = 0
    while file.framePosition < total {
      guard (try? file.read(into: buffer)) != nil, buffer.frameLength > 0,
            let samples = buffer.floatChannelData?[0] else { break }
      for i in 0..<Int(buffer.frameLength) {
        let bar = min(bars - 1, Int((frame + Int64(i)) * Int64(bars) / total))
        let x = Double(samples[i])
        sums[bar] += x * x
        counts[bar] += 1
      }
      frame += Int64(buffer.frameLength)
    }
    let rms = zip(sums, counts).map { $1 > 0 ? ($0 / Double($1)).squareRoot() : 0 }
    let peak = rms.max() ?? 0
    return peak > 0 ? rms.map { $0 / peak } : rms
  }
}

/// Цель пунктов контекстного меню: запоминает, какой выбрали.
private final class ContextMenuPicker: NSObject {
  var picked: Int?

  @objc func pick(_ sender: NSMenuItem) {
    picked = sender.tag
  }
}
