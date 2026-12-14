# Znaika

## Окружение

- выполняй команды из корня проекта на Mac с Apple Silicon. требования и настройка подписи описаны в README.md, раздел "Из исходников"
- проверенная версия - Flutter 3.47.2 stable с Dart 3.13.2. если `flutter` отсутствует в PATH, проверь `~/development/flutter/bin/flutter` и добавь `export PATH="$HOME/development/flutter/bin:$PATH"` в текущий сеанс
- проверь `xcodebuild -version`. если выбраны Command Line Tools, выполни `export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` в том же сеансе, что и сборку
- перед первой сборкой проверь `packages/litert_lm/macos/litert_lm/CLiteRTLM.xcframework/macos-arm64/libCLiteRTLM_mac.dylib` через `file`. ожидается Mach-O arm64. текстовый файл с `version https://git-lfs.github.com/spec/v1` - указатель Git LFS
- если остался указатель, после подтверждения пользователя настрой Git LFS для этого репозитория через `git lfs install --local`, выполни `git lfs pull --include="packages/litert_lm/**/libCLiteRTLM_mac.dylib"` и проверь файл повторно
- для установки зависимостей без обновления версий используй `flutter pub get --enforce-lockfile`. с заполненным кешем можно выполнить `flutter --no-version-check pub get --offline --enforce-lockfile`

## Разработка

- после изменения схемы в `lib/database.dart` запусти `dart run build_runner build`
- после изменений кода запусти `make test` для анализа и тестов. для отдельного файла используй, например, `flutter test test/ui_test.dart`
- запускай обычные тесты без переменных `ZNAIKA_*`. флаг `ZNAIKA_SCREENSHOTS=1` включает режим самопроверки и меняет поведение чата в тестах без модели
- для обновления скриншотов используй `make screenshots`. команда перезаписывает `docs/screenshots`. для проверки без изменения этих файлов работай во временной копии
- `make build` собирает релиз в `build/macos/Build/Products/Release/Znaika.app`. `make run` пересобирает и открывает приложение с обычными данными пользователя

## Изолированная проверка распознавания

сначала проверь запуск релизной сборки на синтетическом WAV с отдельной базой. нужны установленные модели, голос Milena и ffmpeg

```bash
release="$PWD/build/macos/Build/Products/Release/Znaika.app"
tmp=$(mktemp -d /private/tmp/znaika-live.XXXXXX) || exit 1
data="Library/Application Support/local.experiments.znaika"
mkdir -p "$tmp/$data" "$tmp/Library/Caches"
cp -cR "$HOME/$data/models" "$tmp/$data/" || exit 1
say -v Milena -o "$tmp/test.aiff" "Анна подготовит отчет к четвергу. Следующая встреча в понедельник."
ffmpeg -loglevel error -i "$tmp/test.aiff" -ac 1 -ar 16000 -c:a pcm_s16le -af apad=pad_dur=1 "$tmp/test.wav"
znaika_check_live() {
  open -n -g -W --env HOME="$tmp" --env CFFIXED_USER_HOME="$tmp" \
    --env ZNAIKA_LIVE="$tmp/test.wav" --stdout "$tmp/$2.log" --stderr "$tmp/$2.err" "$1" || return 1
  cat "$tmp/$2.log" "$tmp/$2.err"
  grep -q 'SELFTEST live' "$tmp/$2.log"
}
znaika_check_live "$release" live
```

- проверь в журнале пути данных и кеша, текст реплик и итоговую строку `SELFTEST live`. успешный выход `open` сам по себе не подтверждает успех приложения
- для проверки импорта и чата повтори запуск с той же временной папкой и отдельными журналами. замени `ZNAIKA_LIVE` сначала на `ZNAIKA_IMPORT="$tmp/test.wav"`, затем на `ZNAIKA_ASK="Кто готовит отчет и к какому дню?"`
- `cp -cR` создает отдельную копию моделей на APFS. после проверки удали только созданную временную папку. остальные режимы описаны в README.md, раздел "Разработка"

## Если dyld сообщает "different Team IDs"

на Mac без сертификата Apple Development локальная подпись с Hardened Runtime может пройти `codesign --verify`, но при запуске macOS отклоняет LiteRT-LM. для обычного запуска настрой подпись своей командой по README.md и повтори сборку

только для проверки синтетического WAV можно подписать одноразовую копию без Hardened Runtime в том же сеансе. не изменяй оригинал, не распространяй эту копию и не используй ее для реальных записей

```bash
app="$tmp/Znaika.app"
cp -cR "$release" "$app" &&
plutil -replace CFBundleIdentifier -string local.experiments.znaika.check "$app/Contents/Info.plist" &&
mv "$tmp/$data" "$tmp/$data.check" &&
codesign --force --sign - --timestamp=none "$app" &&
codesign --verify --deep --strict "$app" &&
znaika_check_live "$app" check
```
