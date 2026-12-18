import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:znaika/llm_provider.dart';
import 'package:znaika/summarizer.dart' show NotesStop, NotesStopped;

void main() {
  late HttpServer server;
  late String url;
  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    url = 'http://127.0.0.1:${server.port}/gateway/generate?api-version=3&org=a%2Fb';
  });
  tearDown(() => server.close(force: true));

  test('к базовому URL добавляется /chat/completions ровно один раз до параметров', () async {
    final paths = <String>[];
    server.listen((request) async {
      await request.drain();
      paths.add(request.uri.toString());
      request.response.write('{"choices":[{"message":{"content":"OK"}}]}');
      await request.response.close();
    });
    final host = 'http://127.0.0.1:${server.port}';
    for (final path in [
      '/api/paas/v4',
      '/api/paas/v4/',
      '/api/paas/v4/chat/completions',
      '/api/paas/v4/chat/completions/',
      '/api/paas/v4/?key=a%2Fb&x=1&x=2',
      '/chat/completions?key=a%2Fb',
      '',
    ]) {
      await OpenAiCompatibleProvider(url: '$host$path', model: 'test').check();
    }
    expect(paths, [
      for (var i = 0; i < 4; i++) '/api/paas/v4/chat/completions',
      '/api/paas/v4/chat/completions?key=a%2Fb&x=1&x=2',
      '/chat/completions?key=a%2Fb',
      '/chat/completions',
    ]);
  });

  test('проверка без ключа отправляет только пробную фразу и принимает любой непустой текст', () async {
    server.listen((request) async {
      expect(request.method, 'POST');
      expect(request.uri.toString(), '/gateway/generate/chat/completions?api-version=3&org=a%2Fb');
      expect(request.headers.value('Authorization'), isNull);
      expect(request.headers.contentType?.mimeType, 'application/json');
      expect(jsonDecode(await utf8.decoder.bind(request).join()), {
        'model': 'custom-model',
        'messages': [
          {'role': 'user', 'content': 'Reply with OK'},
        ],
        'stream': false,
        'max_tokens': 32,
      });
      request.response.add(utf8.encode('{"choices":[{"message":{"content":"Готов"}}]}'));
      await request.response.close();
    });

    await OpenAiCompatibleProvider(url: url, model: 'custom-model').check();
  });

  test('для проверки доступа достаточно непустого ответа, для заметок нужен полный', () async {
    server.listen((request) async {
      await request.drain();
      request.response.write('{"choices":[{"message":{"content":"O"},"finish_reason":"length"}]}');
      await request.response.close();
    });
    final provider = OpenAiCompatibleProvider(url: url, model: 'test');
    await provider.check();
    await expectLater(
      provider.complete('текст', system: '', task: LlmTask.notes),
      throwsA(isA<LlmException>().having((e) => e.message, 'причина', contains('Ответ модели обрезан'))),
    );
  });

  test('пустой или некорректный ответ даже при HTTP 200 не проходит проверку', () async {
    final bodies = ['bad-json', '{}', '{"choices":[]}', '{"choices":[{"message":{"content":"  "}}]}'];
    server.listen((request) async {
      await request.drain();
      request.response.write(bodies.removeAt(0));
      await request.response.close();
    });
    final provider = OpenAiCompatibleProvider(url: url, model: 'test');
    while (bodies.isNotEmpty) {
      await expectLater(
        provider.check(),
        throwsA(isA<LlmException>().having((e) => e.toString(), 'причина', contains('HTTP 200'))),
      );
    }
  });

  test('запрос заметок передает ключ, модель и русские сообщения, получает полный текст', () async {
    server.listen((request) async {
      expect(request.headers.value('Authorization'), 'Bearer key123');
      expect(request.uri.toString(), '/gateway/generate/chat/completions?api-version=3&org=a%2Fb');
      expect(jsonDecode(await utf8.decoder.bind(request).join()), {
        'model': 'custom-model',
        'messages': [
          {'role': 'system', 'content': 'Составь заметки'},
          {'role': 'user', 'content': '[00:30] Анна: привет!'},
        ],
        'stream': false,
        'max_tokens': 16384,
      });
      request.response.add(utf8.encode('{"choices":[{"message":{"content":"## Приветствие"}}]}'));
      await request.response.close();
    });
    final LlmProvider provider = OpenAiCompatibleProvider(url: url, model: 'custom-model', apiKey: 'key123');
    expect(
      await provider.complete('[00:30] Анна: привет!', system: 'Составь заметки', task: LlmTask.notes),
      '## Приветствие',
    );
  });

  test('при отказе от max_tokens меняется только параметр лимита на том же сервере', () async {
    final requests = <Map<String, dynamic>>[];
    server.listen((request) async {
      expect(request.uri.toString(), '/gateway/generate/chat/completions?api-version=3&org=a%2Fb');
      expect(request.headers.value('Authorization'), 'Bearer key123');
      final body = jsonDecode(await utf8.decodeStream(request)) as Map<String, dynamic>;
      requests.add(body);
      if (body.containsKey('max_tokens')) {
        request.response
          ..statusCode = 400
          ..write('{"error":{"param":"max_tokens","code":"unsupported_parameter"}}');
      } else if (body['stream'] == true) {
        request.response.write('data: {"choices":[{"delta":{"content":"OK"}}]}\n\ndata: [DONE]\n\n');
      } else {
        request.response.write('{"choices":[{"message":{"content":"OK"}}]}');
      }
      await request.response.close();
    });
    final provider = OpenAiCompatibleProvider(url: url, model: 'test', apiKey: 'key123');
    for (final (task, limit) in [(null, 32), (LlmTask.notes, 16384), (LlmTask.title, 128), (LlmTask.chat, 1024)]) {
      requests.clear();
      if (task == null) {
        await provider.check();
      } else {
        expect(await provider.complete('текст', system: 'роль', task: task), 'OK');
      }
      expect(requests, hasLength(2));
      expect(requests.first.remove('max_tokens'), limit);
      expect(requests.last, {...requests.first, 'max_completion_tokens': limit});
    }
  });

  test('большой предел заметок, отклонённый сервером, повторяется один раз с пределом сервера', () async {
    final limits = <Object?>[];
    var message = '';
    server.listen((request) async {
      final body = jsonDecode(await utf8.decodeStream(request)) as Map<String, dynamic>;
      limits.add(body['max_tokens'] ?? body['max_completion_tokens']);
      if (limits.length == 1) {
        request.response
          ..statusCode = 400
          ..write(jsonEncode({'error': {'message': message}}));
      } else {
        request.response.write('{"choices":[{"message":{"content":"## Кратко"}}]}');
      }
      await request.response.close();
    });
    final provider = OpenAiCompatibleProvider(url: url, model: 'test');
    for (final (text, limit) in [
      ('max_tokens is too large: 16384. This model supports at most 4096 completion tokens, whereas you provided 16384.', 4096),
      ('Invalid max_tokens value, the valid range of max_tokens is [1, 8192]', 8192),
      ('max_tokens: 16384 > 8192, which is the maximum allowed number of output tokens', 8192),
      ("This model's maximum context length is 8192 tokens. However, you requested 17000 tokens "
          '(616 in the messages, 16384 in the completion).', 7576),
      ('context window exceeded', 4096),
    ]) {
      limits.clear();
      message = text;
      expect(await provider.complete('текст', system: 'роль', task: LlmTask.notes), '## Кратко');
      expect(limits, [16384, limit], reason: text);
    }
  });

  test('повтор ограничен одной попыткой и только при несовместимости max_tokens', () async {
    var calls = 0;
    var status = 400;
    var message = "Unsupported parameter: 'max_tokens'. Use 'max_completion_tokens' instead.";
    server.listen((request) async {
      await request.drain();
      calls++;
      request.response
        ..statusCode = status
        ..write(jsonEncode({'error': {'message': message}}));
      await request.response.close();
    });
    final provider = OpenAiCompatibleProvider(url: url, model: 'test');
    await expectLater(provider.check(), throwsA(isA<LlmException>()));
    expect(calls, 2);
    status = 429;
    await expectLater(provider.check(), throwsA(isA<LlmException>()));
    expect(calls, 3);
    status = 400;
    message = 'context length exceeded with max_tokens';
    await expectLater(provider.check(), throwsA(isA<ContextLengthExceeded>()));
    expect(calls, 4);
  });

  test('HTTP-ошибки различимы и не показывают ключ из ответа или статуса', () async {
    final cases = [
      (401, 'invalid_api_key', 'авторизац'),
      (403, '', 'доступ'),
      (429, 'insufficient_quota', 'квот'),
      (400, 'context_length_exceeded', 'контекст'),
      (500, '', 'сервер'),
    ];
    var index = 0;
    server.listen((request) async {
      await request.drain();
      final (status, code, _) = cases[index++];
      request.response
        ..statusCode = status
        ..reasonPhrase = 'secret123'
        ..write('{"error":{"code":"$code","message":"secret123"}}');
      await request.response.close();
    });
    final provider = OpenAiCompatibleProvider(url: url, model: 'test', apiKey: 'secret123');
    for (final (status, _, reason) in cases) {
      await expectLater(
        provider.check(),
        throwsA(
          isA<LlmException>().having(
            (e) => e.toString().toLowerCase(),
            'причина',
            allOf(contains('http $status'), contains(reason), isNot(contains('secret123'))),
          ),
        ),
      );
    }
  });

  test('ошибка авторизации распознается даже при неверной кодировке ответа', () async {
    server.listen((request) async {
      await request.drain();
      request.response
        ..statusCode = 401
        ..add([0xff]);
      await request.response.close();
    });
    await expectLater(
      OpenAiCompatibleProvider(url: url, model: 'test').check(),
      throwsA(isA<LlmException>().having((e) => e.toString(), 'причина', allOf(contains('авторизац'), contains('401')))),
    );
  });

  test('чат показывает текст по мере поступления и завершается по [DONE]', () async {
    final first = Completer<void>();
    final chunks = <String>[];
    server.listen((request) async {
      final body = jsonDecode(await utf8.decoder.bind(request).join());
      expect(body['stream'], isTrue);
      expect(body['max_tokens'], 1024);
      final response = request.response..bufferOutput = false;
      response.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
      response.write(
        ': comment\n\ndata: {"choices":[{"delta":{"role":"assistant"}}]}\n\n'
        'data: {"choices":[{"delta":{"reasoning_content":"hidden","content":null}}]}\n\n'
        'data: {"choices":[{"delta":{"content":"При"}}]}\r\n\r\n',
      );
      await response.flush();
      await first.future.timeout(const Duration(seconds: 2));
      response.write(
        'data: {"choices":[{"delta":{"content":"вет"}}]}\n\n'
        'data: {"choices":[{"delta":{},"finish_reason":"stop"}]}\n\ndata: {"choices":[],"usage":{"total_tokens":5}}\n\ndata: [DONE]\n\n',
      );
      await response.close();
    });
    final provider = OpenAiCompatibleProvider(url: url, model: 'test');
    final result = await provider.complete(
      'вопрос',
      system: 'система',
      task: LlmTask.chat,
      onText: (text) {
        chunks.add(text);
        if (!first.isCompleted) first.complete();
      },
    );
    expect(chunks, ['При', 'Привет']);
    expect(result, 'Привет');
  });

  test('после первого фрагмента чат сообщает об ошибке или обрыве потока и скрывает ключ', () async {
    final cases = [
      ('data: {"error":{"code":"insufficient_quota","message":"secret123"}}\n\n', 'квот'),
      ('data: {"choices":[{"delta":{},"finish_reason":"length"}]}\n\n', 'Ответ модели обрезан'),
      ('data: {"unknown":true}\n\n', 'некорректный'),
      ('', 'некорректный'),
    ];
    var index = 0;
    server.listen((request) async {
      await request.drain();
      final (event, _) = cases[index++];
      request.response.write('data: {"choices":[{"delta":{"content":"text"}}]}\n\n$event');
      if (event.isNotEmpty) request.response.write('data: [DONE]\n\n');
      await request.response.close();
    });
    final provider = OpenAiCompatibleProvider(url: url, model: 'test', apiKey: 'secret123');
    for (final (_, reason) in cases) {
      await expectLater(
        provider.complete('вопрос', system: '', task: LlmTask.chat),
        throwsA(
          isA<LlmException>().having(
            (e) => e.toString(),
            'причина',
            allOf(contains(reason), isNot(contains('secret123'))),
          ),
        ),
      );
    }
  });

  test('остановка во время ответа прекращает вывод и прерывает ожидание', () async {
    final stop = NotesStop();
    server.listen((request) async {
      await request.drain();
      request.response
        ..bufferOutput = false
        ..write(
          'data: {"choices":[{"delta":{"content":"first"}}]}\n\n'
          'data: {"choices":[{"delta":{"content":"late"}}]}\n\n',
        );
      await request.response.flush();
    });
    final provider = OpenAiCompatibleProvider(url: url, model: 'test');
    final seen = <String>[];
    final response = provider.complete(
      'text',
      system: '',
      task: LlmTask.chat,
      stop: stop,
      onText: (text) {
        seen.add(text);
        stop.stop();
      },
    );
    await expectLater(response.timeout(const Duration(seconds: 1)), throwsA(isA<NotesStopped>()));
    expect(seen, ['first']);
  });

  test('таймаут ограничивает весь запрос, даже когда заголовки уже получены', () async {
    server.listen((request) async {
      await request.drain();
      request.response
        ..bufferOutput = false
        ..write('{');
      await request.response.flush();
    });
    final provider = OpenAiCompatibleProvider(url: url, model: 'test', timeout: const Duration(milliseconds: 200));
    await expectLater(
      provider.check(),
      throwsA(
        isA<LlmException>().having(
          (e) => e.toString(),
          'таймаут',
          allOf(contains('время ожидания'), contains('HTTP 200')),
        ),
      ),
    );
  });

  test('сетевые ошибки не раскрывают параметры запроса', () async {
    await server.close(force: true);
    final provider = OpenAiCompatibleProvider(url: '$url&token=private', model: 'test', apiKey: 'secret');
    await expectLater(
      provider.check(),
      throwsA(
        isA<LlmException>().having(
          (e) => e.toString().toLowerCase(),
          'сеть',
          allOf(contains('сет'), isNot(contains('private')), isNot(contains('secret'))),
        ),
      ),
    );
  });

  test('проверка не следует перенаправлению на другой адрес', () async {
    final paths = <String>[];
    server.listen((request) async {
      await request.drain();
      paths.add(request.uri.path);
      if (request.uri.path == '/gateway/generate/chat/completions') {
        request.response.statusCode = 303;
        request.response.headers.set('Location', '/elsewhere');
      }
      await request.response.close();
    });
    final provider = OpenAiCompatibleProvider(url: url, model: 'test', apiKey: 'secret');
    await expectLater(provider.check(), throwsA(isA<LlmException>().having((e) => e.status, 'код', 303)));
    expect(paths, ['/gateway/generate/chat/completions']);
  });
}
