import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// Раздел заметок: название и подсказка для модели, что в нём писать (docs/adr/0017).
@immutable
class NoteSection {
  const NoteSection(this.title, [this.hint = '']);

  final String title;
  final String hint;

  NoteSection copyWith({String? title, String? hint}) => NoteSection(title ?? this.title, hint ?? this.hint);

  Map<String, Object?> toJson() => {'title': title, 'hint': hint};

  static NoteSection? fromJson(Object? json) => switch (json) {
    {'title': String title} => NoteSection(title, json['hint'] is String ? json['hint'] as String : ''),
    _ => null,
  };

  @override
  bool operator ==(Object other) => other is NoteSection && other.title == title && other.hint == hint;

  @override
  int get hashCode => Object.hash(title, hint);
}

/// Разделы, которые добавляет флажок «Искать задачи и открытые вопросы»: у них свои
/// подробные правила поиска (summarizer.dart), в шаблоне их не пишут.
const taskSectionTitles = ['Задачи', 'Открытые вопросы'];

/// Сколько разделов может быть в шаблоне, считая задачи и открытые вопросы: локальная модель
/// пишет за проход не больше ~2000 токенов, на большем числе разделов ответ обрежется.
const maxNoteSections = 8;

/// Шаблон заметок: название, разделы и флажок задач. Встроенные ([builtin]) нельзя
/// переименовать и удалить, но их разделы можно менять и вернуть к исходному виду.
@immutable
class NoteTemplate {
  const NoteTemplate({
    required this.id,
    required this.name,
    required this.sections,
    this.findTasks = true,
    this.builtin = false,
  });

  final String id;
  final String name;
  final List<NoteSection> sections;
  final bool findTasks;
  final bool builtin;

  /// Разделы, которые пойдут в заметки: без пустых названий, без повторов и без названий
  /// разделов задач, если их добавляет флажок; «#» в начале названия убран.
  List<NoteSection> get usedSections {
    final seen = <String>{if (findTasks) ...taskSectionTitles.map((t) => t.toLowerCase())};
    return [
      for (final s in sections)
        if (cleanSectionTitle(s.title) case final title when title.isNotEmpty && seen.add(title.toLowerCase()))
          NoteSection(title, s.hint.trim()),
    ];
  }

  /// По шаблону можно писать заметки: есть хотя бы один раздел или включены задачи.
  bool get usable => findTasks || usedSections.isNotEmpty;

  /// Сколько разделов в шаблоне вместе с задачами и открытыми вопросами.
  int get sectionCount => sections.length + (findTasks ? taskSectionTitles.length : 0);

  /// Названия всех разделов заметок по порядку — для проверки ответа модели.
  List<String> get allSectionTitles => [
    for (final s in usedSections) s.title,
    if (findTasks) ...taskSectionTitles,
  ];

  NoteTemplate copyWith({String? name, List<NoteSection>? sections, bool? findTasks}) => NoteTemplate(
    id: id,
    name: name ?? this.name,
    sections: sections ?? this.sections,
    findTasks: findTasks ?? this.findTasks,
    builtin: builtin,
  );

  /// Те же разделы и флажок — для «Вернуть стандартное» и хранения только изменённых встроенных.
  bool sameContent(NoteTemplate other) => findTasks == other.findTasks && listEquals(sections, other.sections);

  Map<String, Object?> toJson() => {
    if (!builtin) ...{'id': id, 'name': name},
    'sections': [for (final s in sections) s.toJson()],
    'findTasks': findTasks,
  };
}

/// Название раздела одной строкой, без «#» Markdown в начале.
String cleanSectionTitle(String title) =>
    title.replaceAll(RegExp(r'\s+'), ' ').trim().replaceFirst(RegExp(r'^#+\s*'), '').trim();

/// Шаблон по умолчанию: ровно прежние пять разделов заметок.
const workMeetingTemplate = NoteTemplate(
  id: 'work',
  name: 'Рабочая встреча',
  builtin: true,
  sections: [
    NoteSection('Кратко', '2–4 предложения: о чём встреча и чем закончилась.'),
    NoteSection('Обсуждение', 'Ключевые темы списком; под каждой — главное, что сказали.'),
    NoteSection('Решения', 'Что решили. Если решений не было — «Нет».'),
  ],
);

const builtinNoteTemplates = [
  workMeetingTemplate,
  NoteTemplate(
    id: 'one-on-one',
    name: '1-to-1',
    builtin: true,
    sections: [
      NoteSection('Кратко', '2–4 предложения: о чём говорили и чем закончили.'),
      NoteSection('Как дела', 'Самочувствие, нагрузка, что беспокоит — так, как это сказали.'),
      NoteSection('Обратная связь', 'Кто кому дал обратную связь и о чём. Если не было — «Нет».'),
      NoteSection('Развитие и цели', 'Цели, интересы, чему хочется научиться, договорённости о росте.'),
    ],
  ),
  NoteTemplate(
    id: 'interview',
    name: 'Собеседование',
    builtin: true,
    findTasks: false,
    sections: [
      NoteSection('Кандидат', 'Опыт, роли и проекты — только то, что прозвучало. Без оценок.'),
      NoteSection('Сильные стороны', 'Что кандидат показал хорошо, с примерами из разговора.'),
      NoteSection('Сомнения и риски', 'Что осталось неясным или вызвало вопросы. Без выводов «брать или нет».'),
      NoteSection('Вопросы кандидата', 'Что спросил кандидат и что ему ответили.'),
      NoteSection('Условия', 'Деньги, срок выхода, формат работы — если обсуждали. Если нет — «Не обсуждали».'),
      NoteSection('Следующие шаги', 'Что дальше: кто, что и когда сделает.'),
    ],
  ),
  NoteTemplate(
    id: 'retro',
    name: 'Ретро',
    builtin: true,
    sections: [
      NoteSection('Что получилось', 'Что прошло хорошо, по мнению участников.'),
      NoteSection('Что не получилось', 'Что мешало и что пошло не так.'),
      NoteSection('Идеи и улучшения', 'Что предложили изменить.'),
    ],
  ),
  NoteTemplate(
    id: 'daily',
    name: 'Дейли',
    builtin: true,
    sections: [
      NoteSection('По участникам', 'По каждому участнику: что сделал, что будет делать, что мешает.'),
      NoteSection('Блокеры', 'Что мешает работе и кто может помочь. Если нет — «Нет».'),
    ],
  ),
];

/// Шаблоны заметок: встроенные (в settings.json — только изменённые) и свои; шаблон по
/// умолчанию. Ключ `noteTemplates` в settings.json; правки сохраняются сразу.
class NoteTemplates extends ChangeNotifier {
  NoteTemplates(this.settingsFile) {
    try {
      if (jsonDecode(settingsFile.readAsStringSync()) case {'noteTemplates': final Map<String, Object?> data}) {
        if (data['changed'] case final Map<String, Object?> changed) {
          for (final original in builtinNoteTemplates) {
            if (_read(changed[original.id], original) case final template?) _changed[original.id] = template;
          }
        }
        if (data['custom'] case final List<Object?> custom) {
          for (final json in custom) {
            if (json case {'id': String id, 'name': String name} when !_isBuiltinId(id)) {
              final template = _read(json, NoteTemplate(id: id, name: name, sections: const [], findTasks: false));
              if (template != null) _custom.add(template);
            }
          }
        }
        if (data['default'] case String id when byId(id)?.usable ?? false) _defaultId = id;
      }
    } catch (_) {
      // Нет файла или он испорчен — только встроенные шаблоны.
    }
  }

  final File settingsFile;
  final _changed = <String, NoteTemplate>{};
  final _custom = <NoteTemplate>[];
  String _defaultId = workMeetingTemplate.id;

  static bool _isBuiltinId(String id) => builtinNoteTemplates.any((t) => t.id == id);

  static NoteTemplate? _read(Object? json, NoteTemplate base) {
    if (json is! Map) return null;
    final sections = json['sections'];
    if (sections is! List) return null;
    return base.copyWith(
      sections: [for (final s in sections) ?NoteSection.fromJson(s)].take(maxNoteSections).toList(),
      findTasks: json['findTasks'] is bool ? json['findTasks'] as bool : base.findTasks,
    );
  }

  /// Новый шаблон, который ещё не правили: виден в списке, но не сохраняется.
  NoteTemplate? _draft;

  /// Встроенные (с правками пользователя), затем свои — в порядке создания; черновик — последним.
  List<NoteTemplate> get all => [
    for (final t in builtinNoteTemplates) _changed[t.id] ?? t,
    ..._custom,
    ?_draft,
  ];

  /// Шаблон — несохранённый черновик (новый, без правок).
  bool isDraft(NoteTemplate template) => template.id == _draft?.id;

  NoteTemplate? byId(String? id) => all.where((t) => t.id == id).firstOrNull;

  NoteTemplate get defaultTemplate => byId(_defaultId) ?? workMeetingTemplate;

  /// Шаблон встречи по сохранённому id: удалённый или пустой — шаблон по умолчанию.
  NoteTemplate resolve(String? id) => switch (byId(id)) {
    final t? when t.usable => t,
    _ => defaultTemplate,
  };

  /// Встроенный шаблон отличается от исходного вида.
  bool isChanged(NoteTemplate template) => _changed.containsKey(template.id);

  void setDefault(NoteTemplate template) {
    if (!template.usable) return;
    _defaultId = template.id;
    _saveAndNotify();
  }

  /// Сохраняет правку шаблона. Встроенный, который снова совпал с исходным, хранить незачем.
  void update(NoteTemplate template) {
    if (template.builtin) {
      final original = builtinNoteTemplates.firstWhere((t) => t.id == template.id);
      final kept = template.copyWith(name: original.name);
      kept.sameContent(original) ? _changed.remove(template.id) : _changed[template.id] = kept;
    } else if (_draft case final draft? when draft.id == template.id) {
      // Первая правка нового шаблона — теперь он обычный, сохраняется.
      if (template.name == draft.name && template.sameContent(draft)) return;
      _draft = null;
      _custom.add(template);
    } else {
      final i = _custom.indexWhere((t) => t.id == template.id);
      if (i < 0) return;
      _custom[i] = template;
    }
    if (defaultTemplate.id == template.id && !template.usable) _defaultId = workMeetingTemplate.id;
    _saveAndNotify();
  }

  /// «Сбросить изменения» встроенного шаблона.
  void reset(NoteTemplate template) {
    if (_changed.remove(template.id) != null) _saveAndNotify();
  }

  /// Новый свой шаблон — пустой черновик: сохранится при первой правке ([update]),
  /// без правок исчезнет ([discardDraft]). Прежний несохранённый черновик заменяется.
  NoteTemplate create() {
    _draft = null;
    final names = all.map((t) => t.name).toSet();
    var name = 'Новый шаблон';
    for (var n = 2; names.contains(name); n++) {
      name = 'Новый шаблон $n';
    }
    final template = NoteTemplate(
      id: 'custom-${DateTime.now().microsecondsSinceEpoch}',
      name: name,
      sections: const [],
      findTasks: false,
    );
    _draft = template;
    notifyListeners();
    return template;
  }

  /// Убрать несохранённый черновик — выбрали другой шаблон или закрыли настройки.
  void discardDraft() {
    if (_draft == null) return;
    _draft = null;
    notifyListeners();
  }

  /// Удаляет свой шаблон; если он был по умолчанию — по умолчанию «Рабочая встреча».
  void delete(NoteTemplate template) {
    if (template.builtin) return;
    if (isDraft(template)) return discardDraft();
    _custom.removeWhere((t) => t.id == template.id);
    if (_defaultId == template.id) _defaultId = workMeetingTemplate.id;
    _saveAndNotify();
  }

  void _saveAndNotify() {
    _save();
    notifyListeners();
  }

  void _save() {
    Map<String, Object?> settings = {};
    if (settingsFile.existsSync()) {
      try {
        if (jsonDecode(settingsFile.readAsStringSync()) case Map<String, Object?> data) settings = data;
      } on FormatException {
        // Испорченный файл заменяем только своим ключом — как и выбор модели.
      }
    }
    settings['noteTemplates'] = {
      if (_defaultId != workMeetingTemplate.id) 'default': _defaultId,
      if (_changed.isNotEmpty) 'changed': {for (final e in _changed.entries) e.key: e.value.toJson()},
      if (_custom.isNotEmpty) 'custom': [for (final t in _custom) t.toJson()],
    };
    settingsFile.parent.createSync(recursive: true);
    settingsFile.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(settings));
  }
}
