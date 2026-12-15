import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:znaika/llm_provider.dart';
import 'package:znaika/meeting_chat.dart';
import 'package:znaika/summarizer.dart';
import 'package:znaika/user_name.dart';

/// Внешняя модель: запоминает системный промпт, отвечает заготовкой из пяти разделов.
class _Recorder implements LlmProvider {
  final systems = <String>[];

  @override
  Future<String> complete(
    String prompt, {
    required String system,
    required LlmTask task,
    void Function(String textSoFar)? onText,
    NotesStop? stop,
  }) async {
    systems.add(system);
    return '## Кратко\nИтог.\n\n## Обсуждение\n- Тема\n\n## Решения\nНет\n\n## Задачи\nНет\n\n## Открытые вопросы\nНет';
  }
}

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('user_name_test');
    addTearDown(() => root.delete(recursive: true));
  });

  test('имя сохраняется в settings.json рядом с другими ключами; пустое — ключ убирается', () {
    final settings = File('${root.path}/settings.json')..writeAsStringSync('{"summaryModel": "llm-gemma-e2b"}');
    final name = UserName(settings)..set('  Анна   Петрова ');
    expect(name.name, 'Анна Петрова');
    expect(UserName(settings).name, 'Анна Петрова');
    expect(jsonDecode(settings.readAsStringSync()), {'summaryModel': 'llm-gemma-e2b', 'userName': 'Анна Петрова'});
    name.set('   ');
    expect(name.name, isNull);
    expect(jsonDecode(settings.readAsStringSync()), {'summaryModel': 'llm-gemma-e2b'});
    expect(UserName.clean('А' * 60)!.length, maxUserNameLength);
  });

  test('промпты: без имени — прежние; с именем — правило про обращения к «Я»', () async {
    expect(notesSystem(null), notesSystem('  '));
    expect(notesSystem(null), isNot(contains('зовут')));
    expect(notesSystem('Анна'), startsWith(notesSystem(null)));
    expect(notesSystem('Анна'), contains('Пользователя («Я») зовут Анна'));
    expect(chatSystemPrompt(null), chatSystem);
    expect(chatSystemPrompt('Анна'), contains('зовут Анна'));

    final provider = _Recorder();
    await writeMeetingNotes(
      provider,
      ['[00:05] Собеседник 1: Анна, подготовишь отчёт?'],
      outFile: File('${root.path}/summary.md'),
      userName: 'Анна',
    );
    expect(provider.systems.single, contains('зовут Анна'));
  });
}
