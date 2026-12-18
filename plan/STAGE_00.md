# Этап 0. Фундамент

**Цель:** репозиторий в `C:\dev\mnemos`, инструменты установлены, пустое приложение собирается на всех пяти платформах в CI и умеет вызвать TDLib и libsodium.

**Объём:** M (было S; пересмотрено 14.12.2026 по ревью: кросс-сборка TDLib под шесть целей, включая wasm). **Сессии:** 0a (переезд, инструменты, репозиторий, каркас, libsodium), 0b (TDLib в CI и в приложении).

**Прочитать перед началом:** `docs/DEV_PLAN.md` (разделы 1–2), `docs/MNEMOS_REQUIREMENTS.md` (раздел 2 «Платформы и стек»).

**Что нужно от пользователя:**
- подтвердить создание публичного репозитория `NotoBoto/mnemos` на GitHub и первый push;
- телефон по USB для проверки APK (в конце 0b).

---

## Сессия 0a

### 1. Переезд в `C:\dev\mnemos`

Выполнено 14.12.2026 сессией планирования: папка создана, документы скопированы, сделан первый коммит, создан репозиторий на GitHub с защитами. Сессии 0a осталось: удалить старую папку планирования (после «да» пользователя) и перенести память Claude.

- [x] Создать `C:\dev\mnemos` со структурой:
  - `docs/` ← `MNEMOS_REQUIREMENTS.md`, `CRYPTO_SPEC.md`, `INDEX_SYNC_SPEC.md`, `SHARING_SPEC.md`, `DEV_PLAN.md`, `REVIEW.md`;
  - `plan/` ← `README.md`, `PROGRESS.md`, `STAGE_*.md`;
  - `CLAUDE.md` в корень.
- [x] Исправить ссылки между документами на новые пути (`docs/…`, `plan/…`).
- [x] В старой папке оставить только `README.md`: «Проект переехал в C:\dev\mnemos». Остальное удалить **после** того, как копия проверена (сравнить хэши файлов). Перед удалением спросить пользователя.
- [x] Перенести память Claude: скопировать содержимое папки памяти старого проекта (`%USERPROFILE%\.claude\projects\<старая папка>\memory\`) в папку памяти нового проекта (`%USERPROFILE%\.claude\projects\C--dev-mnemos\memory\`), поправить пути в заметках.
- [x] Сказать пользователю, что дальше сессии запускаются из `C:\dev\mnemos`.

### 2. Инструменты

- [x] Flutter stable: `git clone https://github.com/flutter/flutter.git -b stable C:\dev\flutter`, добавить `C:\dev\flutter\bin` в PATH пользователя. Записать версию Flutter и Dart в `PROGRESS.md`.
- [x] `JAVA_HOME` = `C:\Program Files\Android\Android Studio\jbr` (JDK 17+; в PATH сейчас Java 8 — не годится для Gradle).
- [x] `flutter config --android-sdk %LOCALAPPDATA%\Android\Sdk`, `flutter doctor --android-licenses`.
- [x] Node.js LTS (для веб-страницы получателя на TypeScript; решено 14.12.2026, вопрос В4 ревью). Записать версию в `PROGRESS.md`.
- [x] `flutter doctor -v`: зелёные Android toolchain, Visual Studio (Desktop development with C++), Chrome (для проверки веб-страницы). Недостающие компоненты VS доставить через установщик VS (спросить пользователя, если нужны права администратора).
- [x] Проверить, что в Android SDK есть NDK и CMake нужных Flutter версий (Flutter скачает сам при первой сборке).

### 3. Репозиторий

- [x] `git init`, ветка `main`. `.gitignore`: Flutter/Dart, Android, Xcode, CMake-сборки, `secrets/`, `*.jks`, `*.keystore`, `tdlib-data/`, `*.sqlite`, `*.db`, логи.
- [x] `LICENSE` — полный текст GPL-3.0. `README.md` (кратко, на английском и русском): что это, статус «в разработке», что использует Telegram API, ссылка на спецификации.
- [x] `CONTRIBUTING.md` (решено 14.12.2026): сообщения об ошибках принимаются, внешние pull request с кодом — нет; форки обязаны использовать свой `api_id`. Соавторов в репозитории нет, пушит только владелец. Если GitHub позволяет ограничить pull request только соавторами, предложить пользователю включить это (настройка репозитория — только после его «да»).
- [x] `.gitattributes` (LF для исходников, бинарники как binary).
- [x] `docs/INVARIANTS.md` (добавлено 14.12.2026 по ревью): 20–30 правил «никогда нельзя» из спецификаций — данные не теряются молча, применение операций зависит только от журнала, ключи и личные данные не попадают в логи и коммиты, формат после заморозки меняется только новой версией и т.д. Каждое правило ссылается на раздел спецификации.
- [x] `test_accounts.json` (сначала `secrets/` в `.gitignore`; с этапа 2d — в `%MNEMOS_SECRETS%` вне репозитория, `plan/README.md`, раздел 4): белый список `user_id` тестовых аккаунтов; «Лаборатория» и утилита отказываются работать с другими. Схема — `tools/test_accounts.example.json`; `user_id` тестового аккаунта пользователя пока 0 (узнать при первом входе, этап 1).
- [x] Поиск секретов: `gitleaks` как pre-commit и в CI (secret scanning и push protection на GitHub уже включены 14.12.2026).
- [x] С согласия пользователя: `gh repo create NotoBoto/mnemos --public --source . --remote origin`, описание репозитория. Push — тоже после «да».
- [x] Решено пользователем 14.12.2026:
  - почта в коммитах — обычный gmail пользователя (как в других его репозиториях), отдельный адрес не настраивать;
  - **ветка на этап + PR:** каждая сессия работает в ветке `stage-NN-…` (например, `stage-00a-foundation`), в `main` — только через pull request с зелёным CI и после сессии-ревьюера; ~~сливает пользователь или Claude по его «да»~~ — устарело: с 14.12.2026 слияние без «да» при условиях `plan/README.md`, шаг 7 (ветки `claude/…` из worktree приложения не запускают CI на push — CI идёт на PR);
  - защита на GitHub (после «да» на изменение настроек): secret scanning + push protection; правило для `main` — запрет force-push и удаления, слияние только через PR с зелёными обязательными проверками CI (без обязательного одобрения: владелец один); Dependabot alerts (без автоматических PR); запрет PR от не-соавторов, если GitHub это позволяет; Wiki и Projects выключить.
- [x] Перед первым push — проверка всех файлов на личные данные (пути с именем пользователя Windows, модель телефона, почта кроме git-автора, номера) и секреты (`gitleaks`); найденное убрать или обобщить.

### 4. Каркас монорепозитория (Dart pub workspaces)

```
pubspec.yaml                 # корневой workspace (Dart ≥ 3.6): workspace: [packages/*, app]
analysis_options.yaml        # общие правила (flutter_lints + строгие типы)
packages/mnemos_core/        # dart create -t package; БЕЗ зависимости от Flutter
packages/mnemos_tdlib/       # flutter create -t plugin_ffi --platforms android,ios,windows,macos,linux
packages/mnemos_ui/          # flutter create -t package
app/                         # flutter create --org io.github.notoboto --project-name mnemos --platforms android,ios,windows,macos,linux
web/                         # TypeScript (npm + esbuild/Vite), НЕ Flutter: веб-страница получателя (решено 14.12.2026)
test-corpus/                 # корпус совместимости (пока пустой)
tools/                       # служебные скрипты
.github/workflows/
```

- [x] Создать пакеты, подключить workspace, `dart pub get` из корня проходит.
- [x] `app`: `applicationId io.github.notoboto.mnemos`, `minSdk 26`; iOS deployment target 15.0; macOS ~~11.0~~ **12.0** (Flutter 3.50 сам поднимает 11.0 до 12.0; требования поправлены 14.12.2026). Имя приложения «Mnemos».
- [x] В `mnemos_core` правило: криптография и форматы **без `dart:io`** (чистота ядра и тестов; веб-страница на TypeScript проверяется теми же тестовыми векторами). Всё, что требует `dart:io`, — в отдельных файлах с условным импортом. Записать правило в `packages/mnemos_core/README.md`.

### 5. libsodium

- [x] ~~`app`: пакет `sodium_libs`~~ — снят с поддержки; вместо него `sodium` 4.x, который сам собирает libsodium из вложенных исходников через build hook (решено 14.12.2026, сессия 0a). `web`: `libsodium-wrappers-sumo` из npm (в сборке sumo есть Argon2id), версия закреплена в `package-lock.json`.
- [x] `mnemos_core`: пакет `sodium` (чистый Dart, интерфейс `SodiumSumo` — Argon2id есть только в sumo). Ядро получает готовый объект снаружи и не знает, откуда он взялся.
- [x] ~~Скрипт `tools/fetch_libsodium.ps1`~~ не нужен: `sodium` 4.x собирает libsodium сам (на Windows — MSVC; для Android на Windows нужны bash из Git и `make`). Вместо него `tools/verify_libsodium.sh` проверяет **подпись minisign** вложенного в пакет архива исходников ключом libsodium (запускается в CI). Было: для `dart test` ядра на Windows нужна `libsodium.dll`: скрипт `tools/fetch_libsodium.ps1` скачивает официальный релиз с `download.libsodium.org`, **проверяет подпись minisign** (публичный ключ libsodium зашит в скрипт) и кладёт DLL в `packages/mnemos_core/test/native/` (в `.gitignore`). В CI на Linux — `apt install libsodium-dev`.
- [x] Проверочный тест в ядре: шифрование и расшифровка `crypto_aead_xchacha20poly1305_ietf`, `crypto_pwhash` с малыми параметрами.

### 6. Drift + SQLCipher (только подключить)

- [x] `app`: `drift` + `sqlite3` 3.x c `hooks: user_defines: sqlite3: source: sqlcipher` в корневом `pubspec.yaml` (`sqlcipher_flutter_libs` снят с поддержки, решено 14.12.2026); проверка `PRAGMA cipher_version` на Windows и Android (обе показывают SQLCipher 4.21.0 community, 14.12.2026).
- [x] Для тестов ядра — `sqlite3` в памяти. Отличие от плана: настройка hooks общая на workspace, поэтому и в тестах ядра SQLCipher (без ключа ведёт себя как обычная SQLite).

### 7. Экран-заглушка приложения

- [x] Один экран: «Mnemos», версии libsodium, SQLCipher, TDLib (TDLib появится в 0b, пока «—»), результат проверки шифрования «ок».
- [x] Сборка и запуск на Windows (`flutter build windows` → exe показывает libsodium 1.0.22, SQLCipher 4.21.0, «Шифрование: ок»).

---

## Сессия 0b — TDLib

### 8. Сборка TDLib в CI (`.github/workflows/tdlib.yml`)

- [x] Файл `tools/tdlib.version` с **закреплённым коммитом** TDLib (последний стабильный тег на момент работы; проверить на github.com/tdlib/td). Изменение файла запускает пересборку. *Сделано: 1.8.71, `b04fce4`.*
- [x] Задания (по официальной инструкции tdlib.github.io/td/build.html и примерам в `example/`):

| Платформа | Машина | Как | Результат |
|---|---|---|---|
| Android arm64-v8a, armeabi-v7a, x86_64 | ubuntu-latest | `example/android/` (сборка OpenSSL + TDLib с NDK) | `libtdjson.so` по ABI |
| Windows x64 | windows-latest | vcpkg (openssl, zlib, gperf), CMake, MSVC | `tdjson.dll` + зависимые DLL (libcrypto, libssl, zlib) — *сделано иначе: триплет `x64-windows-static-md`, одна `tdjson.dll` без зависимых DLL* |
| Linux x64 | ubuntu-22.04 (минимальная glibc из требований) | apt (libssl-dev, zlib1g-dev, gperf), CMake, clang | `libtdjson.so` |
| macOS universal | macos-latest | `example/ios/` (Python-Apple-support OpenSSL) | `libtdjson.dylib` — *сделано иначе: фреймворк в том же `tdjson.xcframework`, что и iOS* |
| iOS device + simulator | macos-latest | то же | `tdjson.xcframework` |
| Web (tdweb) | ubuntu-latest | `example/web/` (emsdk той версии, что требует TDLib) | `tdweb` (js + wasm) |

- [x] Кэш по хэшу `tdlib.version`: повторно не собирать. *Ключ кэша — id входов сборки цели (`tools/tdlib/inputs.sh`: `tdlib.version`, `common.sh`, `build-<цель>.sh`, `deps.sh`, `package.sh`, `runners.txt`, тексты лицензий). Кэш ветки `stage-*` не виден `main` и PR, поэтому при промахе кэша цель берётся из пре-релиза (`tools/tdlib/from-release.sh`), если её входы совпадают с `tools/tdlib.inputs` и SHA-256 — с `tools/tdlib.sha256`; иначе собирается. Полная сборка — одна на изменение входов цели.*
- [x] Результат публикуется как **пре-релиз GitHub** `tdlib-<коммит>` с архивами по платформам и `SHA256SUMS`. Создание релиза — после «да» пользователя (это публикация). *Сделано: `tdlib-b04fce4`, суммы закоммичены в `tools/tdlib.sha256`, входы — в `tools/tdlib.inputs`. 15.12.2026 перевыпущен как `tdlib-b04fce4-r2` (OpenSSL 3.5.10 для Android и веба, запуск 49565734299), 15.12.2026 — `tdlib-b04fce4-r3` (Apple с OpenSSL 3.5.10, запуск 49622455955).*
- [x] **Порядок перевыпуска TDLib** (шапка `tdlib.yml`): новый коммит TDLib или новые скрипты при том же коммите дают новые id входов → сборка → **новый** пре-релиз (`tdlib-<коммит>` или `tdlib-<коммит>-r<N>`) после «да» пользователя → коммит сумм, id и строки `release <тег>` в `tools/tdlib.inputs`. Существующий релиз никогда не перезаписывается. Образ раннера и версии пакетов в id не входят: для них — ручной запуск с `ignore_cache` и `force_build`.
- [x] Время сборок записать в `PROGRESS.md` (это важно для лимитов и терпения).

### 9. Плагин `mnemos_tdlib`

- [x] ~~`tools/fetch_tdlib.ps1` /~~ `.sh` (на Windows — из Git Bash, отдельный `.ps1` не нужен): скачать архивы из релиза `tdlib-<коммит>`, проверить SHA256, разложить:
  - Android: `packages/mnemos_tdlib/android/src/main/jniLibs/<abi>/libtdjson.so`;
  - Windows: `packages/mnemos_tdlib/windows/bin/tdjson.dll`, установка в папку приложения через `CMakeLists.txt` плагина (`bundled_libraries`);
  - Linux: `packages/mnemos_tdlib/linux/lib/libtdjson.so`, аналогично;
  - macOS/iOS: `tdjson.xcframework` через podspec (`vendored_frameworks`); цель `apple` распаковывается только на macOS.
  - Бинарники в git **не коммитятся**.
- [x] FFI-обвязка `tdjson`: `td_create_client_id`, `td_send`, `td_receive`, `td_execute`. Получение событий в отдельном изоляте (`td_receive` блокирующий), доставка в основной изолят через `SendPort`.
- [x] JSON-слой: отправка запроса с `@extra`, сопоставление ответа, поток обновлений. Типизированные модели — позже (этап 2), сейчас достаточно `Map<String, dynamic>`.
- [x] `td_execute({"@type":"setLogVerbosityLevel","new_verbosity_level":1})` по умолчанию.

### 10. Проверка в приложении

- [x] Экран-заглушка показывает `getOption("version")` из `td_execute`.
- [x] Windows: `flutter build windows` → запустить exe → версия TDLib видна.
- [x] Android: `flutter build apk --debug` → установить на телефон (`adb install`) → версия видна. Скриншот в `PROGRESS.md` не нужен, достаточно описания.

### 11. Основной CI (`.github/workflows/ci.yml`)

Базовый CI без TDLib сделан в 0a (gitleaks, формат, анализ, тесты, сборки Android/Windows/Linux/Web, ручной `apple.yml`). В 0b добавить скачивание TDLib в сборки.


- [x] На каждый push и PR:
  - `dart format --set-exit-if-changed`, `flutter analyze`;
  - тесты `mnemos_core` (Linux, libsodium из apt);
  - сборка APK (debug), Windows (release), Linux (release) — со скачиванием TDLib из релиза; веб-страница — `npm ci`, сборка, тесты.
- [x] **Безопасность workflow** (добавлено 14.12.2026 по ревью): все сторонние actions закреплены по SHA коммита; `permissions: contents: read` по умолчанию; никогда `pull_request_target`; секреты (`api_id`/`api_hash`, позже ключ подписи) — только в environments с ручным одобрением; запуски из форков секретов не получают.
- [x] `apple.yml` — **только вручную** (`workflow_dispatch`): сборка macOS и iOS (`--no-codesign`). Экономия не нужна (репозиторий публичный), но сборки долгие. *Скачивание TDLib добавлено; **запуск — после слияния** в `main`.*
- [x] Значок статуса CI в README.

---

## Критерии готовности

- [x] Репозиторий `NotoBoto/mnemos` существует, `main` зелёный в CI (запуск 49234379934 на `58d4e1b`).
- [x] Приложение на Windows и на телефоне показывает версии TDLib, libsodium, SQLCipher и «шифрование: ок».
- [x] CI собирает Android, Windows, Linux, Web; ручной workflow собирает macOS и iOS (`apple.yml`, запуск 49234454646 с `main`: обе сборки зелёные).
- [x] `PROGRESS.md` обновлён: версии инструментов, коммит TDLib, время сборок.

## Риски

- **Сборка TDLib для Android/iOS/веба ломается** на новых версиях NDK/Xcode/emsdk → закрепить версии инструментов в workflow, взять версии из примеров TDLib.
- **Сборка TDLib долгая** (десятки минут) → кэш, сборка только при смене `tdlib.version`.
- **Flutter и кириллица** — уже решено переездом; если что-то всё равно ссылается на старый путь (например, кэш Gradle) — чистить.
