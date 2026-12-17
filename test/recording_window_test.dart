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
import 'package:znaika/meetings.dart';
import 'package:znaika/model_manager.dart';
import 'package:znaika/model_manifest.dart';
import 'package:znaika/transcriber.dart';
import 'package:znaika/ui.dart';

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
  PackageState stateOf(ModelPackage p) => installed
      ? PackageState(PackageStatus.ready, received: p.size)
      : const PackageState(PackageStatus.missing);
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

  void expectIcon(String dot, List<String> actions) {
    final menu = icon();
    expect(menu['dot'], dot);
    expect([for (final item in menu['items']) if (item['enabled']) item['action']], actions);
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

  Future<void> openWindow(WidgetTester tester, {bool withIcon = false}) async {
    if (withIcon) menuBarSetting.set(true);
    await tester.pumpWidget(MacosApp(home: HomePage(startLive: (_) async => _SilentLive())));
    await waitFor(tester, find.text('Прошлая встреча'));
  }

  Future<void> openPrevious(WidgetTester tester) async {
    await openWindow(tester);
    await tester.tap(find.text('Прошлая встреча'));
    await waitFor(tester, find.text('Шаблон:'));
    expect(find.text('Начать запись'), findsNothing);
  }

  Future<void> changeTemplate(WidgetTester tester, String name) async {
    await tester.tap(find.text('Рабочая встреча'));
    await tester.pumpAndSettle();
    await tester.tap(find.text(name).last);
    await tester.pumpAndSettle();
    expect(find.text(name), findsOneWidget);
  }

  testWidgets('флажок сразу меняет видимость иконки и запрашивает разрешение только при первом включении', (tester) async {
    await openPrevious(tester);
    expect(calls, isEmpty);
    await select('Настройки…');
    await tester.pumpAndSettle();
    final checkbox = find.byType(MacosCheckbox);
    await tester.tap(checkbox);
    await tester.pump();
    expect(calls.map((c) => c.method), unorderedEquals(['show', 'requestPermission']));
    calls.clear();
    await tester.tap(checkbox);
    await tester.pump();
    permission.complete();
    await tester.pump();
    expect(calls.last.method, 'hide');
    expect(tester.widget<MacosCheckbox>(checkbox).value, isFalse);
    await tester.tap(checkbox);
    await tester.pump();
    expect(calls.map((c) => c.method), ['hide', 'show']);
    await closeWindow(tester);
    expect(calls.last.method, 'hide');
    calls.clear();
    await openWindow(tester);
    expect(calls.single.method, 'show');
    await closeWindow(tester);
  }, variant: macOS);

  testWidgets('при сохраненном флажке иконка появляется один раз после первоначальной настройки', (tester) async {
    menuBarSetting.set(true);
    await tester.pumpWidget(const ZnaikaApp());
    await waitFor(tester, find.text('Подготовка Znaika'));
    expect(calls, isEmpty);
    final download = find.widgetWithText(PushButton, 'Скачать');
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

  testWidgets('Cmd+N открывает экран записи без запуска захвата', (tester) async {
    await openPrevious(tester);
    final item = menuItem('Новая запись');
    expect(item['shortcutTrigger'], LogicalKeyboardKey.keyN.keyId);
    expect(item['shortcutModifiers'], 1); // Cmd
    await select('Новая запись');
    await tester.pumpAndSettle();
    expect(find.text('Начать запись'), findsOneWidget);
    expect(menuItem('Начать запись')['enabled'], isTrue);
    await closeWindow(tester);
  }, variant: macOS);

  testWidgets('старт из меню "Встреча", пауза в окне и остановка из меню открывают одну новую встречу', (tester) async {
    await openPrevious(tester);
    await select('Начать запись');
    await waitFor(tester, find.text('Микрофон: Тестовый микрофон'));
    expect(menuItem('Остановить запись')['enabled'], isTrue);
    await tester.tap(find.byType(PauseButton));
    await tester.pump();
    expect(find.text('Пауза'), findsOneWidget);
    await tester.tap(find.text('Прошлая встреча'));
    await waitFor(tester, find.text('Шаблон:'));
    expect(find.text('Пауза'), findsNothing);
    await select('Остановить запись');

    // одна встреча в боковой панели и ее заголовок в открытом окне
    await waitFor(tester, find.text('Встреча без речи'));
    await waitFor(tester, find.textContaining('17 с'));
    expect(find.text('Встреча без речи'), findsNWidgets(2));
    expect(find.text('Прошлая встреча'), findsOneWidget);
    expect(find.byType(PauseButton), findsNothing);
    expect(menuItem('Начать запись')['enabled'], isTrue);
    expect(File('$dir/transcript.md').existsSync(), isTrue);
    await closeWindow(tester);
  }, variant: macOS);

  testWidgets('отпускание кнопки после команды из иконки не продолжает и не начинает запись', (tester) async {
    await openWindow(tester, withIcon: true);
    await selectIcon('start');
    await waitFor(tester, find.text('Микрофон: Тестовый микрофон'));
    final pause = await tester.startGesture(tester.getCenter(find.byType(PauseButton)));
    await selectIcon('pause');
    await tester.pump();
    await pause.up();
    await tester.pump();
    expectIcon('yellow', ['resume', 'stop']);

    final stop = await tester.startGesture(tester.getCenter(find.byType(RecordButton)));
    final stopped = selectIcon('stop');
    await waitFor(tester, find.text('Встреча без речи'));
    await stopped;
    await stop.up();
    await tester.pump();
    expectIcon('white', ['start']);
    await closeWindow(tester);
  }, variant: macOS);

  testWidgets('старт из иконки сбрасывает предварительный выбор, остановка в окне открывает встречу с новым шаблоном', (tester) async {
    await openWindow(tester, withIcon: true);
    expectIcon('white', ['start']);
    await changeTemplate(tester, 'Дейли');

    await selectIcon('start');
    await waitFor(tester, find.text('Микрофон: Тестовый микрофон'));
    expectIcon('red', ['pause', 'stop']);
    expect(find.text('Рабочая встреча'), findsOneWidget);
    expect(await tester.runAsync(() => Meeting.noteTemplateIdOf(Directory(dir))), 'work');
    await tester.tap(find.byType(PauseButton));
    await tester.pump();
    expect(find.text('Пауза'), findsOneWidget);
    expectIcon('yellow', ['resume', 'stop']);
    await changeTemplate(tester, 'Ретро');

    await selectIcon('resume');
    await tester.pump();
    expectIcon('red', ['pause', 'stop']);
    expect(find.text('Микрофон: Тестовый микрофон'), findsOneWidget);
    await tester.tap(find.byType(RecordButton));
    await waitFor(tester, find.text('Встреча без речи'));
    await waitFor(tester, find.textContaining('17 с'));
    expectIcon('white', ['start']);
    expect(find.text('Встреча без речи'), findsNWidgets(2));
    expect(await tester.runAsync(() => Meeting.noteTemplateIdOf(Directory(dir))), 'retro');
    await closeWindow(tester);
  }, variant: macOS);

  testWidgets('пауза и остановка из иконки сохраняют поиск и открытую встречу после старта в окне', (tester) async {
    await openWindow(tester, withIcon: true);
    await tester.tap(find.byType(RecordButton));
    await waitFor(tester, find.text('Микрофон: Тестовый микрофон'));
    expectIcon('red', ['pause', 'stop']);
    final search = find.descendant(of: find.byType(MacosSearchField), matching: find.byType(EditableText));
    await tester.enterText(search, 'встреча');
    await waitFor(tester, find.text('Найдено: 1'));
    // в результате поиска тот же текст встречается еще и в подсвеченном фрагменте
    Finder title(String value) => find.byWidgetPredicate((w) => w is Text && w.data == value);
    await tester.tap(title('Прошлая встреча'));
    await waitFor(tester, find.text('Шаблон:'));

    await selectIcon('pause');
    await tester.pump();
    expectIcon('yellow', ['resume', 'stop']);
    expect(title('Прошлая встреча'), findsNWidgets(2));
    final stopped = selectIcon('stop');
    await waitFor(tester, find.text('Встреча без речи'));
    await stopped;
    expectIcon('white', ['start']);
    expect(find.text('встреча'), findsOneWidget);
    expect(find.text('Найдено: 2'), findsOneWidget);
    expect(title('Прошлая встреча'), findsNWidgets(2));
    expect(title('Встреча без речи'), findsOneWidget);
    await closeWindow(tester);
  }, variant: macOS);

  testWidgets('запуск и остановка из иконки оставляют открытым чат с черновиком вопроса', (tester) async {
    await models.start();
    await openWindow(tester, withIcon: true);
    final unavailable = find.ancestor(of: find.text('Чат'), matching: find.byType(MacosTooltip));
    await waitFor(tester, unavailable, expected: findsNothing);
    await tester.tap(find.text('Чат'));
    await waitFor(tester, find.text('Чат по встречам'));
    const draft = 'Кто готовит отчет?';
    final question = find.descendant(of: find.byType(ChatPage), matching: find.byType(EditableText));
    await tester.enterText(question, draft);

    await selectIcon('start');
    await tester.pump();
    expectIcon('red', ['pause', 'stop']);
    expect(find.text(draft), findsOneWidget);
    final stopped = selectIcon('stop');
    await waitFor(tester, find.text('Встреча без речи'));
    await stopped;
    expectIcon('white', ['start']);
    expect(find.text('Встреча без речи'), findsOneWidget);
    expect(find.text('Чат по встречам'), findsOneWidget);
    expect(find.text(draft), findsOneWidget);
    await closeWindow(tester);
  }, variant: macOS);

  testWidgets('отказ в доступе к микрофону виден в окне, уведомление приходит только для запуска из иконки', (tester) async {
    const denial = 'доступ к микрофону не выдан';
    messenger.setMockMethodCallHandler(const MethodChannel('meet_capture'), (call) async {
      throw PlatformException(code: 'permission', message: denial);
    });
    await openWindow(tester, withIcon: true);
    await tester.tap(find.byType(RecordButton));
    await waitFor(tester, find.text(denial));
    expect(find.text('Начать запись'), findsOneWidget);
    expect(menuItem('Начать запись')['enabled'], isTrue);
    final notifications = calls.where((call) => call.method == 'notify');
    expect(notifications, isEmpty);

    final failed = selectIcon('start');
    await waitFor(tester, find.text(denial));
    await failed;
    expectIcon('white', ['start']);
    expect(notifications.single.arguments, {'title': 'Не удалось начать запись', 'body': denial});
    expect(await tester.runAsync(meetingStore.list), hasLength(1));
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
