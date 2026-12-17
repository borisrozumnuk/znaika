import 'dart:convert';
import 'dart:io';

Map<String, Object?> readSettings(File file) {
  try {
    if (jsonDecode(file.readAsStringSync()) case Map<String, Object?> settings) return settings;
  } on PathNotFoundException {
    // первая настройка
  } on FormatException {
    // поврежденный файл заменим при следующем сохранении
  }
  return {};
}

void updateSetting(File file, String key, Object? value) {
  final settings = readSettings(file);
  value == null ? settings.remove(key) : settings[key] = value;
  file.parent.createSync(recursive: true);
  final pending = File('${file.path}.$pid.tmp');
  try {
    pending.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(settings), flush: true);
    pending.renameSync(file.path);
  } on FileSystemException {
    if (pending.existsSync()) pending.deleteSync();
    rethrow;
  }
}
