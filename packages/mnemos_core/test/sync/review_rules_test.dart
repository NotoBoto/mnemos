// Rules v1 revised before the freeze by the stage 2 review: state 4 is
// final under reference counting (SYNC-7.1-r, R1) and the device name in a
// conflict copy name is sanitized (SYNC-5.4-n, R2).
import 'dart:typed_data';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

import '../support/crypto_env.dart';
import '../support/sync_sim.dart';

void main() {
  setUpAll(initCrypto);

  late SimNet net;
  late SimDevice a, b;

  setUp(() async {
    net = SimNet(seed: 61);
    a = SimDevice(net, 'A');
    b = SimDevice(net, 'Work/Laptop\u0000');
    await a.run([register(a)]);
    await b.run([register(b)]);
    await a.pull();
  });

  tearDown(() {
    a.dispose();
    b.dispose();
  });

  test('SYNC-7.1-r: an object «вне зеркала» (state 4) never becomes live '
      'again when its last reference goes and comes back (R1)', () async {
    final f = net.id(), o = net.id();
    await a.run([objectAdd(net, o), fileNode(f, null, 'gone.jpg', o)]);
    await b.pull();
    // A channel switch from a filtered mirror left it without parts.
    for (final d in [a, b]) {
      d.engine.sql.exec('UPDATE objects SET state = 4 WHERE object_id = ?', [
        o,
      ]);
    }
    await a.run([
      op('node.trash', {'node_id': f}),
    ]);
    await a.run([
      op('node.purge', {'node_id': f}),
    ]);
    expect(objectState(a.engine.sql, o), 4);
    // The reference comes back (an offline edit of the tombstone → «Потерянные»).
    await b.pull();
    await b.run([
      op('node.revert', {'node_id': f, 'object_id': o}),
    ]);
    await a.pull();
    expect(objectState(a.engine.sql, o), 4);
    expect(objectState(b.engine.sql, o), 4);
    expect(a.hash, b.hash);
  });

  test('SYNC-5.4-n: a device name with `/` and NUL gives a valid copy name '
      '(R2)', () async {
    await a.run([
      op('setting.set', {
        'scope': 'profile',
        'key': 'conflicts',
        'value': 'copy',
      }),
    ]);
    final f = net.id(), o1 = net.id(), o2 = net.id(), o3 = net.id();
    await a.run([objectAdd(net, o1), fileNode(f, null, 'doc.txt', o1)]);
    await b.pull();
    a.enqueue([
      objectAdd(net, o2),
      op('node.version', {
        'node_id': f,
        'object_id': o2,
        'base_object_id': o1,
        'modified_at': 2,
      }),
    ]);
    b.enqueue([
      objectAdd(net, o3),
      op('node.version', {
        'node_id': f,
        'object_id': o3,
        'base_object_id': o1,
        'modified_at': 3,
      }),
    ]);
    a.push();
    b.push();
    await a.settle();
    await b.settle();
    await a.pull();
    final copy =
        a.engine.sql.one('SELECT name FROM nodes WHERE conflict_of = ?', [
              f,
            ])!['name']!
            as String;
    expect(copy, startsWith('doc (Work_Laptop_, '));
    expect(copy.contains('/'), isFalse);
    expect(copy.contains('\u0000'), isFalse);
    expect(sanitizeName(copy, isFile: true), copy);
    expect(a.hash, b.hash);
  });

  test('SYNC-4.4-a dates of the user are signed and within 2^53 - 1 '
      '(review F3, F7)', () {
    KnownOp node(Object modified) => KnownOp('node.create', {
      'node_id': Uint8List(16),
      'parent_id': null,
      'kind': 1,
      'name': 'старое',
      'modified_at': modified,
    });
    expect(node(-631152000000)['modified_at'], -631152000000);
    expect(() => node(cborMaxInt), throwsArgumentError);
  });

  test('SYNC-4.4-t dates of the user within ±8.64e15 ms: the boundary is '
      'accepted, one more is not understood; ATTACK', () {
    Map<Object, Object?> raw(String type, Map<String, Object?> f) =>
        KnownOp(type, f).toCbor() as Map<Object, Object?>;
    final ok = {
      'node_id': Uint8List(16),
      'parent_id': null,
      'kind': 1,
      'name': 'граница',
      'modified_at': 0,
    };
    for (final v in [maxUserDateMs, -maxUserDateMs]) {
      final op = Op.fromCbor(raw('node.create', {...ok, 'modified_at': v}));
      expect((op as KnownOp)['modified_at'], v);
      final edit = Op.fromCbor(
        raw('media.edit', {'object_id': Uint8List(16), 'taken_at': v}),
      );
      expect((edit as KnownOp)['taken_at'], v);
    }
    for (final v in [maxUserDateMs + 1, -maxUserDateMs - 1]) {
      expect(
        () => KnownOp('node.create', {...ok, 'modified_at': v}),
        throwsArgumentError,
        reason: 'a writer never writes it',
      );
      final forged = raw('node.create', ok)..['modified_at'] = v;
      expect(
        Op.fromCbor(forged),
        isA<UnknownOp>(),
        reason: 'not understood: read-only (SYNC-4.2-u)',
      );
      final forgedEdit = raw('media.edit', {
        'object_id': Uint8List(16),
        'taken_at': 0,
      })..['taken_at'] = v;
      expect(Op.fromCbor(forgedEdit), isA<UnknownOp>());
    }
    expect(clampUserDateMs(cborMaxInt), maxUserDateMs);
    expect(clampUserDateMs(-cborMaxInt), -maxUserDateMs);
    expect(clampUserDateMs(-5), -5);
  });
}
