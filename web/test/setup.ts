// Runs before every test file is collected: libsodium is ready before any `describe` body,
// `it.each` table or module-level code of a test calls it (vitest `setupFiles`).
import { initSodium } from '../src/format/primitives';

await initSodium();
