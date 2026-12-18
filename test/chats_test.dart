import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:znaika/chat_page.dart';
import 'package:znaika/chats.dart';

void main() {
  late Directory root;

  setUp(() async => root = await Directory.systemTemp.createTemp('chats_test'));
  tearDown(() => root.delete(recursive: true));

  SavedTurn turn(String question, {String model = localChatModel}) => SavedTurn(
        question: question,
        answer: 'Ответ на «$question» [1]',
        model: model,
        sources: [
          SavedSource(
            folder: '2026-12-15T15-00-00',
            title: 'Ретро спринта 41',
            startedAt: DateTime(2026, 12, 15, 15),
            durationSeconds: 2460,
            fragments: 3,
          ),
        ],
      );

  test('чат сохраняется файлом и читается обратно со всеми ответами и источниками', () async {
    final store = ChatStore(Directory('${root.path}/chats'));
    final chat = store.create(DateTime(2026, 12, 17, 12, 5, 30))..turns.add(turn('Что решили по релизу?'));
    await store.save(chat);
    expect(chat.id, '2026-12-17T12-05-30');
    expect(File('${root.path}/chats/2026-12-17T12-05-30.json').existsSync(), isTrue);
    // Временный файл после записи не остаётся.
    expect(Directory('${root.path}/chats').listSync(), hasLength(1));

    final reread = ChatStore(store.dir);
    await reread.load();
    final loaded = reread.chats.single;
    expect(loaded.id, chat.id);
    expect(loaded.title, 'Что решили по релизу?');
    expect(loaded.createdAt, DateTime(2026, 12, 17, 12, 5, 30));
    final source = loaded.turns.single.sources.single;
    expect(loaded.turns.single.answer, 'Ответ на «Что решили по релизу?» [1]');
    expect(loaded.turns.single.model, localChatModel);
    expect((source.folder, source.title, source.durationSeconds, source.fragments),
        ('2026-12-15T15-00-00', 'Ретро спринта 41', 2460.0, 3));
  });

  test('список — по последнему вопросу, свежие первыми; битый и пустой файлы пропускаются', () async {
    final store = ChatStore(Directory('${root.path}/chats'));
    final old = store.create(DateTime(2026, 12, 10))..turns.add(turn('Старый'));
    await store.save(old);
    final fresh = store.create(DateTime(2026, 12, 16))..turns.add(turn('Свежий'));
    await store.save(fresh);
    expect([for (final c in store.chats) c.title], ['Свежий', 'Старый']);

    // Старый продолжили — он наверху.
    old
      ..turns.add(turn('Ещё вопрос'))
      ..updatedAt = DateTime(2026, 12, 17);
    await store.save(old);
    expect([for (final c in store.chats) c.title], ['Старый', 'Свежий']);

    await File('${store.dir.path}/broken.json').writeAsString('{не json');
    await File('${store.dir.path}/empty.json').writeAsString('{"createdAt": "2026-12-01T10:00:00", "turns": []}');
    final reread = ChatStore(store.dir);
    await reread.load();
    expect([for (final c in reread.chats) c.title], ['Старый', 'Свежий']);
    expect(reread.chats.first.turns, hasLength(2));
    // Битый файл остаётся на месте — его можно поправить руками.
    expect(File('${store.dir.path}/broken.json').existsSync(), isTrue);
  });

  test('два чата в одну секунду не перезаписывают друг друга', () async {
    final store = ChatStore(Directory('${root.path}/chats'));
    final at = DateTime(2026, 12, 17, 9);
    final a = store.create(at)..turns.add(turn('Первый'));
    await store.save(a);
    final b = store.create(at)..turns.add(turn('Второй'));
    await store.save(b);
    expect(b.id, isNot(a.id));
    expect(store.chats, hasLength(2));
  });

  test('удаление — через Корзину, чат пропадает из списка', () async {
    final store = ChatStore(Directory('${root.path}/chats'));
    final chat = store.create(DateTime(2026, 12, 17))..turns.add(turn('Удаляемый'));
    await store.save(chat);
    final trashed = <String>[];
    await store.delete(chat, moveToTrash: (file) async {
      trashed.add(file.path);
      await file.delete();
    });
    expect(trashed, ['${store.dir.path}/${chat.id}.json']);
    expect(store.chats, isEmpty);
  });

  test('строка чата в списке: сколько вопросов и когда последний', () {
    final now = DateTime(2026, 12, 17, 18);
    SavedChat chat(int questions, DateTime at) =>
        SavedChat(id: 'x', createdAt: at, turns: [for (var i = 0; i < questions; i++) turn('$i')]);
    expect(chatListLine(chat(2, DateTime(2026, 12, 17, 12, 5)), now: now), '2 вопроса · сегодня, 12:05');
    expect(chatListLine(chat(1, DateTime(2026, 12, 16, 18, 10)), now: now), '1 вопрос · вчера, 18:10');
    expect(chatListLine(chat(5, DateTime(2026, 12, 11, 9, 30)), now: now), '5 вопросов · 11 декабря, 09:30');
  });
}
