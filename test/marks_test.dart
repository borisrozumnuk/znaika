import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:znaika/database.dart';
import 'package:znaika/marks_ui.dart';
import 'package:znaika/meetings.dart';
import 'package:znaika/summarizer.dart';

void main() {
  late Directory root;
  late MeetingStore store;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('marks');
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(() async {
      await db.close();
      await root.delete(recursive: true);
    });
    store = MeetingStore(Directory('${root.path}/recordings'), db);
  });

  test('пометки — в meeting.json по времени, подпись без пробелов; пустой список убирает ключ', () async {
    final dir = await store.create(DateTime(2026, 12, 17, 9, 30));
    store.setMarks(dir, [
      (at: const Duration(minutes: 12, seconds: 7), text: ' Дата раскатки '),
      (at: const Duration(minutes: 4, seconds: 12), text: ''),
    ]);
    final meta = jsonDecode(File('${dir.path}/meeting.json').readAsStringSync()) as Map;
    expect(meta['marks'], [
      {'at': 252, 'text': ''},
      {'at': 727, 'text': 'Дата раскатки'},
    ]);
    expect(await Meeting.marksOf(dir), [
      (at: const Duration(minutes: 4, seconds: 12), text: ''),
      (at: const Duration(minutes: 12, seconds: 7), text: 'Дата раскатки'),
    ]);
    store.setMarks(dir, []);
    expect((jsonDecode(File('${dir.path}/meeting.json').readAsStringSync()) as Map).containsKey('marks'), isFalse);
    expect(await Meeting.marksOf(dir), isEmpty);
  });

  test('реплика пометки — последняя, начавшаяся не позже; раньше всех реплик — ни одна', () {
    const lines = ['[00:05] Я: Привет.', '[04:05] Аня: Удержание.', '[04:12] Я: А по когортам?', '[12:07] Аня: Раскатка.'];
    expect(markedLines(lines, [(at: const Duration(minutes: 4, seconds: 20), text: '')]), {2});
    expect(markedLines(lines, [(at: const Duration(seconds: 1), text: '')]), isEmpty);
    expect(markedLines(lines, [(at: const Duration(hours: 1), text: '')]), {3});
    expect(markedLines(lines, const []), isEmpty);
  });

  test('«по вашей пометке» — пункт не дальше 15 с от пометки', () {
    final marks = [(at: const Duration(minutes: 12, seconds: 7), text: '')];
    expect(nearMark(const Duration(minutes: 12, seconds: 20), marks), isTrue);
    expect(nearMark(const Duration(minutes: 11, seconds: 50), marks), isFalse);
  });

  test('модель получает пометки в правилах заметок: время и подпись, без подписи — только время', () {
    final marks = marksForNotes([
      (at: const Duration(minutes: 4, seconds: 12), text: 'Уточнить когорты'),
      (at: const Duration(hours: 1, minutes: 2, seconds: 3), text: ''),
    ]);
    expect(marks, ['[04:12] Уточнить когорты', '[1:02:03]']);
    final system = notesSystem('Анна', marks: marks);
    expect(system, contains('Пользователя («Я») зовут Анна'));
    expect(system, contains('[04:12] Уточнить когорты'));
    expect(system, contains('Обязательно отрази в заметках'));
    expect(notesSystem(null), isNot(contains('отметил важные моменты')));
  });
}
