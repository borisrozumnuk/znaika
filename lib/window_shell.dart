import 'dart:math';

import 'package:flutter/cupertino.dart';
import 'package:macos_ui/macos_ui.dart';

import 'panel_layout.dart';
import 'ui.dart';

/// Каркас окна (docs/adr/0019): боковая панель разделов, колонка списка, основная область.
/// Боковая панель — в двух видах: с подписями или полосой иконок; переключается перетаскиванием
/// за правый край, в узком окне сужается сама. Колонка списка постоянной ширины. Панель
/// расшифровки справа — [TranscriptPanel] внутри основной области.
class WindowShell extends StatelessWidget {
  const WindowShell({super.key, required this.layout, required this.sidebar, this.list, required this.main});

  final PanelLayout layout;

  /// Боковая панель; rail — в виде полосы иконок.
  final Widget Function(BuildContext context, bool rail) sidebar;

  /// Колонка списка; null — у раздела её нет.
  final Widget? list;
  final Widget main;

  /// Боковая панель сейчас в виде иконок: так выбрал пользователь или окно узкое.
  static bool railFor(PanelLayout layout, double windowWidth) =>
      layout.sidebarRail || windowWidth < PanelLayout.railBelow;

  @override
  Widget build(BuildContext context) {
    final divider = MacosTheme.of(context).dividerColor;
    return ListenableBuilder(
      listenable: layout,
      builder: (context, _) => LayoutBuilder(
        builder: (context, constraints) {
          final rail = railFor(layout, constraints.maxWidth);
          final sidebarWidth = rail ? PanelLayout.railWidth : PanelLayout.sidebarWidth;
          // В узком окне колонка списка немного уступает место основной области.
          final listRoom = constraints.maxWidth - sidebarWidth - 2 - PanelLayout.mainMin;
          final listWidth = min(PanelLayout.listWidth, max(PanelLayout.listMin, listRoom));
          return Stack(
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  SizedBox(
                    width: sidebarWidth,
                    child: ColoredBox(color: sidebarBackground(context), child: sidebar(context, rail)),
                  ),
                  Container(width: 1, color: divider),
                  if (list case final list?) ...[
                    SizedBox(
                      width: listWidth,
                      child: ColoredBox(color: listBackground(context), child: list),
                    ),
                    Container(width: 1, color: divider),
                  ],
                  // Кнопки окна — над боковой панелью, а не над основной областью: без этого
                  // ToolBar из macos_ui сдвигает заголовок вправо, оставляя под них место.
                  Expanded(
                    child: MacosWindowScope(
                      constraints: constraints,
                      isSidebarShown: true,
                      isEndSidebarShown: false,
                      sidebarToggler: () {},
                      endSidebarToggler: () {},
                      child: main,
                    ),
                  ),
                ],
              ),
              // Ручка — поверх границы колонок, чтобы за край было легко ухватиться.
              Positioned(
                left: sidebarWidth - 3,
                top: 0,
                bottom: 0,
                width: 7,
                child: ResizeHandle(
                  semanticLabel: 'Ширина боковой панели',
                  start: () => sidebarWidth,
                  // Промежуточной ширины нет: уже середины между видами — полоса иконок, шире — с подписями.
                  onDrag: (width) =>
                      layout.setSidebarRail(width < (PanelLayout.railWidth + PanelLayout.sidebarWidth) / 2),
                  onEnd: layout.save,
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Фон боковой панели разделов и колонки списка — как у боковых панелей macOS.
Color sidebarBackground(BuildContext context) => isDark(context) ? const Color(0xFF2A292D) : const Color(0xFFE9E8EC);
Color listBackground(BuildContext context) => isDark(context) ? const Color(0xFF232225) : const Color(0xFFF6F6F7);

/// Подсветка строки при наведении и выбранной строки на фоне боковой панели.
Color _hover(BuildContext context) => isDark(context) ? const Color(0x14FFFFFF) : const Color(0x0D000000);
/// Выбранная строка навигации — серая плашка, как у разделов боковой панели и вкладок настроек.
Color selectedRow(BuildContext context) => isDark(context) ? const Color(0x24FFFFFF) : const Color(0x14000000);

/// Невидимая полоса на границе колонок: курсор «изменить ширину», перетаскивание переключает
/// вид колонки слева от неё ([reverse] — справа): развёрнута или свёрнута.
class ResizeHandle extends StatefulWidget {
  const ResizeHandle({
    super.key,
    required this.semanticLabel,
    required this.start,
    required this.onDrag,
    required this.onEnd,
    this.reverse = false,
  });

  final String semanticLabel;

  /// Ширина колонки в начале перетаскивания.
  final double Function() start;

  /// Новая ширина по ходу перетаскивания (без ограничений — их ставит колонка).
  final ValueChanged<double> onDrag;
  final VoidCallback onEnd;
  final bool reverse;

  @override
  State<ResizeHandle> createState() => _ResizeHandleState();
}

class _ResizeHandleState extends State<ResizeHandle> {
  double _startWidth = 0;
  double _dx = 0;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: widget.semanticLabel,
      child: MouseRegion(
        cursor: SystemMouseCursors.resizeColumn,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onHorizontalDragStart: (_) {
            _startWidth = widget.start();
            _dx = 0;
          },
          onHorizontalDragUpdate: (details) {
            _dx += details.delta.dx;
            widget.onDrag(_startWidth + (widget.reverse ? -_dx : _dx));
          },
          onHorizontalDragEnd: (_) => widget.onEnd(),
          onHorizontalDragCancel: widget.onEnd,
        ),
      ),
    );
  }
}

/// Отступ сверху боковой панели — под кнопками окна.
const _titlebarInset = 44.0;

/// Боковая панель разделов: кнопка записи, разделы, внизу [bottom] (настройки и модель).
class SectionSidebar extends StatelessWidget {
  const SectionSidebar({
    super.key,
    required this.rail,
    required this.record,
    required this.items,
    required this.bottom,
  });

  final bool rail;
  final Widget record;
  final List<Widget> items;
  final List<Widget> bottom;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.fromLTRB(rail ? 0 : Gap.sidebarInset, _titlebarInset, rail ? 0 : Gap.sidebarInset, Gap.small),
      child: Column(
        crossAxisAlignment: rail ? CrossAxisAlignment.center : CrossAxisAlignment.stretch,
        children: [
          record,
          const SizedBox(height: Gap.small),
          for (final item in items) ...[item, const SizedBox(height: 2)],
          const Spacer(),
          for (final (i, item) in bottom.indexed) ...[if (i > 0) const SizedBox(height: Gap.tiny), item],
        ],
      ),
    );
  }
}

/// Кнопка записи наверху боковой панели: «Записать» или, пока идёт запись, «Идёт запись».
class SidebarRecordButton extends StatefulWidget {
  const SidebarRecordButton({
    super.key,
    required this.rail,
    required this.recording,
    required this.onPressed,
    this.paused = false,
    this.elapsed,
  });

  final bool rail;
  final bool recording;
  final VoidCallback onPressed;

  /// Запись на паузе — кнопка серая, «На паузе».
  final bool paused;

  /// Сколько идёт запись — в подсказке полосы иконок.
  final String? elapsed;

  @override
  State<SidebarRecordButton> createState() => _SidebarRecordButtonState();
}

class _SidebarRecordButtonState extends State<SidebarRecordButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final paused = widget.recording && widget.paused;
    final red = paused ? secondaryLabel(context) : MacosColors.systemRedColor.resolveFrom(context);
    final label = widget.recording ? (paused ? 'На паузе' : 'Идёт запись') : 'Записать';
    final dark = isDark(context);
    // Без записи — белая (в тёмной теме — светлее фона) кнопка, при наведении чуть бледнее.
    final base = dark ? const Color(0x1FFFFFFF) : MacosColors.white;
    final background = widget.recording
        ? red.withValues(alpha: dark ? 0.22 : 0.12)
        : base.withValues(alpha: base.a * (_hovered ? 0.85 : 1));
    final dot = Container(
      width: 10,
      height: 10,
      decoration: BoxDecoration(color: red, shape: BoxShape.circle),
    );
    final typography = MacosTheme.of(context).typography;
    final button = MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onPressed,
        child: Semantics(
          button: true,
          label: label,
          excludeSemantics: true,
          child: Container(
            height: 30,
            width: widget.rail ? 40 : null,
            padding: EdgeInsets.symmetric(horizontal: widget.rail ? 0 : 10),
            decoration: BoxDecoration(
              color: background,
              borderRadius: BorderRadius.circular(7),
              boxShadow: widget.recording
                  ? null
                  : const [BoxShadow(color: Color(0x14000000), blurRadius: 1, offset: Offset(0, 0.5))],
            ),
            child: widget.rail
                ? Center(child: dot)
                : Row(
                    children: [
                      dot,
                      const SizedBox(width: Gap.related),
                      Expanded(
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: typography.body.copyWith(
                            fontWeight: FontWeight.w500,
                            color: widget.recording ? red : null,
                          ),
                        ),
                      ),
                    ],
                  ),
          ),
        ),
      ),
    );
    final tooltip = [label, if (widget.recording) ?widget.elapsed].join(' · ');
    return widget.rail ? MacosTooltip(message: tooltip, child: button) : button;
  }
}

/// Раздел в боковой панели: значок и название, справа число; в полосе иконок — только значок
/// с подсказкой.
class NavItem extends StatefulWidget {
  const NavItem({
    super.key,
    required this.rail,
    required this.icon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.badge,
    this.enabled = true,
    this.tooltip,
  });

  final bool rail;
  final IconData icon;
  final String label;
  final bool selected;
  final VoidCallback onTap;
  final String? badge;

  /// false — бледный и не нажимается; почему — в [tooltip].
  final bool enabled;
  final String? tooltip;

  @override
  State<NavItem> createState() => _NavItemState();
}

class _NavItemState extends State<NavItem> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final background = widget.selected ? selectedRow(context) : (_hovered ? _hover(context) : null);
    final icon = MacosIcon(widget.icon, size: widget.rail ? 18 : 16, color: theme.primaryColor);
    final Widget content;
    if (widget.rail) {
      content = SizedBox(
        width: 40,
        height: 32,
        child: Stack(
          clipBehavior: Clip.none,
          alignment: Alignment.center,
          children: [
            icon,
            if (widget.badge case final badge?)
              Positioned(
                top: 2,
                right: 4,
                child: Container(
                  constraints: const BoxConstraints(minWidth: 14),
                  height: 14,
                  padding: const EdgeInsets.symmetric(horizontal: 3),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(color: tertiaryLabel(context), borderRadius: BorderRadius.circular(7)),
                  child: Text(
                    badge,
                    style: theme.typography.caption2.copyWith(color: MacosColors.white, fontWeight: FontWeight.w600),
                  ),
                ),
              ),
          ],
        ),
      );
    } else {
      content = SizedBox(
        height: 28,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: Gap.related),
          child: Row(
            children: [
              icon,
              const SizedBox(width: Gap.related),
              Expanded(
                child: Text(
                  widget.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.typography.body.copyWith(fontWeight: widget.selected ? FontWeight.w600 : null),
                ),
              ),
              if (widget.badge case final badge?)
                Text(badge, style: theme.typography.callout.copyWith(color: secondaryLabel(context))),
            ],
          ),
        ),
      );
    }
    final item = MouseRegion(
      cursor: widget.enabled ? SystemMouseCursors.click : MouseCursor.defer,
      onEnter: (_) => setState(() => _hovered = widget.enabled),
      onExit: (_) => setState(() => _hovered = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.enabled ? widget.onTap : null,
        child: Semantics(
          button: true,
          selected: widget.selected,
          enabled: widget.enabled,
          label: widget.label,
          excludeSemantics: true,
          child: Opacity(
            opacity: widget.enabled ? 1 : 0.4,
            child: Container(
              decoration: BoxDecoration(color: background, borderRadius: BorderRadius.circular(6)),
              child: content,
            ),
          ),
        ),
      ),
    );
    final tooltip = widget.tooltip ?? (widget.rail ? widget.label : null);
    return tooltip == null ? item : MacosTooltip(message: tooltip, child: item);
  }
}

/// Панель справа в основной области (расшифровка): либо постоянной ширины, либо свёрнута
/// в полоску с подписью. Сворачивается перетаскиванием за левый край вправо, разворачивается
/// щелчком по полоске или перетаскиванием влево. В узком окне свёрнута сама, пока её не развернут.
class TranscriptPanel extends StatefulWidget {
  const TranscriptPanel({
    super.key,
    required this.layout,
    required this.title,
    this.detail,
    this.trailing,
    this.closed,
    this.header,
    this.searching = false,
    required this.child,
  });

  final PanelLayout layout;

  /// Вместо заголовка — например, строка поиска по расшифровке.
  final Widget? header;

  /// Идёт поиск: панель развёрнута и в узком окне, где сама была бы свёрнута.
  final bool searching;

  /// Свёрнута ли панель сейчас — с учётом узкого окна: под ней показывают то, что без неё
  /// не видно (текущую реплику над плеером).
  final ValueNotifier<bool>? closed;

  /// Заголовок, он же подпись свёрнутой полоски; [detail] — после него в заголовке.
  final String title;
  final String? detail;
  final Widget? trailing;
  final Widget child;

  @override
  State<TranscriptPanel> createState() => _TranscriptPanelState();
}

class _TranscriptPanelState extends State<TranscriptPanel> {
  /// Развёрнута в узком окне, где сама была бы свёрнута.
  bool _openedNarrow = false;

  PanelLayout get _layout => widget.layout;

  bool _narrow(BuildContext context) => MediaQuery.sizeOf(context).width < PanelLayout.stripBelow;

  bool _closed(BuildContext context) =>
      !widget.searching && (_layout.transcriptClosed || (_narrow(context) && !_openedNarrow));

  void _open(BuildContext context) {
    setState(() => _openedNarrow = _narrow(context));
    _layout.setTranscriptClosed(false);
    _layout.save();
  }

  void _close(BuildContext context) {
    if (_narrow(context) && !_layout.transcriptClosed && _openedNarrow) {
      // Свёрнута в узком окне — выбор для широкого окна не меняем.
      setState(() => _openedNarrow = false);
      return;
    }
    _layout.setTranscriptClosed(true);
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _layout,
      builder: (context, _) {
        final closed = _closed(context);
        if (widget.closed case final notifier? when notifier.value != closed) {
          // Не во время сборки: слушатели перестраиваются в следующем кадре.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) notifier.value = _closed(context);
          });
        }
        final theme = MacosTheme.of(context);
        final width = closed ? PanelLayout.stripWidth : PanelLayout.transcriptWidth;
        final Widget body;
        if (closed) {
          body = MacosTooltip(
            message: 'Показать расшифровку',
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => _open(context),
                child: Semantics(
                  button: true,
                  label: 'Показать ${widget.title.toLowerCase()}',
                  excludeSemantics: true,
                  child: Padding(
                    padding: const EdgeInsets.only(top: 64),
                    child: Align(
                      alignment: Alignment.topCenter,
                      child: RotatedBox(
                        quarterTurns: 1,
                        child: Text(
                          widget.title,
                          style: theme.typography.subheadline.copyWith(
                            fontWeight: FontWeight.w600,
                            color: secondaryLabel(context),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
        } else {
          body = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(Gap.group, Gap.small, Gap.small, Gap.related),
                child: widget.header ??
                    Row(
                      children: [
                        // Кнопка — сразу после заголовка, а не у правого края.
                        Flexible(
                          child: Text(
                            [widget.title, ?widget.detail].join(' · '),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.typography.headline,
                          ),
                        ),
                        ?widget.trailing,
                      ],
                    ),
              ),
              Expanded(child: widget.child),
            ],
          );
        }
        return Container(
          width: width,
          decoration: BoxDecoration(
            color: listBackground(context),
            border: Border(left: BorderSide(color: theme.dividerColor)),
          ),
          child: Stack(
            children: [
              Positioned.fill(child: body),
              Positioned(
                left: 0,
                top: 0,
                bottom: 0,
                width: 6,
                child: ResizeHandle(
                  semanticLabel: 'Ширина расшифровки',
                  reverse: true,
                  start: () => width,
                  // Промежуточной ширины нет: уже середины между полоской и панелью — свернуть.
                  onDrag: (w) {
                    final close = w < (PanelLayout.stripWidth + PanelLayout.transcriptWidth) / 2;
                    if (close == _closed(context)) return;
                    if (close) {
                      _close(context);
                    } else {
                      setState(() => _openedNarrow = _narrow(context));
                      _layout.setTranscriptClosed(false);
                    }
                  },
                  onEnd: _layout.save,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Высота полосы с заголовком раздела.
const double pageBandHeight = 68;

/// Отступ заголовка в полосе: ToolBar сам добавляет 8 точек перед заголовком, а текст
/// заголовка должен стоять на одной линии с содержимым страницы (оно — в [Gap.group] от края).
const double pageTitleInset = Gap.group - 8;

/// Полоса окна раздела без своей панели инструментов: заголовок раздела крупно, под ним —
/// подпись, справа — [actions]. Как на макетах: заголовок стоит в полосе, а не под пустой полосой.
/// [divider] — линия под полосой; у страниц без прокрутки под заголовком её нет.
/// [titleWidth] — место под заголовок: кнопкам справа остаётся остальное, лишние уходят в меню ».
ToolBar pageToolBar({
  required String title,
  String? subtitle,
  List<ToolbarItem>? actions,
  bool divider = false,
  double titleWidth = 360,
}) =>
    ToolBar(
      titleWidth: titleWidth,
      // Заголовок — крупно и ниже кнопок окна, как на макетах; полоса выше обычных 52 точек.
      height: subtitle == null ? pageBandHeight : pageBandHeight + 8,
      padding: const EdgeInsets.fromLTRB(pageTitleInset, 4, Gap.related, 4),
      decoration: divider ? null : const BoxDecoration(border: Border()),
      actions: actions,
      title: Builder(
        builder: (context) {
          final typography = MacosTheme.of(context).typography;
          return Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            spacing: Gap.line,
            children: [
              Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: typography.title1.copyWith(fontSize: subtitle == null ? 20 : 18),
              ),
              if (subtitle != null)
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: typography.caption1.copyWith(color: secondaryLabel(context)),
                ),
            ],
          );
        },
      ),
    );
