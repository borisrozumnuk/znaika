import 'dart:io';

/// Имя папок данных, кэша и журнала: `~/Library/Application Support/Znaika`,
/// `~/Library/Caches/Znaika`, `~/Library/Logs/Znaika` — не по идентификатору приложения
/// (docs/adr/0018).
const dataFolderName = 'Znaika';

/// Прежние имена папок данных и кэша — по идентификатору приложения: до 2026-10-13
/// приложение называлось MeetNotes, до 1.1.1 папки назывались `local.experiments.znaika`.
const legacyDataFolderNames = ['local.experiments.znaika', 'local.experiments.meetnotes'];

/// Папка [dataFolderName] внутри системной папки [base] (Application Support или Caches).
/// Если её ещё нет, а есть прежняя ([legacyDataFolderNames]) — прежняя переименовывается:
/// мгновенно, без копирования гигабайт моделей. Новая папка уже с данными — прежняя не
/// трогается. Переименовать не удалось — работаем в прежней, чтобы не потерять данные.
/// [log] получает, что сделано.
Future<Directory> migrateDataFolder(Directory base, {void Function(String message)? log}) async {
  final target = Directory('${base.path}/$dataFolderName');
  for (final name in legacyDataFolderNames) {
    final old = Directory('${base.path}/$name');
    if (!await old.exists()) continue;
    if (await target.exists()) {
      // Пустую папку могла создать система — её заменяем.
      if (!await target.list().isEmpty) {
        log?.call('Не переношу ${old.path}: ${target.path} уже с данными');
        return target;
      }
      await target.delete();
    }
    try {
      await old.rename(target.path);
      log?.call('Перенесено: ${old.path} → ${target.path}');
      return target;
    } on FileSystemException catch (e) {
      log?.call('Не удалось перенести ${old.path} → ${target.path}: ${e.message}; работаю в прежней');
      return old;
    }
  }
  return target;
}

/// Журнал MeetNotes (`~/Library/Logs/MeetNotes/meetnotes.log`) → `~/Library/Logs/Znaika/znaika.log`.
Future<void> migrateLegacyLogs(Directory logs) async {
  final old = Directory('${logs.path}/MeetNotes');
  final target = Directory('${logs.path}/$dataFolderName');
  if (await old.exists() && !await target.exists()) await old.rename(target.path);
  final log = File('${target.path}/meetnotes.log');
  if (await log.exists() && !await File('${target.path}/znaika.log').exists()) {
    await log.rename('${target.path}/znaika.log');
  }
}

/// База MeetNotes `meetnotes.sqlite` (с `-wal`, `-shm`) → `znaika.sqlite` в папке данных.
Future<void> migrateLegacyDatabase(Directory data) async {
  for (final suffix in ['', '-wal', '-shm']) {
    final db = File('${data.path}/meetnotes.sqlite$suffix');
    if (await db.exists() && !await File('${data.path}/znaika.sqlite$suffix').exists()) {
      await db.rename('${data.path}/znaika.sqlite$suffix');
    }
  }
}
