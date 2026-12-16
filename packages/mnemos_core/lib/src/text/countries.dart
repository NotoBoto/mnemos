/// Countries of the phone field (requirements 8.4, the login step): names
/// in Russian and English (CLDR) and calling codes (libphonenumber); see
/// `tool/DATA_SOURCES.md`.
library;

part 'countries.g.dart';

/// One country or territory with its calling code.
final class Country {
  /// Created by the generated list only.
  const Country(
    this.iso,
    this.code,
    this.nameRu,
    this.nameEn,
    this.also, {
    this.main = false,
  });

  /// ISO 3166 region code, `RU`.
  final String iso;

  /// Calling code without «+», `7`.
  final String code;

  /// Name in Russian.
  final String nameRu;

  /// Name in English.
  final String nameEn;

  /// Other names for the search («США», «UK»), joined by «|».
  final String also;

  /// The main region of a shared code (`US` for 1, `RU` for 7).
  final bool main;

  /// The name in [languageCode] (`ru` or anything else for English).
  String name(String languageCode) => languageCode == 'ru' ? nameRu : nameEn;
}

/// All countries, in the generated order (by region code).
const List<Country> countries = _countries;

String _key(String s) => s
    .toLowerCase()
    .replaceAll('ё', 'е')
    .replaceAllMapped(RegExp('[àáâãäå]'), (_) => 'a')
    .replaceAllMapped(RegExp('[çč]'), (_) => 'c')
    .replaceAllMapped(RegExp('[èéêë]'), (_) => 'e')
    .replaceAllMapped(RegExp('[ìíîï]'), (_) => 'i')
    .replaceAllMapped(RegExp('[òóôõö]'), (_) => 'o')
    .replaceAllMapped(RegExp('[ùúûü]'), (_) => 'u');

/// The sort key: «о-в Мэн» and «о-ва Кука» sort by the island's name.
String _sortKey(String s) => _key(s).replaceFirst(RegExp(r'^о-ва? '), '');

/// Countries sorted by their name in [languageCode].
List<Country> countriesByName(String languageCode) => [...countries]
  ..sort(
    (a, b) =>
        _sortKey(a.name(languageCode))
            .compareTo(_sortKey(b.name(languageCode))),
  );

/// Countries whose name in either language, another name, region code or
/// calling code has [query]; all of them for an empty query. «+7» and «7»
/// find the code; letters find names from any of their words.
List<Country> searchCountries(String query, String languageCode) {
  final all = countriesByName(languageCode);
  final q = _key(query.trim());
  if (q.isEmpty) return all;
  final digits = q.replaceAll(RegExp(r'[\s+\-()]'), '');
  if (digits.isEmpty) return all; // «+» alone
  if (RegExp(r'^\d+$').hasMatch(digits)) {
    return [
      for (final c in all)
        if (c.code.startsWith(digits)) c,
    ]..sort((a, b) {
      // The exact code first, its main region at the top.
      final x = a.code == digits ? 0 : 1;
      final y = b.code == digits ? 0 : 1;
      if (x != y) return x - y;
      return (a.main ? 0 : 1) - (b.main ? 0 : 1);
    });
  }
  bool has(String s) => _key(s).contains(q);
  return [
    for (final c in all)
      if (has(c.nameRu) ||
          has(c.nameEn) ||
          has(c.also) ||
          c.iso.toLowerCase() == q)
        c,
  ];
}

/// The country of a number typed with its code (`+7 900…`): the longest
/// calling code it starts with; for a shared code, [preferred] if it has
/// that code, else the main region. Null without «+» or for an unknown
/// code (the test servers' `+999…`).
Country? countryOfNumber(String number, {Country? preferred}) {
  final t = number.trimLeft();
  if (!t.startsWith('+')) return null;
  final d = t.replaceAll(RegExp(r'\D'), '');
  for (var len = d.length < 3 ? d.length : 3; len > 0; len--) {
    final code = d.substring(0, len);
    if (preferred != null && preferred.code == code) return preferred;
    Country? first;
    for (final c in countries) {
      if (c.code != code) continue;
      if (c.main) return c;
      first ??= c;
    }
    if (first != null) return first;
  }
  return null;
}

/// [number] with its calling code replaced by [country]'s (`+7 ` for a
/// field that is empty or has no code). The digits of an unknown code
/// stay (they may be the number); a Russian or Kazakh trunk «8» before a
/// number typed without «+» goes.
String withCountryCode(String number, Country country) {
  final old = countryOfNumber(number);
  var rest = number.trimLeft();
  if (old != null) {
    rest = rest.substring(1).trimLeft();
    var digits = old.code.length;
    var i = 0;
    while (digits > 0 && i < rest.length) {
      if (RegExp(r'\d').hasMatch(rest[i])) digits--;
      i++;
    }
    rest = rest.substring(i);
  } else if (rest.startsWith('+')) {
    rest = rest.substring(1);
  } else if (country.code == '7' && RegExp(r'^8[\s(-]*9').hasMatch(rest)) {
    rest = rest.substring(1);
  }
  rest = rest.trimLeft();
  return '+${country.code} $rest';
}
