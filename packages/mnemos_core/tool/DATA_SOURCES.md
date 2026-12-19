# Third-party data used by mnemos_core

Inputs of the generators in this folder. Raw inputs are **not** committed
(except the BIP39 list, which is used unmodified); download them into a new
folder outside the repository and pass the paths as arguments. Each
generator checks the SHA-256 below before doing anything.

| Data | Source (pinned) | SHA-256 of the input | Licence | Generator → output |
|---|---|---|---|---|
| BIP39 English list | `bitcoin/bips` @ `c1adae92e056679a24d0849d46a9909e5f3cbf93`, `bip-0039/english.txt` | `2f5eed53a4727b4bf8880d8f3f199efc90e58503646d9ff8eff3a2ed3b24dbda` (matches the widely published reference value; 2048 words) | MIT | `gen_bip39.dart` → `lib/src/crypto/bip39_english.dart`; copy in `assets/bip39/english.txt` |
| UCD 15.1.0 `UnicodeData.txt` | https://www.unicode.org/Public/15.1.0/ucd/UnicodeData.txt | `2fc713e6a31a87c4850a37fe2caffa4218180fadb5de86b43a143ddb4581fb86` | Unicode License v3 | `gen_unicode_tables.dart` → `lib/src/text/unicode_tables.g.dart` |
| UCD 15.1.0 `DerivedNormalizationProps.txt` | https://www.unicode.org/Public/15.1.0/ucd/DerivedNormalizationProps.txt | `8875dccee2bc1a7c1fe568a3b502a9e78c9e0495afd96b6568b4294d0ed1f7e1` | Unicode License v3 | same |
| UCD 15.1.0 `CaseFolding.txt` (statuses C and F, `name_key`) | https://www.unicode.org/Public/15.1.0/ucd/CaseFolding.txt | `4e55acfdc32825a22e87670e9056a3bf94ad7c5400065778e9e10f8314372bcf` | Unicode License v3 | same |
| UCD 15.1.0 `NormalizationTest.txt` (tests only) | https://www.unicode.org/Public/15.1.0/ucd/NormalizationTest.txt | `871238e37e3be0696ec2bd0891119a041b052da1a84485eda05a5438724b223e` | Unicode License v3 | `test/crypto/password_test.dart` with `MNEMOS_NORMALIZATION_TEST=<path>` |
| zxcvbn frequency lists | `dropbox/zxcvbn` @ `67c4ece9efc40c9d0a1d7d995b2b22a91be500c2`, `src/frequency_lists.coffee` | `664d32190713e42b7726072a5cf7533bd4a469e5588c7c1bd2ff9485cdf83276` | MIT | `gen_password_dicts.dart` → `lib/src/crypto/password_dicts.g.dart` |
| zxcvbn 4.4.2 (reference scores, tests only) | npm `zxcvbn@4.4.2`, `dist/zxcvbn.js`; package integrity `sha512-Bq0B+ixT/DMyG8kgX2xWcI5jUvCwqrMxSFam7m0lAf78nf04hv6lNCsyLYdyYTrCVMqNDY/206K7eExYCeSyUQ==` | `f42c651f40506acb6b662490f338dd47a5951d3312039c4ab8fe5090484f351a` (`dist/zxcvbn.js`) | MIT | `zxcvbn_reference.mjs` (run with Node, steps in the file) → `test/crypto/zxcvbn_reference.json`, checked by `test/crypto/zxcvbn_reference_test.dart` (CRYPTO-4.1-d). Only the scores are committed, not zxcvbn |
| FrequencyWords Russian | `hermitdave/FrequencyWords` @ `525f9b560de45753a5ea01069454e72e9aa541c6`, `content/2018/ru/ru_50k.txt` | `6095f507cc167488ec66ada5a85ac50433503a08ad24a07c6eabdf54352c4e7f` | CC BY-SA 4.0 | same |
| CLDR 46.0.0 territory names, Russian | `unicode-org/cldr-json` @ `46.0.0`, `cldr-json/cldr-localenames-full/main/ru/territories.json` | `46221e1b3671e9b1c81f53fc64cb067c212a89378805e85afeae9917f6f7a436` | Unicode License v3 | `gen_countries.dart` → `lib/src/text/countries.g.dart` (pass it as `ru.json`) |
| CLDR 46.0.0 territory names, English | same, `main/en/territories.json` | `1680061bdad3a8a6591550e70f66d5bb375a1d10473236ceeeee5243cb51b028` | Unicode License v3 | same (as `en.json`) |
| libphonenumber metadata | `google/libphonenumber` @ `v8.13.52`, `resources/PhoneNumberMetadata.xml` | `ea4ced6d5b86f6f55310ab0b59bb921f7f96b1c8b15416293681715bca56c5aa` | Apache-2.0 (`LICENSE` of the same tag; the repository has no `NOTICE`) | same; only region codes, calling codes and the main region of a shared code are taken |

Licence texts and attributions: `assets/licenses/`. The list for the app's
licences screen (MNEMOS_REQUIREMENTS.md §9) is `thirdPartyDataNotices` in
`lib/src/third_party_notices.dart`.

Regenerate (from the repository root):

```
bash tools/gen_bip39.sh
bash tools/gen_unicode_tables.sh <ucd-folder>
bash tools/gen_password_dicts.sh <frequency_lists.coffee> <ru_50k.txt>
bash tools/gen_countries.sh <folder with ru.json, en.json, PhoneNumberMetadata.xml>
```
