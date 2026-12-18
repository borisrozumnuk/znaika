import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'log.dart';

/// Встреча, на которую ссылается ответ: номер в тексте ([1], [2]…) — её место в списке.
/// Название и время — на момент ответа: встречу могли с тех пор переименовать или удалить.
class SavedSource {
  const SavedSource({
    required this.folder,
    required this.title,
    required this.startedAt,
    this.durationSeconds,
    this.fragments = 0,
  });

  /// Имя папки встречи в recordings.
  final String folder;
  final String title;
  final DateTime startedAt;
  final double? durationSeconds;

  /// Сколько фрагментов расшифровки прочитала модель.
  final int fragments;

  Map<String, Object?> toJson() => {
        'folder': folder,
        'title': title,
        'startedAt': startedAt.toIso8601String(),
        'durationSeconds': ?durationSeconds,
        if (fragments > 0) 'fragments': fragments,
      };

  static SavedSource fromJson(Map<String, Object?> json) => SavedSource(
        folder: json['folder'] as String,
        title: json['title'] as String? ?? '',
        startedAt: DateTime.parse(json['startedAt'] as String),
        durationSeconds: (json['durationSeconds'] as num?)?.toDouble(),
        fragments: (json['fragments'] as num?)?.toInt() ?? 0,
      );
}

/// Вопрос и готовый ответ. [model] — кто ответил: [localChatModel] или внешняя модель
/// (её профиль и адрес). Внешней модели история чата уходит только из её же ответов.
class SavedTurn {
  const SavedTurn({required this.question, required this.answer, required this.model, this.sources = const []});

  final String question;
  final String answer;
  final String model;
  final List<SavedSource> sources;

  Map<String, Object?> toJson() => {
        'question': question,
        'answer': answer,
        'model': model,
        if (sources.isNotEmpty) 'sources': [for (final s in sources) s.toJson()],
      };

  static SavedTurn fromJson(Map<String, Object?> json) => SavedTurn(
        question: json['question'] as String,
        answer: json['answer'] as String? ?? '',
        model: json['model'] as String? ?? localChatModel,
        sources: [
          for (final s in json['sources'] as List? ?? const []) SavedSource.fromJson((s as Map).cast<String, Object?>()),
        ],
      );
}

/// [SavedTurn.model] ответа модели на этом Mac.
const localChatModel = 'local';

/// Сохранённый чат — файл `chats/<время начала>.json`. Название — первый вопрос.
class SavedChat {
  SavedChat({required this.id, required this.createdAt, DateTime? updatedAt, List<SavedTurn>? turns})
      : updatedAt = updatedAt ?? createdAt,
        turns = turns ?? [];

  /// Имя файла без .json.
  final String id;
  final DateTime createdAt;

  /// Когда задан последний вопрос: по нему чаты идут в списке.
  DateTime updatedAt;
  final List<SavedTurn> turns;

  String get title => turns.isEmpty ? '' : turns.first.question;

  Map<String, Object?> toJson() => {
        'createdAt': createdAt.toIso8601String(),
        'updatedAt': updatedAt.toIso8601String(),
        'turns': [for (final t in turns) t.toJson()],
      };

  static SavedChat fromJson(String id, Map<String, Object?> json) => SavedChat(
        id: id,
        createdAt: DateTime.parse(json['createdAt'] as String),
        updatedAt: DateTime.tryParse(json['updatedAt'] as String? ?? ''),
        turns: [for (final t in json['turns'] as List? ?? const []) SavedTurn.fromJson((t as Map).cast<String, Object?>())],
      );
}

/// Чаты раздела «Спросить» — файлы в папке [dir], как встречи — папки в recordings
/// (docs/adr/0021). Список — свежие первыми.
class ChatStore extends ChangeNotifier {
  ChatStore(this.dir);

  final Directory dir;

  List<SavedChat> get chats => List.unmodifiable(_chats);
  final _chats = <SavedChat>[];

  SavedChat? byId(String? id) => id == null ? null : _chats.where((c) => c.id == id).firstOrNull;

  /// Читает чаты с диска. Файл, который не читается, пропускается и остаётся на месте.
  Future<void> load() async {
    final loaded = <SavedChat>[];
    if (await dir.exists()) {
      await for (final entry in dir.list()) {
        final name = entry.uri.pathSegments.last;
        if (entry is! File || !name.endsWith('.json') || name.startsWith('.')) continue;
        try {
          final json = jsonDecode(await entry.readAsString()) as Map<String, Object?>;
          final chat = SavedChat.fromJson(name.substring(0, name.length - 5), json);
          if (chat.turns.isNotEmpty) loaded.add(chat);
        } catch (e) {
          logLine('Чаты: не удалось прочитать $name: $e');
        }
      }
    }
    _chats
      ..clear()
      ..addAll(loaded);
    _sort();
    notifyListeners();
  }

  /// Новый чат, ещё не сохранённый: файл появится при первом [save].
  SavedChat create(DateTime createdAt) {
    final base = createdAt.toIso8601String().replaceAll(':', '-').split('.').first;
    var id = base;
    for (var n = 2; _chats.any((c) => c.id == id) || File('${dir.path}/$id.json').existsSync(); n++) {
      id = '$base-$n';
    }
    return SavedChat(id: id, createdAt: createdAt);
  }

  /// Записывает чат целиком: во временный файл и переименованием — оборванная запись
  /// не портит прежнюю версию.
  Future<void> save(SavedChat chat) async {
    await dir.create(recursive: true);
    final file = File('${dir.path}/${chat.id}.json');
    final tmp = File('${dir.path}/.${chat.id}.json.tmp');
    await tmp.writeAsString(const JsonEncoder.withIndent('  ').convert(chat.toJson()), flush: true);
    await tmp.rename(file.path);
    // Тот же чат, прочитанный с диска другим объектом (load во время ответа), заменяется.
    _chats
      ..removeWhere((c) => c.id == chat.id)
      ..add(chat);
    _sort();
    notifyListeners();
  }

  /// Удаляет чат: файл — через [moveToTrash] (в приложении — в Корзину macOS).
  Future<void> delete(SavedChat chat, {required Future<void> Function(File file) moveToTrash}) async {
    final file = File('${dir.path}/${chat.id}.json');
    if (await file.exists()) await moveToTrash(file);
    _chats.remove(chat);
    notifyListeners();
  }

  void _sort() => _chats.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
}
