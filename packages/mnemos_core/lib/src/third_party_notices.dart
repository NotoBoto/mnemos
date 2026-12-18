/// Third-party data bundled in mnemos_core, for the app's licences screen
/// (MNEMOS_REQUIREMENTS.md §9). Licence texts are in `assets/licenses/` of this package
/// (Flutter asset path `packages/mnemos_core/assets/licenses/<file>`);
/// sources and hashes: `tool/DATA_SOURCES.md`.
library;

/// One bundled data set and its licence.
final class ThirdPartyNotice {
  /// Creates a notice.
  const ThirdPartyNotice({
    required this.name,
    required this.usedFor,
    required this.source,
    required this.licence,
    required this.licenceFile,
  });

  /// Name of the data set.
  final String name;

  /// What Mnemos uses it for.
  final String usedFor;

  /// Where it comes from (pinned version or commit).
  final String source;

  /// SPDX-style licence name.
  final String licence;

  /// File name in `assets/licenses/`.
  final String licenceFile;
}

/// All third-party data sets in mnemos_core.
const thirdPartyDataNotices = <ThirdPartyNotice>[
  ThirdPartyNotice(
    name: 'BIP39 English word list',
    usedFor: 'Recovery key words and generated passphrases',
    source: 'github.com/bitcoin/bips @ c1adae92, bip-0039/english.txt',
    licence: 'MIT',
    licenceFile: 'BIP39-MIT.txt',
  ),
  ThirdPartyNotice(
    name: 'Unicode Character Database 15.1.0',
    usedFor: 'Unicode normalisation of passwords and names',
    source: 'unicode.org/Public/15.1.0/ucd',
    licence: 'Unicode-3.0',
    licenceFile: 'UNICODE-LICENSE-V3.txt',
  ),
  ThirdPartyNotice(
    name: 'zxcvbn frequency lists',
    usedFor: 'Password strength estimate',
    source: 'github.com/dropbox/zxcvbn @ 67c4ece9',
    licence: 'MIT',
    licenceFile: 'ZXCVBN-MIT.txt',
  ),
  ThirdPartyNotice(
    name: 'FrequencyWords (Russian), Hermit Dave',
    usedFor: 'Password strength estimate',
    source: 'github.com/hermitdave/FrequencyWords @ 525f9b56, ru_50k.txt',
    licence: 'CC-BY-SA-4.0',
    licenceFile: 'FREQUENCYWORDS-CC-BY-SA-4.0.txt',
  ),
  ThirdPartyNotice(
    name: 'Unicode CLDR 46.0.0 territory names (ru, en)',
    usedFor: 'Country names in the phone number field',
    source: 'github.com/unicode-org/cldr-json @ 46.0.0',
    licence: 'Unicode-3.0',
    licenceFile: 'UNICODE-LICENSE-V3.txt',
  ),
  ThirdPartyNotice(
    name: 'libphonenumber metadata',
    usedFor: 'Calling codes in the phone number field',
    source:
        'github.com/google/libphonenumber @ v8.13.52, '
        'resources/PhoneNumberMetadata.xml',
    licence: 'Apache-2.0',
    licenceFile: 'LIBPHONENUMBER-APACHE-2.0.txt',
  ),
];
