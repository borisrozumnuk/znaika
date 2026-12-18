import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:znaika/app_globals.dart';
import 'package:znaika/audio_archive.dart';
import 'package:znaika/chat_page.dart';
import 'package:znaika/database.dart';
import 'package:znaika/home_page.dart';
import 'package:znaika/live_transcriber.dart';
import 'package:znaika/main.dart' show ZnaikaApp;
import 'package:znaika/meeting_view.dart';
import 'package:znaika/meetings.dart';
import 'package:znaika/model_manager.dart';
import 'package:znaika/model_manifest.dart';
import 'package:znaika/recorder_controller.dart';
import 'package:znaika/transcriber.dart';
import 'package:znaika/window_shell.dart';

class _Models extends ModelManager {
  _Models(super.modelsDir);
  bool installed = false;

  @override
  Future<void> check() async {}
  @override
  Future<void> start() async {
    installed = true;
    notifyListeners();
  }

  @override
  PackageState stateOf(ModelPackage p) =>
      installed ? PackageState(PackageStatus.ready, received: p.size) : const PackageState(PackageStatus.missing);
}

class _SilentLive extends Fake implements LiveTranscriber {
  @override
  Future<void> get ready async {}
  @override
  Stream<Utterance> get utterances => const Stream.empty();
  @override
  Stream<PartialUtterance> get partials => const Stream.empty();
  @override
  void pause() {}
  @override
  void cancel() {}
  @override
  Future<List<Utterance>> finish({Map<String, String> names = const {}}) async => [];
}

void main() {
  final macOS = TargetPlatformVariant.only(TargetPlatform.macOS);
  late Directory root;
  late _Models models;
  late TestDefaultBinaryMessenger messenger;
  late List<Map> menus;
  const bar = MethodChannel('znaika/menuBar');
  late List<MethodCall> calls;
  late Completer<void> permission;
  late String dir;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('recording_window');
    appSupportDir = root;
    appCacheDir = Directory('${root.path}/cache');
    meetingStore = MeetingStore(Directory('${root.path}/recordings'), AppDatabase(NativeDatabase.memory()));
    modelManager = models = _Models(Directory(modelsDir));
    final previous = await meetingStore.create(DateTime(2025));
    await File('${previous.path}/transcript.md').writeAsString('[00:01] Я: Вчерашний созвон');
    await meetingStore.finish(previous, title: 'Прошлая встреча');
    // Значок по умолчанию включён; тесты окна без значка его выключают.
    menuBarSetting.set(false);
  });
  tearDownAll(() => root.delete(recursive: true));
  tearDown(() async {
    menuBarSetting.set(false);
    for (final meeting in await meetingStore.list()) {
      if (meeting.title != 'Прошлая встреча') {
        await meetingStore.delete(meeting, moveToTrash: (dir) => dir.delete(recursive: true));
      }
    }
  });

  setUp(() {
    models.installed = false;
    messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    calls = [];
    permission = Completer<void>();
    messenger.setMockMethodCallHandler(bar, (call) async {
      calls.add(call);
      if (call.method == 'requestPermission') await permission.future;
      return null;
    });
    messenger.setMockMethodCallHandler(const MethodChannel('meet_capture'), (call) async {
      switch (call.method) {
        case 'start':
          dir = (call.arguments as Map)['outDir'] as String;
          return {'micDevice': 'Тестовый микрофон'};
        case 'pause':
        case 'resume':
          return true;
        case 'stop':
          const samples = 17 * 16000;
          final silence = Uint8List(44 + 2 * samples)..setAll(0, wavHeader(samples));
          final files = <Map<String, Object>>[];
          for (final channel in ['mic', 'system']) {
            final file = File('$dir/$channel.wav')..writeAsBytesSync(silence);
            files.add({'channel': channel, 'path': file.path, 'seconds': 17.0, 'peak': 0.0});
          }
          return {'files': files};
        default:
          throw MissingPluginException(call.method);
      }
    });
    for (final name in [
      'macos_window_utils/window_manipulator',
      'macos_window_utils/ns_window_delegate',
      'meet_capture/audio',
      'meet_capture/levels',
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (_) async => null);
    }
    messenger.setMockMethodCallHandler(const MethodChannel('appkit_ui_element_colors'), (call) async {
      if (call.method == 'getColor') return 0xFF007AFF;
      final components = ((call.arguments as Map)['components'] as List).cast<String>();
      return {for (final c in components) c: c.contains('alpha') ? 1.0 : 0.5};
    });
    messenger.setMockMethodCallHandler(SystemChannels.menu, (call) async {
      if (call.method == 'Menu.setMenus') menus = ((call.arguments as Map)['0'] as List).cast<Map>();
      return null;
    });
  });

  Map menuItem(String label) {
    return menus.expand((menu) => (menu['children'] as List).cast<Map>()).singleWhere((item) => item['label'] == label);
  }

  Future<void> select(String label) async {
    final item = menuItem(label);
    expect(item['enabled'], isTrue);
    const channel = SystemChannels.menu;
    final call = MethodCall('Menu.selectedCallback', item['id']);
    await messenger.handlePlatformMessage(channel.name, channel.codec.encodeMethodCall(call), null);
  }

  Map icon() => calls.lastWhere((call) => call.method == 'show').arguments as Map;

  void expectIcon(String state, List<String> actions) {
    final menu = icon();
    expect(menu['state'], state);
    expect([
      for (final item in menu['items'])
        if (item['enabled']) item['action'],
    ], actions);
  }

  Future<void> selectIcon(String action) async {
    final call = MethodCall('select', {'action': action, 'version': icon()['version']});
    await messenger.handlePlatformMessage(bar.name, bar.codec.encodeMethodCall(call), null);
  }

  Future<void> waitFor(WidgetTester tester, Finder finder, {Matcher expected = findsWidgets}) async {
    for (var i = 0; i < 100; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 100));
      if (expected.matches(finder, {})) return;
    }
    expect(finder, expected);
  }

  // окно как на макетах: боковая панель с подписями разделов, список встреч и встреча
  void windowSize(WidgetTester tester) {
    tester.view.physicalSize = const Size(1280, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
  }

  Finder nav(String label) => find.byWidgetPredicate((w) => w is NavItem && w.label == label);

  // Смотрят ли на окно; false — Znaika не активна или окно спрятано.
  var looking = true;

  Future<void> openWindow(WidgetTester tester, {bool withIcon = false}) async {
    windowSize(tester);
    if (withIcon) menuBarSetting.set(true);
    looking = true;
    await tester.pumpWidget(
      MacosApp(
        home: HomePage(startLive: (_) async => _SilentLive(), lookingAtWindow: () => looking),
      ),
    );
    await waitFor(tester, find.text('Прошлая встреча'));
  }

  // Без записи на экране записи — «Начать запись».
  Finder idleNow() => find.byWidgetPredicate(
    (w) => w.key is ValueKey<(String, int)> && (w.key! as ValueKey<(String, int)>).value.$1 == 'start',
  );

  Future<void> openPrevious(WidgetTester tester) async {
    await openWindow(tester);
    await tester.tap(find.text('Прошлая встреча').first);
    await waitFor(tester, find.byType(MeetingView));
    expect(idleNow(), findsNothing);
  }

  /// Кнопки экрана записи: ключ — команда и ревизия контроллера на момент построения.
  Finder button(String command) => find.byWidgetPredicate(
    (w) => switch (w.key) {
      ValueKey(value: (final String c, int _)) => c == command,
      _ => false,
    },
  );

  // Строка под названием на экране записи помечена состоянием: идёт запись или пауза.
  final recordingNow = find.byKey(const ValueKey(RecorderStatus.recording));
  final pausedNow = find.byKey(const ValueKey(RecorderStatus.paused));

  Future<void> changeTemplate(WidgetTester tester, String name) async {
    await tester.tap(find.byType(NoteTemplatePicker));
    await tester.pumpAndSettle();
    await tester.tap(find.text(name).last);
    await tester.pumpAndSettle();
    expect(find.text(name), findsOneWidget);
  }

  testWidgets('флажок сразу меняет видимость иконки и запрашивает разрешение только при первом включении', (
    tester,
  ) async {
    await openPrevious(tester);
    expect(calls, isEmpty);
    await select('Настройки…');
    await tester.pumpAndSettle();
    final checkbox = find.byType(MacosSwitch);
    await tester.tap(checkbox);
    await tester.pumpAndSettle();
    expect(calls.map((c) => c.method), unorderedEquals(['show', 'requestPermission']));
    calls.clear();
    await tester.tap(checkbox);
    await tester.pumpAndSettle();
    permission.complete();
    await tester.pump();
    expect(calls.last.method, 'hide');
    expect(tester.widget<MacosSwitch>(checkbox).value, isFalse);
    await tester.tap(checkbox);
    await tester.pumpAndSettle();
    expect(calls.map((c) => c.method), ['hide', 'show']);
    await closeWindow(tester);
    expect(calls.last.method, 'hide');
    calls.clear();
    await openWindow(tester);
    expect(calls.single.method, 'show');
    await closeWindow(tester);
  }, variant: macOS);

  testWidgets('при сохраненном флажке иконка появляется один раз после первоначальной настройки', (tester) async {
    windowSize(tester);
    menuBarSetting.set(true);
    await tester.pumpWidget(const ZnaikaApp());
    await waitFor(tester, find.text('Знакомьтесь, Znaika'));
    expect(calls, isEmpty);
    final download = find.ancestor(of: find.textContaining('Скачать'), matching: find.byType(PushButton));
    await tester.ensureVisible(download);
    await tester.tap(download);
    await tester.pumpAndSettle();
    expect(calls, isEmpty);
    final start = find.text('Начать работу');
    await tester.ensureVisible(start);
    await tester.tap(start);
    await waitFor(tester, find.text('Прошлая встреча'));
    expect(calls.single.method, 'show');
    await closeWindow(tester);
  }, variant: macOS);

  testWidgets('«Записать» открывает экран записи без запуска захвата', (tester) async {
    await openPrevious(tester);
    final item = menuItem('Начать запись');
    expect(item['shortcutTrigger'], LogicalKeyboardKey.keyR.keyId);
    await tester.tap(find.byType(SidebarRecordButton));
    await waitFor(tester, button('start'));
    expect(find.text('Новая встреча'), findsOneWidget);
    expect(recordingNow, findsNothing);
    expect(menuItem('Начать запись')['enabled'], isTrue);
    await closeWindow(tester);
  }, variant: macOS);

  testWidgets(
    'старт из меню "Встреча", пауза в окне и остановка из меню: одна новая встреча, прошлая остаётся открытой',
    (tester) async {
      await openPrevious(tester);
      await select('Начать запись');
      await waitFor(tester, recordingNow);
      expect(menuItem('Остановить запись')['enabled'], isTrue);
      await tester.tap(button('pause'));
      await tester.pump();
      expect(pausedNow, findsOneWidget);
      await tester.tap(find.text('Прошлая встреча').first);
      await waitFor(tester, find.byType(MeetingView));
      expect(pausedNow, findsNothing);
      await select('Остановить запись');

      // одна новая встреча в списке; остановка из меню не уводит от прошлой встречи
      await waitFor(tester, find.text('Встреча без речи'));
      expect(find.text('Встреча без речи'), findsOneWidget);
      expect(tester.widget<MeetingView>(find.byType(MeetingView)).meeting.title, 'Прошлая встреча');
      expect(button('pause'), findsNothing);
      expect(menuItem('Начать запись')['enabled'], isTrue);
      expect(File('$dir/transcript.md').existsSync(), isTrue);
      await closeWindow(tester);
    },
    variant: macOS,
  );

  testWidgets('отпускание кнопки после команды из иконки не продолжает и не начинает запись', (tester) async {
    await openWindow(tester, withIcon: true);
    await selectIcon('start');
    await tester.tap(find.byType(SidebarRecordButton));
    await waitFor(tester, recordingNow);
    final pause = await tester.startGesture(tester.getCenter(button('pause')));
    await selectIcon('pause');
    await tester.pump();
    await pause.up();
    await tester.pump();
    expectIcon('paused', ['resume', 'stop']);

    final stop = await tester.startGesture(tester.getCenter(button('stop')));
    final stopped = selectIcon('stop');
    await waitFor(tester, find.text('Встреча без речи'));
    await stopped;
    await stop.up();
    await tester.pump();
    expectIcon('idle', ['start']);
    await closeWindow(tester);
  }, variant: macOS);

  testWidgets('старт из иконки сбрасывает предварительный выбор, остановка в окне открывает встречу с новым шаблоном', (
    tester,
  ) async {
    await openWindow(tester, withIcon: true);
    expectIcon('idle', ['start']);
    await tester.tap(find.byType(SidebarRecordButton));
    await waitFor(tester, button('start'));
    await changeTemplate(tester, 'Дейли');

    await selectIcon('start');
    await waitFor(tester, recordingNow);
    expectIcon('recording', ['pause', 'stop']);
    expect(find.text('Рабочая встреча'), findsOneWidget);
    expect(await tester.runAsync(() => Meeting.noteTemplateIdOf(Directory(dir))), 'work');
    await tester.tap(button('pause'));
    await tester.pump();
    expect(pausedNow, findsOneWidget);
    expectIcon('paused', ['resume', 'stop']);
    await changeTemplate(tester, 'Ретро');

    await selectIcon('resume');
    await tester.pump();
    expectIcon('recording', ['pause', 'stop']);
    expect(recordingNow, findsOneWidget);
    await tester.tap(button('stop'));
    await waitFor(tester, find.text('Встреча без речи'));
    await waitFor(tester, find.textContaining('17 с'));
    expectIcon('idle', ['start']);
    expect(find.text('Встреча без речи'), findsNWidgets(2));
    expect(await tester.runAsync(() => Meeting.noteTemplateIdOf(Directory(dir))), 'retro');
    await closeWindow(tester);
  }, variant: macOS);

  testWidgets('пауза и остановка из иконки сохраняют поиск и открытую встречу после старта в окне', (tester) async {
    await openWindow(tester, withIcon: true);
    await tester.tap(find.byType(SidebarRecordButton));
    await waitFor(tester, button('start'));
    await tester.tap(button('start'));
    await waitFor(tester, recordingNow);
    expectIcon('recording', ['pause', 'stop']);
    final search = find.byWidgetPredicate((w) => w is MacosTextField && w.placeholder == 'Поиск по встречам');
    await tester.enterText(search, 'встреча');
    await waitFor(tester, find.text('Найдено: 1'));
    // в результате поиска тот же текст встречается еще и в подсвеченном фрагменте
    Finder title(String value) => find.byWidgetPredicate((w) => w is Text && w.data == value);
    await tester.tap(title('Прошлая встреча'));
    await waitFor(tester, find.byType(MeetingView));

    await selectIcon('pause');
    await tester.pump();
    expectIcon('paused', ['resume', 'stop']);
    expect(title('Прошлая встреча'), findsNWidgets(2));
    final stopped = selectIcon('stop');
    await waitFor(tester, find.text('Встреча без речи'));
    await stopped;
    expectIcon('idle', ['start']);
    expect(find.text('встреча'), findsOneWidget);
    expect(find.text('Найдено: 2'), findsOneWidget);
    expect(title('Прошлая встреча'), findsNWidgets(2));
    expect(title('Встреча без речи'), findsOneWidget);
    await closeWindow(tester);
  }, variant: macOS);

  testWidgets('запуск и остановка из иконки оставляют открытым чат с черновиком вопроса', (tester) async {
    await models.start();
    await openWindow(tester, withIcon: true);
    await tester.tap(nav('Спросить'));
    final question = find.descendant(of: find.byType(ChatPage), matching: find.byType(EditableText));
    await waitFor(tester, question);
    const draft = 'Кто готовит отчет?';
    await tester.enterText(question, draft);

    await selectIcon('start');
    await tester.pump();
    expectIcon('recording', ['pause', 'stop']);
    expect(find.text(draft), findsOneWidget);
    final stopped = selectIcon('stop');
    // встреча обрабатывается в фоне, чат остаётся на экране: колонки встреч сейчас нет
    await waitFor(tester, find.text('Встреча без речи'), expected: findsNothing);
    for (var i = 0; i < 30; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    await stopped;
    expectIcon('idle', ['start']);
    expect(find.byType(ChatPage), findsOneWidget);
    expect(find.text(draft), findsOneWidget);
    // новая встреча — в списке встреч, чат остался открытым
    await tester.tap(nav('Встречи'));
    await waitFor(tester, find.text('Встреча без речи'));
    await closeWindow(tester);
  }, variant: macOS);

  testWidgets('отказ в доступе к микрофону виден в окне, уведомление приходит только для запуска из иконки', (
    tester,
  ) async {
    const denial = 'доступ к микрофону не выдан';
    messenger.setMockMethodCallHandler(const MethodChannel('meet_capture'), (call) async {
      throw PlatformException(code: 'permission', message: denial);
    });
    await openWindow(tester, withIcon: true);
    await tester.tap(find.byType(SidebarRecordButton));
    await waitFor(tester, button('start'));
    await tester.tap(button('start'));
    await waitFor(tester, find.text(denial));
    expect(idleNow(), findsOneWidget);
    expect(menuItem('Начать запись')['enabled'], isTrue);
    final notifications = calls.where((call) => call.method == 'notify');
    expect(notifications, isEmpty);

    final failed = selectIcon('start');
    await waitFor(tester, find.text(denial));
    await failed;
    expectIcon('idle', ['start']);
    expect(notifications.single.arguments, {'title': 'Не удалось начать запись', 'body': denial});
    expect(await tester.runAsync(meetingStore.list), hasLength(1));
    await closeWindow(tester);
  }, variant: macOS);

  testWidgets('выход во время записи спрашивает и сохраняет встречу; окно знает, что идёт запись', (tester) async {
    const system = MethodChannel('znaika/system');
    final recordingFlags = <bool>[];
    var questions = 0;
    bool? confirm;
    messenger.setMockMethodCallHandler(system, (call) async {
      if (call.method == 'recording') recordingFlags.add(call.arguments as bool);
      if (call.method != 'confirmQuit') return null;
      questions++;
      return confirm;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(system, null));
    await models.start();
    await openWindow(tester, withIcon: true);
    // Без записи выход ни о чём не спрашивает.
    expect(await beforeExit!(), isTrue);
    expect(questions, 0);

    await selectIcon('start');
    await tester.pump();
    expect(recordingFlags, [true]);
    confirm = false;
    expect(await beforeExit!(), isFalse);
    expect(questions, 1);
    expectIcon('recording', ['pause', 'stop']);

    confirm = true;
    bool? allowed;
    unawaited(beforeExit!().then((value) => allowed = value));
    await waitFor(tester, find.text('Встреча без речи'));
    expect(allowed, isTrue);
    expect(questions, 2);
    expectIcon('idle', ['start']);
    expect(recordingFlags, [true, false]);
    await closeWindow(tester);
    expect(beforeExit, isNull);
  }, variant: macOS);

  testWidgets('выход, пока запись ещё запускается, отменяется', (tester) async {
    const system = MethodChannel('znaika/system');
    messenger.setMockMethodCallHandler(system, (call) async => call.method == 'confirmQuit' ? true : null);
    addTearDown(() => messenger.setMockMethodCallHandler(system, null));
    final permission = Completer<Object?>();
    messenger.setMockMethodCallHandler(const MethodChannel('meet_capture'), (call) async {
      if (call.method == 'start') return permission.future;
      if (call.method == 'stop') return {'files': []};
      throw MissingPluginException(call.method);
    });
    await models.start();
    await openWindow(tester, withIcon: true);
    final starting = selectIcon('start');
    await tester.pump();
    bool? allowed;
    unawaited(beforeExit!().then((value) => allowed = value));
    await tester.pump(const Duration(seconds: 11));
    expect(allowed, isFalse);
    permission.completeError(PlatformException(code: 'start', message: 'Нет доступа к микрофону'));
    var started = false;
    unawaited(starting.then((_) => started = true));
    for (var i = 0; i < 100 && !started; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
      await tester.pump(const Duration(milliseconds: 100));
    }
    expectIcon('idle', ['start']);
    expect(await beforeExit!(), isTrue);
    await closeWindow(tester);
  }, variant: macOS);

  testWidgets('старт из иконки, пока на окно не смотрят, — во «Встречах» запись, а не последняя встреча', (
    tester,
  ) async {
    await models.start();
    await openWindow(tester, withIcon: true);
    await tester.tap(find.text('Прошлая встреча').first);
    await waitFor(tester, find.byType(MeetingView));

    // Знайка не активна: старт из строки меню во время звонка
    looking = false;
    await selectIcon('start');
    looking = true;
    await waitFor(tester, recordingNow);
    expect(find.byType(MeetingView), findsNothing);
    final stopped = selectIcon('stop');
    await waitFor(tester, find.text('Встреча без речи'));
    await stopped;

    // На окно смотрят — открытая встреча остаётся
    await tester.tap(find.text('Прошлая встреча').first);
    await waitFor(tester, find.byType(MeetingView));
    await selectIcon('start');
    await tester.pump();
    expect(tester.widget<MeetingView>(find.byType(MeetingView)).meeting.title, 'Прошлая встреча');
    expect(recordingNow, findsNothing);

    // Из чата раздел не меняется, но «Встречи» встречают записью
    final secondStop = selectIcon('stop');
    await waitFor(tester, find.text('Встреча без речи'), expected: findsNWidgets(2));
    await secondStop;
    await tester.tap(nav('Спросить'));
    await waitFor(tester, find.byType(ChatPage));
    looking = false;
    await selectIcon('start');
    looking = true;
    await waitFor(tester, find.byType(SidebarRecordButton));
    expectIcon('recording', ['pause', 'stop']);
    expect(find.byType(ChatPage), findsOneWidget);
    await tester.tap(nav('Встречи'));
    await waitFor(tester, recordingNow);
    expect(find.byType(MeetingView), findsNothing);
    final lastStop = selectIcon('stop');
    await waitFor(tester, find.text('Встреча без речи'), expected: findsNWidgets(3));
    await lastStop;
    await closeWindow(tester);
  }, variant: macOS);
}

// даем завершиться отложенному обновлению боковой панели macos_window_utils
Future<void> closeWindow(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 5));
  await tester.pump(Duration.zero);
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 1));
}
