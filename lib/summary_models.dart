import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/cupertino.dart';
import 'package:macos_ui/macos_ui.dart';

import 'app_globals.dart';
import 'external_models.dart';
import 'external_profile.dart';
import 'model_cards.dart';
import 'model_manager.dart';
import 'model_manifest.dart';
import 'summarizer.dart';
import 'ui.dart';

/// выбранная локальная модель или внешний профиль с согласием для его URL
class SummaryModelChoice extends ChangeNotifier {
  SummaryModelChoice(this.settingsFile) {
    try {
      final settings = jsonDecode(settingsFile.readAsStringSync()) as Map;
      if (settings['externalProfiles'] case final List entries) {
        for (final entry in entries) {
          final profile = ExternalProfile.fromJson(entry);
          if (profile == null || summaryModels.any((m) => m.id == profile.id)) {
            continue;
          }
          _profiles[profile.id] = profile;
          if (entry['approvedUrl'] == profile.endpoint) _approved[profile.id] = profile.endpoint;
        }
      }
      final id = settings['summaryModel'];
      final profile = _profiles[id];
      if (id is String && (summaryModels.any((m) => m.id == id) ||
          profile != null && hasConsent(profile))) {
        _id = id;
        _saved = true;
      }
    } catch (_) {
      // Нет файла или он испорчен — рекомендованная модель.
    }
    modelManager.summaryPackage = external == null ? chosen.package : null;
    modelManager.addListener(_onModels);
  }

  final File settingsFile;
  String _id = gemmaE4b.id;
  Map<String, ExternalProfile> _profiles = {};

  Map<String, String> _approved = {};

  List<ExternalProfile> get profiles => List.unmodifiable(_profiles.values);
  ExternalProfile? get external => _profiles[_id];

  String get name => external?.name ?? effective.name;
  bool get ready => external != null || modelManager.isReady(effective.package);

  bool hasConsent(ExternalProfile profile) => _approved[profile.id] == profile.endpoint;

  bool selectExternal(ExternalProfile profile, {bool consent = false}) {
    if (_profiles[profile.id]?.url != profile.url) return false;
    if (!consent && !hasConsent(profile)) return false;
    try {
      _save(id: profile.id, approved: {..._approved, profile.id: profile.endpoint});
    } on FileSystemException {
      return false;
    }
    _activate(null, restart: true);
    return true;
  }

  ExternalProfile saveProfile(ExternalProfile profile, {bool consent = false}) {
    if (!profile.valid) throw ArgumentError('Проверьте название, URL и модель');
    if (profile.id.isEmpty) {
      final random = Random.secure();
      final id = base64Url.encode(List.generate(15, (_) => random.nextInt(256)));
      profile = profile.copyWith(id: id);
    } else if (!_profiles.containsKey(profile.id)) {
      throw StateError('Профиль удален');
    }
    final approved = {..._approved};
    if (!hasConsent(profile)) {
      if (profile.id == _id && !consent) throw StateError('Подтвердите новый адрес');
      approved.remove(profile.id);
      if (consent) approved[profile.id] = profile.endpoint;
    }
    _save(profiles: {..._profiles, profile.id: profile}, approved: approved);
    notifyListeners();
    return profile;
  }

  bool deleteProfile(ExternalProfile profile) {
    if (profile.id == _id || !_profiles.containsKey(profile.id)) return false;
    try {
      _save(
        profiles: {..._profiles}..remove(profile.id),
        approved: {..._approved}..remove(profile.id),
      );
    } on FileSystemException {
      return false;
    }
    notifyListeners();
    return true;
  }

  /// Пользователь выбирал модель сам — рекомендация её не меняет.
  bool _saved = false;

  /// Рекомендованная для этого Mac (по памяти); null — ещё не определили.
  SummaryModel? recommended;

  /// Модель, которую выбрали скачать: когда скачается — станет выбранной.
  String? _wanted;

  SummaryModel get chosen => summaryModels.firstWhere(
    (m) => m.id == _id,
    orElse: () => recommended ?? gemmaE4b,
  );

  /// Модель, которой на самом деле пишутся заметки: выбранная, а пока она не скачана —
  /// любая другая скачанная; если скачанных нет — выбранная (заметки её дождутся).
  SummaryModel get effective {
    if (modelManager.isReady(chosen.package)) return chosen;
    return summaryModels
            .where((m) => modelManager.isReady(m.package))
            .firstOrNull ??
        chosen;
  }

  /// Рекомендация по памяти этого Mac: становится выбором, если пользователь не выбирал.
  void recommend(SummaryModel model) {
    recommended = model;
    if (!_saved && !_unsaved) _setChosen(model);
    notifyListeners();
  }

  bool _unsaved = false;
  bool get unsaved => _unsaved;

  void select(SummaryModel model, {bool restart = false}) {
    if (restart && !_unsaved && model.id == _id) return;
    try {
      _save(id: model.id);
    } on FileSystemException {
      // после выбора локальной модели новые встречи нельзя отправлять на прежний сервер
      _id = model.id;
      _unsaved = true;
    }
    _activate(model.package, restart: restart);
  }

  // встреча может еще расшифровываться, когда пользователь переключится на сервер
  final _inUse = <ModelPackage>[];

  Future<void> keepDownloadFor(SummaryModel? local, Future<void> Function() process) async {
    if (local == null) return process();
    _inUse.add(local.package);
    try {
      await process();
    } finally {
      _inUse.remove(local.package);
    }
  }

  void _activate(ModelPackage? package, {required bool restart}) {
    _wanted = null;
    final resume = restart && modelManager.downloading && _inUse.every(modelManager.isReady);
    if (resume) modelManager.pause();
    modelManager.summaryPackage = package;
    if (resume) modelManager.start();
    notifyListeners();
  }

  void _setChosen(SummaryModel model) {
    _id = model.id;
    modelManager.summaryPackage = model.package;
  }

  /// Скачать модель и, когда скачается, сразу писать заметки ею.
  Future<void> download(SummaryModel model) async {
    _wanted = model.id;
    await modelManager.download(model.package);
    notifyListeners();
  }

  /// Удалить скачанную модель вместе с её кэшем GPU-ядер (он размером почти с модель).
  Future<void> delete(SummaryModel model) async {
    if (model.id == _wanted) _wanted = null;
    // Удалили выбранную — выбираем другую скачанную (или рекомендованную).
    if (model.id == _id) {
      final other =
          summaryModels
              .where((m) => m.id != model.id && modelManager.isReady(m.package))
              .firstOrNull ??
          recommended ??
          gemmaE4b;
      select(other);
    }
    await modelManager.delete(model.package);
    final cache = Directory('${appCacheDir.path}/litert-lm-f32');
    if (await cache.exists()) {
      await for (final entry in cache.list()) {
        final name = entry.uri.pathSegments.last;
        if (entry is File && name.startsWith(model.file)) {
          await entry.delete();
        }
      }
    }
    notifyListeners();
  }

  void _onModels() {
    final wanted = _wanted;
    if (wanted == null) return;
    final model = summaryModels.firstWhere((m) => m.id == wanted);
    final status = modelManager.stateOf(model.package).status;
    if (status == PackageStatus.ready) {
      select(model);
    } else if (status == PackageStatus.failed ||
        status == PackageStatus.missing) {
      _wanted = null;
    }
  }

  void _save({
    String? id,
    Map<String, ExternalProfile>? profiles,
    Map<String, String>? approved,
  }) {
    Map<String, Object?> settings = {};
    if (settingsFile.existsSync()) {
      try {
        final data = jsonDecode(settingsFile.readAsStringSync());
        if (data is Map<String, Object?>) settings = data;
      } on FormatException {
        // поврежденный файл заменяем только при явном сохранении
      }
    }
    if (_saved || _unsaved || id != null) settings['summaryModel'] = id ?? _id;
    settings['externalProfiles'] = [
      for (final profile in (profiles ?? _profiles).values)
        {
          ...profile.toJson(),
          'approvedUrl': ?(approved ?? _approved)[profile.id],
        },
    ];
    settingsFile.writeAsStringSync(
      const JsonEncoder.withIndent('  ').convert(settings),
    );
    if (profiles != null) _profiles = profiles;
    if (approved != null) _approved = approved;
    if (id != null) _id = id;
    if (_unsaved || id != null) _saved = true;
    _unsaved = false;
  }
}

/// задача ждет только свою локальную модель, внешняя не запускает загрузку Gemma
Future<void> waitForSummaryModel(
  SummaryModel? local,
  void Function(String stage) onStage, {
  NotesStop? stop,
}) async {
  if (stop?.stopped ?? false) throw const NotesStopped();
  if (local == null || selftestMode || modelManager.isReady(local.package)) return;
  final package = local.package;
  if (modelManager.summaryPackage == package) await modelManager.download(package);
  final ready = Completer<void>();
  void update() {
    if (ready.isCompleted) return;
    final state = modelManager.stateOf(package);
    if (stop?.stopped ?? false) {
      ready.completeError(const NotesStopped());
    } else if (state.status == PackageStatus.ready) {
      ready.complete();
    } else if (state.status == PackageStatus.failed ||
        state.status == PackageStatus.missing || modelManager.error != null) {
      ready.completeError(StateError(modelManager.error ?? state.error ??
          'Модель ${local.name} недоступна. Выберите модель и пересоздайте заметки.'));
    } else {
      final percent = (state.received * 100 / package.size).floor();
      onStage('Жду загрузку модели для заметок… $percent%');
    }
  }

  modelManager.addListener(update);
  stop?.onStop = update;
  try {
    update();
    await ready.future;
  } finally {
    stop?.onStop = null;
    modelManager.removeListener(update);
  }
}

class UnsavedModelWarning extends StatelessWidget {
  const UnsavedModelWarning({super.key});

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(top: Gap.small),
    child: Callout(
      kind: CalloutKind.warning,
      text: 'Не удалось сохранить выбор в settings.json. Сейчас выбрана локальная модель. '
          'После перезапуска может снова включиться внешний сервер',
      action: PushButton(
        controlSize: ControlSize.regular,
        onPressed: () => summaryModelChoice.select(summaryModelChoice.chosen),
        child: const Text('Повторить сохранение'),
      ),
    ),
  );
}

/// Лист «Модель для заметок»: список моделей, скачивание, выбор и удаление.
/// Вкладка «Модели» в настройках: локальные модели для заметок и внешние профили.
class SummaryModelsPanel extends StatelessWidget {
  const SummaryModelsPanel({super.key});

  @override
  Widget build(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    return ListenableBuilder(
      listenable: Listenable.merge([modelManager, summaryModelChoice]),
      builder: (context, _) {
        final divider = MacosTheme.of(context).dividerColor;
        final note = typography.callout.copyWith(color: secondaryLabel(context));
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (summaryModelChoice.unsaved) ...[const UnsavedModelWarning(), const SizedBox(height: Gap.small)],
            if (modelManager.error case final error?) ...[
              Callout(text: error, kind: CalloutKind.warning),
              const SizedBox(height: Gap.small),
            ],
            // Модели для заметок — строками одной группы, как в Системных настройках.
            const SectionHeader('Заметки и чат'),
            GroupBox(
              padding: const EdgeInsets.symmetric(horizontal: Gap.small),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (i, model) in summaryModels.indexed) ...[
                    if (i > 0) Container(height: 1, color: divider),
                    _ModelRow(model),
                  ],
                ],
              ),
            ),
            const SizedBox(height: Gap.tiny + 2),
            Text(
              'Заметки, названия и ответы в чате пишет модель с галочкой. Остальные можно скачать заранее — '
              'переключение не меняет готовые заметки, начатые допишутся прежней моделью.',
              style: note,
            ),
            const SizedBox(height: Gap.group),
            const ExternalModels(),
            const SizedBox(height: Gap.group),
            const SectionHeader('Распознавание · всегда на этом Mac'),
            GroupBox(
              padding: const EdgeInsets.symmetric(horizontal: Gap.small, vertical: Gap.tiny),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (i, p) in basePackages.indexed) ...[
                    if (i > 0) Container(height: 1, color: divider),
                    PackageRow(package: p, state: modelManager.stateOf(p), speed: modelManager.speed),
                  ],
                ],
              ),
            ),
          ],
        );
      },
    );
  }
}

class _ModelRow extends StatelessWidget {
  const _ModelRow(this.model);

  final SummaryModel model;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final typography = theme.typography;
    final state = modelManager.stateOf(model.package);
    final ready = state.status == PackageStatus.ready;
    final inUse = summaryModelChoice.external == null && summaryModelChoice.effective.id == model.id;
    final loading =
        state.status == PackageStatus.downloading ||
        state.status == PackageStatus.queued;

    final Widget action = switch (state.status) {
      PackageStatus.ready when inUse => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          MacosIcon(
            CupertinoIcons.checkmark_alt,
            size: 15,
            color: MacosColors.systemGreenColor.resolveFrom(context),
          ),
          const SizedBox(width: Gap.tiny),
          Text(
            'Используется',
            style: typography.body.copyWith(color: secondaryLabel(context)),
          ),
        ],
      ),
      PackageStatus.ready => PushButton(
        controlSize: ControlSize.regular,
        secondary: true,
        onPressed: () => summaryModelChoice.select(model),
        child: const Text('Выбрать'),
      ),
      PackageStatus.checking => Text(
        'Проверяю…',
        style: typography.body.copyWith(color: secondaryLabel(context)),
      ),
      PackageStatus.downloading || PackageStatus.queued => PushButton(
        controlSize: ControlSize.regular,
        secondary: true,
        onPressed: () => summaryModelChoice.delete(model),
        child: const Text('Отменить'),
      ),
      PackageStatus.missing || PackageStatus.failed => PushButton(
        controlSize: ControlSize.regular,
        secondary: true,
        onPressed: () => summaryModelChoice.download(model),
        child: Text(state.received > 0 ? 'Докачать' : 'Скачать · ${formatBytes(model.package.size)}'),
      ),
    };

    // Удалить можно любую скачанную (или начатую), кроме той, которой пишутся заметки.
    final canDelete =
        !loading && !(inUse && ready) && (ready || state.received > 0);
    final showProgress =
        loading ||
        state.status == PackageStatus.failed ||
        (!ready && state.received > 0);
    // Красная корзина в правом нижнем углу карточки (как удаление в списках macOS).
    final Widget? trash = canDelete
        ? MacosTooltip(
            message: 'Удалить модель',
            child: MacosIconButton(
              semanticLabel: 'Удалить модель',
              icon: MacosIcon(
                CupertinoIcons.trash,
                size: 16,
                color: MacosColors.systemRedColor.resolveFrom(context),
              ),
              boxConstraints: const BoxConstraints(minWidth: 24, minHeight: 24),
              padding: const EdgeInsets.all(4),
              onPressed: () => summaryModelChoice.delete(model),
            ),
          )
        : null;

    // Строка группы «Заметки и чат»: выбранная — с галочкой «Используется».
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Gap.related + 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          IntrinsicHeight(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      ModelTitleLine(
                        title: model.name,
                        size: model.package.size,
                      ),
                      if (summaryModelChoice.recommended?.id == model.id) ...[
                        const SizedBox(height: Gap.line),
                        const RecommendedBadge(),
                      ],
                      const SizedBox(height: Gap.line),
                      Text(
                        model.note,
                        style: typography.callout.copyWith(
                          color: secondaryLabel(context),
                        ),
                      ),
                      ModelLicenseLine(
                        description: model.package.description,
                        ready: ready,
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: Gap.small),
                // Действие сверху, корзина — внизу справа (если ниже нет полосы загрузки).
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [action, if (trash != null && !showProgress) trash],
                ),
              ],
            ),
          ),
          // Загрузка — как на экране первого запуска: полоса и статус во всю ширину.
          if (showProgress) ...[
            const SizedBox(height: Gap.related),
            ProgressBar(
              value: (state.received * 100 / model.package.size)
                  .clamp(0, 100)
                  .toDouble(),
              height: 4,
            ),
            const SizedBox(height: Gap.tiny),
            Row(
              children: [
                Expanded(
                  child: Text(
                    modelStatusText(model.package, state, modelManager.speed),
                    style: typography.callout.copyWith(
                      color: state.status == PackageStatus.failed
                          ? MacosColors.systemRedColor.resolveFrom(context)
                          : secondaryLabel(context),
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                ?trash,
              ],
            ),
          ],
        ],
      ),
    );
  }
}
