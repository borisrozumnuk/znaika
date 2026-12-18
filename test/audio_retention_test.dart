import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:znaika/audio_retention.dart';
import 'package:znaika/database.dart';
import 'package:znaika/meetings.dart';

void main() {
  late Directory root;
  late MeetingStore store;
  final now = DateTime(2026, 12, 17, 12);

  setUp(() async {
    root = await Directory.systemTemp.createTemp('audio_retention');
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(() async {
      await db.close();
      await root.delete(recursive: true);
    });
    store = MeetingStore(Directory('${root.path}/recordings'), db);
  });

  /// Обработанная встреча со сжатым звуком; [processed] = false — только WAV, без расшифровки.
  Future<Meeting> meeting(DateTime at, {bool processed = true}) async {
    final dir = await store.create(at);
    if (processed) {
      await File('${dir.path}/transcript.md').writeAsString('[00:01] Я: Привет.\n');
      await File('${dir.path}/audio.m4a').writeAsBytes(List.filled(1000, 0));
      await File('${dir.path}/waveform.json').writeAsString('[]');
    } else {
      await File('${dir.path}/mic.wav').writeAsBytes(List.filled(5000, 0));
    }
    await store.finish(dir, title: 'Встреча ${at.day}');
    return (await store.list()).firstWhere((m) => m.dir.path == dir.path);
  }

  test('срок: старше — в Корзину, свежий и необработанный звук остаются, в meeting.json — когда убран', () async {
    final old = await meeting(DateTime(2026, 11, 1));
    final fresh = await meeting(DateTime(2026, 12, 10));
    final raw = await meeting(DateTime(2026, 10, 1), processed: false);
    final processing = await meeting(DateTime(2026, 10, 2));
    await store.setProcessing(processing.dir, true);

    final expired = await expiredAudio(store, const Duration(days: 30), now: now);
    expect(expired.map((e) => e.meeting.dir.path), [old.dir.path]);
    expect(expired.single.bytes, 1000);

    final trashed = <String>[];
    final removed = await removeExpiredAudio(
      store,
      const Duration(days: 30),
      now: now,
      moveToTrash: (file) async {
        trashed.add(file.path);
        await file.delete();
      },
    );
    expect(removed, 1);
    expect(trashed, [old.audioFile.path]);
    expect(File('${old.dir.path}/waveform.json').existsSync(), isFalse);
    expect(await old.audioRemoved(), now);
    expect(await old.transcriptFile.exists(), isTrue);
    expect(await fresh.audioFile.exists(), isTrue);
    expect(await fresh.audioRemoved(), isNull);
    expect(File('${raw.dir.path}/mic.wav').existsSync(), isTrue);
    expect(await processing.audioFile.exists(), isTrue);

    // Встреча без звука остаётся в списке.
    await store.sync();
    expect((await store.list()).map((m) => m.dir.path), contains(old.dir.path));

    // «Хранить всегда» ничего не трогает.
    expect(await removeExpiredAudio(store, null, now: now, moveToTrash: (_) async => fail('в Корзину')), 0);
  });

  test('Корзина не сработала — звук и meeting.json прежние, попробуем в другой раз', () async {
    final old = await meeting(DateTime(2026, 11, 1));
    final removed = await removeExpiredAudio(
      store,
      const Duration(days: 7),
      now: now,
      moveToTrash: (_) async => throw const FileSystemException('нет доступа'),
    );
    expect(removed, 0);
    expect(await old.audioFile.exists(), isTrue);
    expect(await old.audioRemoved(), isNull);
  });

  test('выбор срока — в settings.json; «Хранить всегда» убирает ключ', () async {
    final file = File('${root.path}/settings.json');
    await file.writeAsString(jsonEncode({'userName': 'Анна'}));
    final retention = AudioRetention(file);
    expect(retention.period, AudioRetentionPeriod.forever);
    retention.set(AudioRetentionPeriod.month);
    expect(jsonDecode(file.readAsStringSync()), {'userName': 'Анна', 'audioRetentionDays': 30});
    expect(AudioRetention(file).period, AudioRetentionPeriod.month);
    retention.set(AudioRetentionPeriod.forever);
    expect(jsonDecode(file.readAsStringSync()), {'userName': 'Анна'});
    // Незнакомое число дней — как «Хранить всегда», ничего не удаляется.
    await file.writeAsString(jsonEncode({'audioRetentionDays': 3}));
    expect(AudioRetention(file).period, AudioRetentionPeriod.forever);
  });
}
