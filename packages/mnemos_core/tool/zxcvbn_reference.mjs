// Expected scores of the reference zxcvbn for test/crypto/zxcvbn_reference.json
// (CRYPTO-4.1-d: our password_strength.dart is a port of zxcvbn; the test
// zxcvbn_reference_test.dart compares the two). How to run, outside the
// repository (zxcvbn is not a dependency of Mnemos):
//
//   mkdir zxref && cd zxref && npm init -y
//   npm install --ignore-scripts zxcvbn@4.4.2
//   # check: package-lock.json integrity of zxcvbn must be
//   # sha512-Bq0B+ixT/DMyG8kgX2xWcI5jUvCwqrMxSFam7m0lAf78nf04hv6lNCsyLYdyYTrCVMqNDY/206K7eExYCeSyUQ==
//   node <repo>/packages/mnemos_core/tool/zxcvbn_reference.mjs \
//     "$PWD/node_modules/zxcvbn/dist/zxcvbn.js" \
//     <repo>/packages/mnemos_core/test/crypto/zxcvbn_reference.json
//
// English passwords only: the reference has no Russian dictionary.
import { createRequire } from 'node:module';
import { readFileSync, writeFileSync } from 'node:fs';
import { createHash } from 'node:crypto';

// SHA-256 of node_modules/zxcvbn/dist/zxcvbn.js of zxcvbn@4.4.2 (DATA_SOURCES.md).
const expectedSha256 = 'f42c651f40506acb6b662490f338dd47a5951d3312039c4ab8fe5090484f351a';

const [zxcvbnPath, out] = process.argv.slice(2);
if (!zxcvbnPath || !out) {
  console.error('usage: node zxcvbn_reference.mjs <zxcvbn.js> <out.json>');
  process.exit(2);
}
const actual = createHash('sha256').update(readFileSync(zxcvbnPath)).digest('hex');
if (actual !== expectedSha256) {
  console.error(`zxcvbn.js: SHA-256 ${actual}, expected ${expectedSha256}`);
  process.exit(1);
}
const zxcvbn = createRequire(import.meta.url)(zxcvbnPath);

const passwords = [
  // Common passwords and dictionary words.
  'password', 'password1', 'Password123', 'qwerty', 'letmein', 'iloveyou',
  'monkey', 'dragon', 'football', 'baseball', 'sunshine', 'princess',
  'welcome', 'shadow', 'superman', 'trustno1', 'starwars', 'whatever',
  'passwordpassword', 'correct', 'correcthorse', 'correct horse battery staple',
  'elephant', 'chocolate', 'butterfly', 'computer', 'internet',
  // l33t and reversed.
  'p@ssw0rd', 'P4ssw0rd!', 'dr4g0n', 'drowssap', 'yeknom',
  // Keyboard walks.
  'qwertyuiop', 'qwertyuiop123', 'asdfghjkl', 'zxcvbnm', '1qaz2wsx',
  'qazwsxedc', '!@#$%^&*', 'poiuytrewq', 'xsw2', 'rfvbgt', 'mju7',
  'tgbnhy', 'edcvfr', 'ujmnhy', 'qwerfdsa', 'zaq12wsx', 'QWErty', 'ASDFG',
  'Zxcvbnm,', '#$%^&', 'xsw2#EDC',
  // Repeats and sequences.
  'aaaaaaaaaaaa', 'abcabcabcabc', '111111', '123456', '12345678',
  '123456789012', 'abcdefghijkl', 'zyxwvutsrqpo', '13579', 'abababab',
  // Dates and years.
  '1987', '19871987', '12/25/1999', '2023-01-15', 'john1985', 'mary2000!',
  '20230115', '1999.12.31', '1/2/99', '25.12.1985', '311299', '7/4/1776',
  // Names with digits and symbols.
  'michael', 'jennifer123', 'Jessica!', 'thomas1234',
  // Phrases and longer passwords.
  'a brand new long password', 'the current storage password',
  'new password for rotation', 'first password set later',
  'quick orbit maple yellow harvest zone', 'blue sky green grass',
  'ilovemydog', 'mypasswordissecret', 'thisisalongpassword',
  // Random-looking strings.
  'Tr0ub4dor&3', 'xkq9vbz2', 'J8#fk2!pQz', 'ghdkslwpqo', 'mN7$wq2Lx!9z',
  'zt8kpw', 'Q7v!rT2m',
];

const results = passwords.map((p) => {
  const r = zxcvbn(p);
  return { text: p, score: r.score, guesses_log10: Math.round(r.guesses_log10 * 1000) / 1000 };
});
const doc = {
  description:
    'Scores of the reference zxcvbn 4.4.2 (npm, integrity in tool/zxcvbn_reference.mjs) ' +
    'for English passwords, no user inputs (CRYPTO-4.1-d). Written by ' +
    'tool/zxcvbn_reference.mjs; known differences of our port are listed with their ' +
    'reason in test/crypto/zxcvbn_reference_test.dart.',
  reference: 'zxcvbn@4.4.2',
  passwords: results,
};
writeFileSync(out, JSON.stringify(doc, null, 2) + '\n');
console.log(`wrote ${results.length} passwords to ${out}`);
