// The cause of a refused profile opening reaches diagnostics, without
// numbers, names and channel ids (INVARIANTS.md #25; manual check of
// 20.12.2026: «Войти снова» ended in a refusal whose cause was written
// nowhere).
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mnemos/src/core/core_providers.dart';
import 'package:mnemos/src/core/open_refusal.dart';
import 'package:mnemos/src/core/profile_opener.dart';
import 'package:mnemos/src/core/profiles.dart';
import 'package:mnemos/src/core/strict_mode.dart';
import 'package:mnemos/src/first_run/first_run_providers.dart';
import 'package:mnemos/src/first_run/telegram_session.dart';
import 'package:mnemos/src/providers.dart';
import 'package:mnemos_core/mnemos_core.dart';
import 'package:sodium/sodium_sumo.dart';

import 'support.dart';

final class _RefusingOpener implements ProfileOpener {
  _RefusingOpener(this.error);
  final Object error;

  @override
  Future<bool> checkStrict(ProfileRecord r, Uint8List password) async => false;

  @override
  Future<ProfileConfig> config(
    ProfileRecord r, {
    AcceptedKeys? loginKeys,
    StrictSecret? secret,
    required bool unattended,
  }) async {
    secret?.wipe();
    throw error;
  }
}

void main() {
  late CryptoPrimitives crypto;
  setUpAll(() async {
    crypto = CryptoPrimitives(await SodiumSumoInit.init());
  });

  ProfileRecord record({bool strict = false}) => ProfileRecord(
    id: 'p-0000000a',
    name: 'Семейный архив',
    chatId: -1009876543210,
    storageId: Uint8List(16),
    deviceId: Uint8List(16),
    strict: strict,
  );

  test(
    'the line names the type, the Telegram code and TDLib\'s fixed text',
    () {
      expect(
        openRefusalLine(const ChannelNotFound('Chat not found')),
        'profile open refused: ChannelNotFound (Chat not found)',
      );
      expect(
        openRefusalLine(const ChannelError(400, 'CHANNEL_PRIVATE')),
        'profile open refused: ChannelError 400 (CHANNEL_PRIVATE)',
      );
      expect(
        openRefusalLine(const SessionLost('LoginPhone')),
        'profile open refused: SessionLost (LoginPhone)',
      );
      expect(
        openRefusalLine(const FloodWait(30)),
        'profile open refused: FloodWait',
      );
      // A strict profile stays locked: the cause behind it is told.
      expect(
        openRefusalLine(
          ProfileLocked(record(strict: true), cause: const NetworkError()),
        ),
        'profile open refused: NetworkError (network)',
      );
    },
  );

  test('baits: no number, name, id, link or path gets into the line', () {
    const baits = [
      'chat -1009876543210 not found',
      'user +79991234567',
      'Семейный архив',
      'https://t.me/+AbCdEf',
      r'C:\Users\me\photo.jpg',
      'file holiday.jpg',
      "can't open 'x'",
      // (review) Plain words: a name or a file without digits and signs.
      'Family',
      'holiday',
      'FAMILY',
      'Family photos',
    ];
    for (final b in baits) {
      for (final e in <Object>[
        ChannelNotFound(b),
        ChannelError(400, b),
        NetworkError(b),
        SessionLost(b),
        StateError(b),
        FileSystemException(b, b),
      ]) {
        final line = openRefusalLine(e);
        expect(
          line,
          anyOf(
            'profile open refused: ${e.runtimeType}',
            'profile open refused: ${e.runtimeType} 400',
          ),
          reason: b,
        );
      }
    }
  });

  Future<List<String>> refusedStart(Object error, {bool strict = false}) async {
    final lines = <String>[];
    final r = record(strict: strict);
    final support = await Directory.systemTemp.createTemp('mnemos_or');
    addTearDown(() => support.deleteSync(recursive: true));
    final c = ProviderContainer(
      overrides: [
        settingsStoreProvider.overrideWithValue(await newStore()),
        supportDirProvider.overrideWithValue(support.path),
        profilesFileProvider.overrideWithValue(
          MemoryProfilesFile(ProfileList([r], defaultId: r.id)),
        ),
        cryptoProvider.overrideWith((ref) async => crypto),
        telegramBuildProvider.overrideWithValue(
          const TelegramBuild(apiId: 1, apiHash: 'test', testDc: true),
        ),
        profileOpenerProvider.overrideWith(
          (ref) async => _RefusingOpener(error),
        ),
        diagLineProvider.overrideWithValue(lines.add),
      ],
    );
    addTearDown(c.dispose);
    final sub = c.listen(startupProvider, (_, _) {});
    addTearDown(sub.close);
    if (strict) {
      c.read(strictSecretsProvider)[r.id] = StrictSecret.password(
        Uint8List.fromList([1, 2, 3]),
      );
    }
    await expectLater(
      c.read(startupProvider.future),
      throwsA(strict ? isA<ProfileLocked>() : same(error)),
    );
    return lines;
  }

  test('a profile that does not open at start: the cause is written, the '
      'channel id is not', () async {
    final lines = await refusedStart(const ChannelNotFound('Chat not found'));
    expect(lines, ['profile open refused: ChannelNotFound (Chat not found)']);
  });

  test('a lost session is written too', () async {
    expect(await refusedStart(const SessionLost('LoginPhone')), [
      'profile open refused: SessionLost (LoginPhone)',
    ]);
  });

  test('a strict profile stays locked: the cause behind it is '
      'written', () async {
    expect(
      await refusedStart(
        const ChannelError(400, 'CHANNEL_PRIVATE'),
        strict: true,
      ),
      ['profile open refused: ChannelError 400 (CHANNEL_PRIVATE)'],
    );
  });
}
