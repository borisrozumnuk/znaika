import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/cupertino.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:meet_capture/meet_capture.dart';

import 'app_globals.dart';
import 'echo_filter.dart';
import 'live_transcriber.dart';
import 'log.dart';
import 'meeting_model.dart';
import 'meeting_view.dart';
import 'meetings.dart';
import 'summarizer.dart';
import 'summary_models.dart';
import 'transcriber.dart';
import 'ui.dart';

/// Запись новой встречи: запись → расшифровка на лету → выжимка → заголовок.
/// Управление записью снаружи экрана записи: пункт строки меню.
class RecorderController {
  Future<bool?> Function()? _toggle;

  /// Начать запись или остановить идущую. true — запись началась, false — остановлена,
  /// null — сейчас нельзя (запись запускается или встреча ещё обрабатывается).
  Future<bool?> toggle() => _toggle?.call() ?? Future.value(null);
}

/// Записанная встреча, которую осталось обработать: дорасшифровать, написать заметки
/// и заголовок. Обрабатывается в фоне — экран записи сразу готов к следующей встрече.
class RecordedMeeting {
  const RecordedMeeting({
    required this.dir,
    required this.transcribe,
    required this.summarize,
    required this.model,
    this.readSavedSummary,
  });

  /// null при возобновлении, если прежний профиль недоступен
  final MeetingModel? model;
  final Future<String?> Function()? readSavedSummary;

  final Directory dir;

  /// Дорасшифровать (остаток на лету или, если она не поднялась, файлы целиком),
  /// сохранить transcript.md и вернуть реплики «[мм:сс] Кто: текст».
  final Future<List<String>> Function() transcribe;

  /// Писать ли заметки и заголовок (самопроверка без ZNAIKA_FULL — нет).
  final bool summarize;
}

/// Демо-состояние экрана записи для скриншотов README (test/readme_screenshots_test.dart):
/// идёт запись столько-то, уже распознанные реплики и черновик звучащей фразы.
/// В приложении не используется.
@visibleForTesting
({Duration elapsed, String micDevice, List<Utterance> lines, PartialUtterance? partial, CaptureLevels levels})?
    debugRecorderDemo;

class RecorderPage extends StatefulWidget {
  const RecorderPage({
    super.key,
    required this.store,
    required this.recording,
    required this.onRecorded,
    this.controller,
    this.onAddTemplate,
  });

  /// «Добавить шаблон…» в списке шаблонов — настройки с новым шаблоном.
  final VoidCallback? onAddTemplate;

  final RecorderController? controller;

  final MeetingStore store;

  /// Идёт ли запись — для строки «Новая запись» в боковой панели.
  final ValueNotifier<bool> recording;

  /// Запись остановлена, встреча уже в списке: открыть её и обработать в фоне.
  /// Future завершается, когда обработка закончена.
  final Future<void> Function(RecordedMeeting meeting) onRecorded;

  @override
  State<RecorderPage> createState() => _RecorderPageState();
}

class _RecorderPageState extends State<RecorderPage> {
  bool _recording = false;
  bool _busy = false;
  CaptureStarted? _started;
  CaptureLevels _levels = const CaptureLevels();
  StreamSubscription<CaptureLevels>? _levelsSub;
  DateTime? _startedAt;
  Timer? _clock;

  /// Автоостановка: когда в последний раз звучала речь (реплика или черновик фразы)
  /// и когда остановим запись, если речь так и не появится.
  DateTime _lastSpeechAt = DateTime.now();

  /// Подсказка «не слышно собеседников»: в канале собеседников был хоть какой-то звук
  /// и микрофон уже слышал вашу речь (см. [othersSilentHint]).
  bool _systemHeard = false;
  bool _micSpoke = false;
  DateTime? _autoStopAt;

  /// Расшифровка на лету работает — без неё тишину не отличить, автоостановки нет.
  bool _liveOk = false;

  /// Пауза: звук не пишется; часы стоят. Сколько всего длились паузы и когда началась текущая.
  bool _paused = false;
  DateTime? _pausedAt;
  Duration _pausedTotal = Duration.zero;
  List<CapturedFile> _files = [];
  String? _recordingDir;

  /// Шаблон заметок этой записи — выбран до начала или во время записи; null — шаблон
  /// по умолчанию. После записи сбрасывается: следующая начнётся снова с шаблона по умолчанию.
  String? _templateId;
  bool _transcribing = false;
  Transcript? _transcript;
  LiveTranscriber? _live;
  StreamSubscription<AudioChunk>? _audioSub;
  StreamSubscription<Utterance>? _liveSub;
  StreamSubscription<PartialUtterance>? _partialSub;

  /// Черновики звучащих фраз по каналам.
  final _partials = <String, PartialUtterance>{};

  /// Реплики, распознанные во время записи, по порядку времени.
  final _liveUtterances = <Utterance>[];

  /// Имена, данные собеседникам во время записи: метка голоса на лету («Собеседник 3») →
  /// имя. Показываются сразу во всех репликах этого голоса (и в новых), а после «Стоп»
  /// переносятся в расшифровку (LiveTranscriber.finish).
  final _speakerNames = <String, String>{};
  ScrollController? _scroll;
  String? _summaryStage;
  String? _summary;
  String? _error;

  bool get _processing => _transcribing || _summaryStage != null;

  @override
  void initState() {
    super.initState();
    widget.controller?._toggle = _toggle;
    if (debugRecorderDemo case final demo?) {
      _recording = true;
      _startedAt = DateTime.now().subtract(demo.elapsed);
      _started = CaptureStarted(micDevice: demo.micDevice);
      _liveUtterances.addAll(demo.lines);
      if (demo.partial case final p?) _partials[p.channel] = p;
      _levels = demo.levels;
      _systemHeard = true;
      // Строка «Идёт запись» в боковой панели.
      WidgetsBinding.instance.addPostFrameCallback((_) => widget.recording.value = true);
    }
    // Самопроверка без UI: ZNAIKA_SELFTEST=N — записать N секунд, вывести итог и выйти.
    final selftest = int.tryParse(Platform.environment['ZNAIKA_SELFTEST'] ?? '');
    if (selftest != null) WidgetsBinding.instance.addPostFrameCallback((_) => _selftest(selftest));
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
        final meetings = await widget.store.list();
        final meeting = meetings.where((m) => m.dir.absolute.path == Directory(resummarizeDir).absolute.path).firstOrNull;
        if (meeting != null) await widget.store.notesRegenerated(meeting);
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
    final dir = await widget.store.create(startedAt);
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
    await widget.store.finish(dir, title: title, durationSeconds: t?.audioSeconds);
    if (_error == null && t != null) await widget.store.archiveAudio(dir);
    if (_error != null) stdout.writeln('SELFTEST error: $_error');
    exit(_error == null ? 0 : 1);
  }

  Future<bool?> _toggle() async {
    if (_busy || _processing) return null;
    if (_recording) {
      // Не ждём обработки: запись уже остановлена, заметки допишутся сами.
      unawaited(_stopAndFinish());
      return false;
    }
    await _start();
    return _recording ? true : null;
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

  Future<void> _selftest(int seconds) async {
    await _start();
    if (_error != null) {
      stdout.writeln('SELFTEST start error: $_error');
      exit(1);
    }
    stdout.writeln('SELFTEST mic=${_started?.micDevice} bluetooth=${_started?.micIsBluetooth}');
    // ZNAIKA_SELFTEST_PAUSE=5-10 — пауза с 5-й по 10-ю секунду записи.
    final pause = RegExp(r'^(\d+)-(\d+)$').firstMatch(Platform.environment['ZNAIKA_SELFTEST_PAUSE'] ?? '');
    if (pause != null) {
      Future<void>.delayed(Duration(seconds: int.parse(pause[1]!)), _togglePause);
      Future<void>.delayed(Duration(seconds: int.parse(pause[2]!)), _togglePause);
    }
    final started = DateTime.now();
    final live = _live?.utterances.listen((u) {
      final at = DateTime.now().difference(started).inMilliseconds / 1000;
      stdout.writeln('SELFTEST live +${at.toStringAsFixed(1)}s (конец фразы ${u.end.toStringAsFixed(1)}s) ${u.line}');
    });
    final partials = _live?.partials.listen((p) {
      final at = DateTime.now().difference(started).inMilliseconds / 1000;
      stdout.writeln('SELFTEST partial +${at.toStringAsFixed(1)}s ${p.channel}: ${p.text.isEmpty ? '(снят)' : p.text}');
    });
    await Future<void>.delayed(Duration(seconds: seconds));
    // ZNAIKA_FULL=1 — как после кнопки: ещё выжимка и заголовок.
    final full = Platform.environment['ZNAIKA_FULL'] == '1';
    await _stopAndFinish(summarize: full);
    if (full) {
      stdout.writeln('SELFTEST meeting.json ${await File('$_recordingDir/meeting.json').readAsString()}');
    }
    await live?.cancel();
    await partials?.cancel();
    for (final f in _files) {
      stdout.writeln('SELFTEST file ${f.channel} ${f.seconds.toStringAsFixed(1)}s peak=${f.peak.toStringAsFixed(3)} ${f.path}');
    }
    _printSelftestTranscript();
    exit(_error == null ? 0 : 1);
  }

  @override
  void dispose() {
    _live?.cancel();
    _audioSub?.cancel();
    _liveSub?.cancel();
    _partialSub?.cancel();
    _levelsSub?.cancel();
    _clock?.cancel();
    super.dispose();
  }

  Future<void> _start() async {
    setState(() {
      _busy = true;
      _error = null;
      _files = [];
      _transcript = null;
      _summary = null;
      _liveUtterances.clear();
      _speakerNames.clear();
      _partials.clear();
    });
    try {
      // Папка и meeting.json с локальным временем начала.
      final outDir = (await widget.store.create(DateTime.now())).path;
      // Для самопроверки: ZNAIKA_CHANNELS=mic или system — писать только один канал.
      final channels = Platform.environment['ZNAIKA_CHANNELS'];
      // Расшифровка на лету: модель грузится в фоне, звук до готовности копится.
      // Если она не поднимется, после остановки расшифруем готовые файлы.
      final live = await LiveTranscriber.start(modelsDir);
      _liveOk = false;
      live.ready.then((_) => _liveOk = true, onError: (Object e) {
        stderr.writeln('Расшифровка на лету недоступна: $e');
      });
      _live = live;
      _liveSub = live.utterances.listen(_addLiveUtterance);
      _partialSub = live.partials.listen((p) => setState(() {
            if (p.text.isEmpty) {
              _partials.remove(p.channel);
            } else {
              _partials[p.channel] = p;
              _heardSpeech();
            }
          }));
      _audioSub = MeetCapture.audio.listen((chunk) => live.feed(chunk.channel, chunk.samples));
      final started = await MeetCapture.start(
        outDir: outDir,
        system: channels == null || channels == 'system',
        mic: channels == null || channels == 'mic',
        streamAudio: true,
      );
      _recordingDir = outDir;
      // Шаблон, выбранный до начала записи.
      if (_templateId case final id?) widget.store.setNoteTemplate(Directory(outDir), id);
      _levelsSub = MeetCapture.levels.listen((levels) => setState(() {
            _levels = levels;
            // −120 дБ — идеальная тишина (нули): так выглядит и канал без разрешения.
            if ((levels.system ?? -120) > -120) _systemHeard = true;
          }));
      _startedAt = DateTime.now();
      _paused = false;
      _pausedAt = null;
      _pausedTotal = Duration.zero;
      _lastSpeechAt = DateTime.now();
      _autoStopAt = null;
      _systemHeard = false;
      _micSpoke = false;
      _clock = Timer.periodic(const Duration(seconds: 1), (_) {
        setState(() {});
        _checkSilence();
      });
      setState(() {
        _started = started;
        _recording = true;
      });
      widget.recording.value = true;
    } catch (e) {
      await _audioSub?.cancel();
      await _liveSub?.cancel();
      _live?.cancel();
      _live = null;
      setState(() => _error = _describeError(e));
    } finally {
      setState(() => _busy = false);
    }
  }

  /// Сколько тишины до предупреждения и сколько ещё ждать после него.
  /// ZNAIKA_SILENCE_LIMIT=<секунды> — для самопроверки.
  static final _silenceLimit = Duration(
    seconds: int.tryParse(Platform.environment['ZNAIKA_SILENCE_LIMIT'] ?? '') ?? 10 * 60,
  );
  static const _autoStopGrace = Duration(minutes: 1);

  void _heardSpeech() {
    _lastSpeechAt = DateTime.now();
    _autoStopAt = null;
  }

  /// Раз в секунду: долгая тишина — предупреждение с обратным отсчётом, затем остановка.
  void _checkSilence() {
    if (!_recording || _busy || !_liveOk || _paused) return;
    final now = DateTime.now();
    if (now.difference(_lastSpeechAt) < _silenceLimit) return;
    final stopAt = _autoStopAt ??= now.add(_autoStopGrace);
    if (now.isAfter(stopAt)) {
      _autoStopAt = null;
      logLine('Запись остановлена: тишина ${_silenceLimit.inSeconds} с');
      _stopAndFinish();
    }
  }

  void _addLiveUtterance(Utterance u) {
    if (u.speaker == meLabel) _micSpoke = true;
    _heardSpeech();
    // Каналы распознаются независимо: вставляем реплику на её место по времени.
    var i = _liveUtterances.length;
    while (i > 0 && _liveUtterances[i - 1].start > u.start) {
      i--;
    }
    setState(() => _liveUtterances.insert(i, u));
    // Прокручиваем к новой реплике, если пользователь и так внизу.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final scroll = _scroll;
      if (scroll != null && scroll.hasClients && scroll.position.extentAfter < 200) {
        scroll.animateTo(scroll.position.maxScrollExtent,
            duration: const Duration(milliseconds: 200), curve: Curves.easeOut);
      }
    });
  }

  Future<void> _stop() async {
    setState(() => _busy = true);
    await _levelsSub?.cancel();
    _clock?.cancel();
    try {
      final stopped = await MeetCapture.stop();
      await _audioSub?.cancel();
      // Хвост записи, не успевший прийти через поток audio.
      for (final chunk in stopped.tail) {
        _live?.feed(chunk.channel, chunk.samples);
      }
      for (final file in stopped.files) {
        for (final change in file.rateChanges) {
          logLine('Запись ${file.channel}: частота устройства сменилась, $change');
        }
      }
      setState(() => _files = stopped.files);
    } catch (e) {
      setState(() => _error = _describeError(e));
    } finally {
      setState(() {
        _recording = false;
        _busy = false;
        _levels = const CaptureLevels();
      });
      widget.recording.value = false;
    }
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

  /// Останавливает запись и отдаёт встречу на обработку: она сразу появляется в списке,
  /// расшифровка, заметки и заголовок дописываются в фоне.
  Future<void> _stopAndFinish({bool summarize = true}) async {
    final model = MeetingModel.current(summaryModelChoice);
    await summaryModelChoice.keepDownloadFor(model.local, () => _finishWithModel(model, summarize));
  }

  Future<void> _finishWithModel(MeetingModel model, bool summarize) async {
    await _stop();
    final dir = _recordingDir;
    _templateId = null;
    final live = _live;
    _live = null;
    final names = Map.of(_speakerNames);
    await _liveSub?.cancel();
    await _partialSub?.cancel();
    if (_error != null || dir == null) {
      live?.cancel();
      return;
    }
    final duration = _files.fold(0.0, (m, f) => f.seconds > m ? f.seconds : m);
    // Заголовок появится, когда будут заметки.
    await widget.store.finish(Directory(dir), title: 'Новая встреча', durationSeconds: duration > 0 ? duration : null);
    // Закроют приложение посреди обработки — при следующем запуске она продолжится.
    await widget.store.setProcessing(
      Directory(dir),
      true,
      operation: summarize ? ProcessingOperation.summarize : ProcessingOperation.transcribe,
      binding: summarize ? model.binding : null,
    );

    Future<List<String>> transcribe() async {
      Transcript? transcript;
      if (live != null) {
        final watch = Stopwatch()..start();
        try {
          transcript = Transcript(await live.finish(names: names), duration, watch.elapsed);
          await saveTranscript(dir, transcript);
        } catch (e) {
          logLine('Расшифровка на лету не удалась, расшифровываю файлы: $e');
          transcript = null;
        }
      }
      transcript ??= await transcribeRecording(recordingDir: dir, modelsDir: modelsDir);
      // Самопроверка печатает расшифровку с экрана записи.
      if (selftestMode && mounted) setState(() => _transcript = transcript);
      return [for (final u in transcript.utterances) u.line];
    }

    // Экран записи готов к следующей встрече; предупреждение о беззвучном
    // системном канале (по _files) остаётся до неё.
    setState(() {
      _liveUtterances.clear();
      _speakerNames.clear();
      _partials.clear();
      _transcript = null;
      _summary = null;
    });
    await widget.onRecorded(RecordedMeeting(
      dir: Directory(dir),
      transcribe: transcribe,
      summarize: summarize,
      model: model,
    ));
  }

  /// Реплика с именем, если его дали голосу во время записи.
  Utterance _named(Utterance u) => switch (_speakerNames[u.speaker]) {
        final name? => Utterance(u.start, u.end, name, u.text),
        _ => u,
      };

  /// Щелчок по собеседнику в расшифровке во время записи: имя сразу у всех его реплик.
  /// [shown] — как он подписан сейчас (🦊 или уже данное имя).
  Future<void> _nameSpeaker(String shown) async {
    final shownAll = {for (final u in _liveUtterances) if (u.speaker != meLabel) _named(u).speaker}.toList();
    final name = await askSpeakerName(context, shown, others: shownAll);
    if (name == null || name == shown || !mounted) return;
    setState(() {
      // Все голоса, подписанные сейчас так же (в том числе слитые раньше под одним именем).
      for (final label in {for (final u in _liveUtterances) u.speaker}) {
        if (label != meLabel && (_speakerNames[label] ?? label) == shown) {
          // Имя другого собеседника или его метка — объединить с ним.
          _speakerNames[label] = name;
        }
      }
    });
  }

  /// Черновики по времени начала. Черновик «Я», пока звучит черновик собеседников,
  /// почти наверняка эхо из динамиков — его не показываем.
  List<String> _pendingLines() {
    final shown = _partials.values.where((p) => !(p.channel == 'mic' && _partials.containsKey('system'))).toList()
      ..sort((a, b) => a.start.compareTo(b.start));
    return [for (final p in shown) Utterance(p.start, p.start, p.speaker, p.text).line];
  }

  /// PlatformException от плагина — показываем только понятный текст.
  String _describeError(Object e) {
    final text = '$e';
    final match = RegExp(r'PlatformException\([^,]*, (.*?), null').firstMatch(text);
    return match?.group(1) ?? text;
  }

  /// Пауза / продолжение записи. Устройства не останавливаются — пропускается звук.
  Future<void> _togglePause() async {
    if (!_recording || _busy) {
      logLine('Пауза: сейчас нельзя (запись: $_recording, занято: $_busy)');
      return;
    }
    if (_paused) {
      logLine('Запись продолжена: ${await MeetCapture.resume()}');
      setState(() {
        _pausedTotal += DateTime.now().difference(_pausedAt!);
        _pausedAt = null;
        _paused = false;
        _heardSpeech();
      });
    } else {
      logLine('Запись на паузе: ${await MeetCapture.pause()}');
      _live?.pause();
      setState(() {
        _paused = true;
        _pausedAt = DateTime.now();
        _autoStopAt = null;
        _partials.clear();
      });
    }
  }

  /// Сколько идёт запись без пауз.
  Duration get _recordedFor {
    final start = _startedAt;
    if (start == null || !_recording) return Duration.zero;
    final now = DateTime.now();
    final paused = _pausedTotal + (_pausedAt == null ? Duration.zero : now.difference(_pausedAt!));
    return now.difference(start) - paused;
  }

  /// Время записи без пауз.
  String get _elapsed {
    if (!_recording) return '00:00';
    final s = _recordedFor.inSeconds;
    final mm = (s ~/ 60 % 60).toString().padLeft(2, '0');
    final ss = (s % 60).toString().padLeft(2, '0');
    return s >= 3600 ? '${s ~/ 3600}:$mm:$ss' : '$mm:$ss';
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
    final micDevice = _started?.micDevice;
    final othersSilent = othersSilentHint(
      recording: _recording && !_paused,
      recordedFor: _recordedFor,
      micSpoke: _micSpoke,
      systemHeard: _systemHeard,
    );
    final (title, subtitle) = switch ((_recording, _busy, _processing)) {
      (true, _, _) when _paused => ('Пауза', 'Звук не записывается'),
      (true, _, _) => ('Идёт запись', micDevice != null ? 'Микрофон: $micDevice' : 'Системный звук и микрофон'),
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
            recording: _recording,
            onPressed: (_busy || _processing) ? null : (_recording ? _stopAndFinish : _start),
          ),
          const SizedBox(width: Gap.small),
          if (_recording) ...[
            PauseButton(paused: _paused, onPressed: _busy ? null : _togglePause),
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
            opacity: _paused && DateTime.now().second.isOdd ? 0.35 : 1,
            child: Text(
              _elapsed,
              style: typography.largeTitle.copyWith(
                fontWeight: FontWeight.w300,
                fontFeatures: const [FontFeature.tabularFigures()],
                color: _recording && !_paused ? null : tertiaryLabel(context),
              ),
            ),
          ),
        ],
      ),
      const SizedBox(height: Gap.group),
      GroupBox(
        child: Column(
          children: [
            LevelMeter(icon: CupertinoIcons.speaker_2, label: othersLabel, db: _recording && !_paused ? _levels.system : null),
            const SizedBox(height: Gap.small),
            LevelMeter(icon: CupertinoIcons.mic, label: meLabel, db: _recording && !_paused ? _levels.mic : null),
          ],
        ),
      ),
      // Шаблон для заметок, которые напишутся после записи (docs/adr/0017).
      // Шаблон для заметок этой записи — до начала и во время записи (docs/adr/0017).
      if (_recording || !_processing) ...[
        const SizedBox(height: Gap.small),
        NoteTemplatePicker(
          selectedId: _templateId,
          onAddTemplate: widget.onAddTemplate,
          onChanged: _busy
              ? null
              : (template) {
                  final dir = _recordingDir;
                  if (_recording && dir != null) widget.store.setNoteTemplate(Directory(dir), template.id);
                  setState(() => _templateId = template.id);
                },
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
      if (_error != null) ...[
        const SizedBox(height: Gap.small),
        Callout(kind: CalloutKind.error, text: _error!),
      ],
      if (_recording && _autoStopAt != null) ...[
        const SizedBox(height: Gap.small),
        Callout(
          kind: CalloutKind.warning,
          text: '${_minutes(_silenceLimit)} тишины — запись остановится через '
              '${_autoStopAt!.difference(DateTime.now()).inSeconds.clamp(0, 999)} с.',
          action: PushButton(
            controlSize: ControlSize.regular,
            onPressed: () => setState(_heardSpeech),
            child: const Text('Продолжить запись'),
          ),
        ),
      ],
      if (_recording) ...[
        const SizedBox(height: Gap.group),
        const SectionHeader('Расшифровка'),
        // Эхо собеседников в микрофоне скрывается на лету; если «оригинал» ещё
        // не распознан, реплика видна и исчезнет, когда он появится.
        if (_liveUtterances.isEmpty && _partials.isEmpty)
          Text('Реплики появятся здесь по ходу разговора.',
              style: typography.body.copyWith(color: secondaryLabel(context)))
        else
          TranscriptLines(
            [for (final u in dropEchoes(_liveUtterances)) _named(u).line],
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
      if (_transcript != null && !_recording) ...[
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
