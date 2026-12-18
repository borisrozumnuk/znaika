import 'dart:async';

import 'package:flutter/services.dart';

import 'app_globals.dart';
import 'log.dart';
import 'recorder_controller.dart';

/// Значок Znaika в строке меню macOS (канал `znaika/menuBar`, RecordingMenuBar.swift):
/// знак справа — состояние записи, подсказка — длительность, в меню — начать, пауза
/// и остановить (ниже нативная часть добавляет «Открыть Znaika» и «Завершить Znaika»). Команды идут в тот же [RecorderController], что и у окна, и не меняют
/// открытый экран (docs/spec/menu-bar-recording.md).
class RecordingMenuBar {
  RecordingMenuBar(this.recorder, {bool requestPermission = false}) {
    _channel.setMethodCallHandler(_select);
    recorder.addListener(_show);
    recorder.elapsed.addListener(_tick);
    _warnings = recorder.silenceWarnings.listen((_) {
      _notify('Долгая тишина', 'Ещё минута тишины, и запись остановится.');
    });
    _show();
    if (requestPermission) _requestPermission();
  }

  bool _permissionRequested = false;

  /// Разрешение на уведомления о тишине: при включении значка или, если он включён
  /// по умолчанию, в начале первой записи. macOS спросит, только если ещё не знает ответа.
  void _requestPermission() {
    if (_permissionRequested) return;
    _permissionRequested = true;
    _send('requestPermission');
  }

  final RecorderController recorder;
  static const _channel = MethodChannel('znaika/menuBar');
  // Номер показанного меню: выбор из старого меню не выполняется. Общий для всех
  // подключений — после повторного подключения состояние записи могло остаться тем же.
  static int _lastVersion = 0;
  late int _version;
  late int _revision;
  late final StreamSubscription<void> _warnings;
  bool _disposed = false;

  Future<void> _select(MethodCall call) async {
    if (call.method != 'select') return;
    if (call.arguments case {'action': String action, 'version': int version}) {
      if (version != _version) return;
      switch (action) {
        case 'start':
          final result = await recorder.start(revision: _revision, templateId: noteTemplates.defaultTemplate.id);
          if (result.error case final error?) _notify('Не удалось начать запись', error);
        case 'pause':
          await recorder.pause(revision: _revision);
        case 'resume':
          await recorder.resume(revision: _revision);
        case 'stop':
          await recorder.stop(revision: _revision, open: false);
      }
    }
  }

  void _notify(String title, String body) {
    if (_disposed) return;
    _send('notify', {'title': title, 'body': body});
  }

  Future<void> _send(String method, [Object? arguments]) async {
    try {
      await _channel.invokeMethod<void>(method, arguments);
    } on PlatformException catch (error) {
      logLine('Строка меню, $method: ${error.code}');
    } on MissingPluginException {
      // Нет нативной части (тесты) — управление остаётся в окне.
    }
  }

  String get _tooltip {
    if (!recorder.recording) return 'Znaika';
    final state = recorder.paused ? 'пауза' : 'идёт запись';
    final time = recorder.elapsed.value;
    String two(int n) => n.toString().padLeft(2, '0');
    return 'Znaika — $state ${two(time.inHours)}:${two(time.inMinutes % 60)}:${two(time.inSeconds % 60)}';
  }

  void _tick() {
    if (recorder.status == RecorderStatus.recording) _send('tooltip', _tooltip);
  }

  void _show() {
    if (recorder.recording) _requestPermission();
    _version = ++_lastVersion;
    _revision = recorder.revision;
    _send('show', {
      'version': _version,
      'state': recorder.status.name,
      'tooltip': _tooltip,
      'items': [
        _item('Начать новую запись', 'start', recorder.canStart),
        if (recorder.paused)
          _item('Продолжить', 'resume', recorder.canResume)
        else
          _item('Пауза', 'pause', recorder.canPause),
        _item('Остановить', 'stop', recorder.canStop),
      ],
    });
  }

  Map<String, Object> _item(String label, String action, bool enabled) => {
    'label': label,
    'action': action,
    'enabled': enabled,
  };

  void dispose() {
    _disposed = true;
    _channel.setMethodCallHandler(null);
    recorder.removeListener(_show);
    recorder.elapsed.removeListener(_tick);
    _warnings.cancel();
    _send('hide');
  }
}
