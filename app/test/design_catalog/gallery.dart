// One self-contained HTML page with every shot of the design catalog:
// sections, captions, filters. No external resources: it opens from a
// folder or a zip as is.

import 'dart:convert';

import 'catalog.dart';

/// One picture of the catalog.
final class Shot {
  const Shot({
    required this.file,
    required this.matrix,
    required this.group,
    required this.scene,
    required this.title,
    required this.device,
    required this.deviceLabel,
    required this.mode,
    required this.theme,
    required this.themeLabel,
    required this.font,
    required this.lang,
    this.part,
    this.width = 0,
    this.height = 0,
  });

  final String file;
  final String matrix;
  final String group;
  final String scene;
  final String title;
  final String device;
  final String deviceLabel;
  final String mode;
  final String theme;
  final String themeLabel;
  final int font;
  final String lang;
  final int? part;
  final int width;
  final int height;

  Map<String, Object?> toJson() => {
    'file': file,
    'matrix': matrix,
    'group': group,
    'scene': scene,
    'title': title,
    'device': device,
    'deviceLabel': deviceLabel,
    'mode': mode,
    'theme': theme,
    'themeLabel': themeLabel,
    'font': font,
    'lang': lang,
    'part': part,
    'w': width,
    'h': height,
  };

  static Shot fromJson(Map<String, Object?> j) => Shot(
    file: j['file']! as String,
    matrix: j['matrix']! as String,
    group: j['group']! as String,
    scene: j['scene']! as String,
    title: j['title']! as String,
    device: j['device']! as String,
    deviceLabel: j['deviceLabel']! as String,
    mode: j['mode']! as String,
    theme: j['theme']! as String,
    themeLabel: j['themeLabel']! as String,
    font: j['font']! as int,
    lang: j['lang']! as String,
    part: j['part'] as int?,
    width: (j['w'] as int?) ?? 0,
    height: (j['h'] as int?) ?? 0,
  );
}

String _esc(String s) => const HtmlEscape().convert(s);

/// The gallery page. [date] goes to the title.
String galleryHtml(List<Shot> shots, {required String date}) {
  // `</` would end the script element.
  final data = jsonEncode([for (final s in shots) s.toJson()])
      .replaceAll('</', r'<\/');
  final notReady = StringBuffer();
  for (final (what, stage) in notReadyYet) {
    notReady.writeln('<li><b>${_esc(what)}</b> — ${_esc(stage)}</li>');
  }
  return '''<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Mnemos — каталог дизайна, $date</title>
<style>
:root { color-scheme: dark; --bg:#17151c; --card:#221f29; --line:#38333f;
  --text:#ece6dc; --muted:#a59d93; --gold:#d9a93f; }
* { box-sizing: border-box; }
body { margin:0; background:var(--bg); color:var(--text);
  font: 14px/1.45 "Segoe UI", Roboto, system-ui, sans-serif; }
header { background:var(--bg);
  border-bottom:1px solid var(--line); padding:12px 20px; }
h1 { margin:0 0 4px; font-size:20px; color:var(--gold); font-weight:600; }
.sub { color:var(--muted); margin-bottom:10px; }
.filters { display:flex; flex-wrap:wrap; gap:6px 18px; align-items:center; }
.f { display:flex; flex-wrap:wrap; gap:4px; align-items:center; }
.f > span { color:var(--muted); margin-right:2px; }
.chip { border:1px solid var(--line); background:transparent; color:var(--text);
  border-radius:14px; padding:2px 10px; cursor:pointer; font:inherit; }
.chip.on { background:var(--gold); color:#1e1b24; border-color:var(--gold); }
input[type=search] { background:var(--card); color:var(--text);
  border:1px solid var(--line); border-radius:8px; padding:4px 8px; width:200px; }
main { padding:8px 20px 60px; }
h2 { color:var(--gold); font-weight:600; margin:28px 0 6px; font-size:18px; }
h3 { margin:18px 0 8px; font-size:15px; font-weight:600; }
.row { display:flex; flex-wrap:wrap; gap:14px; align-items:flex-start; }
figure { margin:0; background:var(--card); border:1px solid var(--line);
  border-radius:10px; padding:8px; }
figure img { display:block; height:300px; width:auto; border-radius:4px;
  cursor:zoom-in; background:#000; }
figure.pc img { height:220px; }
figcaption { color:var(--muted); font-size:12px; margin-top:6px; max-width:360px; }
.count { color:var(--muted); font-weight:normal; font-size:13px; }
.note { background:var(--card); border:1px solid var(--line); border-radius:10px;
  padding:10px 16px; max-width:900px; }
#top { position:fixed; right:16px; bottom:16px; background:var(--gold); color:#1e1b24;
  border-radius:16px; padding:6px 12px; text-decoration:none; font-weight:600; z-index:6; }
#lb { position:fixed; inset:0; background:rgba(0,0,0,.92); display:none;
  z-index:10; align-items:center; justify-content:center; flex-direction:column; }
#lb.on { display:flex; }
#lb img { max-width:96vw; max-height:88vh; }
#lb .cap { color:#ddd; margin-top:8px; text-align:center; }
#lb .hint { color:#888; font-size:12px; }
</style>
</head>
<body>
<header>
<h1>Mnemos — каталог дизайна</h1>
<div class="sub">$date · снимки отрисованы кодом приложения (Flutter) с настоящими шрифтами; данные — заглушки.
Щёлкните снимок, чтобы открыть крупно (← → — листать, Esc — закрыть). <span id="shown"></span></div>
<div class="filters" id="filters"></div>
</header>
<main>
<section class="note">
<h2 style="margin-top:6px">Ещё не готово (в каталог не входит)</h2>
<ul>
$notReady</ul>
</section>
<div id="out"></div>
</main>
<a id="top" href="#" title="К фильтрам">↑ фильтры</a>
<div id="lb"><img alt=""><div class="cap"></div><div class="hint">← → листать · Esc закрыть</div></div>
<script>
const SHOTS = $data;
const FACETS = [
  ['matrix', 'Набор', s => s.matrix],
  ['device', 'Устройство', s => s.deviceLabel],
  ['mode', 'Режим', s => s.mode === 'dark' ? 'тёмный' : 'светлый'],
  ['theme', 'Тема', s => s.themeLabel.split(', ')[0]],
  ['variant', 'Вариант', s => s.themeLabel.split(', ')[1] || 'обычный фон'],
  ['font', 'Шрифт', s => s.font + ' %'],
  ['lang', 'Язык', s => s.lang === 'ru' ? 'русский' : 'английский'],
  ['group', 'Раздел', s => s.group],
];
const sel = {};
const order = {};
for (const [k, , f] of FACETS) {
  sel[k] = new Set();
  order[k] = [];
  for (const s of SHOTS) { const v = f(s); if (!order[k].includes(v)) order[k].push(v); }
}
const fbox = document.getElementById('filters');
for (const [k, label, f] of FACETS) {
  if (order[k].length < 2) continue;
  const d = document.createElement('div'); d.className = 'f';
  d.innerHTML = '<span>' + label + ':</span>';
  for (const v of order[k]) {
    const b = document.createElement('button'); b.className = 'chip'; b.textContent = v;
    b.onclick = () => { sel[k].has(v) ? sel[k].delete(v) : sel[k].add(v);
      b.classList.toggle('on'); render(); };
    d.appendChild(b);
  }
  fbox.appendChild(d);
}
const q = document.createElement('input'); q.type = 'search';
q.placeholder = 'поиск по подписи…'; q.oninput = () => render();
fbox.appendChild(q);
let visible = [];
function caption(s) {
  return [s.deviceLabel, s.mode === 'dark' ? 'тёмная' : 'светлая', s.themeLabel,
    'шрифт ' + s.font + ' %', s.lang === 'ru' ? 'RU' : 'EN',
    s.part ? 'часть ' + s.part : ''].filter(Boolean).join(' · ');
}
function render() {
  const text = q.value.trim().toLowerCase();
  visible = SHOTS.filter(s => FACETS.every(([k, , f]) => !sel[k].size || sel[k].has(f(s)))
    && (!text || (s.title + ' ' + caption(s) + ' ' + s.file).toLowerCase().includes(text)));
  document.getElementById('shown').textContent = 'Показано ' + visible.length + ' из ' + SHOTS.length + '.';
  const out = document.getElementById('out'); out.innerHTML = '';
  const groups = new Map();
  visible.forEach((s, i) => {
    if (!groups.has(s.group)) groups.set(s.group, new Map());
    const g = groups.get(s.group);
    if (!g.has(s.title)) g.set(s.title, []);
    g.get(s.title).push(i);
  });
  for (const [group, scenes] of groups) {
    const h = document.createElement('h2'); let n = 0;
    for (const l of scenes.values()) n += l.length;
    h.innerHTML = group + ' <span class="count">' + n + '</span>'; out.appendChild(h);
    for (const [title, list] of scenes) {
      const h3 = document.createElement('h3'); h3.textContent = title; out.appendChild(h3);
      const row = document.createElement('div'); row.className = 'row';
      for (const i of list) {
        const s = visible[i];
        const fig = document.createElement('figure');
        if (s.w > s.h) fig.className = 'pc';
        const img = document.createElement('img'); img.loading = 'lazy';
        img.src = s.file; img.alt = s.title;
        if (s.w && s.h) { const hh = s.w > s.h ? 220 : 300;
          img.width = Math.round(s.w * hh / s.h); img.height = hh; }
        img.onclick = () => open(i);
        const c = document.createElement('figcaption');
        c.textContent = caption(s); c.title = s.file.split('/').pop();
        fig.append(img, c); row.appendChild(fig);
      }
      out.appendChild(row);
    }
  }
}
const lb = document.getElementById('lb'); let cur = -1;
function open(i) { cur = i; const s = visible[i]; lb.querySelector('img').src = s.file;
  lb.querySelector('.cap').textContent = s.group + ' → ' + s.title + ' · ' + caption(s)
    + ' · ' + s.file.split('/').pop();
  lb.classList.add('on'); }
lb.onclick = () => lb.classList.remove('on');
document.onkeydown = e => {
  if (!lb.classList.contains('on')) return;
  if (e.key === 'Escape') lb.classList.remove('on');
  if (e.key === 'ArrowRight' && cur < visible.length - 1) open(cur + 1);
  if (e.key === 'ArrowLeft' && cur > 0) open(cur - 1);
};
render();
</script>
</body>
</html>
''';
}
