import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'external_profile.dart';
import 'summarizer.dart' show NotesStop, NotesStopped;

abstract interface class LlmProvider {
  Future<String> complete(
    String prompt, {
    required String system,
    required LlmTask task,
    void Function(String textSoFar)? onText,
    NotesStop? stop,
  });
}

enum LlmTask { notes, title, chat }

class LlmException implements Exception {
  const LlmException(this.message, [this.status]);
  final String message;
  final int? status;

  @override
  String toString() => status == null ? message : '$message (HTTP $status)';
}

/// Ответ упёрся в предел длины (`finish_reason: length`) — текст обрезан.
class ResponseTruncated extends LlmException {
  const ResponseTruncated([int? status]) : super('Ответ модели обрезан. Достигнут предел длины ответа', status);
}

class ContextLengthExceeded extends LlmException {
  const ContextLengthExceeded(int status) : super('Превышен размер контекста. Выберите другую модель', status);
}

class OpenAiCompatibleProvider implements LlmProvider {
  const OpenAiCompatibleProvider({required this.url, required this.model, this._apiKey = '', this.timeout});

  factory OpenAiCompatibleProvider.fromProfile(ExternalProfile profile) =>
      OpenAiCompatibleProvider(url: profile.url, model: profile.model, apiKey: profile.apiKey);

  final Duration? timeout;
  final String url;
  final String model;
  final String _apiKey;

  Future<void> check({NotesStop? stop}) async {
    await _request('Reply with OK', stop: stop);
  }

  @override
  Future<String> complete(
    String prompt, {
    required String system,
    required LlmTask task,
    void Function(String textSoFar)? onText,
    NotesStop? stop,
  }) => _request(prompt, system: system, task: task, stop: stop, onText: onText);

  Future<String> _request(
    String prompt, {
    String? system,
    LlmTask? task,
    void Function(String textSoFar)? onText,
    NotesStop? stop,
  }) async {
    if (stop?.stopped == true) throw const NotesStopped();
    final client = HttpClient();
    final limit =
        timeout ??
        switch (task) {
          null => const Duration(seconds: 30),
          LlmTask.notes => const Duration(minutes: 10),
          LlmTask.title => const Duration(minutes: 1),
          LlmTask.chat => const Duration(minutes: 5),
        };
    int? httpStatus;
    bool finished = false;
    final cancelled = Completer<String>();
    stop?.onStop = () => cancelled.completeError(const NotesStopped());
    // заметки длинной встречи не помещаются в 4096 токенов ответа, а рассуждающие модели
    // тратят этот же предел на рассуждения. сервер, которому столько нельзя, назовёт свой предел
    final requested = switch (task) {
      null => 32,
      LlmTask.notes => 16384,
      LlmTask.title => 128,
      LlmTask.chat => 1024,
    };
    Future<String> send({bool completionTokens = false, int? limit}) async {
      final maxTokens = limit ?? requested;
      if (finished || stop?.stopped == true) throw const NotesStopped();
      final request = await client.postUrl(chatCompletionsUri(url));
      if (finished || stop?.stopped == true) throw const NotesStopped();
      request.followRedirects = false;
      if (_apiKey.trim().isNotEmpty) request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_apiKey');
      request.headers.contentType = ContentType.json;
      request.add(
        utf8.encode(
          jsonEncode({
            'model': model,
            'messages': [
              if (system != null) {'role': 'system', 'content': system},
              {'role': 'user', 'content': prompt},
            ],
            'stream': task == LlmTask.chat,
            (completionTokens ? 'max_completion_tokens' : 'max_tokens'): maxTokens,
          }),
        ),
      );
      final response = await request.close();
      final status = response.statusCode;
      httpStatus = status;
      try {
        if (status < 200 || status >= 300) {
          final body = await utf8.decodeStream(response);
          if (status == 400 && !completionTokens && _rejectsMaxTokens(body)) {
            return await send(completionTokens: true, limit: limit);
          }
          // большой предел отклонён (модели нельзя столько или не хватает контекста) —
          // один повтор с пределом сервера, а если он не назван — с прежними 4096
          if (status == 400 && limit == null && maxTokens > _fallbackTokens && _limitRejected(body)) {
            return await send(completionTokens: completionTokens, limit: _serverLimit(body, maxTokens));
          }
          throw _serverError(status, body);
        }
        if (task == LlmTask.chat) {
          return await _readChat(response, (text) {
            if (!finished && stop?.stopped != true) onText?.call(text);
          });
        }
        final body = await utf8.decodeStream(response);
        final choice = _choice(body, status, checking: task == null);
        if (choice case {'message': {'content': String content}} when content.trim().isNotEmpty) {
          if (task != null) _checkForKey(content, status);
          return content;
        }
        throw const FormatException();
      } on FormatException {
        if (status < 200 || status >= 300) throw _serverError(status, '');
        throw LlmException('Пустой или некорректный ответ модели', status);
      }
    }

    try {
      return await Future.any([send(), cancelled.future]).timeout(limit);
    } on TimeoutException {
      throw LlmException('Истекло время ожидания ответа модели', httpStatus);
    } on IOException {
      throw LlmException('Сетевая ошибка. Проверьте подключение и адрес сервера', httpStatus);
    } on ArgumentError {
      throw const LlmException('Проверьте URL и API-ключ');
    } on FormatException {
      throw const LlmException('Проверьте URL и API-ключ');
    } finally {
      finished = true;
      stop?.onStop = null;
      client.close(force: true);
    }
  }

  static const _fallbackTokens = 4096;

  // «max_tokens is too large», «valid range of max_tokens is [1, 8192]», «maximum context length»
  static bool _limitRejected(String body) {
    final detail = body.toLowerCase();
    return detail.contains('max_tokens') ||
        detail.contains('max_completion_tokens') ||
        detail.contains('max_output_tokens') ||
        detail.contains('context') ||
        detail.contains('output tokens') ||
        detail.contains('completion tokens');
  }

  /// Предел из ответа сервера: «контекст 8192 … 616 in the messages» — остаток контекста,
  /// иначе — наибольшее число меньше запрошенного («at most 4096», «[1, 8192]», «16384 > 8192»).
  static int _serverLimit(String body, int requested) {
    final context = RegExp(r'maximum context length is (\d+)').firstMatch(body);
    final messages = RegExp(r'(\d+) in the messages').firstMatch(body);
    if (context != null && messages != null) {
      final rest = int.parse(context[1]!) - int.parse(messages[1]!);
      return rest >= 256 ? min(rest, requested) : _fallbackTokens;
    }
    final named = [
      for (final m in RegExp(r'\d+').allMatches(body))
        if (int.parse(m[0]!) case final n when n >= 256 && n < requested) n,
    ];
    return named.isEmpty ? _fallbackTokens : named.reduce(max);
  }

  // некоторые серверы принимают только max_tokens, другие явно требуют его заменить
  bool _rejectsMaxTokens(String body) {
    var message = body;
    try {
      if (jsonDecode(body) case {'error': Map error}) {
        final param = error['param'];
        if (param != null && param != 'max_tokens') return false;
        if (param == 'max_tokens' && error['code'] == 'unsupported_parameter') return true;
        if (error['message'] case String text) message = text;
      }
    } on FormatException {
      // прокси может вернуть текст вместо JSON
    }
    final detail = message.toLowerCase();
    return detail.contains('max_tokens') &&
        detail.contains('max_completion_tokens') &&
        (detail.contains('unsupported') || detail.contains('not supported') || detail.contains('instead'));
  }

  // шлюз может вернуть ошибку с ключом как обычный текст при HTTP 200
  void _checkForKey(String content, int status) {
    if (_apiKey.isNotEmpty && content.contains(_apiKey)) {
      throw LlmException('Сервер вернул API-ключ в тексте ответа', status);
    }
  }

  Map<String, dynamic>? _choice(String data, int status, {bool checking = false}) {
    final event = jsonDecode(data);
    if (event case {'error': Object()}) throw _serverError(status, data);
    if (event case {'choices': [], 'usage': Map()}) return null;
    if (event case {'choices': [Map<String, dynamic> choice, ...]}) {
      final reason = choice['finish_reason'];
      if (checking || reason == null || reason == 'stop') return choice;
      if (reason == 'length') throw ResponseTruncated(status);
    }
    throw const FormatException();
  }

  Future<String> _readChat(HttpClientResponse response, void Function(String)? onText) async {
    final text = StringBuffer();
    final lines = utf8.decoder.bind(response).transform(const LineSplitter());
    await for (final line in lines) {
      if (!line.startsWith('data:')) continue;
      final data = line.substring(5).trim();
      if (data == '[DONE]') {
        if (text.toString().trim().isEmpty) throw const FormatException();
        return text.toString();
      }
      final choice = _choice(data, response.statusCode);
      if (choice == null) continue;
      final delta = choice['delta'];
      if (delta is! Map) throw const FormatException();
      final chunk = delta['content'];
      if (chunk == null &&
          (delta['role'] == 'assistant' || delta['reasoning_content'] is String || choice['finish_reason'] == 'stop')) {
        continue;
      }
      if (chunk is! String) throw const FormatException();
      if (chunk.isEmpty) continue;
      text.write(chunk);
      final answer = text.toString();
      _checkForKey(answer, response.statusCode);
      onText?.call(answer);
    }
    throw const FormatException();
  }

  LlmException _serverError(int status, String body) {
    // сервер может повторить в ответе ключ или текст встречи
    final detail = body.toLowerCase();
    return switch (status) {
      >= 300 && < 400 => LlmException('Сервер запрашивает перенаправление. Укажите конечный URL', status),
      401 => LlmException('Ошибка авторизации. Проверьте API-ключ', status),
      403 => LlmException('Нет доступа к модели', status),
      429 => LlmException('Исчерпана квота или превышен лимит запросов', status),
      408 || 504 => LlmException('Сервер не ответил вовремя', status),
      413 => ContextLengthExceeded(status),
      _ when detail.contains('invalid_api_key') || detail.contains('authentication_error') =>
        LlmException('Ошибка авторизации. Проверьте API-ключ', status),
      _ when detail.contains('insufficient_quota') || detail.contains('rate_limit') =>
        LlmException('Исчерпана квота или превышен лимит запросов', status),
      _ when detail.contains('context_length_exceeded') ||
          detail.contains('context_window_exceeded') ||
          detail.contains('context length') =>
        ContextLengthExceeded(status),
      _ => LlmException('Ошибка сервера модели', status),
    };
  }
}
