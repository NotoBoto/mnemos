import { selfTest, sodiumVersion } from './crypto';

async function main(): Promise<void> {
  const out = document.getElementById('status');
  if (!out) return;
  const [version, ok] = await Promise.all([sodiumVersion(), selfTest()]);
  out.textContent = `libsodium ${version}, шифрование: ${ok ? 'ок' : 'ОШИБКА'}`;
}

void main();
