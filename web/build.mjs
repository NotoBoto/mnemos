// Builds the recipient page into web/dist (static files for GitHub Pages).
import { build } from 'esbuild';
import { copyFile, mkdir } from 'node:fs/promises';

await mkdir('dist', { recursive: true });
await build({
  entryPoints: ['src/main.ts'],
  bundle: true,
  format: 'esm',
  target: 'es2022',
  minify: true,
  sourcemap: true,
  outfile: 'dist/main.js',
});
await copyFile('src/index.html', 'dist/index.html');
console.log('web: built dist/');
