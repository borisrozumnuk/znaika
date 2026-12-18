import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'log.dart';

/// Пункт контекстного меню; null в списке — разделитель. [onTap] null — пункт серый.
typedef ContextMenuEntry = ({String label, VoidCallback? onTap});

/// Системное контекстное меню macOS в точке [globalPosition] (канал `znaika/system`,
/// MainFlutterWindow.swift). Выбранный пункт выполняется после закрытия меню.
Future<void> showContextMenu(Offset globalPosition, List<ContextMenuEntry?> entries) async {
  final picked = await (debugContextMenu ?? _native)(globalPosition, entries);
  if (picked == null || picked < 0 || picked >= entries.length) return;
  entries[picked]?.onTap?.call();
}

/// Для тестов: вместо системного меню — номер «выбранного» пункта.
@visibleForTesting
Future<int?> Function(Offset position, List<ContextMenuEntry?> entries)? debugContextMenu;

const _channel = MethodChannel('znaika/system');

Future<int?> _native(Offset position, List<ContextMenuEntry?> entries) async {
  try {
    return await _channel.invokeMethod<int>('contextMenu', {
      'x': position.dx,
      'y': position.dy,
      'items': [
        for (final entry in entries)
          entry == null ? {'separator': true} : {'label': entry.label, 'enabled': entry.onTap != null},
      ],
    });
  } on PlatformException catch (e) {
    logLine('Контекстное меню не открылось: $e');
    return null;
  } on MissingPluginException {
    return null;
  }
}

/// Правый щелчок или щелчок с Control по [child] — контекстное меню [entries]
/// (строится в момент щелчка). [onMenu] — меню открыто (true) и закрыто (false):
/// строка подсвечивает рамкой, к чему относится меню, как в Finder.
class ContextMenuRegion extends StatelessWidget {
  const ContextMenuRegion({super.key, required this.entries, required this.child, this.onMenu});

  final List<ContextMenuEntry?> Function() entries;
  final ValueChanged<bool>? onMenu;
  final Widget child;

  Future<void> _open(Offset position) async {
    onMenu?.call(true);
    try {
      // Системное меню держит цикл событий, пока открыто: сначала кадр с обведённой строкой.
      if (onMenu != null) await WidgetsBinding.instance.endOfFrame;
      await showContextMenu(position, entries());
    } finally {
      onMenu?.call(false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      // Щелчок с Control в macOS — тоже контекстное меню; обычный щелчок дочернего
      // виджета при этом всё равно сработает, поэтому строки проверяют [controlClick].
      onPointerDown: (event) {
        final secondary = event.buttons == kSecondaryMouseButton;
        if (secondary || controlClick()) _open(event.position);
      },
      child: child,
    );
  }
}

/// Нажат Control: щелчок — это вызов контекстного меню, а не обычный щелчок.
bool controlClick() => HardwareKeyboard.instance.isControlPressed;
