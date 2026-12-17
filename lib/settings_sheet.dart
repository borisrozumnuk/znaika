import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:macos_ui/macos_ui.dart';

import 'app_globals.dart';
import 'auto_export.dart';
import 'meetings.dart';
import 'note_templates_panel.dart';
import 'platform_files.dart';
import 'summary_models.dart';
import 'ui.dart';
import 'user_name.dart';

/// Вкладки настроек — в порядке их показа.
enum SettingsTab { general, models, export, templates }

/// настройки открываются на вкладке [tab] или на последней выбранной за этот запуск
/// при первом открытии без [tab] показываем "Основные"
class SettingsSheet extends StatefulWidget {
  const SettingsSheet({super.key, required this.exportAll, this.tab, this.newTemplate = false});

  final SettingsTab? tab;

  /// На вкладке «Шаблоны» сразу новый шаблон («Добавить шаблон…» у шаблона встречи).
  final bool newTemplate;

  /// Последняя открытая вкладка — на время работы приложения.
  static SettingsTab _lastTab = SettingsTab.general;

  /// Выгрузить в папку автоэкспорта все встречи; сколько выгружено.
  final Future<int> Function() exportAll;

  @override
  State<SettingsSheet> createState() => _SettingsSheetState();
}

class _SettingsSheetState extends State<SettingsSheet> {
  /// Итог «Выгрузить все встречи» или ошибка выбора папки.
  String? _status;

  /// Имя не сохранилось (ошибка записи settings.json).
  String? _nameError;
  String? _menuBarError;
  bool _exporting = false;
  late final _template = TextEditingController(text: autoExport.template);
  late final _userName = TextEditingController(text: userName.name ?? '');
  late final MacosTabController _tabs =
      MacosTabController(
        length: SettingsTab.values.length,
        initialIndex: (widget.tab ?? SettingsSheet._lastTab).index,
      )..addListener(
        () => SettingsSheet._lastTab = SettingsTab.values[_tabs.index],
      );

  @override
  void initState() {
    super.initState();
    SettingsSheet._lastTab = widget.tab ?? SettingsSheet._lastTab;
  }

  @override
  void didUpdateWidget(SettingsSheet old) {
    super.didUpdateWidget(old);
    if (widget.tab case final tab? when tab != old.tab) _tabs.index = tab.index;
  }

  @override
  void dispose() {
    _template.dispose();
    _userName.dispose();
    _tabs.dispose();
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
    final path = await PlatformFiles.chooseFolder(
      current: autoExport.folder?.path,
    );
    if (path == null || !mounted) return;
    try {
      autoExport.setFolder(Directory(path));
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
    // Лист крупнее, чем по умолчанию в macos_ui (140/48), — чтобы вкладки помещались без прокрутки.
    return MacosSheet(
      insetPadding: const EdgeInsets.symmetric(horizontal: 72, vertical: 24),
      child: Padding(
        padding: const EdgeInsets.all(Gap.group),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text('Настройки', style: typography.title2),
            const SizedBox(height: Gap.group),
            Expanded(
              // Подписи вкладок macos_ui берут стиль по умолчанию — задаём шрифт темы.
              child: DefaultTextStyle(
                style: typography.body,
                child: MacosTabView(
                  controller: _tabs,
                  padding: EdgeInsets.zero,
                  tabs: const [
                    MacosTab(label: 'Основные'),
                    MacosTab(label: 'Модели'),
                    MacosTab(label: 'Экспорт'),
                    MacosTab(label: 'Шаблоны'),
                  ],
                  children: [
                    for (final tab in [
                      _generalTab(context),
                      const SummaryModelsPanel(),
                      _exportTab(context),
                      NoteTemplatesPanel(createNew: widget.newTemplate),
                    ])
                      _TabPage(child: tab),
                  ],
                ),
              ),
            ),
            const SizedBox(height: Gap.group),
            Align(
              alignment: Alignment.centerRight,
              child: PushButton(
                controlSize: ControlSize.large,
                onPressed: () => Navigator.of(context).pop(),
                child: const Text('Готово'),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// изменения на вкладке "Основные" сохраняются сразу
  Widget _generalTab(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        MergeSemantics(
          child: Row(
            children: [
              MacosCheckbox(value: menuBarSetting.enabled, onChanged: _saveMenuBar),
              const SizedBox(width: Gap.related),
              Flexible(
                child: GestureDetector(
                  onTap: () => _saveMenuBar(!menuBarSetting.enabled),
                  child: Text('Показывать Znaika в строке меню', style: typography.body),
                ),
              ),
            ],
          ),
        ),
        if (_menuBarError case final error?) ...[
          const SizedBox(height: Gap.small),
          Callout(text: error, kind: CalloutKind.warning),
        ],
        const SizedBox(height: Gap.group),
        const SectionHeader('Ваше имя'),
        Align(
          alignment: Alignment.centerLeft,
          child: SizedBox(
            width: 320,
            child: MacosTextField(
              controller: _userName,
              placeholder: 'Например, Анна',
              maxLength: maxUserNameLength,
              onChanged: _saveUserName,
            ),
          ),
        ),
        const SizedBox(height: Gap.tiny),
        Text(
          'Помогает понять, когда в разговоре обращаются к вам: задачи, которые '
          'вам поручили по имени, попадут в заметки как ваши, а собеседникам не будет '
          'предложено ваше имя. В расшифровке ваши реплики по-прежнему подписаны «Я».',
          style: typography.body.copyWith(color: secondaryLabel(context)),
        ),
        if (_nameError case final error?) ...[
          const SizedBox(height: Gap.small),
          Callout(text: error, kind: CalloutKind.warning),
        ],
      ],
    );
  }

  void _saveMenuBar(bool value) {
    try {
      menuBarSetting.set(value);
      setState(() => _menuBarError = null);
    } on FileSystemException {
      setState(() => _menuBarError = 'Не удалось сохранить настройку. Проверьте доступ к файлу settings.json');
    }
  }

  void _saveUserName(String name) {
    try {
      userName.set(name);
      if (_nameError != null) setState(() => _nameError = null);
    } on FileSystemException catch (e) {
      setState(() => _nameError = 'Не удалось сохранить имя: ${e.message}');
    }
  }

  /// Вкладка «Экспорт»: папка автоэкспорта, шаблон имени файла, выгрузка всех встреч.
  Widget _exportTab(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    final secondary = typography.body.copyWith(color: secondaryLabel(context));
    return ListenableBuilder(
      listenable: autoExport,
      builder: (context, _) {
        final folder = autoExport.folder;
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SectionHeader('Экспорт в Markdown'),
            Text(
              'После обработки каждой встречи её заметки и расшифровка сохраняются в выбранную папку '
              'файлом .md — например, в хранилище Obsidian или в iCloud Drive. Файл обновляется, когда '
              'встречу переименовывают, называют собеседников или пересоздают заметки; удаление встречи '
              'его не трогает. Сами встречи по-прежнему хранятся в Знайке.',
              style: secondary,
            ),
            const SizedBox(height: Gap.small),
            Row(
              children: [
                Text('Папка:', style: secondary),
                const SizedBox(width: Gap.related),
                Expanded(
                  child: Text(
                    folder == null
                        ? 'не выбрана — автоэкспорт выключен'
                        : _shortPath(folder.path),
                    style: typography.body,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            const SizedBox(height: Gap.small),
            Wrap(
              spacing: Gap.related,
              runSpacing: Gap.tiny,
              children: [
                PushButton(
                  controlSize: ControlSize.regular,
                  secondary: folder != null,
                  onPressed: _chooseFolder,
                  child: Text(
                    folder == null ? 'Выбрать папку…' : 'Изменить папку…',
                  ),
                ),
                if (folder != null) ...[
                  PushButton(
                    controlSize: ControlSize.regular,
                    secondary: true,
                    onPressed: _exporting ? null : _exportAll,
                    child: const Text('Выгрузить все встречи'),
                  ),
                  PushButton(
                    controlSize: ControlSize.regular,
                    secondary: true,
                    onPressed: _exporting
                        ? null
                        : () => autoExport.setFolder(null),
                    child: const Text('Выключить'),
                  ),
                ],
              ],
            ),
            if (folder != null) ...[
              const SizedBox(height: Gap.group),
              Row(
                children: [
                  Text('Имя файла:', style: secondary),
                  const SizedBox(width: Gap.related),
                  Expanded(
                    child: MacosTextField(
                      controller: _template,
                      placeholder: defaultExportTemplate,
                      onChanged: _saveTemplate,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: Gap.tiny),
              Text(
                'Подстановки: ${exportTemplateFields.join(', ')}. «/» — подпапки. '
                'Например: ${exportPath(_sample, autoExport.template)}.md',
                style: secondary,
              ),
              Text(
                'Новый шаблон действует на следующие выгрузки; «Выгрузить все встречи» '
                'переименует уже выгруженные файлы.',
                style: secondary,
              ),
              // Под полем, а не рядом: на узком окне строка с кнопкой не помещается.
              if (autoExport.template != defaultExportTemplate) ...[
                const SizedBox(height: Gap.tiny),
                Align(
                  alignment: Alignment.centerLeft,
                  child: PushButton(
                    controlSize: ControlSize.regular,
                    secondary: true,
                    onPressed: _resetTemplate,
                    child: const Text('Вернуть стандартное'),
                  ),
                ),
              ],
            ],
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

/// Страница вкладки: на всю высоту рамки (иначе macos_ui ставит рамку по центру листа),
/// содержимое — сверху. Прокрутка — только запасная, если окно меньше содержимого.
class _TabPage extends StatelessWidget {
  const _TabPage({required this.child});

  final Widget child;

  // Сверху отступ больше: на рамку вкладки заходят переключатели вкладок.
  static const _padding = EdgeInsets.fromLTRB(
    Gap.group,
    Gap.group + Gap.small,
    Gap.group,
    Gap.group,
  );

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, box) => SingleChildScrollView(
        padding: _padding,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            minHeight: box.maxHeight - _padding.vertical,
          ),
          child: Align(alignment: Alignment.topLeft, child: child),
        ),
      ),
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
  return home != null && path.startsWith('$home/')
      ? '~${path.substring(home.length)}'
      : path;
}
