import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitResponse;

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:path_provider/path_provider.dart';

import 'app_globals.dart';
import 'data_folders.dart';
import 'database.dart';
import 'home_page.dart';
import 'log.dart';
import 'meetings.dart';
import 'model_manager.dart';
import 'model_manifest.dart';
import 'setup_page.dart';
import 'ui.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Системные папки — от системы, а не от HOME (так их подменяет и CFFIXED_USER_HOME);
  // path_provider добавляет к ним идентификатор приложения — берём родителя.
  // Прежние папки по идентификатору переезжают в «Znaika» (docs/adr/0018).
  final home = Platform.environment['HOME'];
  if (home != null) await migrateLegacyLogs(Directory('$home/Library/Logs'));
  appSupportDir = await migrateDataFolder((await getApplicationSupportDirectory()).parent, log: logLine);
  appCacheDir = await migrateDataFolder((await getApplicationCacheDirectory()).parent, log: logLine);
  await migrateLegacyDatabase(appSupportDir);
  stdout.writeln('Данные: ${appSupportDir.path}');
  stdout.writeln('Кэш: ${appCacheDir.path}');
  await _removeLegacyCache();
  meetingStore = MeetingStore(
    Directory('${appSupportDir.path}/recordings'),
    AppDatabase.open(File('${appSupportDir.path}/znaika.sqlite')),
  );
  modelManager = ModelManager(Directory(modelsDir));
  // Модель для заметок по умолчанию — по памяти этого Mac (если пользователь ещё не выбирал).
  summaryModelChoice.recommend(recommendedSummaryModel(await _physicalMemory()));
  // ZNAIKA_DOWNLOAD=N — проверить модели, качать N секунд, поставить на паузу и выйти.
  final downloadSeconds = int.tryParse(Platform.environment['ZNAIKA_DOWNLOAD'] ?? '');
  if (downloadSeconds != null) return _downloadSelftest(downloadSeconds);

  // Окно как у современных приложений macOS: заголовок прозрачный, контент
  // (и полупрозрачная боковая панель) — на всю высоту окна, под кнопками окна.
  await const MacosWindowUtilsConfig().apply();
  await WindowManipulator.setWindowMinSize(const Size(760, 520));
  runApp(const ZnaikaApp());
}

Future<void> _downloadSelftest(int seconds) async {
  String line() => [
        for (final p in modelManager.requiredPackages)
          '${p.id}=${modelManager.stateOf(p).status.name}'
              ' ${formatBytes(modelManager.stateOf(p).received)}/${formatBytes(p.size)}',
        if (modelManager.speed > 0) '${formatBytes(modelManager.speed)}/с',
        if (modelManager.error != null) 'ошибка: ${modelManager.error}',
      ].join('  ');
  final watch = Stopwatch()..start();
  await modelManager.check();
  stdout.writeln('SELFTEST проверка ${watch.elapsedMilliseconds} мс: ${line()}');
  await modelManager.start();
  while (modelManager.downloading && watch.elapsed.inSeconds < seconds) {
    await Future<void>.delayed(const Duration(seconds: 5));
    stdout.writeln('SELFTEST ${watch.elapsed.inSeconds} с: ${line()}');
  }
  if (modelManager.downloading) modelManager.pause();
  stdout.writeln('SELFTEST итог: ${line()}');
  for (final p in modelManager.requiredPackages) {
    final error = modelManager.stateOf(p).error;
    if (error != null) stdout.writeln('SELFTEST ${p.id}: $error');
  }
  exit(0);
}

/// Объём памяти Mac; без нативной части (тесты) — 16 ГБ.
Future<int> _physicalMemory() async {
  try {
    return await const MethodChannel('znaika/system').invokeMethod<int>('physicalMemory') ?? 16 << 30;
  } catch (_) {
    return 16 << 30;
  }
}

/// Ранние сборки клали кэш GPU-ядер в Application Support; теперь он в Caches.
/// Это кэш (~2 ГБ), он пересоздаётся сам, поэтому старую копию просто удаляем.
Future<void> _removeLegacyCache() async {
  final legacy = Directory('${appSupportDir.path}/cache');
  if (await legacy.exists()) {
    await legacy.delete(recursive: true);
    stdout.writeln('Удалён старый кэш: ${legacy.path}');
  }
  // Убранные модели заметок (и их недокачанные .part): место на диске им больше не нужно.
  // Если такая модель была выбрана, выбор сам вернётся к рекомендованной (SummaryModelChoice).
  for (final name in droppedModelFiles) {
    for (final file in [File('$modelsDir/$name'), File('$modelsDir/$name.part')]) {
      if (await file.exists()) {
        await file.delete();
        logLine('Удалена убранная модель: ${file.path}');
      }
    }
  }
}

class ZnaikaApp extends StatelessWidget {
  const ZnaikaApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MacosApp(
      title: 'Znaika',
      // Светлая или тёмная — как в системе; акцентный цвет macos_ui берёт системный.
      // isMainWindow явно: без него macos_ui в светлой теме рисует поверх отмеченного
      // флажка белую «тень» как у неактивного окна — галочка не видна.
      theme: withEmojiFallback(MacosThemeData.light(isMainWindow: true)),
      darkTheme: withEmojiFallback(MacosThemeData.dark(isMainWindow: true)),
      themeMode: ThemeMode.system,
      // Русские подписи стандартных элементов (контекстное меню «Скопировать» и т. п.).
      locale: const Locale('ru'),
      supportedLocales: const [Locale('ru'), Locale('en')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      debugShowCheckedModeBanner: false,
      home: const _Root(),
    );
  }
}

/// Пока не готовы модели расшифровки — экран загрузки, затем основное окно.
class _Root extends StatefulWidget {
  const _Root();

  @override
  State<_Root> createState() => _RootState();
}

class _RootState extends State<_Root> {
  bool _proceeded = selftestMode;
  bool _checked = false;

  /// Выход без закрытия SQLite. sqlite3Close при выходе падает (EXC_BAD_ACCESS, вызов по
  /// нулевому адресу): sqlite3.framework оказывается загружен в процесс дважды, и закрытие
  /// уходит во вторую, неинициализированную копию. Так падало и закрытие фоновым изолятом
  /// drift при остановке Dart VM (1.0.1–1.0.3), и явное `db.close()` (1.0.4–1.0.6).
  /// Поэтому дожидаемся, пока база выполнит всё из очереди, и завершаем процесс сразу:
  /// записанное уже на диске, а незакрытый файл SQLite штатно открывает при следующем запуске.
  late final _lifecycle = AppLifecycleListener(onExitRequested: _exitWithoutClosingDb);

  Future<AppExitResponse> _exitWithoutClosingDb() async {
    try {
      if (await beforeExit?.call() == false) return AppExitResponse.cancel;
    } catch (e) {
      logLine('Выход: не удалось остановить запись: $e');
    }
    try {
      // Запрос встаёт в очередь базы за всеми начатыми — когда он выполнен, выполнены и они.
      await meetingStore.db.customSelect('SELECT 1').get().timeout(const Duration(seconds: 3));
      logLine('Выход: база дописана');
    } catch (e) {
      logLine('Выход: база не ответила за 3 с: $e');
    }
    exit(0);
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _lifecycle;
    if (!selftestMode) {
      modelManager.check().then((_) {
        if (!mounted) return;
        setState(() {
          _checked = true;
          // Запись и расшифровка работают — экран загрузки не нужен; остальное
          // (новые необязательные модели после обновления, Gemma) докачается в фоне.
          if (modelManager.transcriptionReady && !showSetupScreen) {
            _proceeded = true;
            if (!modelManager.allReady) modelManager.start();
          } else if (modelManager.shouldResume) {
            // Экран загрузки после перезапуска посреди загрузки: продолжаем сами,
            // «Продолжить загрузку» остаётся только после явной «Паузы».
            modelManager.start();
          }
        });
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_proceeded) return const HomePage();
    return SetupPage(models: modelManager, onContinue: _checked ? () => setState(() => _proceeded = true) : () {});
  }
}
