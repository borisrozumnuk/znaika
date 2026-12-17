import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/cupertino.dart';
import 'package:macos_ui/macos_ui.dart';

import 'app_globals.dart';
import 'echo_filter.dart';
import 'live_transcriber.dart';
import 'recorder_controller.dart';
import 'meeting_model.dart';
import 'meeting_view.dart';
import 'meetings.dart';
import 'summarizer.dart';
import 'summary_models.dart';
import 'transcriber.dart';
import 'ui.dart';

class RecorderPage extends StatefulWidget {
  const RecorderPage({super.key, required this.controller, this.onAddTemplate});

  final RecorderController controller;
  final VoidCallback? onAddTemplate;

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

  @override
  void initState() {
    super.initState();
    _recorder.screen.addListener(_updateScreen);
    _recorder.addListener(_updateScreen);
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
    super.dispose();
  }

  void _updateScreen() {
    setState(() {});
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

  @override
  Widget build(BuildContext context) {
    return MacosScaffold(
      toolBar: const ToolBar(title: Text('Новая встреча'), titleWidth: 300),
      children: [
        ContentArea(
          builder: (context, scrollController) {
            _scroll = scrollController;
            return PageContent(controller: scrollController, children: _content(context));
          },
        ),
      ],
    );
  }

  List<Widget> _content(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    final revision = _recorder.revision;
    final recording = _recorder.recording;
    final paused = _recorder.paused;
    final remaining = _recorder.silenceRemaining;
    final error = _recorder.error ?? _error;
    final micDevice = _recorder.micDevice;
    final othersSilent = othersSilentHint(
      recording: recording && !paused,
      recordedFor: _recorder.elapsed.value,
      micSpoke: _recorder.micSpoke,
      systemHeard: _recorder.systemHeard,
    );
    final (title, subtitle) = switch ((recording, _recorder.busy, _processing)) {
      (true, _, _) when paused => ('Пауза', 'Звук не записывается'),
      (true, _, _) => ('Идёт запись', micDevice != null ? 'Микрофон: $micDevice' : 'Системный звук и микрофон'),
      (false, true, _) when _recorder.finishing => ('Обработка встречи', 'Сохраняю запись'),
      (false, true, _) => ('Подготовка…', 'Запускаю запись'),
      (false, false, true) => ('Обработка встречи', 'Распознавание речи на этом Mac'),
      _ when summaryModelChoice.external != null =>
        ('Начать запись', 'Звук остается на Mac. После остановки текст получит внешняя модель.'),
      _ => ('Начать запись', 'Звук собеседников и ваш микрофон. Все остается на этом Mac.'),
    };

    return [
      Row(
        children: [
          RecordButton(
            key: ValueKey(('record', revision)),
            recording: recording,
            onPressed: _recorder.canStop
                ? () => _recorder.stop(revision: revision)
                : _recorder.canStart && !_processing
                ? () => _recorder.start(revision: revision)
                : null,
          ),
          const SizedBox(width: Gap.small),
          if (recording) ...[
            PauseButton(
              key: ValueKey(('pause', revision)),
              paused: paused,
              onPressed: _recorder.canPause
                  ? () => _recorder.pause(revision: revision)
                  : _recorder.canResume
                  ? () => _recorder.resume(revision: revision)
                  : null,
            ),
            const SizedBox(width: Gap.small),
          ],
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(title, style: typography.title2),
                const SizedBox(height: Gap.line),
                Text(subtitle, style: typography.body.copyWith(color: secondaryLabel(context))),
              ],
            ),
          ),
          // На паузе часы серые и мягко мигают раз в секунду — как в «Диктофоне».
          AnimatedOpacity(
            duration: const Duration(milliseconds: 400),
            opacity: paused && DateTime.now().second.isOdd ? 0.35 : 1,
            child: Text(
              formatTimestamp(_recorder.elapsed.value.inSeconds.toDouble()),
              style: typography.largeTitle.copyWith(
                fontWeight: FontWeight.w300,
                fontFeatures: const [FontFeature.tabularFigures()],
                color: recording && !paused ? null : tertiaryLabel(context),
              ),
            ),
          ),
        ],
      ),
      const SizedBox(height: Gap.group),
      GroupBox(
        child: Column(
          children: [
            LevelMeter(icon: CupertinoIcons.speaker_2, label: othersLabel, db: recording && !paused ? _recorder.levels.system : null),
            const SizedBox(height: Gap.small),
            LevelMeter(icon: CupertinoIcons.mic, label: meLabel, db: recording && !paused ? _recorder.levels.mic : null),
          ],
        ),
      ),
      // Шаблон для заметок, которые напишутся после записи (docs/adr/0017).
      // Шаблон для заметок этой записи — до начала и во время записи (docs/adr/0017).
      if (recording || !_processing) ...[
        const SizedBox(height: Gap.small),
        NoteTemplatePicker(
          selectedId: _recorder.templateId,
          onAddTemplate: widget.onAddTemplate,
          onChanged: _recorder.busy ? null : (template) => _recorder.selectTemplate(template.id),
        ),
      ],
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
      if (recording && remaining != null) ...[
        const SizedBox(height: Gap.small),
        Callout(
          kind: CalloutKind.warning,
          text: '${_minutes(RecorderController.silenceLimit)} тишины — запись остановится через '
              '${remaining.inSeconds.clamp(0, 999)} с.',
          action: PushButton(
            controlSize: ControlSize.regular,
            onPressed: _recorder.keepRecording,
            child: const Text('Продолжить запись'),
          ),
        ),
      ],
      if (recording) ...[
        const SizedBox(height: Gap.group),
        const SectionHeader('Расшифровка'),
        // Эхо собеседников в микрофоне скрывается на лету; если «оригинал» ещё
        // не распознан, реплика видна и исчезнет, когда он появится.
        if (_recorder.lines.isEmpty && _recorder.partials.isEmpty)
          Text('Реплики появятся здесь по ходу разговора.',
              style: typography.body.copyWith(color: secondaryLabel(context)))
        else
          TranscriptLines(
            [for (final u in dropEchoes(_recorder.lines)) _named(u).line],
            pending: _pendingLines(),
            onSpeakerTap: _nameSpeaker,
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
      if (_transcript != null && !recording) ...[
        const SizedBox(height: Gap.group),
        Disclosure(
          title: _transcript!.utterances.isEmpty ? 'Речь не найдена' : 'Расшифровка · ${_transcript!.utterances.length} реплик',
          child: TranscriptLines(_transcript!.utterances.map((u) => u.line).toList()),
        ),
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
