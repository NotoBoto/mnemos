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
| FrequencyWords Russian | `hermitdave/FrequencyWords` @ `525f9b560de45753a5ea01069454e72e9aa541c6`, `content/2018/ru/ru_50k.txt` | `6095f507cc167488ec66ada5a85ac50433503a08ad24a07c6eabdf54352c4e7f` | CC BY-SA 4.0 | same |

Licence texts and attributions: `assets/licenses/`. The list for the app's
licences screen (MNEMOS_REQUIREMENTS.md §9) is `thirdPartyDataNotices` in
`lib/src/third_party_notices.dart`.

Regenerate (from the repository root):

```
bash tools/gen_bip39.sh
bash tools/gen_unicode_tables.sh <ucd-folder>
bash tools/gen_password_dicts.sh <frequency_lists.coffee> <ru_50k.txt>
```
