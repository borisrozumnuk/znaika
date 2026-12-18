import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'meetings.dart';

/// Сколько хранить звук встречи (Настройки → Основные → «Запись звука встречи»).
/// Срок считается от даты встречи; заметки и расшифровка остаются.
enum AudioRetentionPeriod {
  forever(null, 'Хранить всегда'),
  year(365, 'Хранить год'),
  quarter(90, 'Хранить 3 месяца'),
  month(30, 'Хранить месяц'),
  week(7, 'Хранить неделю');

  const AudioRetentionPeriod(this.days, this.label);

  /// null — хранить всегда.
  final int? days;
  final String label;

  /// Для подписей: «старше месяца».
  String get olderThan => switch (this) {
        forever => '',
        year => 'старше года',
        quarter => 'старше 3 месяцев',
        month => 'старше месяца',
        week => 'старше недели',
      };

  Duration? get keep => switch (days) {
        final days? => Duration(days: days),
        null => null,
      };

  static AudioRetentionPeriod ofDays(Object? days) =>
      values.where((p) => p.days != null && p.days == days).firstOrNull ?? forever;
}

/// Выбранный срок: ключ `audioRetentionDays` в settings.json; нет ключа — хранить всегда.
class AudioRetention extends ChangeNotifier {
  AudioRetention(this.settingsFile) {
    try {
      if (jsonDecode(settingsFile.readAsStringSync()) case {'audioRetentionDays': final int days}) {
        _period = AudioRetentionPeriod.ofDays(days);
      }
    } catch (_) {
      // Нет файла или он испорчен — хранить всегда.
    }
  }

  final File settingsFile;
  AudioRetentionPeriod _period = AudioRetentionPeriod.forever;

  AudioRetentionPeriod get period => _period;

  /// Сколько раз убирали звук по сроку — настройки по нему пересчитывают место на диске.
  final removals = ValueNotifier(0);

  /// Сохраняет выбор; не записалось — бросает [FileSystemException], выбор прежний.
  void set(AudioRetentionPeriod period) {
    if (period == _period) return;
    Map<String, Object?> settings = {};
    if (settingsFile.existsSync()) {
      try {
        if (jsonDecode(settingsFile.readAsStringSync()) case Map<String, Object?> data) settings = data;
      } on FormatException {
        // Испорченный файл заменяем только своим ключом — как и остальные настройки.
      }
    }
    period.days == null ? settings.remove('audioRetentionDays') : settings['audioRetentionDays'] = period.days;
    settingsFile.parent.createSync(recursive: true);
    settingsFile.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(settings));
    _period = period;
    notifyListeners();
  }
}

/// Звук, срок хранения которого вышел: встреча и размер её audio.m4a.
typedef ExpiredAudio = ({Meeting meeting, int bytes});

/// Встречи старше [keep], у которых ещё лежит сжатый звук. Звук необработанной встречи
/// (WAV до расшифровки) не трогаем: без него встречу уже не обработать. [skip] — папки,
/// которые сейчас обрабатываются.
Future<List<ExpiredAudio>> expiredAudio(
  MeetingStore store,
  Duration keep, {
  DateTime? now,
  Set<String> skip = const {},
}) async {
  final before = (now ?? DateTime.now()).subtract(keep);
  return [
    for (final meeting in await store.list())
      if (meeting.startedAt.isBefore(before) && !skip.contains(meeting.dir.path))
        if (await store.audioExpirable(meeting))
          (meeting: meeting, bytes: await meeting.audioFile.length()),
  ];
}

/// Убирает звук встреч старше срока; возвращает, у скольких встреч убран.
Future<int> removeExpiredAudio(
  MeetingStore store,
  Duration? keep, {
  required Future<void> Function(File file) moveToTrash,
  DateTime? now,
  Set<String> skip = const {},
}) async {
  if (keep == null) return 0;
  var removed = 0;
  for (final expired in await expiredAudio(store, keep, now: now, skip: skip)) {
    try {
      await store.removeAudio(expired.meeting, moveToTrash: moveToTrash, now: now);
      removed++;
    } on Exception {
      // Не убрался — попробуем при следующей проверке.
    }
  }
  return removed;
}
