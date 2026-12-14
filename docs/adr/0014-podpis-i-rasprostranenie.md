# Подпись и раздача без платного Apple Developer

Платного Apple Developer нет, поэтому релизы на GitHub подписаны ad-hoc с hardened runtime и правом `disable-library-validation` (иначе dyld отказывает LiteRT-LM: «different Team IDs») и не нотаризованы: первый запуск разрешают вручную. Сборки из исходников по умолчанию подписываются локально без hardened runtime и запускаются сразу; hardened runtime включается в `Signing.local.xcconfig` вместе со своей командой. Песочница выключена: с ней сложно захватывать системный звук.

## Последствия

В сертификате Apple Development — почта Apple ID автора, поэтому публичные сборки переподписываются ad-hoc (`scripts/build_zip.sh --release`). Без нотаризации macOS может заново спрашивать разрешения на микрофон и системный звук после обновления.
