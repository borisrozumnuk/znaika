import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:znaika/database.dart';
import 'package:znaika/meetings.dart';
import 'package:znaika/my_tasks.dart';
import 'package:znaika/my_tasks_page.dart';

const _notes = '''# Заметки по встрече

## Кратко
Договорились о релизе. Задачи раздали.

## Задачи
- [ ] Я — согласовать дату релиза с поддержкой до завтра [31:05]
- [x] **Анна** — подготовить отчёт к четвергу [28:40]
- [ ] Я и Дима — оценить доработку API [18:40, 19:02]
- [ ] Борис: отправить фидбэк по кандидату [1:02:41]
- [ ] Собеседники — прислать макеты
- [ ] Нет

## Открытые вопросы
- [ ] Я — это не задача, а вопрос [40:00]
''';

void main() {
  late Directory root;
  late MeetingStore store;
  late Meeting meeting;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('my_tasks');
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(() async {
      await db.close();
      await root.delete(recursive: true);
    });
    store = MeetingStore(root, db);
    final dir = await store.create(DateTime(2026, 12, 14, 11));
    await File('${dir.path}/mic.wav').writeAsString('звук');
    await store.finish(dir, title: 'Планирование релиза');
    meeting = (await store.list()).single;
    await meeting.summaryFile.writeAsString(_notes);
  });

  test('разбор: ответственный, текст со сроком, момент, отметка; только раздел «Задачи»', () {
    final tasks = parseTasks(meeting, _notes);
    expect(tasks.map((t) => t.owner), ['Я', 'Анна', 'Я и Дима', 'Борис', 'Собеседники']);
    expect(tasks[0].text, 'согласовать дату релиза с поддержкой до завтра');
    expect(tasks[0].at, const Duration(minutes: 31, seconds: 5));
    expect(tasks[1].done, isTrue);
    expect(tasks[2].at, const Duration(minutes: 18, seconds: 40));
    expect(tasks[2].owners, ['Я', 'Дима']);
    expect(tasks[3].at, const Duration(hours: 1, minutes: 2, seconds: 41));
    expect(tasks[4].at, isNull);
  });

  test('моя: «Я» или имя из настроек, в том числе общая', () {
    final tasks = parseTasks(meeting, _notes);
    expect([for (final t in tasks) if (t.isMine(null)) t.owner], ['Я', 'Я и Дима']);
    expect([for (final t in tasks) if (t.isMine('Боря')) t.owner], ['Я', 'Я и Дима', 'Борис']);
  });

  test('«выполнено» — галочка в строке summary.md, остальной текст не меняется', () async {
    final task = (await readTasks(meeting)).first;
    final line = await setTaskDone(task, true);
    expect(line, '- [x] Я — согласовать дату релиза с поддержкой до завтра [31:05]');
    expect(await meeting.summaryFile.readAsString(), _notes.replaceFirst('- [ ] Я — согласовать', '- [x] Я — согласовать'));
    await setTaskDone((await readTasks(meeting)).first, false);
    expect(await meeting.summaryFile.readAsString(), _notes);
  });

  test('«не моя» — в meeting.json; список «Моих задач» её не показывает, «Вернуть» возвращает', () async {
    final changed = <String>[];
    final tasks = MyTasks(store, userName: () => null, onSummaryChanged: (m) async => changed.add(m.title));
    await tasks.reload(await store.list());
    // Задачи встречи — по ходу разговора.
    expect(tasks.tasks.map((t) => t.text), ['оценить доработку API', 'согласовать дату релиза с поддержкой до завтра']);
    expect(tasks.openCount, 2);

    final first = tasks.tasks.last;
    await tasks.setNotMine(first);
    expect(await meeting.notMineTasks(), {(at: 31 * 60 + 5, text: 'согласовать дату релиза с поддержкой до завтра')});
    expect(tasks.tasks.map((t) => t.text), ['оценить доработку API']);
    expect(await meeting.summaryFile.readAsString(), _notes, reason: 'в заметках задача остаётся');
    await tasks.reload(await store.list());
    expect(tasks.tasks.map((t) => t.text), ['оценить доработку API']);

    await tasks.setNotMine(first, mine: true);
    expect(tasks.tasks.last.id, first.id);
    expect(await meeting.notMineTasks(), isEmpty);

    await tasks.setDone(tasks.tasks.last, true);
    expect(tasks.openCount, 1);
    expect(changed, ['Планирование релиза']);
    // Дата отметки — в meeting.json, после перечитывания она на месте.
    expect((await meeting.doneTasks()).single.text, 'согласовать дату релиза с поддержкой до завтра');
    await tasks.reload(await store.list());
    expect(tasks.tasks.last.done, isTrue);
    expect(tasks.tasks.last.doneOn, isNotNull);
    await tasks.setDone(tasks.tasks.last, false);
    expect(await meeting.doneTasks(), isEmpty);
    expect(tasks.tasks.last.doneOn, isNull);
  });

  test('«выполнена сегодня / вчера / 11 дек»', () {
    final now = DateTime(2026, 12, 17, 9);
    expect(doneLabel(DateTime(2026, 12, 17, 1), now: now), 'выполнена сегодня');
    expect(doneLabel(DateTime(2026, 12, 16, 23), now: now), 'выполнена вчера');
    expect(doneLabel(DateTime(2026, 12, 11, 12), now: now), 'выполнена 11 дек');
  });

  test('пересоздание: отметки переходят на задачи с тем же моментом ±30 с, пропавшие теряются', () async {
    final tasks = await readTasks(meeting);
    await setTaskDone(tasks[0], true);
    store.setNotMineTasks(meeting.dir, {tasks[2].mark, tasks[4].mark, (at: 600, text: 'пропала')});
    final marks = await readTaskMarks(meeting);

    await meeting.summaryFile.writeAsString('''## Задачи
- [ ] Я — договориться с поддержкой о дате [31:20]
- [ ] Я — оценить API вместе с Димой [19:00]
- [ ] Собеседники — прислать макеты
- [ ] Я — новая задача [45:00]
''');
    await carryTaskMarks(store, meeting, marks);
    final after = await readTasks(meeting);
    expect(after.map((t) => t.done), [true, false, false, false]);
    expect(await meeting.notMineTasks(), {
      (at: 19 * 60, text: 'оценить API вместе с Димой'),
      (at: null, text: 'прислать макеты'),
    });
  });

  test('«не моя» по моменту и тексту: соседка с той же секундой остаётся; новый текст — по моменту', () async {
    await meeting.summaryFile.writeAsString('''## Задачи
- [ ] Я — проверить чеклист [10:00]
- [ ] Я — написать Ане [10:00]
- [ ] Я — позвать Собеседника 2 на демо [12:00]
''');
    final tasks = MyTasks(store, userName: () => null);
    await tasks.reload(await store.list());
    await tasks.setNotMine(tasks.tasks.first);
    await tasks.setNotMine(tasks.tasks.last);
    await tasks.reload(await store.list());
    expect(tasks.tasks.map((t) => t.text), ['написать Ане'], reason: 'задача с той же секундой не прячется');

    // Собеседник получил имя — текст задачи в заметках изменился, отметка держится по моменту.
    await meeting.summaryFile.writeAsString(
      (await meeting.summaryFile.readAsString()).replaceFirst('Собеседника 2', 'Олега'),
    );
    await tasks.reload(await store.list());
    expect(tasks.tasks.map((t) => t.text), ['написать Ане']);

    // «Вернуть» снимает и такую отметку.
    final all = await readTasks(meeting);
    await tasks.setNotMine(all.last, mine: true);
    expect(await meeting.notMineTasks(), {(at: 600, text: 'проверить чеклист')});
  });
}
