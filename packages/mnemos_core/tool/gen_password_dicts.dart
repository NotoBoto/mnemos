/// Generates `lib/src/crypto/password_dicts.g.dart`: ranked dictionaries for
/// the password strength estimate (CRYPTO-4.1-d) and the Russian word list
/// for generated passphrases (CRYPTO-4.1-e).
///
/// Inputs (not committed; licences in `assets/licenses/`):
/// - zxcvbn `src/frequency_lists.coffee` (MIT, Dropbox);
/// - `ru_50k.txt` from hermitdave/FrequencyWords (CC-BY-SA 4.0).
///
/// Usage (from the repository root):
///   `bash tools/gen_password_dicts.sh <frequency_lists.coffee> <ru_50k.txt>`
library;

import 'dart:io';

import 'package:crypto/crypto.dart';

/// SHA-256 of the inputs (sources: tool/DATA_SOURCES.md), checked first.
const expectedSha256 = [
  '664d32190713e42b7726072a5cf7533bd4a469e5588c7c1bd2ff9485cdf83276',
  '6095f507cc167488ec66ada5a85ac50433503a08ad24a07c6eabdf54352c4e7f',
];

/// How many top entries of each list are kept.
const limits = {
  'passwords': 30000,
  'english_wikipedia': 30000,
  'us_tv_and_film': 20000,
  'surnames': 10000,
  'male_names': 5000,
  'female_names': 5000,
  'russian': 30000,
};

/// Roots that must not appear in generated passphrases (obscene, violent,
/// sexual, drugs). Checked as substrings; conservative on purpose.
const bannedRoots = [
  'хуй',
  'хуе',
  'хуё',
  'хуя',
  'хуи',
  'пизд',
  'ебат',
  'ебал',
  'ебан',
  'ебёт',
  'ёб',
  'бляд',
  'блят',
  'муда',
  'муди',
  'сука',
  'суки',
  'суке',
  'сучк',
  'сучь',
  'жоп',
  'говн',
  'дерьм',
  'шлюх',
  'член',
  'срат',
  'ссат',
  'пидо',
  'пида',
  'гандон',
  'залуп',
  'трах',
  'секс',
  'порн',
  'убит',
  'убий',
  'убью',
  'убей',
  'смерт',
  'труп',
  'нарк',
  'кокаин',
  'героин',
  'насил',
  'изнас',
  'тюрьм',
  'дурак',
  'идиот',
  'урод',
  'тварь',
  'сдох',
  'мёртв',
  'мертв',
  'оруж',
  'бомб',
  'войн',
  'пистол',
  'нацис',
  'фашис',
  'гитлер',
  'негр',
  'жид',
  'голая',
  'голый',
  'девствен',
  'проститу',
  'шалав',
  'сиськ',
  'попк',
  'задниц',
  'пенис',
  'вагин',
  'оргазм',
  'минет',
  'дьявол',
  'сатан',
  'убил',
  'убив',
  'убьет',
  'убьёт',
  'умер',
  'умр',
  'умир',
  'кров',
  'жертв',
  'погиб',
  'блин',
  'черт',
  'хрен',
  'ублюд',
  'придур',
  'заткн',
  'отвал',
  'отстой',
  'груд',
  'яйц',
  'таблет',
  'стрел',
  'пив',
  'виски',
  'выпь',
  'выпит',
  'водк',
  'бакс',
  'доллар',
  'болезн',
  'кошмар',
  'ложь',
  'бред',
  'чушь',
  'ерунд',
  'тюрем',
  'псих',
  'дерьм',
  'туалет',
  'взрыв',
  'пьян',
  'похорон',
  'тупой',
  'тупая',
  'ранен',
  'субтитр',
  'америк',
  'англи',
  'париж',
  'лондон',
];

/// Whole words that must not appear in generated passphrases: foreign first
/// names and place names (subtitle corpus; their Russian spelling varies),
/// forms of address and interjections, and fragments of compound words.
const bannedWords = {
  'джон',
  'джек',
  'чарли',
  'майкл',
  'майк',
  'генри',
  'питер',
  'джордж',
  'фрэнк',
  'дэнни',
  'алекс',
  'сара',
  'макс',
  'мэри',
  'гарри',
  'джеймс',
  'джимми',
  'дэвид',
  'тони',
  'ричард',
  'джим',
  'кейт',
  'энди',
  'джей',
  'эмили',
  'билли',
  'эдди',
  'томми',
  'джонни',
  'бобби',
  'марк',
  'джерри',
  'эрик',
  'билл',
  'кларк',
  'анна',
  'лили',
  'крис',
  'брайан',
  'клэр',
  'райан',
  'мартин',
  'стив',
  'энни',
  'мария',
  'томас',
  'карл',
  'роберт',
  'уилл',
  'кэтрин',
  'адам',
  'люси',
  'скотт',
  'эбби',
  'чарльз',
  'джона',
  'келли',
  'дженни',
  'кевин',
  'элис',
  'грейс',
  'элли',
  'алан',
  'ханна',
  'джош',
  'стивен',
  'рейчел',
  'барри',
  'харви',
  'элизабет',
  'картер',
  'эмма',
  'кэти',
  'морган',
  'артур',
  'уолтер',
  'ларри',
  'робин',
  'карен',
  'оливер',
  'мэгги',
  'лиза',
  'джесси',
  'марта',
  'мишель',
  'мэтт',
  'эндрю',
  'кейси',
  'тоби',
  'джин',
  'салли',
  'иисус',
  'саймон',
  'марти',
  'виктор',
  'джейсон',
  'софи',
  'донна',
  'джейк',
  'джейн',
  'чикаго',
  'париж',
  'америке',
  'франции',
  'мисс',
  'миссис',
  'месье',
  'мадам',
  'мистера',
  'леди',
  'сэр',
  'окей',
  'алло',
  'аминь',
  'нибудь',
  'перевод',
  'сериале',
  'серия',
  'сезон',
  'господи',
  'господь',
  'бога',
  'богу',
  'богом',
  'чувак',
  'мужик',
  'детка',
  'малыш',
  'малышка',
  'копы',
  'шериф',
  'ордер',
  'улики',
  'алиби',
  'джереми',
  'джонс',
  'джейми',
  'хэнк',
  'росс',
  'хелен',
  'мсье',
  'уильям',
  'стэн',
  'терри',
  'пенни',
  'дэниел',
  'элисон',
  'кайл',
  'джексон',
  'кэролайн',
  'луис',
  'джеки',
  'мари',
  'лорд',
};

/// Very common function words are skipped: a passphrase of «это было как»
/// is hard to remember.
const skipTopRussian = 300;

void main(List<String> args) {
  if (args.length != 2) {
    stderr.writeln(
      'usage: gen_password_dicts.dart <frequency_lists.coffee> <ru_50k.txt>',
    );
    exit(2);
  }
  for (var i = 0; i < 2; i++) {
    final got = sha256.convert(File(args[i]).readAsBytesSync()).toString();
    if (got != expectedSha256[i]) {
      stderr.writeln(
        '${args[i]}: SHA-256 $got != expected ${expectedSha256[i]}',
      );
      exit(1);
    }
  }
  final coffee = File(args[0]).readAsStringSync();
  final lists = <String, List<String>>{};
  final re = RegExp(r'^\s*(\w+)\s*:\s*"([^"]*)"', multiLine: true);
  for (final m in re.allMatches(coffee)) {
    lists[m[1]!] = m[2]!.split(',').where((w) => w.isNotEmpty).toList();
  }
  for (final name in limits.keys.where((k) => k != 'russian')) {
    if (!lists.containsKey(name)) {
      stderr.writeln('frequency_lists.coffee: list $name not found');
      exit(1);
    }
  }

  final ruLines = File(args[1]).readAsLinesSync();
  final russian = <String>[];
  final seen = <String>{};
  for (final line in ruLines) {
    final w = line.split(' ').first.trim().toLowerCase();
    if (w.isEmpty || !RegExp(r'^[а-яё-]+$').hasMatch(w)) continue;
    if (seen.add(w)) russian.add(w);
  }
  lists['russian'] = russian;

  final passphrase = <String>[];
  final cyr = RegExp(r'^[а-я]{4,8}$');
  for (final w in russian.skip(skipTopRussian)) {
    if (!cyr.hasMatch(w)) continue;
    if (bannedWords.contains(w) || bannedRoots.any(w.contains)) continue;
    passphrase.add(w);
    if (passphrase.length == 2048) break;
  }
  if (passphrase.length != 2048) {
    stderr.writeln('not enough Russian passphrase words: ${passphrase.length}');
    exit(1);
  }

  final out = StringBuffer()
    ..writeln('// GENERATED by tool/gen_password_dicts.dart. Do not edit.')
    ..writeln('// Sources: zxcvbn frequency_lists (MIT, Dropbox, Inc.);')
    ..writeln('// FrequencyWords ru_50k (CC-BY-SA 4.0, Hermit Dave).')
    ..writeln('// See assets/licenses/ in this package.')
    ..writeln('// ignore_for_file: lines_longer_than_80_chars')
    ..writeln()
    ..writeln('/// Ranked dictionaries: name → words separated by spaces, most')
    ..writeln('/// common first.')
    ..writeln('const passwordDictionaries = <String, String>{');
  for (final e in limits.entries) {
    // A few entries carry quotes or backslashes (coffee escapes); they
    // cannot be stored in the space-separated string and are dropped.
    final bad = RegExp(r"['\\$ ]");
    final words = lists[e.key]!
        .take(e.value)
        .map((w) => w.toLowerCase())
        .where((w) => !bad.hasMatch(w))
        .toList();
    out.writeln("  '${e.key}': '${words.join(' ')}',");
  }
  out
    ..writeln('};')
    ..writeln()
    ..writeln(
      '/// 2048 Russian words for generated passphrases (11 bits each).',
    )
    ..writeln("const passphraseWordsRussian = '${passphrase.join(' ')}';");
  const target = 'lib/src/crypto/password_dicts.g.dart';
  File(target).writeAsStringSync(out.toString());
  stdout.writeln('wrote $target');
}
