import 'dart:io';

import 'package:flutter/services.dart';

/// Действия с файлами через AppKit (канал `znaika/files` в MainFlutterWindow.swift).
abstract final class PlatformFiles {
  static const _channel = MethodChannel('znaika/files');

  /// Перемещает файл или папку в Корзину macOS.
  static Future<void> moveToTrash(FileSystemEntity entity) =>
      _channel.invokeMethod<void>('trash', {'path': entity.path});

  /// Показывает файл или папку в Finder.
  static Future<void> reveal(FileSystemEntity entity) => _channel.invokeMethod<void>('reveal', {'path': entity.path});

  /// Стандартная панель «Сохранить»; путь сохранённого файла или null, если отменили.
  static Future<String?> saveText({required String suggestedName, required String text}) =>
      _channel.invokeMethod<String>('saveText', {'name': suggestedName, 'text': text});

  /// Панель выбора папки (листом на окне); путь или null, если отменили.
  static Future<String?> chooseFolder({String? current}) =>
      _channel.invokeMethod<String>('chooseFolder', {'current': ?current});

  /// Панель «Сохранить» для копии готового файла [source] (например, звука встречи);
  /// путь копии или null, если отменили.
  static Future<String?> saveCopy({required String suggestedName, required File source}) =>
      _channel.invokeMethod<String>('saveCopy', {'name': suggestedName, 'source': source.path});
}
