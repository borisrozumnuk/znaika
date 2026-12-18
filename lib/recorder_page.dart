import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/cupertino.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:macos_window_utils/widgets/macos_toolbar_passthrough.dart';

import 'app_globals.dart';
import 'echo_filter.dart';
import 'live_transcriber.dart';
import 'marks_ui.dart';
import 'meeting_model.dart';
import 'meeting_view.dart';
import 'meetings.dart';
import 'recorder_controller.dart';
import 'summarizer.dart';
import 'summary_models.dart';
import 'transcriber.dart';
import 'ui.dart';
import 'window_shell.dart';

export 'recorder_controller.dart';

/// Экран записи: «Новая встреча» с кнопкой «Начать запись» или идущая запись — название,
/// часы, пауза, остановка, звук каналов, пометки и расшифровка на лету. Сама запись —
/// в [RecorderController]: ею управляют и окно, и меню «Встреча», и строка меню macOS.
class RecorderPage extends StatefulWidget {
  const RecorderPage({super.key, required this.controller, this.onEditTemplates, this.firstMeeting = false});

  final RecorderController controller;

  /// «Изменить шаблоны…» в списке шаблонов — настройки на выбранном шаблоне.
  final void Function(String templateId)? onEditTemplates;

  /// Встреч ещё нет: пустой экран «Запишите первую встречу».
  final bool firstMeeting;

  @override
  State<RecorderPage> createState() => _RecorderPageState();
}

class _RecorderPageState extends State<RecorderPage> {
  RecorderController get _recorder => widget.controller;
  ScrollController? _scroll;
  int _lineCount = 0;
  bool _transcribing = false;
  Transcript? _transcript;
  String? _summaryStage;
  String? _summary;
  String? _error;

  bool get _processing => _transcribing || _summaryStage != null;

  /// Пометка, у которой сейчас вписывают подпись; [_editingNew] — только что поставленная.
  int? _editingMark;
  bool _editingNew = false;
  final _markCaption = TextEditingController();
  final _markFocus = FocusNode();
  late final StreamSubscription<int> _markAdded;

  @override
  void initState() {
    super.initState();
    _recorder.screen.addListener(_updateScreen);
    _recorder.addListener(_updateScreen);
    _markAdded = _recorder.markAdded.listen(_onMarkAdded);
    // Самопроверка без UI: ZNAIKA_SELFTEST=N — записать N секунд, вывести итог и выйти.
    final selftest = int.tryParse(Platform.environment['ZNAIKA_SELFTEST'] ?? '');
    if (selftest != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        exit(await _recorder.selftest(selftest, pauseInterval: Platform.environment['ZNAIKA_SELFTEST_PAUSE']));
      });
    }
    // ZNAIKA_TRANSCRIBE=<папка записи> — расшифровать готовую запись, вывести и выйти.
    // ZNAIKA_SUMMARIZE=<папка записи> — расшифровать, сделать выжимку, вывести и выйти.
    final summarizeDir = Platform.environment['ZNAIKA_SUMMARIZE'];
    if (summarizeDir != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        await _transcribe(summarizeDir);
        _printSelftestTranscript();
        final watch = Stopwatch()..start();
        await _summarize(summarizeDir, MeetingModel.current(summaryModelChoice));
        stdout.writeln('SELFTEST summary in ${watch.elapsedMilliseconds} ms');
        stdout.writeln(_summary ?? '');
        if (_error != null) stdout.writeln('SELFTEST error: $_error');
        exit(_error == null ? 0 : 1);
      });
    }
    // ZNAIKA_LIVE=<wav 16 кГц> [ZNAIKA_LIVE_SECONDS=300] — подать запись в расшифровку
    // на лету в реальном темпе (как собеседников) и вывести, через сколько после конца
    // фразы появлялась каждая реплика.
    final liveFile = Platform.environment['ZNAIKA_LIVE'];
    if (liveFile != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _liveSelftest(liveFile));
    }
    // ZNAIKA_IMPORT=<wav 16 кГц> [ZNAIKA_IMPORT_AT=<ISO-время начала>] — готовая запись
    // (например, звук из видео созвона) становится встречей: всё, что после обычной записи.
    // Звук один, поэтому все голоса идут как собеседники, без «Я».
    final importFile = Platform.environment['ZNAIKA_IMPORT'];
    if (importFile != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _import(importFile));
    }
    // ZNAIKA_RESUMMARIZE=<папка записи> — заметки по готовому transcript.md (как
    // «Пересоздать заметки»: имена собеседников в нём сохраняются), вывести и выйти.
    final resummarizeDir = Platform.environment['ZNAIKA_RESUMMARIZE'];
    if (resummarizeDir != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        final provider = MeetingModel.current(summaryModelChoice).provider();
        final lines = (await File('$resummarizeDir/transcript.md').readAsLines()).where((l) => l.startsWith('[')).toList();
        // ZNAIKA_STOP_AFTER=N — через N с нажать «Остановить», затем сделать заметки заново:
        // проверка, что остановка прерывает модель и она остаётся рабочей.
        final stopAfter = int.tryParse(Platform.environment['ZNAIKA_STOP_AFTER'] ?? '');
        if (stopAfter != null) {
          final stop = NotesStop();
          final stopWatch = Stopwatch()..start();
          Future<void>.delayed(Duration(seconds: stopAfter), stop.stop);
          try {
            await writeMeetingNotes(provider, lines, outFile: File('$resummarizeDir/summary.md'), stop: stop);
            stdout.writeln('SELFTEST stop: заметки успели до остановки');
          } on NotesStopped {
            stdout.writeln('SELFTEST stop: остановлено через ${stopWatch.elapsedMilliseconds} ms');
          }
        }
        final watch = Stopwatch()..start();
        final summary = await writeMeetingNotes(
          provider,
          lines,
          outFile: File('$resummarizeDir/summary.md'),
          onProgress: (stage) => stdout.writeln('SELFTEST ${watch.elapsedMilliseconds ~/ 1000}s $stage'),
        );
        stdout.writeln('SELFTEST summary in ${watch.elapsedMilliseconds} ms');
        // Встреча из списка — как после «Пересоздать заметки»: пометка снята, поиск обновлён.
        final meetings = await _recorder.store.list();
        final meeting = meetings.where((m) => m.dir.absolute.path == Directory(resummarizeDir).absolute.path).firstOrNull;
        if (meeting != null) await _recorder.store.notesRegenerated(meeting);
        stdout.writeln(summary);
        exit(0);
      });
    }
    final transcribeDir = Platform.environment['ZNAIKA_TRANSCRIBE'];
    if (transcribeDir != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        await _transcribe(transcribeDir);
        _printSelftestTranscript();
        exit(_error == null ? 0 : 1);
      });
    }
  }

  Future<void> _liveSelftest(String wavPath) async {
    final seconds = int.tryParse(Platform.environment['ZNAIKA_LIVE_SECONDS'] ?? '') ?? 300;
    final all = readWav(await File(wavPath).readAsBytes());
    final samples = all.length > seconds * sampleRate ? all.sublist(0, seconds * sampleRate) : all;
    final live = await LiveTranscriber.start(modelsDir);
    await live.ready;
    final watch = Stopwatch()..start();
    final delays = <double>[];
    // Куски одной фразы (разрезанной по смене голоса) приходят пачкой, когда фраза кончилась:
    // задержка — от конца последнего куска пачки.
    final batch = <Utterance>[];
    live.utterances.listen((u) {
      if (batch.isEmpty) {
        final arrived = watch.elapsedMilliseconds / 1000;
        Timer(const Duration(milliseconds: 50), () {
          final delay = arrived - batch.map((u) => u.end).reduce(math.max);
          delays.add(delay);
          for (final u in batch) {
            stdout.writeln('SELFTEST +${delay.toStringAsFixed(2)} с ${u.line}');
          }
          batch.clear();
        });
      }
      batch.add(u);
    });
    // Порции по 0,1 с в темпе записи.
    const chunk = sampleRate ~/ 10;
    for (var at = 0; at < samples.length; at += chunk) {
      final ahead = at / sampleRate - watch.elapsedMilliseconds / 1000;
      if (ahead > 0) await Future<void>.delayed(Duration(milliseconds: (ahead * 1000).round()));
      live.feed('system', Float32List.sublistView(samples, at, math.min(at + chunk, samples.length)));
    }
    await Future<void>.delayed(const Duration(seconds: 1));
    final utterances = await live.finish();
    delays.sort();
    String at(double q) => delays.isEmpty ? '-' : delays[((delays.length - 1) * q).round()].toStringAsFixed(2);
    stdout.writeln('SELFTEST live ${samples.length ~/ sampleRate} с, реплик ${utterances.length}, '
        'голосов ${speakersOf([for (final u in utterances) u.line]).length}; задержка медиана ${at(0.5)} с, '
        '90% ${at(0.9)} с, макс ${at(1)} с');
    exit(0);
  }

  Future<void> _import(String wavPath) async {
    final model = MeetingModel.current(summaryModelChoice);
    final startedAt = DateTime.tryParse(Platform.environment['ZNAIKA_IMPORT_AT'] ?? '') ?? DateTime.now();
    final dir = await _recorder.store.create(startedAt);
    await File(wavPath).copy('${dir.path}/system.wav');
    stdout.writeln('SELFTEST import ${dir.path}');
    var watch = Stopwatch()..start();
    await _transcribe(dir.path);
    final t = _transcript;
    stdout.writeln('SELFTEST transcript ${t?.audioSeconds.toStringAsFixed(0)}s audio, '
        '${t?.utterances.length} реплик, ${speakersOf([for (final u in t?.utterances ?? <Utterance>[]) u.line]).length} '
        'собеседников in ${watch.elapsedMilliseconds} ms');
    if (_error != null) stdout.writeln('SELFTEST error: $_error');
    watch = Stopwatch()..start();
    await _summarize(dir.path, model);
    stdout.writeln('SELFTEST summary in ${watch.elapsedMilliseconds} ms');
    watch = Stopwatch()..start();
    var title = '';
    final summary = _summary;
    if (summary != null && summary.isNotEmpty) {
      title = await createMeetingTitle(model.provider(), summary,
          onError: (error) => stdout.writeln('SELFTEST title error: $error'));
    }
    stdout.writeln('SELFTEST title «$title» in ${watch.elapsedMilliseconds} ms');
    await _recorder.store.finish(dir, title: title, durationSeconds: t?.audioSeconds);
    if (_error == null && t != null) await _recorder.store.archiveAudio(dir);
    if (_error != null) stdout.writeln('SELFTEST error: $_error');
    exit(_error == null ? 0 : 1);
  }

  void _printSelftestTranscript() {
    final t = _transcript;
    if (t != null) {
      stdout.writeln('SELFTEST transcript ${t.audioSeconds.toStringAsFixed(1)}s audio in ${t.elapsed.inMilliseconds} ms');
      for (final u in t.utterances) {
        stdout.writeln('SELFTEST ${u.line}');
      }
    }
    if (_error != null) stdout.writeln('SELFTEST error: $_error');
  }

  @override
  void dispose() {
    _recorder.screen.removeListener(_updateScreen);
    _recorder.removeListener(_updateScreen);
    _markAdded.cancel();
    _markCaption.dispose();
    _markFocus.dispose();
    super.dispose();
  }

  void _updateScreen() {
    // Запись кончилась — правка подписи пометки тоже.
    final marks = _recorder.marks.length;
    setState(() {
      if (_editingMark case final i? when !_recorder.recording || i >= marks) _editingMark = null;
    });
    final previous = _lineCount;
    _lineCount = _recorder.lines.length;
    if (_lineCount <= previous) return;
    // Прокручиваем к новой реплике, если пользователь и так внизу.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final scroll = _scroll;
      if (scroll != null && scroll.hasClients && scroll.position.extentAfter < 200) {
        scroll.animateTo(scroll.position.maxScrollExtent,
            duration: const Duration(milliseconds: 200), curve: Curves.easeOut);
      }
    });
  }

  Future<void> _transcribe(String recordingDir) async {
    setState(() {
      _transcribing = true;
      _transcript = null;
    });
    try {
      final transcript = await transcribeRecording(recordingDir: recordingDir, modelsDir: modelsDir);
      setState(() => _transcript = transcript);
    } catch (e) {
      setState(() => _error = 'Расшифровка: $e');
    } finally {
      setState(() => _transcribing = false);
    }
  }

  Future<void> _summarize(String recordingDir, MeetingModel model) async {
    final transcript = _transcript;
    if (transcript == null || transcript.utterances.isEmpty) return;
    setState(() {
      _summaryStage = 'Подготовка…';
      _summary = null;
    });
    try {
      await waitForSummaryModel(model.local, (stage) => setState(() => _summaryStage = stage));
      final summary = await writeMeetingNotes(
        model.provider(),
        transcript.utterances.map((u) => u.line).toList(),
        outFile: File('$recordingDir/summary.md'),
        onProgress: (stage) => setState(() => _summaryStage = stage),
        onText: (text) => setState(() => _summary = text),
      );
      setState(() => _summary = summary);
    } catch (e) {
      setState(() => _error = 'Выжимка: $e');
    } finally {
      setState(() => _summaryStage = null);
    }
  }

  Utterance _named(Utterance u) => Utterance(u.start, u.end, _recorder.nameOf(u.speaker), u.text);

  Future<void> _nameSpeaker(String shown) async {
    final lines = _recorder.lines;
    final shownAll = {for (final u in lines) if (u.speaker != meLabel) _named(u).speaker}.toList();
    final name = await askSpeakerName(context, shown, others: shownAll);
    if (name == null || name == shown || !mounted || lines != _recorder.lines) return;
    _recorder.nameSpeaker(shown, name);
  }

  /// Черновики по времени начала. Черновик «Я», пока звучит черновик собеседников,
  /// почти наверняка эхо из динамиков — его не показываем.
  List<String> _pendingLines() {
    final partials = _recorder.partials;
    final shown = partials.values.where((p) => !(p.channel == 'mic' && partials.containsKey('system'))).toList()
      ..sort((a, b) => a.start.compareTo(b.start));
    return [for (final p in shown) Utterance(p.start, p.start, p.speaker, p.text).line];
  }

  /// Пометку поставили — кнопкой, ⌃⌥M или из списка встреч: сразу даём вписать подпись.
  void _onMarkAdded(int i) {
    if (!mounted) return;
    _saveMarkCaption();
    setState(() {
      _editingMark = i;
      _editingNew = true;
      _markCaption.clear();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _markFocus.requestFocus());
  }

  void _saveMarkCaption() {
    final i = _editingMark;
    if (i == null) return;
    setState(() => _editingMark = null);
    _recorder.setMarkText(i, _markCaption.text);
  }

  /// Щелчок по пометке — правка её подписи.
  void _editMark(int i) {
    _saveMarkCaption();
    final marks = _recorder.marks;
    if (i >= marks.length) return;
    setState(() {
      _editingMark = i;
      _editingNew = false;
      _markCaption.text = marks[i].text;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _markFocus.requestFocus());
  }

  /// Крестик или «Удалить пометку».
  void _deleteMark(int i) {
    setState(() {
      _editingMark = switch (_editingMark) {
        final e? when e == i => null,
        final e? when e > i => e - 1,
        final e => e,
      };
    });
    _recorder.deleteMark(i);
  }

  /// Пауза или продолжение — кнопкой окна; команда устаревшего состояния не выполняется.
  void _togglePause(int revision) =>
      _recorder.paused ? _recorder.resume(revision: revision) : _recorder.pause(revision: revision);


  @override
  Widget build(BuildContext context) {
    // Ширина нужна полосе окна: её кнопки не должны уходить в меню «»» узкого окна.
    return LayoutBuilder(builder: (context, constraints) => _scaffold(context, constraints.maxWidth));
  }

  Widget _scaffold(BuildContext context, double width) {
    return MacosScaffold(
      // Во время записи название, часы и кнопки — в полосе окна, как заголовок у разделов.
      toolBar: _recorder.recording
          ? _recordingToolBar(context, width)
          : const ToolBar(decoration: BoxDecoration(border: Border())),
      children: [
        ContentArea(
          builder: (context, scrollController) {
            _scroll = scrollController;
            if (!_recorder.recording) return _idle(context);
            final marks = RecordingMarksPanel(
              marks: _recorder.marks,
              editing: _editingMark,
              caption: _markCaption,
              focusNode: _markFocus,
              model: summaryModelChoice.external != null ? 'Модель' : summaryModelChoice.name,
              onMark: _recorder.busy ? null : _recorder.addMark,
              onCaptionDone: _saveMarkCaption,
              onEdit: _editMark,
              onDelete: _deleteMark,
              editingNew: _editingNew,
              inline: width < _marksColumnMin,
            );
            final header = Padding(
              padding: const EdgeInsets.fromLTRB(Gap.group, Gap.tiny, Gap.group, Gap.group),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: _content(context)),
            );
            // Узко для колонки — пометки над расшифровкой, всё одной прокруткой.
            if (width < _marksColumnMin) {
              return ListView(
                controller: scrollController,
                children: [
                  header,
                  Container(height: 1, color: MacosTheme.of(context).dividerColor),
                  Padding(
                    padding: const EdgeInsets.all(Gap.group),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [marks, const SizedBox(height: Gap.group), ..._liveTranscript(context)],
                    ),
                  ),
                ],
              );
            }
            // Сверху на всю ширину — шапка и уровни; под чертой — расшифровка и справа «Пометки».
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                header,
                Container(height: 1, color: MacosTheme.of(context).dividerColor),
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      Expanded(
                        child: ListView(
                          controller: scrollController,
                          padding: const EdgeInsets.all(Gap.group),
                          children: _liveTranscript(context),
                        ),
                      ),
                      marks,
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ],
    );
  }

  /// Колонка «Пометки» справа — с такой ширины экрана записи; уже — пометки над расшифровкой.
  static const _marksColumnMin = 640.0;

  /// Полоса окна уже — «Пауза» и «Остановить» без подписей, только значками.
  static const _compactControls = 600.0;

  /// Записи нет: «Новая встреча» с «Начать запись» и шаблоном заметок, не запустилась —
  /// почему и «Начать запись» ещё раз, или встреч ещё нет — «Запишите первую встречу».
  Widget _idle(BuildContext context) {
    if (_recorder.finishing) return const Center(child: ActivityRow('Сохраняю запись…'));
    if (_recorder.busy) return const Center(child: ActivityRow('Запускаю запись…'));
    final error = _recorder.error ?? _error;
    final revision = _recorder.revision;
    final external = summaryModelChoice.external != null;
    final downloading = !external && !summaryModelChoice.ready;
    return EmptyState(
      icon: CupertinoIcons.mic,
      title: widget.firstMeeting ? 'Запишите первую встречу' : 'Новая встреча',
      text: external
          ? 'Znaika запишет вас и собеседников и расшифрует разговор на этом Mac. '
              'Заметки по тексту напишет внешняя модель.'
          : 'Znaika запишет вас и собеседников, расшифрует разговор и напишет заметки. Всё — на этом Mac.',
      children: [
        if (error != null) ...[
          Callout(kind: CalloutKind.error, text: error),
          const SizedBox(height: Gap.small),
        ],
        MacosTooltip(
          message: 'Начать запись · ⌃⌥R',
          child: PushButton(
            key: ValueKey(('start', revision)),
            controlSize: ControlSize.large,
            onPressed: _recorder.canStart && !_processing ? () => _recorder.start(revision: revision) : null,
            child: const Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                MacosIcon(CupertinoIcons.circle_fill, size: 8, color: MacosColors.white),
                SizedBox(width: 6),
                Text('Начать запись'),
                SizedBox(width: 6),
                Text('⌃⌥R', style: TextStyle(color: Color(0xB3FFFFFF))),
              ],
            ),
          ),
        ),
        const SizedBox(height: Gap.group),
        // Шаблон — до начала записи; по ходу его можно сменить в шапке записи.
        Wrap(
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: Gap.small,
          runSpacing: Gap.tiny,
          children: [
            Text('Шаблон заметок', style: MacosTheme.of(context).typography.body.copyWith(color: secondaryLabel(context))),
            _templatePicker(),
          ],
        ),
        if (downloading)
          EmptyStateNote(
            '${summaryModelChoice.name} ещё скачивается — расшифровка заработает сразу, '
            'а заметки появятся, когда загрузка закончится.',
          ),
      ],
    );
  }

  /// Шаблон заметок этой записи; во время записи запоминается в папке встречи.
  Widget _templatePicker() => NoteTemplatePicker(
        selectedId: _recorder.templateId,
        onEditTemplates: widget.onEditTemplates,
        onChanged: _recorder.busy ? null : (template) => _recorder.selectTemplate(template.id),
      );

  /// Во время записи в полосе окна: название (можно вписать), часы, «Пауза» и «Остановить».
  ToolBar _recordingToolBar(BuildContext context, double width) {
    final typography = MacosTheme.of(context).typography;
    final titleStyle = typography.title1.copyWith(fontSize: 20);
    return ToolBar(
      // Вся полоса — заголовок: часы и кнопки в одном ряду с названием, сжимается только
      // название. Отдельные кнопки полосы в узком окне ушли бы в меню «»».
      titleWidth: math.max(0, width - pageTitleInset - Gap.related - 1),
      height: pageBandHeight,
      padding: const EdgeInsets.fromLTRB(pageTitleInset, 4, Gap.related, 4),
      decoration: const BoxDecoration(border: Border()),
      // Название — заголовком, как у встречи: подсказка «Без названия» серая, рядом карандаш.
      title: Row(
        children: [
          Expanded(
            child: MacosToolbarPassthrough(
              child: Row(
                children: [
                  Flexible(
              child: IntrinsicWidth(
                child: MacosTextField(
                  controller: _recorder.title,
                  placeholder: untitledMeeting,
                  style: titleStyle,
                  // Свой цвет подсказки: системный поле пересчитывает заново, и в тёмной теме
                  // он выходит светлотемным — почти чёрным. Обычный Color поле не пересчитывает.
                  placeholderStyle: titleStyle.copyWith(color: Color(tertiaryLabel(context).toARGB32())),
                  decoration: const BoxDecoration(),
                  focusedDecoration: const BoxDecoration(),
                  padding: EdgeInsets.zero,
                  maxLines: 1,
                ),
              ),
            ),
                  const SizedBox(width: Gap.related),
                  MacosIcon(CupertinoIcons.pencil, size: 13, color: tertiaryLabel(context)),
                ],
              ),
            ),
          ),
          const SizedBox(width: Gap.small),
          MacosToolbarPassthrough(child: _recordingControls(context, compact: width < _compactControls)),
        ],
      ),
    );
  }

  /// Часы, «Пауза» и «Остановить»; [compact] — кнопки только значками.
  Widget _recordingControls(BuildContext context, {required bool compact}) {
    final typography = MacosTheme.of(context).typography;
    final paused = _recorder.paused;
    // Ключ с ревизией: кнопка, нажатая до команды из меню или строки меню macOS, —
    // уже другой виджет, и отпускание мыши не повторяет устаревшую команду.
    final revision = _recorder.revision;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        // На паузе часы серые и мягко мигают раз в секунду — как в «Диктофоне».
        AnimatedOpacity(
          duration: const Duration(milliseconds: 400),
          opacity: paused && DateTime.now().second.isOdd ? 0.35 : 1,
          child: Text(
            _recorder.elapsedText,
            style: typography.largeTitle.copyWith(
              fontWeight: FontWeight.w300,
              fontFeatures: const [FontFeature.tabularFigures()],
              color: paused ? tertiaryLabel(context) : null,
            ),
          ),
        ),
        const SizedBox(width: Gap.small),
        MacosTooltip(
          message: paused ? 'Продолжить запись' : 'Пауза: звук не пишется, часы стоят',
          child: PushButton(
            key: ValueKey(('pause', revision)),
            controlSize: ControlSize.regular,
            secondary: true,
            onPressed: _recorder.canPause || _recorder.canResume ? () => _togglePause(revision) : null,
            child: Semantics(
              label: paused ? 'Продолжить' : 'Пауза',
              excludeSemantics: true,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  MacosIcon(
                    paused ? CupertinoIcons.play_fill : CupertinoIcons.pause_fill,
                    size: 11,
                    color: MacosTheme.of(context).typography.body.color,
                  ),
                  if (!compact) ...[const SizedBox(width: 5), Text(paused ? 'Продолжить' : 'Пауза')],
                ],
              ),
            ),
          ),
        ),
        const SizedBox(width: Gap.related),
        MacosTooltip(
          message: 'Остановить запись · ⌃⌥R',
          child: DestructiveButton(
            key: ValueKey(('stop', revision)),
            onPressed: _recorder.canStop ? () => _recorder.stop(revision: revision) : null,
            child: Semantics(
              label: 'Остановить',
              excludeSemantics: true,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const MacosIcon(CupertinoIcons.stop_fill, size: 10, color: MacosColors.white),
                  if (!compact) ...[const SizedBox(width: 5), const Text('Остановить')],
                ],
              ),
            ),
          ),
        ),
        const SizedBox(width: Gap.small),
      ],
    );
  }

  /// Под полосой окна: с какого времени идёт запись, шаблон заметок и подсказка о названии.
  List<Widget> _recordingHeader(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    final start = _recorder.startedAt ?? DateTime.now();
    final paused = _recorder.paused;
    final since = '${start.hour.toString().padLeft(2, '0')}:${start.minute.toString().padLeft(2, '0')}';
    final secondary = typography.body.copyWith(color: secondaryLabel(context));
    final model = summaryModelChoice.external != null ? 'Модель' : summaryModelChoice.name;
    return [
      Wrap(
        spacing: Gap.small,
        runSpacing: Gap.tiny,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Text.rich(
            // По ключу тесты узнают, что на экране — идущая запись или пауза.
            key: ValueKey(paused ? RecorderStatus.paused : RecorderStatus.recording),
            TextSpan(
              style: secondary,
              children: [
                TextSpan(text: '${formatMeetingTime(start).split(',').first}, с $since · '),
                TextSpan(
                  text: paused ? 'на паузе' : 'идёт запись',
                  style: paused ? TextStyle(color: MacosColors.systemOrangeColor.resolveFrom(context)) : null,
                ),
              ],
            ),
          ),
          _templatePicker(),
        ],
      ),
      const SizedBox(height: Gap.tiny),
      Text(
        'Название и заметки $model напишет после остановки — или введите название сами',
        style: typography.callout.copyWith(color: tertiaryLabel(context)),
      ),
    ];
  }

  List<Widget> _content(BuildContext context) {
    final r = _recorder;
    final micDevice = r.micDevice;
    final live = r.recording && !r.paused;
    final remaining = r.silenceRemaining;
    final error = r.error ?? _error;
    final othersSilent = othersSilentHint(
      recording: live && !r.othersMuted,
      recordedFor: r.recordedFor,
      micSpoke: r.micSpoke,
      systemHeard: r.systemHeard,
    );
    return [
      ..._recordingHeader(context),
      const SizedBox(height: Gap.small),
      // Два канала рядом: собеседники — системный звук, вы — микрофон. Слева у каждого —
      // кнопка, которая выключает его звук.
      Row(
        children: [
          MuteButton(mic: false, muted: r.othersMuted, onPressed: r.busy ? null : () => r.toggleMute(mic: false)),
          const SizedBox(width: Gap.small),
          Expanded(
            child: LevelMeter(
              label: r.othersMuted ? '$othersLabel · звук выключен' : '$othersLabel · системный звук',
              db: live && !r.othersMuted ? r.levels.system : null,
            ),
          ),
          const SizedBox(width: Gap.group + Gap.small),
          MuteButton(mic: true, muted: r.micMuted, onPressed: r.busy ? null : () => r.toggleMute(mic: true)),
          const SizedBox(width: Gap.small),
          Expanded(
            child: LevelMeter(
              label: r.micMuted ? 'Вы · микрофон выключен' : 'Вы · ${micDevice ?? 'микрофон'}',
              db: live && !r.micMuted ? r.levels.mic : null,
            ),
          ),
        ],
      ),
      if (othersSilent) ...[
        const SizedBox(height: Gap.small),
        Callout(
          kind: CalloutKind.warning,
          text: 'Не слышно собеседников. Если вы на созвоне — проверьте, что у Znaika есть '
              'разрешение на запись системного звука.',
          action: PushButton(
            controlSize: ControlSize.regular,
            secondary: true,
            onPressed: openSystemAudioSettings,
            child: const Text('Открыть настройки'),
          ),
        ),
      ],
      if (error != null) ...[
        const SizedBox(height: Gap.small),
        Callout(kind: CalloutKind.error, text: error),
      ],
      if (r.recording && remaining != null) ...[
        const SizedBox(height: Gap.small),
        Callout(
          kind: CalloutKind.warning,
          text: '${_minutes(RecorderController.silenceLimit)} тишины — запись остановится через '
              '${remaining.inSeconds.clamp(0, 999)} с.',
          action: PushButton(
            controlSize: ControlSize.regular,
            onPressed: r.keepRecording,
            child: const Text('Продолжить запись'),
          ),
        ),
      ],
      if (_transcribing) ...[
        const SizedBox(height: Gap.group),
        const ActivityRow('Расшифровка…'),
      ],
      if (_summaryStage != null || _summary != null) ...[
        const SizedBox(height: Gap.group),
        const SectionHeader('Заметки'),
        if (_summaryStage != null) ...[ActivityRow(_summaryStage!), const SizedBox(height: Gap.small)],
        if (_summary != null) SummaryMarkdown(_summary!),
      ],
      if (_transcript != null && !r.recording) ...[
        const SizedBox(height: Gap.group),
        Disclosure(
          title: _transcript!.utterances.isEmpty ? 'Речь не найдена' : 'Расшифровка · ${_transcript!.utterances.length} реплик',
          child: TranscriptLines(_transcript!.utterances.map((u) => u.line).toList()),
        ),
      ],
    ];
  }

  /// Расшифровка по ходу записи — под чертой, слева от «Пометок».
  List<Widget> _liveTranscript(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    return [
      if (_recorder.recording) ...[
        const SectionHeader('Расшифровка'),
        // Эхо собеседников в микрофоне скрывается на лету; если «оригинал» ещё
        // не распознан, реплика видна и исчезнет, когда он появится.
        if (_recorder.lines.isEmpty && _recorder.partials.isEmpty)
          Text('Реплики появятся здесь по ходу разговора.',
              style: typography.body.copyWith(color: secondaryLabel(context)))
        else
          Builder(builder: (context) {
            final lines = [for (final u in dropEchoes(_recorder.lines)) _named(u).line];
            return TranscriptLines(
              lines,
              pending: _pendingLines(),
              onSpeakerTap: _nameSpeaker,
              marked: markedLines(lines, _recorder.marks),
              markLabel: true,
            );
          }),
      ],
    ];
  }
}

/// «5 минут», «1 минута», «2 минуты», «30 с».
String _minutes(Duration d) {
  if (d.inMinutes == 0) return '${d.inSeconds} с';
  final m = d.inMinutes;
  final word = m % 10 == 1 && m % 100 != 11
      ? 'минута'
      : (m % 10 >= 2 && m % 10 <= 4 && (m % 100 < 12 || m % 100 > 14) ? 'минуты' : 'минут');
  return '$m $word';
}

/// Подсказка «не слышно собеседников» — во время записи, когда похоже на отсутствие
/// разрешения на системный звук: macOS тогда не сообщает об ошибке, а отдаёт тишину
/// из нулей. Отличить её от «на Mac ничего не играет» нельзя, поэтому подсказываем, только
/// если запись идёт уже минуту, вы говорили (микрофон слышал речь), а от собеседников —
/// ни единого звука. Появился хоть какой-то звук — подсказки нет до конца записи.
bool othersSilentHint({
  required bool recording,
  required Duration recordedFor,
  required bool micSpoke,
  required bool systemHeard,
}) =>
    recording && micSpoke && !systemHeard && recordedFor >= const Duration(minutes: 1);

/// «Системные настройки → Конфиденциальность и безопасность → Запись экрана и системного
/// звука» (там же раздел «Только системный звук»).
Future<void> openSystemAudioSettings() async {
  await Process.run('open', ['x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture']);
}

/// Кнопка у индикатора канала: выключает звук своего микрофона ([mic]) или собеседников.
/// Выключенный — красный перечёркнутый значок.
class MuteButton extends StatelessWidget {
  const MuteButton({super.key, required this.mic, required this.muted, required this.onPressed});

  final bool mic;
  final bool muted;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final label = switch ((mic, muted)) {
      (true, false) => 'Выключить свой микрофон',
      (true, true) => 'Включить свой микрофон',
      (false, false) => 'Выключить звук собеседников',
      (false, true) => 'Включить звук собеседников',
    };
    final red = MacosColors.systemRedColor.resolveFrom(context);
    final icon = switch ((mic, muted)) {
      (true, false) => CupertinoIcons.mic_fill,
      (true, true) => CupertinoIcons.mic_slash_fill,
      (false, false) => CupertinoIcons.speaker_2_fill,
      (false, true) => CupertinoIcons.speaker_slash_fill,
    };
    return MacosTooltip(
      message: muted
          ? '$label. Сейчас вместо звука пишется тишина'
          : '$label: вместо звука запишется тишина, запись идёт дальше',
      child: Semantics(
        toggled: muted,
        child: MacosIconButton(
          semanticLabel: label,
          icon: MacosIcon(icon, size: 15, color: muted ? red : secondaryLabel(context)),
          backgroundColor: muted ? red.withValues(alpha: isDark(context) ? 0.25 : 0.12) : MacosColors.transparent,
          boxConstraints: const BoxConstraints.tightFor(width: 30, height: 30),
          shape: BoxShape.rectangle,
          borderRadius: BorderRadius.circular(7),
          padding: EdgeInsets.zero,
          onPressed: onPressed,
        ),
      ),
    );
  }
}
