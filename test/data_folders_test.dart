import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:znaika/data_folders.dart';

void main() {
  late Directory base;
  final log = <String>[];

  setUp(() async {
    base = await Directory.systemTemp.createTemp('data_folders_test');
    log.clear();
    addTearDown(() => base.delete(recursive: true));
  });

  Directory dir(String name) => Directory('${base.path}/$name');

  Future<void> fill(String name, Map<String, String> files) async {
    for (final e in files.entries) {
      final file = File('${base.path}/$name/${e.key}');
      await file.parent.create(recursive: true);
      await file.writeAsString(e.value);
    }
  }

  test('прежняя папка по идентификатору переименовывается в Znaika со всем содержимым', () async {
    await fill('local.experiments.znaika', {
      'settings.json': '{}',
      'recordings/2026-12-14T10-00-00/meeting.json': '{"title": "Планёрка"}',
      'models/model.onnx': 'веса',
    });
    final result = await migrateDataFolder(base, log: log.add);
    expect(result.path, dir('Znaika').path);
    expect(dir('local.experiments.znaika').existsSync(), isFalse);
    expect(File('${result.path}/recordings/2026-12-14T10-00-00/meeting.json').readAsStringSync(), contains('Планёрка'));
    expect(File('${result.path}/models/model.onnx').readAsStringSync(), 'веса');
    expect(log.single, startsWith('Перенесено:'));
  });

  test('папка MeetNotes переезжает сразу в Znaika', () async {
    await fill('local.experiments.meetnotes', {'settings.json': '{}'});
    final result = await migrateDataFolder(base);
    expect(File('${result.path}/settings.json').existsSync(), isTrue);
    expect(dir('local.experiments.meetnotes').existsSync(), isFalse);
  });

  test('Znaika уже с данными — прежняя папка не трогается', () async {
    await fill('Znaika', {'settings.json': 'новые'});
    await fill('local.experiments.znaika', {'settings.json': 'старые'});
    final result = await migrateDataFolder(base, log: log.add);
    expect(File('${result.path}/settings.json').readAsStringSync(), 'новые');
    expect(File('${dir('local.experiments.znaika').path}/settings.json').readAsStringSync(), 'старые');
    expect(log.single, startsWith('Не переношу'));
  });

  test('пустую Znaika (создала система) заменяет прежняя папка', () async {
    await dir('Znaika').create();
    await fill('local.experiments.znaika', {'settings.json': 'старые'});
    final result = await migrateDataFolder(base);
    expect(File('${result.path}/settings.json').readAsStringSync(), 'старые');
  });

  test('новый пользователь: прежних папок нет — Znaika, ничего не создаётся', () async {
    final result = await migrateDataFolder(base);
    expect(result.path, dir('Znaika').path);
    expect(base.listSync(), isEmpty);
  });

  test('переименовать не удалось — работаем в прежней папке, данные на месте', () async {
    await fill('local.experiments.znaika', {'settings.json': 'старые'});
    // На месте новой папки — файл: переименование папки на него невозможно.
    await File('${base.path}/Znaika').writeAsString('');
    final result = await migrateDataFolder(base, log: log.add);
    expect(result.path, dir('local.experiments.znaika').path);
    expect(File('${result.path}/settings.json').readAsStringSync(), 'старые');
    expect(log.single, startsWith('Не удалось перенести'));
  });

  test('база и журнал MeetNotes получают имена Znaika', () async {
    await fill('Znaika', {'meetnotes.sqlite': 'база', 'meetnotes.sqlite-wal': 'wal'});
    await migrateLegacyDatabase(dir('Znaika'));
    expect(File('${dir('Znaika').path}/znaika.sqlite').readAsStringSync(), 'база');
    expect(File('${dir('Znaika').path}/znaika.sqlite-wal').readAsStringSync(), 'wal');

    await fill('Logs/MeetNotes', {'meetnotes.log': 'журнал'});
    await migrateLegacyLogs(dir('Logs'));
    expect(File('${dir('Logs').path}/Znaika/znaika.log').readAsStringSync(), 'журнал');
  });
}
