import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:macos_ui/macos_ui.dart';
import 'package:macos_window_utils/widgets/macos_toolbar_passthrough.dart';

import 'app_globals.dart';
import 'audio_player.dart';
import 'meetings.dart';
import 'my_tasks.dart';
import 'speaker_emoji.dart';
import 'ui.dart';
import 'user_name.dart';
import 'window_shell.dart';

/// Раздел «Мои задачи» (docs/spec/redesign.md): слева задачи из заметок всех встреч, справа
/// выбранная — откуда она и как о ней договорились.
class MyTasksPage extends StatefulWidget {
  const MyTasksPage({
    super.key,
    required this.tasks,
    required this.onOpenMeeting,
    required this.onPlay,
    required this.onSetName,
  });

  final MyTasks tasks;
  final void Function(Meeting meeting) onOpenMeeting;

  /// Открыть встречу и слушать с момента [at].
  final void Function(Meeting meeting, Duration at) onPlay;

  /// «Указать имя…» — вкладка «Основные» в настройках.
  final VoidCallback onSetName;

  @override
  State<MyTasksPage> createState() => _MyTasksPageState();
}

/// Уведомление внизу списка: что сделали и как отменить.
typedef _Toast = ({String text, String action, VoidCallback undo});

class _MyTasksPageState extends State<MyTasksPage> {
  String? _selectedId;
  bool _showDone = false;
  _Toast? _toast;
  Timer? _toastTimer;

  /// Расшифровка и есть ли звук — по встрече; встреча после перечитывания — новый объект.
  final _sources = <Meeting, Future<({List<String> lines, bool audio})>>{};

  MyTasks get _model => widget.tasks;

  @override
  void initState() {
    super.initState();
    _model.addListener(_onTasks);
  }

  @override
  void didUpdateWidget(MyTasksPage old) {
    super.didUpdateWidget(old);
    if (old.tasks != widget.tasks) {
      old.tasks.removeListener(_onTasks);
      widget.tasks.addListener(_onTasks);
    }
  }

  @override
  void dispose() {
    _model.removeListener(_onTasks);
    _toastTimer?.cancel();
    super.dispose();
  }

  void _onTasks() {
    final meetings = {for (final t in _model.tasks) t.meeting};
    _sources.removeWhere((meeting, _) => !meetings.contains(meeting));
    setState(() {});
  }

  List<MeetingTask> get _open => [for (final t in _model.tasks) if (!t.done) t];
  List<MeetingTask> get _done => [for (final t in _model.tasks) if (t.done) t];

  /// Видимые задачи по порядку: открытые, затем (если показаны) выполненные.
  List<MeetingTask> get _visible => [..._open, if (_showDone) ..._done];

  MeetingTask? get _selected {
    final visible = _visible;
    return visible.where((t) => t.id == _selectedId).firstOrNull ?? visible.firstOrNull;
  }

  void _showToast(_Toast toast) {
    _toastTimer?.cancel();
    setState(() => _toast = toast);
    _toastTimer = Timer(const Duration(seconds: 8), () {
      if (mounted) setState(() => _toast = null);
    });
  }

  void _hideToast() {
    _toastTimer?.cancel();
    setState(() => _toast = null);
  }

  /// Задача ушла из списка — выбор переходит на ту, что была следующей.
  void _selectAfter(MeetingTask gone) {
    final visible = _visible;
    final index = visible.indexWhere((t) => t.id == gone.id);
    final rest = [for (final t in visible) if (t.id != gone.id) t];
    if (rest.isEmpty) {
      _selectedId = null;
    } else {
      _selectedId = rest[index < 0 ? 0 : index.clamp(0, rest.length - 1)].id;
    }
  }

  Future<void> _setDone(MeetingTask task, bool done) async {
    final hides = done && !_showDone;
    if (hides && _selected?.id == task.id) _selectAfter(task);
    await _model.setDone(task, done);
    if (!mounted) return;
    if (hides) {
      _showToast((
        text: '«${task.title}» — выполнено',
        action: 'Отменить',
        undo: () {
          _hideToast();
          final updated = _model.tasks.where(
            (t) => t.meeting.dir.path == task.meeting.dir.path && t.at == task.at && t.text == task.text,
          );
          if (updated.firstOrNull case final t?) {
            _selectedId = t.id;
            _model.setDone(t, false);
          }
        },
      ));
    } else if (_toast != null) {
      _hideToast();
    }
  }

  Future<void> _notMine(MeetingTask task) async {
    _selectAfter(task);
    await _model.setNotMine(task);
    if (!mounted) return;
    _showToast((
      text: '«${task.title}» убрана из ваших задач. В заметках встречи она останется.',
      action: 'Вернуть',
      undo: () {
        _hideToast();
        _selectedId = task.id;
        _model.setNotMine(task, mine: true);
      },
    ));
  }

  @override
  Widget build(BuildContext context) {
    final open = _open.length;
    final done = _done.length;
    // «3 открытых · 2 выполнено · новые сверху»; выполненные — когда они показаны.
    final count = [
      open == 0 ? 'Всё сделано' : '$open ${_openWord(open)}',
      if (_showDone && done > 0) '$done выполнено',
      if (open > 0 || (_showDone && done > 0)) 'новые сверху',
    ].join(' · ');
    final empty = _model.loaded && _model.tasks.isEmpty;
    return MacosScaffold(
      toolBar: pageToolBar(
        title: 'Мои задачи',
        titleWidth: 220,
        subtitle: empty || !_model.loaded ? null : count,
        actions: [
          if (!empty && _model.loaded)
            CustomToolbarItem(
              inToolbarBuilder: (context) => MacosToolbarPassthrough(child: _showDoneToggle(context)),
              inOverflowedBuilder: (context) => ToolbarOverflowMenuItem(
                label: _showDone ? 'Скрыть выполненные' : 'Показать выполненные',
                onPressed: () => setState(() => _showDone = !_showDone),
              ),
            ),
        ],
      ),
      children: [
        ContentArea(
          builder: (context, _) => LayoutBuilder(
            builder: (context, box) {
              if (!_model.loaded) return const SizedBox.shrink();
              final empty = _model.tasks.isEmpty;
              final detailsWidth = (box.maxWidth * 0.42).clamp(280.0, 380.0);
              return Stack(
                children: [
                  Positioned.fill(
                    child: empty
                        ? _empty(context)
                        : Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              // Плашка «Вернуть» — сразу под задачами; длинный список прижимает её к низу.
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    Flexible(child: _list(context)),
                                    if (_toast case final toast?)
                                      Padding(
                                        padding: const EdgeInsets.fromLTRB(Gap.small, 0, Gap.small, Gap.small),
                                        child: _ToastBar(toast: toast),
                                      ),
                                  ],
                                ),
                              ),
                              Container(width: 1, color: MacosTheme.of(context).dividerColor),
                              SizedBox(width: detailsWidth, child: _details(context)),
                            ],
                          ),
                  ),
                  // Убрали последнюю задачу — плашка под пустым состоянием, чтобы её можно было вернуть.
                  if ((_toast, empty) case (final toast?, true))
                    Positioned(
                      left: Gap.small,
                      right: Gap.small,
                      bottom: Gap.small,
                      child: _ToastBar(toast: toast),
                    ),
                ],
              );
            },
          ),
        ),
      ],
    );
  }

  /// «Показать выполненные» — флажок в полосе окна.
  Widget _showDoneToggle(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    return GestureDetector(
      onTap: () => setState(() => _showDone = !_showDone),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          MacosCheckbox(
            value: _showDone,
            semanticLabel: 'Показать выполненные',
            onChanged: (v) => setState(() => _showDone = v),
          ),
          const SizedBox(width: 6),
          Text('Показать выполненные', style: typography.body.copyWith(color: secondaryLabel(context))),
          const SizedBox(width: Gap.small),
        ],
      ),
    );
  }

  Widget _list(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    final selected = _selected;
    final open = _open;
    final done = _done;
    return ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(Gap.small, Gap.tiny, Gap.small, Gap.small),
          children: [
            if (open.isEmpty && !_showDone)
              Padding(
                padding: const EdgeInsets.all(Gap.related),
                child: Text(
                  'Открытых задач нет. Выполненные — по флажку «Показать выполненные».',
                  style: typography.body.copyWith(color: secondaryLabel(context)),
                ),
              ),
            for (final task in open)
              _TaskRow(
                key: ValueKey(task.id),
                task: task,
                selected: task.id == selected?.id,
                onSelect: () => setState(() => _selectedId = task.id),
                onDone: (v) => _setDone(task, v),
              ),
            if (_showDone && done.isNotEmpty) ...[
              Padding(
                padding: const EdgeInsets.fromLTRB(Gap.related, Gap.group, Gap.related, Gap.tiny),
                child: Text('Выполненные', style: typography.headline.copyWith(color: secondaryLabel(context))),
              ),
              for (final task in done)
                _TaskRow(
                  key: ValueKey(task.id),
                  task: task,
                  selected: task.id == selected?.id,
                  onSelect: () => setState(() => _selectedId = task.id),
                  onDone: (v) => _setDone(task, v),
                ),
            ],
          ],
    );
  }

  Widget _details(BuildContext context) {
    final task = _selected;
    final typography = MacosTheme.of(context).typography;
    if (task == null) {
      return Center(
        child: Text('Выберите задачу', style: typography.body.copyWith(color: secondaryLabel(context))),
      );
    }
    final source = _sources[task.meeting] ??= _readSource(task.meeting);
    final shared = task.owners.length > 1;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(Gap.group, Gap.tiny, Gap.group, Gap.group),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(task.title, style: typography.title3.copyWith(fontWeight: FontWeight.w600)),
          if (shared) ...[
            const SizedBox(height: Gap.tiny),
            Text('Вместе: ${task.owner}', style: typography.callout.copyWith(color: secondaryLabel(context))),
          ],
          const SizedBox(height: Gap.small),
          Wrap(
            spacing: Gap.related,
            runSpacing: Gap.related,
            children: [
              PushButton(
                controlSize: ControlSize.large,
                onPressed: () => _setDone(task, !task.done),
                child: Text(task.done ? 'Вернуть в работу' : 'Выполнено'),
              ),
              MacosTooltip(
                message: 'Модель ошиблась, и задача не ваша. Из списка она уйдёт, в заметках встречи останется.',
                child: PushButton(
                  controlSize: ControlSize.large,
                  secondary: true,
                  onPressed: () => _notMine(task),
                  child: const Text('Не моя задача'),
                ),
              ),
            ],
          ),
          const SizedBox(height: Gap.group),
          const SectionHeader('Откуда задача'),
          // Карточка встречи — она же ссылка: щелчок открывает встречу.
          _MeetingCard(meeting: task.meeting, onOpen: () => widget.onOpenMeeting(task.meeting)),
          const SizedBox(height: Gap.group),
          FutureBuilder(
            future: source,
            builder: (context, snapshot) {
              final data = snapshot.data;
              if (data == null) return const SizedBox.shrink();
              final at = task.at;
              final excerpt = at == null ? const <_Line>[] : _excerpt(data.lines, at);
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const SectionHeader('Как договорились'),
                  if (excerpt.isEmpty)
                    Text(
                      at == null
                          ? 'У задачи в заметках нет времени — найти разговор о ней можно во встрече.'
                          : 'В расшифровке нет реплик рядом с моментом задачи.',
                      style: typography.callout.copyWith(color: secondaryLabel(context)),
                    )
                  else ...[
                    if (data.audio)
                      Padding(
                        padding: const EdgeInsets.only(bottom: Gap.related),
                        child: Text(
                          'Нажмите на время, чтобы прослушать с этого места',
                          style: typography.callout.copyWith(color: secondaryLabel(context)),
                        ),
                      ),
                    for (final line in excerpt)
                      _ExcerptLine(
                        line: line,
                        current: line.current,
                        onTap: data.audio ? () => widget.onPlay(task.meeting, line.at) : null,
                      ),
                  ],
                ],
              );
            },
          ),
        ],
      ),
    );
  }

  static Future<({List<String> lines, bool audio})> _readSource(Meeting meeting) async =>
      (lines: await meeting.readTranscript(), audio: await meeting.audioFile.exists());

  /// Нет ни одной задачи. Без имени в настройках — сначала имя: по нему Znaika отличает
  /// ваши задачи от чужих (без него работает только «Я»).
  Widget _empty(BuildContext context) {
    if (userName.name == null) return _AskName(onSetName: widget.onSetName);
    return const EmptyState(
      icon: CupertinoIcons.checkmark_square,
      title: 'Задач пока нет',
      text: 'Всё, что поручат вам на встречах, появится здесь — со ссылкой на момент, где договорились.',
    );
  }
}

/// «Укажите имя, чтобы видеть свои задачи» с полем имени прямо здесь.
class _AskName extends StatefulWidget {
  const _AskName({required this.onSetName});

  /// Запасной путь — вкладка «Основные» в настройках.
  final VoidCallback onSetName;

  @override
  State<_AskName> createState() => _AskNameState();
}

class _AskNameState extends State<_AskName> {
  final _name = TextEditingController();

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _save() {
    if (UserName.clean(_name.text) == null) return;
    userName.set(_name.text);
  }

  @override
  Widget build(BuildContext context) {
    return EmptyState(
      icon: CupertinoIcons.checkmark_square,
      title: 'Укажите имя, чтобы видеть свои задачи',
      text: 'Задачи появятся из заметок встреч. Чтобы отличить ваши от чужих, Znaika нужно знать, как вас зовут.',
      children: [
        SizedBox(
          width: 200,
          child: MacosTextField(
            controller: _name,
            placeholder: 'Имя',
            placeholderStyle: placeholderStyle(context),
            maxLength: maxUserNameLength,
            onSubmitted: (_) => _save(),
          ),
        ),
        const SizedBox(height: Gap.related),
        ListenableBuilder(
          listenable: _name,
          builder: (context, _) => PushButton(
            controlSize: ControlSize.regular,
            onPressed: UserName.clean(_name.text) == null ? null : _save,
            child: const Text('Сохранить'),
          ),
        ),
      ],
    );
  }
}

const _monthsShort = ['янв', 'фев', 'мар', 'апр', 'мая', 'июн', 'июл', 'авг', 'сен', 'окт', 'ноя', 'дек'];

/// «выполнена сегодня», «выполнена вчера», «выполнена 11 дек».
String doneLabel(DateTime on, {DateTime? now}) {
  final today = now ?? DateTime.now();
  final days = DateTime(today.year, today.month, today.day).difference(DateTime(on.year, on.month, on.day)).inDays;
  return switch (days) {
    0 => 'выполнена сегодня',
    1 => 'выполнена вчера',
    _ => 'выполнена ${on.day} ${_monthsShort[on.month - 1]}',
  };
}

String _openWord(int n) => n % 10 == 1 && n % 100 != 11 ? 'открытая' : 'открытых';

/// Реплика расшифровки рядом с моментом задачи.
typedef _Line = ({Duration at, String speaker, String text, bool current});

final _lineRe = RegExp(r'^\[([\d:]+)\]\s+([^:]+):\s+(.*)$');

/// Две реплики до момента задачи, сама реплика и одна после.
List<_Line> _excerpt(List<String> transcript, Duration at) {
  final lines = <({Duration at, String speaker, String text})>[
    for (final raw in transcript)
      if (_lineRe.firstMatch(raw) case final m?)
        if (parseTimestamp(m[1]!) case final t?) (at: t, speaker: m[2]!.trim(), text: m[3]!.trim()),
  ];
  if (lines.isEmpty) return const [];
  var current = lines.lastIndexWhere((l) => l.at <= at);
  if (current < 0) current = 0;
  // Слишком далеко от момента задачи — это уже другой разговор.
  if ((lines[current].at - at).abs() > const Duration(minutes: 2)) return const [];
  final from = (current - 2).clamp(0, lines.length - 1);
  final to = (current + 1).clamp(0, lines.length - 1);
  return [
    for (var i = from; i <= to; i++)
      (at: lines[i].at, speaker: lines[i].speaker, text: lines[i].text, current: i == current),
  ];
}

class _ExcerptLine extends StatefulWidget {
  const _ExcerptLine({required this.line, required this.current, this.onTap});

  final _Line line;
  final bool current;
  final VoidCallback? onTap;

  @override
  State<_ExcerptLine> createState() => _ExcerptLineState();
}

class _ExcerptLineState extends State<_ExcerptLine> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final typography = theme.typography;
    final accent = theme.primaryColor;
    final line = widget.line;
    final time = Text(
      formatPlayerTime(line.at),
      softWrap: false,
      style: typography.callout.copyWith(
        color: widget.current || (_hovered && widget.onTap != null) ? accent : secondaryLabel(context),
        fontFeatures: const [FontFeature.tabularFigures()],
      ),
    );
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: Gap.related, vertical: 6),
      decoration: BoxDecoration(
        color: widget.current ? accent.withValues(alpha: isDark(context) ? 0.22 : 0.12) : null,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 56,
            child: widget.onTap == null
                ? time
                : MouseRegion(
                    cursor: SystemMouseCursors.click,
                    onEnter: (_) => setState(() => _hovered = true),
                    onExit: (_) => setState(() => _hovered = false),
                    child: GestureDetector(
                      onTap: widget.onTap,
                      child: Semantics(button: true, label: 'Прослушать с ${formatPlayerTime(line.at)}', child: time),
                    ),
                  ),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  displaySpeaker(line.speaker),
                  style: typography.callout.copyWith(color: secondaryLabel(context), fontWeight: FontWeight.w600),
                ),
                Text(withSpeakerEmoji(line.text), style: typography.body),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Строка списка: флажок «выполнено», текст задачи, встреча и момент.
class _TaskRow extends StatefulWidget {
  const _TaskRow({super.key, required this.task, required this.selected, required this.onSelect, required this.onDone});

  final MeetingTask task;
  final bool selected;
  final VoidCallback onSelect;
  final ValueChanged<bool> onDone;

  @override
  State<_TaskRow> createState() => _TaskRowState();
}

class _TaskRowState extends State<_TaskRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final typography = theme.typography;
    final task = widget.task;
    final dark = isDark(context);
    final background = widget.selected
        ? theme.primaryColor.withValues(alpha: dark ? 0.28 : 0.14)
        : (_hovered ? (dark ? const Color(0x14FFFFFF) : const Color(0x0A000000)) : null);
    // «Планирование релиза 2.4 · сегодня, 11:00», у выполненной — «… · выполнена вчера».
    final meta = [
      if (task.owners.length > 1) task.owner,
      task.meeting.title,
      formatMeetingTime(task.meeting.startedAt).toLowerCase(),
      if (task.doneOn case final on? when task.done) doneLabel(on),
    ].join(' · ');
    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onSelect,
        child: Container(
          margin: const EdgeInsets.symmetric(vertical: 1),
          padding: const EdgeInsets.symmetric(horizontal: Gap.related + 2, vertical: Gap.related),
          decoration: BoxDecoration(color: background, borderRadius: BorderRadius.circular(8)),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: MacosCheckbox(
                  value: task.done,
                  semanticLabel: 'Выполнено: ${task.title}',
                  onChanged: widget.onDone,
                ),
              ),
              const SizedBox(width: Gap.related + 2),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      task.title,
                      style: typography.body.copyWith(
                        color: task.done ? secondaryLabel(context) : null,
                        decoration: task.done ? TextDecoration.lineThrough : null,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text.rich(
                      TextSpan(
                        children: [
                          TextSpan(text: meta),
                          if (task.at case final at?) ...[
                            const TextSpan(text: '  '),
                            WidgetSpan(
                              alignment: PlaceholderAlignment.middle,
                              child: TimeChip(formatPlayerTime(at)),
                            ),
                          ],
                        ],
                      ),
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

class _ToastBar extends StatelessWidget {
  const _ToastBar({required this.toast});

  final _Toast toast;

  @override
  Widget build(BuildContext context) {
    final dark = isDark(context);
    return Semantics(
      liveRegion: true,
      child: Container(
        padding: const EdgeInsets.fromLTRB(Gap.small, Gap.related, Gap.related, Gap.related),
        decoration: BoxDecoration(
          color: dark ? const Color(0xFF2C2C2E) : MacosColors.white,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: dark ? const Color(0x1AFFFFFF) : const Color(0x1A000000)),
          boxShadow: const [BoxShadow(color: Color(0x22000000), blurRadius: 14, offset: Offset(0, 4))],
        ),
        child: Row(
          children: [
            Expanded(child: Text(toast.text, style: MacosTheme.of(context).typography.body)),
            const SizedBox(width: Gap.small),
            PushButton(controlSize: ControlSize.regular, secondary: true, onPressed: toast.undo, child: Text(toast.action)),
          ],
        ),
      ),
    );
  }
}

/// «Откуда задача»: встреча карточкой; щелчок — открыть её.
class _MeetingCard extends StatefulWidget {
  const _MeetingCard({required this.meeting, required this.onOpen});

  final Meeting meeting;
  final VoidCallback onOpen;

  @override
  State<_MeetingCard> createState() => _MeetingCardState();
}

class _MeetingCardState extends State<_MeetingCard> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    final dark = isDark(context);
    return Semantics(
      button: true,
      label: 'Открыть встречу «${widget.meeting.title}»',
      excludeSemantics: true,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          onTap: widget.onOpen,
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: Gap.small, vertical: Gap.related),
            decoration: BoxDecoration(
              color: dark
                  ? Color(_hovered ? 0x1FFFFFFF : 0x12FFFFFF)
                  : Color(_hovered ? 0x14000000 : 0x0A000000),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: MacosTheme.of(context).dividerColor),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(widget.meeting.title, style: typography.body.copyWith(fontWeight: FontWeight.w600)),
                      Text(
                        formatMeetingTime(widget.meeting.startedAt),
                        style: typography.callout.copyWith(color: secondaryLabel(context)),
                      ),
                    ],
                  ),
                ),
                MacosIcon(CupertinoIcons.chevron_right, size: 12, color: tertiaryLabel(context)),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
