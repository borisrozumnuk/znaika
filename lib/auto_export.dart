import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import 'log.dart';
import 'meetings.dart';

/// Автоэкспорт: после обработки встречи её Markdown (заголовок, заметки, расшифровка — как
/// «Экспортировать…») кладётся в выбранную папку, например в хранилище Obsidian или iCloud Drive.
/// Основное хранилище встреч не меняется (docs/adr/0016). Файл обновляется при переименовании
/// встречи, именах собеседников и «Пересоздать заметки»; удаление встречи его не трогает.
/// Папка — ключ `exportFolder` в settings.json (null — автоэкспорт выключен), шаблон имени
/// файла — `exportFileTemplate` (см. [exportPath]).
class AutoExport extends ChangeNotifier {
  AutoExport(this.settingsFile) {
    try {
      final settings = jsonDecode(settingsFile.readAsStringSync());
      if (settings case {'exportFolder': String path} when path.isNotEmpty) _folder = Directory(path);
      if (settings case {'exportFileTemplate': String template} when template.trim().isNotEmpty) {
        _template = template;
      }
    } catch (_) {
      // Нет файла или он испорчен — автоэкспорт выключен, шаблон стандартный.
    }
  }

  final File settingsFile;
  Directory? _folder;
  String _template = defaultExportTemplate;

  Directory? get folder => _folder;
  String get template => _template;

  /// Включить автоэкспорт в [folder] или выключить (null). Остальные настройки не трогает.
  void setFolder(Directory? folder) {
    _write('exportFolder', folder?.path);
    _folder = folder;
    notifyListeners();
  }

  /// Шаблон имени файла; пустой — стандартный. Действует на следующие выгрузки.
  void setTemplate(String template) {
    final clean = template.trim().isEmpty ? defaultExportTemplate : template.trim();
    _write('exportFileTemplate', clean == defaultExportTemplate ? null : clean);
    _template = clean;
    notifyListeners();
  }

  void _write(String key, Object? value) {
    Map<String, Object?> settings = {};
    if (settingsFile.existsSync()) {
      try {
        if (jsonDecode(settingsFile.readAsStringSync()) case Map<String, Object?> data) settings = data;
      } on FormatException {
        // Испорченный файл заменяем только своим ключом — как и выбор модели.
      }
    }
    settings[key] = value;
    settingsFile.parent.createSync(recursive: true);
    settingsFile.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(settings));
  }

  /// Выгружает встречу, если автоэкспорт включён; путь файла или null. Ошибки — в журнал:
  /// экспорт не должен мешать обработке встречи.
  Future<File?> export(Meeting meeting, String markdown, MeetingStore store) async {
    final folder = _folder;
    if (folder == null) return null;
    try {
      return await exportMeeting(meeting, markdown, store, folder, template: _template);
    } catch (e) {
      logLine('Автоэкспорт не удался (${meeting.dir.path} → ${folder.path}): $e');
      return null;
    }
  }
}

/// Стандартный шаблон имени: «2026-12-14 Планёрка.md», как у «Экспортировать…».
const defaultExportTemplate = '{дата} {название}';

/// Подстановки шаблона имени файла — для подсказки в настройках.
const exportTemplateFields = ['{дата}', '{время}', '{название}', '{год}', '{месяц}', '{день}'];

/// Путь файла встречи внутри папки автоэкспорта по [template], без «.md»: подстановки
/// `{дата}` (2026-12-14), `{время}` (10-30), `{название}`, `{год}`, `{месяц}`, `{день}`;
/// «/» в шаблоне — подпапки («{год}/{месяц}/{дата} {название}»). Символы, запрещённые в именах
/// файлов, и «/» в названии встречи заменяются пробелом; пустые части пути отбрасываются,
/// а если не осталось ничего — стандартный шаблон.
String exportPath(Meeting meeting, String template) {
  final d = meeting.startedAt;
  String two(int v) => v.toString().padLeft(2, '0');
  final title = meeting.title.replaceAll(RegExp(r'\s+'), ' ').trim();
  final values = {
    '{дата}': '${d.year}-${two(d.month)}-${two(d.day)}',
    '{время}': '${two(d.hour)}-${two(d.minute)}',
    '{название}': title.length > 80 ? title.substring(0, 80).trim() : (title.isEmpty ? 'Встреча' : title),
    '{год}': '${d.year}',
    '{месяц}': two(d.month),
    '{день}': two(d.day),
  };
  final parts = [
    for (final part in template.split('/'))
      values.entries
          .fold(part, (text, e) => text.replaceAll(e.key, e.value.replaceAll('/', ' ')))
          .replaceAll(RegExp(r'[:\\?*"<>|\n]+'), ' ')
          .replaceAll(RegExp(r'\s+'), ' ')
          .trim(),
  ].where((part) => part.isNotEmpty && part != '.' && part != '..').toList();
  if (parts.isEmpty) return exportPath(meeting, defaultExportTemplate);
  return parts.join('/');
}

/// Пишет [markdown] встречи в [folder] по шаблону имени [template] («2026-12-14 Название.md»).
/// Встреча, которую переименовали (или сменили шаблон), переезжает в новый файл: свой прежний
/// внутри этой же папки удаляется (в прежней папке, если папку сменили, — остаётся). Чужой файл
/// с тем же именем — другая встреча с тем же названием в тот же день или просто файл
/// пользователя — не перезаписывается: берётся «… (2).md», «… (3).md».
Future<File> exportMeeting(
  Meeting meeting,
  String markdown,
  MeetingStore store,
  Directory folder, {
  String template = defaultExportTemplate,
}) async {
  final previous = await meeting.exportedFile();
  final stem = '${folder.path}/${exportPath(meeting, template)}';
  var target = File('$stem.md');
  for (var n = 2; target.path != previous && await target.exists(); n++) {
    target = File('$stem ($n).md');
  }
  await target.parent.create(recursive: true);
  final pending = File('${target.parent.path}/.${target.uri.pathSegments.last}.tmp');
  await pending.writeAsString(markdown);
  await pending.rename(target.path);
  if (previous != null && previous != target.path && previous.startsWith('${folder.path}/')) {
    final old = File(previous);
    if (await old.exists()) await old.delete();
  }
  store.setExportedFile(meeting.dir, target.path);
  return target;
}
