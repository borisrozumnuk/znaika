import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:znaika/auto_export.dart';
import 'package:znaika/database.dart';
import 'package:znaika/meetings.dart';

void main() {
  late Directory root;
  late Directory folder;
  late MeetingStore store;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('auto_export_test');
    folder = Directory('${root.path}/Obsidian/Встречи');
    final db = AppDatabase(NativeDatabase.memory());
    store = MeetingStore(Directory('${root.path}/recordings'), db);
    addTearDown(() async {
      await db.close();
      await root.delete(recursive: true);
    });
  });

  Future<Meeting> meeting(String title, {DateTime? at}) async {
    final dir = await store.create(at ?? DateTime(2026, 12, 14, 10, 0));
    await File('${dir.path}/system.wav').writeAsString('x');
    await store.finish(dir, title: title);
    return (await store.list()).firstWhere((m) => m.dir.path == dir.path);
  }

  List<String> files() => [for (final f in folder.listSync()) f.uri.pathSegments.last]..sort();

  test('файл «дата Название.md» в выбранной папке, путь — в meeting.json', () async {
    final m = await meeting('Планёрка');
    final file = await exportMeeting(m, '# Планёрка\n', store, folder);
    expect(files(), ['2026-12-14 Планёрка.md']);
    expect(await file.readAsString(), '# Планёрка\n');
    expect(await m.exportedFile(), file.path);
  });

  test('переименование — новый файл, прежний свой удаляется; повтор — тот же файл', () async {
    final m = await meeting('Новая встреча');
    await exportMeeting(m, 'v1', store, folder);
    await store.rename(m, 'Релиз 2.4');
    final renamed = (await store.list()).single;
    await exportMeeting(renamed, 'v2', store, folder);
    await exportMeeting(renamed, 'v3', store, folder);
    expect(files(), ['2026-12-14 Релиз 2.4.md']);
    expect(await File('${folder.path}/2026-12-14 Релиз 2.4.md').readAsString(), 'v3');
  });

  test('чужой файл с тем же именем не перезаписывается — «(2)»', () async {
    await folder.create(recursive: true);
    await File('${folder.path}/2026-12-14 Планёрка.md').writeAsString('заметки пользователя');
    final first = await meeting('Планёрка');
    final second = await meeting('Планёрка', at: DateTime(2026, 12, 14, 16, 0));
    await exportMeeting(first, 'первая', store, folder);
    await exportMeeting(second, 'вторая', store, folder);
    expect(files(), ['2026-12-14 Планёрка (2).md', '2026-12-14 Планёрка (3).md', '2026-12-14 Планёрка.md']);
    expect(await File('${folder.path}/2026-12-14 Планёрка.md').readAsString(), 'заметки пользователя');
  });

  test('папку сменили — файл в прежней папке остаётся', () async {
    final m = await meeting('Планёрка');
    await exportMeeting(m, 'старая папка', store, folder);
    final other = Directory('${root.path}/iCloud');
    await exportMeeting(m, 'новая папка', store, other);
    expect(files(), ['2026-12-14 Планёрка.md']);
    expect(await File('${other.path}/2026-12-14 Планёрка.md').readAsString(), 'новая папка');
  });

  test('шаблон имени: подстановки, подпапки, запрещённые символы, пустой — стандартный', () async {
    final m = Meeting(
      dir: Directory('/tmp/x'),
      title: 'Релиз 2.4: план / сроки',
      startedAt: DateTime(2026, 3, 7, 9, 5),
    );
    expect(exportPath(m, defaultExportTemplate), '2026-03-07 Релиз 2.4 план сроки');
    expect(exportPath(m, '{год}/{месяц}/{дата} {время} {название}'), '2026/03/2026-03-07 09-05 Релиз 2.4 план сроки');
    expect(exportPath(m, 'Встречи/{день}.{месяц} — {название}'), 'Встречи/07.03 — Релиз 2.4 план сроки');
    expect(exportPath(m, '../{название}?'), 'Релиз 2.4 план сроки');
    expect(exportPath(m, '  /  '), '2026-03-07 Релиз 2.4 план сроки');
  });

  test('шаблон с подпапками; смена шаблона — файл переезжает', () async {
    final m = await meeting('Планёрка');
    await exportMeeting(m, 'v1', store, folder);
    final moved = await exportMeeting(m, 'v2', store, folder, template: '{год}/{месяц}/{название}');
    expect(moved.path, '${folder.path}/2026/12/Планёрка.md');
    expect(await moved.readAsString(), 'v2');
    expect(File('${folder.path}/2026-12-14 Планёрка.md').existsSync(), isFalse);
  });

  test('настройка шаблона сохраняется; стандартный и пустой — без ключа', () async {
    final settings = File('${root.path}/settings.json');
    final export = AutoExport(settings)..setTemplate(' {год}/{название} ');
    expect(export.template, '{год}/{название}');
    expect(AutoExport(settings).template, '{год}/{название}');
    export.setTemplate('');
    expect(export.template, defaultExportTemplate);
    expect((jsonDecode(settings.readAsStringSync()) as Map)['exportFileTemplate'], isNull);
  });

  test('настройка: папка в settings.json рядом с остальными ключами; выключено — не выгружает', () async {
    final settings = File('${root.path}/settings.json')..writeAsStringSync('{"summaryModel": "llm-gemma-e2b"}');
    final export = AutoExport(settings);
    expect(export.folder, isNull);
    expect(await export.export(await meeting('Планёрка'), 'x', store), isNull);

    export.setFolder(folder);
    expect(jsonDecode(settings.readAsStringSync()), {'summaryModel': 'llm-gemma-e2b', 'exportFolder': folder.path});
    expect(AutoExport(settings).folder?.path, folder.path);

    export.setFolder(null);
    expect(AutoExport(settings).folder, isNull);
    expect((jsonDecode(settings.readAsStringSync()) as Map)['summaryModel'], 'llm-gemma-e2b');
  });
}
