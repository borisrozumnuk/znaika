import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:znaika/app_globals.dart';
import 'package:znaika/menu_bar.dart';
import 'package:znaika/model_manager.dart';
import 'package:znaika/recorder_controller.dart';

import 'recording_fakes.dart';

void main() {
  const channel = MethodChannel('znaika/menuBar');
  late List<MethodCall> calls;
  late RecorderController recorder;
  late RecordingMenuBar bar;
  late FakeLiveTranscriber live;
  late List<bool> opened;
  bool failDelivery = false;
  late TestDefaultBinaryMessenger messenger;
  setUpAll(() {
    appSupportDir = Directory.systemTemp.createTempSync('menu_bar');
    modelManager = ModelManager(Directory(modelsDir));
  });
  tearDownAll(() => appSupportDir.deleteSync(recursive: true));

  void check(String name, WidgetTesterCallback test) {
    testWidgets(name, (tester) async {
      calls = [];
      live = FakeLiveTranscriber();
      opened = [];
      failDelivery = false;
      messenger = tester.binding.defaultBinaryMessenger;
      mockCapture(messenger);
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        if (failDelivery && call.method == 'notify') throw PlatformException(code: 'failed');
        return null;
      });
      recorder = RecorderController(
        store: FakeMeetingStore(),
        startLive: (_) async => live,
        now: tester.binding.clock.now,
        onRecorded: (meeting, {required open}) async => opened.add(open),
      );
      bar = RecordingMenuBar(recorder);
      try {
        await test(tester);
      } finally {
        bar.dispose();
        recorder.dispose();
      }
    });
  }

  Map menu() => calls.lastWhere((call) => call.method == 'show').arguments as Map;

  Future<void> select(String action, {int? version}) async {
    final call = MethodCall('select', {'action': action, 'version': version ?? menu()['version']});
    await messenger.handlePlatformMessage(channel.name, channel.codec.encodeMethodCall(call), null);
  }

  check('при подключении к готовому окну доступен только старт, запроса разрешения нет', (tester) async {
    await tester.pump();
    final menu = calls.single;
    expect(menu.method, 'show');
    expect(menu.arguments, {
      'state': 'idle',
      'tooltip': 'Znaika',
      'version': isA<int>(),
      'items': [
        {'label': 'Начать новую запись', 'action': 'start', 'enabled': true},
        {'label': 'Пауза', 'action': 'pause', 'enabled': false},
        {'label': 'Остановить', 'action': 'stop', 'enabled': false},
      ],
    });
  });

  check('ожидание разрешения на уведомления не блокирует иконку и ответ не включает ее снова', (tester) async {
    bar.dispose();
    calls.clear();
    final permission = Completer<void>();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'requestPermission') await permission.future;
      return null;
    });
    bar = RecordingMenuBar(recorder, requestPermission: true);
    await tester.pump();
    expect(calls.map((c) => c.method), contains('requestPermission'));
    await select('start');
    expect(menu()['state'], 'recording');
    bar.dispose();
    permission.complete();
    await tester.pump(const Duration(seconds: 3));
    expect(calls.last.method, 'hide');
    bar = RecordingMenuBar(recorder);
    expect(menu()['tooltip'], 'Znaika — идёт запись 00:00:03');
  });

  check('значок включён по умолчанию: разрешение на уведомления — в начале первой записи, один раз', (tester) async {
    await tester.pump();
    expect(calls.map((c) => c.method), isNot(contains('requestPermission')));
    await select('start');
    expect(calls.where((c) => c.method == 'requestPermission'), hasLength(1));
    await select('pause');
    await select('resume');
    Future<void> stop() async {
      final stopped = select('stop');
      await flushChannels(tester);
      await stopped;
    }

    await stop();
    await select('start');
    expect(calls.where((c) => c.method == 'requestPermission'), hasLength(1));
    await stop();
  });

  check('ход часов сохраняет открытое меню, пауза исключается из длительности', (tester) async {
    await recorder.start();
    final version = menu()['version'];
    expect(menu()['state'], 'recording');
    expect(menu()['tooltip'], 'Znaika — идёт запись 00:00:00');
    expect(menu()['items'], [
      {'label': 'Начать новую запись', 'action': 'start', 'enabled': false},
      {'label': 'Пауза', 'action': 'pause', 'enabled': true},
      {'label': 'Остановить', 'action': 'stop', 'enabled': true},
    ]);
    await tester.pump(const Duration(seconds: 12));
    expect(calls.last.method, 'tooltip');
    expect(calls.last.arguments, 'Znaika — идёт запись 00:00:12');
    await select('pause', version: version);
    await tester.pump(const Duration(seconds: 30));
    expect(menu()['state'], 'paused');
    expect(menu()['tooltip'], 'Znaika — пауза 00:00:12');
    expect(menu()['items'], [
      {'label': 'Начать новую запись', 'action': 'start', 'enabled': false},
      {'label': 'Продолжить', 'action': 'resume', 'enabled': true},
      {'label': 'Остановить', 'action': 'stop', 'enabled': true},
    ]);
    await select('resume');
    await tester.pump(const Duration(seconds: 5));
    expect(calls.last.arguments, 'Znaika — идёт запись 00:00:17');
    await tester.pump(const Duration(seconds: 3582));
    expect(calls.last.arguments, 'Znaika — идёт запись 00:59:59');
    await tester.pump(const Duration(seconds: 1));
    expect(calls.last.arguments, 'Znaika — идёт запись 01:00:00');
  });

  check('остановка из старого меню не срабатывает после переподключения и в следующей записи', (tester) async {
    await select('start');
    expect(recorder.status, RecorderStatus.recording);
    final oldVersion = menu()['version'];
    bar.dispose();
    await tester.pump(const Duration(seconds: 4));
    expect(calls.last.method, 'hide');
    bar = RecordingMenuBar(recorder);
    expect(menu()['tooltip'], 'Znaika — идёт запись 00:00:04');
    await select('stop', version: oldVersion);
    await tester.pump();
    expect(recorder.canStop, isTrue);
    final version = menu()['version'];
    final stop = select('stop');
    await flushChannels(tester);
    await stop;
    expect(opened, [false]);
    expect(menu()['tooltip'], 'Znaika');
    expect(menu()['state'], 'idle');
    await select('start');
    await select('stop', version: version);
    await tester.pump();
    expect(menu()['tooltip'], 'Znaika — идёт запись 00:00:00');
    expect(recorder.canStop, isTrue);
    expect(opened, [false]);
  });

  check('ошибка запуска через иконку видна в окне и отправляется один раз', (tester) async {
    const reason = 'Нет доступа к микрофону';
    final permission = Completer<Object?>();
    messenger.setMockMethodCallHandler(const MethodChannel('meet_capture'), (call) => permission.future);
    final start = select('start');
    await tester.pump();
    expect(menu()['state'], 'idle');
    expect((menu()['items'] as List).every((item) => item['enabled'] == false), isTrue);
    await select('start');
    permission.completeError(PlatformException(code: 'denied', message: reason));
    await flushChannels(tester);
    await start;
    expect(recorder.error, reason);
    expect(menu()['state'], 'idle');
    expect(menu()['items'][0]['enabled'], isTrue);
    bar.dispose();
    bar = RecordingMenuBar(recorder);
    await tester.pump();
    expect(calls.where((c) => c.method == 'notify').single.arguments, {
      'title': 'Не удалось начать запись',
      'body': reason,
    });
  });

  check('уведомление о тишине приходит при начале отсчета, пропущенное не повторяется', (tester) async {
    live.loaded.complete();
    await recorder.start();
    const silence = Duration(minutes: 10);
    await tester.pump(silence);
    final notifications = calls.where((c) => c.method == 'notify');
    expect(notifications.single.arguments, {
      'title': 'Долгая тишина',
      'body': 'Ещё минута тишины, и запись остановится.',
    });
    await tester.pump(const Duration(seconds: 59));
    expect(notifications, hasLength(1));
    recorder.keepRecording();
    bar.dispose();
    await tester.pump(silence);
    expect(recorder.silenceRemaining, const Duration(minutes: 1));
    bar = RecordingMenuBar(recorder);
    await tester.pump(const Duration(seconds: 1));
    expect(notifications, hasLength(1));
    recorder.keepRecording();
    await tester.pump(silence);
    expect(notifications, hasLength(2));
  });

  check('запоздалая ошибка старта не попадает в повторно включенную иконку', (tester) async {
    final permission = Completer<Object?>();
    messenger.setMockMethodCallHandler(const MethodChannel('meet_capture'), (call) => permission.future);
    final start = select('start');
    await tester.pump();
    bar.dispose();
    bar = RecordingMenuBar(recorder);
    const reason = 'Нет доступа к микрофону';
    permission.completeError(PlatformException(code: 'denied', message: reason));
    await flushChannels(tester);
    await start;
    expect(recorder.error, reason);
    expect(menu()['items'][0]['enabled'], isTrue);
    expect(calls.where((c) => c.method == 'notify'), isEmpty);
  });

  check('при ошибке доставки предупреждение остается в окне и запись можно поставить на паузу', (tester) async {
    failDelivery = true;
    live.loaded.complete();
    await select('start');
    await tester.pump(const Duration(minutes: 10));
    expect(recorder.silenceRemaining, const Duration(minutes: 1));
    await select('pause');
    expect(recorder.paused, isTrue);
  });

  check('при отсутствии системного канала запись остается доступной из окна', (tester) async {
    messenger.setMockMethodCallHandler(channel, (_) async => throw MissingPluginException());
    await recorder.start();
    await tester.pump(const Duration(seconds: 5));
    expect(recorder.canPause, isTrue);
    expect(recorder.elapsed.value, const Duration(seconds: 5));
  });
}
