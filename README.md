# Mnemos

[![CI](https://github.com/NotoBoto/mnemos/actions/workflows/ci.yml/badge.svg)](https://github.com/NotoBoto/mnemos/actions/workflows/ci.yml)

**Status: in development — not usable yet.**

Mnemos is a free, open-source alternative to Google Drive and Google Photos for Android, Windows, Linux, macOS and iOS. Your files are encrypted on your device and stored in a private channel of your own Telegram account. Nobody but you — not Telegram, not the Mnemos authors — can read them.

The name refers to Mnemosyne, the Greek goddess of memory.

- Files: folders, versions, trash, search, sharing by link.
- Photos: automatic backup with original quality and metadata, timeline, albums, map.
- End-to-end encryption: XChaCha20-Poly1305, Argon2id, a 24-word recovery key.
- No servers of our own, no AI features, no tracking.

Mnemos uses the Telegram API and is not affiliated with Telegram.

## Documents

- [Requirements](docs/MNEMOS_REQUIREMENTS.md)
- [Encryption specification](docs/CRYPTO_SPEC.md)
- [Index and sync specification](docs/INDEX_SYNC_SPEC.md)
- [Sharing specification](docs/SHARING_SPEC.md)
- [Development plan](docs/DEV_PLAN.md) and [progress](plan/PROGRESS.md)

The documents are in Russian.

## Development

Monorepo (Dart pub workspace): `packages/mnemos_core` (pure Dart core), `packages/mnemos_tdlib` (TDLib FFI), `packages/mnemos_ui`, `app` (Flutter), `web` (TypeScript recipient page).

```
flutter pub get                       # from the repo root
git config core.hooksPath .githooks   # gitleaks pre-commit hook (needs gitleaks)
cd packages/mnemos_core && dart test
cd app && flutter run -d windows
cd web && npm ci && npm test
```

Flutter version: [.flutter-version](.flutter-version). Never-break rules: [docs/INVARIANTS.md](docs/INVARIANTS.md).

### Build from scratch

The same steps as [.github/workflows/ci.yml](.github/workflows/ci.yml). TDLib is never built locally: `tools/fetch_tdlib.sh` downloads the pinned pre-release and checks it against `tools/tdlib.sha256` and `tools/tdlib.inputs`. Run it before the first build of a platform, and again after these files change.

Tools for every platform:
- Flutter exactly as in `.flutter-version` (`flutter --version` must print it; Dart comes with it);
- Git with Git Bash on Windows (the shell scripts, and the libsodium build hook of the `sodium` package needs `bash` and GNU `make` on `PATH`);
- `curl`, `tar`, `sha256sum` (or `shasum`); `gitleaks` 8.30 for the pre-commit hook; `minisign` for `tools/verify_libsodium.sh`.

| Platform | Extra tools | Commands (from the repository root) |
|---|---|---|
| Android | JDK 21 (Android Studio's bundled JBR), Android SDK; the NDK version comes from Flutter (`flutter.ndkVersion`) | `bash tools/fetch_tdlib.sh android`, then `cd app && flutter build apk --debug` |
| Windows | Visual Studio 2022 (Build Tools) with C++ | `bash tools/fetch_tdlib.sh windows` (Git Bash), then `cd app && flutter build windows --release` |
| Linux | Ubuntu 22.04 or newer: `sudo apt-get install clang cmake ninja-build pkg-config libgtk-3-dev liblzma-dev` | `bash tools/fetch_tdlib.sh linux`, then `cd app && flutter build linux --release` |
| macOS, iOS | Xcode, CocoaPods | `bash tools/fetch_tdlib.sh apple` (needs macOS), then `cd app && flutter build macos --release` or `flutter build ios --release --no-codesign` |
| Web page | Node as in `web/.nvmrc` | `cd web && npm ci && npm test && npm run build` |

Tests: `cd packages/mnemos_core && dart test`; `cd packages/mnemos_tdlib && flutter test` (the tdjson tests need `MNEMOS_TDJSON` pointing to the fetched library); `cd app && flutter test`.

## License

[GPL-3.0](LICENSE). See [CONTRIBUTING.md](CONTRIBUTING.md) before opening issues or pull requests.

---

# Mnemos (по-русски)

**Статус: в разработке, пока не готово к использованию.**

Mnemos — свободный аналог Google Drive и Google Photos для Android, Windows, Linux, macOS и iOS. Файлы шифруются на устройстве и хранятся в приватном канале вашего аккаунта Telegram. Прочитать их не может никто, кроме вас: ни Telegram, ни авторы Mnemos.

Название — отсылка к Мнемосине, богине памяти.

Mnemos использует Telegram API и не связан с Telegram. Документация — в папке [docs](docs/).
