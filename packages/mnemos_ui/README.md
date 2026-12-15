# mnemos_ui

Общие части интерфейса Mnemos (этап 3, `docs/ARCHITECTURE.md`, раздел 10):

- `lib/src/theme/` — темы-музы (требования 8.1), сборка `ThemeData`, проверка контраста, экран выбора темы;
- `lib/src/settings/` — реестр всех настроек (требования, раздел 9), хранилище значений (`device` / `app` / `profile`), экраны настроек, экспорт и импорт;
- `lib/src/shortcuts/` — сочетания клавиш по физическим клавишам (`INVARIANTS.md`, правило 37);
- `lib/l10n/` — строки на русском (`app_ru.arb`, шаблон) и английском (`app_en.arb`); после правки ARB: `flutter gen-l10n` в этой папке (результат в `lib/l10n/gen/` коммитится).

Golden-тесты (`test/theme_picker_golden_test.dart`) сравниваются точно и только на Linux, где их сверяет CI: на Windows и macOS сглаживание фигур другое, и тесты пропускаются. Новые эталоны снимаются на Linux (`flutter test --update-goldens test/theme_picker_golden_test.dart`) или берутся из артефакта `golden-failures`, который CI сохраняет при расхождении.
