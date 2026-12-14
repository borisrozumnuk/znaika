import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:znaika/app_globals.dart';
import 'package:znaika/external_profile.dart';
import 'package:znaika/model_manager.dart';
import 'package:znaika/model_manifest.dart';
import 'package:znaika/summary_models.dart';

void main() {
  late Directory root;

  setUpAll(() async {
    root = await Directory.systemTemp.createTemp('summary_models');
    modelManager = ModelManager(Directory('${root.path}/models'));
    await modelManager.check();
  });

  tearDownAll(() => root.delete(recursive: true));

  test('выбор сохраняется в settings.json и становится моделью для загрузки', () {
    final file = File('${root.path}/settings.json');
    final choice = SummaryModelChoice(file);
    expect(choice.chosen, gemmaE4b);

    choice.select(gemmaE2b);
    expect(SummaryModelChoice(file).chosen, gemmaE2b);
    expect(modelManager.requiredPackages.last, gemmaE2b.package);
    // Ничего не скачано — заметки дождутся выбранной.
    expect(choice.effective, gemmaE2b);
  });

  test('рекомендация по памяти: выбор по умолчанию, но не поверх выбора пользователя', () {
    expect(recommendedSummaryModel(16 << 30), gemmaE4b);
    expect(recommendedSummaryModel(8 << 30), gemmaE2b);

    final fresh = SummaryModelChoice(File('${root.path}/fresh.json'));
    fresh.recommend(gemmaE2b);
    expect(fresh.chosen, gemmaE2b);
    expect(fresh.recommended, gemmaE2b);

    final saved = File('${root.path}/saved.json')..writeAsStringSync('{"summaryModel": "${gemmaE2b.id}"}');
    final user = SummaryModelChoice(saved)..recommend(gemmaE4b);
    expect(user.chosen, gemmaE2b);
  });

  test('выбранная модель убрана из списка (Qwen3 4B в 1.0.0–1.0.3) — снова рекомендованная', () {
    final saved = File('${root.path}/dropped.json')..writeAsStringSync('{"summaryModel": "llm-qwen3-4b"}');
    final user = SummaryModelChoice(saved)..recommend(gemmaE2b);
    expect(user.chosen, gemmaE2b);
  });

  test('испорченный settings.json — основная модель', () {
    final file = File('${root.path}/broken.json')..writeAsStringSync('{не json');
    expect(SummaryModelChoice(file).chosen, gemmaE4b);
  });

  test('у моделей для заметок разные файлы и пакеты', () {
    expect(summaryModels.map((m) => m.file).toSet(), hasLength(summaryModels.length));
    expect(allPackages.map((p) => p.id).toSet(), hasLength(allPackages.length));
    expect(allPackages, containsAll([for (final m in summaryModels) m.package]));
    expect(modelManager.stateOf(gemmaE2b.package).status, PackageStatus.missing);
  });

  test('все модели качаются по HTTPS с закреплённой версии и с SHA-256', () {
    for (final p in allPackages) {
      for (final f in p.files) {
        expect(Uri.parse(f.url).scheme, 'https', reason: f.url);
        expect(f.sha256, matches(RegExp(r'^[0-9a-f]{64}$')), reason: f.path);
        if (f.url.contains('huggingface.co')) {
          expect(f.url, matches(RegExp(r'/resolve/[0-9a-f]{40}/')), reason: 'версия не закреплена: ${f.url}');
        }
      }
    }
  });

  test('после перезапуска посреди загрузки — продолжать сразу; ничего не скачано — ждать', () async {
    final dir = await Directory.systemTemp.createTemp('resume');
    addTearDown(() => dir.delete(recursive: true));
    final fresh = ModelManager(dir);
    await fresh.check();
    expect(fresh.shouldResume, isFalse);

    await File('${dir.path}/silero_vad.onnx.part').writeAsBytes(List.filled(1024, 0));
    final resumed = ModelManager(dir);
    await resumed.check();
    expect(resumed.shouldResume, isTrue);
  });

  const draft = ExternalProfile(
    name: 'Офис',
    url: 'https://office.example/gateway/v2/chat?api=1&x=a%2Fb',
    apiKey: 'test-secret',
    model: 'large-1',
  );

  test('сохранение профиля не меняет локальную модель и другие настройки', () {
    final file = File('${root.path}/profile.json')
      ..writeAsStringSync('{"summaryModel":"${gemmaE2b.id}","volume":3}');
    final profile = SummaryModelChoice(file).saveProfile(draft);
    expect(profile.id, isNotEmpty);

    final restored = SummaryModelChoice(file)..recommend(gemmaE4b);
    expect(restored.chosen, gemmaE2b);
    expect(restored.external, isNull);
    final saved = restored.profiles.single;
    expect(saved.id, profile.id);
    expect(saved.name, 'Офис');
    expect(saved.model, 'large-1');
    expect(saved.url, draft.url);
    expect(saved.apiKey, 'test-secret');
    expect(jsonDecode(file.readAsStringSync())['volume'], 3);
  });

  test('только после согласия можно начать без Gemma и продолжить после перезапуска', () {
    final file = File('${root.path}/external.json');
    final choice = SummaryModelChoice(file)..select(gemmaE2b);
    final profile = choice.saveProfile(draft);
    expect(choice.selectExternal(profile), isFalse);
    expect(choice.external, isNull);
    expect(choice.ready, isFalse);
    expect(modelManager.requiredPackages.last, gemmaE2b.package);

    expect(choice.selectExternal(profile, consent: true), isTrue);
    expect(choice.ready, isTrue);
    expect(modelManager.requiredPackages, basePackages);
    final restored = SummaryModelChoice(file)..recommend(gemmaE4b);
    expect(restored.name, 'Офис');
    expect(restored.external?.id, profile.id);
    expect(restored.ready, isTrue);
    expect(modelManager.totalSize, vadPackage.size + asrPackage.size + speakersPackage.size);
    expect(modelManager.summaryPackage, isNull);

    restored.select(gemmaE2b);
    expect(restored.external, isNull);
    expect(modelManager.summaryPackage, gemmaE2b.package);
    expect(SummaryModelChoice(file).selectExternal(profile), isTrue);
  });

  test('при изменении адреса требуется новое согласие для этого профиля', () {
    final file = File('${root.path}/approval.json');
    final choice = SummaryModelChoice(file);
    final first = choice.saveProfile(draft);
    choice.selectExternal(first, consent: true);
    final second = choice.saveProfile(draft);
    expect(choice.selectExternal(second), isFalse);
    expect(choice.external?.id, first.id);

    final updated = first.copyWith(name: 'Работа', apiKey: '', model: 'small-1');
    choice.saveProfile(updated);
    final restored = SummaryModelChoice(file);
    expect(restored.external?.name, 'Работа');
    expect(restored.external?.apiKey, '');
    expect(restored.external?.model, 'small-1');

    final moved = updated.copyWith(url: '${draft.url}&v=2');
    expect(() => restored.saveProfile(moved), throwsStateError);
    expect(SummaryModelChoice(file).external?.url, draft.url);
    restored.saveProfile(moved, consent: true);
    expect(SummaryModelChoice(file).external?.url, moved.url);
    restored.select(gemmaE2b);
    restored.saveProfile(updated);
    final again = SummaryModelChoice(file);
    expect(again.selectExternal(updated), isFalse);
    expect(again.selectExternal(moved, consent: true), isFalse);
  });

  test('согласие относится к конечному адресу, включая параметры запроса', () {
    final file = File('${root.path}/endpoint.json');
    const base = 'https://api.z.ai/api/paas/v4';
    const endpoint = '$base/chat/completions';
    final choice = SummaryModelChoice(file);
    final profile = choice.saveProfile(draft.copyWith(url: base));
    choice.selectExternal(profile, consent: true);
    expect(SummaryModelChoice(file).external?.url, base);
    choice.saveProfile(profile.copyWith(url: endpoint));
    expect(SummaryModelChoice(file).external?.url, endpoint);
    expect(() => choice.saveProfile(profile.copyWith(url: '$base?x=1')), throwsStateError);

    // ранее приложение отправляло данные на введенный URL без суффикса
    file.writeAsStringSync(jsonEncode({
      'summaryModel': profile.id,
      'externalProfiles': [{...profile.toJson(), 'approvedUrl': base}],
    }));
    final restored = SummaryModelChoice(file);
    expect(restored.external, isNull);
    expect(restored.selectExternal(restored.profiles.single), isFalse);
  });

  test('для сохранения нужны название, модель и базовый HTTP(S) URL', () {
    final choice = SummaryModelChoice(File('${root.path}/invalid.json'));
    for (final profile in [
      draft.copyWith(name: ' '),
      draft.copyWith(model: ''),
      for (final url in ['api/chat', 'ftp://api', 'https://', 'https://bad host', 'https://host:70000', 'https://host#fragment'])
        draft.copyWith(url: url),
    ]) {
      expect(() => choice.saveProfile(profile), throwsArgumentError);
    }
    expect(choice.profiles, isEmpty);
  });

  test('предупреждение об HTTP требуется для удаленного сервера, включая адреса LAN', () {
    for (final host in ['localhost', '127.0.0.1', '127.12.34.56', '[::1]']) {
      expect(draft.copyWith(url: 'http://$host:8080/chat').insecure, isFalse);
    }
    expect(draft.insecure, isFalse);
    expect(draft.copyWith(url: 'http://192.168.0.3').insecure, isTrue);
    expect(draft.copyWith(url: 'http://localhost.example').insecure, isTrue);
  });

  test('удалить профиль с ключом можно только после переключения', () {
    final file = File('${root.path}/delete.json');
    final choice = SummaryModelChoice(file);
    final saved = choice.saveProfile(draft);
    choice.selectExternal(saved, consent: true);
    expect(choice.deleteProfile(saved), isFalse);
    expect(SummaryModelChoice(file).external?.id, saved.id);
    choice.select(gemmaE2b);
    expect(choice.deleteProfile(saved), isTrue);
    expect(choice.hasConsent(saved), isFalse);
    expect(file.readAsStringSync(), isNot(contains('test-secret')));
    expect(SummaryModelChoice(file).profiles, isEmpty);
  });

  test('смена получателя сохраняет загрузку Gemma для уже начатой встречи', () async {
    final choice = SummaryModelChoice(File('${root.path}/processing.json'))..select(gemmaE2b);
    final profile = choice.saveProfile(draft);
    final starting = modelManager.start();
    try {
      await choice.keepDownloadFor(choice.effective, () async {
        expect(choice.selectExternal(profile, consent: true), isTrue);
        expect(modelManager.requiredPackages, basePackages);
        expect(modelManager.stateOf(gemmaE2b.package).status, PackageStatus.queued);
      });
    } finally {
      modelManager.pause();
    }
    await starting;
  });

  test('выбор внешней модели убирает Gemma из очереди еще до запуска загрузчика', () async {
    final choice = SummaryModelChoice(File('${root.path}/switch.json'));
    final profile = choice.saveProfile(draft);
    choice.select(gemmaE2b);
    final starting = modelManager.start();
    try {
      expect(modelManager.stateOf(gemmaE2b.package).status, PackageStatus.queued);
      expect(choice.selectExternal(profile, consent: true), isTrue);
      expect(modelManager.stateOf(gemmaE2b.package).status, PackageStatus.missing);
      expect(modelManager.stateOf(vadPackage).status, PackageStatus.queued);
    } finally {
      modelManager.pause();
    }
    await starting;
    expect(modelManager.downloading, isFalse);
  });
}
