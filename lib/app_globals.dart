import 'dart:io';

import 'audio_retention.dart';
import 'auto_export.dart';
import 'chats.dart';
import 'meetings.dart';
import 'menu_bar_setting.dart';
import 'model_manager.dart';
import 'note_templates.dart';
import 'panel_layout.dart';
import 'summarizer.dart';
import 'summary_models.dart';
import 'user_name.dart';

/// Данные приложения (встречи, модели): ~/Library/Application Support/Znaika
/// (data_folders.dart, docs/adr/0018).
late final Directory appSupportDir;

/// Пересоздаваемое (кэш GPU-ядер Gemma): ~/Library/Caches/Znaika.
/// Time Machine его не бэкапит, macOS может чистить при нехватке места.
late final Directory appCacheDir;

/// Встречи: папки в recordings и их индекс в znaika.sqlite.
late final MeetingStore meetingStore;

/// Чаты «Спросить»: файлы в chats (docs/adr/0021). Тесты подменяют его своим.
ChatStore get chatStore => _chatStore ??= ChatStore(Directory('${appSupportDir.path}/chats'));
set chatStore(ChatStore store) => _chatStore = store;
ChatStore? _chatStore;

/// Модели: проверка и загрузка при первом запуске.
late final ModelManager modelManager;

/// Gemma для заметок — одна на всё приложение (создаётся при первом обращении).
/// Кэш GPU-ядер — litert-lm-f32: ядра под float32 (см. LlmEngine.load); старый
/// litert-lm (float16) Summarizer удаляет.
final summarizer = Summarizer(
  modelsDir: modelsDir,
  cacheDir: '${appCacheDir.path}/litert-lm-f32',
  staleCacheDirs: ['${appCacheDir.path}/litert-lm'],
  modelFile: () => summaryModelChoice.effective.file,
);

/// Какой моделью писать заметки (выбор — щелчком по её названию у кнопок окна).
final summaryModelChoice = SummaryModelChoice(File('${appSupportDir.path}/settings.json'));

/// Автоэкспорт Markdown встреч в выбранную папку (Настройки…).
final autoExport = AutoExport(File('${appSupportDir.path}/settings.json'));
final noteTemplates = NoteTemplates(File('${appSupportDir.path}/settings.json'));

/// Ширина и свёрнутость панелей окна.
final panelLayout = PanelLayout(File('${appSupportDir.path}/settings.json'));

/// Срок хранения звука встреч (Настройки → Основные).
final audioRetention = AudioRetention(File('${appSupportDir.path}/settings.json'));

/// «Ваше имя» (Настройки → Основные).
final userName = UserName(File('${appSupportDir.path}/settings.json'));
final menuBarSetting = MenuBarSetting(File('${appSupportDir.path}/settings.json'));

/// Спрашивается перед выходом из приложения (lib/main.dart); false — выход отменён.
/// Ставит основной экран: во время записи он спрашивает, остановить ли её.
Future<bool> Function()? beforeExit;

/// Модели (GigaAM, Silero VAD, Gemma); скачиваются при первом запуске (ModelManager).
String get modelsDir => '${appSupportDir.path}/models';

/// Самопроверка из терминала (ZNAIKA_*): экран загрузки моделей не показываем.
bool get selftestMode =>
    Platform.environment.keys.any((k) => k.startsWith('ZNAIKA_') && k != 'ZNAIKA_SHOW_SETUP');

/// ZNAIKA_SHOW_SETUP=1 — показать экран загрузки моделей, даже если всё скачано
/// (посмотреть, как он выглядит): `open -n --env ZNAIKA_SHOW_SETUP=1 znaika.app`.
bool get showSetupScreen => Platform.environment['ZNAIKA_SHOW_SETUP'] == '1';
