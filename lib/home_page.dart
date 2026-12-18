import 'dart:async';
import 'dart:io';

import 'package:flutter/cupertino.dart' hide OverlayVisibilityMode;
import 'package:flutter/services.dart';
import 'package:macos_ui/macos_ui.dart';

import 'app_globals.dart';
import 'audio_retention.dart';
import 'chat_page.dart';
import 'chats.dart' show SavedChat;
import 'context_menu.dart';
import 'live_transcriber.dart';
import 'echo_filter.dart';
import 'llm_provider.dart';
import 'meeting_chat.dart';
import 'log.dart';
import 'meeting_model.dart';
import 'meeting_view.dart';
import 'meetings.dart';
import 'menu_bar.dart';
import 'model_manager.dart';
import 'model_manifest.dart';
import 'my_tasks.dart';
import 'my_tasks_page.dart';
import 'platform_files.dart';
import 'recorder_page.dart';
import 'settings_page.dart';
import 'speaker_emoji.dart';
import 'summarizer.dart';
import 'transcriber.dart';
import 'ui.dart';
import 'window_shell.dart';

/// Окно приложения (docs/spec/redesign.md): боковая панель разделов, колонка со списком встреч
/// и основная область — запись, выбранная встреча или «Спросить».
class HomePage extends StatefulWidget {
  const HomePage({
    super.key,
    this.startLive = LiveTranscriber.start,
    this.now = DateTime.now,
    this.lookingAtWindow = _lookingAtWindow,
  });

  /// Расшифровка на лету и часы записи — подменяются в тестах.
  final Future<LiveTranscriber> Function(String) startLive;
  final DateTime Function() now;

  /// Смотрят ли на окно: Znaika активна и окно на экране. Подменяется в тестах.
  final bool Function() lookingAtWindow;

  static bool _lookingAtWindow() => switch (WidgetsBinding.instance.lifecycleState) {
    null || AppLifecycleState.resumed => true,
    _ => false,
  };

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  MeetingStore get _store => meetingStore;

  /// Запись: ею управляют экран записи, меню «Встреча», список встреч и строка меню macOS.
  late final _recorder = RecorderController(
    store: _store,
    onRecorded: _processRecording,
    startLive: widget.startLive,
    now: widget.now,
    recordingOnScreen: () => _recorderOnScreen,
  );

  /// На экране — запись: не открыт ни раздел, ни встреча. Только тогда остановленная
  /// запись открывается сама; с другой встречи, чата или раздела она не уводит.
  bool get _recorderOnScreen => _settings == null && !_tasksOpen && !_chatShown && _selected == null;

  /// Иконка Znaika в строке меню macOS — если включена в настройках.
  RecordingMenuBar? _menuBar;
  bool _firstEnable = !menuBarSetting.enabled;

  void _updateMenuBar() {
    if (menuBarSetting.enabled) {
      _menuBar ??= RecordingMenuBar(_recorder, requestPermission: _firstEnable);
      _firstEnable = false;
    } else {
      _menuBar?.dispose();
      _menuBar = null;
    }
  }
  List<Meeting> _meetings = [];

  /// Список встреч прочитан хотя бы раз.
  bool _loaded = false;

  /// Выбранная встреча; null — экран записи или чат ([_chat]).
  Meeting? _selected;

  /// Открыт чат по встречам (когда встреча не выбрана).
  bool _chat = false;

  /// Открыт раздел «Мои задачи».
  bool _tasksOpen = false;

  /// Задачи из заметок всех встреч; число открытых — на пункте боковой панели.
  late final _myTasks = MyTasks(
    _store,
    userName: () => userName.name,
    // Отметка «выполнено» изменила summary.md: встреча перечитывается, файл экспорта — тоже.
    onSummaryChanged: (meeting) async {
      await _reload();
      await _autoExport(meeting.dir);
    },
  );

  /// «Прослушать» из задачи: MeetingView включает звук с этого момента.
  final _playRequests = ValueNotifier<({String path, Duration at})?>(null);

  /// Открыт раздел «Настройки» на этой вкладке; null — не открыт.
  SettingsTab? _settings;

  /// Последняя открытая вкладка настроек — на время работы приложения.
  SettingsTab _lastSettingsTab = SettingsTab.general;

  /// Сколько раз просили новый шаблон («Добавить шаблон…»): вкладка «Шаблоны» открывается с ним.
  ({int n, String id})? _templateRequest;

  /// Есть хоть одна обработанная встреча — чату есть о чём отвечать.
  bool _hasAnalyzed = false;

  /// Почему чат сейчас недоступен (подсказка на кнопке); null — доступен.
  String? get _chatUnavailable {
    if (!summaryModelChoice.ready) {
      final package = summaryModelChoice.effective.package;
      final state = modelManager.stateOf(package);
      final percent = (state.received * 100 / package.size).floor().clamp(
        0,
        100,
      );
      return state.status == PackageStatus.downloading ||
              state.status == PackageStatus.queued
          ? 'Чат заработает, когда скачается модель для заметок ($percent%).'
          : 'Чат заработает, когда будет скачана модель для заметок.';
    }
    if (!_hasAnalyzed) {
      return 'Чат заработает, когда появится первая обработанная встреча.';
    }
    return null;
  }

  /// Чат открыт и доступен (модель удалили, пока он был открыт, — показываем запись).
  bool get _chatShown => _chat && _settings == null && !_tasksOpen;

  /// Обработанная — с заметками или расшифровкой с речью, и уже не обрабатывается.
  Future<bool> _anyAnalyzed(List<Meeting> meetings) async {
    for (final m in meetings) {
      if (_notesJobs.containsKey(m.dir.path)) continue;
      if ((await m.readSummary() ?? '').isNotEmpty ||
          (await m.readTranscript()).isNotEmpty) {
        return true;
      }
    }
    return false;
  }

  void _onModelsChanged() => setState(() {});

  /// Экран записи открыт намеренно («Записать», строка идущей записи). Иначе, когда ничего
  /// не выбрано, открыта последняя встреча: пустого экрана записи между встречами нет.
  bool _recorderOpen = false;

  void _showRecorder() => setState(() {
    _recorderOpen = true;
    _selected = null;
    _chat = false;
    _settings = null;
    _tasksOpen = false;
  });

  /// «Спросить»: выбранная встреча остаётся — «Встречи» вернут к ней.
  void _showChat() => setState(() {
    _recorderOpen = false;
    _chat = true;
    _settings = null;
    _tasksOpen = false;
  });

  /// «Мои задачи»: выбранная встреча остаётся — «Встречи» вернут к ней.
  void _showTasks() => setState(() {
    _chat = false;
    _settings = null;
    _tasksOpen = true;
  });

  /// «Прослушать» в задаче: встреча открывается и звучит с момента [at].
  void _openAt(Meeting meeting, Duration at) {
    _open(meeting);
    _playRequests.value = (path: meeting.dir.path, at: at);
  }

  /// Встреча из списка или из источников ответа в чате.
  void _open(Meeting meeting) {
    // В списке — свежая версия (заголовок мог смениться после ответа).
    final current = _meetings.where((m) => m.dir.path == meeting.dir.path).firstOrNull;
    // Источник старого ответа: встречу с тех пор удалили.
    if (current == null && !meeting.dir.existsSync()) {
      unawaited(_showError('Встречи «${meeting.title}» больше нет', 'Её удалили. Ответ в чате остался как был.'));
      return;
    }
    setState(() {
      _recorderOpen = false;
      _selected = current ?? meeting;
      _chat = false;
      _settings = null;
      _tasksOpen = false;
    });
  }

  /// Открытый чат «Спросить» (ChatStore); null — новый.
  String? _chatId;

  /// Первый вопрос нового чата, пока ответа нет и чат не сохранён; null — вопросов нет.
  String? _chatDraft;

  /// «Новый» в списке чатов.
  final _newChatRequests = _Signal();

  void _onChatsChanged() => setState(() {});

  final _searchController = TextEditingController();
  final _searchFocus = FocusNode();
  Timer? _searchDebounce;
  String _query = '';

  /// Результаты поиска; null — поиска нет, показываем все встречи.
  List<SearchHit>? _hits;

  /// «Переименовать» из строки меню: MeetingView начинает правку заголовка.
  final _renameRequests = _Signal();

  /// «Найти в расшифровке» и встреча из «Поиска по встречам» — поиск по её расшифровке.
  final _findRequests = ValueNotifier<({String path, String query})?>(null);

  /// «Пометить момент» во встрече — на время её плеера.
  final _markRequests = _Signal();

  /// Идёт переименование: ⌘⌫ должен достаться полю ввода, а не «Удалить встречу».
  bool _renaming = false;

  /// Встречи, которые обрабатываются сейчас (только что записанные или с пересоздаваемыми
  /// заметками), по папке: этап и текст заметок по мере генерации. Хранятся здесь, а не
  /// в MeetingView: можно уйти к другой встрече или начать новую запись и вернуться.
  final _notesJobs = <String, NotesProgress>{};

  /// Кнопка «Остановить» для этих заметок.
  final _notesStops = <String, NotesStop>{};

  /// Собеседники встреч для строк списка, по папке. Читаются из расшифровок после
  /// каждого обновления списка.
  final _speakers = <String, List<String>>{};

  Future<void> _loadSpeakers(List<Meeting> meetings) async {
    final result = <String, List<String>>{};
    for (final m in meetings) {
      result[m.dir.path] = speakersOf(await m.readTranscript());
    }
    if (mounted) setState(() => _speakers..clear()..addAll(result));
  }

  /// Имена собеседников других встреч — подсказки в окне «Как зовут 🦊?»: имя и последняя
  /// встреча с ним. Встречи в списке — новые сверху, первая встреча с именем — последняя.
  Map<String, String> _knownSpeakers(Meeting except) {
    final known = <String, String>{};
    for (final m in _meetings) {
      if (m.dir.path == except.dir.path) continue;
      for (final s in _speakers[m.dir.path] ?? const <String>[]) {
        if (displaySpeaker(s) == s && s != meLabel && s != 'Собеседники') known.putIfAbsent(s, () => m.title);
      }
    }
    return known;
  }

  /// Собеседники в строке списка: имена через запятую, неназванные — эмодзи;
  /// одни неназванные — «🦊 🐻 без имён».
  List<String> _listSpeakers(Meeting meeting) {
    final speakers = _speakers[meeting.dir.path] ?? const [];
    final named = [for (final s in speakers) if (displaySpeaker(s) == s) s];
    final unnamed = [for (final s in speakers) if (displaySpeaker(s) != s) displaySpeaker(s)];
    return [
      ...named,
      if (unnamed.isNotEmpty) named.isEmpty ? '${unnamed.join(' ')} без имён' : unnamed.join(' '),
    ];
  }

  /// Стадия обработки для строки списка: «расшифровка», «ждёт модель», «пишутся заметки».
  static String _shortStage(String stage) => switch (stage.toLowerCase()) {
        final s when s.contains('расшифров') => 'расшифровка',
        final s when s.contains('скачива') || s.contains('ждёт') || s.contains('ожида') => 'ждёт модель',
        _ => 'пишутся заметки',
      };

  /// Заметки не написались — почему, по папке встречи. Показывается во встрече, а не окном:
  /// обработка идёт в фоне, и окно посреди другой работы мешало бы.
  final _notesErrors = <String, String>{};

  @override
  void initState() {
    super.initState();
    // Слушаем контроллер, а не onChanged: onChanged не приходит, когда поле очищают
    // кнопкой, и список остался бы отфильтрованным.
    _searchController.addListener(
      () => _onQueryChanged(_searchController.text),
    );
    _syncAndReload();
    // Пункт меню «Начать/Остановить запись» меняет название вместе с записью.
    // Запись уже идёт, когда окно только открылось (демо для скриншотов), — на экране она.
    if (_recorder.recording) _recorderOpen = true;
    _wasRecording = _recorder.recording;
    _recorder.addListener(_onRecordingChanged);
    beforeExit = _beforeExit;
    menuBarSetting.addListener(_updateMenuBar);
    _updateMenuBar();
    modelManager.addListener(_onModelsChanged);
    summaryModelChoice.addListener(_onModelsChanged);
    _myTasks.addListener(_onTasksChanged);
    // С новым именем «моими» становятся и задачи на это имя.
    userName.addListener(_onUserNameChanged);
    chatStore.addListener(_onChatsChanged);
    unawaited(chatStore.load());
    // Срок хранения звука сократили в настройках — убрать устаревший звук сразу; кроме того,
    // раз в сутки, если приложение не закрывают.
    audioRetention.addListener(_onRetentionChanged);
    _retentionTimer = Timer.periodic(const Duration(days: 1), (_) => unawaited(_removeExpiredAudio()));
  }

  Timer? _retentionTimer;

  void _onRetentionChanged() => unawaited(_removeExpiredAudio());

  /// Звук встреч старше срока хранения — в Корзину; заметки и расшифровка остаются.
  Future<void> _removeExpiredAudio() async {
    if (selftestMode) return;
    final removed = await removeExpiredAudio(
      _store,
      audioRetention.period.keep,
      moveToTrash: PlatformFiles.moveToTrash,
      skip: _notesJobs.keys.toSet(),
    );
    if (removed == 0 || !mounted) return;
    logLine('Звук убран по сроку хранения: $removed');
    audioRetention.removals.value++;
    await _reload();
  }

  void _onTasksChanged() => setState(() {});

  void _onUserNameChanged() => unawaited(_myTasks.reload(_meetings));

  /// Пункты меню и строки списка меняются вместе с записью. Экран не переключается:
  /// запись из строки меню macOS не уводит от открытой встречи или чата
  /// (docs/spec/menu-bar-recording.md); на экран записи ведут «Записать», ⌃⌥R и меню «Встреча».
  void _onRecordingChanged() {
    final started = _recorder.recording && !_wasRecording;
    _wasRecording = _recorder.recording;
    setState(() {
      // Запись началась, когда на окно не смотрели (Znaika не активна, окно спрятано или
      // свёрнуто), — значит, из строки меню во время звонка. Окно откроют уже ради неё:
      // во «Встречах» вместо последней встречи — запись. Раздел не меняется: чат или
      // настройки остаются, запись встретит при переходе во «Встречи». Если на окно
      // смотрят, экран не трогаем — человек мог читать встречу.
      if (started && !widget.lookingAtWindow()) {
        _recorderOpen = true;
        _selected = null;
      }
    });
    // Запись идёт, начинается или сохраняется — закрытие окна её не прерывает: окно
    // только прячется (MainFlutterWindow.close).
    final recording = _recorder.recording || _recorder.busy;
    if (recording != _recordingSent) {
      _recordingSent = recording;
      unawaited(_system('recording', recording));
    }
  }

  bool _recordingSent = false;
  bool _wasRecording = false;

  Future<T?> _system<T>(String method, [Object? arguments]) async {
    try {
      return await const MethodChannel('znaika/system').invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      return null; // тесты: нативной части нет
    }
  }

  /// Выход во время записи (⌘Q, Dock, «Завершить Znaika» в строке меню): спросить
  /// и сохранить встречу. Обработку прервёт выход — она продолжится при следующем запуске.
  Future<bool> _beforeExit() async {
    if (!_recorder.recording && !_recorder.busy) return true;
    if (await _system<bool>('confirmQuit') == false) return false;
    // Запись ещё запускается или уже сохраняется — дождаться.
    for (var i = 0; i < 100 && _recorder.busy; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    // Старт всё ещё ждёт — например, ответа на запрос доступа к микрофону. Выйти сейчас
    // значило бы бросить запись на полпути: выход отменяется, его можно повторить.
    if (_recorder.busy) {
      logLine('Выход отменён: запись ещё запускается');
      return false;
    }
    if (_recorder.canStop) {
      final result = await _recorder.stop(open: false);
      if (result.error case final error?) logLine('Выход: запись не остановилась: $error');
    }
    return true;
  }

  /// «Начать/Остановить запись» (⌃⌥R) из меню «Встреча»: начатая запись — на экране.
  /// [revision] — состояние, при котором строилось меню: устаревшая команда не выполняется.
  void _toggleRecording(int revision) {
    if (revision != _recorder.revision) return;
    if (_recorder.canStart) {
      _showRecorder();
      unawaited(_recorder.start(revision: revision));
    } else if (_recorder.canStop) {
      unawaited(_recorder.stop(revision: revision, open: _recorderOnScreen));
    }
  }

  /// Пауза или продолжение идущей записи — из списка встреч.
  void _togglePause() => unawaited(_recorder.paused ? _recorder.resume() : _recorder.pause());

  /// «Пометить момент» во время записи: правка подписи — на экране записи.
  void _markRecording() {
    if (_recorder.addMark() != null) _showRecorder();
  }

  /// «Записать» в боковой панели: экран «Новая встреча» с кнопкой «Начать запись» — запись
  /// не начинается от случайного щелчка. Идёт запись — кнопка просто возвращает к ней.
  /// Сразу начинает запись только ⌃⌥R.
  void _record() => _showRecorder();

  @override
  void dispose() {
    for (final stop in _notesStops.values) {
      stop.stop(interrupted: true);
    }
    _recorder.removeListener(_onRecordingChanged);
    menuBarSetting.removeListener(_updateMenuBar);
    if (beforeExit == _beforeExit) beforeExit = null;
    _menuBar?.dispose();
    modelManager.removeListener(_onModelsChanged);
    summaryModelChoice.removeListener(_onModelsChanged);
    _myTasks.removeListener(_onTasksChanged);
    userName.removeListener(_onUserNameChanged);
    chatStore.removeListener(_onChatsChanged);
    audioRetention.removeListener(_onRetentionChanged);
    _retentionTimer?.cancel();
    _newChatRequests.dispose();
    _myTasks.dispose();
    _playRequests.dispose();
    _recorder.dispose();
    _searchController.dispose();
    _searchFocus.dispose();
    _searchDebounce?.cancel();
    _renameRequests.dispose();
    _findRequests.dispose();
    _markRequests.dispose();
    super.dispose();
  }

  // MARK: действия со встречей

  Future<void> _rename(Meeting meeting, String title) async {
    await _store.rename(meeting, title);
    await _reload();
    await _autoExport(meeting.dir);
  }

  /// Раздел «Настройки» (⌘,): [tab] — на этой вкладке, null — на последней открытой.
  /// Запись при этом продолжается.
  void _openSettings([SettingsTab? tab]) => setState(() {
    _settings = _lastSettingsTab = tab ?? _lastSettingsTab;
    _tasksOpen = false;
  });

  /// «Изменить шаблоны…» в списке шаблонов встречи: вкладка «Шаблоны» на шаблоне [id].
  /// Шаблон встречи при этом не меняется.
  void _editTemplates(String id) => setState(() {
    _tasksOpen = false;
    _templateRequest = (n: (_templateRequest?.n ?? 0) + 1, id: id);
    _settings = _lastSettingsTab = SettingsTab.templates;
  });

  /// «Выгрузить все встречи» в папку автоэкспорта; сколько выгружено.
  Future<int> _exportAll() async {
    var count = 0;
    for (final meeting in [..._meetings]) {
      if (await autoExport.export(meeting, await _markdown(meeting), _store) != null) count++;
    }
    return count;
  }

  /// Встреча изменилась (обработана, переименована, новые заметки или имена) — обновить её
  /// файл в папке автоэкспорта, если он включён. Берётся свежая встреча из списка.
  Future<void> _autoExport(Directory dir) async {
    if (autoExport.folder == null) return;
    final meeting = _meetings.where((m) => m.dir.path == dir.path).firstOrNull;
    if (meeting == null) return;
    await autoExport.export(meeting, await _markdown(meeting), _store);
  }

  Future<void> _renameSpeaker(Meeting meeting, String from, String to) async {
    try {
      await _store.renameSpeaker(meeting, from, to);
    } catch (e) {
      if (mounted) {
        await _showError('Не удалось переименовать собеседника', '$e');
      }
    }
    await _reload();
    await _autoExport(meeting.dir);
  }

  /// модель заново пишет заметки по расшифровке - например, после того как собеседники
  /// получили имена. заголовок не меняется, его мог задать пользователь
  /// [onNotWritten] — заметки не пересозданы: остановили кнопкой или ошибка (не выход из
  /// приложения — тогда пересоздание продолжится при запуске).
  Future<void> _regenerateNotes(Meeting meeting, {Object? binding, VoidCallback? onNotWritten}) async {
    final key = meeting.dir.path;
    if (_notesJobs.containsKey(key)) return;
    var stage = 'Подготовка…';
    void update(NotesProgress progress) {
      if (mounted) setState(() => _notesJobs[key] = progress);
    }

    _notesErrors.remove(key);
    update(NotesProgress(stage));
    final stop = _notesStops[key] = NotesStop();
    try {
      final model = binding == null
          ? MeetingModel.current(summaryModelChoice)
          : MeetingModel.resume(summaryModelChoice, binding);
      if (model == null) {
        await _store.setProcessing(meeting.dir, false);
        throw unavailableModel;
      }
      await model.regenerate(
        _store,
        meeting,
        template: noteTemplates.resolve(await meeting.noteTemplateId()),
        userName: userName.name,
        onProgress: (s) => update(NotesProgress(stage = s)),
        onText: (text) => update(NotesProgress(stage, text)),
        stop: stop,
      );
      _store.setNotesModel(meeting.dir, model.name);
    } on NotesStopped {
      // Остановили кнопкой: прежние заметки и пометка «устарели» остаются.
      logLine('Пересоздание заметок остановлено: ${meeting.dir.path}');
      if (!stop.interrupted) onNotWritten?.call();
    } catch (e) {
      logLine('Пересоздание заметок не удалось: $e');
      onNotWritten?.call();
      if (selftestMode) {
        stdout.writeln('SELFTEST regenerate error: $e');
        exit(1);
      }
      _notesErrors[key] = '$e';
    } finally {
      _notesStops.remove(key);
      if (mounted) setState(() => _notesJobs.remove(key));
    }
    await _reload();
    await _autoExport(meeting.dir);
  }

  /// Только что записанная встреча: открывается сразу, а расшифровка, заметки и
  /// заголовок дописываются в фоне — тем временем можно записывать следующую.
  /// [open] — открыть встречу (только что записанную; продолжение после запуска — нет).
  Future<void> _processRecording(
    RecordedMeeting recorded, {
    bool open = true,
  }) async {
    final key = recorded.dir.path;
    if (_notesJobs.containsKey(key)) return;
    var stage = 'Расшифровка…';
    void update(NotesProgress progress) {
      if (mounted) setState(() => _notesJobs[key] = progress);
    }

    update(NotesProgress(stage));
    final stop = _notesStops[key] = NotesStop();
    // Встреча с «Без названия» в заголовке уже в базе — открываем её.
    await _reload(open: open ? key : null);
    var title = '';
    var interrupted = false;
    // Название, вписанное во время записи, модель не трогает.
    Future<String?> ownTitle() async => switch (await Meeting.titleOf(recorded.dir)) {
      final t? when t.trim().isNotEmpty && !isUntitled(t) => t,
      _ => null,
    };
    final titled = await ownTitle() != null;
    try {
      final lines = await recorded.transcribe();
      if (lines.isEmpty) {
        title = 'Встреча без речи';
      } else if (recorded.summarize && !stop.stopped) {
        await _reload();
        update(NotesProgress(stage = 'Подготовка…'));
        // Шаблон, выбранный во время записи, или шаблон по умолчанию — встреча его запоминает.
        final template = noteTemplates.resolve(await Meeting.noteTemplateIdOf(recorded.dir));
        _store.setNoteTemplate(recorded.dir, template.id);
        title = await generateRecordedNotes(
          recorded.model,
          lines,
          template: template,
          userName: userName.name,
          marks: await Meeting.marksOf(recorded.dir),
          outFile: File('$key/summary.md'),
          savedSummary: await recorded.readSavedSummary?.call(),
          onProgress: (s) => update(NotesProgress(stage = s)),
          onText: (text) => update(NotesProgress(stage, text)),
          onTitleError: (error) => logLine('Заголовок не получился: $error'),
          stop: stop,
          writeTitle: !titled,
        );
        if (recorded.model case final model?) _store.setNotesModel(recorded.dir, model.name);
      }
    } on NotesStopped {
      logLine('Заметки к новой встрече остановлены: $key');
    } catch (e) {
      logLine('Обработка встречи не удалась ($key): $e');
      if (selftestMode) stdout.writeln('SELFTEST error: $e');
      _notesErrors[key] = '$e';
    } finally {
      _notesStops.remove(key);
      // Окно закрыли посреди обработки (приложение выходит) — пометка остаётся,
      // при следующем запуске обработка продолжится.
      interrupted = !mounted;
    }
    if (interrupted) return;
    // Название вписали — во время записи или пока шла обработка — оно и остаётся.
    title = await ownTitle() ?? title;
    // Пустой заголовок — первая фраза заметок (или «Встреча без заметок»).
    await _store.finish(recorded.dir, title: title);
    await _store.setProcessing(recorded.dir, false);
    // Расшифровка есть — WAV для неё больше не нужны: сжимаем в audio.m4a для прослушивания.
    // Нет — оставляем как есть, чтобы встречу можно было обработать заново.
    if (await File('$key/transcript.md').exists()) {
      await _store.archiveAudio(recorded.dir);
    }
    if (mounted) setState(() => _notesJobs.remove(key));
    await _reload();
    await _autoExport(recorded.dir);
  }

  /// Обработку прервало закрытие приложения — продолжаем с того, что успело сохраниться:
  /// есть transcript.md — сразу заметки, нет — расшифровка файлов записи.
  Future<void> _resumeUnfinished() async {
    for (final meeting in await _store.unfinished()) {
      if (!mounted) return;
      logLine('Продолжаю обработку встречи: ${meeting.dir.path}');
      final pending = await _store.pendingProcessing(meeting.dir);
      if (!mounted) return;
      if (pending == null) continue;
      if (pending.operation == ProcessingOperation.regenerate) {
        await _regenerateNotes(meeting, binding: pending.binding);
        continue;
      }
      final summarize = pending.operation == ProcessingOperation.summarize;
      final model = summarize ? MeetingModel.resume(summaryModelChoice, pending.binding) : null;
      await summaryModelChoice.keepDownloadFor(model?.local, () => _processRecording(
        RecordedMeeting(
          dir: meeting.dir,
          summarize: summarize,
          model: model,
          readSavedSummary: meeting.readSummary,
          transcribe: () async {
            if (await meeting.transcriptFile.exists()) {
              return meeting.readTranscript();
            }
            final transcript = await transcribeRecording(
              recordingDir: meeting.dir.path,
              modelsDir: modelsDir,
            );
            return [for (final u in transcript.utterances) u.line];
          },
        ),
        open: false,
      ));
    }
  }

  /// Встречи, записанные до сжатия звука (WAV лежат после обработки), — сжать в фоне.
  Future<void> _archiveOldAudio() async {
    for (final dir in await _store.unarchived(skip: _notesJobs.keys.toSet())) {
      if (!mounted) return;
      if (await _store.archiveAudio(dir)) logLine('Звук сжат: ${dir.path}');
    }
    await _reload();
  }

  /// Встреча в Markdown для экспорта — с эмодзи собеседников, как на экране.
  Future<String> _markdown(Meeting meeting) async => withSpeakerEmoji(meetingMarkdown(
    meeting,
    summary: await meeting.readSummary(),
    transcript: await meeting.readTranscript(),
  ));

  Future<void> _export(Meeting meeting) async {
    try {
      await PlatformFiles.saveText(
        suggestedName: exportFileName(meeting),
        text: await _markdown(meeting),
      );
    } catch (e) {
      if (mounted) await _showError('Не удалось экспортировать встречу', '$e');
    }
  }

  /// Звук встречи — копией через панель «Сохранить» («2026-10-14 Планёрка.m4a»).
  Future<void> _saveAudio(Meeting meeting) async {
    try {
      await PlatformFiles.saveCopy(
        suggestedName: exportFileName(meeting, extension: 'm4a'),
        source: meeting.audioFile,
      );
    } catch (e) {
      if (mounted) await _showError('Не удалось сохранить запись', '$e');
    }
  }

  /// Заметки в буфер обмена (Markdown); если заметок нет — расшифровка.
  /// Расшифровка в буфер обмена — как на экране, с эмодзи и именами собеседников.
  Future<void> _copyTranscript(Meeting meeting) async {
    final transcript = await meeting.readTranscript();
    if (transcript.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: transcriptForCopy(transcript)));
  }

  Future<void> _copyNotes(Meeting meeting) async {
    final summary = await meeting.readSummary();
    final text = (summary != null && summary.isNotEmpty)
        ? '# ${meeting.title}\n\n${withSpeakerEmoji(summary)}'
        : await _markdown(meeting);
    await Clipboard.setData(ClipboardData(text: text));
  }

  Future<void> _confirmDelete(Meeting meeting) async {
    // Gemma допишет summary.md в папку, которая уже в Корзине.
    if (_notesJobs.containsKey(meeting.dir.path)) {
      return _showError(
        'Встреча ещё обрабатывается',
        'Удалить её можно, когда заметки будут готовы. Чтобы не ждать, нажмите «Остановить».',
      );
    }
    // Задачи встречи на мне, и открытые, и выполненные: «Мои задачи» показывают и те и другие.
    final mine = _myTasks.tasks.where((t) => t.meeting.dir.path == meeting.dir.path).length;
    final confirmed = await showMacosAlertDialog<bool>(
      context: context,
      builder: (context) => DestructiveDialog(
        child: MacosAlertDialog(
        appIcon: const MacosIcon(CupertinoIcons.trash, size: 48),
        title: Text(
          'Удалить встречу «${meeting.title}»?',
          textAlign: TextAlign.center,
        ),
        message: Text(
          [
            'Запись, расшифровка и заметки будут перемещены в Корзину.',
            switch (mine) {
              0 => null,
              1 => 'Ваша задача из этой встречи пропадёт из «Моих задач».',
              _ => 'Ваши задачи из этой встречи пропадут из «Моих задач».',
            },
          ].nonNulls.join(' '),
          textAlign: TextAlign.center,
        ),
        primaryButton: PushButton(
          controlSize: ControlSize.large,
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Удалить'),
        ),
        secondaryButton: PushButton(
          controlSize: ControlSize.large,
          secondary: true,
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Отменить'),
        ),
      ),
      ),
    );
    if (confirmed != true || !mounted) return;
    // После удаления — соседняя встреча (следующая в списке или предыдущая).
    final index = _meetings.indexWhere((m) => m.dir.path == meeting.dir.path);
    final rest = [..._meetings]..removeAt(index);
    final next = rest.isEmpty ? null : rest[index.clamp(0, rest.length - 1)];
    try {
      await _store.delete(meeting, moveToTrash: PlatformFiles.moveToTrash);
    } catch (e) {
      if (mounted) await _showError('Не удалось удалить встречу', '$e');
      return;
    }
    _selected = next;
    await _reload();
  }

  /// «Пересоздать заметки» из меню: прежние заметки пропадут, вернуть их нельзя — сначала
  /// спросить. Заметок ещё нет — писать сразу.
  Future<void> _confirmRegenerate(Meeting meeting) async {
    final summary = await meeting.readSummary();
    if (!mounted) return;
    if (summary != null && summary.trim().isNotEmpty) {
      final confirmed = await showMacosAlertDialog<bool>(
        context: context,
        builder: (context) => MacosAlertDialog(
          appIcon: const MacosIcon(CupertinoIcons.arrow_clockwise, size: 48),
          title: const Text('Пересоздать заметки?', textAlign: TextAlign.center),
          message: Text(
            '${summaryModelChoice.name} напишет заметки по расшифровке заново, '
            'нынешние пропадут. Имена собеседников и отметки задач сохранятся.',
            textAlign: TextAlign.center,
          ),
          primaryButton: PushButton(
            controlSize: ControlSize.large,
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Пересоздать'),
          ),
          secondaryButton: PushButton(
            controlSize: ControlSize.large,
            secondary: true,
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Отменить'),
          ),
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    await _regenerateNotes(meeting);
  }

  Future<void> _showError(String title, String message) =>
      showMacosAlertDialog<void>(
        context: context,
        builder: (context) => MacosAlertDialog(
          appIcon: MacosIcon(
            CupertinoIcons.exclamationmark_triangle,
            size: 48,
            color: MacosColors.systemOrangeColor.resolveFrom(context),
          ),
          title: Text(title, textAlign: TextAlign.center),
          message: Text(message, textAlign: TextAlign.center),
          primaryButton: PushButton(
            controlSize: ControlSize.large,
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('OK'),
          ),
        ),
      );

  void _stopNotes(Meeting meeting) {
    _notesStops[meeting.dir.path]?.stop();
    try {
      _store.clearProcessingSync(meeting.dir);
    } on FileSystemException {
      unawaited(_showError(
        'Не удалось сохранить отмену',
        'Обработка остановлена, но после перезапуска может возобновиться. Не закрывайте приложение до завершения расшифровки.',
      ));
    }
  }

  MeetingActions _actionsFor(Meeting meeting) => MeetingActions(
    rename: (title) => _rename(meeting, title),
    renameSpeaker: (from, to) => _renameSpeaker(meeting, from, to),
    regenerateNotes: _notesJobs.containsKey(meeting.dir.path)
        ? null
        : () => _confirmRegenerate(meeting),
    editTemplates: _editTemplates,
    chooseTemplate: _notesJobs.containsKey(meeting.dir.path)
        ? null
        : (template) async {
            // Шаблон запоминается до пересоздания: прервётся выходом — продолжится им же.
            // Остановили или ошибка — заметки прежние, и шаблон возвращается прежний.
            final previous = await meeting.noteTemplateId();
            _store.setNoteTemplate(meeting.dir, template.id);
            await _reload(); // строка шаблона сразу показывает выбранный
            await _regenerateNotes(meeting, onNotWritten: () => _store.setNoteTemplate(meeting.dir, previous));
          },
    stopNotes: () => _stopNotes(meeting),
    export: () => _export(meeting),
    saveAudio: () => _saveAudio(meeting),
    copyNotes: () => _copyNotes(meeting),
    copyTranscript: () => _copyTranscript(meeting),
    delete: () => _confirmDelete(meeting),
    reveal: () => PlatformFiles.reveal(meeting.dir),
    setTaskDone: _myTasks.setDone,
  );

  /// Контекстное меню встречи в списке — те же действия, что в меню ⋯ встречи.
  List<ContextMenuEntry?> _meetingMenu(Meeting meeting) {
    final actions = _actionsFor(meeting);
    final busy = _notesJobs.containsKey(meeting.dir.path);
    final hasTranscript = meeting.transcriptFile.existsSync();
    final hasNotes = meeting.summaryFile.existsSync();
    return [
      (
        label: 'Переименовать',
        onTap: _renaming
            ? null
            : () {
                _open(meeting);
                // Переименование — в заголовке открытой встречи: после кадра она уже на экране.
                WidgetsBinding.instance.addPostFrameCallback((_) => _renameRequests.fire());
              },
      ),
      (label: 'Пересоздать заметки', onTap: hasTranscript ? actions.regenerateNotes : null),
      null,
      (label: 'Скопировать заметки', onTap: hasNotes && !busy ? actions.copyNotes : null),
      (label: 'Скопировать расшифровку', onTap: hasTranscript ? actions.copyTranscript : null),
      (label: 'Экспортировать…', onTap: actions.export),
      (label: 'Показать в Finder', onTap: actions.reveal),
      null,
      (label: 'Удалить встречу…', onTap: _renaming ? null : actions.delete),
    ];
  }

  /// Контекстное меню идущей записи.
  List<ContextMenuEntry?> _recordingMenu(RecordingStatus status) => [
    (label: status.paused ? 'Продолжить запись' : 'Пауза', onTap: _recorder.busy ? null : _togglePause),
    (label: 'Пометить момент', onTap: status.paused ? null : _markRecording),
    null,
    (
      label: 'Остановить запись',
      onTap: _recorder.canStop ? () => unawaited(_recorder.stop(open: _recorderOnScreen)) : null,
    ),
  ];

  /// Контекстное меню чата: удалить. Открытый чат после удаления сменяется новым.
  List<ContextMenuEntry?> _chatMenu(SavedChat chat) => [
    (
      label: 'Удалить чат…',
      onTap: () async {
        if (!await confirmDeleteChat(context, chat) || !mounted) return;
        if (_chatId == chat.id) _newChatRequests.fire();
      },
    ),
  ];

  /// Строка меню macOS: меню приложения, «Встреча» с горячими клавишами, «Окно».
  List<PlatformMenuItem> _menus() {
    final revision = _recorder.revision;
    final selected = _selected;
    VoidCallback? forSelected(void Function(Meeting m) action) =>
        selected == null ? null : () => action(selected);
    return [
      PlatformMenu(
        label: 'Znaika',
        menus: [
          PlatformMenuItemGroup(
            members: [
              // Своё окно «О приложении» вместо стандартного пункта — с автором.
              PlatformMenuItem(
                label: 'О приложении Znaika',
                onSelected: () =>
                    const MethodChannel('znaika/system')
                        .invokeMethod<void>('showAbout'),
              ),
            ],
          ),
          PlatformMenuItemGroup(
            members: [
              PlatformMenuItem(
                label: 'Настройки…',
                shortcut: const SingleActivator(LogicalKeyboardKey.comma, meta: true),
                onSelected: _openSettings,
              ),
            ],
          ),
          PlatformMenuItemGroup(
            members: [
              PlatformProvidedMenuItem(
                type: PlatformProvidedMenuItemType.servicesSubmenu,
              ),
            ],
          ),
          PlatformMenuItemGroup(
            members: [
              PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.hide),
              PlatformProvidedMenuItem(
                type: PlatformProvidedMenuItemType.hideOtherApplications,
              ),
              PlatformProvidedMenuItem(
                type: PlatformProvidedMenuItemType.showAllApplications,
              ),
            ],
          ),
          PlatformMenuItemGroup(
            members: [
              PlatformProvidedMenuItem(type: PlatformProvidedMenuItemType.quit),
            ],
          ),
        ],
      ),
      PlatformMenu(
        label: 'Встреча',
        menus: [
          PlatformMenuItemGroup(
            members: [
              // ⌃⌥R — то же сочетание, что позже заработает из любого приложения.
              PlatformMenuItem(
                label: _recorder.recording ? 'Остановить запись' : 'Начать запись',
                shortcut: const SingleActivator(
                  LogicalKeyboardKey.keyR,
                  control: true,
                  alt: true,
                ),
                onSelected: _recorder.canStart || _recorder.canStop ? () => _toggleRecording(revision) : null,
              ),
              // Идёт запись — пометка на её текущее время; иначе — на время плеера встречи.
              PlatformMenuItem(
                label: 'Пометить момент',
                shortcut: const SingleActivator(
                  LogicalKeyboardKey.keyM,
                  control: true,
                  alt: true,
                ),
                onSelected: _recorder.recording
                    ? _markRecording
                    : selected == null || _recorderOpen
                    ? null
                    : _markRequests.fire,
              ),
              PlatformMenuItem(
                label: 'Найти встречу',
                shortcut: const SingleActivator(
                  LogicalKeyboardKey.keyF,
                  meta: true,
                ),
                onSelected: _focusSearch,
              ),
              PlatformMenuItem(
                label: 'Найти в расшифровке',
                shortcut: const SingleActivator(
                  LogicalKeyboardKey.keyF,
                  meta: true,
                  alt: true,
                ),
                onSelected: forSelected((m) => _findRequests.value = (path: m.dir.path, query: '')),
              ),
            ],
          ),
          PlatformMenuItemGroup(
            members: [
              PlatformMenuItem(
                label: 'Переименовать',
                onSelected: forSelected((_) => _renameRequests.fire()),
              ),
              PlatformMenuItem(
                label: 'Экспортировать…',
                shortcut: const SingleActivator(
                  LogicalKeyboardKey.keyE,
                  meta: true,
                ),
                onSelected: forSelected(_export),
              ),
              PlatformMenuItem(
                label: 'Пересоздать заметки',
                onSelected:
                    selected == null ||
                        _notesJobs.containsKey(selected.dir.path)
                    ? null
                    : () => _confirmRegenerate(selected),
              ),
              PlatformMenuItem(
                label: 'Скопировать заметки',
                shortcut: const SingleActivator(
                  LogicalKeyboardKey.keyC,
                  meta: true,
                  shift: true,
                ),
                onSelected: forSelected(_copyNotes),
              ),
              PlatformMenuItem(
                label: 'Скопировать расшифровку',
                shortcut: const SingleActivator(
                  LogicalKeyboardKey.keyC,
                  meta: true,
                  alt: true,
                ),
                onSelected: forSelected(_copyTranscript),
              ),
            ],
          ),
          PlatformMenuItemGroup(
            members: [
              // ⌘⌫ — как «Переместить в Корзину» в Finder; удаление всё равно подтверждается.
              PlatformMenuItem(
                label: 'Удалить встречу…',
                shortcut: const SingleActivator(
                  LogicalKeyboardKey.backspace,
                  meta: true,
                ),
                onSelected: _renaming ? null : forSelected(_confirmDelete),
              ),
            ],
          ),
        ],
      ),
      const PlatformMenu(
        label: 'Окно',
        menus: [
          PlatformMenuItemGroup(
            members: [
              PlatformProvidedMenuItem(
                type: PlatformProvidedMenuItemType.minimizeWindow,
              ),
              PlatformProvidedMenuItem(
                type: PlatformProvidedMenuItemType.zoomWindow,
              ),
              PlatformProvidedMenuItem(
                type: PlatformProvidedMenuItemType.toggleFullScreen,
              ),
            ],
          ),
          PlatformMenuItemGroup(
            members: [
              PlatformProvidedMenuItem(
                type: PlatformProvidedMenuItemType.arrangeWindowsInFront,
              ),
            ],
          ),
        ],
      ),
    ];
  }

  /// «Найти встречу» (⌘F): раздел «Встречи» и курсор в поиске.
  void _focusSearch() {
    _focusMeetings();
    _searchFocus.requestFocus();
  }

  /// Поиск по мере ввода: пауза 200 мс, чтобы не искать на каждую букву.
  void _onQueryChanged(String query) {
    // Контроллер сообщает и о смене выделения — текст при этом тот же.
    if (query.trim() == _query && _searchDebounce?.isActive != true) return;
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 200), () {
      _query = query.trim();
      _runSearch();
    });
  }

  Future<void> _runSearch() async {
    final query = _query;
    final hits = query.isEmpty ? null : await _store.search(query);
    // Пока искали, запрос мог измениться — тогда этот результат уже не нужен.
    if (!mounted || query != _query) return;
    setState(() => _hits = hits);
  }

  /// При запуске база сверяется с папками на диске.
  Future<void> _syncAndReload() async {
    final changes = await _store.sync();
    if (changes.added > 0 || changes.removed > 0) {
      stdout.writeln(
        'Индекс встреч: добавлено ${changes.added}, удалено ${changes.removed}',
      );
    }
    await _reload();
    // После продолжения прерванной обработки — сжать WAV встреч, записанных до сжатия звука.
    // Затем — убрать звук встреч старше срока хранения.
    if (!selftestMode) {
      unawaited(_resumeUnfinished().then((_) => _archiveOldAudio()).then((_) => _removeExpiredAudio()));
    }
    // ZNAIKA_ASK=<вопрос>[|<уточнение>…] — спросить чат по встречам, вывести ответы и выйти.
    final ask = Platform.environment['ZNAIKA_ASK'];
    if (ask != null) {
      // ZNAIKA_ASK_DELAY=N — спросить через N с (например, посреди ZNAIKA_RESUMMARIZE).
      final delay = int.tryParse(Platform.environment['ZNAIKA_ASK_DELAY'] ?? '') ?? 0;
      await Future<void>.delayed(Duration(seconds: delay));
      final history = <ChatTurn>[];
      MeetingModel? previousModel;
      for (final question in ask.split('|')) {
        final model = MeetingModel.current(summaryModelChoice);
        if (previousModel != null && !previousModel.sameChatProvider(model)) history.clear();
        previousModel = model;
        final watch = Stopwatch()..start();
        final sources = await findChatSources(
          _store,
          question,
          previous: history.isEmpty
              ? const []
              : [for (final s in history.last.sources) s.meeting],
        );
        stdout.writeln('SELFTEST вопрос: $question');
        for (final (i, s) in sources.indexed) {
          stdout.writeln(
            'SELFTEST [${i + 1}] ${s.meeting.title} (${s.lines.length} реплик)',
          );
        }
        final answer = await model.provider().complete(
          chatPrompt(question, sources, history, DateTime.now()),
          system: chatSystemPrompt(userName.name),
          task: LlmTask.chat,
        );
        stdout.writeln(
          'SELFTEST ответ за ${watch.elapsedMilliseconds} мс:\n$answer\n',
        );
        history.add(ChatTurn(question, answer, sources));
      }
      await stdout.flush();
      exit(0);
    }
    // ZNAIKA_REGENERATE=<папка встречи> — открыть встречу и нажать «Пересоздать
    // заметки» в окне (с отрисовкой текста по мере генерации, как у пользователя).
    final regenerate = Platform.environment['ZNAIKA_REGENERATE'];
    if (regenerate != null && mounted) {
      final meeting = _meetings
          .where((m) => m.dir.path == Directory(regenerate).path)
          .firstOrNull;
      if (meeting == null) {
        stdout.writeln('SELFTEST regenerate: встреча не найдена');
        exit(1);
      }
      setState(() => _selected = meeting);
      final watch = Stopwatch()..start();
      await _regenerateNotes(meeting);
      stdout.writeln(
        'SELFTEST regenerate done in ${watch.elapsedMilliseconds} ms',
      );
      exit(0);
    }
  }

  /// [open] — папка встречи, которую надо открыть (только что записанная).
  Future<void> _reload({String? open}) async {
    final meetings = await _store.list();
    if (!mounted) return;
    setState(() {
      _meetings = meetings;
      _loaded = true;
      if (open != null) {
        _recorderOpen = false;
        _chat = false;
      }
      final target = open ?? _selected?.dir.path;
      // Выбранная встреча могла обновиться (например, получила заголовок). Её удалили или
      // ничего не выбрано — открыта последняя, если не открыта запись или чат.
      _selected = (target == null ? null : meetings.where((m) => m.dir.path == target).firstOrNull) ??
          (_recorderOpen ? null : meetings.firstOrNull);
    });
    unawaited(_myTasks.reload(meetings));
    unawaited(_loadSpeakers(meetings));
    // Список — сразу; доступность чата — после чтения файлов встреч.
    unawaited(
      _anyAnalyzed(meetings).then((analyzed) {
        if (mounted && analyzed != _hasAnalyzed) {
          setState(() => _hasAnalyzed = analyzed);
        }
      }),
    );
    if (_query.isNotEmpty) await _runSearch();
  }

  @override
  Widget build(BuildContext context) {
    return PlatformMenuBar(menus: _menus(), child: _window(context));
  }

  Widget _window(BuildContext context) {
    return MacosWindow(
      child: WindowShell(
        layout: panelLayout,
        sidebar: _sidebar,
        list: switch (_settings) {
          final tab? => SettingsTabList(selected: tab, onSelect: _openSettings),
          // Сохранённых чатов нет — колонка не нужна, новый чат на всю ширину.
          _ when _chatShown => chatStore.chats.isEmpty ? null : _chatList(context),
          // У «Моих задач» список — в основной области.
          _ when _tasksOpen => null,
          // Встреч ещё нет — колонка не нужна: пустой экран «Запишите первую встречу».
          _ when _meetings.isEmpty && !_recorder.recording && _hits == null && _loaded => null,
          _ => _meetingList(context),
        },
        // Экран записи не пересоздаётся: запись идёт, пока смотришь прошлые встречи.
        main: _pages(
          _settings != null ? 3 : (_tasksOpen ? 4 : (_chatShown ? 1 : (_selected != null ? 2 : 0))),
          [
            RecorderPage(
              controller: _recorder,
              onEditTemplates: _editTemplates,
              firstMeeting: _meetings.isEmpty,
            ),
            // Тоже не пересоздаётся: переписка остаётся, пока смотришь встречи. Чату не о чем
            // отвечать или нечем — пустой экран с объяснением.
            ChatPage(
              onOpenMeeting: _open,
              onOpenTasks: _showTasks,
              chatId: _chatId,
              onChatChanged: (id) => setState(() {
                _chatId = id;
                _chatDraft = null;
              }),
              onDraftChanged: (question) => setState(() => _chatDraft = question),
              newChatRequests: _newChatRequests,
              unavailable: switch (_chatUnavailable) {
                final why? => _ChatUnavailable(reason: why, noMeetings: !_hasAnalyzed),
                _ => null,
              },
            ),
            if (_selected != null)
              MeetingView(
                meeting: _selected!,
                actions: _actionsFor(_selected!),
                notesProgress: _notesJobs[_selected!.dir.path],
                notesError: _notesErrors[_selected!.dir.path],
                knownSpeakers: _knownSpeakers(_selected!),
                renameRequests: _renameRequests,
                playRequests: _playRequests,
                findRequests: _findRequests,
                markRequests: _markRequests,
                onEditingChanged: (editing) =>
                    setState(() => _renaming = editing),
              )
            else
              const SizedBox.shrink(),
            if (_settings case final tab?)
              SettingsPage(tab: tab, exportAll: _exportAll, templateRequest: _templateRequest)
            else
              const SizedBox.shrink(),
            // Только открытый: скрытый раскладывался бы в узкой области рядом со списком встреч.
            if (_tasksOpen)
              MyTasksPage(
                tasks: _myTasks,
                onOpenMeeting: _open,
                onPlay: _openAt,
                onSetName: () => _openSettings(SettingsTab.general),
              )
            else
              const SizedBox.shrink(),
          ],
        ),
      ),
    );
  }

  /// Страницы основной области: видна одна, остальные сохраняют состояние, а их
  /// анимации (индикаторы загрузки, часы записи) стоят, пока страница скрыта.
  static Widget _pages(int index, List<Widget> children) => IndexedStack(
        index: index,
        children: [
          for (final (i, child) in children.indexed) TickerMode(enabled: i == index, child: child),
        ],
      );

  /// Боковая панель разделов; rail — полоса иконок.
  Widget _sidebar(BuildContext context, bool rail) {
    return SectionSidebar(
      rail: rail,
      record: ValueListenableBuilder(
        valueListenable: _recorder.ongoing,
        builder: (context, status, _) => SidebarRecordButton(
          rail: rail,
          recording: status != null,
          paused: status?.paused ?? false,
          elapsed: status?.elapsed,
          onPressed: _record,
        ),
      ),
      items: [
        NavItem(
          rail: rail,
          icon: CupertinoIcons.calendar,
          label: 'Встречи',
          selected: !_chatShown && _settings == null && !_tasksOpen,
          onTap: () => _focusMeetings(),
        ),
        NavItem(
          rail: rail,
          icon: CupertinoIcons.checkmark_square,
          label: 'Мои задачи',
          selected: _tasksOpen,
          badge: switch (_myTasks.openCount) {
            0 => null,
            final n => '$n',
          },
          onTap: _showTasks,
        ),
        NavItem(
          rail: rail,
          icon: CupertinoIcons.chat_bubble,
          label: 'Спросить',
          selected: _chatShown,
          onTap: _showChat,
        ),
      ],
      bottom: [
        NavItem(
          rail: rail,
          icon: CupertinoIcons.gear,
          label: 'Настройки',
          selected: _settings != null,
          onTap: _openSettings,
        ),
        _ModelStatus(rail: rail, onTap: () => _openSettings(SettingsTab.models)),
      ],
    );
  }

  /// «Встречи»: из «Спросить» — к встречам, выбранная встреча остаётся.
  void _focusMeetings() {
    setState(() {
      _chat = false;
      _settings = null;
      _tasksOpen = false;
      // Из чата — к последней встрече; идущая запись остаётся на экране.
      if (_selected == null && !_recorder.recording) {
        _recorderOpen = false;
        _selected = _meetings.firstOrNull;
      }
    });
  }

  /// Колонка чатов «Спросить»: свежие первыми, название — первый вопрос.
  Widget _chatList(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Высотой с полосу поиска у встреч; подпись — на линии с текстом строк.
        SizedBox(
          height: 52,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(Gap.sidebarInset + Gap.related, 0, Gap.sidebarInset, 0),
            child: Row(
              children: [
                Expanded(
                  child: Text('Чаты', style: typography.headline.copyWith(fontWeight: FontWeight.w600)),
                ),
                MacosTooltip(
                  message: 'Новый чат',
                  child: PushButton(
                    controlSize: ControlSize.regular,
                    secondary: true,
                    onPressed: _newChatRequests.fire,
                    child: const Text('Новый'),
                  ),
                ),
              ],
            ),
          ),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(Gap.sidebarInset, Gap.tiny, Gap.sidebarInset, Gap.related),
            children: [
              // Открыт новый чат — он первой строкой, пока не сохранится после первого ответа.
              if (_chatId == null)
                _SidebarRow(
                  title: _chatDraft ?? 'Новый чат',
                  subtitle: _chatDraft == null ? 'Ещё без вопросов' : 'Сохранится после ответа',
                  selected: true,
                  onTap: () {},
                ),
              for (final chat in chatStore.chats)
                _SidebarRow(
                  title: chat.title,
                  subtitle: chatListLine(chat),
                  selected: chat.id == _chatId,
                  onTap: () => setState(() => _chatId = chat.id),
                  menu: () => _chatMenu(chat),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(Gap.sidebarInset + Gap.related, Gap.small, Gap.sidebarInset, Gap.small),
          child: Text(
            'Чаты хранятся только на этом Mac.',
            style: typography.callout.copyWith(color: secondaryLabel(context)),
          ),
        ),
      ],
    );
  }

  /// Колонка списка встреч: поиск и встречи; прокручиваются только встречи.
  Widget _meetingList(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Высотой с тулбар основной области — поиск на одной линии с её кнопками.
        SizedBox(
          height: 52,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: Gap.sidebarInset),
            // Своё поле, а не MacosSearchField: тот — колонка на всю высоту полосы,
            // и поле в нём прижимается к верху окна, а не стоит по центру полосы.
            child: Center(
              child: MacosTextField(
                controller: _searchController,
                focusNode: _searchFocus,
                placeholder: 'Поиск по встречам',
                // Системный цвет подсказки поле пересчитывает в светлотемный — в тёмной теме почти чёрный.
                placeholderStyle: placeholderStyle(context),
                prefix: const MacosIcon(CupertinoIcons.search),
                clearButtonMode: OverlayVisibilityMode.editing,
                // Подсказка клавиши — пока поле пустое.
                suffix: Padding(
                  padding: const EdgeInsets.only(right: Gap.related),
                  child: Text(
                    '⌘F',
                    style: MacosTheme.of(context).typography.caption1.copyWith(color: tertiaryLabel(context)),
                  ),
                ),
                suffixMode: OverlayVisibilityMode.notEditing,
              ),
            ),
          ),
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(
              Gap.sidebarInset,
              Gap.tiny,
              Gap.sidebarInset,
              Gap.related,
            ),
            children: [
              if (_hits case final hits?) ...[
                _SidebarSectionHeader(
                  hits.isEmpty ? 'Ничего не найдено' : 'Найдено: ${hits.length}',
                ),
                for (final hit in hits)
                  _SidebarRow(
                    title: hit.meeting.title,
                    snippet: hit.snippet,
                    subtitle: formatMeetingTime(hit.meeting.startedAt),
                    selected: hit.meeting.dir.path == _selected?.dir.path,
                    menu: () => _meetingMenu(hit.meeting),
                    // Нашлось в расшифровке — в ней сразу открыт поиск по тем же словам.
                    onTap: () {
                      _open(hit.meeting);
                      _findRequests.value = (path: hit.meeting.dir.path, query: _query);
                    },
                  ),
              ] else ...[
                // Идущая запись — первой строкой; щелчок открывает экран записи.
                ValueListenableBuilder(
                  valueListenable: _recorder.ongoing,
                  builder: (context, status, _) => switch (status) {
                    final s? => _SidebarRow(
                        title: s.title ?? untitledMeeting,
                        subtitle: '${s.paused ? 'На паузе' : 'Идёт запись'} · с ${s.since}',
                        live: !s.paused,
                        selected: _selected == null && !_chatShown && _settings == null && !_tasksOpen,
                        onTap: _showRecorder,
                        menu: () => _recordingMenu(s),
                      ),
                    _ => const SizedBox.shrink(),
                  },
                ),
                // Разделы по дате: «Сегодня», «Вчера», «Прошлая неделя»…
                for (final (i, meeting) in _meetings.indexed) ...[
                  if (i == 0 || meetingDateGroup(meeting.startedAt) != meetingDateGroup(_meetings[i - 1].startedAt))
                    _SidebarSectionHeader(meetingDateGroup(meeting.startedAt)),
                  _SidebarRow(
                    title: meeting.title,
                    // В обработке — коротко, что с ней: «расшифровка», «пишутся заметки».
                    subtitle: switch ((_notesJobs[meeting.dir.path], _notesErrors[meeting.dir.path])) {
                      (final job?, _) => '${meetingListLine(meeting)} · ${_shortStage(job.stage)}',
                      (_, _?) => '${meetingListLine(meeting)} · заметки не написаны',
                      _ => meetingListLine(meeting, speakers: _listSpeakers(meeting)),
                    },
                    selected: meeting.dir.path == _selected?.dir.path,
                    onTap: () => _open(meeting),
                    menu: () => _meetingMenu(meeting),
                  ),
                ],
              ],
            ],
          ),
        ),
      ],
    );
  }
}

/// Модель для заметок внизу боковой панели: название и где она работает. Щелчок — настройки
/// на вкладке «Модели». В полосе иконок — только значок с подсказкой.
class _ModelStatus extends StatelessWidget {
  const _ModelStatus({required this.rail, required this.onTap});

  final bool rail;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([summaryModelChoice, modelManager]),
      builder: (context, _) {
        final typography = MacosTheme.of(context).typography;
        final name = summaryModelChoice.name;
        final profile = summaryModelChoice.external;
        final unsaved = summaryModelChoice.unsaved;
        final tooltip = unsaved
            ? 'Не удалось сохранить выбор модели. Нажмите, чтобы повторить сохранение'
            : profile == null
            ? '$name пишет заметки и отвечает в чате на этом Mac без интернета. '
                'Нажмите, чтобы сменить модель'
            : '$name - внешняя модель. Текст для заметок, заголовков и чата '
                'получает ${Uri.parse(profile.url).host}. Нажмите, чтобы сменить модель';
        // Где работает модель: ноутбук — на этом Mac, глобус — внешняя. Выбор не сохранился —
        // оранжевый треугольник; модель ещё не скачана — значок бледнее.
        final icon = MacosIcon(
          unsaved
              ? CupertinoIcons.exclamationmark_triangle
              : profile == null
              ? CupertinoIcons.device_laptop
              : CupertinoIcons.globe,
          size: rail ? 16 : 14,
          color: unsaved
              ? MacosColors.systemOrangeColor.resolveFrom(context)
              : summaryModelChoice.ready
              ? secondaryLabel(context)
              : tertiaryLabel(context),
        );
        final where = profile == null ? 'Заметки и чат · на этом Mac' : 'Внешняя модель · ${Uri.parse(profile.url).host}';
        final label = MacosTooltip(
          message: tooltip,
          child: MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onTap,
              child: rail
                  ? SizedBox(width: 40, height: 24, child: Center(child: icon))
                  : Padding(
                      padding: const EdgeInsets.symmetric(horizontal: Gap.related, vertical: Gap.tiny),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              icon,
                              const SizedBox(width: 6),
                              Flexible(
                                child: Text(
                                  name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: typography.subheadline.copyWith(fontWeight: FontWeight.w600),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: Gap.line),
                          Text(
                            where,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: typography.callout.copyWith(color: secondaryLabel(context)),
                          ),
                        ],
                      ),
                    ),
            ),
          ),
        );
        if (rail) return label;
        // Идёт загрузка — вместо названия модели её ход; щелчок так же ведёт в «Модели».
        if (_pendingPackage() case final package?) {
          return MacosTooltip(
            message: tooltip,
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: onTap,
                child: _ModelDownloadStatus(package: package),
              ),
            ),
          );
        }
        return label;
      },
    );
  }
}

/// Подпись раздела в боковой панели, как «Избранное» в Finder.
class _SidebarSectionHeader extends StatelessWidget {
  const _SidebarSectionHeader(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    // По горизонтали — как текст строк (их внутренний отступ Gap.related).
    return Padding(
      padding: const EdgeInsets.fromLTRB(
        Gap.related,
        Gap.small,
        Gap.related,
        Gap.tiny,
      ),
      child: Text(
        text,
        style: MacosTheme.of(context).typography.subheadline.copyWith(
          fontWeight: FontWeight.w600,
          color: tertiaryLabel(context),
        ),
      ),
    );
  }
}

/// Встреча в списке: выделение — системным акцентным цветом, как в Finder и Заметках.
class _SidebarRow extends StatefulWidget {
  const _SidebarRow({
    required this.title,
    required this.selected,
    required this.onTap,
    this.subtitle,
    this.snippet,
    this.live = false,
    this.menu,
  });

  /// Пункты контекстного меню строки (правый щелчок или щелчок с Control); null — меню нет.
  final List<ContextMenuEntry?> Function()? menu;

  final String title;
  final String? subtitle;

  /// Идёт запись — красная точка перед подписью.
  final bool live;

  /// Фрагмент найденного текста; совпадения обрамлены \u0001…\u0002.
  final String? snippet;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_SidebarRow> createState() => _SidebarRowState();
}

class _SidebarRowState extends State<_SidebarRow> {
  bool _hovered = false;

  /// Открыто контекстное меню строки — она обведена, как в Finder.
  bool _menuOpen = false;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final typography = theme.typography;
    final selected = widget.selected;
    final onAccent = MacosColors.white;
    final background = selected
        ? theme.primaryColor
        : (_hovered
              ? (isDark(context)
                    ? const Color(0x14FFFFFF)
                    : const Color(0x0F000000))
              : null);
    final row = MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        // Щелчок с Control — контекстное меню, а не выбор строки.
        onTap: () {
          if (widget.menu != null && controlClick()) return;
          widget.onTap();
        },
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 1),
          padding: EdgeInsets.symmetric(
            horizontal: Gap.related,
            vertical: widget.subtitle == null ? 6 : 5,
          ),
          decoration: BoxDecoration(
            color: background,
            borderRadius: BorderRadius.circular(6),
            border: _menuOpen && !selected ? Border.all(color: theme.primaryColor, width: 2) : null,
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                widget.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: typography.body.copyWith(
                  color: selected ? onAccent : null,
                ),
              ),
              if (widget.snippet != null)
                Text.rich(
                  _highlight(
                    widget.snippet!,
                    typography.callout.copyWith(
                      color: selected ? onAccent : null,
                    ),
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              if (widget.subtitle != null)
                Row(
                  children: [
                    if (widget.live) ...[
                      Container(
                        width: 7,
                        height: 7,
                        decoration: BoxDecoration(
                          color: selected ? onAccent : MacosColors.systemRedColor.resolveFrom(context),
                          shape: BoxShape.circle,
                        ),
                      ),
                      const SizedBox(width: 5),
                    ],
                    Expanded(
                      child: Text(
                        widget.subtitle!,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: typography.callout.copyWith(
                          color: selected
                              ? onAccent.withValues(alpha: 0.8)
                              : secondaryLabel(context),
                        ),
                      ),
                    ),
                  ],
                ),
            ],
          ),
        ),
      ),
    );
    final menu = widget.menu;
    if (menu == null) return row;
    return ContextMenuRegion(
      entries: menu,
      onMenu: (open) {
        if (mounted) setState(() => _menuOpen = open);
      },
      child: row,
    );
  }
}

/// Фрагмент из поиска: совпадения (\u0001…\u0002) — полужирным.
TextSpan _highlight(String snippet, TextStyle style) {
  final spans = <TextSpan>[];
  for (final (i, part) in snippet.split(RegExp('[\u0001\u0002]')).indexed) {
    if (part.isEmpty) continue;
    // Нечётные части — внутри маркеров, то есть совпадения.
    spans.add(
      TextSpan(
        text: part,
        style: i.isOdd ? const TextStyle(fontWeight: FontWeight.w700) : null,
      ),
    );
  }
  return TextSpan(style: style, children: spans);
}

/// Пока какая-то модель докачивается — прогресс внизу боковой панели.
/// Недокачанная модель: первая из обязательных (они качаются по очереди), иначе модель
/// для заметок, которую выбрали скачать. null — всё скачано.
ModelPackage? _pendingPackage() {
  bool active(ModelPackage p) =>
      modelManager.stateOf(p).status == PackageStatus.downloading || modelManager.stateOf(p).status == PackageStatus.queued;
  final package = modelManager.requiredPackages.where((p) => modelManager.stateOf(p).status != PackageStatus.ready).firstOrNull ??
      allPackages.where((p) => !modelManager.requiredPackages.contains(p) && active(p)).firstOrNull;
  if (selftestMode || package == null || modelManager.stateOf(package).status == PackageStatus.checking) return null;
  return package;
}

/// Загрузка внизу боковой панели вместо названия модели: «Gemma 4 E4B · 38 %», полоска
/// и что пока работает.
class _ModelDownloadStatus extends StatelessWidget {
  const _ModelDownloadStatus({required this.package});

  final ModelPackage package;

  @override
  Widget build(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    final state = modelManager.stateOf(package);
    final percent = (state.received * 100 / package.size).floor().clamp(0, 100);
    final active = state.status == PackageStatus.downloading || state.status == PackageStatus.queued;
    final summary = !modelManager.requiredPackages.contains(package) || package == modelManager.summaryPackage;
    final name = summary ? summaryModelChoice.effective.name : package.title;
    final note = switch (state.status) {
      PackageStatus.failed => 'Загрузка прервалась',
      _ when !active => 'Загрузка на паузе',
      _ when summary && modelManager.transcriptionReady => 'Заметки появятся после загрузки, расшифровка уже работает',
      _ => 'Запись заработает после загрузки',
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(Gap.related, Gap.tiny, Gap.related, Gap.tiny),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: typography.subheadline.copyWith(fontWeight: FontWeight.w600),
                ),
              ),
              Text(
                state.status == PackageStatus.queued && state.received == 0 ? 'в очереди' : '$percent %',
                style: typography.subheadline.copyWith(color: secondaryLabel(context)),
              ),
            ],
          ),
          const SizedBox(height: Gap.tiny),
          ProgressBar(value: state.received * 100 / package.size, height: 4),
          const SizedBox(height: Gap.tiny),
          Text(note, style: typography.callout.copyWith(color: secondaryLabel(context))),
          if (!active && modelManager.requiredPackages.contains(package)) ...[
            const SizedBox(height: Gap.related),
            Align(
              alignment: Alignment.centerLeft,
              child: PushButton(
                controlSize: ControlSize.small,
                secondary: true,
                onPressed: modelManager.start,
                child: const Text('Продолжить загрузку'),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Сигнал без значения: «начать переименование» из строки меню.
class _Signal extends ChangeNotifier {
  void fire() => notifyListeners();
}

/// «Спросить», пока чат не работает: встреч ещё нет или модель не скачана.
class _ChatUnavailable extends StatelessWidget {
  const _ChatUnavailable({required this.reason, required this.noMeetings});

  final String reason;
  final bool noMeetings;

  @override
  Widget build(BuildContext context) {
    final model = summaryModelChoice.external != null ? 'Модель' : summaryModelChoice.name;
    return EmptyState(
      icon: CupertinoIcons.chat_bubble,
      title: 'Здесь можно спросить о своих встречах',
      text: noMeetings
          ? 'Когда запишете хотя бы одну встречу, спросите, например: «Какие задачи на мне?» — '
              '$model ответит и покажет, откуда взяла ответ.'
          : reason,
    );
  }
}
