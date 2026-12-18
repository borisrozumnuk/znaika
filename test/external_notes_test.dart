import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:znaika/app_globals.dart';
import 'package:znaika/database.dart';
import 'package:znaika/external_profile.dart';
import 'package:znaika/meeting_model.dart';
import 'package:znaika/model_manager.dart';
import 'package:znaika/model_manifest.dart';
import 'package:znaika/summary_models.dart';
import 'package:znaika/llm_provider.dart';
import 'package:znaika/meetings.dart';
import 'package:znaika/summarizer.dart';

const _summary = '''## Кратко
Запланировали отчет [00:03]

## Обсуждение
Срок [00:07]

## Решения
Пятница [00:14]

## Задачи
- [ ] Анна пишет отчет [00:15]

## Открытые вопросы
Нет''';

void main() {
  setUpAll(() async {
    final dir = await Directory.systemTemp.createTemp('models');
    addTearDown(() => dir.delete(recursive: true));
    modelManager = ModelManager(dir);
    await modelManager.check();
  });
  late Directory root;
  late MeetingStore store;
  late Meeting meeting;
  late List<Map> requests;
  late String url;
  late FutureOr<void> Function(HttpResponse) reply;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('external_notes');
    final db = AppDatabase(NativeDatabase.memory());
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await server.close(force: true);
      await db.close();
      await root.delete(recursive: true);
    });
    store = MeetingStore(root, db);
    final dir = await store.create(DateTime(2026, 10, 13));
    await File('${dir.path}/mic.wav').writeAsString('звуковые данные');
    await store.finish(dir, title: 'Новая встреча');
    meeting = (await store.list()).single;
    requests = [];
    url = 'http://127.0.0.1:${server.port}/api';
    server.listen((request) async {
      requests.add(jsonDecode(await utf8.decoder.bind(request).join()) as Map);
      await reply(request.response);
      await request.response.close();
    });
  });

  MeetingModel selectModel() {
    final settings = SummaryModelChoice(File('${root.path}/settings.json'));
    final profile = settings.saveProfile(ExternalProfile(name: 'Офис', url: url, model: 'test'));
    settings.selectExternal(profile, consent: true);
    return MeetingModel.current(settings);
  }

  void answer(HttpResponse response, String text, {String? finishReason}) {
    response.headers.contentType = ContentType.json;
    response.write(
      jsonEncode({
        'choices': [
          {
            'message': {'content': text},
            'finish_reason': ?finishReason,
          },
        ],
      }),
    );
  }

  test('длинная встреча уходит целиком, заголовок создается по сохраненным заметкам', () async {
    final lines = [for (var i = 0; i < 3000; i++) '[00:15] Анна: пункт $i'];
    final model = selectModel();
    reply = (response) async {
      if (requests.length == 1) {
        answer(response, _summary);
      } else {
        expect(await meeting.readSummary(), _summary);
        answer(response, '## "Планирование отчета".');
      }
    };

    final stages = <String>[];
    final title = await generateRecordedNotes(model, lines, outFile: meeting.summaryFile, onProgress: stages.add);
    expect(stages, isNotEmpty);
    expect(title, 'Планирование отчета');
    expect(requests, hasLength(2));
    expect(requests.last['max_tokens'], 128);
    String prompt(int index) => requests[index]['messages'].last['content'] as String;
    expect(lines.join('\n').allMatches(prompt(0)), hasLength(1));
    expect(prompt(0), contains('## Задачи'));
    expect(prompt(0), contains('## Кратко'));
    expect(prompt(1), contains(_summary));
    expect(prompt(1), isNot(contains(lines.first)));
    expect(requests.toString(), isNot(contains('звуковые данные')));
  });

  test('профиль и модель сохраняются до заголовка даже при смене выбора и перезапуске', () async {
    final other = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => other.close(force: true));
    var sentElsewhere = false;
    other.listen((request) {
      sentElsewhere = true;
      request.response.close();
    });
    final settings = File('${root.path}/settings.json');
    final choice = SummaryModelChoice(settings);
    final first = choice.saveProfile(
      ExternalProfile(name: 'Офис', url: '$url?token=private-query', model: 'original', apiKey: 'private-key'),
    );
    final second = choice.saveProfile(
      ExternalProfile(name: 'Дом', url: 'http://127.0.0.1:${other.port}', model: 'other'),
    );
    choice.selectExternal(first, consent: true);
    final model = MeetingModel.current(choice);
    await store.setProcessing(meeting.dir, true, binding: model.binding);
    final meta = File('${meeting.dir.path}/meeting.json');
    expect(await meta.readAsString(), isNot(contains('private-')));
    choice.selectExternal(second, consent: true);
    choice.saveProfile(first.copyWith(model: 'changed'));
    final interrupted = (await store.unfinished()).single;
    final pending = await store.pendingProcessing(interrupted.dir);
    final restored = MeetingModel.resume(SummaryModelChoice(settings), pending!.binding);
    reply = (response) {
      if (requests.length.isOdd) {
        choice.selectExternal(second);
        answer(response, _summary);
      } else {
        answer(response, 'Итог встречи');
      }
    };
    for (final snapshot in [model, restored!]) {
      expect(
        await generateRecordedNotes(snapshot, ['[00:15] Анна: отчет'], outFile: meeting.summaryFile),
        'Итог встречи',
      );
    }
    expect(requests.map((r) => r['model']), everyElement('original'));
    expect(sentElsewhere, isFalse);
    await store.setProcessing(meeting.dir, false);
    expect(await store.pendingProcessing(meeting.dir), isNull);
  });

  test('«Пересоздать заметки» переносит «выполнено» и «не мою» на ту же задачу', () async {
    final model = selectModel();
    await meeting.transcriptFile.writeAsString('[00:05] Я: отчет напишу\n[00:16] Анна: и я');
    await meeting.summaryFile.writeAsString(
      '## Задачи\n- [x] Я — написать отчет [00:05]\n- [ ] Я — проверить цифры [00:16]\n- [ ] Я — старая [09:00]',
    );
    store.setNotMineTasks(meeting.dir, {(at: 16, text: 'проверить цифры')});
    reply = (response) => answer(
          response,
          _summary.replaceFirst(
            '- [ ] Анна пишет отчет [00:15]',
            '- [ ] Я — написать отчет к пятнице [00:07]\n- [ ] Я и Анна — проверить цифры [00:20]',
          ),
        );
    await model.regenerate(store, meeting);
    expect(await meeting.readSummary(), contains('- [x] Я — написать отчет к пятнице [00:07]'));
    expect(await meeting.notMineTasks(), {(at: 20, text: 'проверить цифры')});
  });

  test('неполный ответ не заменяет старые заметки', () async {
    final model = selectModel();
    await meeting.summaryFile.writeAsString('Прежние заметки');
    await meeting.transcriptFile.writeAsString('[00:05] Я: срок завтра');
    for (final (text, reason) in [
      ('## Кратко\nОбрыв', 'stop'),
      (_summary.replaceFirst('Срок [00:07]', ''), 'stop'),
      (_summary, 'length'),
      (_summary, 'content_filter'),
    ]) {
      reply = (response) => answer(response, text, finishReason: reason);
      await expectLater(model.regenerate(store, meeting), throwsA(isA<LlmException>()));
      expect(await meeting.readSummary(), 'Прежние заметки');
    }
  });

  test('заметки, обрезанные пределом длины ответа, пишутся в два прохода: разделы, затем задачи', () async {
    final model = selectModel();
    await meeting.transcriptFile.writeAsString('[00:05] Я: срок завтра');
    await meeting.summaryFile.writeAsString('Прежние заметки');
    final (sections, tasks) = (_summary.split('\n\n## Задачи').first, '## Задачи${_summary.split('## Задачи').last}');
    final stages = <String>[];
    reply = (response) {
      final prompt = requests.last['messages'].last['content'] as String;
      if (requests.length == 1) {
        answer(response, _summary.substring(0, 40), finishReason: 'length');
      } else if (prompt.contains('## Кратко')) {
        answer(response, sections, finishReason: 'stop');
      } else {
        answer(response, tasks, finishReason: 'stop');
      }
    };
    await model.regenerate(store, meeting, onProgress: stages.add);
    expect(requests.where((r) => r['messages'].last['content'].contains('[00:05] Я: срок завтра')), hasLength(3));
    expect(stages, containsAllInOrder(['Пишу выжимку…', 'Ищу задачи и открытые вопросы…']));
    expect(await meeting.readSummary(), _summary);
  });

  test('после переполнения контекста все реплики идут по порядку, части объединяются до сохранения', () async {
    final model = selectModel();
    final lines = [for (var i = 0; i < 4; i++) '[00:0$i] Анна: пункт $i'];
    await meeting.transcriptFile.writeAsString(lines.join('\n'));
    await meeting.summaryFile.writeAsString('Прежние заметки');
    final received = <String>[];
    final merged = <String>[];
    final stages = <String>[];
    reply = (response) async {
      expect(await meeting.readSummary(), 'Прежние заметки');
      final prompt = requests.last['messages'].last['content'] as String;
      final batch = prompt.split('\n').where(lines.contains).toList();
      if (batch.length > 1 || (prompt.contains('## Кратко') && !prompt.contains('Сводка'))) {
        response
          ..statusCode = 400
          ..write('{"error":{"code":"context_length_exceeded"}}');
      } else if (batch.isNotEmpty) {
        received.add(batch.single);
        answer(response, 'Заметка ${received.length}');
      } else if (prompt.contains('Сводка')) {
        answer(response, _summary);
      } else {
        merged.addAll(prompt.split('\n').where((line) => line.startsWith('Заметка ')));
        answer(response, 'Сводка ${merged.length}');
      }
    };
    await model.regenerate(store, meeting, onProgress: stages.add);
    expect(received, lines);
    expect(merged, ['Заметка 1', 'Заметка 2', 'Заметка 3', 'Заметка 4']);
    expect(stages, contains(startsWith('Объединяю')));
    expect(requests.map((r) => r['model']), everyElement('test'));
    // отказ по контексту сначала повторяется с прежним пределом 4096: вдруг мешал большой предел ответа
    expect(requests.map((r) => r['max_tokens']), everyElement(anyOf(16384, 4096)));
    expect(await meeting.readSummary(), _summary);
    expect(await store.unfinished(), isEmpty);
  });

  test('обрезанный ответ на часть не запускает повтор и не заменяет заметки', () async {
    final model = selectModel();
    await meeting.transcriptFile.writeAsString('[00:01] Я: отчет\n[00:02] Анна: завтра');
    await meeting.summaryFile.writeAsString('Прежние заметки');
    reply = (response) {
      if (requests.length == 1) {
        response.statusCode = 413;
      } else {
        answer(response, _summary, finishReason: 'length');
      }
    };
    await expectLater(
      model.regenerate(store, meeting),
      throwsA(isA<LlmException>().having((e) => e.message, 'причина', contains('обрезан'))),
    );
    expect(requests, hasLength(2));
    expect(await meeting.readSummary(), 'Прежние заметки');
  });

  test('остановка между частями не отправляет следующую реплику и не меняет заметки', () async {
    final model = selectModel();
    final stop = NotesStop();
    await meeting.transcriptFile.writeAsString('[00:01] Я: отчет\n[00:02] Анна: завтра');
    await meeting.summaryFile.writeAsString('Прежние заметки');
    reply = (response) {
      if (requests.length == 1) {
        response.statusCode = 413;
      } else {
        answer(response, 'Промежуточные заметки');
      }
    };
    await expectLater(
      model.regenerate(store, meeting, stop: stop, onProgress: (_) {
        if (requests.length == 2) stop.stop();
      }),
      throwsA(isA<NotesStopped>()),
    );
    expect(requests, hasLength(2));
    expect(requests.last.toString(), isNot(contains('Анна: завтра')));
    expect(await meeting.readSummary(), 'Прежние заметки');
    expect(await store.unfinished(), isEmpty);
  });

  test('если даже одна реплика не помещается, сохраняются прежние материалы', () async {
    final model = selectModel();
    await meeting.summaryFile.writeAsString('Прежние заметки');
    await meeting.transcriptFile.writeAsString('[00:05] Я: срок завтра');
    reply = (response) => response
      ..statusCode = 400
      ..write('{"error":{"code":"context_length_exceeded"}}');
    await expectLater(
      model.regenerate(store, meeting),
      throwsA(isA<LlmException>().having((e) => e.message, 'рекомендация', contains('другую модель'))),
    );
    expect(requests.map((r) => r['max_tokens']), [16384, 4096]);
    expect(await meeting.readSummary(), 'Прежние заметки');
    expect(await meeting.readTranscript(), ['[00:05] Я: срок завтра']);
    expect(await store.unfinished(), isEmpty);
  });

  test('отмена пересоздания сохраняет исходный заголовок, заметки и расшифровку', () async {
    final model = selectModel();
    await meeting.summaryFile.writeAsString('Прежние заметки');
    await meeting.transcriptFile.writeAsString('[00:05] Я: срок завтра');
    final stop = NotesStop();
    reply = (response) async {
      final pending = (await store.unfinished()).singleOrNull;
      final processing = await store.pendingProcessing(meeting.dir);
      stop.stop();
      expect(pending?.dir.path, meeting.dir.path);
      expect(processing?.operation, ProcessingOperation.regenerate);
      answer(response, _summary);
    };
    await expectLater(model.regenerate(store, meeting, stop: stop), throwsA(isA<NotesStopped>()));
    expect(await meeting.readSummary(), 'Прежние заметки');
    expect(await meeting.readTranscript(), ['[00:05] Я: срок завтра']);
    expect((await store.list()).single.title, 'Новая встреча');
    expect(await store.unfinished(), isEmpty);
    expect(requests, hasLength(1));
  });

  test('ключ из ответа с HTTP 200 не попадает в заголовок, ошибку и индекс', () async {
    const key = 'test-key-123';
    final settings = SummaryModelChoice(File('${root.path}/settings.json'));
    final profile = settings.saveProfile(ExternalProfile(name: 'Офис', url: url, model: 'test', apiKey: key));
    settings.selectExternal(profile, consent: true);
    reply = (response) => answer(response, requests.length == 1 ? _summary : 'Invalid key $key');
    final errors = <Object>[];
    final title = await generateRecordedNotes(
      MeetingModel.current(settings),
      ['[00:15] Анна: отчет'],
      outFile: meeting.summaryFile,
      onTitleError: errors.add,
    );
    await store.finish(meeting.dir, title: title);
    expect((await store.list()).single.title, startsWith('Запланировали отчет'));
    expect(await File('${meeting.dir.path}/meeting.json').readAsString(), isNot(contains(key)));
    expect(await store.search('Invalid'), isEmpty);
    expect(errors.single.toString(), isNot(contains(key)));
  });

  test('сбой заголовка оставляет готовые заметки и резервное название', () async {
    final model = selectModel();
    reply = (response) => answer(response, requests.length == 1 ? _summary : '');
    final title = await generateRecordedNotes(model, ['[00:15] Анна: отчет'], outFile: meeting.summaryFile);
    await store.finish(meeting.dir, title: title);
    expect(await meeting.readSummary(), _summary);
    expect((await store.list()).single.title, startsWith('Запланировали отчет'));
  });

  test('после прерывания на заголовке отправляются только сохраненные заметки', () async {
    await meeting.summaryFile.writeAsString(_summary);
    final model = selectModel();
    reply = (response) => answer(response, 'Планирование отчета');
    final title = await generateRecordedNotes(
      model,
      ['[00:03] Я: реплика из расшифровки'],
      outFile: meeting.summaryFile,
      savedSummary: await meeting.readSummary(),
    );
    expect(title, 'Планирование отчета');
    expect(requests.single.toString(), contains(_summary));
    expect(requests.single.toString(), isNot(contains('реплика из расшифровки')));
  });

  test('пересоздание по расшифровке меняет только заметки и обновляет поиск', () async {
    final settings = SummaryModelChoice(File('${root.path}/settings.json'));
    final profile = settings.saveProfile(ExternalProfile(name: 'Офис', url: url, model: 'new'));
    settings.selectExternal(profile, consent: true);
    await store.rename(meeting, 'Мой заголовок');
    await meeting.summaryFile.writeAsString('Прежние заметки');
    await meeting.transcriptFile.writeAsString('[00:15] Анна: отчет');
    reply = (response) => answer(response, _summary);

    await MeetingModel.current(settings).regenerate(store, (await store.list()).single);
    expect(requests.single['model'], 'new');
    expect(await store.unfinished(), isEmpty);
    expect(await meeting.readSummary(), _summary);
    expect((await store.search('Запланировали')).single.meeting.title, 'Мой заголовок');
  });

  test('измененный адрес и удаление профиля блокируют автоматическую передачу встречи', () async {
    final file = File('${root.path}/settings.json');
    final settings = SummaryModelChoice(file);
    final first = settings.saveProfile(ExternalProfile(name: 'Офис', url: url, model: 'original'));
    settings.selectExternal(first, consent: true);
    await store.setProcessing(meeting.dir, true, binding: MeetingModel.current(settings).binding);
    final changed = settings.saveProfile(first.copyWith(url: '$url/moved'), consent: true);
    final other = settings.saveProfile(ExternalProfile(name: 'Дом', url: url, model: 'other'));
    settings.selectExternal(other, consent: true);
    reply = (response) => answer(response, _summary);

    Future<void> checkBlocked() async {
      final interrupted = (await store.unfinished()).single;
      final pending = await store.pendingProcessing(interrupted.dir);
      final model = MeetingModel.resume(SummaryModelChoice(file), pending!.binding);
      await expectLater(
        generateRecordedNotes(model, ['[00:01] Я: отчет'], outFile: interrupted.summaryFile),
        throwsA(isA<LlmException>().having((e) => e.message, 'действие', contains('пересоздайте'))),
      );
      expect(requests, isEmpty);
    }

    await checkBlocked();
    settings.deleteProfile(changed);
    await checkBlocked();
  });

  test('прежнюю локальную задачу нельзя передать активному внешнему профилю', () async {
    final file = File('${root.path}/settings.json');
    final settings = SummaryModelChoice(file)..select(gemmaE2b);
    final binding = MeetingModel.current(settings).binding;
    final profile = settings.saveProfile(ExternalProfile(name: 'Офис', url: url, model: 'remote'));
    settings.selectExternal(profile, consent: true);
    final restored = SummaryModelChoice(file);
    expect(MeetingModel.resume(restored, null)?.local, isNotNull);
    final local = MeetingModel.resume(restored, binding);
    expect(local?.local, gemmaE2b);
    await expectLater(
      generateRecordedNotes(local, ['[00:03] Я: отчет'], outFile: meeting.summaryFile),
      throwsStateError,
    );
    expect(modelManager.downloading, isFalse);
    expect(requests, isEmpty);
  });
}
