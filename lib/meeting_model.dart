import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'app_globals.dart';
import 'external_profile.dart';
import 'llm_provider.dart';
import 'meetings.dart';
import 'model_manifest.dart';
import 'my_tasks.dart';
import 'note_templates.dart';
import 'summarizer.dart';
import 'summary_models.dart';

/// неизменный выбор на время обработки одной встречи или вопроса в чате
class MeetingModel {
  MeetingModel._local(SummaryModel model) : local = model, external = null;
  MeetingModel._external(ExternalProfile profile) : external = profile, local = null;

  final SummaryModel? local;
  final ExternalProfile? external;

  factory MeetingModel.current(SummaryModelChoice choice) {
    final profile = choice.external;
    return profile == null ? MeetingModel._local(choice.effective) : MeetingModel._external(profile);
  }

  /// Название для подписи «Заметки · Gemma 4 E4B, 11:49».
  String get name => external?.name ?? local!.name;

  bool sameChatProvider(MeetingModel other) {
    final a = external;
    final b = other.external;
    if (a == null || b == null) return a == b;
    return a.id == b.id && a.endpoint == b.endpoint && a.model == b.model && a.apiKey == b.apiKey;
  }

  LlmProvider provider({void Function()? onStart}) {
    final profile = external;
    if (profile == null) return LocalLlmProvider(summarizer, file: local!.file, onStart: onStart);
    return OpenAiCompatibleProvider.fromProfile(profile);
  }

  Future<void> regenerate(
    MeetingStore store,
    Meeting meeting, {
    void Function(String stage)? onProgress,
    void Function(String text)? onText,
    NotesStop? stop,
    NoteTemplate template = workMeetingTemplate,
    String? userName,
  }) async {
    await store.setProcessing(meeting.dir, true, binding: binding, operation: ProcessingOperation.regenerate);
    var interrupted = false;
    try {
      if (!selftestMode && local != null && !modelManager.isReady(local!.package)) {
        throw const LlmException('Дождитесь окончания загрузки модели и пересоздайте заметки.');
      }
      final lines = await meeting.readTranscript();
      if (lines.isEmpty) throw const LlmException('В расшифровке нет реплик.');
      final marks = await readTaskMarks(meeting);
      await writeMeetingNotes(
        provider(),
        lines,
        outFile: meeting.summaryFile,
        onProgress: onProgress,
        onText: onText,
        stop: stop,
        template: template,
        userName: userName,
        // Пометки «Я» — каждый раз заново: правка пометок учитывается при пересоздании.
        marks: marksForNotes(await meeting.marks()),
      );
      await carryTaskMarks(store, meeting, marks);
      store.setNoteTemplate(meeting.dir, template.id);
      await store.notesRegenerated(meeting);
    } on NotesStopped {
      interrupted = stop?.interrupted ?? false;
      rethrow;
    } finally {
      if (!interrupted) await store.setProcessing(meeting.dir, false);
    }
  }

  // в URL могут быть закрытые параметры, в папке встречи достаточно отпечатка
  static String _digest(String url) => sha256.convert(utf8.encode(url)).toString();

  Map<String, String> get binding {
    final profile = external;
    if (profile == null) return {'local': local!.id};
    return {'profile': profile.id, 'model': profile.model, 'urlHash': _digest(profile.endpoint)};
  }

  /// без привязки возможна только старая локальная задача
  static MeetingModel? resume(SummaryModelChoice choice, Object? binding) {
    if (binding == null) return MeetingModel._local(choice.effective);
    if (binding case {'profile': String id, 'model': String model, 'urlHash': String hash}) {
      final profile = choice.profiles.where((p) => p.id == id).firstOrNull;
      if (profile == null || !choice.hasConsent(profile) || _digest(profile.endpoint) != hash || model.trim().isEmpty) {
        return null;
      }
      return MeetingModel._external(profile.copyWith(model: model));
    }
    if (binding case {'local': String id}) {
      final local = summaryModels.where((m) => m.id == id).firstOrNull;
      if (local != null) return MeetingModel._local(local);
    }
    return null;
  }
}

const unavailableModel = LlmException(
  'Исходная модель недоступна или адрес изменился. '
  'Выберите модель и пересоздайте заметки вручную.',
);

/// заметки новой встречи записываются до запроса заголовка
Future<String> generateRecordedNotes(
  MeetingModel? model,
  List<String> lines, {
  required File outFile,
  void Function(String stage)? onProgress,
  void Function(String text)? onText,
  NotesStop? stop,
  String? savedSummary,
  void Function(Object error)? onTitleError,
  NoteTemplate template = workMeetingTemplate,
  String? userName,
  List<MeetingMark> marks = const [],
  bool writeTitle = true,
}) async {
  if (model == null) throw unavailableModel;
  await waitForSummaryModel(model.local, (stage) => onProgress?.call(stage), stop: stop);
  final provider = model.provider();
  final summary = savedSummary != null && savedSummary.isNotEmpty
      ? savedSummary
      : await writeMeetingNotes(
          provider,
          lines,
          outFile: outFile,
          onProgress: onProgress,
          onText: onText,
          stop: stop,
          template: template,
          userName: userName,
          marks: marksForNotes(marks),
        );
  // Название вписали сами — модель его не придумывает.
  if (!writeTitle) return '';
  onProgress?.call('Придумываю заголовок…');
  onText?.call(summary);
  return createMeetingTitle(provider, summary, stop: stop, onError: onTitleError);
}
