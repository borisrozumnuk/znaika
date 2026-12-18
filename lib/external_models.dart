import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:macos_ui/macos_ui.dart';

import 'app_globals.dart';
import 'external_profile.dart';
import 'llm_provider.dart';
import 'summarizer.dart' show NotesStop, NotesStopped;
import 'ui.dart';

class ExternalModels extends StatelessWidget {
  const ExternalModels({super.key});

  void _edit(BuildContext context, [ExternalProfile? profile]) {
    showMacosSheet<void>(context: context, builder: (_) => _ProfileForm(profile));
  }

  Future<void> _select(BuildContext context, ExternalProfile profile) async {
    if (!summaryModelChoice.hasConsent(profile) && !await _confirm(context, profile)) return;
    if (!context.mounted) return;
    if (!summaryModelChoice.selectExternal(profile, consent: true)) {
      _writeError(context);
    }
  }

  void _writeError(BuildContext context) {
    showMacosAlertDialog<void>(
      context: context,
      builder: (context) => MacosAlertDialog(
        appIcon: const MacosIcon(CupertinoIcons.exclamationmark_triangle, size: 48),
        title: const Text('Изменения не сохранены'),
        message: const Text('Проверьте доступ к settings.json'),
        primaryButton: PushButton(
          controlSize: ControlSize.large,
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Закрыть'),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) =>
      ListenableBuilder(listenable: summaryModelChoice, builder: (context, _) => _list(context));

  Widget _list(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(
          'Внешние модели',
          trailing: PushButton(
            controlSize: ControlSize.regular,
            secondary: true,
            onPressed: () => _edit(context),
            child: const Text('Добавить модель'),
          ),
        ),
        for (final profile in summaryModelChoice.profiles)
          Padding(
            padding: const EdgeInsets.only(top: Gap.related),
            child: GroupBox(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(profile.name, style: typography.headline),
                  Text(profile.model, style: typography.callout.copyWith(color: secondaryLabel(context))),
                  const SizedBox(height: Gap.related),
                  Wrap(
                    spacing: Gap.related,
                    runSpacing: Gap.related,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      if (summaryModelChoice.external?.id == profile.id)
                        Text(
                          'Используется',
                          style: typography.body.copyWith(color: MacosTheme.of(context).primaryColor),
                        )
                      else
                        PushButton(
                          controlSize: ControlSize.regular,
                          onPressed: () => _select(context, profile),
                          child: const Text('Выбрать'),
                        ),
                      PushButton(
                        controlSize: ControlSize.regular,
                        secondary: true,
                        onPressed: () => _edit(context, profile),
                        child: const Text('Изменить'),
                      ),
                      PushButton(
                        controlSize: ControlSize.regular,
                        secondary: true,
                        onPressed: summaryModelChoice.external?.id == profile.id
                            ? null
                            : () {
                                if (!summaryModelChoice.deleteProfile(profile)) _writeError(context);
                              },
                        child: const Text('Удалить'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

Future<bool> _confirm(BuildContext context, ExternalProfile profile, {bool check = false}) async {
  final allowed = await showMacosSheet<bool>(
    context: context,
    barrierDismissible: true,
    builder: (context) => _ModelSheet(
      title: check ? 'Проверить подключение по HTTP?' : 'Разрешить автоматическую отправку текста?',
      action: check ? 'Отправить' : 'Разрешить',
      onPressed: () => Navigator.of(context).pop(true),
      children: [
        Text(profile.name, style: MacosTheme.of(context).typography.headline),
        Text(profile.endpoint),
        const SizedBox(height: Gap.small),
        if (check)
          const Text('Для проверки сервер получит сообщение "Reply with OK" без материалов встреч')
        else ...[
          const Text(
            'После встречи сервер получит расшифровку с именами и таймкодами. '
            'Если она не поместится в контекст модели, сервер получит ее повторно по частям. '
            'Для заголовка ему отправятся готовые заметки. '
            'При пересоздании заметок расшифровка отправится снова',
          ),
          const SizedBox(height: Gap.related),
          const Text(
            'В чате сервер может получить вопрос, историю диалога и материалы нескольких встреч. '
            'Аудио остается на Mac',
          ),
        ],
        if (profile.insecure) ...[
          const SizedBox(height: Gap.small),
          const Callout(text: 'По HTTP текст и API-ключ передаются без шифрования', kind: CalloutKind.warning),
        ],
      ],
    ),
  );
  return allowed == true;
}

class _ProfileForm extends StatefulWidget {
  const _ProfileForm(this.profile);

  final ExternalProfile? profile;

  @override
  State<_ProfileForm> createState() => _ProfileFormState();
}

class _ProfileFormState extends State<_ProfileForm> {
  late final _name = TextEditingController(text: widget.profile?.name);
  late final _url = TextEditingController(text: widget.profile?.url);
  late final _key = TextEditingController(text: widget.profile?.apiKey);
  late final _model = TextEditingController(text: widget.profile?.model);
  bool _hidden = true;
  String? _error;
  String? _result;
  NotesStop? _request;

  @override
  void dispose() {
    _request?.stop();
    for (final controller in [_name, _url, _key, _model]) {
      controller.dispose();
    }
    super.dispose();
  }

  ExternalProfile get _profile => ExternalProfile(
    id: widget.profile?.id ?? '',
    name: _name.text.trim(),
    url: _url.text.trim(),
    apiKey: _key.text.trim(),
    model: _model.text.trim(),
  );

  void _invalidate(String _) {
    if (_request == null && _result == null && _error == null) return;
    _request?.stop();
    setState(() {
      _request = null;
      _result = null;
      _error = null;
    });
  }

  Future<void> _check() async {
    final profile = _profile;
    if (!ExternalProfile.validUrl(profile.url) || profile.model.isEmpty) {
      setState(() => _error = 'Укажите базовый URL и идентификатор модели');
      return;
    }
    final request = NotesStop();
    setState(() {
      _request = request;
      _error = null;
      _result = null;
    });
    if (profile.insecure && !await _confirm(context, profile, check: true)) {
      if (mounted && _request == request) setState(() => _request = null);
      return;
    }
    if (request.stopped) return;
    String? error;
    try {
      await OpenAiCompatibleProvider.fromProfile(profile).check(stop: request);
    } on LlmException catch (e) {
      error = e.toString();
    } on NotesStopped {
      return;
    }
    if (!mounted || _request != request) return;
    setState(() {
      _request = null;
      _result = error ?? 'Модель ответила';
    });
  }

  Future<void> _save() async {
    final profile = _profile;
    if (!profile.valid) {
      setState(() => _error = 'Укажите название, базовый URL с http:// или https:// и идентификатор модели');
      return;
    }
    final changed = summaryModelChoice.external?.id == profile.id && !summaryModelChoice.hasConsent(profile);
    if (changed && !await _confirm(context, profile)) return;
    if (!mounted) return;
    try {
      summaryModelChoice.saveProfile(profile, consent: changed);
      Navigator.of(context).pop();
    } on FileSystemException {
      setState(() => _error = 'Не удалось записать settings.json');
    }
  }

  @override
  Widget build(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    return _ModelSheet(
      title: widget.profile == null ? 'Новая внешняя модель' : 'Изменить внешнюю модель',
      action: 'Сохранить',
      onPressed: _save,
      children: [
        const Text('Название'),
        MacosTextField(
          controller: _name,
          autofocus: true,
          onChanged: (_) {
            if (_error != null) setState(() => _error = null);
          },
        ),
        const SizedBox(height: Gap.related),
        const Text('Базовый URL API'),
        MacosTextField(
          controller: _url,
          onChanged: _invalidate,
          autocorrect: false,
          placeholder: 'https://api.z.ai/api/paas/v4',
          placeholderStyle: placeholderStyle(context),
        ),
        Text(
          'Путь /chat/completions добавляется автоматически',
          style: typography.callout.copyWith(color: secondaryLabel(context)),
        ),
        const SizedBox(height: Gap.related),
        const Text('API-ключ'),
        Row(
          children: [
            Expanded(
              child: MacosTextField(
                controller: _key,
                onChanged: _invalidate,
                autocorrect: false,
                obscureText: _hidden,
                placeholder: 'Необязательно',
                placeholderStyle: placeholderStyle(context),
              ),
            ),
            const SizedBox(width: Gap.related),
            PushButton(
              controlSize: ControlSize.regular,
              secondary: true,
              onPressed: () => setState(() => _hidden = !_hidden),
              child: Text(_hidden ? 'Показать' : 'Скрыть'),
            ),
          ],
        ),
        Text(
          'Ключ хранится в settings.json открытым текстом',
          style: typography.callout.copyWith(color: secondaryLabel(context)),
        ),
        const SizedBox(height: Gap.related),
        const Text('Модель'),
        MacosTextField(
          controller: _model,
          onChanged: _invalidate,
          autocorrect: false,
          placeholder: 'Идентификатор модели',
          placeholderStyle: placeholderStyle(context),
        ),
        const SizedBox(height: Gap.small),
        Row(
          children: [
            PushButton(
              controlSize: ControlSize.regular,
              secondary: true,
              onPressed: _request == null ? _check : null,
              child: const Text('Проверить'),
            ),
            const SizedBox(width: Gap.related),
            Expanded(
              child: Text(
                _request != null ? 'Проверяю подключение...' : _result ?? 'Проверка не отправляет материалы встреч',
              ),
            ),
          ],
        ),
        if (_error case final error?) ...[
          const SizedBox(height: Gap.small),
          Callout(text: error, kind: CalloutKind.error),
        ],
      ],
    );
  }
}

class _ModelSheet extends StatelessWidget {
  const _ModelSheet({required this.title, required this.action, required this.onPressed, required this.children});

  final String title;
  final String action;
  final VoidCallback onPressed;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): () => Navigator.of(context).pop()},
      child: Center(
        child: MacosSheet(
          insetPadding: const EdgeInsets.all(Gap.group),
          child: SizedBox(
            width: 500,
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(Gap.group),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(title, style: MacosTheme.of(context).typography.title2),
                  const SizedBox(height: Gap.small),
                  ...children,
                  const SizedBox(height: Gap.group),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      PushButton(
                        controlSize: ControlSize.large,
                        secondary: true,
                        onPressed: () => Navigator.of(context).pop(),
                        child: const Text('Отмена'),
                      ),
                      const SizedBox(width: Gap.related),
                      PushButton(controlSize: ControlSize.large, onPressed: onPressed, child: Text(action)),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
