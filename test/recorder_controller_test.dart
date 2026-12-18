import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:znaika/app_globals.dart';
import 'package:znaika/live_transcriber.dart';
import 'package:znaika/model_manager.dart';
import 'package:znaika/recorder_controller.dart';
import 'package:znaika/transcriber.dart';

import 'recording_fakes.dart';

void main() {
  setUpAll(() {
    appSupportDir = Directory.systemTemp.createTempSync('recorder_test');
    modelManager = ModelManager(Directory(modelsDir));
  });
  tearDownAll(() => appSupportDir.deleteSync(recursive: true));

  late RecorderController recorder;
  late FakeMeetingStore store;
  late FakeLiveTranscriber live;
  late bool failLive;
  late Map<String, Future<Object?>> replies;

  late List<({RecordedMeeting meeting, bool open})> recorded;
  Completer<void>? processing;
  var onScreen = false;

  void setup(WidgetTester tester) {
    recorded = [];
    processing = null;
    onScreen = false;
    failLive = false;
    replies = {};
    mockCapture(tester.binding.defaultBinaryMessenger, replies: replies);
    store = FakeMeetingStore();
    live = FakeLiveTranscriber();
    recorder = RecorderController(
      store: store,
      startLive: (_) async {
        if (failLive) throw StateError('Ошибка запуска');
        return live;
      },
      now: tester.binding.clock.now,
      recordingOnScreen: () => onScreen,
      onRecorded: (meeting, {required open}) async {
        recorded.add((meeting: meeting, open: open));
        await processing?.future;
      },
    );
  }

  void check(String title, WidgetTesterCallback test) {
    testWidgets(title, (tester) async {
      setup(tester);
      try {
        await test(tester);
      } finally {
        recorder.dispose();
      }
    });
  }

  void expectCommands({bool start = false, bool pause = false, bool resume = false, bool stop = false}) {
    expect(recorder.canStart, start);
    expect(recorder.canPause, pause);
    expect(recorder.canResume, resume);
    expect(recorder.canStop, stop);
  }

  check('пока запрашивается разрешение, новая команда пропускается без очереди', (tester) async {
    expectCommands(start: true);
    final permission = Completer<Object?>();
    replies['start'] = permission.future;
    final start = recorder.start();
    expect(recorder.status, RecorderStatus.idle);
    expect(recorder.busy, isTrue);
    expectCommands();
    expect((await recorder.start()).skipped, isTrue);
    await tester.pump();
    expect((await recorder.stop()).skipped, isTrue);
    permission.complete({'micDevice': 'Микрофон'});
    expect((await start).error, isNull);
    expect(recorder.status, RecorderStatus.recording);
    expectCommands(pause: true, stop: true);
    expect(store.meetings, 1);
  });

  check('пауза и продолжение ждут подтверждения, длительность исключает только паузу', (tester) async {
    await recorder.start();
    final version = recorder.revision;
    await tester.pump(const Duration(seconds: 10));
    final paused = Completer<bool>();
    replies['pause'] = paused.future;
    final pause = recorder.pause(revision: version);
    expectCommands();
    await tester.pump(const Duration(seconds: 2));
    expect(recorder.status, RecorderStatus.recording);
    expect((await recorder.pause()).skipped, isTrue);
    paused.complete(true);
    expect((await pause).error, isNull);
    expectCommands(resume: true, stop: true);
    await tester.pump(const Duration(seconds: 28));
    final resumed = Completer<bool>();
    replies['resume'] = resumed.future;
    final resume = recorder.resume();
    expectCommands();
    await tester.pump(const Duration(seconds: 2));
    expect(recorder.status, RecorderStatus.paused);
    expect(recorder.elapsed.value.inSeconds, 12);
    expect((await recorder.resume()).skipped, isTrue);
    resumed.complete(true);
    await resume;
    await tester.pump(const Duration(seconds: 5));
    expect(recorder.elapsed.value.inSeconds, 17);
    expect((await recorder.pause(revision: version)).skipped, isTrue);
    expectCommands(pause: true, stop: true);
  });

  for (final action in ['pause', 'resume']) {
    check('$action оставляет прежнее состояние при исключении и снимает запись при потере сессии', (tester) async {
      await recorder.start();
      await tester.pump(const Duration(seconds: 2));
      final paused = action == 'resume';
      if (paused) await recorder.pause();
      final command = paused ? recorder.resume : recorder.pause;
      replies[action] = Future.error(PlatformException(code: 'failed', message: 'Сбой захвата'));
      expect((await command()).error, 'Сбой захвата');
      expectCommands(stop: true, resume: paused, pause: !paused);
      await tester.pump(const Duration(seconds: 1));
      expect(recorder.elapsed.value.inSeconds, paused ? 2 : 3);
      replies[action] = Future.value(false);
      final missing = command();
      await flushChannels(tester);
      expect((await missing).error, isNotEmpty);
      expect(recorder.error, isNotEmpty);
      expectCommands(start: true);
      await tester.pump(const Duration(minutes: 1));
      expect(recorder.elapsed.value, Duration.zero);
      expect(live.cancelled, isTrue);
      live = FakeLiveTranscriber();
      expect((await recorder.start()).error, isNull);
    });
  }

  check('стоп с паузы ждет передачи встречи, обработка завершается независимо от новой записи', (tester) async {
    await recorder.start();
    await recorder.pause();
    final stopped = Completer<Object?>();
    replies['stop'] = stopped.future;
    final handoff = store.saving = Completer<void>();
    processing = Completer<void>();
    final revision = recorder.revision;
    final stop = recorder.stop(open: false);
    expectCommands();
    expect((await recorder.stop()).skipped, isTrue);
    expect(recorder.status, RecorderStatus.paused);
    stopped.complete({'files': [], 'tail': {}});
    await flushChannels(tester);
    await tester.pump();
    expect(recorder.status, RecorderStatus.idle);
    expectCommands();
    expect((await recorder.start()).skipped, isTrue);
    handoff.complete();
    await tester.pump();
    expectCommands(start: true);
    expect((await stop).error, isNull);
    expect(recorded.single.open, isFalse);
    live = FakeLiveTranscriber();
    await recorder.start();
    expect((await recorder.stop(revision: revision)).skipped, isTrue);
    processing!.complete();
    await tester.pump(const Duration(seconds: 3));
    expect(recorder.elapsed.value.inSeconds, 3);
    expectCommands(pause: true, stop: true);
  });

  check('выключенный звук показывается только после подтверждения захвата', (tester) async {
    await recorder.start();
    final confirmed = Completer<bool>();
    replies['mute'] = confirmed.future;
    final mute = recorder.toggleMute(mic: true);
    await tester.pump();
    expect(recorder.micMuted, isFalse);
    confirmed.complete(true);
    await mute;
    expect(recorder.micMuted, isTrue);
    replies['mute'] = Future.value(false);
    await recorder.toggleMute(mic: true);
    expect(recorder.micMuted, isTrue);
    expect(recorder.error, 'Не удалось включить микрофон. Попробуйте ещё раз.');
    replies['mute'] = Future.error(PlatformException(code: 'mute'));
    await recorder.toggleMute(mic: false);
    expect(recorder.othersMuted, isFalse);
    expect(recorder.error, 'Не удалось выключить звук собеседников. Попробуйте ещё раз.');
  });

  check('остановка с ошибкой захвата сохраняет встречу из записанных файлов', (tester) async {
    await recorder.start();
    expect(File('${store.created.path}/mic.wav').existsSync(), isTrue);
    replies['stop'] = Future.error(PlatformException(code: 'stop', message: 'Устройство пропало'));
    final stop = recorder.stop();
    await flushChannels(tester);
    expect((await stop).error, isNull);
    expect(recorded, hasLength(1));
    // Расшифровка на лету без хвоста записи неполна — встреча расшифруется из файлов.
    expect(live.cancelled, isTrue);
    expectCommands(start: true);
  });

  check('остановка с ошибкой захвата без звука убирает папку: можно начать новую', (tester) async {
    await recorder.start();
    File('${store.created.path}/mic.wav').deleteSync();
    replies['stop'] = Future.error(PlatformException(code: 'stop', message: 'Устройство пропало'));
    final stop = recorder.stop();
    await flushChannels(tester);
    expect((await stop).error, 'Устройство пропало');
    expect(recorder.status, RecorderStatus.idle);
    expect(recorded, isEmpty);
    expect(store.created.existsSync(), isFalse);
    expect(live.cancelled, isTrue);
    expectCommands(start: true);
    await tester.pump(const Duration(minutes: 1));
    expect(recorder.elapsed.value, Duration.zero);
    replies.remove('stop');
    live = FakeLiveTranscriber();
    expect((await recorder.start()).error, isNull);
    expectCommands(pause: true, stop: true);
  });

  for (final shown in [false, true]) {
    check('автоостановка открывает встречу, только если на экране запись (${shown ? 'на экране' : 'другой экран'})',
        (tester) async {
      onScreen = shown;
      live.loaded.complete();
      await recorder.start();
      await tester.pump(const Duration(minutes: 10));
      await tester.pump(const Duration(minutes: 1));
      await flushChannels(tester);
      expect(recorded.single.open, shown);
    });
  }

  check('ошибка запуска после открытия устройств освобождает захват до следующего старта', (tester) async {
    store.writeError = const FileSystemException('No space left on device', '/private/meeting.json');
    final stopped = Completer<Object?>();
    replies['stop'] = stopped.future;
    final start = recorder.start(templateId: 'daily');
    await tester.pump();
    expectCommands();
    stopped.complete({'files': [], 'tail': {}});
    await flushChannels(tester);
    expect((await start).error, 'Не удалось сохранить встречу. Проверьте доступ к папке и свободное место на диске.');
    expect(live.cancelled, isTrue);
    expect(recorded, isEmpty);
    expectCommands(start: true);
    live = FakeLiveTranscriber();
    store.writeError = null;
    await recorder.start();
    expectCommands(pause: true, stop: true);
  });

  check(
    'отсчет тишины сбрасывают речь, черновик, продолжение и пауза. автостоп и ручная остановка сохраняют одну встречу',
    (tester) async {
      var warnings = 0;
      recorder.silenceWarnings.listen((_) => warnings++);
      live.loaded.complete();
      await recorder.start();
      const silence = Duration(minutes: 10);
      await tester.pump(silence);
      expect(warnings, 1);
      await tester.pump(const Duration(seconds: 59));
      expect(warnings, 1);
      live.speech.add(const Utterance(0, 1, 'Я', 'Привет'));
      await tester.pump();
      expect(recorder.silenceRemaining, isNull);
      await tester.pump(silence);
      expect(warnings, 2);
      live.drafts.add(const PartialUtterance('system', 1, 'Ответ'));
      await tester.pump();
      expect(recorder.silenceRemaining, isNull);
      await tester.pump(silence);
      expect(warnings, 3);
      recorder.keepRecording();
      await tester.pump(silence);
      expect(warnings, 4);
      await recorder.pause();
      await tester.pump(silence);
      expect(recorder.silenceRemaining, isNull);
      await recorder.resume();
      await tester.pump(silence);
      expect(warnings, 5);
      final stop = Completer<Object?>();
      replies['stop'] = stop.future;
      await tester.pump(const Duration(minutes: 1));
      expect((await recorder.stop()).skipped, isTrue);
      stop.complete({'files': [], 'tail': {}});
      await flushChannels(tester);
      await tester.pump();
      expect(recorded, hasLength(1));
      expectCommands(start: true);
    },
  );

  check('самопроверка на границе паузы и остановки ждет обработки встречи', (tester) async {
    final resume = Completer<bool>();
    replies['resume'] = resume.future;
    processing = Completer<void>();
    int? result;
    final run = recorder.selftest(2, pauseInterval: '1-2').then((code) => result = code);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(recorder.paused, isTrue);
    await tester.pump(const Duration(seconds: 1));
    await flushChannels(tester);
    expect(result, isNull);
    expect(recorded, hasLength(1));
    processing!.complete();
    await flushChannels(tester);
    await run;
    expect(result, 0);
  });

  check('самопроверка дожидается ответа на начатую паузу перед остановкой', (tester) async {
    final pause = Completer<bool>();
    replies['pause'] = pause.future;
    final run = recorder.selftest(2, pauseInterval: '1-5');
    await tester.pump();
    await tester.pump(const Duration(seconds: 2));
    expect(recorder.busy, isTrue);
    expect(recorded, isEmpty);
    pause.complete(true);
    await flushChannels(tester);
    expect(recorded, hasLength(1));
    expect(await run, 0);
  });

  check('самопроверка ждет обработки единственной встречи после автоостановки', (tester) async {
    live.loaded.complete();
    processing = Completer<void>();
    int? result;
    final run = recorder.selftest(720).then((code) => result = code);
    await tester.pump();
    await tester.pump(const Duration(minutes: 12));
    await flushChannels(tester);
    expect(result, isNull);
    expect(recorded, hasLength(1));
    processing!.complete();
    await flushChannels(tester);
    await run;
    expect(result, 0);
  });

  check('отказ в доступе к микрофону не оставляет файлов встречи после перезапуска', (tester) async {
    final permission = Completer<Object?>();
    replies['start'] = permission.future;
    final start = recorder.start();
    await tester.pump();
    permission.completeError(PlatformException(code: 'start', message: 'Нет доступа к микрофону'));
    await flushChannels(tester);
    expect((await start).error, 'Нет доступа к микрофону');
    expect(store.created.existsSync(), isFalse);
    expectCommands(start: true);
  });

  check('без расшифровки на лету нет автоостановки, даже если готова предыдущая модель', (tester) async {
    var warnings = 0;
    recorder.silenceWarnings.listen((_) => warnings++);
    final first = live;
    await recorder.start();
    final stop = recorder.stop();
    await flushChannels(tester);
    await stop;
    live = FakeLiveTranscriber();
    await recorder.start();
    first.loaded.complete();
    live.loaded.completeError(StateError('Нет модели'));
    await flushChannels(tester);
    await tester.pump(const Duration(minutes: 12));
    expect(warnings, 0);
    expect(recorder.status, RecorderStatus.recording);
    expect(live.cancelled, isTrue);
  });

  check('после сбоя распознавания поток звука читается до остановки захвата', (tester) async {
    var listening = false;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('meet_capture/audio'), (
      call,
    ) async {
      listening = call.method == 'listen';
      return null;
    });
    await recorder.start();
    live.loaded.completeError(StateError('Нет модели'));
    await flushChannels(tester);
    expect(listening, isTrue);
    expect(live.cancelled, isTrue);
    final stop = recorder.stop();
    await flushChannels(tester);
    expect((await stop).error, isNull);
    expect(listening, isFalse);
  });

  check('ошибка запуска распознавателя не мешает сохранить звук', (tester) async {
    failLive = true;
    expect((await recorder.start()).error, isNull);
    await tester.pump(const Duration(minutes: 12));
    expect(recorder.status, RecorderStatus.recording);
    final stop = recorder.stop();
    await flushChannels(tester);
    expect((await stop).error, isNull);
    expect(recorded, hasLength(1));
  });
}
