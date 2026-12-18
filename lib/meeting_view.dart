import 'dart:io' show FileSystemException;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/material.dart' show SelectionArea;
import 'package:flutter/services.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:macos_window_utils/widgets/macos_toolbar_passthrough.dart';

import 'app_globals.dart';
import 'audio_player.dart';
import 'echo_filter.dart';
import 'marks_ui.dart';
import 'meetings.dart';
import 'my_tasks.dart';
import 'note_templates.dart';
import 'speaker_emoji.dart';
import 'speaker_hints.dart';
import 'ui.dart';
import 'window_shell.dart';

/// Действия со встречей; выполняет их главное окно (HomePage).
class MeetingActions {
  const MeetingActions({
    required this.rename,
    required this.renameSpeaker,
    this.regenerateNotes,
    this.chooseTemplate,
    this.editTemplates,
    this.stopNotes,
    required this.export,
    required this.copyNotes,
    this.copyTranscript,
    required this.delete,
    this.saveAudio,
    this.reveal,
    this.setTaskDone,
  });

  final Future<void> Function(String title) rename;

  /// Собеседник [from] получает имя [to] во всей встрече.
  final Future<void> Function(String from, String to) renameSpeaker;

  /// выбранная модель заново пишет заметки, null во время генерации
  final VoidCallback? regenerateNotes;

  /// Сменить шаблон заметок встречи — заметки сразу пересоздаются им; null во время генерации.
  final void Function(NoteTemplate template)? chooseTemplate;

  /// «Изменить шаблоны…» — настройки на шаблоне [templateId]; null — пункта нет.
  final void Function(String templateId)? editTemplates;

  /// Остановить пересоздание заметок: прежние остаются.
  final VoidCallback? stopNotes;
  final VoidCallback export;
  final VoidCallback copyNotes;

  /// «Скопировать расшифровку» — кнопка у заголовка расшифровки; null — кнопки нет.
  final VoidCallback? copyTranscript;
  final VoidCallback delete;

  /// Сохранить звук встречи (audio.m4a) через панель «Сохранить»; null — пункта нет.
  final VoidCallback? saveAudio;

  /// «Показать в Finder» — папка встречи; null — пункт неактивен.
  final VoidCallback? reveal;

  /// Флажок своей задачи в заметках — та же отметка, что в «Моих задачах»; null — флажок не нажимается.
  final Future<void> Function(MeetingTask task, bool done)? setTaskDone;
}

/// Заметки встречи пересоздаются: этап («Пишу выжимку…») и написанное на сейчас.
class NotesProgress {
  final String stage;
  final String text;

  const NotesProgress(this.stage, [this.text = '']);
}

/// Просмотр прошлой встречи: заметки, справа расшифровка, внизу плеер, действия — в меню ⋯.
/// Заголовок — в начале страницы; переименовывается на месте: карандаш рядом
/// с заголовком, двойной клик по нему или пункт меню.
class MeetingView extends StatefulWidget {
  const MeetingView({
    super.key,
    required this.meeting,
    required this.actions,
    this.renameRequests,
    this.playRequests,
    this.findRequests,
    this.markRequests,
    this.onEditingChanged,
    this.notesProgress,
    this.notesError,
    this.knownSpeakers = const {},
  });

  final Meeting meeting;
  final MeetingActions actions;

  /// Сигнал «начать переименование» из строки меню.
  final Listenable? renameRequests;

  /// «Прослушать» из «Моих задач»: встреча по папке и момент, с которого слушать. Выполненный
  /// запрос встреча сбрасывает в null; звук может открыться позже запроса — тогда сразу после.
  final ValueNotifier<({String path, Duration at})?>? playRequests;

  /// «Найти в расшифровке» (⌥⌘F) или встреча из «Поиска по встречам»: открыть поиск по
  /// расшифровке встречи с этой папкой. Пустой запрос — оставить прежний текст поиска.
  /// Выполненный запрос встреча сбрасывает в null.
  final ValueNotifier<({String path, String query})?>? findRequests;

  /// «Пометить момент» (⌃⌥M) из строки меню — пометка на время плеера.
  final Listenable? markRequests;

  /// Началось или закончилось переименование: пока оно идёт, главное окно выключает
  /// пункт меню «Удалить встречу» (⌘⌫), иначе его клавиши перехватят ⌘⌫ у поля ввода.
  final ValueChanged<bool>? onEditingChanged;

  /// Заметки сейчас пересоздаются — вместо прежних показываются новые по мере генерации.
  final NotesProgress? notesProgress;

  /// Заметки не написались — почему; показывается над заметками с «Попробовать снова».
  final String? notesError;

  /// Имена собеседников других встреч и последняя встреча с каждым — подсказки при вводе имени.
  final Map<String, String> knownSpeakers;

  @override
  State<MeetingView> createState() => _MeetingViewState();
}

class _MeetingViewState extends State<MeetingView> {
  bool _editing = false;
  final _titleController = TextEditingController();
  final _titleFocus = FocusNode();

  /// Заметки, расшифровка и пометка «заметки устарели». Перечитываются, когда главное окно
  /// передаёт новый объект встречи (после правок), а не на каждый кадр генерации.
  late Future<List<Object?>> _data = _load();

  /// Заметки уже написаны — только тогда в меню ⋯ доступно «Скопировать заметки».
  bool _hasNotes = false;

  /// Реплики расшифровки — для меню ⋯ — и время каждой — для слежения за звуком.
  List<String> _transcript = const [];
  List<Duration?> _times = const [];

  /// Реплика, которая звучит сейчас; null — запись ещё не слушали.
  int? _current;

  /// Расшифровка свёрнута в полоску: над плеером — текущая реплика.
  final _transcriptClosed = ValueNotifier(false);

  /// Расшифровка прокручивается за звуком. Прокрутили сами — слежение останавливается
  /// до щелчка по времени реплики или «Вернуться к звуку».
  bool _follow = true;
  final _currentKey = GlobalKey();

  /// Поиск по расшифровке: строка вместо заголовка панели, совпадения подсвечены,
  /// [_findIndex] — текущее (к нему прокручено).
  bool _finding = false;
  final _findController = TextEditingController();
  final _findFocus = FocusNode();
  int _findIndex = 0;
  final _matchKey = GlobalKey();
  List<TranscriptMatch> _matches = const [];

  /// Пометки встречи; [_editingMark] — та, что правится (под ней — правка).
  List<MeetingMark> _marks = const [];
  int? _editingMark;
  final _markCaption = TextEditingController();

  /// Плеер звука встречи (audio.m4a), если он есть; переоткрывается при выборе другой встречи.
  MeetingAudio? _audio;
  String? _audioPath;

  Future<void> _syncAudio() async {
    final file = widget.meeting.audioFile;
    final exists = await file.exists();
    if (!mounted) return;
    // Звук той же встречи убрали по сроку хранения — плеер закрываем.
    if (_audioPath == file.path && _audio != null && !exists) {
      setState(() {
        _audio?.dispose();
        _audio = null;
        _audioPath = null;
      });
      return;
    }
    if (_audioPath == file.path && _audio != null) return;
    if (_audioPath != file.path) {
      _audio?.dispose();
      _audio = null;
      _audioPath = null;
    }
    // Пока проверяли, могли выбрать другую встречу.
    if (!mounted || widget.meeting.audioFile.path != file.path || !exists || _audio != null) return;
    final audio = MeetingAudio()..addListener(_onAudio);
    _audio = audio;
    _audioPath = file.path;
    await audio.open(file.path);
    if (mounted) setState(() {});
    _servePlayRequest();
  }

  void _servePlayRequest() {
    final requests = widget.playRequests;
    final request = requests?.value;
    if (!mounted || request == null || request.path != widget.meeting.dir.path) return;
    final audio = _audio;
    if (audio == null || !audio.ready) return;
    requests!.value = null;
    setState(() => _follow = true);
    audio.seek(request.at, andPlay: true);
  }

  Future<List<Object?>> _load() {
    final path = widget.meeting.dir.path;
    return Future.wait([
      widget.meeting.readSummary(),
      widget.meeting.readTranscript(),
      widget.meeting.notesOutdated(),
      widget.meeting.noteTemplateId(),
      widget.meeting.notesBy(),
      widget.meeting.audioRemoved(),
      widget.meeting.marks(),
    ])
      ..then(
        (data) {
          // Пока читали, могли выбрать другую встречу.
          if (!mounted || widget.meeting.dir.path != path) return;
          final transcript = data[1] as List<String>;
          setState(() {
            _hasNotes = (data[0] as String?)?.trim().isNotEmpty ?? false;
            _transcript = transcript;
            _marks = data[6] as List<MeetingMark>;
            if (_editingMark case final i? when i >= _marks.length) _editingMark = null;
            _times = [for (final line in transcript) parseTimestamp(_time.firstMatch(line)?[1] ?? '')];
            _matches = _finding ? findInTranscript(transcript, _findController.text) : const [];
            if (_findIndex >= _matches.length) _findIndex = 0;
          });
          _onAudio();
          _serveFindRequest();
        },
        // Встречу удалили, пока читали: ошибку показывает FutureBuilder, здесь — не нужна.
        onError: (Object _) {},
      );
  }

  @override
  void initState() {
    super.initState();
    _syncAudio();
    widget.renameRequests?.addListener(_startRename);
    widget.playRequests?.addListener(_servePlayRequest);
    widget.findRequests?.addListener(_serveFindRequest);
    widget.markRequests?.addListener(_addMark);
    _findController.addListener(_onFindChanged);
    // Пока курсор в строке поиска, ⌘⌫ из меню не должен удалять встречу.
    _findFocus.addListener(_reportEditing);
    // Как в Finder: щелчок мимо поля сохраняет новое имя.
    _titleFocus.addListener(() {
      if (!_titleFocus.hasFocus && _editing) _commitRename();
    });
  }

  @override
  void didUpdateWidget(MeetingView old) {
    super.didUpdateWidget(old);
    if (old.meeting.dir.path != widget.meeting.dir.path) {
      _current = null;
      _follow = true;
      // У другой встречи — своя расшифровка: поиск закрываем, правку пометки — тоже.
      _editingMark = null;
      _finding = false;
      _matches = const [];
      _findIndex = 0;
    }
    if (!identical(old.meeting, widget.meeting)) {
      _data = _load();
      // Та же встреча после обработки могла получить звук; другая — свой.
      _syncAudio();
    }
    if (old.renameRequests != widget.renameRequests) {
      old.renameRequests?.removeListener(_startRename);
      widget.renameRequests?.addListener(_startRename);
    }
    if (old.playRequests != widget.playRequests) {
      old.playRequests?.removeListener(_servePlayRequest);
      widget.playRequests?.addListener(_servePlayRequest);
    }
    if (old.findRequests != widget.findRequests) {
      old.findRequests?.removeListener(_serveFindRequest);
      widget.findRequests?.addListener(_serveFindRequest);
    }
    if (old.markRequests != widget.markRequests) {
      old.markRequests?.removeListener(_addMark);
      widget.markRequests?.addListener(_addMark);
    }
    // Выбрали другую встречу посреди переименования — правку бросаем.
    if (old.meeting.dir.path != widget.meeting.dir.path && _editing) {
      _setEditing(false);
    }
  }

  @override
  void dispose() {
    _audio?.dispose();
    widget.renameRequests?.removeListener(_startRename);
    widget.playRequests?.removeListener(_servePlayRequest);
    widget.findRequests?.removeListener(_serveFindRequest);
    widget.markRequests?.removeListener(_addMark);
    _markCaption.dispose();
    _findController.dispose();
    _findFocus.dispose();
    _titleController.dispose();
    _titleFocus.dispose();
    _transcriptClosed.dispose();
    super.dispose();
  }

  static final _time = RegExp(r'^\[([\d:]+)\]');

  /// Заметки уже не сжимаются — обрезаются по правому краю.
  static const _notesMin = 320.0;

  /// Звук сдвинулся: подсвечиваем звучащую реплику и, если следим, прокручиваем к ней.
  void _onAudio() {
    final audio = _audio;
    if (audio == null || !mounted) return;
    int? current;
    if (audio.playing || audio.position > Duration.zero) {
      for (final (i, at) in _times.indexed) {
        if (at != null && at <= audio.position) current = i;
      }
    }
    if (current == _current) return;
    setState(() => _current = current);
    if (_follow) _scrollToCurrent();
  }

  void _scrollToCurrent() => WidgetsBinding.instance.addPostFrameCallback((_) {
    final context = _currentKey.currentContext;
    if (context == null || !context.mounted) return;
    Scrollable.ensureVisible(
      context,
      alignment: 0.3,
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeOut,
    );
  });

  void _returnToSound() {
    setState(() => _follow = true);
    _scrollToCurrent();
  }

  /// Прокрутили расшифровку сами, пока она следит за звуком — слежение останавливается.
  bool _onTranscriptScroll(UserScrollNotification n) {
    if (n.direction != ScrollDirection.idle && _follow && _current != null) {
      setState(() => _follow = false);
    }
    return false;
  }

  void _setEditing(bool editing) {
    _editing = editing;
    _reportEditing();
  }

  /// Идёт ввод — название или строка поиска.
  void _reportEditing() => widget.onEditingChanged?.call(_editing || _findFocus.hasFocus);

  /// Пометить момент — на время плеера; звука нет — нельзя.
  bool get _canMark => _audio?.ready == true && _transcript.isNotEmpty;

  void _addMark() {
    final audio = _audio;
    if (!mounted || audio == null || !audio.ready) return;
    _commitMarkCaption();
    final mark = (at: Duration(seconds: audio.position.inSeconds), text: '');
    _updateMarks([..._marks, mark], editing: mark);
    _markCaption.clear();
  }

  /// Пометки — в meeting.json; [editing] — какую из них править после сортировки.
  void _updateMarks(List<MeetingMark> marks, {MeetingMark? editing}) {
    final sorted = [...marks]..sort((a, b) => a.at.compareTo(b.at));
    setState(() {
      _marks = sorted;
      _editingMark = editing == null ? null : sorted.indexOf(editing);
      if (_editingMark == -1) _editingMark = null;
    });
    try {
      meetingStore.setMarks(widget.meeting.dir, sorted);
    } on FileSystemException {
      // Не записалось — пометка видна до перезагрузки встречи.
    }
  }

  /// Подпись из поля — в правящуюся пометку.
  void _commitMarkCaption() {
    final i = _editingMark;
    if (i == null || i >= _marks.length) return;
    final text = _markCaption.text.trim();
    if (text == _marks[i].text) return;
    final edited = (at: _marks[i].at, text: text);
    _updateMarks([..._marks]..[i] = edited, editing: edited);
  }

  void _editMark(int i) {
    _commitMarkCaption();
    setState(() => _editingMark = i);
    _markCaption.text = _marks[i].text;
  }

  void _moveMark(Duration at) {
    _commitMarkCaption();
    final i = _editingMark;
    if (i == null) return;
    final moved = (at: at < Duration.zero ? Duration.zero : at, text: _marks[i].text);
    _updateMarks([..._marks]..[i] = moved, editing: moved);
  }

  void _deleteMark() {
    if (_editingMark case final i?) _deleteMarkAt(i);
  }

  /// Удалить пометку [i]; правка другой пометки остаётся открытой.
  void _deleteMarkAt(int i) {
    if (i >= _marks.length) return;
    final editing = switch (_editingMark) {
      final e? when e != i => _marks[e],
      _ => null,
    };
    _updateMarks([..._marks]..removeAt(i), editing: editing);
  }

  void _doneMark() {
    _commitMarkCaption();
    setState(() => _editingMark = null);
  }

  /// Реплика, которая звучит в момент [at].
  String? _lineAt(Duration at) {
    String? found;
    for (final (i, time) in _times.indexed) {
      if (time != null && time <= at) found = _transcript[i];
    }
    return found ?? _transcript.firstOrNull;
  }

  /// Запрос «найти в расшифровке» для этой встречи — когда расшифровка уже прочитана.
  void _serveFindRequest() {
    final requests = widget.findRequests;
    final request = requests?.value;
    if (!mounted || request == null || request.path != widget.meeting.dir.path) return;
    if (_transcript.isEmpty) return; // ещё читается — после чтения _load вызовет снова
    requests!.value = null;
    if (request.query.isEmpty) {
      _openFind();
      return;
    }
    // Из «Поиска по встречам»: тот же текст, а не нашёлся целиком — самая длинная основа
    // слова (поиск по встречам находит «пятницу» по «пятница»). Нет совпадений — не открываем.
    final candidates = [request.query.trim(), ...searchStems(request.query)..sort((a, b) => b.length - a.length)];
    for (final query in candidates) {
      if (query.isNotEmpty && findInTranscript(_transcript, query).isNotEmpty) {
        _openFind(query: query, focus: false);
        return;
      }
    }
  }

  /// Открыть поиск: развернуть расшифровку, поставить текст и перейти к первому совпадению.
  void _openFind({String? query, bool focus = true}) {
    if (panelLayout.transcriptClosed) {
      panelLayout
        ..setTranscriptClosed(false)
        ..save();
    }
    setState(() => _finding = true);
    if (query != null) _findController.text = query;
    _findController.selection = TextSelection(baseOffset: 0, extentOffset: _findController.text.length);
    _onFindChanged();
    if (focus) WidgetsBinding.instance.addPostFrameCallback((_) => _findFocus.requestFocus());
  }

  void _closeFind() {
    setState(() {
      _finding = false;
      _matches = const [];
      _findIndex = 0;
    });
    _findFocus.unfocus();
  }

  void _onFindChanged() {
    if (!_finding) return;
    final matches = findInTranscript(_transcript, _findController.text);
    final changed = !listEquals(matches, _matches);
    // И без новых совпадений: счётчик показывается, только пока в поле есть текст.
    setState(() {
      _matches = matches;
      if (changed) _findIndex = 0;
    });
    if (changed) _showMatch();
  }

  /// Следующее (или предыдущее) совпадение — по кругу.
  void _stepFind(int step) {
    if (_matches.isEmpty) return;
    setState(() => _findIndex = (_findIndex + step) % _matches.length);
    _showMatch();
  }

  /// Прокрутить к текущему совпадению; слежение за звуком останавливается, как при прокрутке.
  void _showMatch() {
    if (_matches.isEmpty) return;
    setState(() => _follow = false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final context = _matchKey.currentContext;
      if (context == null || !context.mounted) return;
      Scrollable.ensureVisible(context, alignment: 0.3, duration: const Duration(milliseconds: 200), curve: Curves.easeOut);
    });
  }

  void _startRename() {
    setState(() {
      _setEditing(true);
      _titleController
        ..text = widget.meeting.title
        ..selection = TextSelection(
          baseOffset: 0,
          extentOffset: widget.meeting.title.length,
        );
    });
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => _titleFocus.requestFocus(),
    );
  }

  Future<void> _commitRename() async {
    final title = _titleController.text.trim();
    setState(() => _setEditing(false));
    // Пустой или прежний заголовок — ничего не меняем.
    if (title.isEmpty || title == widget.meeting.title) return;
    await widget.actions.rename(title);
  }

  void _cancelRename() => setState(() => _setEditing(false));

  /// Диалог «Как зовут собеседника?». Пока он открыт, ⌘⌫ в поле не удаляет встречу.
  Future<void> _nameSpeaker(String speaker, List<String> speakers, {SpeakerNameHint? hint}) async {
    widget.onEditingChanged?.call(true);
    final name = await askSpeakerName(
      context,
      speaker,
      others: speakers,
      hint: hint,
      known: widget.knownSpeakers,
      sample: _transcript.firstWhere((l) => _speakerOf(l) == speaker, orElse: () => ''),
    );
    widget.onEditingChanged?.call(false);
    if (name != null && name != speaker) await widget.actions.renameSpeaker(speaker, name);
  }

  static String? _speakerOf(String line) => TranscriptLines._line.firstMatch(line)?[2]?.trim();

  /// «Указать имена собеседников…»: первый ещё безымянный собеседник, иначе первый.
  void _nameSpeakers() {
    final speakers = speakersOf(_transcript);
    if (speakers.isEmpty) return;
    final speaker = speakers.firstWhere((s) => s.startsWith('Собеседник'), orElse: () => speakers.first);
    final hints = suggestSpeakerNames(_transcript, myName: userName.name);
    _nameSpeaker(speaker, speakers, hint: hints.where((h) => h.speaker == speaker).firstOrNull);
  }

  /// Пункты меню ⋯: пункты меню «Встреча» и то, чего там нет.
  List<MeetingMenuEntry?> _menu() {
    final actions = widget.actions;
    final busy = widget.notesProgress != null;
    final hasTranscript = _transcript.isNotEmpty;
    return [
      MeetingMenuEntry('Переименовать', _startRename),
      MeetingMenuEntry('Указать имена собеседников…', speakersOf(_transcript).isEmpty ? null : _nameSpeakers),
      MeetingMenuEntry('Пометить момент', _canMark ? _addMark : null, '⌃⌥M'),
      null,
      MeetingMenuEntry('Пересоздать заметки', hasTranscript ? actions.regenerateNotes : null),
      null,
      MeetingMenuEntry('Скопировать заметки', _hasNotes && !busy ? actions.copyNotes : null, '⇧⌘C'),
      MeetingMenuEntry('Скопировать расшифровку', hasTranscript ? actions.copyTranscript : null, '⌥⌘C'),
      MeetingMenuEntry('Экспортировать…', actions.export, '⌘E'),
      MeetingMenuEntry('Сохранить запись…', _audio?.ready == true ? actions.saveAudio : null),
      MeetingMenuEntry('Показать в Finder', actions.reveal),
      null,
      MeetingMenuEntry('Удалить встречу…', actions.delete, '⌘⌫'),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final meeting = widget.meeting;
    final actions = widget.actions;
    return MacosScaffold(
      toolBar: ToolBar(
        // «Скопировать заметки» — значком в строке «Заметки · …» над ними и в меню ⋯.
        actions: [
          CustomToolbarItem(
            inToolbarBuilder: (context) => MacosToolbarPassthrough(child: MeetingMenuButton(entries: _menu())),
          ),
        ],
      ),
      children: [
        ContentArea(
          builder: (context, scrollController) => FutureBuilder(
            // Ключ — папка встречи: при выборе другой встречи данные перечитываются.
            key: ValueKey(meeting.dir.path),
            future: _data,
            builder: (context, snapshot) {
              final typography = MacosTheme.of(context).typography;
              final progress = widget.notesProgress;
              final summary = snapshot.data?[0] as String?;
              final transcript = snapshot.data?[1] as List<String>? ?? const [];
              final outdated = snapshot.data?[2] == true;
              final templateId = snapshot.data?[3] as String?;
              final notesBy = snapshot.data?[4] as ({String? model, DateTime at})?;
              final audioRemoved = snapshot.data?[5] as DateTime?;
              final speakers = speakersOf(transcript);
              final hints = {for (final h in suggestSpeakerNames(transcript, myName: userName.name)) h.speaker: h};
              final error = widget.notesError;
              final subtitle = meetingWhen(meeting);
              final seek = switch (_audio) {
                final audio? when audio.ready => (Duration at) {
                  setState(() => _follow = true);
                  audio.seek(at, andPlay: true);
                },
                _ => null,
              };
              final notes = PageContent(
                controller: scrollController,
                children: [
                  if (_editing)
                    CallbackShortcuts(
                      bindings: {
                        const SingleActivator(LogicalKeyboardKey.escape):
                            _cancelRename,
                      },
                      child: MacosTextField(
                        controller: _titleController,
                        focusNode: _titleFocus,
                        style: typography.title1,
                        placeholder: 'Название встречи',
                        placeholderStyle: placeholderStyle(context),
                        onSubmitted: (_) => _commitRename(),
                      ),
                    )
                  else
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Flexible(
                          child: GestureDetector(
                            onDoubleTap: _startRename,
                            child: Text(
                              meeting.title,
                              style: typography.title1,
                            ),
                          ),
                        ),
                        const SizedBox(width: Gap.related),
                        // По высоте — к середине первой строки заголовка.
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: _PencilButton(onPressed: _startRename),
                        ),
                      ],
                    ),
                  const SizedBox(height: Gap.tiny),
                  // Дата и длительность, рядом — шаблон заметок.
                  Wrap(
                    spacing: Gap.small,
                    runSpacing: Gap.tiny,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        subtitle,
                        style: typography.body.copyWith(
                          color: secondaryLabel(context),
                        ),
                      ),
                      if (snapshot.data != null && transcript.isNotEmpty)
                        NoteTemplatePicker(
                          selectedId: templateId,
                          onChanged: progress == null ? actions.chooseTemplate : null,
                          onEditTemplates: actions.editTemplates,
                          rewritesNotes: _hasNotes,
                        ),
                    ],
                  ),
                  if (speakers.isNotEmpty) ...[
                    const SizedBox(height: Gap.related),
                    _Participants(
                      speakers: speakers,
                      hints: hints,
                      onPressed: (s) => _nameSpeaker(s, speakers, hint: hints[s]),
                    ),
                  ],
                  if (_marks.isNotEmpty) ...[
                    const SizedBox(height: Gap.group),
                    MeetingMarks(
                      marks: _marks,
                      editing: _editingMark,
                      caption: _markCaption,
                      model: notesBy?.model ?? summaryModelChoice.name,
                      onMark: _canMark ? _addMark : null,
                      onEdit: _editMark,
                      onMove: _moveMark,
                      onDelete: _deleteMark,
                      onDeleteAt: _deleteMarkAt,
                      onDone: _doneMark,
                      playerAt: switch (_audio) {
                        final audio? when audio.ready && (audio.playing || audio.position > Duration.zero) =>
                          Duration(seconds: audio.position.inSeconds),
                        _ => null,
                      },
                      lineAt: _lineAt,
                      onSeek: seek,
                    ),
                  ],
                  const SizedBox(height: Gap.small),
                  Container(height: 1, color: MacosTheme.of(context).dividerColor),
                  const SizedBox(height: Gap.group),
                  // Пока данные перечитываются, остаются прежние — без мигания «Загрузка…».
                  if (snapshot.data == null)
                    const ActivityRow('Загрузка…')
                  else if (progress != null) ...[
                    // Синяя плашка над заметками: что сейчас пишется и что запись не ждёт.
                    _NotesProgressBanner(
                      stage: progress.stage,
                      section: notesSection(progress.text, noteTemplates.resolve(templateId)),
                      onStop: actions.stopNotes,
                    ),
                    const SizedBox(height: Gap.group),
                    if (progress.text.isNotEmpty) SummaryMarkdown(progress.text),
                    // Ещё не написанное — серыми полосками под написанным: разделы, потом задачи.
                    ...[
                      if (_findingTasks(progress.stage)) ...[
                        const SizedBox(height: Gap.small),
                        Text('Задачи', style: typography.title3.copyWith(fontWeight: FontWeight.w600)),
                        const SizedBox(height: Gap.related),
                      ],
                      const _SkeletonLines(),
                    ],
                  ] else if (error != null) ...[
                    // Без расшифровки заметки писать не по чему — и повторять нечего.
                    Callout(
                      kind: CalloutKind.error,
                      text: transcript.isEmpty
                          ? 'Не удалось расшифровать запись. $error'
                          : 'Не удалось написать заметки. $error',
                      action: transcript.isEmpty
                          ? null
                          : PushButton(
                              controlSize: ControlSize.regular,
                              onPressed: actions.regenerateNotes,
                              child: const Text('Попробовать снова'),
                            ),
                    ),
                    if (summary != null && summary.isNotEmpty) ...[
                      const SizedBox(height: Gap.group),
                      SummaryMarkdown(summary),
                    ],
                  ] else if (transcript.isEmpty)
                    Text(
                      'Речи в записи не найдено.',
                      style: typography.body.copyWith(color: secondaryLabel(context)),
                    )
                  else if (summary == null || summary.isEmpty) ...[
                    Text(
                      'Заметок по этой встрече нет.',
                      style: typography.body.copyWith(color: secondaryLabel(context)),
                    ),
                    const SizedBox(height: Gap.small),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: PushButton(
                        controlSize: ControlSize.regular,
                        onPressed: actions.regenerateNotes,
                        child: const Text('Написать заметки'),
                      ),
                    ),
                  ] else ...[
                    if (outdated) ...[
                      Callout(
                        text: 'Новые имена подставлены без склонения. При пересоздании '
                            'выбранная модель получит всю расшифровку',
                        action: PushButton(
                          controlSize: ControlSize.regular,
                          onPressed: actions.regenerateNotes,
                          child: const Text('Пересоздать заметки'),
                        ),
                      ),
                      const SizedBox(height: Gap.group),
                    ],
                    // Кто и когда написал: «Заметки · Gemma 4 E4B, 11:49», рядом — скопировать их.
                    if (notesBy != null) ...[
                      Row(
                        children: [
                          Flexible(
                            child: Text(
                              _notesByLine(notesBy, meeting),
                              style: typography.subheadline.copyWith(color: secondaryLabel(context)),
                            ),
                          ),
                          const SizedBox(width: Gap.tiny),
                          MacosTooltip(
                            message: 'Скопировать заметки  ⇧⌘C',
                            child: MacosIconButton(
                              semanticLabel: 'Скопировать заметки',
                              icon: MacosIcon(CupertinoIcons.doc_on_clipboard, size: 14, color: secondaryLabel(context)),
                              boxConstraints: const BoxConstraints(minWidth: 24, minHeight: 24),
                              padding: const EdgeInsets.all(4),
                              onPressed: actions.copyNotes,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: Gap.tiny),
                    ],
                    SummaryMarkdown(
                      summary,
                      meeting: meeting,
                      onSeek: seek,
                      marks: _marks,
                      onTaskDone: switch (actions.setTaskDone) {
                        final setDone? => (task, done) async {
                          await setDone(task, done);
                          if (mounted) setState(() => _data = _load());
                        },
                        _ => null,
                      },
                    ),
                  ],
                ],
              );
              final player = switch (_audio) {
                final audio? when audio.ready => AudioPlayerBar(audio: audio, marks: [for (final m in _marks) m.at]),
                _ when audioRemoved != null => const _AudioRemovedLine(),
                _ => null,
              };
              if (transcript.isEmpty) {
                return Column(children: [Expanded(child: notes), ?player]);
              }
              // Расшифровка — панелью справа: тянется и сворачивается в полоску. Плеер — под обеими.
              return Column(
                children: [
                  Expanded(
                    child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  // В узком окне развёрнутая расшифровка (щелчком по полоске или поиском)
                  // оставляет заметкам мало места: они не сжимаются уже [_notesMin], а обрезаются.
                  Expanded(
                    child: LayoutBuilder(
                      builder: (context, box) => box.maxWidth >= _notesMin
                          ? notes
                          : ClipRect(
                              child: OverflowBox(
                                alignment: Alignment.topLeft,
                                minWidth: _notesMin,
                                maxWidth: _notesMin,
                                child: notes,
                              ),
                            ),
                    ),
                  ),
                  TranscriptPanel(
                    layout: panelLayout,
                    title: 'Расшифровка',
                    closed: _transcriptClosed,
                    searching: _finding,
                    header: _finding
                        ? _FindBar(
                            controller: _findController,
                            focusNode: _findFocus,
                            index: _findIndex,
                            count: _matches.length,
                            onStep: _stepFind,
                            onClose: _closeFind,
                          )
                        : null,
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (actions.copyTranscript case final copy?)
                          MacosTooltip(
                            message: 'Скопировать расшифровку',
                            child: MacosIconButton(
                              semanticLabel: 'Скопировать расшифровку',
                              icon: MacosIcon(CupertinoIcons.doc_on_clipboard, size: 16, color: secondaryLabel(context)),
                              boxConstraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                              padding: const EdgeInsets.all(4),
                              onPressed: copy,
                            ),
                          ),
                        MacosTooltip(
                          message: 'Найти в расшифровке · ⌥⌘F',
                          child: MacosIconButton(
                            semanticLabel: 'Найти в расшифровке',
                            icon: MacosIcon(CupertinoIcons.search, size: 15, color: secondaryLabel(context)),
                            boxConstraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                            padding: const EdgeInsets.all(4),
                            onPressed: _openFind,
                          ),
                        ),
                      ],
                    ),
                    child: Stack(
                      children: [
                        NotificationListener<UserScrollNotification>(
                          onNotification: _onTranscriptScroll,
                          child: SingleChildScrollView(
                            padding: const EdgeInsets.fromLTRB(Gap.small, 0, Gap.tiny, Gap.group),
                            child: TranscriptLines(
                              transcript,
                              current: _current,
                              currentKey: _currentKey,
                              matches: _matches,
                              activeMatch: _matches.isEmpty ? null : _findIndex,
                              matchKey: _matchKey,
                              marked: markedLines(transcript, _marks),
                              onMarkCurrent: _canMark ? _addMark : null,
                              // Щелчок по 🦊 в реплике — тот же диалог имени, что в «Участниках».
                              onSpeakerTap: (s) => _nameSpeaker(s, speakers, hint: hints[s]),
                              // Время реплики — ссылка на этот момент записи; расшифровка снова следит за звуком.
                              onSeek: seek,
                            ),
                          ),
                        ),
                        if (!_follow && _current != null)
                          Positioned(
                            left: 0,
                            right: 0,
                            bottom: Gap.small,
                            child: Center(
                              child: PushButton(
                                controlSize: ControlSize.regular,
                                secondary: true,
                                onPressed: _returnToSound,
                                child: const Text('Вернуться к звуку'),
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
                    ),
                  ),
                  if (player != null)
                    ValueListenableBuilder(
                      valueListenable: _transcriptClosed,
                      builder: (context, closed, _) => switch ((closed, _current)) {
                        (true, final i?) when i < transcript.length => _NowLine(transcript[i]),
                        _ => const SizedBox.shrink(),
                      },
                    ),
                  ?player,
                ],
              );
            },
          ),
        ),
      ],
    );
  }
}

/// Участники метками: «Я», «Анна», «🦊» — щелчок по собеседнику даёт ему имя.
/// Текущая реплика над плеером, пока расшифровка свёрнута: «31:05  Я  Договорюсь…».
/// На месте плеера, когда звук убран по сроку хранения.
class _AudioRemovedLine extends StatelessWidget {
  const _AudioRemovedLine();

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    return Container(
      key: const ValueKey('audio-removed'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: Gap.group, vertical: Gap.small + 2),
      decoration: BoxDecoration(border: Border(top: BorderSide(color: theme.dividerColor, width: 0.5))),
      child: Row(
        children: [
          MacosIcon(CupertinoIcons.speaker_slash, size: 15, color: secondaryLabel(context)),
          const SizedBox(width: Gap.small),
          Expanded(
            child: Text(
              'Звук удалён: прошёл срок хранения. Заметки и расшифровка остались.',
              style: theme.typography.callout.copyWith(color: secondaryLabel(context)),
            ),
          ),
        ],
      ),
    );
  }
}

class _NowLine extends StatelessWidget {
  const _NowLine(this.line);

  final String line;

  @override
  Widget build(BuildContext context) {
    final m = TranscriptLines._line.firstMatch(line);
    if (m == null) return const SizedBox.shrink();
    final typography = MacosTheme.of(context).typography;
    return Container(
      key: const ValueKey('now-line'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: Gap.group, vertical: Gap.small),
      decoration: BoxDecoration(
        color: MacosTheme.of(context).canvasColor,
        border: Border(top: BorderSide(color: MacosTheme.of(context).dividerColor, width: 0.5)),
      ),
      child: Text.rich(
        TextSpan(
          children: [
            TextSpan(
              text: '${m[1]}   ',
              style: TextStyle(color: MacosTheme.of(context).primaryColor, fontFeatures: const [FontFeature.tabularFigures()]),
            ),
            TextSpan(text: '${displaySpeaker(m[2]!.trim())}  ', style: const TextStyle(fontWeight: FontWeight.w600)),
            TextSpan(text: withSpeakerEmoji(m[3]!)),
          ],
        ),
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: typography.body,
      ),
    );
  }
}

class _Participants extends StatelessWidget {
  const _Participants({required this.speakers, required this.onPressed, this.hints = const {}});

  final List<String> speakers;
  final ValueChanged<String> onPressed;

  /// Имена по обращению: безымянный собеседник подписан «🐳 Олег?», без подсказки — «🦊 Кто это?».
  final Map<String, SpeakerNameHint> hints;

  String _label(String speaker) {
    final shown = displaySpeaker(speaker);
    if (shown == speaker) return speaker;
    return '$shown ${hints[speaker]?.name ?? 'Кто это'}?';
  }

  @override
  Widget build(BuildContext context) {
    return Semantics(
      key: const ValueKey('participants'),
      label: 'Участники',
      container: true,
      child: Wrap(
        spacing: Gap.tiny + 2,
        runSpacing: Gap.tiny,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          const TagChip('Я'),
          for (final speaker in speakers)
            MacosTooltip(
              message: 'Указать имя',
              child: Semantics(
                button: true,
                label: 'Указать имя: ${displaySpeaker(speaker)}',
                excludeSemantics: true,
                child: MouseRegion(
                  cursor: SystemMouseCursors.click,
                  child: GestureDetector(
                    onTap: () => onPressed(speaker),
                    child: TagChip(_label(speaker)),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

/// Диалог «Как зовут 🦊?»: имя (или метка другого собеседника — объединить) либо null.
/// [others] — все собеседники встречи; [hint] — имя по обращению: первым вариантом под полем,
/// с объяснением; [sample] — реплика этого голоса, чтобы вспомнить, кто это.
Future<String?> askSpeakerName(
  BuildContext context,
  String speaker, {
  List<String> others = const [],
  SpeakerNameHint? hint,
  Map<String, String> known = const {},
  String sample = '',
}) =>
    showMacosAlertDialog<String>(
      context: context,
      builder: (context) => _SpeakerNameDialog(
        speaker: speaker,
        hint: hint,
        sample: sample,
        known: known,
        others: [
          for (final s in others)
            if (s != speaker) s,
        ],
      ),
    );

/// Имя собеседника: поле ввода с прежней меткой, Enter — сохранить, Esc — отменить.
class _SpeakerNameDialog extends StatefulWidget {
  const _SpeakerNameDialog({
    required this.speaker,
    required this.others,
    this.hint,
    this.sample = '',
    this.known = const {},
  });

  final String speaker;
  final List<String> others;
  final SpeakerNameHint? hint;
  final String sample;

  /// Имена из других встреч → последняя встреча: подсказки по первым буквам.
  final Map<String, String> known;

  @override
  State<_SpeakerNameDialog> createState() => _SpeakerNameDialogState();
}

class _SpeakerNameDialogState extends State<_SpeakerNameDialog> {
  late final _controller = TextEditingController(
    // Метку «Собеседник N» сразу заменяют — поле пустое; готовое имя — для правки.
    text: widget.speaker.startsWith('Собеседник') ? '' : widget.speaker,
  );

  @override
  void initState() {
    super.initState();
    _controller.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  String? get _name => cleanSpeakerName(_controller.text);

  void _save() {
    final name = _name;
    if (name != null) Navigator.of(context).pop(name);
  }

  static final _line = RegExp(r'^\[([\d:]+)\]\s+[^:]+:\s+(.*)$');

  @override
  Widget build(BuildContext context) {
    final name = _name;
    final merges = name != null && widget.others.contains(name);
    final typography = MacosTheme.of(context).typography;
    final secondary = typography.callout.copyWith(color: secondaryLabel(context));
    final sample = _line.firstMatch(widget.sample);
    final hint = widget.hint;
    // Имена из других встреч по первым буквам: не больше трёх, кроме собеседников этой встречи
    // (на них — объединение) и уже вписанного целиком.
    final typed = _controller.text.trim().toLowerCase();
    final known = typed.isEmpty
        ? const <MapEntry<String, String>>[]
        : widget.known.entries
            .where((e) => e.key.toLowerCase().startsWith(typed) && e.key != name && !widget.others.contains(e.key))
            .take(3)
            .toList();
    // Обращение — первая строка доказательства: «[26:02] Я: Олег, а что…».
    final hintAt = hint == null ? null : _line.firstMatch(hint.evidence.split('\n').first)?[1];
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () => Navigator.of(context).pop(),
      },
      child: MacosAlertDialog(
        appIcon: const MacosIcon(CupertinoIcons.person_crop_circle, size: 48),
        title: Text('Как зовут «${displaySpeaker(widget.speaker)}»?', textAlign: TextAlign.center),
        message: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (sample != null) ...[
              Text(
                'Голос из ${sample[1]}: «${withSpeakerEmoji(sample[2]!)}»',
                textAlign: TextAlign.center,
                maxLines: 3,
                overflow: TextOverflow.ellipsis,
                style: secondary,
              ),
              const SizedBox(height: Gap.small),
            ],
            MacosTextField(
              controller: _controller,
              autofocus: true,
              placeholder: 'Имя',
              placeholderStyle: placeholderStyle(context),
              onSubmitted: (_) => _save(),
            ),
            for (final e in known) ...[
              const SizedBox(height: Gap.tiny),
              Row(
                children: [
                  _HintOption(
                    name: e.key,
                    onPressed: () => _controller
                      ..text = e.key
                      ..selection = TextSelection.collapsed(offset: e.key.length),
                  ),
                  const SizedBox(width: Gap.small),
                  Expanded(
                    child: Text('последний раз — «${e.value}»', maxLines: 2, overflow: TextOverflow.ellipsis, style: secondary),
                  ),
                ],
              ),
            ],
            if (hint != null && hint.name != name) ...[
              const SizedBox(height: Gap.related),
              _HintOption(
                name: hint.name,
                onPressed: () => _controller
                  ..text = hint.name
                  ..selection = TextSelection.collapsed(offset: hint.name.length),
              ),
              Text(
                hintAt == null
                    ? 'Похоже, это ${hint.name}: к нему обратились по имени, и ответил этот голос.'
                    : 'Похоже, это ${hint.name}: в $hintAt к нему обратились по имени, и ответил этот голос.',
                style: secondary,
              ),
            ],
            const SizedBox(height: Gap.small),
            Text(
              merges
                  ? 'Реплики объединятся с «$name» — если это один и тот же человек.'
                  : 'Имя заменит метку в расшифровке и заметках.',
              textAlign: TextAlign.center,
            ),
          ],
        ),
        primaryButton: PushButton(
          controlSize: ControlSize.large,
          onPressed: name == null ? null : _save,
          child: Text(merges ? 'Объединить' : 'Сохранить'),
        ),
        secondaryButton: PushButton(
          controlSize: ControlSize.large,
          secondary: true,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Отменить'),
        ),
      ),
    );
  }
}

/// Предложенное имя под полем: щелчок вписывает его в поле.
class _HintOption extends StatefulWidget {
  const _HintOption({required this.name, required this.onPressed});

  final String name;
  final VoidCallback onPressed;

  @override
  State<_HintOption> createState() => _HintOptionState();
}

class _HintOptionState extends State<_HintOption> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final accent = MacosTheme.of(context).primaryColor;
    return Semantics(
      button: true,
      label: 'Вписать имя ${widget.name}',
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          onTap: widget.onPressed,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: Gap.related, vertical: Gap.tiny),
            decoration: BoxDecoration(
              color: accent.withValues(alpha: _hovered ? 0.22 : 0.12),
              borderRadius: BorderRadius.circular(5),
            ),
            child: Text(widget.name, style: MacosTheme.of(context).typography.body.copyWith(color: accent)),
          ),
        ),
      ),
    );
  }
}

/// Небольшой карандаш рядом с заголовком: серый, при наведении — акцентного цвета.
class _PencilButton extends StatefulWidget {
  const _PencilButton({required this.onPressed});

  final VoidCallback onPressed;

  @override
  State<_PencilButton> createState() => _PencilButtonState();
}

class _PencilButtonState extends State<_PencilButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MacosTooltip(
      message: 'Переименовать',
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          onTap: widget.onPressed,
          child: MacosIcon(
            CupertinoIcons.pencil,
            size: 16,
            color: _hovered
                ? MacosTheme.of(context).primaryColor
                : tertiaryLabel(context),
          ),
        ),
      ),
    );
  }
}

/// Реплики «[мм:сс] Кто: текст»: время — серым моноширинными цифрами, говорящий — полужирным.
/// [pending] — черновики звучащих фраз: серым курсивом с многоточием, после остальных.
class TranscriptLines extends StatefulWidget {
  const TranscriptLines(
    this.lines, {
    super.key,
    this.pending = const [],
    this.onSeek,
    this.onSpeakerTap,
    this.current,
    this.currentKey,
    this.matches = const [],
    this.activeMatch,
    this.matchKey,
    this.marked = const {},
    this.markLabel = false,
    this.onMarkCurrent,
  });

  /// Реплики с пометкой — оранжевым фоном и значком; [markLabel] — со словом «пометка».
  final Set<int> marked;
  final bool markLabel;

  /// «Пометить момент» под звучащей репликой; null — кнопки нет.
  final VoidCallback? onMarkCurrent;

  final List<String> lines;
  final List<String> pending;

  /// Совпадения поиска по расшифровке — подсвечены; [activeMatch] — текущее, на его реплике
  /// [matchKey], чтобы к ней прокрутить.
  final List<TranscriptMatch> matches;
  final int? activeMatch;
  final GlobalKey? matchKey;

  /// Реплика, которая звучит сейчас, — подсвечена; [currentKey] — на ней, чтобы к ней прокрутить.
  final int? current;
  final GlobalKey? currentKey;

  /// Щелчок по времени реплики — слушать запись с этого места (если звук есть).
  final void Function(Duration at)? onSeek;

  /// Щелчок по собеседнику (🦊 или имени) — дать ему имя; «Я» не нажимается.
  final ValueChanged<String>? onSpeakerTap;

  static final _line = RegExp(r'^\[([\d:]+)\]\s+([^:]+):\s+(.*)$');

  @override
  State<TranscriptLines> createState() => _TranscriptLinesState();
}

class _TranscriptLinesState extends State<TranscriptLines> {
  /// По распознавателю щелчка на собеседника — живут, пока жив виджет.
  final _taps = <String, TapGestureRecognizer>{};

  TapGestureRecognizer? _tapFor(String speaker) {
    final onTap = widget.onSpeakerTap;
    if (onTap == null || speaker == meLabel) return null;
    return (_taps[speaker] ??= TapGestureRecognizer())..onTap = () => onTap(speaker);
  }

  @override
  void dispose() {
    for (final tap in _taps.values) {
      tap.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final lines = widget.lines;
    final pending = widget.pending;
    final onSeek = widget.onSeek;
    final lineRe = TranscriptLines._line;
    final typography = MacosTheme.of(context).typography;
    final secondary = secondaryLabel(context);
    final timeStyle = typography.body.copyWith(
      color: secondary,
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    // Время — как в плеере: «31:05», у встреч длиннее часа «1:05:23».
    String shown(String stamp) => switch (parseTimestamp(stamp)) {
          final at? => formatPlayerTime(at),
          null => stamp,
        };
    // Колонка времени — по самой широкой отметке и отступ.
    final widest = [...lines, ...pending]
        .map((l) => shown(lineRe.firstMatch(l)?[1] ?? ''))
        .fold('00:00', (a, b) => b.length > a.length ? b : a);
    final timeWidth = (TextPainter(
          text: TextSpan(text: widest, style: timeStyle),
          textDirection: TextDirection.ltr,
          textScaler: MediaQuery.textScalerOf(context),
        )..layout())
            .width
            .ceilToDouble() +
        Gap.small;
    final active = switch (widget.activeMatch) {
      final i? when i < widget.matches.length => widget.matches[i],
      _ => null,
    };
    final byLine = <int, List<TranscriptMatch>>{};
    for (final match in widget.matches) {
      (byLine[match.line] ??= []).add(match);
    }
    final dark = isDark(context);
    // Как «Найти» в macOS: все совпадения — бледно-жёлтым, текущее — ярко.
    final found = TextStyle(backgroundColor: dark ? const Color(0x66B38F00) : const Color(0x55FFD60A));
    final current = TextStyle(
      backgroundColor: const Color(0xFFFFD60A),
      color: const Color(0xFF000000),
    );
    InlineSpan body(int index, String text) {
      final marks = byLine[index];
      if (marks == null) return TextSpan(text: text);
      var at = 0;
      return TextSpan(children: [
        for (final m in marks) ...[
          if (m.start > at) TextSpan(text: text.substring(at, m.start)),
          TextSpan(text: text.substring(m.start, at = m.end), style: m == active ? current : found),
        ],
        if (at < text.length) TextSpan(text: text.substring(at)),
      ]);
    }

    Widget keyed(int index, Widget child) =>
        index == active?.line ? KeyedSubtree(key: widget.matchKey, child: child) : child;
    return SelectionArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final (index, line) in [...lines, ...pending].indexed) ...[
            keyed(index, Container(
              key: index == widget.current ? widget.currentKey : null,
              margin: const EdgeInsets.only(bottom: Gap.tiny),
              padding: const EdgeInsets.symmetric(horizontal: Gap.tiny + 2, vertical: Gap.tiny),
              decoration: BoxDecoration(
                color: index == widget.current
                    ? MacosTheme.of(context).primaryColor.withValues(alpha: isDark(context) ? 0.22 : 0.12)
                    : widget.marked.contains(index) && index < lines.length
                        ? markColor(context).withValues(alpha: isDark(context) ? 0.16 : 0.09)
                        : null,
                borderRadius: BorderRadius.circular(6),
              ),
              child: switch (lineRe.firstMatch(line)) {
                final m? => Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: timeWidth,
                      child: switch ((onSeek, parseTimestamp(m[1]!))) {
                        (final seek?, final at?) when index < lines.length => _TimeLink(
                          text: shown(m[1]!),
                          style: index == widget.current
                              ? timeStyle.copyWith(color: MacosTheme.of(context).primaryColor)
                              : timeStyle,
                          onTap: () => seek(at),
                        ),
                        _ => Text(shown(m[1]!), style: timeStyle, softWrap: false),
                      },
                    ),
                    // Говорящий — над репликой, мелко и серым.
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text.rich(
                            // Высота строки — по тексту: эмодзи собеседника выше букв и раздвигал бы строки.
                            strutStyle: StrutStyle.fromTextStyle(typography.subheadline, forceStrutHeight: true),
                            TextSpan(
                              text: displaySpeaker(m[2]!),
                              style: typography.subheadline.copyWith(
                                color: secondary,
                                fontWeight: FontWeight.w600,
                              ),
                              // Черновик ещё без голоса — не нажимается.
                              recognizer: index < lines.length ? _tapFor(m[2]!.trim()) : null,
                              mouseCursor: index < lines.length && _tapFor(m[2]!.trim()) != null
                                  ? SystemMouseCursors.click
                                  : null,
                            ),
                          ),
                          const SizedBox(height: 1),
                          if (index < lines.length)
                            Text.rich(
                              TextSpan(children: [
                                body(index, m[3]!),
                                if (widget.marked.contains(index)) ...[
                                  const TextSpan(text: ' '),
                                  WidgetSpan(
                                    alignment: PlaceholderAlignment.middle,
                                    child: Semantics(
                                      label: 'пометка',
                                      child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          const MarkIcon(size: 11),
                                          if (widget.markLabel)
                                            Text(
                                              ' пометка',
                                              style: typography.subheadline.copyWith(color: markColor(context)),
                                            ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ],
                              ]),
                              style: typography.body,
                            )
                          else
                            Text(
                              '${m[3]}…',
                              style: typography.body.copyWith(color: secondary, fontStyle: FontStyle.italic),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
                _ => Text(line, style: typography.body),
              },
            )),
            if (index == widget.current && widget.onMarkCurrent != null)
              Padding(
                padding: const EdgeInsets.only(bottom: Gap.tiny),
                child: Center(child: MarkButton(onPressed: widget.onMarkCurrent)),
              ),
          ],
        ],
      ),
    );
  }
}

/// Совпадение поиска по расшифровке: реплика и отрезок её текста (без времени и говорящего).
typedef TranscriptMatch = ({int line, int start, int end});

/// Где в репликах встречается [query]: без учёта регистра, ё = е. Пустой запрос — нигде.
List<TranscriptMatch> findInTranscript(List<String> lines, String query) {
  String fold(String s) => normalizeForSearch(s.toLowerCase());
  final needle = fold(query.trim());
  if (needle.isEmpty) return const [];
  return [
    for (final (index, line) in lines.indexed)
      if (TranscriptLines._line.firstMatch(line)?[3] case final text?)
        for (final folded in [fold(text)])
          for (var at = folded.indexOf(needle); at >= 0; at = folded.indexOf(needle, at + needle.length))
            (line: index, start: at, end: at + needle.length),
  ];
}

/// Строка поиска по расшифровке на месте заголовка панели: «3 из 12», ↑↓, Return — следующее,
/// ⇧Return — предыдущее, Esc — закрыть.
class _FindBar extends StatelessWidget {
  const _FindBar({
    required this.controller,
    required this.focusNode,
    required this.index,
    required this.count,
    required this.onStep,
    required this.onClose,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final int index;
  final int count;
  final void Function(int step) onStep;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final secondary = secondaryLabel(context);
    Widget arrow(IconData icon, String label, int step) => MacosTooltip(
          message: label,
          child: MacosIconButton(
            semanticLabel: label,
            icon: MacosIcon(icon, size: 13, color: count == 0 ? tertiaryLabel(context) : secondary),
            boxConstraints: const BoxConstraints(minWidth: 24, minHeight: 24),
            padding: const EdgeInsets.all(4),
            onPressed: count == 0 ? null : () => onStep(step),
          ),
        );
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.enter): () => onStep(1),
        const SingleActivator(LogicalKeyboardKey.enter, shift: true): () => onStep(-1),
        const SingleActivator(LogicalKeyboardKey.escape): onClose,
      },
      child: Row(
        children: [
          Expanded(
            child: MacosTextField(
              controller: controller,
              focusNode: focusNode,
              placeholder: 'Найти в расшифровке',
              placeholderStyle: placeholderStyle(context),
              prefix: Padding(
                padding: const EdgeInsets.only(left: 6),
                child: MacosIcon(CupertinoIcons.search, size: 13, color: secondary),
              ),
              suffix: controller.text.trim().isEmpty
                  ? null
                  : Padding(
                      padding: const EdgeInsets.only(right: 6),
                      child: Text(
                        count == 0 ? 'Нет' : '${index + 1} из $count',
                        style: theme.typography.callout.copyWith(
                          color: secondary,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
            ),
          ),
          const SizedBox(width: Gap.tiny),
          arrow(CupertinoIcons.chevron_up, 'Предыдущее · ⇧Return', -1),
          arrow(CupertinoIcons.chevron_down, 'Следующее · Return', 1),
          MacosTooltip(
            message: 'Закрыть поиск · Esc',
            child: MacosIconButton(
              semanticLabel: 'Закрыть поиск',
              icon: MacosIcon(CupertinoIcons.xmark_circle_fill, size: 15, color: tertiaryLabel(context)),
              boxConstraints: const BoxConstraints(minWidth: 24, minHeight: 24),
              padding: const EdgeInsets.all(4),
              onPressed: onClose,
            ),
          ),
        ],
      ),
    );
  }
}

/// Рендер Markdown выжимки: заголовки «##», списки «-»/«*», задачи «- [ ]» и **жирный**.
/// Больше в выжимках Gemma по нашим промптам не встречается.
class SummaryMarkdown extends StatelessWidget {
  const SummaryMarkdown(
    this.markdown, {
    super.key,
    this.onSeek,
    this.meeting,
    this.onTaskDone,
    this.sources,
    this.onSource,
    this.marks = const [],
  });

  /// Пометки «Я»: у пункта с временем рядом — «по вашей пометке».
  final List<MeetingMark> marks;

  final String markdown;

  /// Ответ в чате: «[2]» — плашка с названием второй встречи-источника, щелчок — [onSource]
  /// с её номером. null — номера остаются текстом.
  final List<String>? sources;
  final void Function(int number)? onSource;

  /// Щелчок по времени «[мм:сс]» — слушать запись с этого места; null — время просто меткой.
  final void Function(Duration at)? onSeek;

  /// Встреча этих заметок: задачи раздела «Задачи» показываются как в макете — свои с флажком
  /// (он же отметка в «Моих задачах»), чужие пунктом, ответственный — меткой. null — как есть.
  final Meeting? meeting;

  /// Флажок своей задачи: отметить её выполненной или вернуть в работу.
  final void Function(MeetingTask task, bool done)? onTaskDone;

  static final _heading = RegExp(r'^#{1,6}\s+(.*)$');
  static final _task = RegExp(r'^[-*]\s+\[( |x|X)\]\s+(.*)$');
  static final _bullet = RegExp(r'^[-*]\s+(.*)$');

  @override
  Widget build(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    final tasks = {
      if (meeting case final meeting?)
        for (final task in parseTasks(meeting, markdown)) task.line: task,
    };
    final name = userName.name;
    final mineAny = tasks.values.any((t) => t.isMine(name));
    final blocks = <Widget>[];
    var inTasks = false;
    for (final raw in markdown.split('\n')) {
      final line = raw.trimRight();
      if (line.trim().isEmpty) continue;
      final indent = (line.length - line.trimLeft().length) ~/ 2;
      final text = withSpeakerEmoji(line.trimLeft());
      final heading = _heading.firstMatch(text);
      final task = _task.firstMatch(text);
      final bullet = _bullet.firstMatch(text);
      if (heading != null) {
        final title = heading[1]!;
        inTasks = title.replaceAll('*', '').trim().toLowerCase() == 'задачи';
        final hint = inTasks && mineAny ? 'Ваши отмечены галочкой — они же в «Моих задачах»' : null;
        blocks.add(
          Padding(
            padding: EdgeInsets.only(top: blocks.isEmpty ? 0 : Gap.group, bottom: Gap.related),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Expanded(
                  child: Text(title, style: typography.title3.copyWith(fontWeight: FontWeight.w600)),
                ),
                if (hint != null)
                  Flexible(
                    child: Text(
                      hint,
                      textAlign: TextAlign.end,
                      style: typography.caption1.copyWith(color: secondaryLabel(context)),
                    ),
                  ),
              ],
            ),
          ),
        );
      } else if (tasks[raw] case final parsed? when inTasks) {
        blocks.add(_meetingTask(context, parsed, parsed.isMine(name)));
      } else if (task != null) {
        final done = task[1] != ' ';
        blocks.add(
          _item(context, indent, done ? CupertinoIcons.checkmark_square : CupertinoIcons.square, task[2]!),
        );
      } else if (bullet != null) {
        blocks.add(_item(context, indent, null, bullet[1]!));
      } else {
        blocks.add(
          Padding(
            padding: const EdgeInsets.only(bottom: Gap.related),
            child: Text.rich(_inline(text, typography.body)),
          ),
        );
      }
    }
    return SelectionArea(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: blocks,
      ),
    );
  }

  /// Задача встречи: флажок (своя) или точка, текст, время и ответственный меткой.
  Widget _meetingTask(BuildContext context, MeetingTask task, bool mine) {
    final typography = MacosTheme.of(context).typography;
    final onDone = onTaskDone;
    return Padding(
      padding: const EdgeInsets.only(bottom: Gap.related),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Та же колонка, что у точек списков: текст задач на одной линии с остальными пунктами.
          SizedBox(
            width: 22,
            child: mine
                ? Padding(
                    padding: const EdgeInsets.only(top: 1),
                    child: Align(
                      alignment: Alignment.topLeft,
                      child: MacosCheckbox(
                        value: task.done,
                        semanticLabel: 'Выполнено: ${task.title}',
                        onChanged: onDone == null ? null : (value) => onDone(task, value),
                      ),
                    ),
                  )
                : Text('•', style: typography.body.copyWith(color: secondaryLabel(context))),
          ),
          Expanded(
            child: Text.rich(
              TextSpan(
                style: typography.body.copyWith(
                  color: task.done ? secondaryLabel(context) : null,
                ),
                children: [
                  TextSpan(
                    text: withSpeakerEmoji(task.title),
                    style: TextStyle(decoration: task.done ? TextDecoration.lineThrough : null),
                  ),
                  if (task.at case final at?) ...[
                    const TextSpan(text: '  '),
                    WidgetSpan(
                      alignment: PlaceholderAlignment.middle,
                      child: TimeChip(formatPlayerTime(at), onTap: switch (onSeek) {
                        final seek? => () => seek(at),
                        _ => null,
                      }),
                    ),
                    if (nearMark(at, marks)) ...[
                      const TextSpan(text: ' '),
                      const WidgetSpan(alignment: PlaceholderAlignment.middle, child: MarkChip()),
                    ],
                  ],
                  if (task.owner.isNotEmpty) ...[
                    const TextSpan(text: '  '),
                    WidgetSpan(
                      alignment: PlaceholderAlignment.middle,
                      child: TagChip(withSpeakerEmoji(task.owner)),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _item(BuildContext context, int indent, IconData? icon, String text) {
    final typography = MacosTheme.of(context).typography;
    return Padding(
      padding: EdgeInsets.only(left: 18.0 * indent, bottom: Gap.tiny),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 22,
            child: icon != null
                ? Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: MacosIcon(
                      icon,
                      size: 14,
                      color: secondaryLabel(context),
                    ),
                  )
                : Text(
                    '•',
                    style: typography.body.copyWith(
                      color: secondaryLabel(context),
                    ),
                  ),
          ),
          Expanded(child: Text.rich(_inline(text, typography.body))),
        ],
      ),
    );
  }

  static final _inlineRe =
      RegExp(r'\*\*(.+?)\*\*|\[(\d{1,2}:\d{2}(?::\d{2})?)\]|\[(\d{1,2}(?:\s*,\s*\d{1,2})*)\]');

  /// **жирный** → полужирный шрифт; «[мм:сс]» → синяя метка времени; «[1]», «[1, 3]» в ответе
  /// чата — плашки встреч-источников.
  TextSpan _inline(String text, TextStyle style) {
    final spans = <InlineSpan>[];
    var last = 0;
    var markShown = false;
    for (final m in _inlineRe.allMatches(text)) {
      if (m.start > last) {
        spans.add(TextSpan(text: text.substring(last, m.start)));
      }
      if (m[1] case final bold?) {
        spans.add(TextSpan(text: bold, style: const TextStyle(fontWeight: FontWeight.w600)));
      } else if (m[3] case final numbers?) {
        final sources = this.sources;
        final cited = [
          for (final part in numbers.split(','))
            if (int.tryParse(part.trim()) case final n? when sources != null && n >= 1 && n <= sources.length) n,
        ];
        if (cited.isEmpty) {
          spans.add(TextSpan(text: m[0]));
        } else {
          for (final n in cited) {
            spans.add(
              WidgetSpan(
                alignment: PlaceholderAlignment.middle,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 2),
                  child: TimeChip(
                    sources![n - 1],
                    maxWidth: 280,
                    semanticLabel: 'Открыть встречу «${sources[n - 1]}»',
                    onTap: switch (onSource) {
                      final open? => () => open(n),
                      _ => null,
                    },
                  ),
                ),
              ),
            );
          }
        }
      } else if (parseTimestamp(m[2]!) case final at?) {
        spans.add(
          WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: TimeChip(formatPlayerTime(at), onTap: switch (onSeek) {
              final seek? => () => seek(at),
              _ => null,
            }),
          ),
        );
        // Пункт рядом с пометкой — «по вашей пометке», один раз на пункт.
        if (!markShown && nearMark(at, marks)) {
          markShown = true;
          spans.add(const WidgetSpan(
            alignment: PlaceholderAlignment.middle,
            child: Padding(padding: EdgeInsets.only(left: 4), child: MarkChip()),
          ));
        }
      } else {
        spans.add(TextSpan(text: m[0]));
      }
      last = m.end;
    }
    if (last < text.length) spans.add(TextSpan(text: text.substring(last)));
    return TextSpan(style: style, children: spans);
  }
}

/// Время реплики, по щелчку — слушать запись с этого места; при наведении — цвет акцента.
class _TimeLink extends StatefulWidget {
  const _TimeLink({required this.text, required this.style, required this.onTap});

  final String text;
  final TextStyle style;
  final VoidCallback onTap;

  @override
  State<_TimeLink> createState() => _TimeLinkState();
}

class _TimeLinkState extends State<_TimeLink> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: Text(
          widget.text,
          softWrap: false,
          style: _hovered ? widget.style.copyWith(color: MacosTheme.of(context).primaryColor) : widget.style,
        ),
      ),
    );
  }
}

/// «Рабочая встреча ▾» над заметками и на экране записи. [selectedId] — шаблон встречи
/// (null, удалённый или пустой — шаблон по умолчанию); [onChanged] null — неактивна.
/// [rewritesNotes] — у встречи уже есть заметки: другой шаблон напишет их заново, меню
/// предупреждает об этом первой строкой. После разделителя — «Изменить шаблоны…»
/// ([onEditTemplates] с выбранным шаблоном): выбранный шаблон он не меняет.
class NoteTemplatePicker extends StatelessWidget {
  const NoteTemplatePicker({
    super.key,
    required this.selectedId,
    required this.onChanged,
    this.onEditTemplates,
    this.rewritesNotes = false,
  });

  final String? selectedId;
  final void Function(NoteTemplate template)? onChanged;
  final void Function(String templateId)? onEditTemplates;
  final bool rewritesNotes;

  static const rewriteHint = 'Другой шаблон — заметки будут написаны заново';

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: noteTemplates,
      builder: (context, _) {
        final selected = noteTemplates.resolve(selectedId);
        final onChanged = this.onChanged;
        final onEditTemplates = this.onEditTemplates;
        // Галочка — у выбранного, у остальных на её месте отступ: названия в одну колонку.
        // Знак, а не значок: при наведении он белеет вместе с текстом пункта.
        final font = _menuFont(context);
        Widget item(String text, {bool checked = false}) => Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(width: 18, child: Text(checked ? '✓' : '', style: font)),
                Text(text, style: font),
              ],
            );
        // Подписи нет: рядом с датой встречи шаблон понятен по названию, подсказка — при наведении.
        return MacosTooltip(
          message: 'Шаблон заметок',
          // Подпись кнопки берёт шрифт из DefaultTextStyle, а не из темы.
          child: DefaultTextStyle.merge(
            style: font,
            child: MacosPulldownButton(
            title: selected.name,
            disabledTitle: selected.name,
            style: MacosTheme.of(context).typography.body,
            items: onChanged == null
                ? null
                : [
                    if (rewritesNotes) ...[
                      MacosPulldownMenuItem(enabled: false, title: item(rewriteHint)),
                      const MacosPulldownMenuDivider(),
                    ],
                    for (final t in noteTemplates.all)
                      if (t.usable || t.id == selected.id)
                        MacosPulldownMenuItem(
                          label: t.name,
                          title: item(t.name, checked: t.id == selected.id),
                          onTap: () {
                            if (t.id != selected.id) onChanged(t);
                          },
                        ),
                    if (onEditTemplates != null) ...[
                      const MacosPulldownMenuDivider(),
                      MacosPulldownMenuItem(
                        label: 'Изменить шаблоны…',
                        title: item('Изменить шаблоны…'),
                        onTap: () => onEditTemplates(selected.id),
                      ),
                    ],
                  ],
            ),
          ),
        );
      },
    );
  }
}

/// Шрифт темы для пунктов меню macos_ui: их стиль задаёт только размер и цвет (цвет при
/// наведении остаётся от меню), а шрифт без темы в снимках для README не находится.
TextStyle _menuFont(BuildContext context) {
  final body = MacosTheme.of(context).typography.body;
  return TextStyle(fontFamily: body.fontFamily, fontFamilyFallback: body.fontFamilyFallback);
}

/// Пункт меню ⋯ встречи; null в списке — разделитель. [onTap] null — пункт неактивен.
class MeetingMenuEntry {
  const MeetingMenuEntry(this.label, this.onTap, [this.shortcut = '']);

  final String label;
  final VoidCallback? onTap;

  /// Клавиши пункта в строке меню — для подсказки, нажимаются там же.
  final String shortcut;
}

/// Кнопка ⋯ в тулбаре встречи: меню с пунктами меню «Встреча» и тем, чего там нет.
class MeetingMenuButton extends StatelessWidget {
  const MeetingMenuButton({super.key, required this.entries, this.tooltip = 'Действия со встречей'});

  final List<MeetingMenuEntry?> entries;
  final String tooltip;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    // Клавиши — справа, в одну колонку: ширина пункта — по самым длинным подписи и клавишам.
    double width(String text) => (TextPainter(
          text: TextSpan(text: text, style: theme.typography.body.copyWith(fontSize: 13)),
          textDirection: TextDirection.ltr,
          textScaler: MediaQuery.textScalerOf(context),
        )..layout())
            .width;
    final labels = entries.nonNulls.map((e) => width(e.label)).fold(0.0, (a, b) => a > b ? a : b);
    final keys = entries.nonNulls.map((e) => width(e.shortcut)).fold(0.0, (a, b) => a > b ? a : b);
    final itemWidth = (labels + Gap.group * 2 + keys).ceilToDouble();
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: MacosTooltip(
        message: tooltip,
        child: MacosPulldownButtonTheme(
          data: MacosPulldownButtonTheme.of(context).copyWith(
            iconColor: theme.brightness.resolve(
              const Color.fromRGBO(0, 0, 0, 0.5),
              const Color.fromRGBO(255, 255, 255, 0.5),
            ),
          ),
          child: MacosPulldownButton(
            icon: CupertinoIcons.ellipsis_circle,
            menuAlignment: PulldownMenuAlignment.right,
            items: [
              for (final entry in entries)
                if (entry == null)
                  const MacosPulldownMenuDivider()
                else
                  MacosPulldownMenuItem(
                    label: entry.label,
                    enabled: entry.onTap != null,
                    onTap: entry.onTap,
                    title: SizedBox(
                      width: itemWidth,
                      child: Row(
                        children: [
                          Expanded(child: Text(entry.label, style: _menuFont(context))),
                          if (entry.shortcut.isNotEmpty)
                            Opacity(opacity: 0.55, child: Text(entry.shortcut, style: _menuFont(context))),
                        ],
                      ),
                    ),
                  ),
            ],
          ),
        ),
      ),
    );
  }
}

/// «Заметки · Gemma 4 E4B, 11:49»; написаны в другой день — с датой.
String _notesByLine(({String? model, DateTime at}) by, Meeting meeting) {
  final at = by.at;
  final start = meeting.startedAt;
  final sameDay = at.year == start.year && at.month == start.month && at.day == start.day;
  final time = '${at.hour.toString().padLeft(2, '0')}:${at.minute.toString().padLeft(2, '0')}';
  final when = sameDay ? time : formatMeetingTime(at).toLowerCase();
  return by.model == null ? 'Заметки · $when' : 'Заметки · ${by.model}, $when';
}

bool _findingTasks(String stage) => stage.startsWith('Ищу задачи');

final _sectionHeading = RegExp(r'^#{1,3}\s+\S', multiLine: true);

/// Какой раздел заметок сейчас пишется: (номер, сколько всего) по заголовкам уже написанного
/// [text] и разделам [template] вместе с задачами и открытыми вопросами.
(int, int) notesSection(String text, NoteTemplate template) {
  final total = template.allSectionTitles.length;
  final written = _sectionHeading.allMatches(text).length;
  return (written.clamp(1, total < 1 ? 1 : total), total);
}

/// Плашка «Gemma пишет заметки · задачи и открытые вопросы. Следующую встречу уже можно
/// записывать.» с «Остановить».
class _NotesProgressBanner extends StatelessWidget {
  const _NotesProgressBanner({required this.stage, required this.onStop, this.section});

  final String stage;

  /// Раздел, который пишется, и сколько их: «раздел 2 из 5».
  final (int, int)? section;
  final VoidCallback? onStop;

  @override
  Widget build(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    final model = summaryModelChoice.external != null ? 'Модель' : summaryModelChoice.name;
    final (title, detail) = switch (stage) {
      'Пишу выжимку…' || 'Пишу заметки…' => ('$model пишет заметки', switch (section) {
          (final n, final total) when total > 1 => 'раздел $n из $total',
          _ => null,
        }),
      _ when _findingTasks(stage) => ('$model пишет заметки', 'задачи и открытые вопросы'),
      _ => (stage.replaceAll('…', ''), null),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: Gap.small, vertical: Gap.related + 2),
      decoration: BoxDecoration(
        color: MacosTheme.of(context).primaryColor.withValues(alpha: isDark(context) ? 0.16 : 0.10),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          const ProgressCircle(radius: 7),
          const SizedBox(width: Gap.small),
          Expanded(
            child: Text.rich(
              TextSpan(
                style: typography.body,
                children: [
                  TextSpan(text: title, style: const TextStyle(fontWeight: FontWeight.w600)),
                  TextSpan(
                    text: '${detail == null ? '' : ' · $detail'}. Следующую встречу уже можно записывать.',
                    style: TextStyle(color: secondaryLabel(context)),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: Gap.small),
          PushButton(
            controlSize: ControlSize.regular,
            secondary: true,
            onPressed: onStop,
            child: const Text('Остановить'),
          ),
        ],
      ),
    );
  }
}

/// Три серые полоски на месте ещё не написанного текста.
class _SkeletonLines extends StatelessWidget {
  const _SkeletonLines();

  @override
  Widget build(BuildContext context) {
    final color = MacosColors.systemGrayColor.resolveFrom(context).withValues(alpha: 0.18);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final width in const [0.8, 0.62, 0.7])
          Padding(
            padding: const EdgeInsets.only(bottom: Gap.related),
            child: FractionallySizedBox(
              widthFactor: width,
              child: Container(height: 8, decoration: BoxDecoration(color: color, borderRadius: BorderRadius.circular(4))),
            ),
          ),
      ],
    );
  }
}
