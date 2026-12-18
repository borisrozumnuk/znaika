import 'dart:io';

import 'package:flutter/foundation.dart';

/// Журнал приложения: ~/Library/Logs/Znaika/znaika.log (его видно в «Консоли»).
/// У приложения, открытого из Finder, stderr никуда не попадает — ошибки модели
/// и этапы заметок нужны для разбора проблем пользователя.
///
/// Под `flutter test` (он задаёт FLUTTER_TEST) журнал не пишется: тестовые встречи
/// во временных папках засоряли настоящий журнал и вытесняли ошибки пользователя.
/// Тест, которому нужен файл журнала, задаёт его через [logFileOverride].
File? get _logFile {
  if (logFileOverride != null) return logFileOverride;
  if (Platform.environment.containsKey('FLUTTER_TEST')) return null;
  return File('${Platform.environment['HOME']}/Library/Logs/Znaika/znaika.log');
}

/// Файл журнала вместо обычного — только для тестов.
@visibleForTesting
File? logFileOverride;

void logLine(String message) {
  final line = '${DateTime.now().toIso8601String()} $message';
  stderr.writeln(line);
  final file = _logFile;
  if (file == null) return;
  try {
    file.parent.createSync(recursive: true);
    // Больше 5 МБ — начинаем заново: журнал нужен для свежих проблем.
    final tooBig = file.existsSync() && file.lengthSync() > 5 << 20;
    file.writeAsStringSync('$line\n', mode: tooBig ? FileMode.write : FileMode.append);
  } catch (_) {}
}
