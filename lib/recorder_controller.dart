import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:meet_capture/meet_capture.dart';

import 'app_globals.dart';
import 'echo_filter.dart';
import 'live_transcriber.dart';
import 'log.dart';
import 'meeting_model.dart';
import 'meetings.dart';
import 'transcriber.dart';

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

  /// Чем писать заметки; null при возобновлении, если прежний профиль недоступен.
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
/// идёт запись столько-то, уже распознанные реплики, черновик звучащей фразы и пометки.
/// В приложении не используется.
@visibleForTesting
({
  Duration elapsed,
  String micDevice,
  List<Utterance> lines,
  PartialUtterance? partial,
  CaptureLevels levels,
  List<MeetingMark> marks,
})? debugRecorderDemo;

/// Идущая запись для боковой панели и списка встреч: вписанное название (null — не вписали),
/// сколько идёт («12:34»), с какого времени («14:05»), на паузе ли.
typedef RecordingStatus = ({String? title, String elapsed, String since, bool paused});

/// Нет записи, идёт запись или пауза.
enum RecorderStatus { idle, recording, paused }

/// Итог команды записи: [skipped] — команда сейчас недоступна или устарела (её построили
/// при другой [RecorderController.revision]), [error] — что пошло не так.
class RecorderResult {
  const RecorderResult._({this.skipped = false, this.error});

  final bool skipped;
  final String? error;
}

/// Запись встречи — одна на всё окно. Ею управляют экран записи, меню «Встреча», список
/// встреч, автоостановка и строка меню macOS (docs/spec/menu-bar-recording.md).
/// Слушатели узнают о смене доступных команд; уровни звука, часы и расшифровка на лету —
/// в [screen] и [elapsed], чтобы строка меню не перестраивалась каждый кадр.
class RecorderController extends ChangeNotifier {
  RecorderController({
    required this.store,
    required this.onRecorded,
    this.startLive = LiveTranscriber.start,
    this.now = DateTime.now,
    this.recordingOnScreen = _never,
  }) {
    if (debugRecorderDemo case final demo?) {
      final session = _current = _Recording(Directory(''))
        ..started = CaptureStarted(micDevice: demo.micDevice)
        ..levels = demo.levels
        ..systemHeard = true
        ..lines.addAll(demo.lines);
      if (demo.partial case final p?) session.partials[p.channel] = p;
      _marks.addAll(demo.marks);
      _startedAt = now().subtract(demo.elapsed);
      _elapsed.value = demo.elapsed;
      _status = RecorderStatus.recording;
    }
    title.addListener(_publish);
    _publish();
  }

  final MeetingStore store;
  final Future<void> Function(RecordedMeeting meeting, {required bool open}) onRecorded;
  final Future<LiveTranscriber> Function(String) startLive;
  final DateTime Function() now;

  /// Открыт ли сейчас экран записи. Автоостановка открывает записанную встречу только
  /// тогда: на неё смотрят. Иначе человек читает другую встречу или чат, и уводить его
  /// оттуда, когда он ничего не нажимал, нельзя.
  final bool Function() recordingOnScreen;

  static bool _never() => false;

  RecorderStatus _status = RecorderStatus.idle;
  RecorderStatus get status => _status;
  bool get recording => status != RecorderStatus.idle;
  bool get paused => status == RecorderStatus.paused;
  RecorderStatus? _beforeCommand;
  bool get busy => _beforeCommand != null;
  bool get finishing => busy && !recording && _beforeCommand != RecorderStatus.idle;
  bool _disposed = false;
  int _revision = 0;

  /// Растёт с каждой сменой состояния. Кнопка или меню запоминают её при построении
  /// и передают с командой: команда устаревшего состояния не выполняется.
  int get revision => _revision;
  String? _error;
  String? get error => _error;

  bool get canStart => !_disposed && !busy && !recording;
  bool get canPause => canStop && !paused;
  bool get canResume => canStop && paused;
  bool get canStop => !_disposed && !busy && recording;

  void _changed() {
    _revision++;
    _publish();
    if (!_disposed) notifyListeners();
  }

  /// Название встречи — можно вписать во время записи; пустое — «Без названия», и тогда
  /// название после остановки напишет модель.
  final title = TextEditingController();

  final _ongoing = ValueNotifier<RecordingStatus?>(null);

  /// Идущая запись для боковой панели и списка встреч; null — записи нет.
  ValueListenable<RecordingStatus?> get ongoing => _ongoing;

  void _publish() {
    if (_disposed) return;
    final typed = title.text.trim();
    _ongoing.value = recording
        ? (title: typed.isEmpty ? null : typed, elapsed: _clockText(recordedFor), since: _hhmm(_startedAt), paused: paused)
        : null;
  }

  static String _hhmm(DateTime t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  /// «04:05» или «1:02:03».
  static String _clockText(Duration d) {
    final s = d.inSeconds;
    final mm = (s ~/ 60 % 60).toString().padLeft(2, '0');
    final ss = (s % 60).toString().padLeft(2, '0');
    return s >= 3600 ? '${s ~/ 3600}:$mm:$ss' : '$mm:$ss';
  }

  /// Когда началась идущая запись; null — записи нет.
  DateTime? get startedAt => recording ? _startedAt : null;

  /// Сколько записано без пауз — точно, а не по секундам часов: на это время ставятся пометки.
  Duration get recordedFor {
    if (!recording) return Duration.zero;
    // Демо для скриншотов — часы стоят: картинка не зависит от того, как долго шёл тест.
    if (debugRecorderDemo != null) return _elapsed.value;
    final time = now();
    final pausedNow = paused ? time.difference(_pausedAt) : Duration.zero;
    return time.difference(_startedAt) - _pausedTotal - pausedNow;
  }

  /// «12:34» на часах записи.
  String get elapsedText => _clockText(recordedFor);

  // MARK: пометки

  final _marks = <MeetingMark>[];

  /// Пометки идущей записи по порядку постановки; сохраняются в папке встречи сразу.
  List<MeetingMark> get marks => List.unmodifiable(_marks);

  final _markAdded = StreamController<int>.broadcast();

  /// Номер только что поставленной пометки: экран записи сразу даёт вписать подпись.
  Stream<int> get markAdded => _markAdded.stream;

  /// «Пометить момент» (⌃⌥M): пометка на текущее время записи. Записи нет — null.
  int? addMark() {
    if (!recording || _disposed) return null;
    _marks.add((at: recordedFor, text: ''));
    _saveMarks();
    final i = _marks.length - 1;
    _markAdded.add(i);
    _updateScreen();
    return i;
  }

  void setMarkText(int i, String text) {
    if (i < 0 || i >= _marks.length) return;
    _marks[i] = (at: _marks[i].at, text: text.trim());
    _saveMarks();
    _updateScreen();
  }

  void deleteMark(int i) {
    if (i < 0 || i >= _marks.length) return;
    _marks.removeAt(i);
    _saveMarks();
    _updateScreen();
  }

  void _saveMarks() {
    final session = _current;
    if (session == null || debugRecorderDemo != null) return;
    try {
      store.setMarks(session.dir, _marks);
    } on FileSystemException catch (e) {
      logLine('Пометки не сохранились: $e');
    }
  }

  // MARK: выключение звука

  bool _micMuted = false;
  bool _othersMuted = false;

  /// Звук канала выключен: время идёт, вместо звука пишется тишина. Каждая запись
  /// начинается с включённым звуком обоих каналов.
  bool get micMuted => _micMuted;
  bool get othersMuted => _othersMuted;

  /// Кнопка показывает «выключен», только когда захват это подтвердил: иначе на экране
  /// был бы выключенный микрофон, а звук писался бы.
  Future<void> toggleMute({required bool mic}) async {
    if (!recording || _disposed) return;
    final muted = !(mic ? _micMuted : _othersMuted);
    final what = '${muted ? 'выключить' : 'включить'} ${mic ? 'микрофон' : 'звук собеседников'}';
    if (debugRecorderDemo == null) {
      var ok = false;
      try {
        ok = mic ? await MeetCapture.mute(mic: muted) : await MeetCapture.mute(system: muted);
      } catch (e) {
        logLine('Не удалось $what: $e');
      }
      if (!recording || _disposed) return;
      if (!ok) {
        _error = 'Не удалось $what. Попробуйте ещё раз.';
        _updateScreen();
        return;
      }
      logLine('${mic ? 'Микрофон' : 'Звук собеседников'} ${muted ? 'выключен' : 'включён'}');
    }
    _error = null;
    mic ? _micMuted = muted : _othersMuted = muted;
    _updateScreen();
  }

  Future<RecorderResult> _run(bool enabled, int? revision, Future<void> Function() action) async {
    if (!enabled || revision != null && revision != _revision) {
      return const RecorderResult._(skipped: true);
    }
    _beforeCommand = status;
    _error = null;
    _changed();
    try {
      await action();
      return const RecorderResult._();
    } catch (e) {
      logLine('Ошибка управления записью: $e');
      _error = switch (e) {
        PlatformException(message: final message?) when message.isNotEmpty => message,
        _CaptureLost() => e.toString(),
        FileSystemException() => 'Не удалось сохранить встречу. Проверьте доступ к папке и свободное место на диске.',
        // Причина — в сообщении, а не только в журнале: по ней понятно, что исправить.
        _ => 'Не удалось выполнить команду записи: $e. Попробуйте ещё раз.',
      };
      return RecorderResult._(error: _error);
    } finally {
      _beforeCommand = null;
      _changed();
    }
  }

  _Recording? _current;
  String? get micDevice => _current?.started?.micDevice;
  CaptureLevels get levels => _current?.levels ?? const CaptureLevels();
  bool get micSpoke => _current?.micSpoke ?? false;
  bool get systemHeard => _current?.systemHeard ?? false;
  List<Utterance> get lines => _current?.lines ?? const [];
  Map<String, PartialUtterance> get partials => _current?.partials ?? const {};
  String nameOf(String label) => _current?.names[label] ?? label;

  void nameSpeaker(String shown, String name) {
    final session = _current;
    if (session == null) return;
    for (final label in {for (final u in lines) u.speaker}) {
      if (label != meLabel && nameOf(label) == shown) session.names[label] = name;
    }
    _updateScreen();
  }

  String? _templateId;
  String? get templateId => _templateId;

  void selectTemplate(String id) {
    if (busy) return;
    try {
      if (_current case final session?) store.setNoteTemplate(session.dir, id);
      _templateId = id;
    } on FileSystemException catch (e) {
      logLine('Не удалось сохранить шаблон заметок: $e');
      _error = 'Не удалось сохранить шаблон заметок. Проверьте доступ к папке встречи и свободное место на диске.';
    }
    _updateScreen();
  }

  Future<RecorderResult> start({String? templateId, int? revision}) => _run(canStart, revision, () async {
    final selected = templateId ?? _templateId;
    final dir = await store.create(now());
    final session = _current = _Recording(dir);
    _marks.clear();
    _micMuted = false;
    _othersMuted = false;
    title.clear();
    try {
      await session.listen(
        startLive,
        onSpeech: () {
          if (_current == session && !paused) keepRecording();
        },
        update: _updateScreen,
      );
      if (_disposed) return;
      final channels = Platform.environment['ZNAIKA_CHANNELS'];
      session.started = await MeetCapture.start(
        outDir: dir.path,
        system: channels == null || channels == 'system',
        mic: channels == null || channels == 'mic',
        streamAudio: session.live != null,
      );
      if (_disposed) return;
      if (selected != null) store.setNoteTemplate(dir, selected);
      _templateId = selected;
      session.watchLevels(_updateScreen);
      _startedAt = _lastSpeechAt = now();
      _pausedTotal = Duration.zero;
      _clock = Timer.periodic(const Duration(seconds: 1), (_) => _tick());
      _status = RecorderStatus.recording;
    } finally {
      if (!recording) {
        _current = null;
        await session.discard();
      }
    }
  });

  final _elapsed = ValueNotifier(Duration.zero);
  ValueListenable<Duration> get elapsed => _elapsed;
  late DateTime _startedAt;
  late DateTime _pausedAt;
  Duration _pausedTotal = Duration.zero;
  Timer? _clock;

  // Уровни звука и расшифровка нужны только экрану записи.
  final _screen = ValueNotifier(0);
  Listenable get screen => _screen;
  void _updateScreen() {
    if (!_disposed) _screen.value++;
  }

  final _warnings = StreamController<void>.broadcast();
  Stream<void> get silenceWarnings => _warnings.stream;
  static final silenceLimit = Duration(
    seconds: int.tryParse(Platform.environment['ZNAIKA_SILENCE_LIMIT'] ?? '') ?? 600,
  );
  late DateTime _lastSpeechAt;
  DateTime? _autoStopAt;
  Duration? get silenceRemaining => _autoStopAt?.difference(now());

  void keepRecording() {
    _lastSpeechAt = now();
    _autoStopAt = null;
    _updateScreen();
  }

  void _tick() {
    _updateScreen();
    _publish();
    if (paused) return;
    final time = now();
    _elapsed.value = time.difference(_startedAt) - _pausedTotal;
    if (busy || _current?.ready != true || time.difference(_lastSpeechAt) < silenceLimit) return;
    if (_autoStopAt == null) {
      _autoStopAt = time.add(const Duration(minutes: 1));
      _warnings.add(null);
    } else if (!time.isBefore(_autoStopAt!)) {
      logLine('Запись остановлена: тишина ${silenceLimit.inSeconds} с');
      unawaited(stop(open: recordingOnScreen()));
    }
  }

  Future<RecorderResult> pause({int? revision}) => _run(canPause, revision, () async {
    if (!await MeetCapture.pause()) return _lostSession();
    _current?.live?.pause();
    _current?.partials.clear();
    _autoStopAt = null;
    _pausedAt = now();
    _status = RecorderStatus.paused;
    if (!_disposed) _elapsed.value = _pausedAt.difference(_startedAt) - _pausedTotal;
  });

  Future<RecorderResult> resume({int? revision}) => _run(canResume, revision, () async {
    if (!await MeetCapture.resume()) return _lostSession();
    _pausedTotal += now().difference(_pausedAt);
    keepRecording();
    _status = RecorderStatus.recording;
  });

  Future<void> _lostSession() async {
    final session = _detach();
    await session.cancel();
    throw const _CaptureLost();
  }

  _Recording _detach() {
    final session = _current!;
    _current = null;
    _clock?.cancel();
    _status = RecorderStatus.idle;
    _templateId = null;
    _autoStopAt = null;
    _marks.clear();
    _micMuted = false;
    _othersMuted = false;
    title.clear();
    _changed();
    if (!_disposed) _elapsed.value = Duration.zero;
    return session;
  }

  Future<RecorderResult> stop({bool open = true, int? revision, bool summarize = true}) =>
      _run(canStop, revision, () async {
        final session = _current!;
        final model = MeetingModel.current(summaryModelChoice);
        final typed = title.text.trim();
        // Передача встречи заканчивается раньше обработки, а модель нельзя удалять до
        // самого конца обработки.
        final handedOff = Completer<void>();
        session.processing = summaryModelChoice
            .keepDownloadFor(model.local, () async {
              CaptureStopped stopped;
              try {
                stopped = await MeetCapture.stop();
              } catch (e) {
                // Ответ на остановку не пришёл штатно. Захват уже не идёт: плагин первым делом
                // отцепляет сессию и закрывает файлы. Экран и строка меню не должны остаться
                // в «Идёт запись» — повторная остановка упала бы так же.
                logLine('Запись не остановилась штатно ($e): ${session.dir.path}');
                if (!session.hasAudio) {
                  _detach();
                  await session.cancel();
                  session.removeFiles();
                  rethrow;
                }
                // Звук на месте — встреча сохраняется и расшифровывается из файлов: хвоста
                // записи у расшифровки на лету нет.
                await session.cancelLive();
                stopped = const CaptureStopped([], []);
              }
              _detach();
              try {
                await session.finish(store, stopped, model, summarize, title: typed.isEmpty ? untitledMeeting : typed);
                final processing = onRecorded(
                  RecordedMeeting(dir: session.dir, transcribe: session.transcribe, model: model, summarize: summarize),
                  open: open,
                );
                handedOff.complete();
                await processing;
              } finally {
                await session.cancel();
              }
            })
            .catchError((Object error, StackTrace stack) {
              if (!handedOff.isCompleted) {
                handedOff.completeError(error, stack);
              } else {
                logLine('Не удалось завершить обработку встречи: $error');
              }
            });
        await handedOff.future;
      });

  Future<int> selftest(int seconds, {String? pauseInterval}) async {
    final result = await start();
    if (result.skipped || result.error != null) {
      stdout.writeln('SELFTEST start error: ${result.error ?? "запуск пропущен"}');
      return 1;
    }
    final session = _current!;
    stdout.writeln('SELFTEST mic=${session.started?.micDevice} bluetooth=${session.started?.micIsBluetooth}');
    // ZNAIKA_SELFTEST_PAUSE=5-10 — пауза с 5-й по 10-ю секунду записи.
    final interval = RegExp(r'^(\d+)-(\d+)$').firstMatch(pauseInterval ?? '');
    final commands = <Future<RecorderResult>>[];
    if (interval != null) {
      void schedule(int at, Future<RecorderResult> Function() action) {
        if (at >= seconds) return;
        commands.add(
          Future.delayed(Duration(seconds: at), () async {
            if (_current != session) return const RecorderResult._(skipped: true);
            return action();
          }),
        );
      }

      schedule(int.parse(interval[1]!), pause);
      schedule(int.parse(interval[2]!), resume);
    }
    final started = DateTime.now();
    final live = session.live?.utterances.listen((u) {
      final at = DateTime.now().difference(started).inMilliseconds / 1000;
      stdout.writeln('SELFTEST live +${at.toStringAsFixed(1)}s (конец фразы ${u.end.toStringAsFixed(1)}s) ${u.line}');
    });
    final partials = session.live?.partials.listen((p) {
      final at = DateTime.now().difference(started).inMilliseconds / 1000;
      stdout.writeln('SELFTEST partial +${at.toStringAsFixed(1)}s ${p.channel}: ${p.text.isEmpty ? '(снят)' : p.text}');
    });
    await Future<void>.delayed(Duration(seconds: seconds));
    final full = Platform.environment['ZNAIKA_FULL'] == '1';
    final results = [
      ...await Future.wait(commands),
      // Автоостановка могла уже передать эту встречу на обработку.
      if (session.processing == null && _current == session) await stop(summarize: full),
    ];
    await session.processing;
    await live?.cancel();
    await partials?.cancel();
    for (final result in results) {
      if (result.skipped || result.error != null) {
        stdout.writeln('SELFTEST error: ${result.error ?? "команда пропущена"}');
        return 1;
      }
    }
    if (session.processing == null || _error != null) {
      stdout.writeln('SELFTEST error: ${_error ?? "встреча не передана на обработку"}');
      return 1;
    }
    if (full) {
      stdout.writeln('SELFTEST meeting.json ${await File('${session.dir.path}/meeting.json').readAsString()}');
    }
    for (final f in session.files) {
      stdout.writeln(
        'SELFTEST file ${f.channel} ${f.seconds.toStringAsFixed(1)}s peak=${f.peak.toStringAsFixed(3)} ${f.path}',
      );
    }
    if (session.transcript case final t?) {
      stdout.writeln(
        'SELFTEST transcript ${t.audioSeconds.toStringAsFixed(1)}s audio in ${t.elapsed.inMilliseconds} ms',
      );
      for (final u in t.utterances) {
        stdout.writeln('SELFTEST ${u.line}');
      }
    }
    return 0;
  }

  @override
  void dispose() {
    _disposed = true;
    _clock?.cancel();
    _current?.cancel();
    _warnings.close();
    _markAdded.close();
    title.dispose();
    _ongoing.dispose();
    _screen.dispose();
    _elapsed.dispose();
    super.dispose();
  }
}

class _Recording {
  _Recording(this.dir);

  final Directory dir;
  CaptureStarted? started;
  LiveTranscriber? live;

  bool ready = false;
  CaptureLevels levels = const CaptureLevels();
  bool systemHeard = false;
  bool micSpoke = false;
  final lines = <Utterance>[];
  final partials = <String, PartialUtterance>{};
  final _subscriptions = <StreamSubscription<Object?>>[];

  Future<void> listen(
    Future<LiveTranscriber> Function(String) startLive, {
    required VoidCallback onSpeech,
    required VoidCallback update,
  }) async {
    final LiveTranscriber recognizer;
    try {
      recognizer = live = await startLive(modelsDir);
    } catch (e) {
      stderr.writeln('Расшифровка на лету недоступна: $e');
      return;
    }
    recognizer.ready.then<void>(
      (_) => ready = true,
      onError: (Object e) {
        stderr.writeln('Расшифровка на лету недоступна: $e');
        cancelLive();
      },
    );
    _subscriptions.add(
      recognizer.utterances.listen((u) {
        if (u.speaker == meLabel) micSpoke = true;
        var i = lines.length;
        while (i > 0 && lines[i - 1].start > u.start) {
          i--;
        }
        lines.insert(i, u);
        onSpeech();
        update();
      }),
    );
    _subscriptions.add(
      recognizer.partials.listen((p) {
        if (p.text.isEmpty) {
          partials.remove(p.channel);
        } else {
          partials[p.channel] = p;
          onSpeech();
        }
        update();
      }),
    );
    // После сбоя распознавания звук всё равно читаем: иначе он копится в плагине до остановки.
    _audio = MeetCapture.audio.listen((chunk) => live?.feed(chunk.channel, chunk.samples));
  }

  StreamSubscription<AudioChunk>? _audio;
  StreamSubscription<CaptureLevels>? _levels;

  void watchLevels(VoidCallback update) {
    _levels = MeetCapture.levels.listen((value) {
      levels = value;
      if ((value.system ?? -120) > -120) systemHeard = true;
      update();
    });
  }

  Future<void> _unsubscribe() async {
    final subscriptions = _subscriptions.toList();
    _subscriptions.clear();
    await Future.wait(subscriptions.map((s) => s.cancel()));
  }

  Future<void> cancelLive() async {
    final recognizer = live;
    live = null;
    await _unsubscribe();
    recognizer?.cancel();
  }

  final names = <String, String>{};
  List<CapturedFile> files = [];
  Future<void>? processing;
  double duration = 0;
  Transcript? transcript;

  Future<void> finish(
    MeetingStore store,
    CaptureStopped stopped,
    MeetingModel model,
    bool summarize, {
    required String title,
  }) async {
    await _audio?.cancel();
    await _levels?.cancel();
    await _unsubscribe();
    files = stopped.files;
    for (final chunk in stopped.tail) {
      live?.feed(chunk.channel, chunk.samples);
    }
    for (final file in files) {
      if (file.seconds > duration) duration = file.seconds;
      for (final change in file.rateChanges) {
        logLine('Запись ${file.channel}: частота устройства сменилась, $change');
      }
    }
    await store.finish(dir, title: title, durationSeconds: duration > 0 ? duration : null);
    await store.setProcessing(
      dir,
      true,
      operation: summarize ? ProcessingOperation.summarize : ProcessingOperation.transcribe,
      binding: summarize ? model.binding : null,
    );
  }

  Future<List<String>> transcribe() async {
    if (live case final recognizer?) {
      final watch = Stopwatch()..start();
      try {
        final lines = await recognizer.finish(names: names);
        live = null;
        transcript = Transcript(lines, duration, watch.elapsed);
        await saveTranscript(dir.path, transcript!);
      } catch (e) {
        logLine('Расшифровка на лету не удалась, расшифровываю файлы: $e');
        transcript = null;
      }
    }
    transcript ??= await transcribeRecording(recordingDir: dir.path, modelsDir: modelsDir);
    return [for (final u in transcript!.utterances) u.line];
  }

  /// В папке есть звук встречи.
  bool get hasAudio => ['mic.wav', 'system.wav'].any((name) => File('${dir.path}/$name').existsSync());

  // В папке неудавшейся попытки могут остаться WAV, которые sync примет за встречу.
  Future<void> discard() async {
    try {
      if (started != null) await MeetCapture.stop();
    } finally {
      await cancel();
    }
    removeFiles();
  }

  /// Убрать папку встречи, которой не получилось: звук, meeting.json и саму папку.
  void removeFiles() {
    try {
      for (final name in ['mic.wav', 'system.wav', 'meeting.json']) {
        final file = File('${dir.path}/$name');
        if (file.existsSync()) file.deleteSync();
      }
      if (dir.existsSync()) dir.deleteSync();
    } on FileSystemException catch (e) {
      logLine('Не удалось убрать файлы неудачного запуска: $e');
    }
  }

  Future<void> cancel() async {
    await _audio?.cancel();
    await _levels?.cancel();
    await cancelLive();
  }
}

class _CaptureLost implements Exception {
  const _CaptureLost();

  @override
  String toString() => 'Запись прервалась. Начните новую запись.';
}
