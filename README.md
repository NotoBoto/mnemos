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

## License

[GPL-3.0](LICENSE). See [CONTRIBUTING.md](CONTRIBUTING.md) before opening issues or pull requests.

Exception: the poem in [app/assets/easter_egg/](app/assets/easter_egg/NOTICE) is © Noto, 2024, all rights reserved, and is not licensed under GPL-3.0.

---

# Mnemos (по-русски)

**Статус: в разработке, пока не готово к использованию.**

Mnemos — свободный аналог Google Drive и Google Photos для Android, Windows, Linux, macOS и iOS. Файлы шифруются на устройстве и хранятся в приватном канале вашего аккаунта Telegram. Прочитать их не может никто, кроме вас: ни Telegram, ни авторы Mnemos.

Название — отсылка к Мнемосине, богине памяти.

Mnemos использует Telegram API и не связан с Telegram. Документация — в папке [docs](docs/).
