import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';

/// CRYPTO-4.3-g, CRYPTO-4.1-f: what a device without MK can tell about the
/// storage password, and that a planted copy cannot hide the password field.
void main() {
  setUpAll(initCrypto);

  test('CRYPTO-4.3-g no keys.bin: none', () async {
    final channel = InMemoryChannelBackend(random: null);
    expect(
      await storagePasswordState(channel: channel),
      StoragePasswordState.none,
    );
  });

  test('CRYPTO-4.1-f a storage without a password: unset', () async {
    final channel = InMemoryChannelBackend(random: null);
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      prepared: prepareStorage(crypto: crypto, keysService: fastKeys()),
    );
    addTearDown(s.keys.dispose);
    s.recoveryKey?.dispose();
    expect(
      await storagePasswordState(channel: channel, storageId: s.storageId),
      StoragePasswordState.unset,
    );
  });

  test('CRYPTO-4.3-g one copy with a password is enough: set', () async {
    final channel = InMemoryChannelBackend(random: null);
    final svc = fastKeys();
    final prepared = prepareStorage(crypto: crypto, keysService: svc);
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      prepared: prepared,
    );
    addTearDown(s.keys.dispose);
    s.recoveryKey?.dispose();
    // The first device sets a password: a second copy without pw_unset.
    final next = svc.changePassword(prepared.keysFile, s.keys, pw('pass'));
    await channel.sendDocumentMessage(keysFileName, next.encode());
    expect(
      await storagePasswordState(channel: channel, storageId: s.storageId),
      StoragePasswordState.set,
    );
  });

  test('CRYPTO-4.3-g copies of another storage are ignored', () async {
    final channel = InMemoryChannelBackend(random: null);
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      prepared: prepareStorage(crypto: crypto, keysService: fastKeys()),
    );
    addTearDown(s.keys.dispose);
    s.recoveryKey?.dispose();
    final other = fastKeys().create(pw('other storage'));
    addTearDown(other.keyRing.dispose);
    addTearDown(other.recoveryKey.dispose);
    await channel.sendDocumentMessage(keysFileName, other.keysFile.encode());
    expect(
      await storagePasswordState(channel: channel, storageId: s.storageId),
      StoragePasswordState.unset,
    );
  });

  test('CRYPTO_SPEC.md 10: an empty storage without a password is told by '
      'its storage_id; a journal record, a file or a copy with a password '
      'is not empty', () async {
    final channel = InMemoryChannelBackend(random: null);
    final svc = fastKeys();
    final prepared = prepareStorage(crypto: crypto, keysService: svc);
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      prepared: prepared,
    );
    addTearDown(s.keys.dispose);
    s.recoveryKey?.dispose();
    expect(
      hexOf((await emptyStorageWithoutPassword(channel))!),
      hexOf(s.storageId),
    );
    final withFile = InMemoryChannelBackend(random: null);
    final s2 = await createStorage(
      crypto: crypto,
      channel: withFile,
      prepared: prepareStorage(crypto: crypto, keysService: svc),
    );
    addTearDown(s2.keys.dispose);
    s2.recoveryKey?.dispose();
    await withFile.sendDocumentMessage('${'ef' * 16}.1.mnm', Uint8List(10));
    expect(await emptyStorageWithoutPassword(withFile), isNull);
    final next = svc.changePassword(prepared.keysFile, s.keys, pw('pass'));
    await channel.sendDocumentMessage(keysFileName, next.encode());
    expect(await emptyStorageWithoutPassword(channel), isNull);
    expect(
      await emptyStorageWithoutPassword(InMemoryChannelBackend(random: null)),
      isNull,
    );
  });

  Future<(InMemoryChannelBackend, OpenedStorage)> unsetStorage() async {
    final channel = InMemoryChannelBackend(random: null);
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      prepared: prepareStorage(crypto: crypto, keysService: fastKeys()),
    );
    addTearDown(s.keys.dispose);
    s.recoveryKey?.dispose();
    return (channel, s);
  }

  Uint8List keysBytes(InMemoryChannelBackend channel) =>
      channel.documents[channel.messages
          .firstWhere((m) => m.fileName == keysFileName)
          .id]!;

  test('CRYPTO-4.3-g a copy that cannot be read (a newer format, an unknown '
      'flag, too large) is unknown, never unset: nothing may delete the '
      'storage', () async {
    final variants = <Uint8List Function(Uint8List)>[
      // A newer keys.bin format (NeedsNewerVersionException).
      (b) => Uint8List.fromList(b)..[9] = b[9] + 1,
      // An unknown flag bit (flags sit right before the 32-byte keys_mac).
      (b) => Uint8List.fromList(b)..[b.length - 33] |= 0x80,
      // Larger than any keys.bin of this version.
      (b) => Uint8List(maxKeysFileBytes + 1),
    ];
    for (final change in variants) {
      final (channel, s) = await unsetStorage();
      await channel.sendDocumentMessage(
        keysFileName,
        change(keysBytes(channel)),
      );
      expect(
        await storagePasswordState(channel: channel, storageId: s.storageId),
        StoragePasswordState.unknown,
      );
      expect(
        await storagePasswordState(channel: channel),
        StoragePasswordState.unknown,
      );
      expect(await emptyStorageWithoutPassword(channel), isNull);
      // Only an unreadable copy: still unknown, not none.
      final only = InMemoryChannelBackend(random: null);
      await only.sendDocumentMessage(keysFileName, change(keysBytes(channel)));
      expect(
        await storagePasswordState(channel: only),
        StoragePasswordState.unknown,
      );
    }
  });

  test('CRYPTO-4.3-g channelStorageId: the pinned copy, else the history; '
      'null for two storages', () async {
    final (channel, s) = await unsetStorage();
    expect(hexOf((await channelStorageId(channel))!), hexOf(s.storageId));
    final k = channel.messages.firstWhere((m) => m.fileName == keysFileName);
    await channel.setPinned(k.id, pinned: false);
    expect(hexOf((await channelStorageId(channel))!), hexOf(s.storageId));
    final other = fastKeys().create(pw('other storage'));
    addTearDown(other.keyRing.dispose);
    addTearDown(other.recoveryKey.dispose);
    await channel.sendDocumentMessage(keysFileName, other.keysFile.encode());
    expect(await channelStorageId(channel), isNull);
    expect(
      await channelStorageId(InMemoryChannelBackend(random: null)),
      isNull,
    );
  });

  test('CRYPTO-4.3-g allKeysCopiesUnset (review of PR 64, В1, minor 5): '
      'every copy, pinned and in the history, of any storage, readable '
      'with pw_unset, at least one', () async {
    final svc = fastKeys();
    final channel = InMemoryChannelBackend(random: null);
    final prepared = prepareStorage(crypto: crypto, keysService: svc);
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      prepared: prepared,
    );
    addTearDown(s.keys.dispose);
    s.recoveryKey?.dispose();
    expect(await allKeysCopiesUnset(channel), isTrue);
    expect(
      await allKeysCopiesUnset(InMemoryChannelBackend(random: null)),
      isFalse,
    );
    // «Защитить» on the first device: the new copy is sent, not pinned yet
    // (the pin failed, or the process was killed in between).
    final next = svc.changePassword(prepared.keysFile, s.keys, pw('pass'));
    final sent = await channel.sendDocumentMessage(keysFileName, next.encode());
    expect(await channel.pinnedMessages(), isNot(contains(sent.id)));
    expect(await allKeysCopiesUnset(channel), isFalse);
    // A copy of another storage with a password counts too (minor 5).
    final (two, _) = await unsetStorage();
    final other = fastKeys().create(pw('other storage'));
    addTearDown(other.keyRing.dispose);
    addTearDown(other.recoveryKey.dispose);
    await two.sendDocumentMessage(keysFileName, other.keysFile.encode());
    expect(await allKeysCopiesUnset(two), isFalse);
    // A copy it cannot read.
    final (bad, _) = await unsetStorage();
    await bad.sendDocumentMessage(
      keysFileName,
      Uint8List.fromList(keysBytes(bad))..[9] += 1,
    );
    expect(await allKeysCopiesUnset(bad), isFalse);
  });

  test('review of PR 64, В2: a photo, video, voice note, poll or sticker of '
      'the user (no text, no file name, no caption read) makes the channel '
      'not empty; only known Telegram service messages are skipped', () async {
    final (channel, s) = await unsetStorage();
    channel.post(null); // "channel created": a service message
    expect(
      hexOf((await emptyStorageWithoutPassword(channel))!),
      hexOf(s.storageId),
    );
    channel.post(null, service: false); // a photo of the user
    expect(await emptyStorageWithoutPassword(channel), isNull);
    final (captioned, _) = await unsetStorage();
    captioned.post(null, caption: 'my holiday', service: false);
    expect(await emptyStorageWithoutPassword(captioned), isNull);
  });

  test(
    'CRYPTO_SPEC.md 10: a post of the user makes the channel not empty',
    () async {
      final (channel, _) = await unsetStorage();
      await channel.sendText('a post of the user');
      expect(await emptyStorageWithoutPassword(channel), isNull);
    },
  );

  test('ПР-14 resumeCreatedStorage: keys.bin sent, the pin failed — it is '
      'pinned and the storage returned; not sent — null', () async {
    final channel = InMemoryChannelBackend(random: null);
    final draft = prepareStorage(crypto: crypto, keysService: fastKeys());
    addTearDown(draft.keyRing.dispose);
    addTearDown(draft.recoveryKey.dispose);
    expect(
      await resumeCreatedStorage(
        crypto: crypto,
        channel: channel,
        prepared: draft,
      ),
      isNull,
    );
    channel.injectFailure(const NetworkError('offline'), op: 'pin');
    await expectLater(
      createStorage(crypto: crypto, channel: channel, prepared: draft),
      throwsA(isA<NetworkError>()),
    );
    // The notice pin failed: nothing sent yet.
    expect(
      await resumeCreatedStorage(
        crypto: crypto,
        channel: channel,
        prepared: draft,
      ),
      isNull,
    );
    final sent = await channel.sendDocumentMessage(
      keysFileName,
      draft.keysFile.encode(),
    );
    final s = (await resumeCreatedStorage(
      crypto: crypto,
      channel: channel,
      prepared: draft,
    ))!;
    expect(hexOf(s.storageId), hexOf(draft.keysFile.storageId));
    expect(s.passwordUnset, isTrue);
    expect(await channel.pinnedMessages(), contains(sent.id));
  });

  test('decision 5б: holdsUserMessages and the deletion of only the '
      'messages of Mnemos — keys.bin and the notice first; the rest waits '
      'while a keys.bin copy is there', () async {
    final channel = InMemoryChannelBackend(random: null);
    final s = await createStorage(
      crypto: crypto,
      channel: channel,
      prepared: prepareStorage(crypto: crypto, keysService: fastKeys()),
    );
    addTearDown(s.keys.dispose);
    s.recoveryKey?.dispose();
    channel.post(null); // "channel created"
    final record = channel.post('μj1:record');
    final part = channel.post(
      null,
      fileName: '${'ab' * 16}.0.mnm',
      caption: 'μ1:x',
      bytes: Uint8List(4),
    );
    expect(await holdsUserMessages(channel), isFalse);
    final post = channel.post('my own post');
    final photo = channel.post(null, service: false);
    expect(await holdsUserMessages(channel), isTrue);
    expect(await finishMnemosDeletion(channel), isFalse);
    expect(channel.deleted, isEmpty);
    await deleteStorageMessages(
      channel,
      verified: (await unsetKeysCopies(channel))!,
    );
    expect(channel.deleted.take(2).toSet(), isNot(contains(record)));
    expect(channel.deleted, containsAll([record, part]));
    expect(
      channel.messages.where((m) => !channel.serviceMessages.contains(m.id)),
      hasLength(2),
    );
    expect([
      for (final m in channel.messages) m.id,
    ], containsAll([post, photo]));
    expect(channel.pinned, isEmpty);
    // A keys.bin copy sent meanwhile stops the rest.
    channel.post('μj1:late');
    await channel.sendDocumentMessage(keysFileName, Uint8List(10));
    expect(await finishMnemosDeletion(channel), isFalse);
    expect(channel.messages.any((m) => m.text == 'μj1:late'), isTrue);
  });

  group('decision 5б: a copy with a password sent during the deletion', () {
    late _Racy channel;
    late Uint8List protectedCopy;
    late int record;
    late int part;

    setUp(() async {
      channel = _Racy();
      final svc = fastKeys();
      final prepared = prepareStorage(crypto: crypto, keysService: svc);
      final s = await createStorage(
        crypto: crypto,
        channel: channel,
        prepared: prepared,
      );
      addTearDown(s.keys.dispose);
      s.recoveryKey?.dispose();
      protectedCopy = svc
          .changePassword(prepared.keysFile, s.keys, pw('pass'))
          .encode();
      record = channel.post('μj1:record');
      part = channel.post(
        null,
        fileName: '${'ab' * 16}.0.mnm',
        caption: 'μ1:x',
        bytes: Uint8List(4),
      );
      channel.post('my own post');
    });

    bool left(int id) => channel.messages.any((m) => m.id == id);
    bool protectedLeft() => channel.messages.any(
      (m) =>
          m.fileName == keysFileName &&
          hexOf(channel.documents[m.id]!) == hexOf(protectedCopy),
    );

    test('after the check, during the read of the deletion: nothing is '
        'deleted', () async {
      final verified = (await unsetKeysCopies(channel))!;
      channel.onHistory = () =>
          channel.post(null, fileName: keysFileName, bytes: protectedCopy);
      await expectLater(
        deleteStorageMessages(channel, verified: verified),
        throwsStateError,
      );
      expect(channel.deleted, isEmpty);
      expect(left(record) && left(part) && protectedLeft(), isTrue);
    });

    test('between the batches: the journal and the files stay', () async {
      final verified = (await unsetKeysCopies(channel))!;
      channel.onDelete = () =>
          channel.post(null, fileName: keysFileName, bytes: protectedCopy);
      await expectLater(
        deleteStorageMessages(channel, verified: verified),
        throwsStateError,
      );
      expect(channel.deletes, 1, reason: 'keys.bin and the notice only');
      expect(left(record) && left(part) && protectedLeft(), isTrue);
      expect(await finishMnemosDeletion(channel), isFalse);
      expect(left(record) && left(part), isTrue);
    });

    test('between the batches of the journal: the rest stays', () async {
      final records = [for (var i = 0; i < 250; i++) channel.post('μj1:$i')];
      final verified = (await unsetKeysCopies(channel))!;
      channel.deleteHook = 2;
      channel.onDelete = () =>
          channel.post(null, fileName: keysFileName, bytes: protectedCopy);
      await expectLater(
        deleteStorageMessages(channel, verified: verified),
        throwsStateError,
      );
      expect(channel.deletes, 2);
      expect(records.where(left), isNotEmpty);
      expect(protectedLeft(), isTrue);
    });
  });

  test('decision 5б: a document of the user named *.mnm is not of Mnemos', () {
    expect(
      isMnemosMessage(
        const ChannelEntry(id: 1, date: 1, fileName: 'notes.mnm'),
      ),
      isFalse,
    );
    expect(
      isMnemosMessage(
        ChannelEntry(id: 1, date: 1, fileName: '${'ab' * 16}.3.mnm'),
      ),
      isTrue,
    );
  });

  test(
    'decision 5б: a channel with a notes.mnm of the user keeps it',
    () async {
      final channel = InMemoryChannelBackend(random: null);
      final s = await createStorage(
        crypto: crypto,
        channel: channel,
        prepared: prepareStorage(crypto: crypto, keysService: fastKeys()),
      );
      addTearDown(s.keys.dispose);
      s.recoveryKey?.dispose();
      final notes = channel.post(
        null,
        fileName: 'notes.mnm',
        bytes: Uint8List(3),
      );
      expect(await holdsUserMessages(channel), isTrue);
      await deleteStorageMessages(
        channel,
        verified: (await unsetKeysCopies(channel))!,
      );
      expect([for (final m in channel.messages) m.id], [notes]);
    },
  );
}

/// Runs [onHistory] once on the next history read, [onDelete] once after
/// the [deleteHook]-th `deleteMessages`.
final class _Racy extends InMemoryChannelBackend {
  _Racy() : super(random: null);

  void Function()? onHistory;
  void Function()? onDelete;
  int deleteHook = 1;
  int deletes = 0;

  @override
  Future<List<ChannelEntry>> history({
    int afterId = 0,
    int limit = StorageChannel.batch,
  }) async {
    final f = onHistory;
    onHistory = null;
    f?.call();
    return super.history(afterId: afterId, limit: limit);
  }

  @override
  Future<void> deleteMessages(List<int> ids) async {
    await super.deleteMessages(ids);
    if (++deletes == deleteHook) {
      final f = onDelete;
      onDelete = null;
      f?.call();
    }
  }
}
