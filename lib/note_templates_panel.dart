import 'package:flutter/cupertino.dart';
import 'package:macos_ui/macos_ui.dart';

import 'app_globals.dart';
import 'note_templates.dart';
import 'ui.dart';

/// Вкладка «Шаблоны» в настройках: слева список шаблонов заметок, справа выбранный —
/// разделы, флажок задач, «Использовать по умолчанию», «Сбросить изменения» или «Удалить».
/// Правки сохраняются сразу (docs/adr/0017).
class NoteTemplatesPanel extends StatefulWidget {
  const NoteTemplatesPanel({super.key, this.createNew = false});

  /// Открыть сразу с новым шаблоном («Добавить шаблон…» в списке шаблонов встречи).
  final bool createNew;

  @override
  State<NoteTemplatesPanel> createState() => _NoteTemplatesPanelState();
}

class _NoteTemplatesPanelState extends State<NoteTemplatesPanel> {
  String _selectedId = noteTemplates.defaultTemplate.id;

  /// Поля разделов выбранного шаблона — пересоздаются при выборе другого шаблона и сбросе.
  final _fields = <_SectionFields>[];
  final _name = TextEditingController();
  final _nameFocus = FocusNode();
  String? _fieldsFor;

  NoteTemplate get _selected => noteTemplates.byId(_selectedId) ?? noteTemplates.defaultTemplate;

  @override
  void dispose() {
    _disposeFields();
    _name.dispose();
    _nameFocus.dispose();
    // Новый шаблон без правок не сохраняется. После кадра: сейчас дерево виджетов
    // разбирается, и подписчики (список шаблонов встречи) обновиться не могут.
    Future.microtask(noteTemplates.discardDraft);
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    // После первого кадра: создание шаблона оповещает подписчиков, во время сборки нельзя.
    if (widget.createNew) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _newTemplate();
      });
    }
  }

  /// Новый пустой шаблон — выбран, курсор в названии; сохранится при первой правке.
  void _newTemplate() {
    setState(() => _selectedId = noteTemplates.create().id);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _nameFocus.requestFocus();
    });
  }

  void _disposeFields() {
    for (final f in _fields) {
      f.dispose();
    }
    _fields.clear();
  }

  /// Поля — по шаблону [template], если он сменился (или [force] — после сброса).
  void _syncFields(NoteTemplate template, {bool force = false}) {
    if (!force && _fieldsFor == template.id) return;
    _disposeFields();
    _fields.addAll(template.sections.map(_SectionFields.new));
    _name.text = template.name;
    _fieldsFor = template.id;
  }

  /// Выбрать шаблон; несохранённый черновик (новый без правок) при этом исчезает.
  void _select(NoteTemplate template) {
    if (template.id != _selectedId && noteTemplates.isDraft(_selected)) noteTemplates.discardDraft();
    setState(() => _selectedId = template.id);
  }

  /// Сохраняет разделы из полей в выбранный шаблон.
  void _save({bool? findTasks, String? name}) {
    noteTemplates.update(
      _selected.copyWith(
        sections: [for (final f in _fields) f.section],
        findTasks: findTasks,
        name: name,
      ),
    );
  }

  void _addSection() {
    setState(() => _fields.add(_SectionFields(const NoteSection(''))));
    _save();
  }

  void _removeSection(_SectionFields fields) {
    setState(() => _fields.remove(fields));
    fields.dispose();
    _save();
  }

  void _move(_SectionFields fields, int by) {
    final i = _fields.indexOf(fields);
    final j = i + by;
    if (j < 0 || j >= _fields.length) return;
    setState(() {
      _fields
        ..removeAt(i)
        ..insert(j, fields);
    });
    _save();
  }

  Future<void> _reset(NoteTemplate template) async {
    final confirmed = await _confirm(
      title: 'Вернуть шаблон к исходному виду?',
      message: 'Ваши изменения будут удалены.',
      action: 'Сбросить',
    );
    if (confirmed != true || !mounted) return;
    noteTemplates.reset(template);
    setState(() => _syncFields(_selected, force: true));
  }

  Future<void> _delete(NoteTemplate template) async {
    final isDefault = noteTemplates.defaultTemplate.id == template.id;
    final confirmed = await _confirm(
      title: 'Удалить шаблон «${template.name}»?',
      message: isDefault
          ? 'Шаблон по умолчанию станет «${workMeetingTemplate.name}». Уже написанные заметки не изменятся.'
          : 'Уже написанные заметки не изменятся.',
      action: 'Удалить',
    );
    if (confirmed != true || !mounted) return;
    noteTemplates.delete(template);
    setState(() => _selectedId = noteTemplates.defaultTemplate.id);
  }

  Future<bool?> _confirm({required String title, required String message, required String action}) =>
      showMacosAlertDialog<bool>(
        context: context,
        builder: (context) => MacosAlertDialog(
          appIcon: const MacosIcon(CupertinoIcons.doc_text, size: 48),
          title: Text(title, textAlign: TextAlign.center),
          message: Text(message, textAlign: TextAlign.center),
          primaryButton: PushButton(
            controlSize: ControlSize.large,
            color: MacosColors.systemRedColor.resolveFrom(context),
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(action),
          ),
          secondaryButton: PushButton(
            controlSize: ControlSize.large,
            secondary: true,
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Отменить'),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: noteTemplates,
      builder: (context, _) {
        final template = _selected;
        _syncFields(template);
        // Узкое окно: вместо списка слева — выпадающий список над шаблоном.
        return LayoutBuilder(
          builder: (context, box) => box.maxWidth < 560
              ? Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    _compactList(context, template),
                    const SizedBox(height: Gap.group),
                    _editor(context, template),
                  ],
                )
              : Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(width: 180, child: _list(context, template)),
                    const SizedBox(width: Gap.group),
                    Expanded(child: _editor(context, template)),
                  ],
                ),
        );
      },
    );
  }

  Widget _list(BuildContext context, NoteTemplate selected) {
    final typography = MacosTheme.of(context).typography;
    final defaultId = noteTemplates.defaultTemplate.id;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Шаблоны заметок', style: typography.title3),
        const SizedBox(height: Gap.small),
        for (final t in noteTemplates.all)
          _TemplateRow(
            template: t,
            selected: t.id == selected.id,
            isDefault: t.id == defaultId,
            onTap: () => _select(t),
          ),
        const SizedBox(height: Gap.small),
        Align(
          alignment: Alignment.centerLeft,
          child: PushButton(
            controlSize: ControlSize.regular,
            secondary: true,
            onPressed: _newTemplate,
            child: const Text('Новый шаблон'),
          ),
        ),
      ],
    );
  }

  Widget _compactList(BuildContext context, NoteTemplate selected) {
    final defaultId = noteTemplates.defaultTemplate.id;
    return Wrap(
      spacing: Gap.related,
      runSpacing: Gap.tiny,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        MacosPopupButton<String>(
          value: selected.id,
          onChanged: (id) {
            if (noteTemplates.byId(id) case final t?) _select(t);
          },
          items: [
            for (final t in noteTemplates.all)
              MacosPopupMenuItem(
                value: t.id,
                child: Text(t.id == defaultId ? '${t.name} (по умолчанию)' : t.name),
              ),
          ],
        ),
        PushButton(
          controlSize: ControlSize.regular,
          secondary: true,
          onPressed: _newTemplate,
          child: const Text('Новый шаблон'),
        ),
      ],
    );
  }

  Widget _editor(BuildContext context, NoteTemplate template) {
    final typography = MacosTheme.of(context).typography;
    final secondary = typography.body.copyWith(color: secondaryLabel(context));
    final isDefault = noteTemplates.defaultTemplate.id == template.id;
    final count = template.sectionCount;
    final titles = <String>{if (template.findTasks) ...taskSectionTitles.map((t) => t.toLowerCase())};
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (template.builtin)
          Text(template.name, style: typography.title3)
        else
          MacosTextField(
            controller: _name,
            focusNode: _nameFocus,
            placeholder: 'Название шаблона',
            onChanged: (name) => _save(name: name.trim().isEmpty ? template.name : name.trim()),
          ),
        const SizedBox(height: Gap.small),
        Wrap(
          spacing: Gap.related,
          runSpacing: Gap.tiny,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            if (isDefault)
              Text('Используется по умолчанию', style: secondary)
            else
              PushButton(
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: template.usable ? () => noteTemplates.setDefault(template) : null,
                child: const Text('Использовать по умолчанию'),
              ),
            if (template.builtin && noteTemplates.isChanged(template))
              PushButton(
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: () => _reset(template),
                child: const Text('Сбросить изменения'),
              ),
            if (!template.builtin)
              PushButton(
                controlSize: ControlSize.regular,
                secondary: true,
                onPressed: () => _delete(template),
                child: const Text('Удалить'),
              ),
          ],
        ),
        const SizedBox(height: Gap.group),
        const SectionHeader('Разделы'),
        for (final (i, fields) in _fields.indexed) ...[
          if (i > 0) const SizedBox(height: Gap.small),
          _SectionEditor(
            key: ObjectKey(fields),
            fields: fields,
            duplicate: () {
              final title = cleanSectionTitle(fields.title.text).toLowerCase();
              return title.isNotEmpty && !titles.add(title);
            }(),
            onChanged: _save,
            onUp: i > 0 ? () => _move(fields, -1) : null,
            onDown: i < _fields.length - 1 ? () => _move(fields, 1) : null,
            onRemove: () => _removeSection(fields),
          ),
        ],
        if (_fields.isNotEmpty) const SizedBox(height: Gap.small),
        Align(
          alignment: Alignment.centerLeft,
          child: PushButton(
            controlSize: ControlSize.regular,
            secondary: true,
            onPressed: count < maxNoteSections ? _addSection : null,
            child: const Text('Добавить раздел'),
          ),
        ),
        const SizedBox(height: Gap.tiny),
        Text(
          'Не больше $maxNoteSections разделов, считая задачи и открытые вопросы.',
          style: secondary,
        ),
        const SizedBox(height: Gap.group),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            MacosCheckbox(
              value: template.findTasks,
              // Включить задачи нельзя, если с ними разделов станет больше лимита.
              onChanged: template.findTasks || count + taskSectionTitles.length <= maxNoteSections
                  ? (value) => _save(findTasks: value)
                  : null,
            ),
            const SizedBox(width: Gap.related),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Искать задачи и открытые вопросы', style: typography.body),
                  Text(
                    'Разделы «Задачи» и «Открытые вопросы» в конце заметок: кто, что и к какому '
                    'сроку обещал сделать, и что осталось нерешённым.',
                    style: secondary,
                  ),
                ],
              ),
            ),
          ],
        ),
        if (!template.usable) ...[
          const SizedBox(height: Gap.small),
          const Callout(text: 'Добавьте хотя бы один раздел', kind: CalloutKind.warning),
        ],
      ],
    );
  }
}

class _TemplateRow extends StatelessWidget {
  const _TemplateRow({required this.template, required this.selected, required this.isDefault, required this.onTap});

  final NoteTemplate template;
  final bool selected;
  final bool isDefault;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final typography = theme.typography;
    final color = selected ? MacosColors.white : null;
    return GestureDetector(
      onTap: onTap,
      behavior: HitTestBehavior.opaque,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: Gap.small, vertical: Gap.tiny),
        decoration: BoxDecoration(
          color: selected ? theme.primaryColor : null,
          borderRadius: BorderRadius.circular(5),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              template.name,
              style: typography.body.copyWith(color: color),
              overflow: TextOverflow.ellipsis,
            ),
            if (isDefault)
              Text(
                'по умолчанию',
                style: typography.caption1.copyWith(color: color ?? secondaryLabel(context)),
              ),
          ],
        ),
      ),
    );
  }
}

/// Поля одного раздела: живут, пока раздел в списке (порядок меняется вместе с ними).
class _SectionFields {
  _SectionFields(NoteSection section)
    : title = TextEditingController(text: section.title),
      hint = TextEditingController(text: section.hint);

  final TextEditingController title;
  final TextEditingController hint;

  NoteSection get section => NoteSection(title.text, hint.text);

  void dispose() {
    title.dispose();
    hint.dispose();
  }
}

class _SectionEditor extends StatelessWidget {
  const _SectionEditor({
    super.key,
    required this.fields,
    required this.duplicate,
    required this.onChanged,
    required this.onUp,
    required this.onDown,
    required this.onRemove,
  });

  final _SectionFields fields;
  final bool duplicate;
  final VoidCallback onChanged;
  final VoidCallback? onUp;
  final VoidCallback? onDown;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              MacosTextField(
                controller: fields.title,
                placeholder: 'Название раздела',
                onChanged: (_) => onChanged(),
              ),
              if (duplicate) ...[
                const SizedBox(height: Gap.line),
                Text(
                  'Такой раздел уже есть',
                  style: typography.caption1.copyWith(color: MacosColors.systemOrangeColor.resolveFrom(context)),
                ),
              ],
              const SizedBox(height: Gap.line),
              MacosTextField(
                controller: fields.hint,
                placeholder: 'Подсказка для модели: что писать в этом разделе',
                maxLines: 3,
                minLines: 1,
                onChanged: (_) => onChanged(),
              ),
            ],
          ),
        ),
        const SizedBox(width: Gap.related),
        _IconButton(icon: CupertinoIcons.arrow_up, tooltip: 'Выше', onPressed: onUp),
        _IconButton(icon: CupertinoIcons.arrow_down, tooltip: 'Ниже', onPressed: onDown),
        _IconButton(icon: CupertinoIcons.minus_circle, tooltip: 'Удалить раздел', onPressed: onRemove),
      ],
    );
  }
}

class _IconButton extends StatelessWidget {
  const _IconButton({required this.icon, required this.tooltip, required this.onPressed});

  final IconData icon;
  final String tooltip;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return MacosTooltip(
      message: tooltip,
      child: MacosIconButton(
        icon: MacosIcon(icon, size: 16),
        semanticLabel: tooltip,
        padding: const EdgeInsets.all(4),
        boxConstraints: const BoxConstraints(minWidth: 26, minHeight: 26),
        onPressed: onPressed,
      ),
    );
  }
}
