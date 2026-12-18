import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:znaika/log.dart';

void main() {
  tearDown(() => logFileOverride = null);

  test('под flutter test журнал пользователя не пополняется', () {
    final userLog = File('${Platform.environment['HOME']}/Library/Logs/Znaika/znaika.log');
    final before = userLog.existsSync() ? userLog.lengthSync() : -1;
    logLine('запись из теста');
    expect(userLog.existsSync() ? userLog.lengthSync() : -1, before);
  });

  test('журнал пишется в заданный файл', () {
    final dir = Directory.systemTemp.createTempSync('znaika_log');
    addTearDown(() => dir.deleteSync(recursive: true));
    logFileOverride = File('${dir.path}/logs/znaika.log');
    logLine('первая');
    logLine('вторая');
    final lines = logFileOverride!.readAsLinesSync();
    expect(lines, hasLength(2));
    expect(lines.last, endsWith(' вторая'));
  });
}
