import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart' show SelectableText;
import 'package:macos_ui/macos_ui.dart';

/// Общие элементы в духе macOS поверх macos_ui: цвета берутся из системной темы
/// (светлая/тёмная) и системного акцентного цвета.

/// Шкала отступов по Apple HIG для macOS: 4 / 8 / 12 / 20.
abstract final class Gap {
  /// Строки текста одного блока (заголовок и подзаголовок).
  static const double line = 2;

  /// Подпись и её элемент.
  static const double tiny = 4;

  /// Связанные элементы: строки списка, кнопка и поле.
  static const double related = 8;

  /// Элементы внутри группы, соседние группы в боковой панели.
  static const double small = 12;

  /// Между группами и разделами, поля окна.
  static const double group = 20;

  /// Отступ строк боковой панели от её краёв.
  static const double sidebarInset = 10;
}

Color secondaryLabel(BuildContext context) => MacosColors.secondaryLabelColor.resolveFrom(context);
Color tertiaryLabel(BuildContext context) => MacosColors.tertiaryLabelColor.resolveFrom(context);
bool isDark(BuildContext context) => MacosTheme.brightnessOf(context) == Brightness.dark;

/// Цвет подсказки в поле ввода. Системный macos_ui пересчитывает по светлой теме,
/// и в тёмной подсказка почти не видна; готовый Color поле не пересчитывает.
TextStyle placeholderStyle(BuildContext context) => TextStyle(color: Color(tertiaryLabel(context).toARGB32()));

/// Скруглённая группа с тонкой рамкой — как блоки в «Системных настройках».
class GroupBox extends StatelessWidget {
  const GroupBox({super.key, required this.child, this.padding = const EdgeInsets.all(Gap.small)});

  final Widget child;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final dark = isDark(context);
    return Container(
      padding: padding,
      decoration: BoxDecoration(
        color: dark ? const Color(0x0FFFFFFF) : const Color(0x08000000),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: dark ? const Color(0x1AFFFFFF) : const Color(0x14000000)),
      ),
      child: child,
    );
  }
}

/// Заголовок раздела над группой.
class SectionHeader extends StatelessWidget {
  const SectionHeader(this.text, {super.key, this.trailing});

  final String text;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: Gap.related),
      child: Row(
        children: [
          Expanded(child: Text(text, style: MacosTheme.of(context).typography.headline)),
          ?trailing,
        ],
      ),
    );
  }
}

enum CalloutKind { info, warning, error }

/// Плашка с иконкой: подсказка, предупреждение или ошибка.
class Callout extends StatelessWidget {
  const Callout({super.key, required this.text, this.kind = CalloutKind.info, this.action});

  final String text;
  final CalloutKind kind;

  /// Кнопка под текстом («Пересоздать заметки»).
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final (color, icon) = switch (kind) {
      CalloutKind.info => (MacosTheme.of(context).primaryColor, CupertinoIcons.info_circle_fill),
      CalloutKind.warning => (MacosColors.systemOrangeColor.resolveFrom(context), CupertinoIcons.exclamationmark_triangle_fill),
      CalloutKind.error => (MacosColors.systemRedColor.resolveFrom(context), CupertinoIcons.xmark_octagon_fill),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: Gap.small, vertical: Gap.related),
      decoration: BoxDecoration(
        color: color.withValues(alpha: isDark(context) ? 0.16 : 0.10),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: MacosIcon(icon, size: 15, color: color),
          ),
          const SizedBox(width: Gap.related),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SelectableText(text, style: MacosTheme.of(context).typography.body),
                if (action != null) ...[const SizedBox(height: Gap.related), action!],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// Маленький спиннер и подпись: «Расшифровка…», «Пишу выжимку…».
class ActivityRow extends StatelessWidget {
  const ActivityRow(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        const ProgressCircle(radius: 7),
        const SizedBox(width: Gap.related),
        Expanded(
          child: Text(
            text,
            style: MacosTheme.of(context).typography.body.copyWith(color: secondaryLabel(context)),
          ),
        ),
      ],
    );
  }
}

/// Индикатор уровня канала: подпись сверху, под ней полоса из делений — зелёных по громкости.
class LevelMeter extends StatelessWidget {
  const LevelMeter({super.key, required this.label, required this.db});

  final String label;

  /// null — канал не пишется; −120 и ниже — тишина.
  final double? db;

  static const _segments = 24;

  @override
  Widget build(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    final fraction = db == null ? 0.0 : (db!.clamp(-60.0, 0.0) + 60) / 60;
    final lit = db != null && db! > -50 ? (fraction * _segments).ceil() : 0;
    final on = MacosColors.systemGreenColor.resolveFrom(context);
    final off = isDark(context) ? const Color(0x24FFFFFF) : const Color(0x14000000);
    return Semantics(
      label: label,
      value: db == null ? 'не пишется' : (db! <= -100 ? 'тишина' : '${db!.round()} дБ'),
      excludeSemantics: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: typography.callout.copyWith(color: secondaryLabel(context)),
          ),
          const SizedBox(height: Gap.tiny + 2),
          Row(
            children: [
              for (var i = 0; i < _segments; i++) ...[
                if (i > 0) const SizedBox(width: 3),
                Expanded(
                  child: Container(
                    height: 5,
                    decoration: BoxDecoration(
                      color: i < lit ? on : off,
                      borderRadius: BorderRadius.circular(1.5),
                    ),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }
}

/// Круглая кнопка записи, как в «Диктофоне»: красный круг — начать, красный квадрат — остановить.
class RecordButton extends StatefulWidget {
  const RecordButton({super.key, required this.recording, required this.onPressed});

  final bool recording;
  final VoidCallback? onPressed;

  @override
  State<RecordButton> createState() => _RecordButtonState();
}

class _RecordButtonState extends State<RecordButton> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onPressed != null;
    final red = MacosColors.systemRedColor.resolveFrom(context);
    final ring = isDark(context) ? const Color(0x59FFFFFF) : const Color(0x33000000);
    return MacosTooltip(
      message: widget.recording ? 'Остановить запись' : 'Начать запись',
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        child: GestureDetector(
          onTapDown: enabled ? (_) => setState(() => _pressed = true) : null,
          onTapCancel: () => setState(() => _pressed = false),
          onTapUp: enabled ? (_) => setState(() => _pressed = false) : null,
          onTap: widget.onPressed,
          child: AnimatedOpacity(
            duration: const Duration(milliseconds: 120),
            opacity: !enabled ? 0.4 : (_pressed ? 0.7 : 1),
            child: Container(
              width: 56,
              height: 56,
              decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: ring, width: 3)),
              alignment: Alignment.center,
              child: AnimatedContainer(
                duration: const Duration(milliseconds: 180),
                curve: Curves.easeOut,
                width: widget.recording ? 22 : 42,
                height: widget.recording ? 22 : 42,
                decoration: BoxDecoration(
                  color: red,
                  borderRadius: BorderRadius.circular(widget.recording ? 5 : 21),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Пауза записи — в паре с [RecordButton], как в «Диктофоне»: такое же кольцо, но меньше;
/// внутри две полоски паузы, а на паузе — красный треугольник «продолжить».
class PauseButton extends StatefulWidget {
  const PauseButton({super.key, required this.paused, required this.onPressed});

  final bool paused;
  final VoidCallback? onPressed;

  @override
  State<PauseButton> createState() => _PauseButtonState();
}

class _PauseButtonState extends State<PauseButton> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onPressed != null;
    final ring = isDark(context) ? const Color(0x59FFFFFF) : const Color(0x33000000);
    final bars = MacosTheme.of(context).typography.body.color ?? const Color(0xFF000000);
    final red = MacosColors.systemRedColor.resolveFrom(context);
    return MacosTooltip(
      message: widget.paused ? 'Продолжить запись' : 'Приостановить запись',
      child: MouseRegion(
        cursor: enabled ? SystemMouseCursors.click : SystemMouseCursors.basic,
        child: GestureDetector(
          onTapDown: enabled ? (_) => setState(() => _pressed = true) : null,
          onTapCancel: () => setState(() => _pressed = false),
          onTapUp: enabled ? (_) => setState(() => _pressed = false) : null,
          onTap: widget.onPressed,
          child: AnimatedOpacity(
            duration: const Duration(milliseconds: 120),
            opacity: !enabled ? 0.4 : (_pressed ? 0.7 : 1),
            child: Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: ring, width: 2.5)),
              alignment: Alignment.center,
              child: AnimatedSwitcher(
                duration: const Duration(milliseconds: 150),
                child: widget.paused
                    // Треугольник чуть правее центра — визуально по центру круга.
                    ? Padding(
                        key: const ValueKey('play'),
                        padding: const EdgeInsets.only(left: 3),
                        child: CustomPaint(size: const Size(14, 16), painter: _PlayTriangle(red)),
                      )
                    : Row(
                        key: const ValueKey('pause'),
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (final i in [0, 1]) ...[
                            if (i > 0) const SizedBox(width: 4),
                            Container(
                              width: 4.5,
                              height: 15,
                              decoration: BoxDecoration(color: bars, borderRadius: BorderRadius.circular(1.5)),
                            ),
                          ],
                        ],
                      ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PlayTriangle extends CustomPainter {
  _PlayTriangle(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()
      ..moveTo(0, 0)
      ..lineTo(size.width, size.height / 2)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(
      path,
      Paint()
        ..color = color
        ..style = PaintingStyle.fill
        ..strokeJoin = StrokeJoin.round,
    );
  }

  @override
  bool shouldRepaint(_PlayTriangle old) => old.color != color;
}

/// Сворачиваемый блок со стрелкой, как раскрывающиеся группы в Finder.
class Disclosure extends StatefulWidget {
  const Disclosure({super.key, required this.title, required this.child, this.initiallyExpanded = false, this.trailing});

  final String title;
  final Widget child;
  final bool initiallyExpanded;

  /// Сразу после заголовка (например, кнопка «Скопировать»); щелчок по нему блок не раскрывает.
  final Widget? trailing;

  @override
  State<Disclosure> createState() => _DisclosureState();
}

class _DisclosureState extends State<Disclosure> {
  late bool _expanded = widget.initiallyExpanded;

  Widget _toggle(Widget child) => MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => setState(() => _expanded = !_expanded),
          child: child,
        ),
      );

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Высота строки — по заголовку (и кнопке, если она есть); пустое место справа её не меняет.
        IntrinsicHeight(
          child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Flexible(
              child: _toggle(
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: Gap.tiny),
                  // По центру строки: рядом может быть кнопка выше текста.
                  child: Align(
                    alignment: Alignment.centerLeft,
                    widthFactor: 1,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      AnimatedRotation(
                        turns: _expanded ? 0.25 : 0,
                        duration: const Duration(milliseconds: 150),
                        child: MacosIcon(CupertinoIcons.chevron_right, size: 12, color: secondaryLabel(context)),
                      ),
                      const SizedBox(width: Gap.tiny),
                      Flexible(child: Text(widget.title, style: MacosTheme.of(context).typography.headline)),
                    ],
                  ),
                  ),
                ),
              ),
            ),
            if (widget.trailing case final trailing?) ...[const SizedBox(width: Gap.tiny), trailing],
            // Пустое место справа тоже раскрывает блок, как раньше вся строка.
            Expanded(child: _toggle(const SizedBox.expand())),
          ],
          ),
        ),
        if (_expanded) Padding(padding: const EdgeInsets.only(top: Gap.related), child: widget.child),
      ],
    );
  }
}

/// Прокручиваемое содержимое страницы с полями как в окнах macOS.
class PageContent extends StatelessWidget {
  const PageContent({super.key, required this.controller, required this.children});

  final ScrollController controller;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return ListView(
      controller: controller,
      padding: const EdgeInsets.all(Gap.group),
      children: children,
    );
  }
}

/// Тема со шрифтом эмодзи про запас: эмодзи собеседников (🦊, 🐻…) — из Apple Color Emoji,
/// если в основном шрифте их нет. macOS подставляет его и сама, но явный запасной шрифт
/// нужен и снимкам для README (там шрифты загружаются вручную, без системной подстановки).
/// DefaultTextStyle не годится: стили macos_ui его не наследуют.
MacosThemeData withEmojiFallback(MacosThemeData theme) {
  final t = theme.typography;
  TextStyle e(TextStyle style) => style.copyWith(fontFamilyFallback: const ['Apple Color Emoji']);
  return theme.copyWith(
    typography: MacosTypography.raw(
      largeTitle: e(t.largeTitle),
      title1: e(t.title1),
      title2: e(t.title2),
      title3: e(t.title3),
      headline: e(t.headline),
      subheadline: e(t.subheadline),
      body: e(t.body),
      callout: e(t.callout),
      footnote: e(t.footnote),
      caption1: e(t.caption1),
      caption2: e(t.caption2),
    ),
  );
}

/// Красная кнопка действия, которое что-то прекращает или удаляет («Остановить», «Удалить»).
/// У PushButton из macos_ui цвет фона — по акцентному цвету темы, а не по `color`.
class DestructiveButton extends StatelessWidget {
  const DestructiveButton({super.key, required this.onPressed, required this.child, this.controlSize = ControlSize.large});

  final VoidCallback? onPressed;
  final Widget child;
  final ControlSize controlSize;

  @override
  Widget build(BuildContext context) => MacosTheme(
        data: MacosTheme.of(context).copyWith(accentColor: AccentColor.red),
        child: PushButton(controlSize: controlSize, onPressed: onPressed, child: child),
      );
}

/// Окно подтверждения с красной главной кнопкой («Удалить», «Сбросить»): MacosAlertDialog
/// принимает только PushButton, а его цвет macos_ui берёт из акцентного цвета темы.
/// «1 вопрос», «3 вопроса», «5 вопросов».
String plural(int n, String one, String few, String many) {
  final word = n % 10 == 1 && n % 100 != 11
      ? one
      : (n % 10 >= 2 && n % 10 <= 4 && (n % 100 < 12 || n % 100 > 14) ? few : many);
  return '$n $word';
}

class DestructiveDialog extends StatelessWidget {
  const DestructiveDialog({super.key, required this.child});

  final MacosAlertDialog child;

  @override
  Widget build(BuildContext context) => MacosTheme(
        data: MacosTheme.of(context).copyWith(accentColor: AccentColor.red),
        child: child,
      );
}

/// Время в тексте («31:05») — синяя метка; по щелчку слушать запись с этого места.
/// Без [onTap] — просто метка: звука нет или слушать неоткуда.
class TimeChip extends StatefulWidget {
  const TimeChip(this.text, {super.key, this.onTap, this.semanticLabel, this.maxWidth});

  final String text;
  final VoidCallback? onTap;

  /// Что делает щелчок — для VoiceOver; по умолчанию «Слушать с [text]».
  final String? semanticLabel;

  /// Не шире — длинная подпись (название встречи) обрезается многоточием.
  final double? maxWidth;

  @override
  State<TimeChip> createState() => _TimeChipState();
}

class _TimeChipState extends State<TimeChip> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    final alpha = (isDark(context) ? 0.25 : 0.12) + (_hovered ? 0.1 : 0);
    final chip = Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: theme.primaryColor.withValues(alpha: alpha),
        borderRadius: BorderRadius.circular(4),
      ),
      constraints: widget.maxWidth == null ? null : BoxConstraints(maxWidth: widget.maxWidth!),
      child: Text(
        widget.text,
        softWrap: false,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.typography.subheadline.copyWith(
          color: theme.primaryColor,
          fontFeatures: const [FontFeature.tabularFigures()],
        ),
      ),
    );
    final onTap = widget.onTap;
    if (onTap == null) return chip;
    return Semantics(
      button: true,
      label: widget.semanticLabel ?? 'Слушать с ${widget.text}',
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(onTap: onTap, child: chip),
      ),
    );
  }
}

/// Серая метка: участник встречи, ответственный за задачу.
class TagChip extends StatelessWidget {
  const TagChip(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
        decoration: BoxDecoration(
          color: isDark(context) ? const Color(0x1FFFFFFF) : const Color(0x0F000000),
          borderRadius: BorderRadius.circular(5),
        ),
        child: Text(
          text,
          softWrap: false,
          style: MacosTheme.of(context).typography.callout.copyWith(color: secondaryLabel(context)),
        ),
      );
}

/// Пустой экран по центру: значок, заголовок, пояснение и, если есть, действие под ним —
/// «Запишите первую встречу», «Задач пока нет».
class EmptyState extends StatelessWidget {
  const EmptyState({super.key, required this.icon, required this.title, this.text, this.children = const []});

  final IconData icon;
  final String title;
  final String? text;

  /// Под пояснением: кнопка, поле, сноска.
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final typography = MacosTheme.of(context).typography;
    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(Gap.group),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              MacosIcon(icon, size: 30, color: tertiaryLabel(context)),
              const SizedBox(height: Gap.small),
              Text(title, textAlign: TextAlign.center, style: typography.title3.copyWith(fontWeight: FontWeight.w600)),
              if (text case final text?) ...[
                const SizedBox(height: Gap.related),
                Text(text, textAlign: TextAlign.center, style: typography.callout.copyWith(color: secondaryLabel(context))),
              ],
              if (children.isNotEmpty) const SizedBox(height: Gap.small),
              ...children,
            ],
          ),
        ),
      ),
    );
  }
}

/// Сноска под пустым экраном: мелко и серым, по центру.
class EmptyStateNote extends StatelessWidget {
  const EmptyStateNote(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: Gap.small),
        child: Text(
          text,
          textAlign: TextAlign.center,
          style: MacosTheme.of(context).typography.caption1.copyWith(color: secondaryLabel(context)),
        ),
      );
}

/// Ссылка в тексте цветом акцента: «Открыть «Мои задачи»». При наведении — подчёркнута.
class LinkButton extends StatefulWidget {
  const LinkButton(this.text, {super.key, required this.onPressed});

  final String text;
  final VoidCallback onPressed;

  @override
  State<LinkButton> createState() => _LinkButtonState();
}

class _LinkButtonState extends State<LinkButton> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = MacosTheme.of(context);
    return Semantics(
      button: true,
      label: widget.text,
      excludeSemantics: true,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          onTap: widget.onPressed,
          child: Text(
            widget.text,
            style: theme.typography.body.copyWith(
              color: theme.primaryColor,
              decoration: _hovered ? TextDecoration.underline : null,
              decorationColor: theme.primaryColor,
            ),
          ),
        ),
      ),
    );
  }
}
