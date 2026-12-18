import 'dart:io';

import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart' show SelectableText;
import 'package:macos_ui/macos_ui.dart';
import 'package:macos_window_utils/widgets/macos_toolbar_passthrough.dart';

import 'app_globals.dart';
import 'chats.dart';
import 'llm_provider.dart';
import 'log.dart';
import 'meeting_chat.dart';
import 'meeting_model.dart';
import 'meeting_view.dart';
import 'meetings.dart';
import 'platform_files.dart';
import 'summarizer.dart';
import 'ui.dart';
import 'window_shell.dart';

/// Вопрос в чате и ответ на него, пока он пишется.
class _Turn {
  _Turn(this.question, this.model);

  /// Готовый ответ из сохранённого чата. Встреча источника — по имени папки: её могли
  /// удалить, тогда карточка откроет ошибку, а не встречу.
  _Turn.saved(SavedTurn saved)
      : question = saved.question,
        model = saved.model,
        answer = saved.answer,
        sources = [
          for (final s in saved.sources)
            ChatSource(
              Meeting(
                dir: Directory('${meetingStore.recordingsDir.path}/${s.folder}'),
                title: s.title,
                startedAt: s.startedAt,
                durationSeconds: s.durationSeconds,
              ),
              lines: List.filled(s.fragments, ''),
            ),
        ],
        status = null,
        done = true;

  final String question;

  /// Кто отвечает: [chatModelKey].
  final String model;
  String answer = '';
  List<ChatSource> sources = const [];

  /// Что происходит сейчас («Ищу во встречах…»); null — ответ пишется или готов.
  String? status = 'Ищу во встречах…';
  String? error;
  bool done = false;
}

/// Для [SavedTurn.model]: модель на этом Mac — одна запись на все локальные (текст
/// с Mac не уходит), внешняя — профиль, адрес и модель. Ключ API не сохраняется.
String chatModelKey(MeetingModel model) => switch (model.external) {
      null => localChatModel,
      final p => '${p.id}|${p.endpoint}|${p.model}',
    };

/// чат по заметкам и расшифровкам со ссылками на встречи
class ChatPage extends StatefulWidget {
  const ChatPage({
    super.key,
    required this.onOpenMeeting,
    this.onOpenTasks,
    this.unavailable,
    this.chatId,
    this.onChatChanged,
    this.onDraftChanged,
    this.newChatRequests,
  });

  final void Function(Meeting meeting) onOpenMeeting;

  /// «Открыть «Мои задачи»» под ответом о задачах.
  final VoidCallback? onOpenTasks;

  /// Открытый сохранённый чат (ChatStore); null — новый, ещё без ответов.
  final String? chatId;

  /// Чат сменился изнутри: первый ответ сохранил новый чат, «Новый чат», удаление.
  final ValueChanged<String?>? onChatChanged;

  /// Новый чат ещё не сохранён: его первый вопрос (null — вопросов нет) для строки в списке.
  final ValueChanged<String?>? onDraftChanged;

  /// «Новый» в списке чатов, когда новый чат уже выбран, но в нём есть вопрос без ответа.
  final Listenable? newChatRequests;

  /// Чат пока не работает (встреч нет, модель не скачана): вместо пустого чата — это
  /// объяснение. Страница та же, чтобы переписка не терялась, когда чат снова доступен.
  final Widget? unavailable;

  @override
  State<ChatPage> createState() => _ChatPageState();
}

class _ChatPageState extends State<ChatPage> {
  /// Переписка открытого чата; при смене чата — новый список, и ответ, который ещё
  /// пишется для прежнего, видит, что его чат уже не открыт.
  var _turns = <_Turn>[];

  /// Открытый чат в ChatStore; null — ответов ещё нет и файла нет.
  SavedChat? _saved;
  final _input = TextEditingController();
  final _inputFocus = FocusNode();
  ScrollController? _scroll;
  NotesStop? _stop;
  var _chatModel = MeetingModel.current(summaryModelChoice);
  bool _resetBeforeQuestion = false;

  /// Когда задан первый вопрос чата — для строки под заголовком.
  DateTime? _startedAt;

  bool get _answering => _stop != null;

  @override
  void initState() {
    super.initState();
    summaryModelChoice.addListener(_onModelChanged);
    widget.newChatRequests?.addListener(_newChat);
    if (widget.chatId != null) _open(widget.chatId);
  }

  @override
  void didUpdateWidget(ChatPage old) {
    super.didUpdateWidget(old);
    if (old.newChatRequests != widget.newChatRequests) {
      old.newChatRequests?.removeListener(_newChat);
      widget.newChatRequests?.addListener(_newChat);
    }
    // Только выбор снаружи: свой первый ответ уже сохранён в _saved раньше, чем о нём узнал список.
    if (widget.chatId != old.chatId && widget.chatId != _saved?.id) _open(widget.chatId);
  }

  /// Открывает чат [id] (null — новый). Ответ, который ещё пишется, останавливается и
  /// не сохраняется; недописанный вопрос в поле остаётся.
  void _open(String? id) {
    _stop?.stop();
    final saved = chatStore.byId(id);
    setState(() {
      _saved = saved;
      _turns = [for (final t in saved?.turns ?? const <SavedTurn>[]) _Turn.saved(t)];
      _startedAt = saved?.createdAt;
      _resetBeforeQuestion = false;
      _stop = null;
    });
    // После кадра: _open зовётся и из didUpdateWidget, а там список чатов не перестроить.
    if (saved == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _saved == null && _turns.isEmpty) widget.onDraftChanged?.call(null);
      });
    }
    _scrollToEnd(force: true);
  }

  void _onModelChanged() {
    final model = MeetingModel.current(summaryModelChoice);
    if (_chatModel.sameChatProvider(model)) return;
    _chatModel = model;
    // Другая модель — новый чат, прежний остаётся в списке. Текущий вопрос завершает
    // прежняя модель: её ответ можно дочитать до следующего вопроса.
    if (_answering) {
      setState(() => _resetBeforeQuestion = true);
    } else if (_turns.isNotEmpty) {
      _newChat();
    }
  }

  static const _suggestions = [
    'Какие задачи на мне?',
    'Что решили на встречах сегодня?',
    'О чём говорили на этой неделе?',
    'Что решили на последней встрече?',
  ];

  @override
  void dispose() {
    summaryModelChoice.removeListener(_onModelChanged);
    widget.newChatRequests?.removeListener(_newChat);
    _stop?.stop();
    _input.dispose();
    _inputFocus.dispose();
    super.dispose();
  }

  Future<void> _ask(String text) async {
    final question = text.trim();
    if (question.isEmpty || _answering) return;
    final model = MeetingModel.current(summaryModelChoice);
    if (_resetBeforeQuestion) _newChat();
    if (_turns.isEmpty) _startedAt = DateTime.now();
    final key = chatModelKey(model);
    // Внешней модели — только её же прежние ответы: то, что писала модель на этом Mac
    // или другая внешняя, на её сервер не уходит.
    final history = [
      for (final t in _turns)
        if (t.done && t.error == null && (key == localChatModel || t.model == key))
          ChatTurn(t.question, t.answer, t.sources),
    ];
    final turn = _Turn(question, key);
    final stop = NotesStop();
    setState(() {
      _turns.add(turn);
      _stop = stop;
      _input.clear();
    });
    if (_saved == null) widget.onDraftChanged?.call(_turns.first.question);
    _scrollToEnd(force: true);
    try {
      if (!selftestMode && !summaryModelChoice.ready) {
        throw StateError('Модель для заметок ещё скачивается — спросите, когда загрузка закончится.');
      }
      final meetings = await meetingStore.list();
      if (stop.stopped) throw const NotesStopped();
      if (meetings.isEmpty) throw StateError('Записанных встреч пока нет — спрашивать не о чем.');
      final sources = await findChatSources(
        meetingStore,
        question,
        previous: history.isEmpty ? const [] : [for (final s in history.last.sources) s.meeting],
      );
      if (stop.stopped) throw const NotesStopped();
      setState(() {
        turn.sources = sources;
        turn.status = model.local != null && summarizer.busy
            ? 'Gemma пишет заметки — отвечу, как только допишет текущую часть…'
            : '${_foundIn(sources)} · читаю…';
      });
      final prompt = chatPrompt(question, sources, history, DateTime.now());
      final provider = model.provider(
        onStart: () {
          if (!stop.stopped) setState(() => turn.status = '${_foundIn(sources)} · читаю…');
        },
      );
      final answer = await provider.complete(
        prompt,
        system: chatSystemPrompt(userName.name),
        task: LlmTask.chat,
        stop: stop,
        onText: (text) {
          if (stop.stopped) return;
          setState(() {
            turn.status = '${_foundIn(sources)} · пишу ответ';
            turn.answer = text;
          });
          _scrollToEnd();
        },
      );
      if (stop.stopped) throw const NotesStopped();
      turn.answer = answer.trim();
    } on NotesStopped {
      if (turn.answer.isEmpty) turn.error = 'Остановлено.';
    } catch (e) {
      logLine('Чат: не удалось ответить: $e');
      turn.error = e is StateError ? e.message : 'Не удалось ответить: $e';
    } finally {
      // Чат за это время сменили — ответ остановлен и не нужен.
      if (mounted && _turns.contains(turn)) {
        setState(() {
          turn.status = null;
          turn.done = true;
          _stop = null;
        });
        _inputFocus.requestFocus();
        if (turn.error == null && turn.answer.isNotEmpty) await _save(turn);
      }
    }
  }

  /// Дописывает ответ в файл чата; первый ответ создаёт чат.
  Future<void> _save(_Turn turn) async {
    final created = _saved == null;
    final chat = _saved ??= chatStore.create(_startedAt ?? DateTime.now());
    chat.turns.add(SavedTurn(
      question: turn.question,
      answer: turn.answer,
      model: turn.model,
      sources: [
        for (final s in turn.sources)
          SavedSource(
            folder: s.meeting.dir.path.split('/').lastWhere((p) => p.isNotEmpty),
            title: s.meeting.title,
            startedAt: s.meeting.startedAt,
            durationSeconds: s.meeting.durationSeconds,
            fragments: s.lines.length,
          ),
      ],
    ));
    chat.updatedAt = DateTime.now();
    try {
      await chatStore.save(chat);
    } catch (e) {
      logLine('Чат: не удалось сохранить: $e');
      if (mounted) setState(() => turn.error = 'Ответ не сохранился: $e');
      return;
    }
    if (created && mounted && _saved == chat) widget.onChatChanged?.call(chat.id);
  }

  void _newChat() {
    _open(null);
    widget.onChatChanged?.call(null);
    _inputFocus.requestFocus();
  }

  Future<void> _confirmDelete() async {
    final chat = _saved;
    if (chat == null) return _newChat();
    if (await confirmDeleteChat(context, chat) && mounted) _newChat();
  }

  /// Вниз к новому тексту — если пользователь и так внизу (или задал вопрос).
  void _scrollToEnd({bool force = false}) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final scroll = _scroll;
      if (scroll == null || !scroll.hasClients) return;
      if (force || scroll.position.extentAfter < 200) {
        scroll.animateTo(
          scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      }
    });
  }

  /// Под заголовком: «Сегодня, 12:05 · 2 вопроса · Gemma 4 E4B на этом Mac».
  String _meta() {
    final external = summaryModelChoice.external;
    return [
      if (_startedAt case final at?) formatMeetingTime(at),
      plural(_turns.length, 'вопрос', 'вопроса', 'вопросов'),
      external == null ? '${summaryModelChoice.name} на этом Mac' : 'внешняя модель «${external.name}»',
    ].join(' · ');
  }

  @override
  Widget build(BuildContext context) {
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () => _stop?.stop(),
      },
      child: MacosScaffold(
        toolBar: pageToolBar(
          // Заголовок чата — первый вопрос; до вопроса заголовка нет: раздел и так выбран.
          title: _turns.isEmpty ? '' : _turns.first.question,
          subtitle: _turns.isEmpty ? null : _meta(),
          divider: _turns.isNotEmpty,
          titleWidth: 440,
          actions: [
            if (_turns.isNotEmpty)
              CustomToolbarItem(
                inToolbarBuilder: (context) => MacosToolbarPassthrough(
                  child: MeetingMenuButton(
                    tooltip: 'Действия с чатом',
                    entries: [
                      MeetingMenuEntry('Новый чат', _newChat),
                      null,
                      MeetingMenuEntry('Удалить чат…', _saved == null || _answering ? null : _confirmDelete),
                    ],
                  ),
                ),
                inOverflowedBuilder: (context) => ToolbarOverflowMenuItem(label: 'Новый чат', onPressed: _newChat),
              ),
          ],
        ),
        children: [
          ContentArea(
            builder: (context, scrollController) {
              _scroll = scrollController;
              // Сохранённый чат читается и тогда, когда спросить нельзя: вопрос объяснит почему.
              if (widget.unavailable case final unavailable? when _turns.isEmpty) return unavailable;
              return Column(
                children: [
                  Expanded(
                    child: _turns.isEmpty
                        ? _EmptyChat(suggestions: _suggestions, onPick: _ask)
                        : PageContent(
                            controller: scrollController,
                            children: [
                              for (final (i, turn) in _turns.indexed) ...[
                                if (i > 0) const SizedBox(height: Gap.group),
                                _QuestionBubble(turn.question),
                                const SizedBox(height: Gap.small),
                                _Answer(turn: turn, onOpenMeeting: widget.onOpenMeeting, onOpenTasks: widget.onOpenTasks),
                              ],
                            ],
                          ),
                  ),
                  _Composer(
                    controller: _input,
                    focusNode: _inputFocus,
                    answering: _answering,
                    onSend: () => _ask(_input.text),
                    onStop: () => _stop?.stop(),
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

/// Строка чата в списке: «2 вопроса · сегодня, 12:05» — когда задан последний вопрос.
String chatListLine(SavedChat chat, {DateTime? now}) {
  final when = formatMeetingTime(chat.updatedAt, now: now);
  // После точки — со строчной: «сегодня», «вчера»; дата начинается с числа.
  return '${plural(chat.turns.length, 'вопрос', 'вопроса', 'вопросов')} · ${when[0].toLowerCase()}${when.substring(1)}';
}

/// «Нашлось в 1 встрече: «Планирование релиза 2.4»», «Нашлось в 3 встречах».
String _foundIn(List<ChatSource> sources) {
  final n = sources.length;
  if (n == 1) return 'Нашлось в 1 встрече: «${sources.single.meeting.title}»';
  return 'Нашлось в $n ${n % 10 == 1 && n % 100 != 11 ? 'встрече' : 'встречах'}';
}

class _EmptyChat extends StatelessWidget {
  const _EmptyChat({required this.suggestions, required this.onPick});

  final List<String> suggestions;
  final void Function(String question) onPick;

  @override
  Widget build(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    final external = summaryModelChoice.external;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(Gap.group),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 520),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              MacosIcon(CupertinoIcons.chat_bubble_2, size: 32, color: tertiaryLabel(context)),
              const SizedBox(height: Gap.small),
              Text(
                'Спросите о своих встречах',
                style: typography.title3.copyWith(fontWeight: FontWeight.w600),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: Gap.line),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 440),
                child: Text(
                  external == null
                      ? '${summaryModelChoice.name} ответит по заметкам и расшифровкам и покажет, '
                            'на каких встречах это было. Всё работает на этом Mac.'
                      : 'Ответ напишет внешняя модель «${external.name}»: вопрос, история чата и фрагменты '
                            'найденных встреч уйдут на её сервер. Звук остаётся на Mac.',
                  textAlign: TextAlign.center,
                  style: typography.body.copyWith(color: secondaryLabel(context)),
                ),
              ),
              const SizedBox(height: Gap.group),
              // Подсказки — сеткой в две колонки.
              LayoutBuilder(
                builder: (context, constraints) {
                  final width = constraints.maxWidth >= 400 ? (constraints.maxWidth - Gap.related) / 2 : constraints.maxWidth;
                  return Wrap(
                    spacing: Gap.related,
                    runSpacing: Gap.related,
                    children: [
                      for (final s in suggestions)
                        SizedBox(
                          width: width,
                          child: PushButton(
                            controlSize: ControlSize.large,
                            secondary: true,
                            onPressed: () => onPick(s),
                            child: Text(s, maxLines: 1, overflow: TextOverflow.ellipsis),
                          ),
                        ),
                    ],
                  );
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Вопрос пользователя — справа, в пузыре цвета акцента, как в «Сообщениях».
class _QuestionBubble extends StatelessWidget {
  const _QuestionBubble(this.text);

  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    return Align(
      alignment: Alignment.centerRight,
      child: LayoutBuilder(
        builder: (context, constraints) => ConstrainedBox(
          constraints: BoxConstraints(maxWidth: constraints.maxWidth * 0.7),
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: Gap.small, vertical: Gap.related),
            decoration: BoxDecoration(
              color: theme.primaryColor,
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(14),
                topRight: Radius.circular(14),
                bottomLeft: Radius.circular(14),
                bottomRight: Radius.circular(4),
              ),
            ),
            child: SelectableText(
              text,
              style: theme.typography.body.copyWith(color: MacosColors.white),
            ),
          ),
        ),
      ),
    );
  }
}

/// Ответ: ход работы, текст по мере генерации и карточки встреч-источников.
class _Answer extends StatelessWidget {
  const _Answer({required this.turn, required this.onOpenMeeting, this.onOpenTasks});

  final _Turn turn;
  final void Function(Meeting meeting) onOpenMeeting;

  /// «Открыть «Мои задачи»» под ответом на вопрос о задачах; null — ссылки нет.
  final VoidCallback? onOpenTasks;

  static final _aboutTasks = RegExp(r'задач', caseSensitive: false);

  @override
  Widget build(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 680),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (turn.status case final status?) ...[
            ActivityRow(status),
            if (turn.answer.isNotEmpty) const SizedBox(height: Gap.tiny),
          ],
          // Номера встреч в тексте — плашки с названием: щелчок открывает встречу.
          if (turn.answer.isNotEmpty)
            SummaryMarkdown(
              turn.answer,
              sources: [for (final s in turn.sources) s.meeting.title],
              onSource: (n) => onOpenMeeting(turn.sources[n - 1].meeting),
            ),
          if (turn.error case final error?)
            Text(error, style: typography.body.copyWith(color: secondaryLabel(context))),
          // Под ответом — встречи, на которые он ссылается, по порядку номеров в тексте.
          if (turn.done && turn.error == null)
            if (citedSources(turn.answer, turn.sources.length) case final cited when cited.isNotEmpty) ...[
              const SizedBox(height: Gap.small),
              Wrap(
                spacing: Gap.related,
                runSpacing: Gap.related,
                children: [
                  for (final n in cited..sort())
                    ChatSourceCard(
                      source: turn.sources[n - 1],
                      onTap: () => onOpenMeeting(turn.sources[n - 1].meeting),
                    ),
                ],
              ),
            ],
          if (turn.done && turn.error == null && onOpenTasks != null && _aboutTasks.hasMatch(turn.question)) ...[
            const SizedBox(height: Gap.small),
            Align(alignment: Alignment.centerLeft, child: LinkButton('Открыть «Мои задачи»', onPressed: onOpenTasks!)),
          ],
        ],
      ),
    );
  }
}

/// Карточка встречи-источника под ответом: название, когда была
/// и сколько фрагментов расшифровки прочитано. Щелчок открывает встречу.
class ChatSourceCard extends StatefulWidget {
  const ChatSourceCard({super.key, required this.source, required this.onTap});

  final ChatSource source;
  final VoidCallback onTap;

  @override
  State<ChatSourceCard> createState() => _ChatSourceCardState();
}

class _ChatSourceCardState extends State<ChatSourceCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final typography = theme.typography;
    final meeting = widget.source.meeting;
    final fragments = widget.source.lines.length;
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        child: Container(
          constraints: const BoxConstraints(minWidth: 200, maxWidth: 320),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: Gap.line),
          decoration: BoxDecoration(
            color: isDark(context) ? const Color(0x0DFFFFFF) : const Color(0x08000000),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: _hovered ? theme.primaryColor : theme.dividerColor),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                meeting.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: typography.callout.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(height: 2),
              Text(
                [
                  formatMeetingTime(meeting.startedAt),
                  if (fragments > 0) plural(fragments, 'фрагмент', 'фрагмента', 'фрагментов'),
                ].join(' · '),
                style: typography.callout.copyWith(color: secondaryLabel(context)),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Поле вопроса внизу: отправка по Return, во время ответа на месте стрелки — «стоп» (Esc).
class _Composer extends StatelessWidget {
  const _Composer({
    required this.controller,
    required this.focusNode,
    required this.answering,
    required this.onSend,
    required this.onStop,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final bool answering;
  final VoidCallback onSend;
  final VoidCallback onStop;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final typography = theme.typography;
    final external = summaryModelChoice.external;
    final host = external == null ? null : Uri.tryParse(external.url)?.authority;
    return Padding(
      padding: const EdgeInsets.fromLTRB(Gap.group, Gap.small, Gap.group, Gap.group),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            padding: const EdgeInsets.fromLTRB(4, 4, 6, 4),
            decoration: BoxDecoration(
              color: isDark(context) ? const Color(0x14FFFFFF) : MacosColors.white,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: theme.dividerColor),
              boxShadow: const [BoxShadow(color: Color(0x0F000000), blurRadius: 3, offset: Offset(0, 1))],
            ),
            child: Row(
              children: [
                Expanded(
                  child: MacosTextField.borderless(
                    controller: controller,
                    focusNode: focusNode,
                    placeholder: 'Спросите о своих встречах…',
                    placeholderStyle: placeholderStyle(context),
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                    onSubmitted: (_) => onSend(),
                  ),
                ),
                const SizedBox(width: Gap.tiny),
                if (answering)
                  MacosTooltip(
                    message: 'Остановить ответ · Esc',
                    child: MacosIconButton(
                      semanticLabel: 'Остановить ответ',
                      icon: MacosIcon(CupertinoIcons.stop_circle_fill, size: 26, color: theme.primaryColor),
                      boxConstraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                      padding: EdgeInsets.zero,
                      onPressed: onStop,
                    ),
                  )
                else
                  ListenableBuilder(
                    listenable: controller,
                    builder: (context, _) {
                      final empty = controller.text.trim().isEmpty;
                      return MacosTooltip(
                        message: 'Спросить · Return',
                        child: MacosIconButton(
                          semanticLabel: 'Отправить вопрос',
                          icon: MacosIcon(
                            CupertinoIcons.arrow_up_circle_fill,
                            size: 26,
                            color: empty ? tertiaryLabel(context) : theme.primaryColor,
                          ),
                          boxConstraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                          padding: EdgeInsets.zero,
                          onPressed: empty ? null : onSend,
                        ),
                      );
                    },
                  ),
              ],
            ),
          ),
          const SizedBox(height: Gap.tiny),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              host == null
                  ? 'Даты из вопроса — «вчера», «на этой неделе» — Znaika учитывает сама.'
                  : 'Вопрос, история чата и фрагменты найденных встреч уйдут на $host.',
              style: typography.callout.copyWith(color: host == null ? secondaryLabel(context) : null),
            ),
          ),
        ],
      ),
    );
  }
}

/// «Удалить чат…»: спрашивает и перемещает чат в Корзину. true — удалён.
Future<bool> confirmDeleteChat(BuildContext context, SavedChat chat) async {
  final confirmed = await showMacosAlertDialog<bool>(
    context: context,
    builder: (context) => DestructiveDialog(
      child: MacosAlertDialog(
        appIcon: const MacosIcon(CupertinoIcons.trash, size: 48),
        title: Text('Удалить чат «${chat.title}»?', textAlign: TextAlign.center),
        message: const Text('Вопросы и ответы будут перемещены в Корзину.', textAlign: TextAlign.center),
        primaryButton: PushButton(
          controlSize: ControlSize.large,
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Удалить'),
        ),
        secondaryButton: PushButton(
          controlSize: ControlSize.large,
          secondary: true,
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Отменить'),
        ),
      ),
    ),
  );
  if (confirmed != true) return false;
  try {
    await chatStore.delete(chat, moveToTrash: PlatformFiles.moveToTrash);
  } catch (e) {
    logLine('Чат: не удалось удалить: $e');
    return false;
  }
  return true;
}
