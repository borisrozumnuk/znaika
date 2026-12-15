import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:znaika/llm_provider.dart';
import 'package:znaika/note_templates.dart';
import 'package:znaika/summarizer.dart';

/// Внешняя модель для проверки промпта: запоминает запрос, отвечает заготовкой.
class _Recorder implements LlmProvider {
  _Recorder(this.answer);

  final String answer;
  final prompts = <String>[];

  @override
  Future<String> complete(
    String prompt, {
    required String system,
    required LlmTask task,
    void Function(String textSoFar)? onText,
    NotesStop? stop,
  }) async {
    prompts.add(prompt);
    return answer;
  }
}

void main() {
  late Directory root;
  late File settings;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('note_templates_test');
    settings = File('${root.path}/settings.json');
    addTearDown(() => root.delete(recursive: true));
  });

  Map<String, Object?> saved() => (jsonDecode(settings.readAsStringSync()) as Map)['noteTemplates'] as Map<String, Object?>;

  test('встроенные: пять, «Рабочая встреча» по умолчанию; без правок в settings.json не пишутся', () {
    final templates = NoteTemplates(settings);
    expect(templates.all.map((t) => t.name), ['Рабочая встреча', '1-to-1', 'Собеседование', 'Ретро', 'Дейли']);
    expect(templates.defaultTemplate.id, 'work');
    expect(workMeetingTemplate.allSectionTitles, ['Кратко', 'Обсуждение', 'Решения', 'Задачи', 'Открытые вопросы']);
    expect(templates.byId('interview')!.findTasks, isFalse);
    for (final t in builtinNoteTemplates) {
      expect(t.sectionCount, lessThanOrEqualTo(maxNoteSections), reason: t.name);
    }
    expect(settings.existsSync(), isFalse);
  });

  test('правка встроенного сохраняется, имя не меняется; совпала с исходной — забывается; сброс', () {
    final templates = NoteTemplates(settings);
    final retro = templates.byId('retro')!;
    templates.update(retro.copyWith(name: 'Другое', sections: [...retro.sections, const NoteSection('Настроение')]));
    final reread = NoteTemplates(settings).byId('retro')!;
    expect(reread.name, 'Ретро');
    expect(reread.sections.last.title, 'Настроение');
    expect(templates.isChanged(reread), isTrue);

    templates.update(reread.copyWith(sections: retro.sections));
    expect(templates.isChanged(retro), isFalse);
    expect(saved().containsKey('changed'), isFalse);

    templates.update(retro.copyWith(findTasks: false));
    templates.reset(retro);
    expect(NoteTemplates(settings).byId('retro')!.findTasks, isTrue);
  });

  test('свой шаблон: пустой, нельзя выбрать, пока нет разделов; удалённый по умолчанию — «Рабочая встреча»', () {
    final templates = NoteTemplates(settings);
    final mine = templates.create();
    expect(mine.name, 'Новый шаблон');
    expect(mine.sections, isEmpty);
    expect(mine.usable, isFalse);
    templates.setDefault(mine);
    expect(templates.defaultTemplate.id, 'work');
    expect(templates.resolve(mine.id).id, 'work');

    templates.update(mine.copyWith(name: 'Планирование', sections: const [NoteSection('Цели', 'Что хотим сделать')]));
    templates.setDefault(templates.byId(mine.id)!);
    final reread = NoteTemplates(settings);
    expect(reread.defaultTemplate.name, 'Планирование');
    expect(reread.resolve(null).name, 'Планирование');
    expect(reread.create().name, 'Новый шаблон');

    templates.delete(templates.byId(mine.id)!);
    expect(templates.defaultTemplate.id, 'work');
    expect(NoteTemplates(settings).all.where((t) => !t.builtin), isEmpty);
  });

  test('новый шаблон — черновик: без правок не сохраняется и исчезает; первая правка сохраняет', () {
    final templates = NoteTemplates(settings);
    final draft = templates.create();
    expect(templates.isDraft(draft), isTrue);
    expect(templates.all.last.id, draft.id);
    expect(settings.existsSync(), isFalse);

    // Та же «правка» без изменений — всё ещё черновик.
    templates.update(draft.copyWith(name: draft.name));
    expect(templates.isDraft(draft), isTrue);
    templates.discardDraft();
    expect(templates.byId(draft.id), isNull);

    // Второй «Новый шаблон» заменяет прежний черновик.
    final first = templates.create();
    final second = templates.create();
    expect(templates.byId(first.id), isNull);
    templates.update(second.copyWith(name: 'Планирование'));
    expect(templates.isDraft(second), isFalse);
    expect(NoteTemplates(settings).all.last.name, 'Планирование');
  });

  test('разделы: пустые названия пропускаются, повторы и «Задачи» при флажке — тоже, «#» убирается', () {
    const template = NoteTemplate(
      id: 'x',
      name: 'x',
      sections: [
        NoteSection('## Итоги', ' коротко '),
        NoteSection('  '),
        NoteSection('итоги'),
        NoteSection('Задачи'),
        NoteSection('Риски'),
      ],
    );
    expect(template.usedSections, const [NoteSection('Итоги', 'коротко'), NoteSection('Риски')]);
    expect(template.allSectionTitles, ['Итоги', 'Риски', 'Задачи', 'Открытые вопросы']);
    expect(const NoteTemplate(id: 'y', name: 'y', sections: [], findTasks: true).usable, isTrue);
  });

  test('внешняя модель: «Рабочая встреча» — прежний промпт из пяти разделов', () async {
    final provider = _Recorder('''## Кратко
Итог.

## Обсуждение
- Тема

## Решения
Нет

## Задачи
- [ ] Анна — отчёт [00:10]

## Открытые вопросы
Нет''');
    final out = File('${root.path}/summary.md');
    await writeMeetingNotes(provider, ['[00:10] Анна: подготовлю отчёт'], outFile: out);
    expect(provider.prompts.single, contains('''Ответь в Markdown строго по шаблону из пяти разделов, без вступления:

## Кратко
2–4 предложения: о чём встреча и чем закончилась.

## Обсуждение
Ключевые темы списком; под каждой — главное, что сказали.

## Решения
Что решили. Если решений не было — «Нет».

## Задачи
- [ ] Кто — что — срок или условие, если названы [мм:сс]'''));
    expect(out.readAsStringSync(), contains('## Кратко\nИтог.'));
  });

  test('внешняя модель: свой шаблон без задач — только его разделы, проверка по ним', () async {
    const template = NoteTemplate(
      id: 'x',
      name: 'Планирование',
      findTasks: false,
      sections: [NoteSection('Цели', 'Что хотим сделать'), NoteSection('Риски')],
    );
    final provider = _Recorder('## Цели\n- Выпустить версию\n\n## Риски\nНет');
    final out = File('${root.path}/summary.md');
    final notes = await writeMeetingNotes(provider, ['[00:05] Я: выпускаем'], outFile: out, template: template);
    expect(provider.prompts.single, contains('строго по шаблону из двух разделов'));
    expect(provider.prompts.single, contains('## Цели\nЧто хотим сделать\n\n## Риски\n\n<расшифровка>'));
    expect(provider.prompts.single, isNot(contains('## Задачи')));
    expect(notes, '## Цели\n- Выпустить версию\n\n## Риски\nНет');

    // Нет раздела из шаблона — ответ бракуется.
    await expectLater(
      writeMeetingNotes(_Recorder('## Цели\n- Выпустить'), ['[00:05] Я: выпускаем'], outFile: out, template: template),
      throwsA(isA<LlmException>()),
    );
  });

  test('пустой шаблон — ошибка до запроса к модели', () async {
    final provider = _Recorder('');
    await expectLater(
      writeMeetingNotes(
        provider,
        ['[00:05] Я: привет'],
        outFile: File('${root.path}/summary.md'),
        template: const NoteTemplate(id: 'x', name: 'x', sections: [], findTasks: false),
      ),
      throwsA(isA<LlmException>()),
    );
    expect(provider.prompts, isEmpty);
  });
}
