import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:macos_ui/macos_ui.dart';

import 'audio_player.dart' show formatPlayerTime, parseTimestamp;
import 'context_menu.dart';
import 'meetings.dart';
import 'speaker_emoji.dart';
import 'ui.dart';

/// Фон карточки пометки — чуть темнее страницы.
Color _cardFill(BuildContext context) => isDark(context) ? const Color(0x0FFFFFFF) : const Color(0x08000000);

/// Цвет пометок — оранжевый, как флажки в macOS: отличается от синего времени и выделения.
Color markColor(BuildContext context) => MacosColors.systemOrangeColor.resolveFrom(context);

/// Пункт заметок «по вашей пометке» — его время не дальше этого от пометки.
const markNear = Duration(seconds: 15);

/// Есть ли пометка рядом с моментом [at].
bool nearMark(Duration at, List<MeetingMark> marks) => marks.any((m) => (m.at - at).abs() <= markNear);

/// Реплики, к которым относятся пометки: последняя, начавшаяся не позже пометки.
/// Пометка раньше всех реплик ни к одной не относится.
Set<int> markedLines(List<String> lines, List<MeetingMark> marks) {
  if (lines.isEmpty || marks.isEmpty) return const {};
  final times = [for (final line in lines) parseTimestamp(_time.firstMatch(line)?[1] ?? '')];
  return {for (final mark in marks) ?_lineOf(times, mark.at)};
}

int? _lineOf(List<Duration?> times, Duration at) {
  int? found;
  for (final (i, time) in times.indexed) {
    if (time != null && time <= at) found = i;
  }
  return found;
}

final _time = RegExp(r'^\[([\d:]+)\]');

/// Значок пометки.
class MarkIcon extends StatelessWidget {
  const MarkIcon({super.key, this.size = 12});

  final double size;

  @override
  Widget build(BuildContext context) => MacosIcon(CupertinoIcons.bookmark_fill, size: size, color: markColor(context));
}

/// «по вашей пометке» — у пункта заметок рядом с пометкой.
class MarkChip extends StatelessWidget {
  const MarkChip({super.key});

  @override
  Widget build(BuildContext context) {
    final color = markColor(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: color.withValues(alpha: isDark(context) ? 0.25 : 0.14),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const MarkIcon(size: 10),
          const SizedBox(width: 3),
          Text('по вашей пометке', style: MacosTheme.of(context).typography.subheadline.copyWith(color: color)),
        ],
      ),
    );
  }
}

/// Кнопка «Пометить момент» с сочетанием клавиш.
class MarkButton extends StatelessWidget {
  const MarkButton({super.key, required this.onPressed, this.expand = false, this.shortcutInLabel = false});

  final VoidCallback? onPressed;

  /// На всю ширину колонки: сочетание — у правого края.
  final bool expand;

  /// Сочетание в подписи через точку: «Пометить момент · ⌃⌥M».
  final bool shortcutInLabel;

  @override
  Widget build(BuildContext context) {
    final secondary = secondaryLabel(context);
    return MacosTooltip(
      message: 'Пометить момент · ⌃⌥M',
      child: PushButton(
        controlSize: ControlSize.regular,
        secondary: true,
        onPressed: onPressed,
        child: Row(
          mainAxisSize: expand ? MainAxisSize.max : MainAxisSize.min,
          children: [
            const MarkIcon(),
            const SizedBox(width: 6),
            if (expand) ...[
              const Expanded(
                child: Text('Пометить момент', maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis),
              ),
              const SizedBox(width: 6),
              Text('⌃⌥M', style: TextStyle(color: secondary)),
            ] else
              Text(shortcutInLabel ? 'Пометить момент · ⌃⌥M' : 'Пометить момент'),
          ],
        ),
      ),
    );
  }
}

/// Колонка «Пометки» справа на экране записи: кнопка, пояснение и пометки этой записи;
/// у новой — поле подписи (↩ сохраняет).
class RecordingMarksPanel extends StatelessWidget {
  const RecordingMarksPanel({
    super.key,
    required this.marks,
    required this.editing,
    required this.caption,
    required this.focusNode,
    required this.model,
    required this.onMark,
    required this.onCaptionDone,
    required this.onEdit,
    required this.onDelete,
    this.editingNew = false,
    this.inline = false,
  });

  /// Узкий экран: не колонкой справа, а блоком над расшифровкой.
  final bool inline;

  /// Правится только что поставленная пометка — «12:37 · новая».
  final bool editingNew;

  /// Щелчок по пометке — правка подписи; крестик или контекстное меню — удаление.
  final ValueChanged<int> onEdit;
  final ValueChanged<int> onDelete;

  final List<MeetingMark> marks;
  final int? editing;
  final TextEditingController caption;
  final FocusNode focusNode;

  /// Кто пишет заметки: «Gemma 4 E4B» или «Модель».
  final String model;
  final VoidCallback? onMark;
  final VoidCallback onCaptionDone;

  static const width = 300.0;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final typography = theme.typography;
    final secondary = secondaryLabel(context);
    final children = <Widget>[
      Text('Пометки', style: typography.headline),
      const SizedBox(height: Gap.related),
      MarkButton(onPressed: onMark, expand: true),
      const SizedBox(height: Gap.small),
      Text(
        'Ставит пометку на текущий момент. Подпись — по желанию. $model учтёт пометки '
        'в заметках в первую очередь.',
        style: typography.callout.copyWith(color: secondary),
      ),
      for (final (i, mark) in marks.indexed) ...[
        const SizedBox(height: Gap.small),
        _RecordingMarkCard(
          mark: mark,
          editing: i == editing,
          isNew: editingNew,
          caption: caption,
          focusNode: focusNode,
          onDone: onCaptionDone,
          onEdit: () => onEdit(i),
          onDelete: () => onDelete(i),
        ),
      ],
      if (editing != null) ...[
        const SizedBox(height: Gap.tiny),
        Text('↩ — сохранить подпись', style: typography.callout.copyWith(color: tertiaryLabel(context))),
      ],
    ];
    if (inline) return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children);
    return Container(
      width: width,
      decoration: BoxDecoration(
        border: Border(left: BorderSide(color: theme.dividerColor)),
      ),
      child: ListView(padding: const EdgeInsets.all(Gap.group), children: children),
    );
  }
}

class _RecordingMarkCard extends StatelessWidget {
  const _RecordingMarkCard({
    required this.mark,
    required this.editing,
    required this.isNew,
    required this.caption,
    required this.focusNode,
    required this.onDone,
    required this.onEdit,
    required this.onDelete,
  });

  final MeetingMark mark;
  final bool editing;
  final bool isNew;
  final TextEditingController caption;
  final FocusNode focusNode;
  final VoidCallback onDone;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final typography = theme.typography;
    final secondary = secondaryLabel(context);
    final card = Container(
      padding: const EdgeInsets.fromLTRB(Gap.small, Gap.tiny + 2, Gap.small, Gap.tiny + 2),
      decoration: BoxDecoration(
        color: editing ? theme.canvasColor : _cardFill(context),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: editing ? theme.primaryColor : theme.dividerColor, width: editing ? 1.5 : 1),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(padding: EdgeInsets.only(top: 3), child: MarkIcon()),
          const SizedBox(width: Gap.small),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  editing && isNew ? '${formatPlayerTime(mark.at)} · новая' : formatPlayerTime(mark.at),
                  style: typography.callout.copyWith(
                    color: secondary,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                if (editing)
                  CallbackShortcuts(
                    bindings: {const SingleActivator(LogicalKeyboardKey.escape): onDone},
                    child: MacosTextField.borderless(
                      controller: caption,
                      focusNode: focusNode,
                      placeholder: 'Подпишите, если нужно…',
                      placeholderStyle: placeholderStyle(context),
                      padding: EdgeInsets.zero,
                      style: typography.body.copyWith(fontWeight: FontWeight.w500),
                      onSubmitted: (_) => onDone(),
                    ),
                  )
                else
                  Text(
                    mark.text.isEmpty ? 'Без подписи' : mark.text,
                    style: mark.text.isEmpty
                        ? typography.body.copyWith(color: tertiaryLabel(context))
                        : typography.body.copyWith(fontWeight: FontWeight.w500),
                  ),
              ],
            ),
          ),
          RemoveMarkButton(onPressed: onDelete),
        ],
      ),
    );
    return ContextMenuRegion(
      entries: () => [
        (label: 'Изменить подпись', onTap: editing ? null : onEdit),
        null,
        (label: 'Удалить пометку', onTap: onDelete),
      ],
      child: editing
          ? card
          : MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  if (!controlClick()) onEdit();
                },
                child: card,
              ),
            ),
    );
  }
}

/// Крестик у пометки: удалить её.
class RemoveMarkButton extends StatelessWidget {
  const RemoveMarkButton({super.key, required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return MacosTooltip(
      message: 'Удалить пометку',
      child: MacosIconButton(
        semanticLabel: 'Удалить пометку',
        icon: MacosIcon(CupertinoIcons.xmark_circle_fill, size: 14, color: tertiaryLabel(context)),
        backgroundColor: MacosColors.transparent,
        boxConstraints: const BoxConstraints.tightFor(width: 22, height: 22),
        padding: EdgeInsets.zero,
        onPressed: onPressed,
      ),
    );
  }
}

/// «Ваши пометки» во встрече: список; щелчок по пометке — правка под ней (подпись, время
/// ±5 с или «На время плеера», «Удалить пометку», «Готово»).
class MeetingMarks extends StatelessWidget {
  const MeetingMarks({
    super.key,
    required this.marks,
    required this.editing,
    required this.caption,
    required this.model,
    required this.onMark,
    required this.onEdit,
    required this.onMove,
    required this.onDelete,
    required this.onDeleteAt,
    required this.onDone,
    this.playerAt,
    this.lineAt,
    this.onSeek,
  });

  final List<MeetingMark> marks;

  /// Пометка, которую правят; null — ни одна.
  final int? editing;
  final TextEditingController caption;
  final String model;

  /// «Пометить момент» — на время плеера; null — звука нет.
  final VoidCallback? onMark;
  final ValueChanged<int> onEdit;

  /// Новое время правящейся пометки.
  final ValueChanged<Duration> onMove;
  final VoidCallback onDelete;

  /// Удалить пометку из списка — крестиком или контекстным меню, без правки.
  final ValueChanged<int> onDeleteAt;
  final VoidCallback onDone;

  /// Где сейчас плеер — для «На время плеера»; null — не слушали.
  final Duration? playerAt;

  /// Реплика расшифровки в момент пометки.
  final String? Function(Duration at)? lineAt;
  final void Function(Duration at)? onSeek;

  @override
  Widget build(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(child: Text('Ваши пометки', style: typography.headline)),
            MarkButton(onPressed: onMark, shortcutInLabel: true),
          ],
        ),
        const SizedBox(height: Gap.tiny),
        Text(
          'Это ваше: $model пометки не переписывает, а при пересоздании заметок снова учитывает. '
          'Новая пометка ставится на время плеера.',
          style: typography.callout.copyWith(color: secondaryLabel(context)),
        ),
        const SizedBox(height: Gap.related),
        for (final (i, mark) in marks.indexed) ...[
          _MarkRow(
            mark: mark,
            selected: i == editing,
            onTap: () => i == editing ? onDone() : onEdit(i),
            onSeek: onSeek,
            onDelete: () => onDeleteAt(i),
            onEdit: () => onEdit(i),
          ),
          if (i == editing)
            _MarkEditor(
              mark: mark,
              caption: caption,
              playerAt: playerAt,
              line: lineAt?.call(mark.at),
              onMove: onMove,
              onDelete: onDelete,
              onDone: onDone,
            ),
          const SizedBox(height: Gap.tiny + 2),
        ],
      ],
    );
  }
}

class _MarkRow extends StatefulWidget {
  const _MarkRow({
    required this.mark,
    required this.selected,
    required this.onTap,
    required this.onEdit,
    required this.onDelete,
    this.onSeek,
  });

  final MeetingMark mark;
  final bool selected;
  final VoidCallback onTap;
  final VoidCallback onEdit;
  final VoidCallback onDelete;
  final void Function(Duration at)? onSeek;

  @override
  State<_MarkRow> createState() => _MarkRowState();
}

class _MarkRowState extends State<_MarkRow> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final mark = widget.mark;
    final tint = markColor(context).withValues(alpha: isDark(context) ? 0.18 : 0.08);
    final seek = widget.onSeek;
    return ContextMenuRegion(
      entries: () => [
        (label: 'Изменить', onTap: widget.selected ? null : widget.onEdit),
        (label: 'Слушать с этого места', onTap: seek == null ? null : () => seek(mark.at)),
        null,
        (label: 'Удалить пометку', onTap: widget.onDelete),
      ],
      child: _row(context, theme, mark, tint),
    );
  }

  Widget _row(BuildContext context, MacosThemeData theme, MeetingMark mark, Color tint) {
    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          if (!controlClick()) widget.onTap();
        },
        child: Semantics(
          button: true,
          label: 'Пометка ${formatPlayerTime(mark.at)}: ${mark.text.isEmpty ? 'без подписи' : mark.text}',
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: Gap.small, vertical: Gap.tiny + 2),
            decoration: BoxDecoration(
              color: widget.selected || _hovered ? tint : _cardFill(context),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: theme.dividerColor),
            ),
            child: Row(
              children: [
                const MarkIcon(),
                const SizedBox(width: Gap.small),
                Expanded(
                  child: Text(
                    mark.text.isEmpty ? 'Без подписи' : mark.text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: mark.text.isEmpty
                        ? theme.typography.body.copyWith(color: tertiaryLabel(context))
                        : theme.typography.body,
                  ),
                ),
                const SizedBox(width: Gap.small),
                TimeChip(
                  formatPlayerTime(mark.at),
                  onTap: switch (widget.onSeek) {
                    final seek? => () => seek(mark.at),
                    _ => null,
                  },
                ),
                const SizedBox(width: Gap.tiny),
                RemoveMarkButton(onPressed: widget.onDelete),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _MarkEditor extends StatelessWidget {
  const _MarkEditor({
    required this.mark,
    required this.caption,
    required this.playerAt,
    required this.line,
    required this.onMove,
    required this.onDelete,
    required this.onDone,
  });

  final MeetingMark mark;
  final TextEditingController caption;
  final Duration? playerAt;
  final String? line;
  final ValueChanged<Duration> onMove;
  final VoidCallback onDelete;
  final VoidCallback onDone;

  static final _line = RegExp(r'^\[([\d:]+)\]\s+([^:]+):\s+(.*)$');

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final typography = theme.typography;
    final secondary = secondaryLabel(context);
    Widget small(String text, VoidCallback? onPressed) =>
        PushButton(controlSize: ControlSize.small, secondary: true, onPressed: onPressed, child: Text(text));
    final quote = switch (line) {
      final l? => _line.firstMatch(l),
      null => null,
    };
    return Container(
      margin: const EdgeInsets.only(top: Gap.tiny),
      padding: const EdgeInsets.all(Gap.small),
      decoration: BoxDecoration(
        color: theme.canvasColor,
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: theme.dividerColor),
        boxShadow: const [BoxShadow(color: Color(0x14000000), blurRadius: 8, offset: Offset(0, 2))],
      ),
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): onDone},
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            MacosTextField(
              controller: caption,
              autofocus: true,
              placeholder: 'Подпись, если нужна',
              placeholderStyle: placeholderStyle(context),
              onSubmitted: (_) => onDone(),
            ),
            const SizedBox(height: Gap.small),
            Wrap(
              spacing: Gap.tiny,
              runSpacing: Gap.tiny,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('Время', style: typography.callout.copyWith(color: secondary)),
                small('−5 с', mark.at == Duration.zero ? null : () => onMove(mark.at - const Duration(seconds: 5))),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Text(
                    formatPlayerTime(mark.at),
                    style: typography.body.copyWith(
                      fontWeight: FontWeight.w600,
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                ),
                small('+5 с', () => onMove(mark.at + const Duration(seconds: 5))),
                if (playerAt case final at?) small('На время плеера · ${formatPlayerTime(at)}', () => onMove(at)),
              ],
            ),
            if (quote != null) ...[
              const SizedBox(height: Gap.small),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: Gap.small, vertical: Gap.tiny + 2),
                decoration: BoxDecoration(
                  color: theme.primaryColor.withValues(alpha: isDark(context) ? 0.2 : 0.1),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      formatPlayerTime(parseTimestamp(quote[1]!) ?? Duration.zero),
                      style: typography.body.copyWith(
                        color: theme.primaryColor,
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                    const SizedBox(width: Gap.small),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            displaySpeaker(quote[2]!.trim()),
                            style: typography.subheadline.copyWith(color: secondary, fontWeight: FontWeight.w600),
                          ),
                          Text(withSpeakerEmoji(quote[3]!), style: typography.body),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ],
            const SizedBox(height: Gap.small),
            Row(
              children: [
                PushButton(
                  controlSize: ControlSize.regular,
                  secondary: true,
                  onPressed: onDelete,
                  child: Text(
                    'Удалить пометку',
                    style: typography.body.copyWith(color: MacosColors.systemRedColor.resolveFrom(context)),
                  ),
                ),
                const Spacer(),
                PushButton(controlSize: ControlSize.regular, onPressed: onDone, child: const Text('Готово')),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
