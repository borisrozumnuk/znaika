import 'package:flutter/cupertino.dart';
import 'package:macos_ui/macos_ui.dart';

import 'app_globals.dart';
import 'external_models.dart';
import 'model_cards.dart';
import 'model_manager.dart';
import 'model_manifest.dart';
import 'summary_models.dart';
import 'ui.dart';

/// Экран первого запуска в два шага: выбор модели для заметок и чата (своя Gemma или
/// внешняя модель), затем загрузка. Начать работу можно, как только скачано распознавание
/// речи — модель для заметок докачается в фоне.
class SetupPage extends StatefulWidget {
  const SetupPage({super.key, required this.models, required this.onContinue});

  final ModelManager models;

  /// Перейти к приложению (доступно, когда готовы модели расшифровки).
  final VoidCallback onContinue;

  @override
  State<SetupPage> createState() => _SetupPageState();
}

class _SetupPageState extends State<SetupPage> {
  /// Второй шаг — загрузка. Загрузка уже шла (перезапуск посреди неё) — сразу он.
  late bool _downloadStep = widget.models.shouldResume || widget.models.downloading;

  /// Выбрана «Внешняя модель»: под строкой — профили внешних моделей.
  late bool _external = summaryModelChoice.external != null;

  void _download() {
    widget.models.start();
    setState(() => _downloadStep = true);
  }

  @override
  Widget build(BuildContext context) {
    return MacosWindow(
      child: MacosScaffold(
        children: [
          ContentArea(
            builder: (context, scrollController) => ListenableBuilder(
              listenable: Listenable.merge([widget.models, summaryModelChoice]),
              builder: (context, _) => Column(
                children: [
                  // Прокручивается всё окно, а не узкая колонка посередине; полосы прокрутки нет.
                  Expanded(
                    child: ScrollConfiguration(
                      behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
                      child: SingleChildScrollView(
                        controller: scrollController,
                        child: _centered(
                          Padding(
                            // Сверху — ещё высота заголовка окна с его кнопками.
                            padding: const EdgeInsets.fromLTRB(Gap.group, Gap.group + 28, Gap.group, Gap.group),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                ..._intro(context),
                                ...(_downloadStep ? _downloadContent(context) : _chooseContent(context)),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                  // Кнопки — внизу окна, на ширине колонки.
                  _centered(
                    Padding(
                      padding: const EdgeInsets.fromLTRB(Gap.group, Gap.small, Gap.group, Gap.group),
                      child: _downloadStep ? _downloadButtons() : _chooseButtons(),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  static Widget _centered(Widget child) => Center(
        child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 580), child: child),
      );

  List<Widget> _intro(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    return [
      // Волна в цветах иконки приложения: бирюзовый → фиолетовый слева направо.
      ShaderMask(
        blendMode: BlendMode.srcIn,
        shaderCallback: (bounds) => const LinearGradient(
          colors: [Color(0xFF40D9F2), Color(0xFFB366F2)],
        ).createShader(bounds),
        // Цвет иконки непрозрачный: srcIn берёт её прозрачность, а по умолчанию она полупрозрачная.
        child: const MacosIcon(CupertinoIcons.waveform, size: 44, color: Color(0xFFFFFFFF)),
      ),
      const SizedBox(height: Gap.small),
      Text('Знакомьтесь, Znaika', textAlign: TextAlign.center, style: typography.title1),
      const SizedBox(height: Gap.related),
      Text(
        'Записывает встречи, пишет заметки и отвечает на вопросы по ним.\n'
        'Запись и расшифровка остаются на этом Mac.',
        textAlign: TextAlign.center,
        style: typography.body.copyWith(color: secondaryLabel(context)),
      ),
      const SizedBox(height: Gap.group + Gap.small),
    ];
  }

  /// Шаг 1: Gemma 4 E4B, Gemma 4 E2B или внешняя модель — кружком в строке.
  List<Widget> _chooseContent(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    final base = basePackages.fold(0, (sum, p) => sum + p.size);
    return [
      const SectionHeader('Модель для заметок и чата'),
      GroupBox(
        padding: const EdgeInsets.all(Gap.tiny),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final m in summaryModels)
              _ModelRow(
                model: m,
                models: widget.models,
                selected: !_external && m.id == summaryModelChoice.chosen.id,
                onTap: () {
                  setState(() => _external = false);
                  summaryModelChoice.select(m, restart: true);
                },
              ),
            _ExternalRow(selected: _external, onTap: () => setState(() => _external = true)),
          ],
        ),
      ),
      if (_external) ...[
        const SizedBox(height: Gap.small),
        const ExternalModels(),
      ],
      const SizedBox(height: Gap.related),
      Text(
        'Распознавание речи и голосов (${formatBytes(base)}) скачивается в любом случае. '
        'Модель можно сменить позже в настройках.',
        style: typography.callout.copyWith(color: secondaryLabel(context)),
      ),
      if (summaryModelChoice.unsaved) ...[
        const SizedBox(height: Gap.small),
        const UnsavedModelWarning(),
      ],
    ];
  }

  Widget _chooseButtons() {
    final models = widget.models;
    final checking = models.requiredPackages.any((p) => models.stateOf(p).status == PackageStatus.checking);
    // Внешнюю модель сначала выбирают в списке профилей — тогда скачивается только распознавание.
    final ready = !_external || summaryModelChoice.external != null;
    // С внешней моделью качается только распознавание, даже пока профиль ещё не выбран.
    final packages = _external ? basePackages : models.requiredPackages;
    final left = packages.fold(0, (sum, p) => sum + p.size - models.stateOf(p).received);
    return Row(
      mainAxisAlignment: MainAxisAlignment.end,
      children: [
        if (checking) const Expanded(child: ActivityRow('Проверяю уже скачанное…')),
        PushButton(
          controlSize: ControlSize.large,
          onPressed: checking || !ready ? null : (models.allReady ? widget.onContinue : _download),
          child: Text(models.allReady ? 'Начать работу' : 'Скачать · ${formatBytes(left)}'),
        ),
      ],
    );
  }

  /// Шаг 2: ход загрузки распознавания и модели для заметок.
  List<Widget> _downloadContent(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    final models = widget.models;
    final external = summaryModelChoice.external;
    final summary = models.summaryPackage;
    return [
      const SectionHeader('Загрузка'),
      GroupBox(
        padding: const EdgeInsets.symmetric(horizontal: Gap.small, vertical: Gap.tiny),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _DownloadRow(
              title: 'Распознавание речи и голосов',
              detail: 'GigaAM v3, 3D-Speaker, Silero VAD',
              packages: basePackages,
              models: models,
            ),
            Container(height: 1, color: MacosTheme.of(context).dividerColor),
            if (external != null)
              _DownloadRow(
                title: '${external.name} — заметки и чат',
                detail: '${Uri.parse(external.url).host} · ${external.model}',
                packages: const [],
                models: models,
                doneLabel: 'Подключена',
              )
            else if (summary != null)
              _DownloadRow(
                title: '${summaryModelChoice.effective.name} — заметки и чат',
                packages: [summary],
                models: models,
              ),
          ],
        ),
      ),
      if (models.error != null) ...[
        const SizedBox(height: Gap.small),
        Callout(kind: CalloutKind.error, text: models.error!),
      ],
      const SizedBox(height: Gap.related),
      Text(
        models.allReady
            ? 'Всё готово.'
            : models.transcriptionReady
            ? 'Записывать уже можно. ${summaryModelChoice.effective.name} докачается в фоне и напишет заметки '
                'ко всем встречам, записанным до этого.'
            : 'Записывать можно будет, когда скачается распознавание речи.',
        style: typography.callout.copyWith(color: secondaryLabel(context)),
      ),
    ];
  }

  Widget _downloadButtons() {
    final models = widget.models;
    return Row(
      children: [
        PushButton(
          controlSize: ControlSize.large,
          secondary: true,
          onPressed: () => setState(() => _downloadStep = false),
          child: const Text('Сменить модель'),
        ),
        const Spacer(),
        if (models.downloading)
          PushButton(
            controlSize: ControlSize.large,
            secondary: true,
            onPressed: models.pause,
            child: const Text('Пауза'),
          )
        else if (!models.allReady)
          PushButton(
            controlSize: ControlSize.large,
            secondary: true,
            onPressed: models.start,
            child: const Text('Продолжить загрузку'),
          ),
        const SizedBox(width: Gap.small),
        PushButton(
          controlSize: ControlSize.large,
          secondary: !models.transcriptionReady,
          onPressed: models.transcriptionReady ? widget.onContinue : null,
          child: const Text('Начать работу'),
        ),
      ],
    );
  }
}

/// Строка загрузки: что качается, справа «✓ Готово» или процент, под ней полоска
/// и «1,4 из 3,7 ГБ · около 2 минут». Без пакетов (внешняя модель) — сразу готово.
class _DownloadRow extends StatelessWidget {
  const _DownloadRow({
    required this.title,
    required this.packages,
    required this.models,
    this.detail,
    this.doneLabel = 'Готово',
  });

  final String title;
  final String? detail;
  final List<ModelPackage> packages;
  final ModelManager models;
  final String doneLabel;

  @override
  Widget build(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    final size = packages.fold(0, (sum, p) => sum + p.size);
    final received = packages.fold(0, (sum, p) => sum + models.stateOf(p).received);
    final done = packages.every(models.isReady);
    final failed = packages.map(models.stateOf).where((s) => s.status == PackageStatus.failed).firstOrNull;
    final current = packages.where((p) => !models.isReady(p)).firstOrNull;
    final percent = size == 0 ? 100 : (received * 100 / size).floor().clamp(0, 100);
    final secondary = typography.callout.copyWith(color: secondaryLabel(context));
    final status = switch (current) {
      _ when done => '',
      final p? when failed == null && models.stateOf(p).status == PackageStatus.downloading && models.speed > 0 =>
        '${formatBytes(received)} из ${formatBytes(size)} · осталось ${formatEta((size - received) / models.speed)}',
      _ when failed != null => 'Ошибка: ${failed.error}',
      _ => '${formatBytes(received)} из ${formatBytes(size)}',
    };
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: Gap.related),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(child: Text(title, style: typography.body)),
              if (done)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    MacosIcon(CupertinoIcons.checkmark, size: 12, color: secondaryLabel(context)),
                    const SizedBox(width: Gap.tiny),
                    Text(doneLabel, style: secondary),
                  ],
                )
              else
                Text('$percent %', style: secondary.copyWith(fontFeatures: const [FontFeature.tabularFigures()])),
            ],
          ),
          if (done)
            Text(
              [?detail, if (size > 0) formatBytes(size)].join(' · '),
              style: secondary,
            )
          else ...[
            const SizedBox(height: Gap.tiny),
            ProgressBar(value: percent.toDouble(), height: 4),
            const SizedBox(height: Gap.tiny),
            Text(
              status,
              style: secondary.copyWith(
                color: failed != null ? MacosColors.systemRedColor.resolveFrom(context) : null,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// «Внешняя модель · без загрузки»: OpenAI-совместимый сервер вместо своей Gemma.
class _ExternalRow extends StatelessWidget {
  const _ExternalRow({required this.selected, required this.onTap});

  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final typography = theme.typography;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.all(Gap.small),
          decoration: BoxDecoration(
            color: selected ? theme.primaryColor.withValues(alpha: isDark(context) ? 0.18 : 0.08) : null,
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: MacosRadioButton<bool>(
                  value: true,
                  groupValue: selected ? true : null,
                  semanticLabel: 'Внешняя модель',
                  onChanged: (_) => onTap(),
                ),
              ),
              const SizedBox(width: Gap.related),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(text: 'Внешняя модель', style: typography.body.copyWith(fontWeight: FontWeight.w600)),
                          TextSpan(text: '  без загрузки', style: typography.body.copyWith(color: secondaryLabel(context))),
                        ],
                      ),
                    ),
                    const SizedBox(height: Gap.line),
                    Text(
                      'OpenAI-совместимая: Ollama, LM Studio или облачная. Текст расшифровки уйдёт на неё.',
                      style: typography.callout.copyWith(color: secondaryLabel(context)),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Строка модели для заметок: кружок выбора, название и размер, «★ Рекомендуется»,
/// чем отличается, лицензия и «скачана». Ход загрузки — на втором шаге.
class _ModelRow extends StatefulWidget {
  const _ModelRow({
    required this.model,
    required this.models,
    required this.selected,
    required this.onTap,
  });

  final SummaryModel model;
  final ModelManager models;
  final bool selected;
  final VoidCallback onTap;

  @override
  State<_ModelRow> createState() => _ModelRowState();
}

class _ModelRowState extends State<_ModelRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final typography = theme.typography;
    final model = widget.model;
    final state = widget.models.stateOf(model.package);
    final ready = state.status == PackageStatus.ready;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: Container(
          padding: const EdgeInsets.all(Gap.small),
          decoration: BoxDecoration(
            color: widget.selected
                ? theme.primaryColor.withValues(alpha: isDark(context) ? 0.18 : 0.08)
                : (_hovered ? theme.dividerColor : null),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: MacosRadioButton<String>(
                  value: model.id,
                  groupValue: widget.selected ? model.id : null,
                  semanticLabel: model.name,
                  onChanged: (_) => widget.onTap(),
                ),
              ),
              const SizedBox(width: Gap.related),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: Gap.small,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        ModelTitleLine(title: model.name, size: model.package.size),
                        if (summaryModelChoice.recommended?.id == model.id) const RecommendedBadge(),
                      ],
                    ),
                    const SizedBox(height: Gap.line),
                    Text(
                      model.note,
                      style: typography.callout.copyWith(color: secondaryLabel(context)),
                    ),
                    ModelLicenseLine(description: model.package.description, ready: ready),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

