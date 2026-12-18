import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:znaika/menu_bar_setting.dart';
import 'package:znaika/user_name.dart';

void main() {
  late File settings;

  setUp(() {
    final dir = Directory.systemTemp.createTempSync('menu_bar_setting_test');
    addTearDown(() => dir.delete(recursive: true));
    settings = File('${dir.path}/settings.json');
  });

  test('иконка выключена при установке и обновлении, выбор сохраняется вместе с именем', () {
    expect(MenuBarSetting(settings).enabled, isFalse);
    final name = UserName(settings)..set('Анна');
    final setting = MenuBarSetting(settings);
    expect(setting.enabled, isFalse);
    final changes = <bool>[];
    setting.addListener(() => changes.add(setting.enabled));
    name.set('Ольга');
    setting.set(true);
    expect(UserName(settings).name, 'Ольга');
    name.set('Иван');
    expect(MenuBarSetting(settings).enabled, isTrue);
    setting.set(true);
    setting.set(false);
    expect(MenuBarSetting(settings).enabled, isFalse);
    expect(changes, [true, false]);
  });

  test('сохранение настройки заменяет файл целиком, начатое чтение видит прежние данные', () {
    UserName(settings).set('Анна');
    final before = settings.readAsBytesSync();
    final reader = settings.openSync();
    addTearDown(reader.closeSync);
    MenuBarSetting(settings).set(true);
    expect(reader.readSync(reader.lengthSync()), before);
    expect(MenuBarSetting(settings).enabled, isTrue);
    expect(UserName(settings).name, 'Анна');
  });
}
