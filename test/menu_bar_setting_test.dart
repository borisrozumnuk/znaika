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

  test('иконка включена при установке и обновлении, выбор сохраняется вместе с именем', () {
    expect(MenuBarSetting(settings).enabled, isTrue);
    // Обновление с 1.3.0: в настройках есть имя, а выбора про значок нет.
    final name = UserName(settings)..set('Анна');
    final setting = MenuBarSetting(settings);
    expect(setting.enabled, isTrue);
    final changes = <bool>[];
    setting.addListener(() => changes.add(setting.enabled));
    name.set('Ольга');
    setting.set(false);
    expect(UserName(settings).name, 'Ольга');
    name.set('Иван');
    expect(MenuBarSetting(settings).enabled, isFalse);
    setting.set(false);
    setting.set(true);
    expect(MenuBarSetting(settings).enabled, isTrue);
    expect(changes, [false, true]);
  });

  test('сохранение настройки заменяет файл целиком, начатое чтение видит прежние данные', () {
    UserName(settings).set('Анна');
    final before = settings.readAsBytesSync();
    final reader = settings.openSync();
    addTearDown(reader.closeSync);
    MenuBarSetting(settings).set(false);
    expect(reader.readSync(reader.lengthSync()), before);
    expect(MenuBarSetting(settings).enabled, isFalse);
    expect(UserName(settings).name, 'Анна');
  });
}
