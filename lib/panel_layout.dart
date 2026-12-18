import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// Свёрнутость панелей окна (docs/spec/redesign.md, «Окно»). Ширина у панелей постоянная:
/// боковая — либо с подписями, либо полоса иконок; колонка списка не меняется; расшифровка —
/// либо панель, либо свёрнутая полоска. Запоминается между запусками: ключ `panels` в settings.json.
class PanelLayout extends ChangeNotifier {
  PanelLayout(this.settingsFile) {
    try {
      if (jsonDecode(settingsFile.readAsStringSync()) case {'panels': final Map<String, Object?> p}) {
        _sidebarRail = p['sidebarRail'] == true;
        _transcriptClosed = p['transcriptClosed'] == true;
      }
    } catch (_) {
      // Нет файла или он испорчен — панели по умолчанию.
    }
  }

  final File settingsFile;

  /// Боковая панель с подписями — ровно под самую длинную строку («Заметки и чат · на этом Mac»
  /// переносится, а не растягивает панель).
  static const sidebarWidth = 200.0;

  /// Боковая панель в виде полосы иконок: шире кнопок окна (последняя кончается около 74).
  static const railWidth = 84.0;

  /// Колонка списка. В узком окне — не уже [listMin]: основной области остаётся [mainMin].
  static const listWidth = 280.0;
  static const listMin = 240.0;

  /// Расшифровка развёрнутой панелью.
  static const transcriptWidth = 340.0;

  /// Основной области — не меньше: в узком окне колонка списка уступает ей место.
  static const mainMin = 400.0;

  /// Свёрнутая расшифровка — узкая полоска с подписью.
  static const stripWidth = 28.0;

  /// Уже — боковая панель сама сужается до иконок, расшифровка сама сворачивается.
  static const railBelow = 900.0;
  static const stripBelow = 1100.0;

  bool _sidebarRail = false;
  bool _transcriptClosed = false;

  /// Выбор пользователя; в узком окне панели сворачиваются и без него.
  bool get sidebarRail => _sidebarRail;
  bool get transcriptClosed => _transcriptClosed;

  void setSidebarRail(bool rail) {
    if (rail == _sidebarRail) return;
    _sidebarRail = rail;
    notifyListeners();
  }

  void setTranscriptClosed(bool closed) {
    if (closed == _transcriptClosed) return;
    _transcriptClosed = closed;
    notifyListeners();
  }

  /// Записать в settings.json — в конце перетаскивания, а не на каждый сдвиг мыши.
  void save() {
    Map<String, Object?> settings = {};
    if (settingsFile.existsSync()) {
      try {
        if (jsonDecode(settingsFile.readAsStringSync()) case Map<String, Object?> data) settings = data;
      } on FormatException {
        // Испорченный файл заменяем только своим ключом — как и остальные настройки.
      }
    }
    settings['panels'] = {'sidebarRail': _sidebarRail, 'transcriptClosed': _transcriptClosed};
    try {
      settingsFile.parent.createSync(recursive: true);
      settingsFile.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(settings));
    } on FileSystemException {
      // Не записалось — в этот раз панели просто не запомнятся.
    }
  }
}
