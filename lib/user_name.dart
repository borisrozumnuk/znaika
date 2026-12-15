import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// Сколько символов может быть в имени пользователя.
const maxUserNameLength = 40;

/// «Ваше имя» из настроек: с ним модели и подсказки имён понимают, когда в разговоре
/// обращаются к «Я». В файлах и на экране реплики пользователя по-прежнему подписаны «Я».
/// Ключ `userName` в settings.json; пустое — не задано.
class UserName extends ChangeNotifier {
  UserName(this.settingsFile) {
    try {
      if (jsonDecode(settingsFile.readAsStringSync()) case {'userName': final String name}) _name = clean(name);
    } catch (_) {
      // Нет файла или он испорчен — имя не задано.
    }
  }

  final File settingsFile;
  String? _name;

  /// Имя или null, если не задано.
  String? get name => _name;

  /// Одна строка без лишних пробелов, не длиннее [maxUserNameLength]; пустое — null.
  static String? clean(String name) {
    final text = name.replaceAll(RegExp(r'\s+'), ' ').trim();
    if (text.isEmpty) return null;
    return text.length > maxUserNameLength ? text.substring(0, maxUserNameLength).trim() : text;
  }

  void set(String name) {
    final value = clean(name);
    if (value == _name) return;
    Map<String, Object?> settings = {};
    if (settingsFile.existsSync()) {
      try {
        if (jsonDecode(settingsFile.readAsStringSync()) case Map<String, Object?> data) settings = data;
      } on FormatException {
        // Испорченный файл заменяем только своим ключом — как и остальные настройки.
      }
    }
    value == null ? settings.remove('userName') : settings['userName'] = value;
    settingsFile.parent.createSync(recursive: true);
    settingsFile.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(settings));
    _name = value;
    notifyListeners();
  }
}
