import 'dart:async';
import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:macos_ui/macos_ui.dart';

import 'app_globals.dart';
import 'audio_retention.dart';
import 'auto_export.dart';
import 'meetings.dart';
import 'model_manager.dart' show formatBytes;
import 'note_templates_panel.dart';
import 'platform_files.dart';
import 'recorder_page.dart' show openSystemAudioSettings;
import 'summary_models.dart';
import 'ui.dart';
import 'user_name.dart';
import 'window_shell.dart';

/// Вкладки настроек — в порядке их показа.
enum SettingsTab {
  general('Основные', CupertinoIcons.gear_alt_fill, Color(0xFF8E8E93)),
  recording('Запись', CupertinoIcons.mic_fill, Color(0xFFFF3B30)),
  models('Модели', CupertinoIcons.sparkles, Color(0xFFAF52DE)),
  templates('Шаблоны', CupertinoIcons.doc_text_fill, Color(0xFFFF9500)),
  export('Экспорт', CupertinoIcons.square_arrow_up_fill, Color(0xFF0A84FF));

  const SettingsTab(this.label, this.icon, this.color);

  final String label;
  final IconData icon;
  final Color color;
}

/// Колонка списка в разделе «Настройки»: вкладки, как в «Системных настройках».
class SettingsTabList extends StatelessWidget {
  const SettingsTabList({super.key, required this.selected, required this.onSelect});

  final SettingsTab selected;
  final void Function(SettingsTab tab) onSelect;

  @override
  Widget build(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    return ListView(
      // Заголовок колонки — на линии кнопок окна, как поиск в колонке встреч.
      padding: const EdgeInsets.fromLTRB(Gap.related, 18, Gap.related, Gap.small),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(Gap.tiny, 0, Gap.tiny, Gap.small),
          child: Text('Настройки', style: typography.headline),
        ),
        for (final tab in SettingsTab.values) _TabRow(tab: tab, selected: tab == selected, onTap: () => onSelect(tab)),
      ],
    );
  }
}

class _TabRow extends StatelessWidget {
  const _TabRow({required this.tab, required this.selected, required this.onTap});

  final SettingsTab tab;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    return Semantics(
      button: true,
      selected: selected,
      label: tab.label,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          height: 32,
          padding: const EdgeInsets.symmetric(horizontal: Gap.tiny + 2),
          decoration: BoxDecoration(
            // Серая плашка, как у разделов боковой панели: вкладка — навигация, а не выделение.
            color: selected ? selectedRow(context) : null,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Row(
            children: [
              Container(
                width: 20,
                height: 20,
                decoration: BoxDecoration(color: tab.color, borderRadius: BorderRadius.circular(5)),
                child: Icon(tab.icon, size: 13, color: MacosColors.white),
              ),
              const SizedBox(width: Gap.related),
              Text(tab.label, style: theme.typography.body.copyWith(fontWeight: selected ? FontWeight.w600 : null)),
            ],
          ),
        ),
      ),
    );
  }
}

/// Раздел «Настройки» в основной области: заголовок вкладки и её содержимое.
/// [templateRequest] — «Изменить шаблоны…» у встречи: вкладка «Шаблоны» открывается на шаблоне
/// встречи; растущий номер открывает её заново, даже если вкладка уже на экране.
class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.tab, required this.exportAll, this.templateRequest});

  final SettingsTab tab;
  final ({int n, String id})? templateRequest;

  /// Выгрузить в папку автоэкспорта все встречи; сколько выгружено.
  final Future<int> Function() exportAll;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  @override
  Widget build(BuildContext context) {
    return MacosScaffold(
      toolBar: pageToolBar(title: widget.tab.label),
      children: [
        ContentArea(
          builder: (context, scrollController) => SingleChildScrollView(
            controller: scrollController,
            padding: const EdgeInsets.fromLTRB(Gap.group, Gap.tiny, Gap.group + Gap.small, Gap.group * 2),
            child: Align(
              alignment: Alignment.topLeft,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 780),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    switch (widget.tab) {
                      SettingsTab.general => const _GeneralTab(),
                      SettingsTab.recording => const _RecordingTab(),
                      SettingsTab.models => const SummaryModelsPanel(),
                      SettingsTab.templates => NoteTemplatesPanel(
                        key: ValueKey(widget.templateRequest?.n),
                        initialTemplateId: widget.templateRequest?.id,
                      ),
                      SettingsTab.export => _ExportTab(exportAll: widget.exportAll),
                    },
                  ],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// Строка группы настроек: подпись и пояснение слева, элемент управления справа.
class SettingsRow extends StatelessWidget {
  const SettingsRow({super.key, required this.label, this.hint, this.control});

  final String label;
  final String? hint;
  final Widget? control;

  @override
  Widget build(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    final text = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: typography.body),
        if (hint case final hint?) ...[
          const SizedBox(height: 2),
          Text(hint, style: typography.callout.copyWith(color: secondaryLabel(context))),
        ],
      ],
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Gap.tiny),
      // В узком окне элемент управления — под подписью, а не сбоку: иначе пояснение
      // сжимается в столбик по слову.
      child: LayoutBuilder(
        builder: (context, box) => box.maxWidth < _sideBySide || control == null
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  text,
                  if (control != null) ...[const SizedBox(height: Gap.tiny), control!],
                ],
              )
            : Row(
                children: [
                  Expanded(child: text),
                  const SizedBox(width: Gap.small),
                  control!,
                ],
              ),
      ),
    );
  }

  /// Уже — подпись и элемент управления друг под другом.
  static const _sideBySide = 520.0;
}

/// Группа строк с разделителями; [title] — над группой, [footer] — под ней.
class SettingsGroup extends StatelessWidget {
  const SettingsGroup({super.key, this.title, required this.rows, this.footer});

  final String? title;
  final List<Widget> rows;
  final String? footer;

  @override
  Widget build(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    return Padding(
      padding: const EdgeInsets.only(bottom: Gap.group),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title case final title?) SectionHeader(title),
          GroupBox(
            padding: const EdgeInsets.symmetric(horizontal: Gap.small, vertical: Gap.tiny),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (i, row) in rows.indexed) ...[
                  if (i > 0) Container(height: 1, color: MacosTheme.of(context).dividerColor),
                  row,
                ],
              ],
            ),
          ),
          if (footer case final footer?)
            Padding(
              padding: const EdgeInsets.fromLTRB(2, Gap.tiny, 2, 0),
              child: Text(footer, style: typography.callout.copyWith(color: secondaryLabel(context))),
            ),
        ],
      ),
    );
  }
}

/// «Основные»: ваше имя — сохраняется по мере ввода.
class _GeneralTab extends StatefulWidget {
  const _GeneralTab();

  @override
  State<_GeneralTab> createState() => _GeneralTabState();
}

class _GeneralTabState extends State<_GeneralTab> {
  late final _userName = TextEditingController(text: userName.name ?? '');

  /// Имя не сохранилось (ошибка записи settings.json).
  String? _nameError;

  /// Флажок иконки в строке меню не сохранился.
  String? _menuBarError;

  @override
  void initState() {
    super.initState();
    audioRetention.removals.addListener(_remeasure);
  }

  /// Иконка в строке меню появляется и исчезает сразу (docs/spec/menu-bar-recording.md).
  void _saveMenuBar(bool value) {
    try {
      menuBarSetting.set(value);
      setState(() => _menuBarError = null);
    } on FileSystemException {
      setState(() => _menuBarError = 'Не удалось сохранить настройку. Проверьте доступ к файлу settings.json');
    }
  }

  @override
  void dispose() {
    audioRetention.removals.removeListener(_remeasure);
    _userName.dispose();
    super.dispose();
  }

  /// Звук старых встреч убран — места на диске стало больше.
  void _remeasure() => setState(() => _usage = _measureUsage());

  void _saveUserName(String name) {
    try {
      userName.set(name);
      if (_nameError != null) setState(() => _nameError = null);
    } on FileSystemException catch (e) {
      setState(() => _nameError = 'Не удалось сохранить имя: ${e.message}');
    }
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SettingsGroup(
          rows: [
            SettingsRow(
              label: 'Ваше имя',
              hint:
                  'По имени Znaika понимает, какие задачи ваши. В расшифровке ваши реплики '
                  'по-прежнему подписаны «Я».',
              control: SizedBox(
                width: 200,
                child: MacosTextField(
                  controller: _userName,
                  placeholder: 'Например, Анна',
                  placeholderStyle: placeholderStyle(context),
                  maxLength: maxUserNameLength,
                  onChanged: _saveUserName,
                ),
              ),
            ),
            SettingsRow(
              label: 'Показывать Znaika в строке меню',
              hint:
                  'Значок справа вверху: по нему видно, идёт ли запись, а в его меню — начать, '
                  'пауза и остановить, не переключаясь из приложения созвона. Пока значок виден, '
                  'закрытое окно только прячется.',
              control: ListenableBuilder(
                listenable: menuBarSetting,
                builder: (context, _) => MacosSwitch(value: menuBarSetting.enabled, onChanged: _saveMenuBar),
              ),
            ),
          ],
        ),
        if (_nameError case final error?) Callout(text: error, kind: CalloutKind.warning),
        if (_menuBarError case final error?) Callout(text: error, kind: CalloutKind.warning),
        if (_retentionError case final error?) Callout(text: error, kind: CalloutKind.warning),
        // Сколько хранить звук встреч; сколько места занимают встречи и модели; папка данных — в Finder.
        SettingsGroup(
          title: 'Хранение',
          rows: [
            SettingsRow(
              label: 'Запись звука встречи',
              hint:
                  'Около 14 МБ на час. Без записи останутся заметки и расшифровка, но не будет '
                  'прослушивания и переходов по времени.',
              control: ListenableBuilder(
                listenable: audioRetention,
                builder: (context, _) => MacosPopupButton<AudioRetentionPeriod>(
                  value: audioRetention.period,
                  onChanged: (period) {
                    if (period != null) unawaited(_setRetention(period));
                  },
                  items: [
                    for (final p in AudioRetentionPeriod.values) MacosPopupMenuItem(value: p, child: Text(p.label)),
                  ],
                ),
              ),
            ),
            SettingsRow(
              label: 'На диске',
              control: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  FutureBuilder(
                    future: _usage,
                    builder: (context, snapshot) => Text(switch (snapshot.data) {
                      (final meetings, final models) =>
                        'встречи ${formatBytes(meetings)} · модели ${formatBytes(models)}',
                      _ => '',
                    }, style: MacosTheme.of(context).typography.callout.copyWith(color: secondaryLabel(context))),
                  ),
                  const SizedBox(width: Gap.related),
                  PushButton(
                    controlSize: ControlSize.regular,
                    secondary: true,
                    onPressed: () => PlatformFiles.reveal(appSupportDir),
                    child: const Text('Показать в Finder'),
                  ),
                ],
              ),
            ),
          ],
        ),
      ],
    );
  }

  /// Срок хранения не сохранился (ошибка записи settings.json).
  String? _retentionError;

  /// Новый срок сразу заденет старые встречи — сначала спросить: звук уйдёт в Корзину.
  Future<void> _setRetention(AudioRetentionPeriod period) async {
    if (period.keep case final keep?) {
      final expired = await expiredAudio(meetingStore, keep);
      if (!mounted) return;
      if (expired.isNotEmpty && !await _confirmRemoval(period, expired)) return;
    }
    try {
      audioRetention.set(period);
      setState(() => _retentionError = null);
    } on FileSystemException catch (e) {
      setState(() => _retentionError = 'Не удалось сохранить срок хранения: ${e.message}');
    }
  }

  Future<bool> _confirmRemoval(AudioRetentionPeriod period, List<ExpiredAudio> expired) async {
    final bytes = expired.fold(0, (sum, e) => sum + e.bytes);
    final confirmed = await showMacosAlertDialog<bool>(
      context: context,
      builder: (context) => DestructiveDialog(
        child: MacosAlertDialog(
          appIcon: const MacosIcon(CupertinoIcons.trash, size: 48),
          title: Text(
            'Удалить звук ${plural(expired.length, 'встречи', 'встреч', 'встреч')} ${period.olderThan}?',
            textAlign: TextAlign.center,
          ),
          message: Text(
            '${formatBytes(bytes)} уйдут в Корзину. Заметки и расшифровка останутся.',
            textAlign: TextAlign.center,
          ),
          primaryButton: PushButton(
            controlSize: ControlSize.large,
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Удалить'),
          ),
          secondaryButton: PushButton(
            controlSize: ControlSize.large,
            secondary: true,
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Отменить'),
          ),
        ),
      ),
    );
    return confirmed == true;
  }

  /// Размер папок встреч и моделей.
  late Future<(int, int)> _usage = _measureUsage();

  Future<(int, int)> _measureUsage() async {
    Future<int> size(String path) async {
      final dir = Directory(path);
      if (!await dir.exists()) return 0;
      var total = 0;
      await for (final e in dir.list(recursive: true, followLinks: false)) {
        if (e is File) total += await e.length();
      }
      return total;
    }

    return (await size('${appSupportDir.path}/recordings'), await size(modelsDir));
  }
}

/// Разрешение на микрофон, как его видит macOS.
enum MicrophoneAccess { granted, denied, notDetermined }

/// Спросить macOS, разрешён ли микрофон; null — узнать не удалось.
Future<MicrophoneAccess?> microphoneAccess() async {
  try {
    final status = await const MethodChannel('znaika/system').invokeMethod<String>('microphoneAccess');
    return MicrophoneAccess.values.where((a) => a.name == status).firstOrNull;
  } on MissingPluginException {
    return null;
  } on PlatformException {
    return null;
  }
}

/// Тестам — подменить ответ macOS.
@visibleForTesting
Future<MicrophoneAccess?> Function() debugMicrophoneAccess = microphoneAccess;

/// «Системные настройки → Конфиденциальность и безопасность → Микрофон».
Future<void> openMicrophoneSettings() async {
  await Process.run('open', ['x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone']);
}

/// «Запись»: доступ к микрофону и системному звуку в macOS.
class _RecordingTab extends StatefulWidget {
  const _RecordingTab();

  @override
  State<_RecordingTab> createState() => _RecordingTabState();
}

class _RecordingTabState extends State<_RecordingTab> with WidgetsBindingObserver {
  MicrophoneAccess? _mic;
  bool _checked = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _check();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  // Разрешение меняют в «Системных настройках» — проверяем, когда возвращаются в Знайку.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _check();
  }

  Future<void> _check() async {
    final mic = await debugMicrophoneAccess();
    if (mounted) {
      setState(() {
        _mic = mic;
        _checked = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    final settingsButton = PushButton(
      controlSize: ControlSize.regular,
      secondary: true,
      onPressed: openMicrophoneSettings,
      child: const Text('Открыть настройки macOS…'),
    );
    final Widget? micStatus = switch (_mic) {
      _ when !_checked => null,
      MicrophoneAccess.granted => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          MacosIcon(CupertinoIcons.checkmark_alt, size: 16, color: MacosColors.systemGreenColor.resolveFrom(context)),
          const SizedBox(width: Gap.tiny),
          Text('Разрешён', style: typography.body.copyWith(color: secondaryLabel(context))),
        ],
      ),
      MicrophoneAccess.denied => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            'Не разрешён',
            style: typography.body.copyWith(color: MacosColors.systemOrangeColor.resolveFrom(context)),
          ),
          const SizedBox(width: Gap.related),
          settingsButton,
        ],
      ),
      MicrophoneAccess.notDetermined => Text(
        'macOS спросит при первой записи',
        style: typography.body.copyWith(color: secondaryLabel(context)),
      ),
      null => settingsButton,
    };
    return SettingsGroup(
      title: 'Доступ в macOS',
      rows: [
        SettingsRow(label: 'Микрофон', hint: 'Ваш голос. Без него встречу не записать.', control: micStatus),
        SettingsRow(
          label: 'Звук собеседников',
          hint:
              'В macOS это «Запись экрана и системного звука». Экран Znaika не записывает. '
              'macOS не сообщает приложениям, разрешено ли это, — проверьте здесь, если в записи '
              'не слышно собеседников.',
          control: PushButton(
            controlSize: ControlSize.regular,
            secondary: true,
            onPressed: openSystemAudioSettings,
            child: const Text('Открыть настройки macOS…'),
          ),
        ),
      ],
      footer: 'Если во время записи собеседников не слышно, экран записи предупредит об этом.',
    );
  }
}

/// «Экспорт»: автоэкспорт в Markdown — папка, имя файла, выгрузка всех встреч.
class _ExportTab extends StatefulWidget {
  const _ExportTab({required this.exportAll});

  final Future<int> Function() exportAll;

  @override
  State<_ExportTab> createState() => _ExportTabState();
}

class _ExportTabState extends State<_ExportTab> {
  late final _template = TextEditingController(text: autoExport.template);

  /// Итог «Выгрузить все встречи» или ошибка выбора папки.
  String? _status;
  bool _exporting = false;

  @override
  void dispose() {
    _template.dispose();
    super.dispose();
  }

  /// Шаблон сохраняется по мере ввода; пустой — стандартный (поле при этом не трогаем).
  void _saveTemplate(String text) {
    try {
      autoExport.setTemplate(text);
    } on FileSystemException catch (e) {
      setState(() => _status = 'Не удалось сохранить настройку: ${e.message}');
    }
  }

  void _resetTemplate() {
    _template.text = defaultExportTemplate;
    _saveTemplate(defaultExportTemplate);
  }

  Future<void> _chooseFolder() async {
    final path = await PlatformFiles.chooseFolder(current: autoExport.folder?.path);
    if (path == null || !mounted) return;
    try {
      autoExport.setFolder(Directory(path));
      setState(() => _status = null);
    } on FileSystemException catch (e) {
      setState(() => _status = 'Не удалось сохранить настройку: ${e.message}');
    }
  }

  void _turnOff() {
    try {
      autoExport.setFolder(null);
      setState(() => _status = null);
    } on FileSystemException catch (e) {
      setState(() => _status = 'Не удалось сохранить настройку: ${e.message}');
    }
  }

  Future<void> _exportAll() async {
    setState(() {
      _exporting = true;
      _status = null;
    });
    final count = await widget.exportAll();
    if (!mounted) return;
    setState(() {
      _exporting = false;
      _status = 'Выгружено встреч: $count';
    });
  }

  @override
  Widget build(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    final secondary = typography.callout.copyWith(color: secondaryLabel(context));
    return ListenableBuilder(
      listenable: autoExport,
      builder: (context, _) {
        final folder = autoExport.folder;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SettingsGroup(
              rows: [
                SettingsRow(
                  label: 'Сохранять встречи в Markdown',
                  hint:
                      'После обработки каждой встречи её заметки и расшифровка сохраняются файлом .md — '
                      'например, в хранилище Obsidian или в iCloud Drive. Файл обновляется вместе со встречей; '
                      'удаление встречи его не трогает.',
                  control: MacosSwitch(
                    value: folder != null,
                    onChanged: _exporting ? null : (on) => on ? _chooseFolder() : _turnOff(),
                  ),
                ),
                if (folder != null) ...[
                  SettingsRow(
                    label: 'Папка',
                    control: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        ConstrainedBox(
                          constraints: const BoxConstraints(maxWidth: 260),
                          child: Text(
                            _shortPath(folder.path),
                            overflow: TextOverflow.ellipsis,
                            style: typography.body.copyWith(color: secondaryLabel(context)),
                          ),
                        ),
                        const SizedBox(width: Gap.related),
                        PushButton(
                          controlSize: ControlSize.regular,
                          secondary: true,
                          onPressed: _chooseFolder,
                          child: const Text('Выбрать…'),
                        ),
                      ],
                    ),
                  ),
                  SettingsRow(
                    label: 'Имя файла',
                    hint:
                        'Подстановки: ${exportTemplateFields.join(', ')}. «/» — подпапки. '
                        'Например: ${exportPath(_sample, autoExport.template)}.md',
                    control: SizedBox(
                      width: 240,
                      child: MacosTextField(
                        controller: _template,
                        placeholder: defaultExportTemplate,
                        placeholderStyle: placeholderStyle(context),
                        onChanged: _saveTemplate,
                      ),
                    ),
                  ),
                ],
              ],
              footer: folder != null && autoExport.template != defaultExportTemplate
                  ? 'Новое имя действует на следующие выгрузки; «Выгрузить все встречи» переименует уже выгруженные файлы.'
                  : null,
            ),
            if (folder != null)
              Wrap(
                spacing: Gap.related,
                runSpacing: Gap.tiny,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  PushButton(
                    controlSize: ControlSize.regular,
                    secondary: true,
                    onPressed: _exporting ? null : _exportAll,
                    child: const Text('Выгрузить все встречи'),
                  ),
                  if (autoExport.template != defaultExportTemplate)
                    PushButton(
                      controlSize: ControlSize.regular,
                      secondary: true,
                      onPressed: _resetTemplate,
                      child: const Text('Вернуть стандартное имя'),
                    ),
                ],
              )
            else
              Text('Папка не выбрана — автоэкспорт выключен.', style: secondary),
            if (_exporting) ...[
              const SizedBox(height: Gap.small),
              const ActivityRow('Выгружаю встречи…'),
            ] else if (_status case final status?) ...[
              const SizedBox(height: Gap.small),
              Text(status, style: secondary),
            ],
          ],
        );
      },
    );
  }
}

/// Встреча для примера имени файла: сегодня, 10:30, «Планёрка».
final _sample = Meeting(
  dir: Directory.systemTemp,
  title: 'Планёрка',
  startedAt: DateTime.now().copyWith(hour: 10, minute: 30),
);

/// «~/Documents/Obsidian» вместо полного пути домашней папки.
String _shortPath(String path) {
  final home = Platform.environment['HOME'];
  return home != null && path.startsWith('$home/') ? '~${path.substring(home.length)}' : path;
}
