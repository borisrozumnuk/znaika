import 'dart:convert';
import 'dart:io';

/// Общие настройки из settings.json; нет файла или он испорчен — пусто.
Map<String, Object?> readSettings(File file) {
  try {
    if (jsonDecode(file.readAsStringSync()) case Map<String, Object?> settings) return settings;
  } on PathNotFoundException {
    // Первая настройка.
  } on FormatException {
    // Испорченный файл заменим при следующем сохранении.
  }
  return {};
}

/// Сохраняет одну настройку ([value] null — убирает её), не трогая остальные. Пишет
/// во временный файл и переименовывает: оборванная запись не испортит settings.json.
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
