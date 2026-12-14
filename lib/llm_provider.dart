import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
    Future<String> send({bool completionTokens = false}) async {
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
            (completionTokens ? 'max_completion_tokens' : 'max_tokens'): switch (task) {
              null => 32,
              LlmTask.notes => 4096,
              LlmTask.title => 128,
              LlmTask.chat => 1024,
            },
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
            return await send(completionTokens: true);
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
      if (reason == 'length') throw LlmException('Ответ модели обрезан. Достигнут предел длины ответа', status);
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
