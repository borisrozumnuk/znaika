import 'dart:io';

import 'package:flutter/foundation.dart';

import 'settings_file.dart';

class MenuBarSetting extends ChangeNotifier {
  MenuBarSetting(this.settingsFile) {
    try {
      _enabled = readSettings(settingsFile)['showInMenuBar'] == true;
    } on FileSystemException {
      // если настройки недоступны, иконку не показываем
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
