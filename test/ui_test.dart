import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/cupertino.dart' show CupertinoIcons;
import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryMouseButton;
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter/rendering.dart' show ScrollDirection;
import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:meet_capture/meet_capture.dart';
import 'package:znaika/app_globals.dart';
import 'package:znaika/audio_player.dart';
import 'package:znaika/audio_retention.dart';
import 'package:znaika/chat_page.dart';
import 'package:znaika/chats.dart';
import 'package:znaika/context_menu.dart';
import 'package:znaika/database.dart';
import 'package:znaika/home_page.dart';
import 'package:znaika/marks_ui.dart';
import 'package:znaika/meeting_view.dart';
import 'package:znaika/meetings.dart';
import 'package:znaika/note_templates.dart';
import 'package:znaika/panel_layout.dart';
import 'package:znaika/model_manager.dart';
import 'package:znaika/model_manifest.dart';
import 'package:znaika/recorder_page.dart';
import 'package:znaika/settings_page.dart';
import 'package:znaika/setup_page.dart';
import 'package:znaika/speaker_emoji.dart';
import 'package:znaika/transcriber.dart';
import 'package:znaika/ui.dart';
import 'package:znaika/window_shell.dart';

/// Тесты интерфейса — как на macOS (по умолчанию flutter_test притворяется Android:
/// там нет системного меню, иначе ведут себя выделение текста и клавиши).
void macTest(String description, WidgetTesterCallback callback) =>
    testWidgets(description, callback, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

/// Вёрстка всех экранов в светлой и тёмной теме, в узком и широком окне:
/// тест падает на любом исключении и переполнении (overflow) при отрисовке.
void main() {
  late Directory root;
  late Meeting meeting;

  /// Встреча для теста удаления. Создаётся в setUpAll: запросы к drift из tester.runAsync
  /// внутри теста подвешивают его блокировку для остальных запросов теста.
  late Directory toDelete;

  /// Встреча с обращением по имени — для подсказки имени собеседника.
  late Meeting withHint;

  /// Встреча, звук которой убран по сроку хранения.
  late Meeting withoutAudio;

  /// Встреча с пометкой «Я».
  late Meeting withMarks;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('ui_test');
    appSupportDir = root;
    appCacheDir = Directory('${root.path}/cache');
    meetingStore = MeetingStore(Directory('${root.path}/recordings'), AppDatabase(NativeDatabase.memory()));
    modelManager = ModelManager(Directory('${root.path}/models'));
    // Модели не скачаны: в листе выбора модели — «Скачать»; E2B начата (.part) — «Докачать»
    // и красная корзина в правом нижнем углу карточки.
    await Directory('${root.path}/models').create(recursive: true);
    await File('${root.path}/models/gemma-4-E2B-it.litertlm.part').writeAsBytes(List.filled(1 << 20, 0));
    await modelManager.check();

    // Встреча с длинным заголовком, выжимкой и расшифровкой.
    final dir = await meetingStore.create(DateTime.now().subtract(const Duration(hours: 2)));
    await File('${dir.path}/mic.wav').writeAsString('x');
    await File('${dir.path}/summary.md').writeAsString('''# Заметки по встрече

## Кратко
Обсудили **бюджет** на рекламу и найм двух тестировщиков; решили урезать рекламу на 20%.

## Задачи
- [ ] Я — подготовить вакансии до пятницы [00:11]
- [x] Анна — согласовать бюджет [00:03]
  - вложенный пункт с очень длинным текстом, который должен переноситься на следующую строку без переполнения
''');
    await File('${dir.path}/transcript.md').writeAsString('''# Расшифровка

[00:01] Собеседники: Коллеги, по бюджету на рекламу урезаем его на 20%.

[00:11] Я: Хорошо, тогда я подготовлю вакансии до пятницы.
''');
    await meetingStore.finish(
      dir,
      title: 'Очень длинный заголовок встречи про корректировку бюджета, найм тестировщиков и планы на квартал',
      durationSeconds: 3725,
    );
    // Заметки устарели (собеседникам дали имена) — вёрстка проверяется и с подсказкой.
    final meta = File('${dir.path}/meeting.json');
    await meta.writeAsString((await meta.readAsString()).replaceFirst('{', '{"notesOutdated": true,'));
    meeting = (await meetingStore.list()).single;

    toDelete = await meetingStore.create(DateTime.now().subtract(const Duration(days: 1)));
    await File('${toDelete.path}/mic.wav').writeAsString('x');
    await meetingStore.finish(toDelete, title: 'Встреча на удаление');

    final hintDir = await meetingStore.create(DateTime.now().subtract(const Duration(days: 2)));
    await File('${hintDir.path}/system.wav').writeAsString('x');
    await File('${hintDir.path}/transcript.md').writeAsString('''# Расшифровка

[00:00] Собеседник 2: Слушай, Кость, возьмёшь?

[00:03] Собеседник 1: Да, возьму.
''');
    await meetingStore.finish(hintDir, title: 'Встреча с подсказкой');
    withHint = (await meetingStore.list()).firstWhere((m) => m.title == 'Встреча с подсказкой');

    // Две старые встречи: со сжатым звуком (под срок хранения) и звук которой уже убран.
    for (final (days, title) in [(60, 'Старая встреча со звуком'), (90, 'Старая встреча без звука')]) {
      final old = await meetingStore.create(DateTime.now().subtract(Duration(days: days)));
      await File('${old.path}/transcript.md').writeAsString('# Расшифровка\n\n[00:04] Я: Начнём.\n');
      if (days == 60) await File('${old.path}/audio.m4a').writeAsBytes(List.filled(3000000, 0));
      await meetingStore.finish(old, title: title);
    }
    withoutAudio = (await meetingStore.list()).firstWhere((m) => m.title == 'Старая встреча без звука');
    final marksDir = await meetingStore.create(DateTime.now().subtract(const Duration(days: 3)));
    await File('${marksDir.path}/transcript.md').writeAsString('''# Расшифровка

[00:05] Я: Что с онбордингом?

[00:12] Собеседник 1: Выкатываем на половину пользователей в понедельник.

[00:30] Я: Хорошо.
''');
    await File('${marksDir.path}/summary.md').writeAsString('''# Заметки по встрече

## Решения
- Раскатить онбординг на половину пользователей [00:12]
- Вернуться к вопросу позже [00:30]
''');
    await meetingStore.finish(marksDir, title: 'Встреча с пометками');
    meetingStore.setMarks(marksDir, [(at: const Duration(seconds: 12), text: 'Дата раскатки')]);
    withMarks = (await meetingStore.list()).firstWhere((m) => m.title == 'Встреча с пометками');

    final removedMeta = File('${withoutAudio.dir.path}/meeting.json');
    await removedMeta.writeAsString(
      (await removedMeta.readAsString()).replaceFirst('{', '{"audioRemoved": "${DateTime.now().toIso8601String()}",'),
    );
  });

  tearDownAll(() => root.delete(recursive: true));

  setUp(() {
    // Нативная часть macos_window_utils в тестах недоступна.
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in ['macos_window_utils/window_manipulator', 'macos_window_utils/ns_window_delegate']) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (_) async => null);
    }
    // Строка меню macOS и Корзина (MainFlutterWindow.swift) в тестах недоступны.
    messenger.setMockMethodCallHandler(SystemChannels.menu, (_) async => null);
    messenger.setMockMethodCallHandler(const MethodChannel('znaika/files'), (call) async {
      if (call.method == 'trash') {
        final path = (call.arguments as Map)['path'] as String;
        await (FileSystemEntity.isDirectorySync(path) ? Directory(path) : File(path)).delete(recursive: true);
      }
      return null;
    });
    // Системные цвета (акцентный и т. п.) — как у синего акцента macOS.
    messenger.setMockMethodCallHandler(const MethodChannel('appkit_ui_element_colors'), (call) async {
      if (call.method == 'getColor') return 0xFF007AFF;
      final components = ((call.arguments as Map)['components'] as List).cast<String>();
      return {for (final c in components) c: c.contains('alpha') ? 1.0 : 0.5};
    });
  });

  /// Список встреч и выжимка читаются из базы и файлов в несколько асинхронных шагов,
  /// и каждому шагу нужен свой цикл реального ввода-вывода. Ждём до появления [until]
  /// (или до затишья), но не больше 40 циклов.
  Future<void> settle(WidgetTester tester, {Finder? until}) async {
    for (var i = 0; i < 40; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 250));
      if (until != null && until.evaluate().isNotEmpty) return;
      if (until == null && i >= 8) return;
    }
  }

  Future<void> pump(WidgetTester tester, Widget home, {required ThemeMode mode, required Size size}) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MacosApp(theme: MacosThemeData.light(), darkTheme: MacosThemeData.dark(), themeMode: mode, home: home),
    );
    await settle(tester);
  }

  macTest('мои задачи: «Прослушать» открывает встречу и включает звук с момента задачи', (tester) async {
    final calls = <MethodCall>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('znaika/player'), (call) async {
      calls.add(call);
      return switch (call.method) {
        'open' => 125.0,
        'play' => true,
        'state' => {'position': 11.0, 'duration': 125.0, 'playing': true},
        _ => null,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(const MethodChannel('znaika/player'), null));
    final audio = File('${meeting.dir.path}/audio.m4a');
    await tester.runAsync(() => audio.writeAsBytes(List.filled(2048, 0)));
    addTearDown(() => tester.runAsync(() => audio.delete()));

    await pump(tester, const HomePage(), mode: ThemeMode.light, size: const Size(1280, 800));
    await tester.tap(_nav('Мои задачи'));
    await settle(tester, until: find.text('Нажмите на время, чтобы прослушать с этого места'));
    // Время реплики в «Как договорились» — справа, после метки времени в строке списка.
    await tester.tap(find.text('00:11').last);
    await settle(tester, until: _participants);
    await settle(tester);
    expect(_participants, findsOneWidget);
    expect(
      calls.map((c) => c.method == 'seek' ? 'seek ${(c.arguments as Map)['seconds']}' : c.method),
      containsAllInOrder(['open', 'seek 11.0', 'play']),
    );
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  macTest('звук встречи: плеер, «Слушать», щелчок по времени реплики — перемотка', (tester) async {
    final calls = <MethodCall>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('znaika/player'), (call) async {
      calls.add(call);
      return switch (call.method) {
        'open' => 125.0,
        'play' => true,
        'state' => {'position': 11.0, 'duration': 125.0, 'playing': true},
        'waveform' => [for (var i = 0; i < 240; i++) (i % 7) / 6],
        _ => null,
      };
    });
    addTearDown(() => messenger.setMockMethodCallHandler(const MethodChannel('znaika/player'), null));
    final audio = File('${meeting.dir.path}/audio.m4a');
    await tester.runAsync(() => audio.writeAsBytes(List.filled(2048, 0)));
    addTearDown(() => tester.runAsync(() => audio.delete()));

    var saved = 0;
    var revealed = 0;
    final actions = MeetingActions(
      rename: (_) async {},
      renameSpeaker: (_, _) async {},
      export: () {},
      copyNotes: () {},
      delete: () {},
      saveAudio: () => saved++,
      reveal: () => revealed++,
    );
    await pump(
      tester,
      MacosWindow(
        child: MeetingView(meeting: meeting, actions: actions),
      ),
      mode: ThemeMode.light,
      size: const Size(1280, 800),
    );
    await settle(tester, until: find.text('02:05'));
    // В тулбаре — только меню ⋯; «Скопировать заметки» — значком у строки «Заметки · …».
    expect(find.byWidgetPredicate((w) => w is MacosIcon && w.icon == CupertinoIcons.square_arrow_up), findsNothing);
    expect(find.widgetWithText(PushButton, 'Скопировать заметки'), findsNothing);
    final copyNotes = find.byWidgetPredicate((w) => w is MacosIconButton && w.semanticLabel == 'Скопировать заметки');
    expect(copyNotes, findsOneWidget);
    expect(
      tester.getRect(copyNotes).center.dy,
      closeTo(tester.getRect(find.textContaining('Заметки · ')).center.dy, 2),
    );
    // Плеер — внизу, под заметками и расшифровкой; «Сохранить запись…» и «Показать в Finder» — в меню ⋯.
    expect(
      tester.getRect(find.byType(WaveformSeekBar)).top,
      greaterThan(tester.getRect(find.text('00:11').last).bottom),
    );
    await _chooseInMeetingMenu(tester, 'Сохранить запись…');
    expect(saved, 1);
    await _chooseInMeetingMenu(tester, 'Показать в Finder');
    expect(revealed, 1);
    expect(find.text('02:05'), findsOneWidget); // длительность
    expect(calls.first.method, 'open');
    expect((calls.first.arguments as Map)['path'], audio.path);

    await tester.tap(find.byWidgetPredicate((w) => w is MacosTooltip && w.message == 'Слушать запись'));
    await tester.pump();
    expect(calls.map((c) => c.method), contains('play'));

    // Время реплики «[00:11]» в расшифровке справа — перемотка на 11 с.
    await tester.tap(find.text('00:11').last);
    await tester.pump();
    final seek = calls.lastWhere((c) => c.method == 'seek');
    expect((seek.arguments as Map)['seconds'], 11.0);

    // Звучит 0:11 — подсвечена реплика [00:11], а не [00:01].
    Color? lineColor(String time) {
      final line = find.ancestor(
        of: find.descendant(of: find.byType(TranscriptLines), matching: find.text(time)),
        matching: find.byType(Container),
      );
      return (tester.widget<Container>(line.first).decoration as BoxDecoration?)?.color;
    }

    expect(lineColor('00:11'), isNotNull);
    expect(lineColor('00:01'), isNull);
    // Расшифровку свернули — текущая реплика над плеером; развернули — строки нет.
    expect(find.byKey(const ValueKey('now-line')), findsNothing);
    panelLayout.setTranscriptClosed(true);
    addTearDown(() => panelLayout.setTranscriptClosed(false));
    await tester.pump();
    await tester.pump();
    final nowLine = find.byKey(const ValueKey('now-line'));
    expect(nowLine, findsOneWidget);
    expect(find.descendant(of: nowLine, matching: find.textContaining('00:11', findRichText: true)), findsOneWidget);
    expect(tester.getRect(nowLine).bottom, lessThanOrEqualTo(tester.getRect(find.byType(WaveformSeekBar)).top));
    panelLayout.setTranscriptClosed(false);
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const ValueKey('now-line')), findsNothing);
    // Прокрутили расшифровку сами — слежение остановилось, «Вернуться к звуку» его возвращает.
    expect(find.text('Вернуться к звуку'), findsNothing);
    UserScrollNotification(
      metrics: FixedScrollMetrics(
        minScrollExtent: 0,
        maxScrollExtent: 100,
        pixels: 10,
        viewportDimension: 100,
        axisDirection: AxisDirection.down,
        devicePixelRatio: 1,
      ),
      context: tester.element(find.byType(TranscriptLines)),
      direction: ScrollDirection.reverse,
    ).dispatch(tester.element(find.byType(TranscriptLines)));
    await tester.pump();
    expect(find.text('Вернуться к звуку'), findsOneWidget);
    await tester.tap(find.text('Вернуться к звуку'));
    await tester.pump();
    expect(find.text('Вернуться к звуку'), findsNothing);

    // Волна посчитана и сохранена рядом со звуком; щелчок по середине — перемотка к середине.
    expect(calls.map((c) => c.method), contains('waveform'));
    final wave = find.byType(WaveformSeekBar);
    await tester.tapAt(tester.getCenter(wave));
    await tester.pump();
    final middle = (calls.lastWhere((c) => c.method == 'seek').arguments as Map)['seconds'] as double;
    expect(middle, closeTo(62.5, 2));

    // Скорость — текст постоянной ширины; по щелчку всплывает вертикальный ползунок, Esc закрывает.
    Size rateLabel(String text) =>
        tester.getSize(find.ancestor(of: find.text(text), matching: find.byType(SizedBox)).first);
    final width1x = rateLabel('1×');
    await tester.tap(find.text('1×'));
    await tester.pump();
    final slider = find.byType(MacosSlider);
    expect(slider, findsOneWidget);
    // Вертикальный: ползунок macOS в повёрнутом на 90° контейнере.
    final rotated = find.ancestor(of: slider, matching: find.byType(RotatedBox));
    expect(tester.getSize(rotated).height, greaterThan(tester.getSize(rotated).width));
    // Верх ползунка — 2×.
    final track = tester.getRect(rotated);
    await tester.tapAt(Offset(track.center.dx, track.top + 2));
    await tester.pump();
    expect((calls.lastWhere((c) => c.method == 'rate').arguments as Map)['rate'], 2.0);
    expect(find.text('2×'), findsWidgets);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(MacosSlider), findsNothing);
    expect(rateLabel('2×'), width1x);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  macTest('переименование на месте: Enter сохраняет, Esc отменяет, пустое не принимается', (tester) async {
    final renamed = <String>[];
    final actions = MeetingActions(
      rename: (title) async => renamed.add(title),
      renameSpeaker: (_, _) async {},
      export: () {},
      copyNotes: () {},
      delete: () {},
    );
    await pump(
      tester,
      MacosWindow(
        child: MeetingView(meeting: meeting, actions: actions),
      ),
      mode: ThemeMode.light,
      size: const Size(1280, 800),
    );
    Future<void> startRename() async {
      await tester.tap(_iconButton(CupertinoIcons.pencil));
      await tester.pump();
      await tester.pump();
    }

    // Двойной клик по заголовку в тулбаре тоже начинает переименование.
    await tester.tap(find.text(meeting.title));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.tap(find.text(meeting.title));
    await tester.pump();
    await tester.pump();
    expect(find.byType(MacosTextField), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(MacosTextField), findsNothing);

    await startRename();
    expect(find.byType(MacosTextField), findsOneWidget);
    await tester.enterText(find.byType(MacosTextField), 'Новый заголовок');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(renamed, ['Новый заголовок']);
    expect(find.byType(MacosTextField), findsNothing);

    await startRename();
    await tester.enterText(find.byType(MacosTextField), 'Не сохранится');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(MacosTextField), findsNothing);

    await startRename();
    await tester.enterText(find.byType(MacosTextField), '   ');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(renamed, ['Новый заголовок'], reason: 'Esc и пустой заголовок ничего не меняют');
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  macTest('пока идёт переименование, «Удалить встречу» (⌘⌫) в строке меню выключен', (tester) async {
    await pump(tester, const HomePage(), mode: ThemeMode.light, size: const Size(1280, 800));
    await settle(tester, until: find.textContaining('Очень длинный заголовок'));
    await tester.tap(find.textContaining('Очень длинный заголовок').first);
    await tester.pump(const Duration(milliseconds: 300));
    PlatformMenuItem deleteItem() => tester
        .widget<PlatformMenuBar>(find.byType(PlatformMenuBar))
        .menus
        .whereType<PlatformMenu>()
        .expand((menu) => menu.menus)
        .whereType<PlatformMenuItemGroup>()
        .expand((group) => group.members)
        .firstWhere((item) => item.label == 'Удалить встречу…');

    expect(deleteItem().onSelected, isNotNull);
    await tester.tap(_iconButton(CupertinoIcons.pencil));
    await tester.pump();
    await tester.pump();
    expect(find.descendant(of: find.byType(MeetingView), matching: find.byType(MacosTextField)), findsOneWidget);
    expect(deleteItem().onSelected, isNull, reason: '⌘⌫ должен достаться полю ввода');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(deleteItem().onSelected, isNotNull);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  macTest('имя собеседника: диалог из строки участников, пустое имя не принимается', (tester) async {
    final named = <(String, String)>[];
    final editing = <bool>[];
    final actions = MeetingActions(
      rename: (_) async {},
      renameSpeaker: (from, to) async => named.add((from, to)),
      export: () {},
      copyNotes: () {},
      delete: () {},
    );
    await pump(
      tester,
      MacosWindow(
        child: MeetingView(meeting: meeting, actions: actions, onEditingChanged: editing.add),
      ),
      mode: ThemeMode.light,
      size: const Size(1280, 800),
    );
    await settle(tester, until: _participants);
    await tester.tap(find.widgetWithText(TagChip, 'Собеседники'));
    await tester.pumpAndSettle();
    expect(find.text('Как зовут «Собеседники»?'), findsOneWidget);
    expect(editing, [true]);

    // Пустое имя — кнопка выключена.
    await tester.tap(find.widgetWithText(PushButton, 'Сохранить'));
    await tester.pumpAndSettle();
    expect(named, isEmpty);

    await tester.enterText(find.byType(MacosTextField), '  Олег ');
    await tester.pump();
    await tester.tap(find.widgetWithText(PushButton, 'Сохранить'));
    await tester.pumpAndSettle();
    expect(named, [('Собеседники', 'Олег')]);
    expect(editing, [true, false]);
    expect(find.text('Как зовут «Собеседники»?'), findsNothing);
  });

  macTest('пересоздание заметок: подсказка с кнопкой, затем этап и текст по мере генерации', (tester) async {
    var regenerated = 0;
    var stopped = 0;
    MeetingActions actionsWith(VoidCallback? regenerate) => MeetingActions(
      rename: (_) async {},
      renameSpeaker: (_, _) async {},
      regenerateNotes: regenerate,
      stopNotes: () => stopped++,
      export: () {},
      copyNotes: () {},
      delete: () {},
    );
    final actions = actionsWith(() => regenerated++);
    await pump(
      tester,
      MacosWindow(
        child: MeetingView(meeting: meeting, actions: actions),
      ),
      mode: ThemeMode.light,
      size: const Size(1280, 800),
    );
    await settle(tester, until: find.textContaining('имена подставлены без склонения'));
    await tester.tap(find.widgetWithText(PushButton, 'Пересоздать заметки'));
    expect(regenerated, 1);

    await tester.pumpWidget(
      MacosApp(
        theme: MacosThemeData.light(),
        home: MacosWindow(
          child: MeetingView(
            meeting: meeting,
            actions: actionsWith(null),
            notesProgress: const NotesProgress(
              'Пишу выжимку…',
              '## Кратко\nАнна сообщила, что возвраты займут три дня.',
            ),
          ),
        ),
      ),
    );
    await settle(tester, until: find.textContaining('пишет заметки', findRichText: true));
    // Какой раздел пишется: «Кратко» — первый из пяти (три раздела шаблона, задачи и вопросы).
    expect(find.textContaining('пишет заметки · раздел 1 из 5. Следующую встречу', findRichText: true), findsOneWidget);
    await tester.tap(find.widgetWithText(PushButton, 'Остановить'));
    expect(stopped, 1);
    expect(find.textContaining('Анна сообщила', findRichText: true), findsOneWidget);
    // Прежние заметки и подсказка на время генерации скрыты.
    expect(find.textContaining('имена подставлены без склонения'), findsNothing);
    expect(find.textContaining('найм двух', findRichText: true), findsNothing);
  });

  for (final (size, mode) in [(const Size(1280, 800), ThemeMode.light), (const Size(760, 520), ThemeMode.dark)]) {
    macTest(
      'модель для заметок: щелчок по ней внизу боковой панели открывает выбор — ${size.width.round()}, ${mode.name}',
      (tester) async {
        await pump(tester, const HomePage(), mode: mode, size: size);
        await tester.tap(_modelStatus);
        await tester.pumpAndSettle();
        expect(find.text('Заметки и чат'), findsOneWidget);
        expect(find.textContaining('Gemma 4 E2B', findRichText: true, skipOffstage: false), findsWidgets);
        expect(find.textContaining('Qwen', findRichText: true, skipOffstage: false), findsNothing);
        expect(
          find.ancestor(of: find.textContaining('Скачать · ', skipOffstage: false), matching: find.byType(PushButton)),
          findsOneWidget,
        );
        expect(find.widgetWithText(PushButton, 'Докачать', skipOffstage: false), findsOneWidget);
        // «Удалить» — не кнопка с текстом, а красная корзина.
        expect(find.text('Удалить'), findsNothing);
        final trash = find.byWidgetPredicate(
          (w) => w is MacosIconButton && w.semanticLabel == 'Удалить модель',
          skipOffstage: false,
        );
        expect(trash, findsOneWidget);
        expect(
          find.byWidgetPredicate((w) => w is MacosTooltip && w.message == 'Удалить модель', skipOffstage: false),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
        // Настройки — раздел окна: уходят, когда выбирают другой раздел.
        await tester.tap(_nav('Встречи'));
        await tester.pumpAndSettle();
        expect(find.text('Заметки и чат'), findsNothing);
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      },
    );
  }

  macTest('«Скопировать заметки» — значок у строки «Заметки · …», только когда заметки готовы', (tester) async {
    var copied = 0;
    final actions = MeetingActions(
      rename: (_) async {},
      renameSpeaker: (_, _) async {},
      export: () {},
      copyNotes: () => copied++,
      delete: () {},
    );
    final copyIcon = find.byWidgetPredicate((w) => w is MacosIconButton && w.semanticLabel == 'Скопировать заметки');
    // Заметок нет (только расшифровка) — кнопки нет.
    await pump(
      tester,
      MacosWindow(
        child: MeetingView(meeting: withHint, actions: actions),
      ),
      mode: ThemeMode.light,
      size: const Size(760, 520),
    );
    await settle(tester, until: _participants);
    expect(copyIcon, findsNothing);
    // Заметки есть — кнопка есть; пока они пишутся заново — нет.
    await pump(
      tester,
      MacosWindow(
        child: MeetingView(meeting: meeting, actions: actions),
      ),
      mode: ThemeMode.light,
      size: const Size(760, 520),
    );
    await settle(tester, until: _participants);
    expect(copyIcon, findsOneWidget);
    await tester.tap(copyIcon);
    expect(copied, 1);
    await pump(
      tester,
      MacosWindow(
        child: MeetingView(meeting: meeting, actions: actions, notesProgress: const NotesProgress('Пишу выжимку…')),
      ),
      mode: ThemeMode.light,
      size: const Size(760, 520),
    );
    await tester.pump();
    expect(copyIcon, findsNothing);
    expect(tester.takeException(), isNull);
  });

  macTest('«Скопировать расшифровку»: кнопка у заголовка расшифровки и пункт меню', (tester) async {
    var copied = 0;
    MeetingActions actionsWith(VoidCallback? copyTranscript) => MeetingActions(
      rename: (_) async {},
      renameSpeaker: (_, _) async {},
      export: () {},
      copyNotes: () {},
      copyTranscript: copyTranscript,
      delete: () {},
    );
    final copyButton = find.byWidgetPredicate(
      (w) => w is MacosIconButton && w.semanticLabel == 'Скопировать расшифровку',
    );
    await pump(
      tester,
      MacosWindow(
        child: MeetingView(meeting: withHint, actions: actionsWith(() => copied++)),
      ),
      mode: ThemeMode.light,
      size: const Size(1280, 800),
    );
    await settle(tester, until: find.byType(TranscriptLines));
    expect(copyButton, findsOneWidget);
    // Иконка — сразу после «Расшифровка», а не у правого края.
    final title = tester.getRect(find.text('Расшифровка'));
    final icon = tester.getRect(copyButton);
    expect(icon.left - title.right, inInclusiveRange(0, 16));
    await tester.tap(copyButton);
    await tester.pump();
    expect(copied, 1);
    // Расшифровка — панелью справа, видна сразу.
    expect(find.textContaining('Слушай, Кость', findRichText: true), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Без действия — без кнопки.
    await pump(
      tester,
      MacosWindow(
        child: MeetingView(meeting: withHint, actions: actionsWith(null)),
      ),
      mode: ThemeMode.light,
      size: const Size(1280, 800),
    );
    await settle(tester, until: find.byType(TranscriptLines));
    expect(copyButton, findsNothing);
  });

  macTest('меню «Встреча»: «Скопировать расшифровку» — ⌥⌘C', (tester) async {
    await pump(tester, const HomePage(), mode: ThemeMode.light, size: const Size(1280, 800));
    await settle(tester, until: find.text('Встреча с подсказкой'));
    final item = tester
        .widget<PlatformMenuBar>(find.byType(PlatformMenuBar))
        .menus
        .whereType<PlatformMenu>()
        .expand((menu) => menu.menus)
        .whereType<PlatformMenuItemGroup>()
        .expand((group) => group.members)
        .whereType<PlatformMenuItem>()
        .firstWhere((item) => item.label == 'Скопировать расшифровку');
    final shortcut = item.shortcut! as SingleActivator;
    expect(
      (shortcut.trigger, shortcut.meta, shortcut.alt, shortcut.shift),
      (LogicalKeyboardKey.keyC, true, true, false),
    );
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  macTest('просмотр встречи: другой шаблон в строке над заметками — пересоздать им', (tester) async {
    final chosen = <String>[];
    await pump(
      tester,
      MacosWindow(
        child: MeetingView(
          meeting: meeting,
          actions: MeetingActions(
            rename: (_) async {},
            renameSpeaker: (_, _) async {},
            chooseTemplate: (t) => chosen.add(t.name),
            export: () {},
            copyNotes: () {},
            delete: () {},
          ),
        ),
      ),
      mode: ThemeMode.light,
      size: const Size(1280, 800),
    );
    await tester.tap(find.text('Рабочая встреча'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ретро').last);
    await tester.pumpAndSettle();
    expect(chosen, ['Ретро']);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  macTest('шаблон встречи: предупреждение о новых заметках, «Изменить шаблоны…» открывает шаблон встречи', (
    tester,
  ) async {
    final edited = <String>[];
    final chosen = <String>[];
    // У встречи уже есть заметки — меню предупреждает, что другой шаблон напишет их заново.
    await pump(
      tester,
      MacosWindow(
        child: MeetingView(
          meeting: meeting,
          actions: MeetingActions(
            rename: (_) async {},
            renameSpeaker: (_, _) async {},
            chooseTemplate: (t) => chosen.add(t.name),
            editTemplates: edited.add,
            export: () {},
            copyNotes: () {},
            delete: () {},
          ),
        ),
      ),
      mode: ThemeMode.light,
      size: const Size(1280, 800),
    );
    await settle(tester, until: find.byType(NoteTemplatePicker));
    await tester.tap(find.text('Рабочая встреча'));
    await tester.pumpAndSettle();
    expect(find.text(NoteTemplatePicker.rewriteHint), findsOneWidget);
    await tester.tap(find.text('Изменить шаблоны…'));
    await tester.pumpAndSettle();
    expect(edited, [noteTemplates.defaultTemplate.id]);
    expect(chosen, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));

    // Настройки на шаблоне встречи.
    await tester.pumpWidget(const SizedBox());
    final retro = noteTemplates.all.firstWhere((t) => t.name == 'Ретро');
    await pump(
      tester,
      MacosWindow(
        child: SettingsPage(
          exportAll: () async => 0,
          tab: SettingsTab.templates,
          templateRequest: (n: 1, id: retro.id),
        ),
      ),
      mode: ThemeMode.light,
      size: const Size(1280, 800),
    );
    await tester.pumpAndSettle();
    expect(find.text('Ретро'), findsNWidgets(2)); // в списке и заголовком справа
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  macTest('настройки: «Основные» — ваше имя сохраняется по мере ввода', (tester) async {
    addTearDown(() => userName.set(''));
    await pump(
      tester,
      MacosWindow(
        child: SettingsPage(exportAll: () async => 0, tab: SettingsTab.general),
      ),
      mode: ThemeMode.light,
      size: const Size(760, 520),
    );
    expect(find.text('Ваше имя'), findsOneWidget);
    await tester.enterText(find.byType(MacosTextField), '  Анна ');
    await tester.pump();
    expect(userName.name, 'Анна');
    await tester.enterText(find.byType(MacosTextField), '');
    await tester.pump();
    expect(userName.name, isNull);
    expect(tester.takeException(), isNull);
  });

  for (final (size, mode) in const [(Size(760, 520), ThemeMode.light), (Size(1280, 800), ThemeMode.dark)]) {
    macTest('иконка в строке меню переключается до закрытия настроек, ${size.width}', (tester) async {
      menuBarSetting.set(false);
      addTearDown(() => menuBarSetting.set(false));
      await pump(
        tester,
        MacosWindow(
          child: SettingsPage(exportAll: () async => 0, tab: SettingsTab.general),
        ),
        mode: mode,
        size: size,
      );
      final toggle = find.byType(MacosSwitch);
      expect(find.text('Показывать Znaika в строке меню'), findsOneWidget);
      expect(tester.widget<MacosSwitch>(toggle).value, isFalse);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(menuBarSetting.enabled, isTrue);
      expect(tester.widget<MacosSwitch>(toggle).value, isTrue);
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(menuBarSetting.enabled, isFalse);
      expect(tester.widget<MacosSwitch>(toggle).value, isFalse);
      expect(tester.takeException(), isNull);
    });
  }

  macTest('ошибка сохранения иконки в строке меню оставляет переключатель выключенным до повторной попытки', (
    tester,
  ) async {
    menuBarSetting.set(false);
    addTearDown(() => menuBarSetting.set(false));
    await pump(
      tester,
      MacosWindow(
        child: SettingsPage(exportAll: () async => 0, tab: SettingsTab.general),
      ),
      mode: ThemeMode.light,
      size: const Size(760, 520),
    );
    final toggle = find.byType(MacosSwitch);
    final settings = File('${root.path}/settings.json');
    final backup = settings.existsSync() ? settings.renameSync('${settings.path}.bak') : null;
    final blocked = Directory(settings.path)..createSync();
    try {
      await tester.tap(toggle);
      await tester.pumpAndSettle();
      expect(menuBarSetting.enabled, isFalse);
      expect(tester.widget<MacosSwitch>(toggle).value, isFalse);
      expect(find.textContaining('Не удалось сохранить настройку'), findsOneWidget);
    } finally {
      blocked.deleteSync();
      backup?.renameSync(settings.path);
    }
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(menuBarSetting.enabled, isTrue);
    expect(find.textContaining('Не удалось сохранить настройку'), findsNothing);
  });

  macTest('настройки: срок хранения звука — сокращение, задевающее старые встречи, сначала спрашивает', (tester) async {
    addTearDown(() => audioRetention.set(AudioRetentionPeriod.forever));
    await pump(
      tester,
      MacosWindow(
        child: SettingsPage(exportAll: () async => 0, tab: SettingsTab.general),
      ),
      mode: ThemeMode.light,
      size: const Size(1040, 720),
    );
    expect(find.text('Запись звука встречи'), findsOneWidget);
    Future<void> choose(String label) async {
      await tester.tap(find.byType(MacosPopupButton<AudioRetentionPeriod>));
      await tester.pumpAndSettle();
      await tester.tap(find.text(label).last);
      await tester.pump();
    }

    // Год — старых встреч не задевает: без вопроса.
    await choose('Хранить год');
    await settle(tester);
    expect(audioRetention.period, AudioRetentionPeriod.year);
    expect(find.byType(MacosAlertDialog), findsNothing);

    // Месяц — встреча 60 дней назад: вопрос со счётом и размером; «Отменить» — срок прежний.
    await choose('Хранить месяц');
    await settle(tester, until: find.byType(MacosAlertDialog));
    await tester.pump(const Duration(seconds: 1)); // окно появилось целиком
    expect(find.text('Удалить звук 1 встречи старше месяца?'), findsOneWidget);
    expect(find.text('3,0 МБ уйдут в Корзину. Заметки и расшифровка останутся.'), findsOneWidget);
    await tester.tap(find.text('Отменить'));
    await tester.pumpAndSettle();
    expect(audioRetention.period, AudioRetentionPeriod.year);

    await choose('Хранить месяц');
    await settle(tester, until: find.byType(MacosAlertDialog));
    await tester.pump(const Duration(seconds: 1)); // окно появилось целиком
    await tester.tap(find.text('Удалить'));
    await tester.pumpAndSettle();
    expect(audioRetention.period, AudioRetentionPeriod.month);
    expect(tester.takeException(), isNull);
  });

  test('поиск по расшифровке: без регистра, ё = е, несколько в одной реплике, только текст реплики', () {
    const lines = ['[00:01] Ёжик: Ещё ёлка и ещё раз ёлка.', '[00:05] Я: Елка зелёная.', 'без времени'];
    expect(findInTranscript(lines, 'ЁЛКА'), [
      (line: 0, start: 4, end: 8),
      (line: 0, start: 19, end: 23),
      (line: 1, start: 0, end: 4),
    ]);
    expect(findInTranscript(lines, 'ежик'), isEmpty); // говорящий не ищется
    expect(findInTranscript(lines, '  '), isEmpty);
  });

  macTest(
    'поиск по расшифровке: лупа и ⌥⌘F, «1 из 2», Return и ⇧Return, Esc; из поиска по встречам — по основе слова',
    (tester) async {
      final finds = ValueNotifier<({String path, String query})?>(null);
      addTearDown(finds.dispose);
      final actions = MeetingActions(
        rename: (_) async {},
        renameSpeaker: (_, _) async {},
        export: () {},
        copyNotes: () {},
        delete: () {},
      );
      await pump(
        tester,
        MacosWindow(
          child: MeetingView(meeting: meeting, actions: actions, findRequests: finds),
        ),
        mode: ThemeMode.light,
        size: const Size(1280, 800),
      );
      await settle(tester, until: find.textContaining('подготовлю вакансии', findRichText: true));
      final field = find.byWidgetPredicate((w) => w is MacosTextField && w.placeholder == 'Найти в расшифровке');
      expect(field, findsNothing);

      await tester.tap(find.byWidgetPredicate((w) => w is MacosIconButton && w.semanticLabel == 'Найти в расшифровке'));
      await tester.pump();
      await tester.pump();
      expect(field, findsOneWidget);
      await tester.enterText(field, 'ПО');
      await tester.pump();
      expect(find.text('1 из 2'), findsOneWidget); // «по бюджету», «подготовлю»
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(find.text('2 из 2'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(find.text('1 из 2'), findsOneWidget); // по кругу
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(find.text('2 из 2'), findsOneWidget);
      await tester.enterText(field, 'абракадабра');
      await tester.pump();
      expect(find.text('Нет'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(field, findsNothing);
      expect(find.text('Расшифровка'), findsOneWidget);

      // Из «Поиска по встречам»: «пятница» в расшифровке нет, есть «пятницы» — ищется основа.
      finds.value = (path: meeting.dir.path, query: 'пятница');
      await tester.pump();
      await tester.pump();
      expect(finds.value, isNull);
      expect(tester.widget<MacosTextField>(field).controller!.text, 'пятни');
      expect(find.text('1 из 1'), findsOneWidget);
      // Не нашлось ничего — поиск не открывается.
      await tester.tap(find.byWidgetPredicate((w) => w is MacosIconButton && w.semanticLabel == 'Закрыть поиск'));
      await tester.pump();
      expect(field, findsNothing);
      finds.value = (path: meeting.dir.path, query: 'абракадабра');
      await tester.pump();
      expect(field, findsNothing);
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    },
  );

  macTest('пометки во встрече: список, «по вашей пометке» в заметках, правка подписи и времени, удаление', (
    tester,
  ) async {
    final actions = MeetingActions(
      rename: (_) async {},
      renameSpeaker: (_, _) async {},
      export: () {},
      copyNotes: () {},
      delete: () {},
    );
    List<Object?>? saved() =>
        (jsonDecode(File('${withMarks.dir.path}/meeting.json').readAsStringSync()) as Map)['marks'] as List<Object?>?;
    addTearDown(() => meetingStore.setMarks(withMarks.dir, [(at: const Duration(seconds: 12), text: 'Дата раскатки')]));
    await pump(
      tester,
      MacosWindow(
        child: MeetingView(meeting: withMarks, actions: actions),
      ),
      mode: ThemeMode.light,
      size: const Size(1280, 800),
    );
    await settle(tester, until: find.text('Ваши пометки'));
    expect(find.text('Дата раскатки'), findsOneWidget);
    // «по вашей пометке» — только у пункта рядом с пометкой; реплика пометки — со значком.
    expect(find.byType(MarkChip), findsOneWidget);
    expect(find.descendant(of: find.byType(TranscriptLines), matching: find.byType(MarkIcon)), findsOneWidget);
    // Без звука новую пометку не поставить.
    expect(tester.widget<PushButton>(find.widgetWithText(PushButton, 'Пометить момент · ⌃⌥M')).onPressed, isNull);

    await tester.tap(find.text('Дата раскатки'));
    await tester.pump();
    expect(find.text('Удалить пометку'), findsOneWidget);
    await tester.tap(find.text('+5 с'));
    await tester.pump();
    expect(saved(), [
      {'at': 17, 'text': 'Дата раскатки'},
    ]);
    await tester.enterText(
      find.byWidgetPredicate((w) => w is MacosTextField && w.placeholder == 'Подпись, если нужна'),
      'Дата раскатки на всех',
    );
    await tester.tap(find.text('Готово'));
    await tester.pump();
    expect(find.text('Удалить пометку'), findsNothing);
    expect(saved(), [
      {'at': 17, 'text': 'Дата раскатки на всех'},
    ]);

    // Правый щелчок по пометке — меню; «Изменить» открывает правку, в ней «Удалить пометку».
    List<String?>? labels;
    debugContextMenu = (_, entries) async {
      labels = [for (final e in entries) e?.label];
      return 0;
    };
    addTearDown(() => debugContextMenu = null);
    await tester.tap(find.text('Дата раскатки на всех'), buttons: kSecondaryMouseButton, kind: PointerDeviceKind.mouse);
    await tester.pump();
    await tester.pump();
    expect(labels, ['Изменить', 'Слушать с этого места', null, 'Удалить пометку']);
    expect(find.byType(RemoveMarkButton), findsOneWidget, reason: 'крестик у пометки в списке');
    await tester.tap(find.text('Удалить пометку'));
    await tester.pump();
    expect(find.text('Ваши пометки'), findsNothing);
    expect(saved(), isNull);
    expect(find.byType(MarkChip), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  macTest('встреча, звук которой убран по сроку: вместо плеера — пояснение', (tester) async {
    final actions = MeetingActions(
      rename: (_) async {},
      renameSpeaker: (_, _) async {},
      export: () {},
      copyNotes: () {},
      delete: () {},
    );
    await pump(
      tester,
      MacosWindow(
        child: MeetingView(meeting: withoutAudio, actions: actions),
      ),
      mode: ThemeMode.light,
      size: const Size(1280, 800),
    );
    await settle(tester, until: find.byKey(const ValueKey('audio-removed')));
    expect(find.text('Звук удалён: прошёл срок хранения. Заметки и расшифровка остались.'), findsOneWidget);
    expect(find.byType(WaveformSeekBar), findsNothing);
    expect(tester.takeException(), isNull);
  });

  macTest('настройки: «Запись» — разрешение на микрофон и звук собеседников', (tester) async {
    addTearDown(() => debugMicrophoneAccess = microphoneAccess);
    for (final (access, shown) in [
      (MicrophoneAccess.granted, 'Разрешён'),
      (MicrophoneAccess.denied, 'Не разрешён'),
      (MicrophoneAccess.notDetermined, 'macOS спросит при первой записи'),
    ]) {
      debugMicrophoneAccess = () async => access;
      await pump(
        tester,
        MacosWindow(
          child: SettingsPage(exportAll: () async => 0, tab: SettingsTab.recording),
        ),
        mode: ThemeMode.light,
        size: const Size(760, 520),
      );
      await tester.pump();
      expect(find.text(shown), findsOneWidget);
      // Звук собеседников macOS не показывает — только переход в настройки; у запрещённого микрофона — тоже.
      expect(
        find.widgetWithText(PushButton, 'Открыть настройки macOS…'),
        findsNWidgets(access == MicrophoneAccess.denied ? 2 : 1),
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    }
  });

  macTest('настройки: шаблоны заметок — правка и сброс встроенного, свой шаблон', (tester) async {
    addTearDown(() {
      for (final t in noteTemplates.all) {
        t.builtin ? noteTemplates.reset(t) : noteTemplates.delete(t);
      }
    });
    Finder field(String text) => find.byWidgetPredicate((w) => w is MacosTextField && w.controller?.text == text);
    Finder button(String label) => find.widgetWithText(PushButton, label);
    final emptyTitle = find.byWidgetPredicate(
      (w) => w is MacosTextField && (w.placeholder ?? '').startsWith('Название раздела') && w.controller?.text == '',
    );
    await pump(
      tester,
      MacosWindow(
        child: SettingsPage(exportAll: () async => 0, tab: SettingsTab.templates),
      ),
      mode: ThemeMode.light,
      size: const Size(1280, 800),
    );
    expect(find.text('Шаблон по умолчанию'), findsOneWidget);
    expect(button('Вернуть стандартное'), findsNothing);

    // Правка встроенного сохраняется сразу; «Вернуть стандартное» — с подтверждением.
    await tester.enterText(field('Кратко'), 'Итог встречи');
    await tester.pumpAndSettle();
    expect(noteTemplates.defaultTemplate.sections.first.title, 'Итог встречи');
    await tester.tap(button('Вернуть стандартное'));
    await tester.pumpAndSettle();
    expect(find.text('Вернуть шаблон к исходному виду?'), findsOneWidget);
    expect(find.text('Ваши изменения будут удалены.'), findsOneWidget);
    await tester.tap(button('Сбросить'));
    await tester.pumpAndSettle();
    expect(field('Кратко'), findsOneWidget);
    expect(noteTemplates.isChanged(workMeetingTemplate), isFalse);
    expect(button('Вернуть стандартное'), findsNothing);

    // Новый шаблон — пустой: выбрать нельзя, пока нет разделов.
    await tester.tap(button('Новый шаблон'));
    await tester.pumpAndSettle();
    expect(find.text('Добавьте хотя бы один раздел'), findsOneWidget);
    expect(tester.widget<PushButton>(button('Использовать по умолчанию')).onPressed, isNull);
    await tester.tap(button('Добавить раздел'));
    await tester.pumpAndSettle();
    await tester.enterText(emptyTitle, 'Цели');
    await tester.pumpAndSettle();
    expect(find.text('Добавьте хотя бы один раздел'), findsNothing);
    await tester.tap(button('Добавить раздел'));
    await tester.pumpAndSettle();
    await tester.enterText(emptyTitle, 'цели');
    await tester.pumpAndSettle();
    expect(find.text('Такой раздел уже есть'), findsOneWidget);
    final mine = noteTemplates.all.last;
    expect(mine.name, 'Новый шаблон');
    expect(mine.usedSections.map((s) => s.title), ['Цели']);

    await tester.tap(button('Использовать по умолчанию'));
    await tester.pumpAndSettle();
    expect(noteTemplates.defaultTemplate.id, mine.id);
    await tester.tap(button('Удалить'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Шаблон по умолчанию станет «Рабочая встреча»'), findsOneWidget);
    // Красная: у PushButton цвет — акцентный цвет темы.
    expect(MacosTheme.of(tester.element(button('Удалить').last)).accentColor, AccentColor.red);
    await tester.tap(button('Удалить').last);
    await tester.pumpAndSettle();
    expect(noteTemplates.all.where((t) => !t.builtin), isEmpty);
    expect(noteTemplates.defaultTemplate.id, 'work');
    expect(tester.takeException(), isNull);
  });

  macTest('настройки: автоэкспорт — переключатель с выбором папки, «Выгрузить все встречи», выключение', (
    tester,
  ) async {
    final chosen = '${root.path}/Экспорт';
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('znaika/files'), (call) async {
      return call.method == 'chooseFolder' ? chosen : null;
    });
    addTearDown(() => autoExport.setFolder(null));
    var exported = 0;
    await pump(
      tester,
      MacosWindow(
        child: SettingsPage(exportAll: () async => ++exported, tab: SettingsTab.export),
      ),
      mode: ThemeMode.light,
      size: const Size(760, 520),
    );
    expect(find.text('Сохранять встречи в Markdown'), findsOneWidget);
    expect(find.textContaining('автоэкспорт выключен'), findsOneWidget);
    expect(find.text('Выгрузить все встречи'), findsNothing);

    // Включить — значит выбрать папку.
    await tester.tap(find.byType(MacosSwitch));
    await tester.pumpAndSettle();
    expect(autoExport.folder?.path, chosen);
    expect(tester.widget<MacosSwitch>(find.byType(MacosSwitch)).value, isTrue);
    expect(
      find.text('~${chosen.substring(Platform.environment['HOME']!.length)}'),
      chosen.startsWith(Platform.environment['HOME']!) ? findsOneWidget : findsNothing,
    );
    expect(find.widgetWithText(PushButton, 'Выбрать…'), findsOneWidget);

    // Шаблон имени файла: сохраняется по мере ввода, пример под полем, «Вернуть стандартное».
    addTearDown(() => autoExport.setTemplate(''));
    await tester.enterText(find.byType(MacosTextField), '{год}/{название}');
    await tester.pump();
    expect(autoExport.template, '{год}/{название}');
    expect(find.textContaining('Например: ${DateTime.now().year}/Планёрка.md'), findsOneWidget);
    await tester.ensureVisible(find.widgetWithText(PushButton, 'Вернуть стандартное имя'));
    await tester.tap(find.widgetWithText(PushButton, 'Вернуть стандартное имя'));
    await tester.pump();
    expect(autoExport.template, '{дата} {название}');
    expect(find.widgetWithText(PushButton, 'Вернуть стандартное имя'), findsNothing);

    await tester.ensureVisible(find.widgetWithText(PushButton, 'Выгрузить все встречи'));
    await tester.tap(find.widgetWithText(PushButton, 'Выгрузить все встречи'));
    await tester.pumpAndSettle();
    expect(exported, 1);
    expect(find.text('Выгружено встреч: 1'), findsOneWidget);

    await tester.ensureVisible(find.byType(MacosSwitch));
    await tester.tap(find.byType(MacosSwitch));
    await tester.pumpAndSettle();
    expect(autoExport.folder, isNull);
    expect(find.textContaining('автоэкспорт выключен'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  macTest('шаблон над заметками: пересоздание не удалось — выбор шаблона откатывается', (tester) async {
    await pump(tester, const HomePage(), mode: ThemeMode.light, size: const Size(1280, 800));
    await settle(tester, until: find.text('Встреча с подсказкой'));
    await tester.tap(find.text('Встреча с подсказкой'));
    await settle(tester, until: find.byType(NoteTemplatePicker));
    await tester.tap(find.text('Рабочая встреча'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ретро').last);
    // Модель в тестах не скачана — пересоздание заканчивается ошибкой во встрече, не окном.
    await settle(tester, until: find.textContaining('Не удалось написать заметки'));
    expect(find.textContaining('Не удалось написать заметки'), findsOneWidget);
    expect(find.widgetWithText(PushButton, 'Попробовать снова'), findsOneWidget);
    expect(find.byType(MacosAlertDialog), findsNothing);
    expect(await tester.runAsync(() => Meeting.noteTemplateIdOf(withHint.dir)), isNull);
    await settle(tester, until: find.text('Рабочая встреча'));
    expect(find.text('Рабочая встреча'), findsOneWidget);
    expect(find.text('Ретро'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  macTest('панели окна: у каждой два вида — развёрнута или свёрнута, без промежуточной ширины; вид запоминается', (
    tester,
  ) async {
    addTearDown(() {
      panelLayout
        ..setSidebarRail(false)
        ..setTranscriptClosed(false)
        ..save();
    });
    await pump(tester, const HomePage(), mode: ThemeMode.light, size: const Size(1440, 900));
    await settle(tester, until: find.text('Встреча с подсказкой'));
    await tester.tap(find.text('Встреча с подсказкой').first);
    await settle(tester, until: find.byType(TranscriptLines));
    Finder handle(String label) => find.byWidgetPredicate((w) => w is ResizeHandle && w.semanticLabel == label);
    double width(Finder f) => tester.getSize(f).width;
    final sidebar = find.byType(SectionSidebar);
    final transcript = find.byType(TranscriptPanel);

    // Боковая панель: шире не тянется; немного уже — остаётся как была; сильно уже — полоса иконок.
    expect(width(sidebar), PanelLayout.sidebarWidth);
    await tester.drag(handle('Ширина боковой панели'), const Offset(150, 0));
    await tester.pump();
    expect(width(sidebar), PanelLayout.sidebarWidth);
    await tester.drag(handle('Ширина боковой панели'), const Offset(-40, 0));
    await tester.pump();
    expect(width(sidebar), PanelLayout.sidebarWidth);
    await tester.drag(handle('Ширина боковой панели'), const Offset(-200, 0));
    await tester.pump();
    expect(panelLayout.sidebarRail, isTrue);
    expect(width(sidebar), PanelLayout.railWidth);
    expect(find.text('Спросить'), findsNothing);
    await tester.drag(handle('Ширина боковой панели'), const Offset(120, 0));
    await tester.pump();
    expect(panelLayout.sidebarRail, isFalse);
    expect(width(sidebar), PanelLayout.sidebarWidth);
    expect(find.text('Спросить'), findsOneWidget);

    // Колонка списка — постоянной ширины, ручки у неё нет.
    expect(handle('Ширина списка'), findsNothing);
    expect(width(_searchField), lessThan(PanelLayout.listWidth));

    // Расшифровка: немного уже или шире — та же ширина; за левый край далеко вправо — полоска;
    // щелчок по полоске — обратно той же ширины.
    expect(width(transcript), PanelLayout.transcriptWidth);
    await tester.drag(handle('Ширина расшифровки'), const Offset(-150, 0));
    await tester.pump();
    expect(width(transcript), PanelLayout.transcriptWidth);
    await tester.drag(handle('Ширина расшифровки'), const Offset(60, 0));
    await tester.pump();
    expect(width(transcript), PanelLayout.transcriptWidth);
    await tester.drag(handle('Ширина расшифровки'), const Offset(300, 0));
    await tester.pump();
    expect(panelLayout.transcriptClosed, isTrue);
    expect(width(transcript), PanelLayout.stripWidth);
    expect(find.byType(TranscriptLines), findsNothing);
    await tester.tap(_transcriptStrip);
    await tester.pump();
    expect(find.byType(TranscriptLines), findsOneWidget);
    expect(width(transcript), PanelLayout.transcriptWidth);

    // Запомнилось в settings.json.
    final saved = jsonDecode(File('${appSupportDir.path}/settings.json').readAsStringSync()) as Map;
    expect((saved['panels'] as Map)['transcriptClosed'], isFalse);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));

    // В узком окне растянутая колонка списка уступает место основной области.
    await pump(tester, const HomePage(), mode: ThemeMode.light, size: const Size(760, 520));
    final list = tester.getRect(_searchField);
    expect(760 - list.right, greaterThanOrEqualTo(PanelLayout.mainMin));
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  macTest('меню приложения: «Настройки…» — ⌘,', (tester) async {
    final settingsSheet = find.byType(SettingsPage);
    await pump(tester, const HomePage(), mode: ThemeMode.light, size: const Size(1280, 800));
    await settle(tester, until: find.text('Встреча с подсказкой'));
    final item = tester
        .widget<PlatformMenuBar>(find.byType(PlatformMenuBar))
        .menus
        .whereType<PlatformMenu>()
        .expand((menu) => menu.menus)
        .whereType<PlatformMenuItemGroup>()
        .expand((group) => group.members)
        .whereType<PlatformMenuItem>()
        .firstWhere((item) => item.label == 'Настройки…');
    final shortcut = item.shortcut! as SingleActivator;
    expect((shortcut.trigger, shortcut.meta), (LogicalKeyboardKey.comma, true));
    // Автоэкспорт включён: «Выгрузить все встречи» кладёт Markdown каждой встречи, с эмодзи.
    final folder = Directory('${root.path}/Экспорт-все');
    autoExport.setFolder(folder);
    addTearDown(() => autoExport.setFolder(null));
    item.onSelected!();
    await tester.pumpAndSettle();
    expect(settingsSheet, findsOneWidget);
    await tester.tap(find.text('Экспорт'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(PushButton, 'Выгрузить все встречи'));
    // Пока идёт выгрузка, крутится индикатор — ждём итог, давая файлам записаться по-настоящему
    // (каждому шагу ввода-вывода в тесте нужен свой цикл, встреч несколько).
    for (var i = 0; i < 200 && find.textContaining('Выгружено встреч').evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.textContaining('Выгружено встреч'), findsOneWidget);
    final files = folder.listSync().whereType<File>().where((f) => f.path.endsWith('.md')).toList();
    expect(files.length, greaterThanOrEqualTo(2));
    final hint = files.firstWhere((f) => f.path.contains('Встреча с подсказкой'));
    expect(hint.readAsStringSync(), contains('🐻: Слушай, Кость'));
    await tester.tap(_nav('Встречи'));
    await tester.pumpAndSettle();
    expect(settingsSheet, findsNothing);

    // ⌘, открывает последнюю вкладку — «Экспорт»; щелчок по модели внизу боковой панели — «Модели».
    item.onSelected!();
    await tester.pumpAndSettle();
    expect(find.text('Сохранять встречи в Markdown'), findsOneWidget);
    await tester.tap(_nav('Встречи'));
    await tester.pumpAndSettle();
    await tester.tap(_modelStatus);
    await tester.pumpAndSettle();
    expect(settingsSheet, findsOneWidget);
    expect(find.text('Заметки и чат'), findsOneWidget);
    expect(find.text('Сохранять встречи в Markdown'), findsNothing);
    await tester.tap(_nav('Встречи'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  macTest('подсказка имени — в окне «Как зовут»: первым вариантом с объяснением', (tester) async {
    final named = <(String, String)>[];
    final actions = MeetingActions(
      rename: (_) async {},
      renameSpeaker: (from, to) async => named.add((from, to)),
      export: () {},
      copyNotes: () {},
      delete: () {},
    );
    await pump(
      tester,
      MacosWindow(
        child: MeetingView(meeting: withHint, actions: actions),
      ),
      mode: ThemeMode.light,
      size: const Size(760, 520),
    );
    await settle(tester, until: _participants);
    // В участниках — догадка с вопросом, объяснение — в окне имени.
    await tester.tap(find.widgetWithText(TagChip, '${displaySpeaker('Собеседник 1')} Костя?'));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Голос из 00:03: «Да, возьму.»'), findsOneWidget);
    expect(find.text('Похоже, это Костя: в 00:00 к нему обратились по имени, и ответил этот голос.'), findsOneWidget);
    // Щелчок по варианту вписывает имя в поле — и вариант пропадает.
    await tester.tap(find.text('Костя'));
    await tester.pump();
    expect(find.textContaining('Похоже, это Костя'), findsNothing);
    await tester.tap(find.text('Сохранить'));
    await tester.pump(const Duration(seconds: 1));
    expect(named, [('Собеседник 1', 'Костя')]);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  macTest('экран загрузки: модель для заметок выбирается в списке строкой с кружком', (tester) async {
    summaryModelChoice.recommend(gemmaE4b);
    await pump(
      tester,
      SetupPage(models: modelManager, onContinue: () {}),
      mode: ThemeMode.light,
      size: const Size(1280, 800),
    );
    // Все модели видны сразу, у каждой — чем отличается.
    for (final m in summaryModels) {
      expect(find.text(m.note), findsOneWidget);
    }
    bool chosen(SummaryModel m) =>
        tester
            .widget<MacosRadioButton<String>>(
              find.byWidgetPredicate((w) => w is MacosRadioButton && w.semanticLabel == m.name),
            )
            .value ==
        tester
            .widget<MacosRadioButton<String>>(
              find.byWidgetPredicate((w) => w is MacosRadioButton && w.semanticLabel == m.name),
            )
            .groupValue;
    expect(chosen(gemmaE4b), isTrue);
    expect(tester.takeException(), isNull);
    // Щелчок по строке, не только по кружку.
    await tester.tap(find.text(gemmaE2b.note));
    await tester.pumpAndSettle();
    expect(summaryModelChoice.chosen, gemmaE2b);
    expect(chosen(gemmaE2b), isTrue);
    expect(chosen(gemmaE4b), isFalse);
    summaryModelChoice.select(gemmaE4b);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  for (final mode in [ThemeMode.light, ThemeMode.dark]) {
    macTest('кнопка паузы: полоски, на паузе — «продолжить» — ${mode.name}', (tester) async {
      var taps = 0;
      for (final paused in [false, true]) {
        await pump(
          tester,
          Center(
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                RecordButton(recording: true, onPressed: () {}),
                PauseButton(paused: paused, onPressed: () => taps++),
              ],
            ),
          ),
          mode: mode,
          size: const Size(400, 200),
        );
        await tester.tap(find.byType(PauseButton));
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull);
      }
      expect(taps, 2);
    });
  }

  macTest('чаты: список в «Спросить», открыть старый чат, его источник и удалить чат', (tester) async {
    final store = ChatStore(Directory('${root.path}/chats-list'));
    final folder = meeting.dir.path.split('/').last;
    late SavedChat older;
    await tester.runAsync(() async {
      older = store.create(DateTime.now().subtract(const Duration(days: 1)))
        ..turns.add(
          SavedTurn(
            question: 'Сколько урезали на рекламу?',
            answer: 'Рекламу урезали на 20% [1].',
            model: localChatModel,
            sources: [SavedSource(folder: folder, title: meeting.title, startedAt: meeting.startedAt, fragments: 2)],
          ),
        )
        ..turns.add(
          const SavedTurn(question: 'А кто готовит вакансии?', answer: 'Вы, до пятницы.', model: localChatModel),
        );
      await store.save(older);
      final gone = store.create(DateTime.now())
        ..turns.add(
          SavedTurn(
            question: 'Что было на удалённой встрече?',
            answer: 'Обсудили сроки [1].',
            model: localChatModel,
            sources: [
              SavedSource(folder: '2020-01-01T10-00-00', title: 'Удалённая встреча', startedAt: DateTime(2020)),
            ],
          ),
        );
      await store.save(gone);
    });
    final previous = chatStore;
    chatStore = store;
    addTearDown(() => chatStore = previous);

    await pump(tester, const HomePage(), mode: ThemeMode.light, size: const Size(1280, 800));
    await settle(tester, until: find.text(meeting.title));
    await tester.pump(const Duration(seconds: 5));
    await tester.tap(_nav('Спросить'));
    await settle(tester, until: find.text('Чаты'));
    // Свежие первыми: «2 вопроса · вчера, …» — ниже сегодняшнего.
    expect(find.text('Чаты'), findsOneWidget);
    expect(find.text('Чаты хранятся только на этом Mac.'), findsOneWidget);
    // Открыт новый чат — он первой строкой списка, пока не сохранится.
    expect(find.text('Ещё без вопросов'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Новый чат').last).dy,
      lessThan(tester.getTopLeft(find.text('Что было на удалённой встрече?')).dy),
    );
    expect(find.textContaining('2 вопроса · вчера,'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('Что было на удалённой встрече?')).dy,
      lessThan(tester.getTopLeft(find.text('Сколько урезали на рекламу?')).dy),
    );
    // Открыт новый чат; щелчок по строке — переписка и заголовок.
    expect(find.text('Спросите о своих встречах'), findsNothing, reason: 'модель не скачана — объяснение');
    await tester.tap(find.text('Сколько урезали на рекламу?'));
    await settle(tester);
    expect(find.text('Сколько урезали на рекламу?'), findsNWidgets(3), reason: 'строка, заголовок и пузырь');
    expect(find.text('Вы, до пятницы.', findRichText: true), findsOneWidget);
    expect(find.textContaining('2 фрагмента'), findsOneWidget);

    // Источник — встреча: открывается.
    await tester.tap(find.byType(ChatSourceCard));
    await settle(tester, until: find.byType(MeetingView));
    expect(find.byType(MeetingView), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));

    // Возврат в «Спросить» — тот же чат. Источник удалённой встречи — объяснение, а не пустой экран.
    await tester.tap(_nav('Спросить'));
    await settle(tester);
    expect(find.text('Вы, до пятницы.', findRichText: true), findsOneWidget);
    await tester.tap(find.text('Что было на удалённой встрече?'));
    await settle(tester);
    await tester.tap(find.byType(ChatSourceCard));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Встречи «Удалённая встреча» больше нет'), findsOneWidget);
    await tester.tap(find.text('OK'));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));

    // «Удалить чат…» — с подтверждением; файл — в Корзину, открыт новый чат.
    await tester.tap(find.text('Сколько урезали на рекламу?'));
    await settle(tester);
    await _chooseInMeetingMenu(tester, 'Удалить чат…');
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Удалить чат «Сколько урезали на рекламу?»?'), findsOneWidget);
    await tester.tap(find.text('Удалить'));
    await settle(tester);
    expect(File('${store.dir.path}/${older.id}.json').existsSync(), isFalse, reason: 'файл ушёл «в Корзину»');
    expect(find.text('Сколько урезали на рекламу?'), findsNothing);
    expect(store.chats.single.title, 'Что было на удалённой встрече?');
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  macTest('«Пересоздать заметки» из меню ⋯ сначала спрашивает: прежние заметки пропадут', (tester) async {
    await pump(tester, const HomePage(), mode: ThemeMode.light, size: const Size(1280, 800));
    await settle(tester, until: find.text(meeting.title));
    // Первая встреча открыта сразу; щелчок по строке списка — на случай, если нет.
    await tester.tap(find.text(meeting.title).first);
    // Пункт активен, когда расшифровка прочитана с диска.
    await settle(tester, until: find.text('Расшифровка'));
    await _chooseInMeetingMenu(tester, 'Пересоздать заметки');
    // Есть ли заметки — читается с диска.
    await settle(tester, until: find.text('Пересоздать заметки?'));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Пересоздать заметки?'), findsOneWidget);
    expect(find.textContaining('нынешние пропадут'), findsOneWidget);
    await tester.tap(find.text('Отменить'));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Пересоздать заметки?'), findsNothing);
    // Отменили — заметки не пишутся.
    expect(find.textContaining('пишет заметки', findRichText: true), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  macTest('удаление: диалог подтверждения, «Отменить» и «Удалить»', (tester) async {
    final dir = toDelete;
    await pump(tester, const HomePage(), mode: ThemeMode.light, size: const Size(1280, 800));
    await settle(tester, until: find.text('Встреча на удаление'));
    await tester.tap(find.text('Встреча на удаление'));
    await tester.pump(const Duration(milliseconds: 300));
    Future<void> pressDelete() async {
      await _chooseInMeetingMenu(tester, 'Удалить встречу…');
      // Анимация появления диалога macos_ui: до её конца кнопки не на своих местах.
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
    }

    await pressDelete();
    expect(find.text('Удалить встречу «Встреча на удаление»?'), findsOneWidget);
    // Своих задач у встречи нет — о «Моих задачах» окно молчит.
    expect(find.textContaining('«Моих задач»'), findsNothing);
    await tester.tap(find.text('Отменить'));
    // Анимация закрытия диалога macos_ui.
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Удалить встречу «Встреча на удаление»?'), findsNothing);
    expect(dir.existsSync(), isTrue);

    await pressDelete();
    await tester.tap(find.text('Удалить'));
    await settle(tester);
    expect(dir.existsSync(), isFalse, reason: 'папка ушла «в Корзину»');
    expect(find.text('Встреча на удаление'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  macTest('расшифровка: щелчок по собеседнику — его метка, «Я» и черновик не нажимаются', (tester) async {
    final tapped = <String>[];
    await pump(
      tester,
      MacosWindow(
        child: ListView(
          children: [
            TranscriptLines(
              const ['[00:01] Собеседник 1: Начнём с бюджета.', '[00:05] Я: Давайте.', '[00:07] Анна: Согласна.'],
              pending: const ['[00:09] Собеседники: Тогда я'],
              onSpeakerTap: tapped.add,
            ),
          ],
        ),
      ),
      mode: ThemeMode.light,
      size: const Size(760, 520),
    );
    await tester.tapOnText(find.textRange.ofSubstring('🦊'));
    await tester.tapOnText(find.textRange.ofSubstring('Анна'));
    await tester.tapOnText(find.textRange.ofSubstring('Я'));
    await tester.tapOnText(find.textRange.ofSubstring('Собеседники'));
    expect(tapped, ['Собеседник 1', 'Анна']);
    expect(tester.takeException(), isNull);
  });

  macTest('во время записи «Пометить момент» ставит пометку на текущее время, ↩ сохраняет подпись', (tester) async {
    debugRecorderDemo = (
      elapsed: const Duration(minutes: 3),
      micDevice: 'Встроенный микрофон',
      lines: const [
        Utterance(1, 3, 'Собеседник 1', 'Начнём с бюджета.'),
        Utterance(170, 175, 'Я', 'Давайте по срокам.'),
      ],
      partial: null,
      levels: const CaptureLevels(),
      marks: const [(at: Duration(seconds: 2), text: 'Бюджет')],
    );
    addTearDown(() => debugRecorderDemo = null);
    final controller = _recorder();
    addTearDown(controller.dispose);
    await pump(
      tester,
      MacosWindow(child: RecorderPage(controller: controller)),
      mode: ThemeMode.light,
      size: const Size(1280, 800),
    );
    await tester.pump();
    expect(find.text('Пометки'), findsOneWidget);
    expect(find.text('Бюджет'), findsOneWidget);
    // Реплика пометки — со значком и словом «пометка».
    expect(find.descendant(of: find.byType(TranscriptLines), matching: find.byType(MarkIcon)), findsOneWidget);

    // ⌃⌥M из строки меню — то же, что кнопка.
    controller.addMark();
    await tester.pump();
    await tester.pump();
    expect(find.text('03:00 · новая'), findsOneWidget);
    expect(find.text('↩ — сохранить подпись'), findsOneWidget);
    await tester.enterText(
      find.byWidgetPredicate((w) => w is MacosTextField && w.placeholder == 'Подпишите, если нужно…'),
      'Сроки',
    );
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(find.text('Сроки'), findsOneWidget);
    expect(find.text('03:00 · новая'), findsNothing);
    expect(find.descendant(of: find.byType(TranscriptLines), matching: find.byType(MarkIcon)), findsNWidgets(2));

    // Щелчок по пометке — правка подписи (уже без «новая»).
    await tester.tap(find.text('Сроки'));
    await tester.pump();
    await tester.pump();
    expect(find.descendant(of: find.byType(RecordingMarksPanel), matching: find.text('03:00')), findsOneWidget);
    expect(find.text('03:00 · новая'), findsNothing);
    await tester.enterText(
      find.byWidgetPredicate((w) => w is MacosTextField && w.placeholder == 'Подпишите, если нужно…'),
      'Сроки запуска',
    );
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(find.text('Сроки запуска'), findsOneWidget);

    // Крестик удаляет пометку.
    await tester.tap(
      find.descendant(
        of: find.ancestor(of: find.text('Бюджет'), matching: find.byType(ContextMenuRegion)),
        matching: find.byType(RemoveMarkButton),
      ),
    );
    await tester.pump();
    expect(find.text('Бюджет'), findsNothing);
    expect(find.text('Сроки запуска'), findsOneWidget);

    // Правый щелчок — меню; «Удалить пометку» убирает и вторую.
    List<String?>? labels;
    debugContextMenu = (_, entries) async {
      labels = [for (final e in entries) e?.label];
      return entries.indexWhere((e) => e?.label == 'Удалить пометку');
    };
    addTearDown(() => debugContextMenu = null);
    await tester.tap(find.text('Сроки запуска'), buttons: kSecondaryMouseButton, kind: PointerDeviceKind.mouse);
    await tester.pump();
    await tester.pump();
    expect(labels, ['Изменить подпись', null, 'Удалить пометку']);
    expect(find.text('Сроки запуска'), findsNothing);
    expect(find.descendant(of: find.byType(TranscriptLines), matching: find.byType(MarkIcon)), findsNothing);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  macTest('правый щелчок по встрече и чату в списке — контекстное меню с действиями', (tester) async {
    final store = ChatStore(Directory('${root.path}/chats-menu'));
    await tester.runAsync(() async {
      await store.save(
        store.create(DateTime.now())
          ..turns.add(const SavedTurn(question: 'Кто готовит отчёт?', answer: 'Анна.', model: localChatModel)),
      );
    });
    final previous = chatStore;
    chatStore = store;
    addTearDown(() => chatStore = previous);
    final menus = <List<String?>>[];
    var pick = -1;
    debugContextMenu = (_, entries) async {
      menus.add([for (final e in entries) e?.label]);
      return pick;
    };
    addTearDown(() => debugContextMenu = null);

    await pump(tester, const HomePage(), mode: ThemeMode.light, size: const Size(1280, 800));
    await settle(tester, until: find.text(meeting.title));
    await tester.pump(const Duration(seconds: 5));
    final row = find.text(meeting.title).first;
    await tester.tap(row, buttons: kSecondaryMouseButton, kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(menus.single, [
      'Переименовать',
      'Пересоздать заметки',
      null,
      'Скопировать заметки',
      'Скопировать расшифровку',
      'Экспортировать…',
      'Показать в Finder',
      null,
      'Удалить встречу…',
    ]);

    // «Удалить встречу…» — тот же вопрос, что в меню ⋯.
    pick = 8;
    await tester.tap(row, buttons: kSecondaryMouseButton, kind: PointerDeviceKind.mouse);
    await settle(tester, until: find.textContaining('Удалить встречу «'));
    expect(find.textContaining('Удалить встречу «${meeting.title}»?'), findsOneWidget);
    await tester.pump(const Duration(seconds: 1)); // окно вопроса появилось
    await tester.tap(find.text('Отменить'));
    await settle(tester);

    await tester.tap(_nav('Спросить'));
    await settle(tester, until: find.text('Кто готовит отчёт?'));
    pick = 0;
    await tester.tap(find.text('Кто готовит отчёт?'), buttons: kSecondaryMouseButton, kind: PointerDeviceKind.mouse);
    await settle(tester, until: find.text('Удалить чат «Кто готовит отчёт?»?'));
    expect(menus.last, ['Удалить чат…']);
    await tester.pump(const Duration(seconds: 1)); // окно вопроса появилось
    await tester.tap(find.text('Удалить'));
    await settle(tester);
    expect(store.chats, isEmpty);
    expect(find.text('Кто готовит отчёт?'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  macTest('«Записать» в боковой панели открывает «Новую встречу», запись не начинается', (tester) async {
    await pump(tester, const HomePage(), mode: ThemeMode.light, size: const Size(1280, 800));
    await settle(tester, until: find.textContaining('Очень длинный заголовок'));
    await tester.tap(find.byType(SidebarRecordButton));
    await settle(tester, until: find.text('Новая встреча'));
    expect(find.text('Новая встреча'), findsOneWidget);
    expect(find.widgetWithText(PushButton, 'Начать запись'), findsOneWidget);
    expect(find.textContaining('Идёт запись'), findsNothing);
    expect(find.text('Запускаю запись…'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  for (final size in [const Size(760, 520), const Size(1280, 800)]) {
    macTest(
      'во время записи часы, «Пауза» и «Остановить» видны и в окне ${size.width.toInt()}, звук каналов выключается',
      (tester) async {
        debugRecorderDemo = (
          elapsed: const Duration(minutes: 3),
          micDevice: 'Встроенный микрофон',
          lines: const [Utterance(1, 3, 'Собеседник 1', 'Начнём с бюджета.')],
          partial: null,
          levels: const CaptureLevels(system: -20, mic: -30),
          marks: const [],
        );
        addTearDown(() => debugRecorderDemo = null);
        await pump(tester, const HomePage(), mode: ThemeMode.light, size: size);
        await settle(tester, until: find.textContaining('Идёт запись · с '));
        // Кнопки полосы окна не уходят в меню «»»: их можно нажать.
        expect(find.text('03:00').hitTestable(), findsOneWidget);
        expect(find.byType(DestructiveButton).hitTestable(), findsOneWidget);
        Finder icon(IconData data) => find.byWidgetPredicate((w) => w is MacosIcon && w.icon == data);
        expect(icon(CupertinoIcons.pause_fill).hitTestable(), findsOneWidget);
        expect(icon(CupertinoIcons.stop_fill).hitTestable(), findsOneWidget);
        expect(find.text('Пауза'), size.width < 1000 ? findsNothing : findsOneWidget, reason: 'в узком окне — значком');

        await tester.tap(
          find.byWidgetPredicate((w) => w is MacosIconButton && w.semanticLabel == 'Выключить свой микрофон'),
        );
        await tester.pump();
        expect(find.text('Вы · микрофон выключен'), findsOneWidget);
        await tester.tap(
          find.byWidgetPredicate((w) => w is MacosIconButton && w.semanticLabel == 'Выключить звук собеседников'),
        );
        await tester.pump();
        expect(find.text('Собеседники · звук выключен'), findsOneWidget);
        await tester.tap(
          find.byWidgetPredicate((w) => w is MacosIconButton && w.semanticLabel == 'Включить свой микрофон'),
        );
        await tester.pump();
        expect(find.text('Вы · Встроенный микрофон'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      },
    );
  }

  macTest('во время записи имя собеседника — сразу у всех его реплик', (tester) async {
    debugRecorderDemo = (
      elapsed: const Duration(minutes: 3),
      micDevice: 'Встроенный микрофон',
      lines: const [
        Utterance(1, 3, 'Собеседник 1', 'Начнём с бюджета.'),
        Utterance(4, 5, 'Я', 'Давайте.'),
        Utterance(6, 8, 'Собеседник 2', 'Согласна.'),
        Utterance(9, 11, 'Собеседник 1', 'Тогда по срокам.'),
      ],
      partial: null,
      levels: const CaptureLevels(),
      marks: const [],
    );
    addTearDown(() => debugRecorderDemo = null);
    await pump(
      tester,
      MacosWindow(child: RecorderPage(controller: _recorder())),
      mode: ThemeMode.light,
      size: const Size(1280, 800),
    );
    await tester.pump();
    expect(find.textContaining('🦊', findRichText: true), findsNWidgets(2));
    await tester.tapOnText(find.textRange.ofSubstring('🦊').first);
    await tester.pumpAndSettle();
    expect(find.text('Как зовут «🦊»?'), findsOneWidget);
    await tester.enterText(
      find.descendant(of: find.byType(MacosAlertDialog), matching: find.byType(MacosTextField)),
      'Пётр',
    );
    await tester.pump();
    await tester.tap(find.widgetWithText(PushButton, 'Сохранить'));
    await tester.pumpAndSettle();
    expect(find.textContaining('🦊', findRichText: true), findsNothing);
    expect(find.textContaining('Пётр', findRichText: true), findsNWidgets(2));
    expect(find.textContaining('🐻', findRichText: true), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  macTest('во время записи: название вписывается, «Пауза» и «Остановить»; запись — в боковой панели и списке', (
    tester,
  ) async {
    debugRecorderDemo = (
      elapsed: const Duration(minutes: 3),
      micDevice: 'Встроенный микрофон',
      lines: const [Utterance(1, 3, 'Собеседник 1', 'Начнём с бюджета.')],
      partial: null,
      levels: const CaptureLevels(),
      marks: const [],
    );
    addTearDown(() => debugRecorderDemo = null);
    await pump(tester, const HomePage(), mode: ThemeMode.light, size: const Size(1280, 800));
    await settle(tester, until: find.textContaining('Идёт запись · с '));
    expect(find.widgetWithText(PushButton, 'Пауза'), findsOneWidget);
    // Шаблон заметок выбирается во время записи — в строке под названием.
    expect(find.descendant(of: find.byType(RecorderPage), matching: find.byType(NoteTemplatePicker)), findsOneWidget);
    expect(find.widgetWithText(PushButton, 'Остановить'), findsOneWidget);
    // Строка записи в списке — с заголовком-заглушкой, пока название не вписали (и он же — подсказка в поле).
    expect(find.text(untitledMeeting), findsNWidgets(2));
    final title = find.descendant(of: find.byType(RecorderPage), matching: find.byType(MacosTextField));
    await tester.enterText(title, 'Планёрка');
    await tester.pump();
    expect(find.text('Планёрка'), findsNWidgets(2), reason: 'в поле и в строке списка');
    expect(find.text(untitledMeeting), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  macTest('экран записи без записи: «Запишите первую встречу», «Начать запись» и шаблон', (tester) async {
    await pump(
      tester,
      MacosWindow(child: RecorderPage(controller: _recorder(), firstMeeting: true)),
      mode: ThemeMode.light,
      size: const Size(760, 520),
    );
    await tester.pump();
    expect(find.text('Запишите первую встречу'), findsOneWidget);
    expect(find.widgetWithText(PushButton, 'Начать запись'), findsOneWidget);
    // Шаблон заметок можно выбрать до начала записи.
    expect(find.byType(NoteTemplatePicker), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  macTest('щелчок по 🦊 в расшифровке встречи — диалог имени для этого собеседника', (tester) async {
    final named = <(String, String)>[];
    final actions = MeetingActions(
      rename: (_) async {},
      renameSpeaker: (from, to) async => named.add((from, to)),
      export: () {},
      copyNotes: () {},
      delete: () {},
    );
    await pump(
      tester,
      MacosWindow(
        child: MeetingView(meeting: withHint, actions: actions),
      ),
      mode: ThemeMode.light,
      size: const Size(760, 520),
    );
    await settle(tester, until: _participants);
    await tester.tap(_transcriptStrip);
    await tester.pumpAndSettle();
    // Собеседник 2 (🐻) — первая реплика.
    await tester.tapOnText(find.textRange.ofSubstring('🐻').first);
    await tester.pumpAndSettle();
    expect(find.text('Как зовут «🐻»?'), findsOneWidget);
    await tester.enterText(find.byType(MacosTextField), 'Олег');
    await tester.pump();
    await tester.tap(find.widgetWithText(PushButton, 'Сохранить'));
    await tester.pumpAndSettle();
    expect(named, [('Собеседник 2', 'Олег')]);
    expect(tester.takeException(), isNull);
  });

  macTest('расшифровка: черновик фразы — после реплик, с многоточием, собеседники по голосам', (tester) async {
    await pump(
      tester,
      MacosWindow(
        child: ListView(
          children: const [
            TranscriptLines(
              ['[00:01] Собеседник 1: Начнём с бюджета.', '[00:05] Собеседник 2: Согласна.', '[1:05:23] Я: Итоги.'],
              pending: ['[00:09] Я: Тогда я подготовлю'],
            ),
          ],
        ),
      ),
      mode: ThemeMode.dark,
      size: const Size(760, 520),
    );
    // Голоса — эмодзи вместо «Собеседник N».
    // Говорящий — над репликой.
    expect(find.text('🐻', findRichText: true), findsOneWidget);
    expect(find.text('Согласна.'), findsOneWidget);
    expect(
      tester.getRect(find.text('🐻', findRichText: true)).bottom,
      lessThanOrEqualTo(tester.getRect(find.text('Согласна.')).top),
    );
    expect(find.textContaining('Собеседник', findRichText: true), findsNothing);
    expect(find.textContaining('Тогда я подготовлю…', findRichText: true), findsOneWidget);
    // Время встречи длиннее часа — в одну строку, как и «00:05».
    expect(tester.getSize(find.text('1:05:23')).height, tester.getSize(find.text('00:05')).height);
    expect(tester.takeException(), isNull);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });

  for (final mode in [ThemeMode.light, ThemeMode.dark]) {
    macTest('поиск в боковой панели — ${mode.name}', (tester) async {
      await pump(tester, const HomePage(), mode: mode, size: const Size(760, 520));
      final field = _searchField;
      expect(field, findsOneWidget);

      await tester.enterText(find.descendant(of: field, matching: find.byType(EditableText)), 'бюджета');
      await settle(tester);
      expect(find.text('Найдено: 1'), findsOneWidget);
      // Фрагмент с совпадением из выжимки.
      expect(find.textContaining('бюджет', findRichText: true), findsWidgets);

      // Встреча из найденных — в её расшифровке сразу открыт поиск по тем же словам.
      await tester.enterText(find.descendant(of: field, matching: find.byType(EditableText)), 'вакансии');
      await settle(tester);
      await tester.tap(find.text(meeting.title).first);
      await settle(tester, until: find.text('1 из 1'));
      final findField = find.byWidgetPredicate((w) => w is MacosTextField && w.placeholder == 'Найти в расшифровке');
      expect(tester.widget<MacosTextField>(findField).controller!.text, 'вакансии');
      expect(find.text('1 из 1'), findsOneWidget);

      await tester.enterText(find.descendant(of: field, matching: find.byType(EditableText)), 'несуществующее');
      await settle(tester);
      expect(find.text('Ничего не найдено'), findsOneWidget);

      await tester.enterText(find.descendant(of: field, matching: find.byType(EditableText)), '');
      await settle(tester);
      expect(find.text('Ничего не найдено'), findsNothing);
      expect(find.text('Встреча с подсказкой'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });

    for (final size in [const Size(760, 520), const Size(1280, 800)]) {
      final variant = '${mode.name} ${size.width.toInt()}×${size.height.toInt()}';

      macTest('главное окно: боковая панель и экран записи — $variant', (tester) async {
        await pump(tester, const HomePage(), mode: mode, size: size);
        // Разделы боковой панели; в узком окне — полоса иконок без подписей.
        final rail = size.width < 900;
        for (final label in ['Встречи', 'Мои задачи', 'Спросить', 'Настройки']) {
          expect(_nav(label), findsOneWidget);
          expect(find.text(label), rail ? findsNothing : findsOneWidget);
        }
        expect(find.byType(SidebarRecordButton), findsOneWidget);
        expect(
          find.descendant(of: find.byType(SidebarRecordButton), matching: find.text('Записать')),
          rail ? findsNothing : findsOneWidget,
        );
        await settle(tester, until: find.textContaining('Очень длинный заголовок'));
        expect(find.textContaining('Очень длинный заголовок'), findsWidgets);
        // Модель заметок — внизу боковой панели; пока модели не скачаны — ход загрузки.
        expect(_modelStatus, findsOneWidget);
        expect(find.text('Загрузка на паузе'), rail ? findsNothing : findsOneWidget);
        expect(tester.takeException(), isNull);
        // Встреча — в основной области между списком и расшифровкой, без переполнений.
        await tester.tap(find.text('Встреча с подсказкой'));
        await settle(tester, until: _participants);
        expect(_participants, findsOneWidget);
        expect(tester.takeException(), isNull);
        // macos_window_utils синхронизирует нативный материал боковой панели по таймеру
        // и падает, если таймер сработает после удаления виджета: даём ему сработать раньше.
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      });

      macTest(
        'мои задачи: число на пункте, отрывок, «Не моя задача» и «Вернуть», «Выполнено» и «Отменить» — $variant',
        (tester) async {
          Future<String> summary() async => (await tester.runAsync(() => meeting.summaryFile.readAsString()))!;
          Future<Object?> notMine() async => (await tester.runAsync(() => meeting.notMineTasks()))!;
          final original = await summary();
          addTearDown(
            () => tester.runAsync(() async {
              await meeting.summaryFile.writeAsString(original);
              meetingStore.setNotMineTasks(meeting.dir, {});
            }),
          );
          final badge = find.descendant(of: _nav('Мои задачи'), matching: find.text('1'));
          await pump(tester, const HomePage(), mode: mode, size: size);
          await settle(tester, until: badge);
          // Моя — только задача «Я»; задача Анны в список не попадает.
          expect(badge, findsOneWidget);
          await tester.tap(_nav('Мои задачи'));
          const title = 'Подготовить вакансии до пятницы';
          await settle(tester, until: find.text('Хорошо, тогда я подготовлю вакансии до пятницы.'));
          expect(find.text(title), findsNWidgets(2));
          expect(find.text('Согласовать бюджет'), findsNothing);
          expect(find.text('1 открытая · новые сверху'), findsOneWidget);
          expect(_openMeetingCard, findsOneWidget);
          expect(
            find.text('Нажмите на время, чтобы прослушать с этого места'),
            findsNothing,
            reason: 'у встречи нет звука',
          );
          expect(tester.takeException(), isNull);

          // «Не моя задача»: в заметках остаётся, из списка уходит; уведомление возвращает.
          await tester.tap(find.widgetWithText(PushButton, 'Не моя задача'));
          await settle(tester, until: find.text('Укажите имя, чтобы видеть свои задачи'));
          expect(find.textContaining('убрана из ваших задач'), findsOneWidget);
          expect(await notMine(), {(at: 11, text: 'подготовить вакансии до пятницы')});
          expect(await summary(), original);
          expect(badge, findsNothing);
          await tester.tap(find.widgetWithText(PushButton, 'Вернуть'));
          await settle(tester, until: find.text(title));
          expect(await notMine(), isEmpty);
          expect(badge, findsOneWidget);

          // Флажок «выполнено» — галочка в summary.md; задача уходит в выполненные.
          await tester.tap(find.byWidgetPredicate((w) => w is MacosCheckbox && w.semanticLabel == 'Выполнено: $title'));
          await settle(tester, until: find.text('«$title» — выполнено'));
          expect(await summary(), contains('- [x] Я — подготовить вакансии до пятницы [00:11]'));
          expect(find.text('Всё сделано'), findsOneWidget);
          expect(badge, findsNothing);
          await tester.tap(
            find.byWidgetPredicate((w) => w is MacosCheckbox && w.semanticLabel == 'Показать выполненные'),
          );
          await settle(tester);
          expect(find.text('Выполненные'), findsOneWidget);
          expect(find.text('Вернуть в работу'), findsOneWidget);
          await tester.tap(find.widgetWithText(PushButton, 'Отменить'));
          await settle(tester, until: badge);
          expect(await summary(), original);
          expect(tester.takeException(), isNull);

          // Карточка «Откуда задача» — к встрече в разделе «Встречи».
          await tester.ensureVisible(_openMeetingCard);
          await tester.pump();
          await tester.tap(_openMeetingCard);
          await settle(tester, until: _participants);
          expect(_participants, findsOneWidget);
          // Окно ещё создаёт подложки панелей (ответ платформы приходит не сразу) — ждём их.
          await settle(tester);
          await tester.pump(const Duration(seconds: 10));
          await tester.pumpWidget(const SizedBox());
          await tester.pump(const Duration(seconds: 1));
        },
      );

      macTest('чат по встречам: без модели пустой экран с объяснением; экран чата, подсказки, вопрос — $variant', (
        tester,
      ) async {
        await pump(tester, const HomePage(), mode: mode, size: size);
        // Модель для заметок не скачана — «Спросить» открывается, но вместо чата объяснение.
        await tester.tap(_nav('Спросить'));
        await tester.pump();
        expect(find.text('Спросите о своих встречах'), findsNothing);
        expect(find.text('Здесь можно спросить о своих встречах'), findsOneWidget);
        await settle(tester);
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));

        // Сам экран чата: пустое состояние и вопрос (модель не скачана — понятный ответ).
        await pump(
          tester,
          MacosWindow(child: ChatPage(onOpenMeeting: (_) {})),
          mode: mode,
          size: size,
        );
        expect(find.text('Спросите о своих встречах'), findsOneWidget);
        expect(find.textContaining('Даты из вопроса'), findsOneWidget);
        await tester.tap(find.text('Какие задачи на мне?'));
        await tester.pump();
        await tester.pump();
        // Первый вопрос — заголовок чата и пузырь; под заголовком — когда и сколько вопросов.
        expect(find.text('Какие задачи на мне?'), findsNWidgets(2));
        expect(find.textContaining('1 вопрос ·'), findsOneWidget);
        expect(find.textContaining('ещё скачивается'), findsOneWidget);
        // Ответа нет — чат не сохранён: удалять нечего, «Новый чат» — в меню ⋯.
        await tester.tap(find.byType(MeetingMenuButton));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(
          tester.widget<MacosPulldownMenuItem>(find.widgetWithText(MacosPulldownMenuItem, 'Удалить чат…')).enabled,
          isFalse,
        );
        await tester.tap(find.text('Новый чат').last);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        expect(find.text('Спросите о своих встречах'), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      });

      macTest('просмотр встречи — $variant', (tester) async {
        await pump(
          tester,
          MacosWindow(
            child: MeetingView(meeting: meeting, actions: _noActions),
          ),
          mode: mode,
          size: size,
        );
        expect(find.text('Кратко'), findsOneWidget);
        // Заголовок — только в тулбаре, без дубля в содержимом.
        expect(find.text(meeting.title), findsOneWidget);
        // Над заметками — шаблон встречи (по умолчанию «Рабочая встреча»).
        expect(find.byType(NoteTemplatePicker), findsOneWidget);
        expect(find.text('Рабочая встреча'), findsOneWidget);
        // Расшифровка — панелью справа; в узком окне свёрнута в полоску и разворачивается щелчком.
        if (size.width < 1100) {
          expect(find.byType(TranscriptLines), findsNothing);
          await tester.tap(_transcriptStrip);
          await tester.pump();
        }
        expect(find.byType(TranscriptLines), findsOneWidget);
        expect(find.textContaining('подготовлю вакансии', findRichText: true), findsWidgets);
        expect(tester.takeException(), isNull);
        // macos_window_utils синхронизирует нативный материал боковой панели по таймеру
        // и падает, если таймер сработает после удаления виджета: даём ему сработать раньше.
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      });

      macTest('экран загрузки моделей — $variant', (tester) async {
        summaryModelChoice.recommend(gemmaE4b);
        await pump(
          tester,
          SetupPage(models: modelManager, onContinue: () {}),
          mode: mode,
          size: size,
        );
        expect(find.text('Знакомьтесь, Znaika'), findsOneWidget);
        // Первый шаг — выбор: свои модели и внешняя, загрузка — кнопкой «Скачать · …».
        expect(find.text('Модель для заметок и чата'), findsOneWidget);
        expect(find.textContaining('Внешняя модель', findRichText: true), findsOneWidget);
        expect(find.textContaining('Распознавание речи и голосов ('), findsOneWidget);
        expect(find.ancestor(of: find.textContaining('Скачать · '), matching: find.byType(PushButton)), findsOneWidget);
        // Выбор модели для заметок — список моделей, рекомендованная отмечена.
        // Заголовок карточки: «название   размер».
        expect(find.textContaining('Gemma 4 E4B   ', findRichText: true, skipOffstage: false), findsOneWidget);
        expect(find.text('Рекомендуется для этого Mac', skipOffstage: false), findsOneWidget);
        // Прокрутка на всё окно, без полосы прокрутки.
        expect(find.byType(MacosScrollbar), findsNothing);
        expect(tester.getSize(find.byType(SingleChildScrollView)).width, size.width);
        expect(tester.takeException(), isNull);
        // macos_window_utils синхронизирует нативный материал боковой панели по таймеру
        // и падает, если таймер сработает после удаления виджета: даём ему сработать раньше.
        await tester.pump(const Duration(seconds: 5));
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
      });
    }
  }
}

final _noActions = MeetingActions(
  rename: (_) async {},
  renameSpeaker: (_, _) async {},
  export: () {},
  copyNotes: () {},
  delete: () {},
);

/// Кнопка по иконке (в тулбаре ToolBarIconButton — не виджет, поэтому ищем саму иконку).
Finder _iconButton(IconData icon) => find.byWidgetPredicate((w) => w is MacosIcon && w.icon == icon).hitTestable();

/// Раздел боковой панели — и с подписью, и в полосе иконок.
/// Пункт меню ⋯ встречи.
Future<void> _chooseInMeetingMenu(WidgetTester tester, String label) async {
  await tester.tap(find.byType(MeetingMenuButton));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
  await tester.tap(find.text(label).last);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
}

Finder _nav(String label) => find.byWidgetPredicate((w) => w is NavItem && w.label == label);

/// Модель для заметок внизу боковой панели (в полосе иконок — точка с подсказкой).
final _modelStatus = find.byWidgetPredicate(
  (w) => w is MacosTooltip && w.message.endsWith('Нажмите, чтобы сменить модель'),
);

/// Свёрнутая в полоску расшифровка.
final _participants = find.byKey(const ValueKey('participants'));
final _openMeetingCard = find.byWidgetPredicate(
  (w) => w is Semantics && (w.properties.label ?? '').startsWith('Открыть встречу'),
);
final _transcriptStrip = find.byWidgetPredicate((w) => w is MacosTooltip && w.message == 'Показать расшифровку');

final _searchField = find.byWidgetPredicate((w) => w is MacosTextField && w.placeholder == 'Поиск по встречам');

/// Контроллер записи для экрана записи без окна: встреча после остановки никуда не уходит.
RecorderController _recorder() => RecorderController(store: meetingStore, onRecorded: (_, {required open}) async {});
