# Contributing to Mnemos

## Issues — welcome

Bug reports, ideas and questions are welcome in [Issues](https://github.com/NotoBoto/mnemos/issues).

- **Never post** your recovery key, passwords, Telegram codes, `api_hash`, logs with personal data or screenshots of private files.
- **Security problems:** please do not open a public issue. Use GitHub's private vulnerability reporting (Security → Report a vulnerability).

## Pull requests — not accepted

Mnemos does not accept code contributions from outside the project for now. Pull requests from people other than the owner will be closed without review. This keeps the licensing simple (a future App Store release may need it) and keeps the cryptographic code under one set of eyes.

You are free to fork Mnemos under the terms of the [GPL-3.0](LICENSE).

## Forks and your own builds

- Every fork or third-party build **must use its own Telegram `api_id` / `api_hash`** from [my.telegram.org](https://my.telegram.org). Do not reuse the keys of official Mnemos builds.
- Builds without keys ask for them on first launch.
- Do not call your fork "Mnemos" in a way that could be confused with official builds.

---

## По-русски

- **Сообщения об ошибках и идеи** — в Issues. Не публикуйте ключ восстановления, пароли, коды Telegram, `api_hash`, логи с личными данными. Уязвимости — только через приватный отчёт (Security → Report a vulnerability).
- **Pull request от посторонних не принимаются** и закрываются без рассмотрения. Форкать можно по условиям GPL-3.0.
- **Форки и свои сборки** обязаны использовать собственные `api_id`/`api_hash` с my.telegram.org.

<!-- trial: documents-only change, PR to be closed -->
