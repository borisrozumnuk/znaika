import 'dart:io';

import 'package:flutter/foundation.dart';

import 'settings_file.dart';

/// «Показывать Znaika в строке меню» (Настройки → Основные); по умолчанию выключено.
/// Хранится в settings.json рядом с остальными настройками.
class MenuBarSetting extends ChangeNotifier {
  MenuBarSetting(this.settingsFile) {
    try {
      // Значок включён, пока его не выключили в настройках: и при новой установке,
      // и при обновлении с версии, где он был выключен по умолчанию.
      _enabled = readSettings(settingsFile)['showInMenuBar'] != false;
    } on FileSystemException {
      // Настройки недоступны — значок показываем, как по умолчанию.
    }
  }

  final File settingsFile;
  bool _enabled = true;

  bool get enabled => _enabled;

  void set(bool value) {
    if (value == _enabled) return;
    updateSetting(settingsFile, 'showInMenuBar', value);
    _enabled = value;
    notifyListeners();
  }
}
