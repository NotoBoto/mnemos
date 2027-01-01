/// Test vectors (CRYPTO_SPEC.md section 13): the committed JSON files are
/// checked byte for byte against a fresh generation, and every vector is
/// also opened through the public API. The web reader reads the same files
/// (SHARE-9.2-b, web/test/format/vectors.ts).
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:sodium/sodium_sumo.dart' show SecureKey;
import 'package:test/test.dart';

import '../tool/vectors_generator.dart';
import '../tool/web_unicode_tables.dart';
import 'support/crypto_env.dart';

Map<String, Object?> load(String name) =>
    jsonDecode(File('test/vectors/$name.json').readAsStringSync())
        as Map<String, Object?>;

Uint8List h(Object? s) => hexDecode(s! as String);

List<int> u32be(int v) => [
  v >> 24 & 0xff,
  v >> 16 & 0xff,
  v >> 8 & 0xff,
  v & 0xff,
];

void main() {
  setUpAll(initCrypto);

  test('committed vectors equal a fresh generation (byte for byte)', () async {
    final fresh = await generateVectors(sodium);
    for (final e in fresh.entries) {
      final file = File('test/vectors/${e.key}.json');
      expect(file.existsSync(), isTrue, reason: e.key);
      expect(
        file.readAsStringSync().replaceAll('\r\n', '\n'),
        e.value,
        reason: '${e.key}.json differs: run tools/gen_vectors.sh and review',
      );
    }
  });

  test('CRYPTO-11-b web NFKC tables equal the core tables', () {
    final file = File(webUnicodeTablesPath);
    expect(file.existsSync(), isTrue);
    expect(
      file.readAsStringSync().replaceAll('\r\n', '\n'),
      webUnicodeTables(),
      reason:
          'web/src/format/unicode_tables.g.ts differs: run '
          'tools/gen_vectors.sh',
    );
  });

  test('CRYPTO-4.1-a NFKC vector', () {
    final v = load('nfkc');
    for (final c in (v['cases']! as List).cast<Map<String, Object?>>()) {
      expect(nfkc(c['in']! as String), c['out']);
    }
  });

  test('CRYPTO-3-a KDF vector', () {
    final v = load('kdf');
    final parent = crypto.secureCopy(h(v['parent']));
    addTearDown(parent.dispose);
    (v['subkeys']! as Map<String, Object?>).forEach((ctx, hex) {
      final k = crypto.deriveKey(parent, ctx);
      expect(hexOf(k.extractBytes()), hex, reason: ctx);
      k.dispose();
    });
  });

  test('CRYPTO-5.6-a padme vector', () {
    final v = load('padme');
    (v['padme']! as Map<String, Object?>).forEach((n, p) {
      expect(padme(int.parse(n)), p);
    });
  });

  test('CRYPTO-4.3-a keys.bin vector opens with password and recovery key', () {
    final v = load('keys_bin');
    for (final name in ['v1', 'v2_rotated']) {
      final c = v[name]! as Map<String, Object?>;
      final file = KeysFile.parse(h(c['keys_bin']));
      final svc = fastKeys();
      final ring = svc.openWithPassword(file, h(c['password_utf8']));
      addTearDown(ring.dispose);
      final mk = hexOf(ring.master(file.currentKeyVersion).extractBytes());
      expect(mk, name == 'v1' ? c['mk'] : c['mk_v2']);
      final rk = RecoveryKey.fromEntropyForVectors(
        crypto,
        h(c['recovery_entropy']),
      );
      addTearDown(rk.dispose);
      final ring2 = svc.openWithRecoveryKey(file, rk);
      addTearDown(ring2.dispose);
      expect(hexOf(ring2.master(file.currentKeyVersion).extractBytes()), mk);
      if (name == 'v2_rotated') {
        expect(
          hexOf(ring.master(1).extractBytes()),
          (c['old_keys']! as Map<String, Object?>)['1'],
        );
      }
    }
  });

  test('CRYPTO-4.1-a keys.bin vector from a password that is not NFKC opens '
      'with every form of it', () {
    final c = load('keys_bin')['v1_nfkc']! as Map<String, Object?>;
    final file = KeysFile.parse(h(c['keys_bin']));
    final typed = h(c['password_utf8']);
    final nfkcForm = h(c['nfkc_utf8']);
    expect(nfkcForm, isNot(typed), reason: 'the vector must need NFKC');
    for (final key in [
      'password_utf8',
      'password_other_form_utf8',
      'nfkc_utf8',
    ]) {
      final ring = fastKeys().openWithPassword(file, h(c[key]));
      addTearDown(ring.dispose);
      expect(hexOf(ring.master(1).extractBytes()), c['mk'], reason: key);
    }
  });

  test('CRYPTO-4.1-a keys.bin vectors with a leading U+FEFF: kept, as in '
      'the web reader; without it the password is wrong', () {
    for (final name in ['v1_bom', 'v1_bom2']) {
      final c = load('keys_bin')[name]! as Map<String, Object?>;
      final file = KeysFile.parse(h(c['keys_bin']));
      expect(
        passwordBytes(passwordFromUtf8(h(c['password_utf8']))),
        h(c['nfkc_utf8']),
        reason: name,
      );
      final ring = fastKeys().openWithPassword(file, h(c['password_utf8']));
      addTearDown(ring.dispose);
      expect(hexOf(ring.master(1).extractBytes()), c['mk'], reason: name);
      expect(
        () => fastKeys().openWithPassword(file, h(c['without_bom_utf8'])),
        throwsA(isA<WrongPasswordException>()),
        reason: name,
      );
    }
  });

  test('CRYPTO-4.3-g keys.bin vectors without a password and after it', () {
    final v = load('keys_bin');
    final none = v['v1_no_password']! as Map<String, Object?>;
    final file = KeysFile.parse(h(none['keys_bin']));
    expect(file.flags, none['flags']);
    expect(file.passwordUnset && file.recoveryKeyUnseen, isTrue);
    final rk = RecoveryKey.fromEntropyForVectors(
      crypto,
      h(none['recovery_entropy']),
    );
    addTearDown(rk.dispose);
    final ring = fastKeys().openWithRecoveryKey(file, rk);
    addTearDown(ring.dispose);
    expect(hexOf(ring.master(1).extractBytes()), none['mk']);
    final set = v['v1_password_set']! as Map<String, Object?>;
    final f2 = KeysFile.parse(h(set['keys_bin']));
    expect(f2.flags, set['flags']);
    expect(f2.passwordUnset, isFalse);
    final ring2 = fastKeys().openWithPassword(f2, h(set['password_utf8']));
    addTearDown(ring2.dispose);
    expect(hexOf(ring2.master(1).extractBytes()), set['mk']);
  });

  test('CRYPTO-4.3-g review of PR 64, minor 9: pw_unset without rk_unseen '
      'is read as it is; a flipped flag with the old keys_mac parses, opens '
      'MK and then fails keys_mac', () {
    final v = load('keys_bin');
    final seen = v['v1_pw_unset_rk_seen']! as Map<String, Object?>;
    final file = KeysFile.parse(h(seen['keys_bin']));
    expect(file.flags, seen['flags']);
    expect(file.passwordUnset, isTrue);
    expect(file.recoveryKeyUnseen, isFalse);
    final rk = RecoveryKey.fromEntropyForVectors(
      crypto,
      h(seen['recovery_entropy']),
    );
    addTearDown(rk.dispose);
    final ring = fastKeys().openWithRecoveryKey(file, rk);
    addTearDown(ring.dispose);
    expect(hexOf(ring.master(1).extractBytes()), seen['mk']);
    // No password exists: refused without Argon2id.
    expect(
      () => fastKeys().openWithPassword(file, Uint8List(0)),
      throwsA(isA<WrongPasswordException>()),
    );
    final flips = (v['flag_flipped']! as List).cast<Map<String, Object?>>();
    expect(flips, hasLength(2));
    for (final f in flips) {
      final file = KeysFile.parse(h(f['keys_bin']));
      expect(file.flags, f['flags'], reason: '${f['note']}');
      expect(f['expect'], 'keys_mac');
      if (f['password_utf8'] case final String pw) {
        expect(
          () => fastKeys().openWithPassword(file, h(pw)),
          throwsA(isA<IntegrityException>()),
          reason: '${f['note']}',
        );
      } else {
        final rk = RecoveryKey.fromEntropyForVectors(
          crypto,
          h(f['recovery_entropy']),
        );
        addTearDown(rk.dispose);
        expect(
          () => fastKeys().openWithRecoveryKey(file, rk),
          throwsA(isA<IntegrityException>()),
          reason: '${f['note']}',
        );
      }
    }
  });

  test(
    'CRYPTO-5 object vectors decrypt (incl. CRYPTO-5.6-b split tail)',
    () async {
      final list = jsonDecode(
        File('test/vectors/objects.json').readAsStringSync(),
      ) as List<Object?>;
      for (final o in list.cast<Map<String, Object?>>()) {
        if (!o.containsKey('part')) continue;
        final fk = crypto.secureCopy(h(o['fk']));
        final data = vectorPattern(
          o['data_length']! as int,
          o['data_pattern_seed']! as int,
        );
        final r = await ObjectReader.open(
          crypto: crypto,
          fk: fk,
          source: MemoryPartSource([h(o['part'])]),
          dataLength: data.length,
          partCount: 1,
        );
        expect(r.layout.totalLength, o['total_length'], reason: '${o['name']}');
        expect(await readAllOf(r), data, reason: '${o['name']}');
        await r.verifyTail();
        r.close();
        fk.dispose();
      }
    },
  );

  test('CRYPTO-5.7-b container vector: directory, nested files, range read '
      '(CRYPTO-5.7-c, CRYPTO-5.7-d, CRYPTO-5.7-f)', () async {
    final list = (jsonDecode(
      File('test/vectors/objects.json').readAsStringSync(),
    ) as List<Object?>).cast<Map<String, Object?>>();
    final byName = {for (final o in list) o['name']! as String: o};

    /// Rebuilds a whole part from its plaintext with the vector's FK and
    /// header (encryption with a given header is deterministic).
    Future<Uint8List> wholePart(Map<String, Object?> o, Uint8List plain) async {
      final fk = crypto.secureCopy(h(o['fk']));
      try {
        final b = BytesBuilder(copy: false);
        await for (final c in ObjectEncryptor(crypto).encrypt(
          fk: fk,
          header: PartHeader.decode(h(o['part_header'])).object,
          dataLength: plain.length,
          data: Stream.value(plain),
        )) {
          b.add(c.bytes);
        }
        final part = b.takeBytes();
        expect(
          hexOf(crypto.blake2b(part)),
          o['part_blake2b'],
          reason: '${o['name']}',
        );
        return part;
      } finally {
        fk.dispose();
      }
    }

    final box = byName['container (type 7)']!;
    expect(box['type'], 7);
    final spec = box['container']! as Map<String, Object?>;
    final nested = <Uint8List>[];
    final data = <Uint8List>[];
    for (final n in (spec['nested']! as List).cast<String>()) {
      final o = byName[n]!;
      final d = vectorPattern(
        o['data_length']! as int,
        o['data_pattern_seed']! as int,
      );
      data.add(d);
      nested.add(await wholePart(o, d));
    }
    final dir = h(spec['dir']);
    final plain = Uint8List.fromList([
      ...u32be(dir.length),
      ...dir,
      for (final n in nested) ...n,
    ]);
    expect(plain.length, box['data_length']);
    final part = await wholePart(box, plain);
    final fk = crypto.secureCopy(h(box['fk']));
    addTearDown(fk.dispose);
    final objectId = PartHeader.decode(part).object.objectId;
    final c = await openContainer(
      crypto,
      source: MemoryPartSource([part]),
      containerObjectId: objectId,
      containerFk: fk,
      containerSize: plain.length,
      partHash: h(box['part_blake2b']),
    );
    final entries = (spec['entries']! as List).cast<Map<String, Object?>>();
    expect(c.entries.length, entries.length);
    for (var i = 0; i < entries.length; i++) {
      final e = c.entries[i];
      expect(e.off, entries[i]['off']);
      expect(e.len, entries[i]['len']);
      expect(e.hidden, entries[i]['hidden']); // CRYPTO-7-g
      expect(c.nestedBytes(e), nested[i]);
      final opened = await openContainerEntry(crypto, c, e);
      expect(opened.data, data[i]);
      expect(opened.nestedBytes, nested[i]);
      final ranged = await readContainedFile(
        crypto,
        source: MemoryPartSource([part]),
        containerObjectId: objectId,
        containerFk: fk,
        containerSize: plain.length,
        off: e.off,
        len: e.len,
        objectId: e.objectId,
        fk: e.fk,
        size: e.size,
      );
      expect(ranged.nestedBytes, nested[i]);
      expect(ranged.data, data[i]);
    }
  });

  test('CRYPTO-6 envelope vectors open', () {
    final v = load('envelopes');
    final mk = v['mk']! as Map<String, Object?>;
    final ring = KeyRing(crypto, currentVersion: 2)
      ..addMaster(1, crypto.secureCopy(h(mk['1'])))
      ..addMaster(2, crypto.secureCopy(h(mk['2'])));
    addTearDown(ring.dispose);
    final codec = EnvelopeCodec(crypto, ring);
    final cap = v['caption']! as Map<String, Object?>;
    expect(
      codec.openCaption(
        minKeyVersion: 1,
        cap['text']! as String,
        objectId: h(cap['object_id']),
        partIndex: cap['part_index']! as int,
      ),
      h(cap['payload']),
    );
    final j = v['journal']! as Map<String, Object?>;
    expect(
      codec.openJournal(
        minKeyVersion: 1,
        j['text']! as String,
        storageId: h(j['storage_id']),
        channelEpoch: 0,
      ),
      h(j['payload']),
    );
    final e3 = v['journal_epoch_3']! as Map<String, Object?>;
    expect(
      codec.openJournal(
        minKeyVersion: 1,
        e3['text']! as String,
        storageId: h(e3['storage_id']),
        channelEpoch: 3,
      ),
      h(e3['payload']),
    );
    expect(
      () => codec.openJournal(
        minKeyVersion: 1,
        e3['text']! as String,
        storageId: h(e3['storage_id']),
        channelEpoch: 0,
      ),
      throwsA(isA<MnemosCryptoException>()),
    );
  });

  test('layout vectors: packs, journal block, mirror map and paths', () {
    final v = load('layouts');
    final thumbs = decodeThumbPack(
      gzipBytes(h((v['thumb_pack']! as Map)['plaintext'])),
    );
    expect(thumbs.map((t) => hexOf(t.$2)), ['ffd8ff', '']);
    final texts = decodeTextPack(
      gzipBytes(h((v['text_pack']! as Map)['cbor'])),
    );
    expect(texts.map((t) => t.$2), ['заметка', '']);
    final jb = v['journal_block']! as Map<String, Object?>;
    final ops = decodeBlockPlaintext(gzipBytes(h(jb['cbor'])));
    expect(ops.map((o) => o.type), jb['op_types']);
    expect((ops.first as KnownOp)['modified_at'], -86400000);
    final mm = v['mirror_map_batch']! as Map<String, Object?>;
    final batch = MirrorMapBatch.decode(h(mm['cbor']));
    expect(hexOf(batch.mirrorId), mm['mirror_id']);
    expect(batch.entries.map((e) => e.loc), [
      'meta/5-keys.bin',
      'journal/6.mnj',
      startsWith('objects/'),
      41,
      null,
    ]);
    final md = v['mirror_dates']! as Map<String, Object?>;
    final keys = KeyRing(crypto, currentVersion: 2);
    addTearDown(keys.dispose);
    for (final e in (md['mk']! as Map).entries) {
      keys.addMaster(int.parse(e.key as String), crypto.secureCopy(h(e.value)));
    }
    final dates = openMirrorDates(
      crypto: crypto,
      keys: keys,
      text: md['text']! as String,
    )!;
    expect((dates.keyVersion, dates.epoch), (md['key_version'], md['epoch']));
    expect(dates.rows, [
      for (final r in (md['rows']! as List).cast<Map<String, Object?>>())
        (
          id: r['id']! as int,
          date: r['date']! as int,
          kind: MirrorKind.of(r['kind']! as int)!,
          mark: mirrorMark(
            crypto,
            r['text'] as String?,
            r['file_name'] as String?,
          ),
        ),
    ]);
    expect(mirrorDatesPath(crypto, md['text']! as String), md['path']);
    for (final n in (md['negative']! as List).cast<Map<String, Object?>>()) {
      expect(
        openMirrorDates(crypto: crypto, keys: keys, text: n['text']! as String),
        isNull,
        reason: n['id']! as String,
      );
    }
    for (final p in (v['mirror_paths']! as List).cast<Map<String, Object?>>()) {
      final e = ChannelEntry(
        id: p['id']! as int,
        date: 0,
        text: p['text'] as String?,
        fileName: p['file_name'] as String?,
      );
      expect(DiskMirrorStore.pathFor(e), p['path']);
    }
    final pf = v['part_file_name']! as Map<String, Object?>;
    expect(parsePartFileName(pf['name']! as String), (
      pf['object_id'],
      pf['part_index'],
    ));
  });

  test('CRYPTO-9 fk_wrapped vectors open', () {
    final v = load('fk_wrapped');
    final ring = KeyRing(crypto, currentVersion: 1)
      ..addMaster(1, crypto.secureCopy(h(v['mk'])));
    addTearDown(ring.dispose);
    for (final (t, k) in [
      (ObjectType.indexSnapshot, 'snap'),
      (ObjectType.mirrorMap, 'mmap'),
    ]) {
      final fk = unwrapObjectKey(
        minKeyVersion: 1,
        crypto: crypto,
        keys: ring,
        type: t,
        objectId: h(v['object_id']),
        fkWrapped: h(v[k]),
      );
      expect(hexOf(fk.extractBytes()), v['fk']);
      fk.dispose();
    }
  });

  test('CRYPTO-7 caption vectors decode', () {
    final v = load('captions');
    expect(Caption.decode(h(v['with_cid'])).path, 'Видео/2026/отпуск.mp4');
    expect(Caption.decode(h(v['without_cid'])).cid, isNull);
    final t = v['truncated_path']! as Map<String, Object?>;
    final c = Caption.decode(h(t['cbor']));
    expect(c.pathTruncated, isTrue);
    expect((t['full_path']! as String).endsWith(c.path!), isTrue);
    expect(Caption.decode(h(v['snapshot'])).fkWrapped, isNotNull);
    // CRYPTO-7-g: hidden files; the others are not.
    expect(Caption.decode(h(v['with_cid'])).hidden, isFalse);
    for (final k in ['hidden', 'hidden_without_path']) {
      final hd = Caption.decode(h(v[k]));
      expect(hd.hidden, isTrue);
      expect(hd.encode(), h(v[k]));
    }
    final cut = Caption.decode(h(v['hidden_truncated_path']));
    expect((cut.hidden, cut.pathTruncated), (true, true));
    expect((t['full_path']! as String).endsWith(cut.path!), isTrue);
    // CRYPTO-7-f: a container caption.
    final box = Caption.decode(h(v['container']));
    expect(box.type, ObjectType.container);
    expect(box.partCount, 1);
    expect(box.path, isNull);
    final lim = v['mtime_limits']! as Map<String, Object?>;
    final max = lim['max_ms']! as int;
    expect(max, maxUserDateMs);
    expect(Caption.decode(h(lim['at_max'])).mtime, max);
    expect(Caption.decode(h(lim['at_min'])).mtime, -max);
    for (final m in [max + 1, -max - 1]) {
      final forged = (cborDecode(h(lim['at_max']))! as Map<Object, Object?>)
        ..['m'] = m;
      expect(
        () => Caption.decode(cborEncode(forged)),
        throwsA(isA<MalformedDataException>()),
      );
    }
  });

  test('CRYPTO-8-a cid vector', () async {
    final v = load('cid');
    final ring = KeyRing(crypto, currentVersion: 1)
      ..addMaster(1, crypto.secureCopy(h(v['mk_v1'])));
    addTearDown(ring.dispose);
    final data = vectorPattern(
      v['data_length']! as int,
      v['data_pattern_seed']! as int,
    );
    expect(hexOf(await contentId(crypto, ring, Stream.value(data))), v['cid']);
  });

  test('CRYPTO-11-b link wrap vector', () {
    final v = load('link_wrap');
    final k = unwrapLinkKey(
      crypto: crypto,
      password: h(v['password_utf8']),
      params: LinkKdfParams(
        salt: h(v['salt']),
        opsLimit: v['opslimit']! as int,
        memLimitKiB: v['memlimit_kib']! as int,
      ),
      invite: v['invite']! as String,
      msgId: v['msg_id']! as int,
      wrapped: h(v['wrapped']),
    );
    expect(hexOf(k.extractBytes()), v['mfk']);
    k.dispose();
  });

  test(
    'CRYPTO-11-b link password: the KDF input normalises it (NFKC, '
    'leading U+FEFF kept); every form opens, without the BOM it is wrong',
    () {
      final v = load('link_wrap');
      final c = v['nfkc']! as Map<String, Object?>;
      final params = LinkKdfParams(
        salt: h(v['salt']),
        opsLimit: v['opslimit']! as int,
        memLimitKiB: v['memlimit_kib']! as int,
      );
      SecureKey open(String key) => unwrapLinkKey(
        crypto: crypto,
        password: h(c[key]),
        params: params,
        invite: v['invite']! as String,
        msgId: v['msg_id']! as int,
        wrapped: h(c['wrapped']),
      );
      expect(c['nfkc_utf8'], isNot(c['password_utf8']));
      for (final key in [
        'password_utf8',
        'password_other_form_utf8',
        'nfkc_utf8',
      ]) {
        final k = open(key);
        expect(hexOf(k.extractBytes()), v['mfk'], reason: key);
        k.dispose();
      }
      expect(
        () => open('without_bom_utf8'),
        throwsA(isA<WrongPasswordException>()),
      );
    },
  );

  test('SHARE-5.1-a link fragment vectors parse and round-trip', () {
    final v = load('link_wrap');
    final fk = ShareLinkFragment.parse(v['fragment_k']! as String);
    expect(fk.invite, v['invite']);
    expect(fk.msgId, v['msg_id']);
    expect(hexOf(fk.manifestKey!), v['mfk']);
    expect(fk.password, isNull);
    expect(fk.encode(), v['fragment_k']);
    final fp = ShareLinkFragment.parse(v['fragment_p']! as String);
    expect(fp.manifestKey, isNull);
    expect(hexOf(fp.password!.params.salt), v['salt']);
    expect(fp.password!.params.opsLimit, v['opslimit']);
    expect(fp.password!.params.memLimitKiB, v['memlimit_kib']);
    expect(hexOf(fp.password!.wrapped), v['wrapped']);
    expect(fp.encode(), v['fragment_p']);
  });

  test('SHARE-4-a manifest vectors decode and the object opens', () async {
    final v = load('manifest');
    for (final name in ['full_cbor', 'minimal_cbor']) {
      final m = ShareManifest.decodeCbor(h(v[name]));
      expect(hexOf(m.encodeCbor()), v[name], reason: name);
    }
    final full = ShareManifest.decodeCbor(h(v['full_cbor']));
    expect(full.live, isTrue);
    expect(full.entries[1].msgs, [502, 503, 504]);
    expect(full.thumbPacks!.single.msgs, [505]);
    // Expiry in Unix seconds; expired only after it (SHARE-7-c).
    expect(full.expires, 1768300000);
    expect(full.isExpiredAt(1768300000), isFalse);
    expect(full.isExpiredAt(1768300001), isTrue);
    final mfk = crypto.secureCopy(h(v['mfk']));
    addTearDown(mfk.dispose);
    final opened = await openManifestObject(
      crypto: crypto,
      mfk: mfk,
      part: h(v['object_part']),
    );
    expect(hexOf(opened.encodeCbor()), v['full_cbor']);
  });

  test('CRYPTO-4.2-a recovery key vectors', () {
    final v = load('recovery_key');
    for (final c
        in (v['cases']! as List<Object?>).cast<Map<String, Object?>>()) {
      final rk = RecoveryKey.fromWords(
        crypto,
        (c['words']! as String).split(' '),
      );
      expect(hexOf(rk.entropy.extractBytes()), c['entropy']);
      rk.dispose();
    }
  });

  test('BIP39 reference vectors (256-bit entropy)', () {
    // From the BIP39 reference test vectors (trezor/python-mnemonic).
    final zero = RecoveryKey.fromWords(crypto, [
      ...List.filled(23, 'abandon'),
      'art',
    ]);
    expect(zero.entropy.extractBytes(), Uint8List(32));
    zero.dispose();
    final ff = RecoveryKey.fromWords(crypto, [
      ...List.filled(23, 'zoo'),
      'vote',
    ]);
    expect(ff.entropy.extractBytes(), List.filled(32, 0xff));
    ff.dispose();
  });
}
