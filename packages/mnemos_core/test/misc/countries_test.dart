import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

void main() {
  test('the list: every region once, names in both languages, a digit '
      'code; each shared code has one main region', () {
    expect(countries.length, greaterThan(230));
    expect({for (final c in countries) c.iso}.length, countries.length);
    for (final c in countries) {
      expect(c.code, matches(RegExp(r'^[1-9]\d{0,2}$')), reason: c.iso);
      expect(c.nameRu, isNotEmpty);
      expect(c.nameEn, isNotEmpty);
    }
    final codes = <String, int>{};
    for (final c in countries) {
      if (c.main) codes[c.code] = (codes[c.code] ?? 0) + 1;
    }
    expect(codes['1'], 1);
    expect(codes['7'], 1);
  });

  test('search: a name in Russian or English, another name, ё as е, a '
      'code with or without «+»', () {
    List<String> isos(String q, [String l = 'ru']) => [
      for (final c in searchCountries(q, l)) c.iso,
    ];
    expect(isos('росс'), contains('RU'));
    expect(isos('russ'), contains('RU'));
    expect(isos('сша'), contains('US'));
    expect(isos('uk', 'en'), contains('GB'));
    expect(isos('Соединённые'), contains('US'));
    expect(isos('+7').take(1), ['RU']);
    expect(isos('7'), containsAll(['RU', 'KZ']));
    expect(isos('49'), ['DE']);
    expect(isos(''), hasLength(countries.length));
    expect(isos('zzzz'), isEmpty);
    expect(isos('+'), hasLength(countries.length));
    expect(isos('(7)').take(1), ['RU']);
    expect(isos('+7-').take(1), ['RU']);
    expect(isos('aland', 'en'), contains('AX'));
    // «о-в Мэн» sorts under «М», «Åland» under «A».
    final ruNames = [for (final c in searchCountries('', 'ru')) c.nameRu];
    expect(ruNames.indexOf('о-в Мэн'), lessThan(ruNames.indexOf('Нигер')));
    final en = [for (final c in searchCountries('', 'en')) c.nameEn];
    expect(en.indexOf('Åland Islands'), lessThan(en.indexOf('Belgium')));
    // Sorted by the name in the language asked.
    final ru = searchCountries('', 'ru');
    expect(ru.first.nameRu.compareTo(ru.last.nameRu), lessThan(0));
  });

  test('the country of a typed number: the longest code; the main region '
      'or the one picked; none for the test servers', () {
    expect(countryOfNumber('+7 900 000-00-00')?.iso, 'RU');
    final kz = countries.firstWhere((c) => c.iso == 'KZ');
    expect(countryOfNumber('+7 700', preferred: kz)?.iso, 'KZ');
    expect(countryOfNumber('+49 30')?.iso, 'DE');
    expect(countryOfNumber('+380 44')?.iso, 'UA');
    expect(countryOfNumber('+1')?.iso, 'US');
    expect(countryOfNumber('+99966 1234'), isNull);
    expect(countryOfNumber('900'), isNull);
    expect(countryOfNumber(''), isNull);
  });

  test('picking a country replaces only the code', () {
    final de = countries.firstWhere((c) => c.iso == 'DE');
    expect(withCountryCode('', de), '+49 ');
    expect(withCountryCode('+7 900 123', de), '+49 900 123');
    expect(withCountryCode('+380441234', de), '+49 441234');
    expect(withCountryCode('900 123', de), '+49 900 123');
    expect(withCountryCode('+', de), '+49 ');
    expect(withCountryCode('+7(900)1', de), '+49 (900)1');
    // An unknown code keeps its digits (review).
    expect(withCountryCode('+99966 1234', de), '+49 99966 1234');
    // The Russian trunk «8».
    final ru = countries.firstWhere((c) => c.iso == 'RU');
    expect(withCountryCode('8 900 123', ru), '+7 900 123');
    expect(withCountryCode('8 495 123', de), '+49 8 495 123');
  });
}
