import 'dart:io';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

void main() {
  test('every bundled data set has a licence file', () {
    expect(thirdPartyDataNotices, hasLength(6));
    for (final n in thirdPartyDataNotices) {
      expect(
        File('assets/licenses/${n.licenceFile}').existsSync(),
        isTrue,
        reason: n.name,
      );
    }
  });
}
