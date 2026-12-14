# mnemos_tdlib

FFI-обвязка TDLib (`tdjson`: `td_create_client_id`, `td_send`, `td_receive`, `td_execute`)
и реализация `ChannelBackend` поверх TDLib.

Пока это шаблон `plugin_ffi`; TDLib подключается в сессии 0b (`plan/STAGE_00.md`, разделы 8–9).
Бинарники TDLib в git не коммитятся: их скачивает `tools/fetch_tdlib.*` из релиза `tdlib-<коммит>`.
