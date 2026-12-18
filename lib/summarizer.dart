import 'dart:async';
import 'dart:io';
import 'dart:math' show max;

import 'package:litert_lm/litert_lm.dart';

import 'llm_provider.dart';
import 'log.dart';
import 'note_templates.dart';

/// Выжимка встречи встроенной Gemma 4 E4B на LiteRT-LM.
/// Повторяет asr-proto/summarize.py: те же промпты, два прохода, map-reduce.

const gemmaModelFile = 'gemma-4-E4B-it.litertlm';

/// Как модель заметок называется в интерфейсе.
const gemmaModelName = 'Gemma 4 E4B';

/// Контекст 8192, а не 16 384: на GPU модель считается во float32 (см. LlmEngine.load),
/// и кэш внимания на 16 384 токена на Mac с 16 ГБ упирается в память — запросы
/// зависают по таймауту LiteRT-LM (20 с) уже на второй части длинной встречи.
const _contextTokens = 8192;
const _maxOutputTokens = 2048;

/// Сколько токенов расшифровки отдаём в один запрос: остальное — промпт и ответ.
/// 3000, а не больше: во float32 Gemma читает вход на GPU ~190 токенов/с, и часть
/// в 5000 токенов (~28 с) иногда упирается во внутренний таймаут LiteRT-LM (20 с
/// на операцию видеокарты) — особенно когда видеокарта занята другими программами.
const _chunkTokens = 3000;

const _system = '''Ты помощник, который делает заметки по встречам. Пишешь по-русски, кратко и по делу.

Правила:
- Опирайся только на расшифровку. Ничего не додумывай; если чего-то нет — так и пиши.
- Расшифровка сделана автоматически и может содержать ошибки распознавания:
  восстанавливай смысл по контексту, но не выдумывай факты. Особенно часто
  искажаются числа: «версия 20» рядом с «версией 2.1» — это, скорее всего, «2.0».
- «Я» — это пользователь, для которого ты пишешь заметки. «Собеседник 1»,
  «Собеседник 2» и т. д. — разные участники, различённые по голосу (метка
  «Собеседники» — все остальные участники вместе). Если имена звучат в разговоре
  и понятно, к кому они относятся, используй имена.
- Реплика может быть подписана именем («Анна: …») — это участник с этим именем.
  Называй его так же, склоняй имя и согласуй с ним род («Анна сообщила», «к Анне»).
- Сохраняй точные цифры, даты, сроки, названия и термины.
- После утверждения ставь таймкод из расшифровки в формате [мм:сс].''';

/// Правила заметок; с именем пользователя («Ваше имя» в настройках) модель понимает,
/// что обращения по этому имени — к «Я».
///
/// [marks] — пометки «Я» строками «[мм:сс] подпись»: моменты, которые он сам счёл важными.
String notesSystem(String? userName, {List<String> marks = const []}) {
  final name = userName?.trim() ?? '';
  return [
    _system,
    if (name.isNotEmpty)
      '''- Пользователя («Я») зовут $name. Обращения в разговоре по этому имени и его коротким
  формам — обращения к «Я»: его задачи и реплики подписывай «Я», а не именем.''',
    if (marks.isNotEmpty)
      '''- «Я» отметил важные моменты встречи (время и, если есть, подпись):
${marks.map((m) => '  $m').join('\n')}
  Обязательно отрази в заметках, что обсуждали в каждый из этих моментов, с таймкодом этого
  момента. Подпись подсказывает, что в нём важно; сама подпись — не реплика участника.''',
  ].join('\n');
}

/// Пометки встречи для [notesSystem]: «[04:12] Уточнить…», без подписи — только время.
List<String> marksForNotes(List<({Duration at, String text})> marks) => [
      for (final m in marks)
        m.text.isEmpty ? '[${_stamp(m.at)}]' : '[${_stamp(m.at)}] ${m.text}',
    ];

String _stamp(Duration d) {
  final s = d.inSeconds;
  String two(int v) => v.toString().padLeft(2, '0');
  return s >= 3600 ? '${s ~/ 3600}:${two(s % 3600 ~/ 60)}:${two(s % 60)}' : '${two(s ~/ 60)}:${two(s % 60)}';
}

// Выжимка делается в два прохода, как у Foresight: маленькая модель в одном
// запросе на всё теряет задачи собеседников и открытые вопросы. Первый проход — разделы
// шаблона заметок, второй — задачи и открытые вопросы, если шаблон их ищет (docs/adr/0017).

/// Разделы шаблона для промпта: «## Название» и подсказка под ним.
String _sectionsTemplate(List<NoteSection> sections) => [
  for (final s in sections) s.hint.isEmpty ? '## ${s.title}' : '## ${s.title}\n${s.hint}',
].join('\n\n');

String _summaryPrompt(String source, NoteTemplate template) =>
    '''Сделай заметки по встрече в Markdown строго по шаблону:

${_sectionsTemplate(template.usedSections)}

$source''';

const _actionRules = '''Найди в материалах встречи задачи и открытые вопросы.

Как искать задачи: пройди по каждой реплике по порядку. Задача — это когда
участник обещает что-то сделать, соглашается на просьбу, называет срок своей
работы или его просят что-то сделать к сроку. Учитывай задачи ВСЕХ участников:
и «Я», и собеседников, и тех, кого только упомянули.

Срок отдельно не пиши. Если срок прозвучал, оставь его в тексте задачи так,
как сказали: «подготовить отчёт к четвергу».

Добровольцы: если на вопрос «кто сделает…?» участник отвечает «могу я»,
«возьму на себя», «сделаю» — это его задача, даже с оговоркой («но мне нужны
данные…»). Оговорку оставь в тексте задачи.

Упомянутые люди: если о человеке говорят «X сделает…», «попрошу X…», «если X
поднимет / подготовит / пришлёт … до …», — это отдельная задача X, даже если
X на встрече нет. Запиши её на X.

Имена: если «Я» обращается к собеседнику по имени («Анна, начнёшь…?»), то
следующая реплика собеседников — от этого человека. Его задачи подписывай
именем, а не «Собеседники» или «Собеседник N».

Проверка в конце: выпиши для себя все имена из расшифровки. Для каждого имени
ещё раз проверь, нет ли у этого человека задачи, — и добавь её, если пропустил.

Как искать открытые вопросы: что не решили, в чём участники сомневаются, что
зависит от чужих неподтверждённых сроков или данных.''';

const _actionsTemplate = '''## Задачи
- [ ] Кто — что [мм:сс]

## Открытые вопросы
- Вопрос [мм:сс]

Если чего-то нет — напиши «Нет» в соответствующем разделе.''';

String _actionsPrompt(String source) => '''$_actionRules

Ответь в Markdown строго по шаблону, без вступления:

$_actionsTemplate

$source''';

/// «из пяти разделов»: родительный падеж числа разделов (их не больше [maxNoteSections]).
String _sectionsCount(int n) =>
    const ['', 'одного раздела', 'двух разделов', 'трёх разделов', 'четырёх разделов', 'пяти разделов',
        'шести разделов', 'семи разделов', 'восьми разделов'].elementAtOrNull(n) ??
    '$n разделов';

/// Все разделы за один запрос — для внешней модели.
String _fullPrompt(String source, NoteTemplate template) {
  final sections = template.usedSections;
  if (!template.findTasks) {
    return '''Сделай заметки по встрече. Ответь в Markdown строго по шаблону из ${_sectionsCount(sections.length)}, без вступления:

${_sectionsTemplate(sections)}

$source''';
  }
  if (sections.isEmpty) return _actionsPrompt(source);
  return '''Сделай заметки по встрече. $_actionRules

Ответь в Markdown строго по шаблону из ${_sectionsCount(sections.length + taskSectionTitles.length)}, без вступления:

${_sectionsTemplate(sections)}

$_actionsTemplate

$source''';
}

String _transcriptSource(String text) => '<расшифровка>\n$text\n</расшифровка>';

String _notesSource(List<String> parts) => 'Заметки по частям встречи (по порядку):\n\n${parts.join('\n\n')}';

String _chunkPrompt(int index, int total, String text) =>
    '''Это часть $index из $total расшифровки встречи. Выпиши подробные заметки
по этой части: темы, факты, цифры, решения, задачи (кто и что сделает), открытые
вопросы. Сохраняй таймкоды [мм:сс]. Только то, что есть в этой части.

<расшифровка>
$text
</расшифровка>''';

String _mergePrompt(String notes) => '''Это заметки по нескольким идущим подряд частям встречи.
Объедини их в одни заметки: темы, факты, цифры, решения, задачи (кто и что сделает),
открытые вопросы. Ничего не теряй из задач и решений, повторы убери. Сохраняй таймкоды.

$notes''';

String _titlePrompt(String summary) => '''Придумай заголовок для этой встречи: 3–7 слов, о чём она.
Ответь только заголовком — без кавычек, без точки в конце, без пояснений.

<заметки>
$summary
</заметки>''';

/// Чистит ответ одного прохода: оставляет только его разделы [sections] (первый
/// проход иногда сам дописывает «## Задачи» — их пишет второй, и они повторялись),
/// повторы пунктов внутри раздела убирает, служебные «(Часть 3–6)» от сжатия
/// по частям вырезает.
String cleanSummary(String raw, {required List<String> sections}) {
  final out = StringBuffer();
  final seenSections = <String>{};
  var seenItems = <String>{};
  var skip = false;
  for (final line in raw.split('\n')) {
    final heading = RegExp(r'^##\s+(.+?)\s*$').firstMatch(line);
    if (heading != null) {
      final name = heading[1]!;
      skip = !sections.contains(name) || !seenSections.add(name);
      seenItems = {};
      if (!skip) out.writeln(line);
      continue;
    }
    if (skip) continue;
    final item = RegExp(r'^\s*[-*]\s+(?:\[[ xX]\]\s+)?(.+)$').firstMatch(line);
    if (item != null && !seenItems.add(item[1]!.trim().toLowerCase())) continue;
    out.writeln(line.replaceAll(RegExp(r'\s*\(Част[ьи]\s*[\d–-][^)]*\)'), ''));
  }
  return out.toString().replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();
}

/// внешняя модель пишет все разделы за один проход и может обернуть ответ в Markdown
String cleanExternalSummary(String raw, [NoteTemplate template = workMeetingTemplate]) {
  final sections = template.allSectionTitles;
  final clean = cleanSummary(raw.replaceAll(RegExp(r'^```.*$', multiLine: true), ''), sections: sections);
  final blocks = <String, String>{};
  for (final block in clean.split(RegExp(r'(?=^##\s+)', multiLine: true))) {
    if (!block.startsWith('##')) continue;
    final lines = block.trim().split('\n');
    if (lines.length < 2) return '';
    blocks[lines.first.substring(2).trim()] = block.trim();
  }
  if (!sections.every(blocks.containsKey)) return '';
  return sections.map((name) => blocks[name]!).join('\n\n');
}

/// Первая строка ответа без Markdown, кавычек и точки в конце.
String cleanTitle(String raw) {
  var title = raw.trim().split('\n').first.trim();
  title = title.replaceFirst(RegExp(r'^(#+\s*|заголовок\s*:\s*)', caseSensitive: false), '');
  // Кавычки, выделение и точка в конце могут идти в любом порядке: «…».
  return title.replaceAll(RegExp(r'^[«"“*_\s]+|[»"”*_.\s]+$'), '');
}

/// Остановка заметок по кнопке: [stop] прерывает текущий запрос к модели,
/// и summarize завершается с [NotesStopped].
class NotesStop {
  bool _stopped = false;
  void Function()? onStop;

  bool get stopped => _stopped;

  bool _interrupted = false;
  bool get interrupted => _interrupted;

  void stop({bool interrupted = false}) {
    if (_stopped) return;
    _interrupted = interrupted;
    _stopped = true;
    onStop?.call();
  }
}

class NotesStopped implements Exception {
  const NotesStopped();

  @override
  String toString() => 'Заметки остановлены';
}

/// Модель занята одним запросом за раз. Ждущие — по порядку; срочные ([urgent], чат) —
/// впереди обычных (частей заметок), но после уже начатого запроса. «Остановить», пока
/// запрос ждёт, убирает его из очереди сразу ([NotesStopped]).
class ModelLock {
  bool _busy = false;
  final _waiters = <({Completer<void> ready, bool urgent})>[];

  bool get busy => _busy;

  Future<T> run<T>(Future<T> Function() body, {bool urgent = false, NotesStop? stop}) async {
    await _acquire(urgent: urgent, stop: stop);
    try {
      return await body();
    } finally {
      _release();
    }
  }

  Future<void> _acquire({required bool urgent, NotesStop? stop}) async {
    if (stop?.stopped ?? false) throw const NotesStopped();
    if (!_busy) {
      _busy = true;
      return;
    }
    final waiter = (ready: Completer<void>(), urgent: urgent);
    final at = urgent ? _waiters.indexWhere((w) => !w.urgent) : -1;
    at < 0 ? _waiters.add(waiter) : _waiters.insert(at, waiter);
    stop?.onStop = () {
      if (_waiters.remove(waiter)) waiter.ready.completeError(const NotesStopped());
    };
    try {
      await waiter.ready.future;
    } finally {
      stop?.onStop = null;
    }
  }

  /// Модель свободна — передать её следующему ждущему (занятость не снимается).
  void _release() {
    if (_waiters.isEmpty) {
      _busy = false;
    } else {
      _waiters.removeAt(0).ready.complete();
    }
  }
}

Future<String> createMeetingTitle(
  LlmProvider provider,
  String summary, {
  NotesStop? stop,
  void Function(Object error)? onError,
}) async {
  try {
    if (stop?.stopped ?? false) throw const NotesStopped();
    final title = await provider.complete(
      _titlePrompt(summary),
      task: LlmTask.title,
      system: 'Ты придумываешь короткие заголовки для заметок по встречам. Пишешь по-русски.',
      stop: stop,
    );
    if (stop?.stopped ?? false) throw const NotesStopped();
    return cleanTitle(title);
  } on NotesStopped {
    rethrow;
  } catch (error) {
    onError?.call(error);
    return '';
  }
}

Future<String> writeMeetingNotes(
  LlmProvider provider,
  List<String> lines, {
  required File outFile,
  void Function(String stage)? onProgress,
  void Function(String text)? onText,
  NotesStop? stop,
  NoteTemplate template = workMeetingTemplate,
  String? userName,
  List<String> marks = const [],
}) async {
  if (stop?.stopped ?? false) throw const NotesStopped();
  if (!template.usable) throw const LlmException('В шаблоне заметок нет ни одного раздела.');
  final system = notesSystem(userName, marks: marks);
  if (provider is LocalLlmProvider) {
    return provider.summarize(lines,
        outFile: outFile, onProgress: onProgress, onText: onText, stop: stop, template: template, system: system);
  }
  Future<String> ask(String prompt) => provider.complete(prompt, system: system, task: LlmTask.notes, stop: stop);

  onProgress?.call('Пишу заметки…');
  String raw;
  try {
    raw = await _externalNotes(_transcriptSource(lines.join('\n')), ask, onProgress, template);
  } on ContextLengthExceeded {
    if (lines.length < 2) rethrow;
    raw = await _externalNotesByParts(lines, ask, onProgress, template);
  }
  final summary = cleanExternalSummary(raw, template);
  if (summary.isEmpty) throw const LlmException('Модель не вернула заметки в нужном формате.');
  await _saveSummary(outFile, summary, stop);
  return summary;
}

// токенизатор сервера неизвестен. берем не больше половины отклоненного текста
// и ориентируемся на два символа на токен для русской речи
const _externalChunkChars = _chunkTokens * 2;

int _characters(String text) => text.length;

List<String> _splitExternal(List<String> lines) {
  final half = lines.fold(0, (sum, line) => sum + line.length + 1) ~/ 2;
  return splitByTokens(lines, _characters, half.clamp(1, _externalChunkChars));
}

/// Все разделы одним ответом; не поместились в предел длины ответа — как у локальной
/// модели, в два прохода: разделы шаблона, затем задачи и открытые вопросы.
Future<String> _externalNotes(
  String source,
  Future<String> Function(String) ask,
  void Function(String)? onProgress,
  NoteTemplate template,
) async {
  try {
    return await ask(_fullPrompt(source, template));
  } on ResponseTruncated {
    if (!template.findTasks || template.usedSections.isEmpty) rethrow;
    onProgress?.call('Пишу выжимку…');
    final summary = await ask(_summaryPrompt(source, template));
    onProgress?.call('Ищу задачи и открытые вопросы…');
    final actions = await ask(_actionsPrompt(source));
    return '$summary\n\n$actions';
  }
}

Future<String> _externalNotesByParts(
  List<String> lines,
  Future<String> Function(String) ask,
  void Function(String)? onProgress,
  NoteTemplate template,
) async {
  final chunks = _splitExternal(lines);
  var parts = await _summarizeChunks(chunks, ask, onProgress);
  // объединяем в пределах уже принятой сервером части, пока итоговый запрос не поместится
  final limit = chunks.map(_characters).reduce(max);
  while (true) {
    onProgress?.call('Пишу заметки…');
    try {
      return await _externalNotes(_notesSource(parts), ask, onProgress, template);
    } on ContextLengthExceeded {
      if (parts.length == 1) rethrow;
      final groups = groupForMerge(parts, _characters, limit);
      parts = await _mergeGroups(groups, ask, onProgress);
    }
  }
}

Future<List<String>> _summarizeChunks(
  List<String> chunks,
  Future<String> Function(String) ask,
  void Function(String)? onProgress,
) async {
  final notes = <String>[];
  for (var i = 0; i < chunks.length;) {
    onProgress?.call('Сжимаю часть ${i + 1}/${chunks.length}…');
    try {
      final note = await ask(_chunkPrompt(i + 1, chunks.length, chunks[i]));
      notes.add('### Часть ${i + 1}\n${note.trim()}');
      i++;
    } on ContextLengthExceeded {
      // внешний сервер может отклонить и часть. повторяем только ее, не разрывая реплики
      final lines = chunks[i].split('\n');
      if (lines.length < 2) rethrow;
      chunks.replaceRange(i, i + 1, _splitExternal(lines));
    }
  }
  return notes;
}

Future<List<String>> _mergeGroups(
  List<String> groups,
  Future<String> Function(String) ask,
  void Function(String)? onProgress,
) async {
  final merged = <String>[];
  for (var i = 0; i < groups.length; i++) {
    onProgress?.call('Объединяю заметки ${i + 1}/${groups.length}…');
    final note = await ask(_mergePrompt(groups[i]));
    merged.add('### Части ${i + 1}\n${note.trim()}');
  }
  return merged;
}

Future<void> _saveSummary(File outFile, String summary, NotesStop? stop) async {
  if (stop?.stopped ?? false) throw const NotesStopped();
  final pending = File('${outFile.path}.tmp');
  try {
    await pending.writeAsString('# Заметки по встрече\n\n$summary\n');
    // между проверкой отмены и заменой прежних заметок нельзя прерываться на await
    if (stop?.stopped ?? false) throw const NotesStopped();
    pending.renameSync(outFile.path);
  } catch (_) {
    if (await pending.exists()) await pending.delete();
    rethrow;
  }
}

/// все локальные задачи делят один движок и очередь, но у каждой свой файл модели
class LocalLlmProvider implements LlmProvider {
  const LocalLlmProvider(this._engine, {required this.file, this.onStart});

  final Summarizer _engine;
  final String file;
  final void Function()? onStart;

  Future<String> summarize(
    List<String> lines, {
    required File outFile,
    void Function(String stage)? onProgress,
    void Function(String text)? onText,
    NotesStop? stop,
    NoteTemplate template = workMeetingTemplate,
    String system = _system,
  }) => _engine.summarize(
    lines,
    file: file,
    outFile: outFile,
    onProgress: onProgress,
    onText: onText,
    stop: stop,
    template: template,
    system: system,
  );

  @override
  Future<String> complete(
    String prompt, {
    required String system,
    required LlmTask task,
    void Function(String textSoFar)? onText,
    NotesStop? stop,
  }) {
    if (task == LlmTask.chat) {
      return _engine.answer(prompt, system: system, file: file, onStart: onStart, onText: onText, stop: stop);
    }
    return _engine._exclusive(() async {
      try {
        return await _engine._ask(
          prompt,
          system: system,
          maxOutputTokens: task == LlmTask.title ? 32 : _maxOutputTokens,
          temperature: task == LlmTask.title ? 0.2 : 0.3,
          onText: onText,
          stop: stop,
        );
      } finally {
        await _engine._locked(() async => _engine._backToGpu());
      }
    }, file: file);
  }
}

/// Держит модель загруженной между встречами: загрузка занимает секунды.
/// Один на всё приложение (app_globals): вторая копия Gemma (3,7 ГБ) не поместится
/// в память. Очередь двухуровневая:
/// - задачи заметок (заметки, заголовок) идут по одной ([_exclusive]) — выжимка после
///   записи подождёт, пока пересоздаются заметки другой встречи, и наоборот;
/// - сама модель занята одним запросом за раз ([_locked]); вопрос чата встаёт к ней
///   первым и проходит между частями заметок — ждёт не всех заметок, а одного запроса.
class Summarizer {
  Summarizer({
    required this.modelsDir,
    required this.cacheDir,
    this.staleCacheDirs = const [],
    String Function()? modelFile,
  }) : modelFile = modelFile ?? (() => gemmaModelFile);

  final String modelsDir;
  final String cacheDir;

  /// Файл выбранной модели в [modelsDir]. Читается в начале каждой задачи
  /// (заметки, заголовок): смена модели не переключает её посреди заметок.
  final String Function() modelFile;

  /// Модель текущей задачи и та, что загружена сейчас.
  String? _jobModel;
  String? _loadedModel;

  /// Кэши прежних версий (~2 ГБ) — удаляются при загрузке модели.
  final List<String> staleCacheDirs;
  LlmEngine? _engine;

  /// ZNAIKA_GEMMA_CPU=1 — всё на процессоре (самопроверка запасного пути).
  static final _forceCpu = Platform.environment['ZNAIKA_GEMMA_CPU'] == '1';

  /// Модель загружена на процессор: видеокарта не уложилась в таймаут.
  bool _onCpu = _forceCpu;

  /// Когда снова попробовать видеокарту. Таймауты на MacBook Air похожи на перегрев:
  /// после пары минут нагрузки видеокарта замедляется. Пока процессор считает,
  /// она остывает; не справилась снова — пауза вдвое длиннее.
  DateTime? _gpuRetryAt;
  Duration _gpuCooldown = _initialCooldown;
  static const _initialCooldown = Duration(seconds: 90);
  Future<void> _queue = Future.value();
  int _jobs = 0;

  /// Модель занята одним запросом за раз; чат — впереди частей заметок.
  final _model = ModelLock();

  Future<T> _locked<T>(Future<T> Function() body, {bool urgent = false, NotesStop? stop}) =>
      _model.run(body, urgent: urgent, stop: stop);

  Future<T> _exclusive<T>(Future<T> Function() job, {String? file}) {
    final selected = file ?? modelFile();
    _jobs++;
    final result = _queue.then((_) {
      _jobModel = selected;
      return job();
    }).whenComplete(() => _jobs--);
    _queue = result.then((_) {}, onError: (_) {});
    return result;
  }

  /// [file] — модель запроса (у чата своя, иначе — модель текущей задачи заметок).
  Future<LlmEngine> _ensureEngine([String? file]) async {
    final model = '$modelsDir/${file ?? _jobModel ?? modelFile()}';
    final existing = _engine;
    if (existing != null && _loadedModel == model) return existing;
    // Выбрали другую модель — прежнюю выгружаем: две в память не поместятся.
    existing?.dispose();
    _engine = null;
    if (!File(model).existsSync()) throw StateError('Модель не найдена: $model');
    await Directory(cacheDir).create(recursive: true);
    for (final stale in staleCacheDirs) {
      final dir = Directory(stale);
      if (await dir.exists()) await dir.delete(recursive: true);
    }
    _loadedModel = model;
    return _engine = await LlmEngine.load(
      modelPath: model,
      backend: _onCpu ? 'cpu' : 'gpu',
      maxTokens: _contextTokens,
      cacheDir: cacheDir,
    );
  }

  /// Один запрос к модели с запасным путём. На GPU LiteRT-LM ждёт каждую операцию
  /// видеокарты не дольше 20 с; когда видеокарта не успевает, запрос падает по
  /// таймауту, и модель на GPU после этого неработоспособна. Тогда она выгружается
  /// и запрос повторяется на процессоре: там медленнее, но ответ тот же.
  /// На GPU модель вернётся при следующих заметках.
  /// Ждёт модель ([_locked]); [urgent] — без очереди за частями заметок (чат),
  /// [onStart] — модель дошла до запроса, [file] — модель запроса.
  Future<String> _ask(
    String prompt, {
    String system = _system,
    int maxOutputTokens = _maxOutputTokens,
    double temperature = 0.3,
    void Function(String stage)? onProgress,
    void Function(String textSoFar)? onText,
    NotesStop? stop,
    bool urgent = false,
    void Function()? onStart,
    String? file,
  }) =>
      _locked(urgent: urgent, stop: stop, () {
        onStart?.call();
        return _askNow(
          prompt,
          system: system,
          maxOutputTokens: maxOutputTokens,
          temperature: temperature,
          onProgress: onProgress,
          onText: onText,
          stop: stop,
          file: file,
        );
      });

  Future<String> _askNow(
    String prompt, {
    required String system,
    required int maxOutputTokens,
    required double temperature,
    void Function(String stage)? onProgress,
    void Function(String textSoFar)? onText,
    NotesStop? stop,
    String? file,
  }) async {
    for (var attempt = 1;; attempt++) {
      if (stop?.stopped ?? false) throw const NotesStopped();
      final retryAt = _gpuRetryAt;
      if (_onCpu && !_forceCpu && retryAt != null && DateTime.now().isAfter(retryAt)) {
        logLine('Gemma: пробую снова видеокарту');
        _engine?.dispose();
        _engine = null;
        _onCpu = false;
        _gpuRetryAt = null;
      }
      final engine = await _ensureEngine(file);
      final buffer = StringBuffer();
      final watch = Stopwatch()..start();
      Duration? firstPiece;
      final inputTokens = engine.countTokens('$system\n$prompt');
      logLine('Gemma ${engine.backend}: запрос $inputTokens токенов (попытка $attempt)');
      // Вместо «Prefill input length exceeds available state entries» из LiteRT-LM. Только вход:
      // ответ, не поместившийся в остаток контекста, LiteRT-LM просто обрывает.
      if (inputTokens >= _contextTokens) {
        throw StateError('Запрос не помещается в модель: $inputTokens токенов при контексте $_contextTokens');
      }
      final done = Completer<String>();
      final subscription = engine
          .generate(prompt: prompt, system: system, maxOutputTokens: maxOutputTokens, temperature: temperature)
          .listen(
            (piece) {
              firstPiece ??= watch.elapsed;
              buffer.write(piece);
              onText?.call(buffer.toString());
            },
            onError: (Object e, StackTrace st) {
              if (!done.isCompleted) done.completeError(e, st);
            },
            onDone: () {
              if (!done.isCompleted) done.complete(buffer.toString());
            },
          );
      // Отмена подписки останавливает генерацию в LiteRT-LM.
      stop?.onStop = () {
        subscription.cancel();
        if (!done.isCompleted) done.completeError(const NotesStopped());
      };
      try {
        final answer = await done.future;
        logLine('Gemma ${engine.backend}: первый кусок через ${firstPiece?.inMilliseconds} мс, '
            'ответ ${answer.length} символов за ${watch.elapsedMilliseconds} мс');
        // ZNAIKA_LOG_ANSWERS=1 — полный ответ в журнал (разбор промптов).
        if (Platform.environment['ZNAIKA_LOG_ANSWERS'] == '1') logLine('Gemma ответ:\n$answer');
        return answer;
      } on NotesStopped {
        rethrow;
      } catch (e) {
        logLine('Gemma ${engine.backend}: ошибка через ${watch.elapsedMilliseconds} мс (попытка $attempt): $e');
        // После таймаута видеокарты модель на ней сломана: следующий запрос падает
        // с «buffer already has an outstanding map pending». Повторять на GPU
        // бесполезно — выгружаем и продолжаем на процессоре.
        final gpuBroken = e is LlmTimeout || '$e'.contains('outstanding map pending');
        if (_onCpu || !gpuBroken) rethrow;
        onProgress?.call('Видеокарта не успевает — пока продолжаю на процессоре…');
        _engine?.dispose();
        _engine = null;
        _onCpu = true;
        _gpuRetryAt = DateTime.now().add(_gpuCooldown);
        logLine('Gemma: на процессоре, видеокарта — снова через ${_gpuCooldown.inSeconds} с');
        _gpuCooldown *= 2;
      } finally {
        stop?.onStop = null;
      }
    }
  }

  /// После заметок на процессоре — выгрузить его модель: следующие пойдут снова на GPU.
  void _backToGpu() {
    _gpuRetryAt = null;
    _gpuCooldown = _initialCooldown;
    if (!_onCpu || _forceCpu) return;
    _engine?.dispose();
    _engine = null;
    _onCpu = false;
  }

  /// Пишет выжимку по строкам расшифровки «[мм:сс] Кто: текст».
  /// [onProgress] получает этап («Сжимаю часть 2/3…»), [onText] — выжимку по мере генерации.
  /// Результат сохраняется в [outFile].
  Future<String> summarize(
    List<String> lines, {
    String? file,
    required File outFile,
    void Function(String stage)? onProgress,
    void Function(String textSoFar)? onText,
    NotesStop? stop,
    NoteTemplate template = workMeetingTemplate,
    String system = _system,
  }) {
    if (_jobs > 0) onProgress?.call('Жду, пока Gemma допишет другие заметки…');
    return _exclusive(() async {
      if (stop?.stopped ?? false) throw const NotesStopped();
      try {
        return await _summarize(
          lines,
          outFile: outFile,
          onProgress: onProgress,
          onText: onText,
          stop: stop,
          template: template,
          system: system,
        );
      } finally {
        await _locked(() async => _backToGpu());
      }
    }, file: file);
  }

  Future<String> _summarize(
    List<String> lines, {
    required File outFile,
    void Function(String stage)? onProgress,
    void Function(String textSoFar)? onText,
    NotesStop? stop,
    required NoteTemplate template,
    required String system,
  }) async {
    onProgress?.call('Загрузка модели…');
    // Подсчёт токенов — тоже модель: между запросами её мог занять чат.
    final chunks = await _locked(stop: stop, () async => _splitByTokens(await _ensureEngine(), lines, _chunkTokens));
    final String source;
    if (chunks.length == 1) {
      source = _transcriptSource(chunks.single);
    } else {
      Future<String> ask(String prompt) => _ask(prompt, system: system, onProgress: onProgress, stop: stop);
      var parts = await _summarizeChunks(chunks, ask, onProgress);
      // Очень длинная встреча: заметки частей сами не помещаются в запрос — сжимаем их группами.
      while (parts.length > 1 &&
          await _locked(stop: stop, () async => (await _ensureEngine()).countTokens(parts.join('\n\n'))) >
              _chunkTokens) {
        final current = parts;
        final groups = await _locked(stop: stop, () async {
          final engine = await _ensureEngine();
          return groupForMerge(current, engine.countTokens, _chunkTokens);
        });
        parts = await _mergeGroups(groups, ask, onProgress);
      }
      source = _notesSource(parts);
    }

    final done = <String>[];
    final sections = template.usedSections;
    for (final (stage, prompt, titles) in [
      if (sections.isNotEmpty) ('Пишу выжимку…', _summaryPrompt(source, template), [for (final s in sections) s.title]),
      if (template.findTasks) ('Ищу задачи и открытые вопросы…', _actionsPrompt(source), taskSectionTitles),
    ]) {
      onProgress?.call(stage);
      final answer = await _ask(
        prompt,
        system: system,
        onProgress: onProgress,
        onText: (text) => onText?.call([...done, text].join('\n\n')),
        stop: stop,
      );
      done.add(cleanSummary(answer, sections: titles));
    }

    final summary = done.join('\n\n');
    await _saveSummary(outFile, summary, stop);
    return summary;
  }

  /// Модель сейчас отвечает на запрос — новый подождёт его (чат — только его).
  bool get busy => _model.busy;

  /// Ответ на вопрос в чате по встречам — без очереди за заметками: между их частями.
  /// [onStart] — модель дошла до вопроса, [onText] — ответ по мере генерации.
  /// «Остановить», пока вопрос ждёт, убирает его из очереди сразу.
  Future<String> answer(
    String prompt, {
    required String system,
    String? file,
    void Function()? onStart,
    void Function(String textSoFar)? onText,
    NotesStop? stop,
  }) async {
    try {
      return await _ask(
        prompt,
        system: system,
        maxOutputTokens: 1024,
        onText: onText,
        stop: stop,
        urgent: true,
        onStart: onStart,
        file: file ?? modelFile(),
      );
    } finally {
      // Заметки посреди работы (возможно, на процессоре после перегрева) — не вмешиваемся.
      if (_jobs == 0) await _locked(() async => _backToGpu());
    }
  }

  void dispose() {
    _engine?.dispose();
    _engine = null;
  }
}

/// Режет расшифровку на части не длиннее [limit] токенов, не разрывая реплики.
List<String> _splitByTokens(LlmEngine engine, List<String> lines, int limit) =>
    splitByTokens(lines, engine.countTokens, limit);

/// Заметки частей → группы для объединения, каждая — в один запрос. Групп всегда меньше,
/// чем заметок: если по [limit] вместе не помещается ни одна пара (каждая заметка больше
/// половины лимита — так пишет многословная E2B), — попарно. Пара заметок по ~2000 токенов
/// в контекст 8192 помещается, а их число за проход падает вдвое. Раньше в этом случае
/// объединение бросалось, и итоговый запрос получал все заметки сразу: «Input token ids are
/// too long … 12198 >= 8192» на E2B.
List<String> groupForMerge(List<String> parts, int Function(String) count, int limit) {
  final groups = splitByTokens(parts, count, limit, separator: '\n\n');
  if (groups.length < parts.length) return groups;
  return [
    for (var i = 0; i < parts.length; i += 2) parts.sublist(i, i + 2 > parts.length ? parts.length : i + 2).join('\n\n'),
  ];
}

/// Склеивает [items] по порядку в куски не длиннее [limit] токенов (по [count]), не разрывая
/// элементы; элемент длиннее лимита — отдельным куском.
List<String> splitByTokens(List<String> items, int Function(String) count, int limit, {String separator = '\n'}) {
  final chunks = <String>[];
  var current = <String>[];
  var size = 0;
  for (final line in items) {
    final tokens = count(line) + 1;
    if (current.isNotEmpty && size + tokens > limit) {
      chunks.add(current.join(separator));
      current = [];
      size = 0;
    }
    current.add(line);
    size += tokens;
  }
  if (current.isNotEmpty) chunks.add(current.join(separator));
  return chunks;
}
