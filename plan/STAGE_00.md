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
- [ ] В старой папке оставить только `README.md`: «Проект переехал в C:\dev\mnemos». Остальное удалить **после** того, как копия проверена (сравнить хэши файлов). Перед удалением спросить пользователя.
- [ ] Перенести память Claude: скопировать содержимое папки памяти старого проекта (`%USERPROFILE%\.claude\projects\<старая папка>\memory\`) в папку памяти нового проекта (`%USERPROFILE%\.claude\projects\C--dev-mnemos\memory\`), поправить пути в заметках.
- [ ] Сказать пользователю, что дальше сессии запускаются из `C:\dev\mnemos`.

### 2. Инструменты

- [ ] Flutter stable: `git clone https://github.com/flutter/flutter.git -b stable C:\dev\flutter`, добавить `C:\dev\flutter\bin` в PATH пользователя. Записать версию Flutter и Dart в `PROGRESS.md`.
- [ ] `JAVA_HOME` = `C:\Program Files\Android\Android Studio\jbr` (JDK 17+; в PATH сейчас Java 8 — не годится для Gradle).
- [ ] `flutter config --android-sdk %LOCALAPPDATA%\Android\Sdk`, `flutter doctor --android-licenses`.
- [ ] Node.js LTS (для веб-страницы получателя на TypeScript; решено 14.12.2026, вопрос В4 ревью). Записать версию в `PROGRESS.md`.
- [ ] `flutter doctor -v`: зелёные Android toolchain, Visual Studio (Desktop development with C++), Chrome (для проверки веб-страницы). Недостающие компоненты VS доставить через установщик VS (спросить пользователя, если нужны права администратора).
- [ ] Проверить, что в Android SDK есть NDK и CMake нужных Flutter версий (Flutter скачает сам при первой сборке).

### 3. Репозиторий

- [x] `git init`, ветка `main`. `.gitignore`: Flutter/Dart, Android, Xcode, CMake-сборки, `secrets/`, `*.jks`, `*.keystore`, `tdlib-data/`, `*.sqlite`, `*.db`, логи.
- [x] `LICENSE` — полный текст GPL-3.0. `README.md` (кратко, на английском и русском): что это, статус «в разработке», что использует Telegram API, ссылка на спецификации.
- [x] `CONTRIBUTING.md` (решено 14.12.2026): сообщения об ошибках принимаются, внешние pull request с кодом — нет; форки обязаны использовать свой `api_id`. Соавторов в репозитории нет, пушит только владелец. Если GitHub позволяет ограничить pull request только соавторами, предложить пользователю включить это (настройка репозитория — только после его «да»).
- [x] `.gitattributes` (LF для исходников, бинарники как binary).
- [ ] `docs/INVARIANTS.md` (добавлено 14.12.2026 по ревью): 20–30 правил «никогда нельзя» из спецификаций — данные не теряются молча, применение операций зависит только от журнала, ключи и личные данные не попадают в логи и коммиты, формат после заморозки меняется только новой версией и т.д. Каждое правило ссылается на раздел спецификации.
- [ ] `secrets/test_accounts.json` (в `.gitignore`): белый список `user_id` тестовых аккаунтов; «Лаборатория» и утилита отказываются работать с другими.
- [ ] Поиск секретов: `gitleaks` как pre-commit и в CI (secret scanning и push protection на GitHub уже включены 14.12.2026).
- [x] С согласия пользователя: `gh repo create NotoBoto/mnemos --public --source . --remote origin`, описание репозитория. Push — тоже после «да».
- [x] Решено пользователем 14.12.2026:
  - почта в коммитах — обычный gmail пользователя (как в других его репозиториях), отдельный адрес не настраивать;
  - **ветка на этап + PR:** каждая сессия работает в ветке `stage-NN-…` (например, `stage-00a-foundation`), в `main` — только через pull request с зелёным CI и после сессии-ревьюера; сливает пользователь или Claude по его «да»;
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

- [ ] Создать пакеты, подключить workspace, `dart pub get` из корня проходит.
- [ ] `app`: `applicationId io.github.notoboto.mnemos`, `minSdk 26`; iOS deployment target 15.0; macOS 11.0. Имя приложения «Mnemos».
- [ ] В `mnemos_core` правило: криптография и форматы **без `dart:io`** (чистота ядра и тестов; веб-страница на TypeScript проверяется теми же тестовыми векторами). Всё, что требует `dart:io`, — в отдельных файлах с условным импортом. Записать правило в `packages/mnemos_core/README.md`.

### 5. libsodium

- [ ] `app`: пакет `sodium_libs` (поставляет libsodium для всех платформ). `web`: `libsodium-wrappers-sumo` из npm (в сборке sumo есть Argon2id), версия закреплена в `package-lock.json`.
- [ ] `mnemos_core`: пакет `sodium` (чистый Dart, интерфейс `Sodium`). Ядро получает готовый объект `Sodium` снаружи и не знает, откуда он взялся.
- [ ] Для `dart test` ядра на Windows нужна `libsodium.dll`: скрипт `tools/fetch_libsodium.ps1` скачивает официальный релиз с `download.libsodium.org`, **проверяет подпись minisign** (публичный ключ libsodium зашит в скрипт) и кладёт DLL в `packages/mnemos_core/test/native/` (в `.gitignore`). В CI на Linux — `apt install libsodium-dev`.
- [ ] Проверочный тест в ядре: шифрование и расшифровка `crypto_aead_xchacha20poly1305_ietf`, `crypto_pwhash` с малыми параметрами.

### 6. Drift + SQLCipher (только подключить)

- [ ] `app`: `drift`, `sqlite3_flutter_libs` **заменить** на `sqlcipher_flutter_libs`; проверка `PRAGMA cipher_version` на Windows и Android.
- [ ] Для тестов ядра — `sqlite3` с обычной SQLite в памяти.

### 7. Экран-заглушка приложения

- [ ] Один экран: «Mnemos», версии libsodium, SQLCipher, TDLib (TDLib появится в 0b, пока «—»), результат проверки шифрования «ок».
- [ ] Сборка и запуск на Windows (`flutter run -d windows`).

---

## Сессия 0b — TDLib

### 8. Сборка TDLib в CI (`.github/workflows/tdlib.yml`)

- [ ] Файл `tools/tdlib.version` с **закреплённым коммитом** TDLib (последний стабильный тег на момент работы; проверить на github.com/tdlib/td). Изменение файла запускает пересборку.
- [ ] Задания (по официальной инструкции tdlib.github.io/td/build.html и примерам в `example/`):

| Платформа | Машина | Как | Результат |
|---|---|---|---|
| Android arm64-v8a, armeabi-v7a, x86_64 | ubuntu-latest | `example/android/` (сборка OpenSSL + TDLib с NDK) | `libtdjson.so` по ABI |
| Windows x64 | windows-latest | vcpkg (openssl, zlib, gperf), CMake, MSVC | `tdjson.dll` + зависимые DLL (libcrypto, libssl, zlib) |
| Linux x64 | ubuntu-22.04 (минимальная glibc из требований) | apt (libssl-dev, zlib1g-dev, gperf), CMake, clang | `libtdjson.so` |
| macOS universal | macos-latest | `example/ios/` (Python-Apple-support OpenSSL) | `libtdjson.dylib` |
| iOS device + simulator | macos-latest | то же | `tdjson.xcframework` |
| Web (tdweb) | ubuntu-latest | `example/web/` (emsdk той версии, что требует TDLib) | `tdweb` (js + wasm) |

- [ ] Кэш по хэшу `tdlib.version`: повторно не собирать.
- [ ] Результат публикуется как **пре-релиз GitHub** `tdlib-<коммит>` с архивами по платформам и `SHA256SUMS`. Создание релиза — после «да» пользователя (это публикация).
- [ ] Время сборок записать в `PROGRESS.md` (это важно для лимитов и терпения).

### 9. Плагин `mnemos_tdlib`

- [ ] `tools/fetch_tdlib.ps1` / `.sh`: скачать архивы из релиза `tdlib-<коммит>`, проверить SHA256, разложить:
  - Android: `packages/mnemos_tdlib/android/src/main/jniLibs/<abi>/libtdjson.so`;
  - Windows: `packages/mnemos_tdlib/windows/bin/*.dll`, установка в папку приложения через `CMakeLists.txt` плагина (`bundled_libraries`);
  - Linux: `packages/mnemos_tdlib/linux/lib/libtdjson.so`, аналогично;
  - macOS/iOS: `.xcframework`/`.dylib` через podspec (`vendored_frameworks`).
  - Бинарники в git **не коммитятся**.
- [ ] FFI-обвязка `tdjson`: `td_create_client_id`, `td_send`, `td_receive`, `td_execute`. Получение событий в отдельном изоляте (`td_receive` блокирующий), доставка в основной изолят через `SendPort`.
- [ ] JSON-слой: отправка запроса с `@extra`, сопоставление ответа, поток обновлений. Типизированные модели — позже (этап 2), сейчас достаточно `Map<String, dynamic>`.
- [ ] `td_execute({"@type":"setLogVerbosityLevel","new_verbosity_level":1})` по умолчанию.

### 10. Проверка в приложении

- [ ] Экран-заглушка показывает `getOption("version")` из `td_execute`.
- [ ] Windows: `flutter build windows` → запустить exe → версия TDLib видна.
- [ ] Android: `flutter build apk --debug` → установить на телефон (`adb install`) → версия видна. Скриншот в `PROGRESS.md` не нужен, достаточно описания.

### 11. Основной CI (`.github/workflows/ci.yml`)

- [ ] На каждый push и PR:
  - `dart format --set-exit-if-changed`, `flutter analyze`;
  - тесты `mnemos_core` (Linux, libsodium из apt);
  - сборка APK (debug), Windows (release), Linux (release) — со скачиванием TDLib из релиза; веб-страница — `npm ci`, сборка, тесты.
- [ ] **Безопасность workflow** (добавлено 14.12.2026 по ревью): все сторонние actions закреплены по SHA коммита; `permissions: contents: read` по умолчанию; никогда `pull_request_target`; секреты (`api_id`/`api_hash`, позже ключ подписи) — только в environments с ручным одобрением; запуски из форков секретов не получают.
- [ ] `apple.yml` — **только вручную** (`workflow_dispatch`): сборка macOS и iOS (`--no-codesign`). Экономия не нужна (репозиторий публичный), но сборки долгие.
- [ ] Значок статуса CI в README.

---

## Критерии готовности

- [ ] Репозиторий `NotoBoto/mnemos` существует, `main` зелёный в CI.
- [ ] Приложение на Windows и на телефоне показывает версии TDLib, libsodium, SQLCipher и «шифрование: ок».
- [ ] CI собирает Android, Windows, Linux, Web; ручной workflow собирает macOS и iOS.
- [ ] `PROGRESS.md` обновлён: версии инструментов, коммит TDLib, время сборок.

## Риски

- **Сборка TDLib для Android/iOS/веба ломается** на новых версиях NDK/Xcode/emsdk → закрепить версии инструментов в workflow, взять версии из примеров TDLib.
- **Сборка TDLib долгая** (десятки минут) → кэш, сборка только при смене `tdlib.version`.
- **Flutter и кириллица** — уже решено переездом; если что-то всё равно ссылается на старый путь (например, кэш Gradle) — чистить.
