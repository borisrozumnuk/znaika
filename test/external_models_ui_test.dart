import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:meet_capture/meet_capture.dart';
import 'package:znaika/app_globals.dart';
import 'package:znaika/chat_page.dart';
import 'package:znaika/chats.dart';
import 'package:znaika/database.dart';
import 'package:znaika/external_profile.dart';
import 'package:znaika/home_page.dart';
import 'package:znaika/meeting_model.dart';
import 'package:znaika/meetings.dart';
import 'package:znaika/summarizer.dart';
import 'package:znaika/model_manager.dart';
import 'package:znaika/model_manifest.dart';
import 'package:znaika/recorder_page.dart';
import 'package:znaika/setup_page.dart';
import 'package:znaika/transcriber.dart';
import 'package:znaika/ui.dart';
import 'package:znaika/window_shell.dart';

const _notes =
    '## Кратко\nПлан [00:01]\n\n## Обсуждение\nСроки\n\n## Решения\nНет\n\n## Задачи\nНет\n\n## Открытые вопросы\nНет';

bool processingFinished(Directory dir) {
  final json = File('${dir.path}/meeting.json').readAsStringSync();
  return json.trimRight().endsWith('}') && !json.contains('"processing"');
}

void main() {
  late AppDatabase database;
  setUpAll(() async {
    appSupportDir = await Directory.systemTemp.createTemp('external_models_ui');
    appCacheDir = Directory('${appSupportDir.path}/cache');
    database = AppDatabase(NativeDatabase.memory());
    meetingStore = MeetingStore(Directory('${appSupportDir.path}/recordings'), database);
    modelManager = ModelManager(Directory(modelsDir));
    await modelManager.check();
  });
  tearDownAll(() async {
    await database.close();
    await appSupportDir.delete(recursive: true);
  });

  setUp(() {
    summaryModelChoice.select(gemmaE4b);
    for (final profile in summaryModelChoice.profiles) {
      summaryModelChoice.deleteProfile(profile);
    }
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in ['macos_window_utils/window_manipulator', 'macos_window_utils/ns_window_delegate']) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (_) async => null);
    }
    messenger.setMockMethodCallHandler(SystemChannels.menu, (_) async => null);
    messenger.setMockMethodCallHandler(const MethodChannel('appkit_ui_element_colors'), (call) async {
      if (call.method == 'getColor') return 0xFF007AFF;
      final components = ((call.arguments as Map)['components'] as List).cast<String>();
      return {for (final c in components) c: c.contains('alpha') ? 1.0 : 0.5};
    });
  });

  testWidgets('первый запуск - профиль можно сохранить без проверки и без смены модели', (tester) async {
    await showPage(tester, SetupPage(models: modelManager, onContinue: () {}));
    await chooseExternal(tester);
    await press(tester, 'Добавить модель');
    await enter(tester, 0, 'Сервер команды');
    await enter(tester, 1, 'https://example.test/gateway/v2/chat?team=alpha');
    await enter(tester, 2, 'secret');
    await enter(tester, 3, 'team-model');
    bool masked() => tester.widget<EditableText>(find.byType(EditableText).at(2)).obscureText;
    expect(masked(), isTrue);
    await press(tester, 'Показать');
    expect(masked(), isFalse);
    await press(tester, 'Скрыть');
    expect(masked(), isTrue);
    await press(tester, 'Сохранить');
    expect(find.text('Сервер команды'), findsOneWidget);
    expect(find.text('team-model'), findsOneWidget);
    expect(summaryModelChoice.external, isNull);
    expect(summaryModelChoice.profiles.single.url, 'https://example.test/gateway/v2/chat?team=alpha');
    await press(tester, 'Изменить');
    await enter(tester, 0, 'Другое название');
    await press(tester, 'Отмена');
    expect(find.text('Сервер команды'), findsOneWidget);
    await closePage(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('при сбое записи выбора приложение предупреждает и переходит на локальную модель', (tester) async {
    final profile = summaryModelChoice.saveProfile(
      const ExternalProfile(name: 'Офис', url: 'https://example.test', model: 'one'),
    );
    summaryModelChoice.selectExternal(profile, consent: true);
    final settings = summaryModelChoice.settingsFile;
    final blocked = Directory(settings.path);
    settings.deleteSync();
    blocked.createSync();
    try {
      await showPage(tester, SetupPage(models: modelManager, onContinue: () {}));
      await chooseExternal(tester);
      await chooseLocal(tester, summaryModelChoice.chosen.name);
      expect(summaryModelChoice.external, isNull);
      expect(find.textContaining('Не удалось сохранить выбор'), findsOneWidget);
    } finally {
      blocked.deleteSync();
    }
    await press(tester, 'Повторить сохранение');
    expect(find.textContaining('Не удалось сохранить выбор'), findsNothing);
    expect(jsonDecode(settings.readAsStringSync())['summaryModel'], summaryModelChoice.chosen.id);
    await closePage(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('проверка удаленного HTTP требует согласия и не сохраняет введенные настройки', (tester) async {
    await showPage(tester, SetupPage(models: modelManager, onContinue: () {}));
    await chooseExternal(tester);
    await press(tester, 'Добавить модель');
    await enter(tester, 0, 'Тест');
    await enter(tester, 1, 'broken');
    await enter(tester, 2, 'fake');
    await enter(tester, 3, 'model');
    await press(tester, 'Сохранить');
    expect(find.textContaining('базовый URL'), findsOneWidget);
    await enter(tester, 1, 'http://example.test/gateway');
    await press(tester, 'Проверить');
    expect(find.textContaining('без шифрования'), findsOneWidget);
    expect(find.text('http://example.test/gateway/chat/completions'), findsOneWidget);
    expect(find.textContaining('Reply with OK'), findsOneWidget);
    await press(tester, 'Отмена');
    expect(summaryModelChoice.profiles, isEmpty);
    await press(tester, 'Сохранить');
    await press(tester, 'Удалить');
    expect(summaryModelChoice.profiles, isEmpty);
    await closePage(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('форма отбрасывает запоздалый ответ и сбрасывает результат при изменении ключа', (tester) async {
    allowHttp();
    final responses = <HttpResponse>[];
    late HttpServer server;
    await tester.runAsync(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        await request.drain<void>();
        responses.add(request.response);
      });
    });
    addTearDown(() => server.close(force: true));

    await showPage(tester, SetupPage(models: modelManager, onContinue: () {}));
    await chooseExternal(tester);
    await press(tester, 'Добавить модель');
    await enter(tester, 0, 'Тест');
    await enter(tester, 1, 'http://127.0.0.1:${server.port}/test');
    await enter(tester, 3, 'old-model');
    await press(tester, 'Проверить');
    await waitUntil(tester, () => responses.isNotEmpty);
    await enter(tester, 3, 'new-model');
    expect(find.textContaining('Проверяю подключение'), findsNothing);
    await press(tester, 'Проверить');
    await waitUntil(tester, () => responses.length == 2);
    await tester.runAsync(() async {
      responses.last.write('{"choices":[{"message":{"content":"yes"}}]}');
      await responses.last.close();
      responses.first.statusCode = 401;
      await responses.first.close();
    });
    await waitUntil(tester, () => find.text('Модель ответила').evaluate().isNotEmpty);
    expect(find.textContaining('401'), findsNothing);
    await enter(tester, 0, 'Другое название');
    expect(find.text('Модель ответила'), findsOneWidget);
    await enter(tester, 2, 'fake');
    expect(find.text('Модель ответила'), findsNothing);
    expect(summaryModelChoice.profiles, isEmpty);
    await press(tester, 'Отмена');
    await closePage(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  for (final size in [const Size(760, 520), const Size(1280, 800)]) {
    for (final mode in [ThemeMode.light, ThemeMode.dark]) {
      testWidgets('оба экрана выбора модели - ${size.width}, ${mode.name}', (tester) async {
        final name = 'Сервер команды ' * 6;
        final url = 'https://example.test/${'path/' * 20}chat/completions?team=alpha';
        final profile = summaryModelChoice.saveProfile(ExternalProfile(name: name.trim(), url: url, model: 'test'));
        await showPage(
          tester,
          SetupPage(models: modelManager, onContinue: () {}),
          mode: mode,
          size: size,
        );
        await chooseExternal(tester);
        await press(tester, 'Изменить');
        await press(tester, 'Отмена');
        await closePage(tester);
        await showPage(tester, const HomePage(), mode: mode, size: size);
        // Модель — внизу боковой панели; в узком окне — точка с подсказкой в полосе иконок.
        await tester.tap(find.byWidgetPredicate(
          (w) => w is MacosTooltip && w.message.endsWith('Нажмите, чтобы сменить модель'),
        ));
        await tester.pumpAndSettle();
        expect(find.text('Заметки и чат'), findsOneWidget);
        expect(find.text('Внешние модели'), findsOneWidget);
        await press(tester, 'Изменить');
        await press(tester, 'Сохранить');
        await press(tester, 'Выбрать');
        expect(find.text(url), findsOneWidget);
        await press(tester, 'Разрешить');
        // Настройки — раздел окна: уходим из него к встречам.
        await tester.tap(find.byWidgetPredicate((w) => w is NavItem && w.label == 'Встречи'));
        await tester.pumpAndSettle();
        expect(summaryModelChoice.external?.id, profile.id);
        // В узком окне боковая панель — полоса иконок: название модели только в подсказке.
        // Пока качается распознавание, вместо названия — ход загрузки; название — в подсказке.
        expect(find.byWidgetPredicate((w) => w is MacosTooltip && w.message.contains(name.trim())), findsWidgets);
        expect(find.byWidgetPredicate((w) => w is MacosTooltip && w.message.contains('example.test')), findsWidgets);
        await closePage(tester);
      }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
    }
  }

  testWidgets('при первом запуске текст уходит на сервер только с согласия для конкретного адреса', (tester) async {
    const url = 'http://example.test/my/v4/?team=alpha';
    const newUrl = 'https://api.z.ai/api/paas/v4';
    summaryModelChoice.saveProfile(const ExternalProfile(name: 'Сервер', url: url, model: 'test'));
    await showPage(
      tester,
      SetupPage(models: modelManager, onContinue: () {}),
      mode: ThemeMode.dark,
    );
    await chooseExternal(tester);
    await press(tester, 'Выбрать');
    expect(find.text('http://example.test/my/v4/chat/completions?team=alpha'), findsOneWidget);
    expect(find.textContaining('без шифрования'), findsOneWidget);
    expect(find.textContaining('таймкодами'), findsOneWidget);
    await press(tester, 'Отмена');
    expect(summaryModelChoice.external, isNull);
    await press(tester, 'Выбрать');
    await press(tester, 'Разрешить');
    expect(find.text('Используется'), findsOneWidget);
    expect(modelManager.requiredPackages, basePackages);
    // Внешняя модель — скачивается только распознавание.
    expect(find.text('Скачать · ${formatBytes(modelManager.totalSize)}'), findsOneWidget);
    expect(tester.widget<PushButton>(find.widgetWithText(PushButton, 'Удалить')).onPressed, isNull);
    await press(tester, 'Изменить');
    await enter(tester, 1, newUrl);
    await press(tester, 'Сохранить');
    expect(find.text('https://api.z.ai/api/paas/v4/chat/completions'), findsOneWidget);
    expect(find.textContaining('таймкодами'), findsOneWidget);
    await press(tester, 'Отмена');
    expect(summaryModelChoice.external?.url, url);
    await press(tester, 'Сохранить');
    await press(tester, 'Разрешить');
    expect(summaryModelChoice.external?.url, newUrl);
    await chooseLocal(tester, 'Gemma 4 E4B');
    expect(summaryModelChoice.external, isNull);
    await chooseExternal(tester);
    await press(tester, 'Выбрать');
    expect(find.text('Используется'), findsOneWidget);
    await closePage(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('при записи с внешней моделью расшифровка видна без запросов к серверу', (tester) async {
    allowHttp();
    final calls = <Uri>[];
    await tester.runAsync(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        calls.add(request.uri);
        await request.response.close();
      });
      final profile = summaryModelChoice.saveProfile(
        ExternalProfile(name: 'Офис', url: 'http://127.0.0.1:${server.port}', model: 'test'),
      );
      summaryModelChoice.selectExternal(profile, consent: true);
    });
    debugRecorderDemo = (
      elapsed: const Duration(minutes: 3),
      micDevice: 'Микрофон',
      lines: const [Utterance(1, 3, 'Я', 'Обсудим отчет')],
      partial: null,
      levels: const CaptureLevels(),
      marks: const [],
    );
    addTearDown(() => debugRecorderDemo = null);
    await showPage(tester, const HomePage(), size: const Size(1280, 800));
    expect(find.textContaining('Обсудим отчет', findRichText: true), findsOneWidget);
    await closePage(tester);
    expect(calls, isEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('отмена до завершения расшифровки сразу запрещает отправку при перезапуске', (tester) async {
    allowHttp();
    late Directory dir;
    var calls = 0;
    const line = '[00:01] Анна: план встречи';
    await tester.runAsync(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      server.listen((request) async {
        calls++;
        await request.drain();
        await request.response.close();
      });
      final profile = summaryModelChoice.saveProfile(
        ExternalProfile(name: 'Офис', url: 'http://127.0.0.1:${server.port}', model: 'test'),
      );
      summaryModelChoice.selectExternal(profile, consent: true);
      dir = await meetingStore.create(DateTime(2026, 5, 10));
      await File('${dir.path}/transcript.md').writeAsString(line);
      await meetingStore.finish(dir, title: 'Проверка отмены');
    });
    addTearDown(() async {
      await dir.delete(recursive: true);
      await meetingStore.sync();
    });
    await showPage(tester, const HomePage(), size: const Size(1280, 800));
    final title = find.text('Проверка отмены');
    await waitUntil(tester, () => title.evaluate().isNotEmpty);
    final recorder = tester.widget<RecorderPage>(find.byType(RecorderPage, skipOffstage: false));
    final model = MeetingModel.current(summaryModelChoice);
    final transcript = Completer<List<String>>();
    late Future<void> processing;
    await tester.runAsync(() async {
      await meetingStore.setProcessing(dir, true, binding: model.binding);
      processing = recorder.controller.onRecorded(RecordedMeeting(
        dir: dir,
        model: model,
        summarize: true,
        transcribe: () => transcript.future,
      ), open: true);
    });
    final cancel = find.widgetWithText(PushButton, 'Остановить');
    await waitUntil(tester, () => cancel.evaluate().isNotEmpty);
    expect(processingFinished(dir), isFalse);
    await tester.tap(cancel);
    final meta = jsonDecode(File('${dir.path}/meeting.json').readAsStringSync()) as Map;
    expect(meta.containsKey('processing'), isFalse);
    expect(meta.containsKey('processingModel'), isFalse);
    expect(meta['title'], 'Проверка отмены');
    await closePage(tester);
    transcript.complete([line]);
    await tester.runAsync(() => processing);
    await showPage(tester, const HomePage());
    await waitUntil(tester, () => title.evaluate().isNotEmpty);
    await tester.runAsync(() async {
      expect(await meetingStore.unfinished(), isEmpty);
      expect(await (await meetingStore.list()).single.readTranscript(), [line]);
    });
    await closePage(tester);
    expect(calls, 0);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('при перезапуске расшифровка без заметок завершается без запроса к модели', (tester) async {
    allowHttp();
    late HttpServer server;
    late Directory dir;
    var calls = 0;
    await tester.runAsync(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        calls++;
        await request.drain();
        await request.response.close();
      });
      final profile = summaryModelChoice.saveProfile(
        ExternalProfile(name: 'Офис', url: 'http://127.0.0.1:${server.port}', model: 'test'),
      );
      summaryModelChoice.selectExternal(profile, consent: true);
      dir = await meetingStore.create(DateTime(2026, 5, 10));
      await File('${dir.path}/transcript.md').writeAsString('[00:01] Анна: план встречи');
      await meetingStore.finish(dir, title: 'Новая встреча');
      await meetingStore.setProcessing(dir, true, operation: ProcessingOperation.transcribe);
      expect(await meetingStore.unfinished(), hasLength(1));
    });
    addTearDown(() async {
      await server.close(force: true);
      await dir.delete(recursive: true);
      await meetingStore.sync();
    });
    await showPage(tester, const HomePage());
    await waitUntil(tester, () => processingFinished(dir));
    await tester.runAsync(() async {
      final meeting = (await meetingStore.list()).single;
      expect(await meeting.readTranscript(), ['[00:01] Анна: план встречи']);
      expect(await meeting.readSummary(), isNull);
      expect(meeting.title, 'Встреча без заметок');
    });
    expect(calls, 0);
    await closePage(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('при запуске ручное пересоздание продолжается на прежнем сервере без смены заголовка', (tester) async {
    allowHttp();
    final calls = <String>[];
    late HttpServer server;
    late Meeting meeting;
    final stop = NotesStop();
    await tester.runAsync(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        calls.add('${request.uri.path} ${await utf8.decodeStream(request)}');
        if (calls.length == 1) stop.stop(interrupted: true);
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'choices': [
              {
                'message': {'content': _notes},
              },
            ],
          }),
        );
        await request.response.close();
      });
      final url = 'http://127.0.0.1:${server.port}';
      final profile = summaryModelChoice.saveProfile(ExternalProfile(name: 'Офис', url: '$url/a', model: 'one'));
      summaryModelChoice.selectExternal(profile, consent: true);
      final dir = await meetingStore.create(DateTime(2026, 5, 10));
      await File('${dir.path}/transcript.md').writeAsString('[00:01] Анна: план встречи');
      await File('${dir.path}/summary.md').writeAsString('Старые заметки');
      await meetingStore.finish(dir, title: 'Мой заголовок');
      meeting = (await meetingStore.list()).single;
      await expectLater(
        MeetingModel.current(summaryModelChoice).regenerate(meetingStore, meeting, stop: stop),
        throwsA(isA<NotesStopped>()),
      );
      final other = summaryModelChoice.saveProfile(ExternalProfile(name: 'Дом', url: '$url/b', model: 'two'));
      summaryModelChoice.selectExternal(other, consent: true);
    });
    addTearDown(() async {
      await server.close(force: true);
      await meeting.dir.delete(recursive: true);
      await meetingStore.sync();
    });
    await showPage(tester, const HomePage());
    await waitUntil(tester, () => calls.length >= 2);
    await waitUntil(tester, () => processingFinished(meeting.dir));
    expect(calls, hasLength(2));
    expect(calls.last, startsWith('/a/chat/completions '));
    expect(calls.last, contains('план встречи'));
    expect(calls.last, isNot(contains('Старые заметки')));
    await tester.runAsync(() async {
      expect(await meeting.readSummary(), _notes);
      expect((await meetingStore.list()).single.title, 'Мой заголовок');
    });
    await closePage(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('очередь пропускает встречу, завершенную вручную во время восстановления', (tester) async {
    allowHttp();
    final dirs = <Directory>[];
    final calls = <String>[];
    late HttpServer server;
    late MeetingModel model;
    await tester.runAsync(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final profile = summaryModelChoice.saveProfile(
        ExternalProfile(name: 'Офис', url: 'http://127.0.0.1:${server.port}', model: 'test'),
      );
      summaryModelChoice.selectExternal(profile, consent: true);
      model = MeetingModel.current(summaryModelChoice);
      for (var day = 1; day <= 3; day++) {
        final dir = await meetingStore.create(DateTime(2026, 5, day));
        dirs.add(dir);
        await File('${dir.path}/transcript.md').writeAsString('[00:01] Анна: отчет за день $day');
        await meetingStore.finish(dir, title: 'Заголовок $day');
        await meetingStore.setProcessing(dir, true, binding: model.binding, operation: ProcessingOperation.regenerate);
      }
      final second = (await meetingStore.list())[1];
      server.listen((request) async {
        calls.add(await utf8.decodeStream(request));
        if (calls.length == 1) await model.regenerate(meetingStore, second);
        request.response.headers.contentType = ContentType.json;
        request.response.write(jsonEncode({
          'choices': [
            {'message': {'content': _notes}},
          ],
        }));
        await request.response.close();
      });
    });
    addTearDown(() async {
      await server.close(force: true);
      for (final dir in dirs) {
        await dir.delete(recursive: true);
      }
      await meetingStore.sync();
    });
    await showPage(tester, const HomePage());
    await waitUntil(tester, () => calls.length >= 2);
    await waitUntil(tester, () => calls.length >= 3);
    await waitUntil(tester, () => processingFinished(dirs.last));
    expect(calls, hasLength(3));
    expect(calls.where((body) => body.contains('отчет за день 2')), hasLength(1));
    await tester.runAsync(() async {
      expect((await meetingStore.list())[1].title, 'Заголовок 2');
      expect(await meetingStore.unfinished(), isEmpty);
    });
    await closePage(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('чат без Gemma - поток, ссылки, остановка и смена получателя без передачи истории', (tester) async {
    allowHttp();
    final requests = <({String path, String body, HttpResponse response})>[];
    late HttpServer server;
    late Directory dir;
    await tester.runAsync(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final body = await utf8.decodeStream(request);
        request.response.bufferOutput = false;
        requests.add((path: request.uri.path, body: body, response: request.response));
      });
      dir = await meetingStore.create(DateTime(2026, 5, 10));
      await File('${dir.path}/transcript.md').writeAsString('[00:01] Анна: Проведу демо в пятницу.');
      await meetingStore.finish(dir, title: 'План показа');
    });
    addTearDown(() async {
      await dir.delete(recursive: true);
      await meetingStore.sync();
    });
    addTearDown(() => server.close(force: true));
    final url = 'http://127.0.0.1:${server.port}';
    chatStore = ChatStore(Directory('${appSupportDir.path}/chats-history'));
    await showPage(tester, const HomePage());
    await waitUntil(tester, () => find.text('План показа').evaluate().isNotEmpty);
    final profile = summaryModelChoice.saveProfile(ExternalProfile(name: 'Команда', url: '$url/v4', model: 'chat'));
    summaryModelChoice.selectExternal(profile, consent: true);
    // Открыта последняя встреча; уходя из неё, страница встречи удаляется — даём таймеру
    // macos_window_utils сработать раньше (иначе он падает на удалённом виджете).
    await tester.pump(const Duration(seconds: 5));
    await tester.tap(find.byWidgetPredicate((w) => w is NavItem && w.label == 'Спросить'));
    await waitUntil(tester, () => find.text('Спросите о своих встречах').evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    expect(find.text('Спросите о своих встречах'), findsOneWidget);
    expect(find.textContaining('сервер'), findsOneWidget);

    final sendButton = find.byWidgetPredicate((w) => w is MacosIconButton && w.semanticLabel == 'Отправить вопрос');
    Future<void> ask(String text) async {
      await tester.enterText(find.byType(MacosTextField).last, text);
      await tester.pump();
      await tester.tap(sendButton);
      await tester.pump();
    }

    Future<void> send(String chunk, {bool done = false}) async {
      await tester.runAsync(() async {
        final response = requests.last.response;
        response.add(utf8.encode('data: {"choices":[{"delta":{"content":"$chunk"}}]}\n\n'));
        await response.flush();
        if (done) {
          response.write('data: [DONE]\n\n');
          await response.close();
        }
      });
    }

    await ask('Когда демонстрация?');
    await waitUntil(tester, () => requests.isNotEmpty);
    expect(requests.single.body, contains('Проведу демо'));
    expect(requests.single.body, contains('Когда демонстрация?'));
    expect(jsonDecode(requests.single.body)['stream'], isTrue);
    await send('Ждем в пятницу');
    await waitUntil(tester, () => find.text('Ждем в пятницу', findRichText: true).evaluate().isNotEmpty);
    await send(' [1]', done: true);
    await waitUntil(tester, () => find.byType(ChatSourceCard).evaluate().isNotEmpty);
    // Хост внешней модели — в подсказке под полем вопроса.
    expect(find.textContaining('уйдут на 127.0.0.1'), findsOneWidget);
    await tester.pumpAndSettle();
    // «[1]» в тексте — плашка с названием встречи, под ответом — её карточка.
    expect(find.widgetWithText(TimeChip, 'План показа'), findsOneWidget);
    expect(find.descendant(of: find.byType(ChatSourceCard), matching: find.text('План показа')), findsOneWidget);
    expect(find.textContaining('[1]', findRichText: true), findsNothing);
    await tester.tap(find.byType(ChatSourceCard));
    await waitUntil(tester, () => find.textContaining('Расшифровка').evaluate().isNotEmpty);
    await tester.tap(find.byWidgetPredicate((w) => w is NavItem && w.label == 'Спросить'));
    await tester.pumpAndSettle();
    await ask('А кто будет?');
    // смена получателя до завершения локального поиска применяется к следующему вопросу
    summaryModelChoice.saveProfile(profile.copyWith(url: '$url/other'), consent: true);
    await waitUntil(tester, () => requests.length == 2);
    expect(requests.last.path, '/v4/chat/completions');
    expect(requests.last.body, contains('Когда демонстрация?'));
    expect(requests.last.body, contains('Ждем в пятницу'));
    await send('Ответ первого сервера');
    await waitUntil(tester, () => find.text('Ответ первого сервера', findRichText: true).evaluate().isNotEmpty);
    final stop = find.byWidgetPredicate((w) => w is MacosIconButton && w.semanticLabel == 'Остановить ответ');
    expect(stop, findsOneWidget);
    expect(sendButton, findsNothing); // стоп стоит на месте стрелки отправки
    await tester.tap(stop);
    await tester.pumpAndSettle();
    await send('Опоздал', done: true);
    await tester.pump();
    expect(find.textContaining('Опоздал', findRichText: true), findsNothing);

    await ask('Что решили?');
    await waitUntil(tester, () => requests.length == 3);
    expect(requests.last.path, '/other/chat/completions');
    expect(requests.last.body, contains('Что решили?'));
    expect(requests.last.body, isNot(contains('Когда демонстрация?')));
    expect(requests.last.body, isNot(contains('Ждем в пятницу')));
    expect(requests.last.body, isNot(contains('А кто будет?')));
    expect(requests.last.body, isNot(contains('Ответ первого сервера')));
    await send('Ответ второго сервера', done: true);
    await waitUntil(tester, () => find.text('Ответ второго сервера', findRichText: true).evaluate().isNotEmpty);
    await waitUntil(tester, () => sendButton.evaluate().isNotEmpty);
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(MacosTextField).last, 'Черновик вопроса');
    // Уходим к встречам («Записать» сразу начала бы запись) — черновик остаётся.
    await tester.tap(find.byWidgetPredicate((w) => w is NavItem && w.label == 'Встречи'));
    await tester.pumpAndSettle();
    final other = summaryModelChoice.saveProfile(
      ExternalProfile(name: 'Другой профиль', url: '$url/other', model: 'chat'),
    );
    summaryModelChoice.selectExternal(other, consent: true);
    await tester.pump();
    await tester.tap(find.byWidgetPredicate((w) => w is NavItem && w.label == 'Спросить'));
    await tester.pumpAndSettle();
    expect(find.text('Спросите о своих встречах'), findsOneWidget);
    expect(find.text('Черновик вопроса'), findsOneWidget);
    await ask('Дальше?');
    await waitUntil(tester, () => requests.length == 4);
    expect(requests.last.body, isNot(contains('Ответ второго сервера')));
    expect(requests.last.body, isNot(contains('Что решили?')));
    await send('Готово', done: true);
    await waitUntil(tester, () => find.text('Готово', findRichText: true).evaluate().isNotEmpty);
    await waitUntil(tester, () => sendButton.evaluate().isNotEmpty);

    // Чаты сохранились: первый — с ответом и остановленным ответом, второй и третий — с новыми
    // получателями. Файлы на диске, в списке «Чаты» — свежие первыми.
    await waitUntil(tester, () => chatStore.chats.length == 3);
    await tester.pumpAndSettle();
    expect(find.text('Чаты'), findsOneWidget);
    final first = chatStore.chats.last;
    expect(first.title, 'Когда демонстрация?');
    expect([for (final t in first.turns) t.answer], ['Ждем в пятницу [1]', 'Ответ первого сервера']);
    expect(first.turns.first.sources.single.title, 'План показа');
    expect(first.turns.first.model, contains('/v4'));
    await tester.runAsync(() async {
      expect(File('${chatStore.dir.path}/${first.id}.json').existsSync(), isTrue);
      final reread = ChatStore(chatStore.dir);
      await reread.load();
      expect([for (final c in reread.chats) c.title], [for (final c in chatStore.chats) c.title]);
    });

    // Старый чат открывается из списка, и его можно продолжить. Ответы прежнего сервера
    // нынешнему не уходят: он видит только свои.
    await tester.tap(find.text('Когда демонстрация?').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('Ждем в пятницу', findRichText: true), findsOneWidget);
    expect(find.widgetWithText(TimeChip, 'План показа'), findsOneWidget);
    expect(find.descendant(of: find.byType(ChatSourceCard), matching: find.text('План показа')), findsOneWidget);
    await ask('И кто ведёт?');
    await waitUntil(tester, () => requests.length == 5);
    expect(requests.last.path, '/other/chat/completions');
    expect(requests.last.body, isNot(contains('Ждем в пятницу')));
    expect(requests.last.body, isNot(contains('Ответ первого сервера')));
    await send('Анна', done: true);
    // Продолженный чат поднимается наверх списка.
    await waitUntil(tester, () => first.turns.length == 3 && chatStore.chats.first == first);
    await closePage(tester);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
}

Future<void> waitUntil(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 100 && !done(); i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump();
  }
  expect(done(), isTrue);
}

void allowHttp() {
  final old = HttpOverrides.current;
  HttpOverrides.global = _LoopbackHttp();
  addTearDown(() => HttpOverrides.global = old);
}

// в тесте с локальным сервером отключаем встроенный ответ HTTP 400 от flutter_test
class _LoopbackHttp extends HttpOverrides {}

Future<void> showPage(
  WidgetTester tester,
  Widget home, {
  ThemeMode mode = ThemeMode.light,
  Size size = const Size(760, 520),
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    MacosApp(theme: MacosThemeData.light(), darkTheme: MacosThemeData.dark(), themeMode: mode, home: home),
  );
  await tester.pumpAndSettle();
}

/// Первый запуск: строка «Внешняя модель» — под ней профили внешних моделей.
Future<void> chooseExternal(WidgetTester tester) async {
  await tester.tap(find.textContaining('Внешняя модель', findRichText: true));
  await tester.pumpAndSettle();
}

Future<void> closePage(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 5));
  // macos_window_utils обновляет геометрию окна по таймеру после последнего кадра
  await tester.pump(Duration.zero);
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 1));
}

/// Локальная модель на экране первого запуска — кружком в её строке.
Future<void> chooseLocal(WidgetTester tester, String name) async {
  final radio = find.byWidgetPredicate((w) => w is MacosRadioButton && w.semanticLabel == name);
  await tester.ensureVisible(radio);
  await tester.pumpAndSettle();
  await tester.tap(radio);
  await tester.pumpAndSettle();
}

Future<void> press(WidgetTester tester, String label) async {
  final button = find.widgetWithText(PushButton, label).last;
  await tester.ensureVisible(button);
  await tester.pumpAndSettle();
  await tester.tap(button);
  await tester.pumpAndSettle();
}

Future<void> enter(WidgetTester tester, int field, String value) async {
  final input = find.byType(MacosTextField).at(field);
  await tester.ensureVisible(input);
  await tester.enterText(input, value);
  await tester.pump();
}
