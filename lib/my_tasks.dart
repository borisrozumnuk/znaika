import 'dart:io';

import 'package:flutter/foundation.dart';

import 'audio_player.dart';
import 'echo_filter.dart';
import 'meetings.dart';
import 'speaker_hints.dart';

/// Задача из заметок встречи: строка «- [ ] Кто — что [мм:сс]» раздела «Задачи» (ADR 0020).
@immutable
class MeetingTask {
  const MeetingTask({
    required this.meeting,
    required this.owner,
    required this.text,
    required this.at,
    required this.done,
    required this.line,
    this.doneOn,
  });

  final Meeting meeting;

  /// Кто сделает: «Я», «Я и Анна»; пусто — в строке нет ответственного.
  final String owner;

  /// Что сделать — с прозвучавшим сроком, если он в тексте.
  final String text;

  /// [text] для показа — с заглавной буквы, как пункт списка.
  String get title => text.isEmpty ? text : text[0].toUpperCase() + text.substring(1);

  /// Момент расшифровки, где договорились; null — в строке нет времени.
  final Duration? at;

  /// «- [x]» в заметках.
  final bool done;

  /// Когда отметили выполненной в Знайке; null — неизвестно (отметили до этого или в файле).
  final DateTime? doneOn;

  /// Строка заметок как есть — по ней задача находится в summary.md при отметке.
  final String line;

  /// Чем задача отмечается в meeting.json как «не моя».
  NotMineMark get mark => (at: at?.inSeconds, text: text);

  /// Отметка «не моя» относится к этой задаче: тот же момент и тот же текст. Текст могли
  /// поменять (собеседник получил имя) — тогда хватает момента, если он у задачи встречи один.
  /// [tasks] — все задачи встречи.
  bool markedBy(NotMineMark mark, List<MeetingTask> tasks) {
    final seconds = at?.inSeconds;
    if (mark.at != seconds) return false;
    if (mark.text == text) return true;
    return seconds != null && tasks.where((t) => t.at?.inSeconds == seconds).length == 1;
  }

  /// Одна и та же задача в списке, пока заметки не переписаны.
  String get id => '${meeting.dir.path}\n$line';

  /// Ответственные по отдельности: «Я, Анна и Дима» → [Я, Анна, Дима].
  List<String> get owners => [
        for (final part in owner.split(RegExp(r',|;|/|\s+и\s+')))
          if (part.trim().isNotEmpty) part.trim(),
      ];

  /// Моя: среди ответственных «Я» или имя из настроек, в том числе общая с другими.
  bool isMine(String? userName) => owners.any(
        (o) => o.toLowerCase() == meLabel.toLowerCase() || (userName != null && isSameFirstName(o, userName)),
      );

  /// Та же задача с отметкой [value]; [line] — строка, как она теперь записана в заметках.
  MeetingTask withDone(bool value, String line, {DateTime? on}) =>
      MeetingTask(meeting: meeting, owner: owner, text: text, at: at, done: value, line: line, doneOn: value ? on : null);

  /// Дата отметки «выполнено» этой задачи из [marks] — как [markedBy] у «не моей».
  DateTime? doneOnFrom(List<DoneMark> marks, List<MeetingTask> tasks) => marks
      .where((m) => markedBy((at: m.at, text: m.text), tasks))
      .map((m) => m.on)
      .firstOrNull;
}

final _heading = RegExp(r'^#{1,6}\s+(.*?)\s*$');
final _task = RegExp(r'^\s*[-*]\s+\[( |x|X)\]\s+(.*)$');
final _stamp = RegExp(r'\[(\d{1,2}:\d{2}(?::\d{2})?)(?:\s*[,;–-]\s*\d{1,2}:\d{2}(?::\d{2})?)*\]');

/// Задачи раздела «Задачи» в тексте заметок [summary], по порядку.
List<MeetingTask> parseTasks(Meeting meeting, String summary) {
  final tasks = <MeetingTask>[];
  var inTasks = false;
  for (final line in summary.split('\n')) {
    if (_heading.firstMatch(line.trim()) case final h?) {
      inTasks = h[1]!.replaceAll('*', '').trim().toLowerCase() == 'задачи';
      continue;
    }
    if (!inTasks) continue;
    final m = _task.firstMatch(line);
    if (m == null) continue;
    var body = m[2]!;
    final at = switch (_stamp.firstMatch(body)) {
      final s? => parseTimestamp(s[1]!),
      null => null,
    };
    body = body.replaceAll(_stamp, '').replaceAll('**', '').replaceAll(RegExp(r'\s+'), ' ').trim();
    body = body.replaceFirst(RegExp(r'[\s.;,]+$'), '');
    if (body.isEmpty || body.toLowerCase() == 'нет') continue;
    // «Кто — что»: первое тире (или двоеточие) отделяет ответственного.
    final split = RegExp(r'\s[—–-]\s|:\s').firstMatch(body);
    final owner = split == null ? '' : body.substring(0, split.start).trim();
    final text = split == null ? body : body.substring(split.end).trim();
    tasks.add(MeetingTask(
      meeting: meeting,
      owner: owner,
      text: text.isEmpty ? body : text,
      at: at,
      done: m[1] != ' ',
      line: line,
    ));
  }
  return tasks;
}

/// Задачи встречи из её summary.md.
Future<List<MeetingTask>> readTasks(Meeting meeting) async {
  if (!await meeting.summaryFile.exists()) return [];
  return parseTasks(meeting, await meeting.summaryFile.readAsString());
}

/// Отметка «выполнено» — прямо в строке задачи в summary.md: «- [ ]» ↔ «- [x]».
/// Возвращает новую строку; null — строки уже нет (заметки пересоздали).
Future<String?> setTaskDone(MeetingTask task, bool done) async {
  final file = task.meeting.summaryFile;
  if (!await file.exists()) return null;
  final lines = (await file.readAsString()).split('\n');
  final index = lines.indexOf(task.line);
  if (index < 0) return null;
  final line = lines[index] = task.line.replaceFirst(RegExp(r'\[( |x|X)\]'), done ? '[x]' : '[ ]');
  await _writeAtomically(file, lines.join('\n'));
  return line;
}

Future<void> _writeAtomically(File file, String text) async {
  final pending = File('${file.path}.tmp');
  await pending.writeAsString(text);
  pending.renameSync(file.path);
}

/// Отметки задач встречи до «Пересоздать заметки»: по ним [carryTaskMarks] отмечает новые.
typedef TaskMarks = ({List<MeetingTask> done, Set<NotMineMark> notMine});

Future<TaskMarks> readTaskMarks(Meeting meeting) async => (
      done: [for (final t in await readTasks(meeting)) if (t.done) t],
      notMine: await meeting.notMineTasks(),
    );

/// Пересозданные заметки: «выполнено» и «не моя» переходят на новую задачу с ближайшим моментом
/// в пределах 30 с (без времени — с тем же текстом). Задача, которой в новых заметках нет,
/// теряет отметку.
Future<void> carryTaskMarks(MeetingStore store, Meeting meeting, TaskMarks before) async {
  final tasks = await readTasks(meeting);
  MeetingTask? successor(NotMineMark old) {
    final seconds = old.at;
    if (seconds == null) return tasks.where((t) => t.at == null && t.text == old.text).firstOrNull;
    MeetingTask? best;
    for (final task in tasks) {
      final at = task.at;
      if (at == null) continue;
      final diff = (at.inSeconds - seconds).abs();
      if (diff <= 30 && (best == null || diff < (best.at!.inSeconds - seconds).abs())) best = task;
    }
    return best;
  }

  final done = {for (final old in before.done) ?successor(old.mark)};
  for (final task in done) {
    if (!task.done) await setTaskDone(task, true);
  }
  if (before.notMine.isNotEmpty || (await meeting.notMineTasks()).isNotEmpty) {
    store.setNotMineTasks(meeting.dir, {for (final old in before.notMine) ?successor(old)?.mark});
  }
}

/// «Мои задачи» по всем встречам: свои задачи без отмеченных «не моя», новые встречи сверху.
class MyTasks extends ChangeNotifier {
  MyTasks(this.store, {required this.userName, this.onSummaryChanged});

  final MeetingStore store;

  /// Имя из настроек — его задачи тоже мои.
  final String? Function() userName;

  /// summary.md встречи изменился (отметка «выполнено»): обновить экран встречи и автоэкспорт.
  final Future<void> Function(Meeting meeting)? onSummaryChanged;

  List<MeetingTask> _tasks = const [];
  bool _loaded = false;
  bool _disposed = false;
  int _generation = 0;

  /// Мои задачи: и открытые, и выполненные.
  List<MeetingTask> get tasks => _tasks;
  bool get loaded => _loaded;
  int get openCount => _tasks.where((t) => !t.done).length;

  Future<void> reload(List<Meeting> meetings) async {
    final generation = ++_generation;
    final name = userName();
    Future<List<MeetingTask>> mine(Meeting meeting) async {
      try {
        final (notMine, done, tasks) = await (meeting.notMineTasks(), meeting.doneTasks(), readTasks(meeting)).wait;
        return [
          for (final t in tasks)
            if (t.isMine(name) && !notMine.any((m) => t.markedBy(m, tasks)))
              t.done ? t.withDone(true, t.line, on: t.doneOnFrom(done, tasks)) : t,
        ];
      } on ParallelWaitError {
        return const []; // Встречу удалили, пока читали.
      }
    }

    // Все встречи сразу: их сотни, по одной — заметно дольше.
    final found = [for (final list in await Future.wait(meetings.map(mine))) ...list];
    // Пока читали, начали новое чтение — его результат свежее; или окно уже закрыли.
    if (generation != _generation || _disposed) return;
    _tasks = found..sort(_order);
    _loaded = true;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  @override
  void notifyListeners() {
    if (!_disposed) super.notifyListeners();
  }

  /// Встречи — новые сверху, задачи одной встречи — по ходу разговора.
  static int _order(MeetingTask a, MeetingTask b) {
    final byMeeting = b.meeting.startedAt.compareTo(a.meeting.startedAt);
    if (byMeeting != 0) return byMeeting;
    return (a.at ?? Duration.zero).compareTo(b.at ?? Duration.zero);
  }

  Future<void> setDone(MeetingTask task, bool done) async {
    final line = await setTaskDone(task, done);
    if (line == null) return;
    // Дата отметки — рядом с отметками «не моя»: в summary.md только «[x]».
    final on = DateTime.now();
    final tasks = await readTasks(task.meeting);
    final marks = [
      for (final m in await task.meeting.doneTasks())
        if (!task.markedBy((at: m.at, text: m.text), tasks)) m,
      if (done) (at: task.at?.inSeconds, text: task.text, on: on),
    ];
    store.setDoneTasks(task.meeting.dir, marks);
    // Чтение, начатое до отметки, видело старый файл — его результат не нужен.
    _generation++;
    _tasks = [for (final t in _tasks) t.id == task.id ? task.withDone(done, line, on: on) : t];
    notifyListeners();
    await onSummaryChanged?.call(task.meeting);
  }

  /// «Не моя задача»: в заметках она остаётся, из списка уходит. [mine] true — вернуть.
  Future<void> setNotMine(MeetingTask task, {bool mine = false}) async {
    final marks = await task.meeting.notMineTasks();
    if (mine) {
      final tasks = await readTasks(task.meeting);
      marks.removeWhere((m) => task.markedBy(m, tasks));
    } else {
      marks.add(task.mark);
    }
    store.setNotMineTasks(task.meeting.dir, marks);
    _generation++;
    if (mine) {
      _tasks = [..._tasks, task]..sort(_order);
    } else {
      _tasks = [for (final t in _tasks) if (t.id != task.id) t];
    }
    notifyListeners();
  }

}
