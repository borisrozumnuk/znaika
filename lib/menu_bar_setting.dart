import 'dart:io';

import 'package:flutter/foundation.dart';

import 'settings_file.dart';

/// «Показывать Znaika в строке меню» (Настройки → Основные); по умолчанию выключено.
/// Хранится в settings.json рядом с остальными настройками.
class MenuBarSetting extends ChangeNotifier {
  MenuBarSetting(this.settingsFile) {
    try {
      _enabled = readSettings(settingsFile)['showInMenuBar'] == true;
    } on FileSystemException {
      // Настройки недоступны — значок не показываем.
    }
  }

  final File settingsFile;
  bool _enabled = false;

  bool get enabled => _enabled;

  void set(bool value) {
    if (value == _enabled) return;
    updateSetting(settingsFile, 'showInMenuBar', value);
    _enabled = value;
    notifyListeners();
  }
}
