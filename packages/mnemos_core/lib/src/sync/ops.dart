/// Journal operations v1 (INDEX_SYNC_SPEC.md 4.2) and their CBOR form
/// (section 4.4, SYNC-4.4-a).
///
/// An operation is a map with the type under `t` and named fields. Every
/// type has a field schema below; [Op.fromCbor] accepts only maps that match
/// it exactly. Anything else — an unknown type, an extra or missing field, a
/// wrong type or a value out of range — is an [UnknownOp], which stops
/// apply and makes the profile read-only (SYNC-4.2-u).
library;

import 'dart:typed_data';

import '../crypto/bytes.dart' show bytesEqual, hexOf;
import '../format/cbor.dart' show cborMaxInt, maxUserDateMs, maxUserDateSeconds;

/// Field kinds of the schema.
enum FieldKind {
  /// 16 bytes (node, album, share, device, object and send ids).
  id,

  /// 32 bytes (keys, hashes).
  key,

  /// Any byte string.
  bytes,

  /// Integer ≥ 0.
  uint,

  /// Text.
  text,

  /// `true` / `false`.
  boolean,

  /// Any CBOR value (setting values).
  any,

  /// Array of 16-byte ids.
  idList,

  /// Array of integers ≥ 0.
  uintList,

  /// Array of maps with the nested schema.
  structList,

  /// Map with the nested schema.
  struct,
}

final class Field {
  const Field(
    this.name,
    this.kind, {
    this.optional = false,
    this.nullable = false,
    this.min,
    this.max,
    this.oneOf,
    this.nested,
  });

  final String name;
  final FieldKind kind;

  /// May be absent.
  final bool optional;

  /// May be CBOR `null` (section 4.4 lists where).
  final bool nullable;

  /// Range for [FieldKind.uint].
  final int? min;
  final int? max;

  /// Allowed values for [FieldKind.text].
  final Set<String>? oneOf;

  /// Schema of [FieldKind.struct] and [FieldKind.structList] elements.
  final List<Field>? nested;
}

Field _id(String n, {bool opt = false, bool nul = false}) =>
    Field(n, FieldKind.id, optional: opt, nullable: nul);
Field _key(String n, {bool opt = false}) =>
    Field(n, FieldKind.key, optional: opt);
Field _uint(
  String n, {
  bool opt = false,
  bool nul = false,
  int? min,
  int? max,
}) =>
    Field(n, FieldKind.uint, optional: opt, nullable: nul, min: min, max: max);
Field _text(
  String n, {
  bool opt = false,
  bool nul = false,
  Set<String>? oneOf,
}) => Field(n, FieldKind.text, optional: opt, nullable: nul, oneOf: oneOf);
Field _bool(String n, {bool opt = false}) =>
    Field(n, FieldKind.boolean, optional: opt);

const _signedMax = cborMaxInt;

/// Dates of the user (taken, modified) in ms since 1970 are signed: a file
/// dated before 1970 keeps its date (INDEX_SYNC_SPEC.md 4.4, changed
/// 15.12.2026 by the stage 2 review), within ±[maxUserDateMs]
/// (SYNC-4.4-t): beyond it the operation is not understood.
Field _date(String n, {bool opt = false, bool nul = false}) => Field(
  n,
  FieldKind.any,
  optional: opt,
  nullable: nul,
  min: -maxUserDateMs,
  max: maxUserDateMs,
);

/// Share expiry in signed Unix seconds (SYNC-5.3-s, SHARING_SPEC.md 7).
Field _seconds(String n, {bool opt = false, bool nul = false}) => Field(
  n,
  FieldKind.any,
  optional: opt,
  nullable: nul,
  min: -maxUserDateSeconds,
  max: maxUserDateSeconds,
);

/// Latitude/longitude in degrees × 10^7 are signed (section 3.1 note).
Field _coord(String n, int limit, {bool opt = true, bool nul = false}) => Field(
  n,
  FieldKind.any,
  optional: opt,
  nullable: nul,
  min: -limit,
  max: limit,
);

final _mediaFields = <Field>[
  _date('taken_at', opt: true),
  _uint('width', opt: true),
  _uint('height', opt: true),
  _uint('duration_ms', opt: true),
  _uint('orientation', opt: true, max: 8),
  _coord('lat_e7', 900000000),
  _coord('lon_e7', 1800000000),
  _text('camera', opt: true),
  _id('live_pair_id', opt: true),
];

final _partFields = <Field>[_uint('msg_id', min: 1), _key('part_hash')];

/// Smallest nested object: a 96-byte header and one 16-byte tag
/// (CRYPTO-5.7-c, `len ≥ 112`).
const minNestedObjectLength = 112;

/// Largest plaintext of a container without padding, 128 MiB (CRYPTO-5.7-b).
const maxContainerPlaintext = 128 * 1024 * 1024;

/// Place of a nested object in a container: `o`, `off`, `len`
/// (INDEX_SYNC_SPEC.md 4.5, SYNC-4.5-b, SYNC-4.5-c, SYNC-7.3-d).
final _placeFields = <Field>[
  _uint('off'),
  _uint('len', min: minNestedObjectLength),
];

/// `in` of `object.add` and `object.reencrypt`: the file lies in container
/// `o` (SYNC-4.5-b).
final _inField = Field(
  'in',
  FieldKind.struct,
  optional: true,
  nested: [_id('o'), ..._placeFields],
);

/// Field schemas of every v1 operation type (INDEX_SYNC_SPEC.md 4.2).
final Map<String, List<Field>> opSchemas = {
  'device.register': [
    _id('device_id'),
    _text('name'),
    _text('platform'),
    _text('app_version', opt: true),
    _uint('rules_max', min: 1),
  ],
  'device.seen': [_uint('upto_msg')],
  'device.retire': [_id('device_id')],
  'object.add': [
    _id('object_id'),
    _uint('type', min: 1, max: 8),
    _key('fk'),
    _uint('size'),
    _key('cid', opt: true),
    _text('mime'),
    _bool('padded'),
    Field('parts', FieldKind.structList, nested: _partFields),
    _inField,
    Field('media', FieldKind.struct, optional: true, nested: _mediaFields),
  ],
  'object.set_cid': [_id('object_id'), _key('cid')],
  'object.reencrypt': [
    _id('old_object_id'),
    _id('new_object_id'),
    _key('fk'),
    Field('parts', FieldKind.structList, nested: _partFields),
    _inField,
  ],
  'node.create': [
    _id('node_id'),
    _id('parent_id', nul: true),
    _uint('kind', min: 1, max: 3),
    _text('name'),
    _id('object_id', opt: true),
    _id('target_id', opt: true),
    _date('modified_at'),
  ],
  'node.rename': [_id('node_id'), _text('name')],
  'node.move': [_id('node_id'), _id('parent_id', nul: true)],
  'node.set': [
    _id('node_id'),
    _bool('starred', opt: true),
    _uint('color', opt: true, nul: true, max: 0xffffffff),
    _text('description', opt: true, nul: true),
    _bool('hidden', opt: true),
    _bool('archived', opt: true),
  ],
  'node.version': [
    _id('node_id'),
    _id('object_id'),
    _id('base_object_id'),
    _date('modified_at'),
  ],
  'node.revert': [_id('node_id'), _id('object_id')],
  'node.trash': [_id('node_id')],
  'node.untrash': [_id('node_id')],
  'node.purge': [_id('node_id'), _bool('expired', opt: true)],
  'conflict.resolve': [
    _id('node_id'),
    _id('keep', opt: true),
    Field(
      'split',
      FieldKind.structList,
      optional: true,
      nested: [_id('object_id'), _id('new_node_id')],
    ),
  ],
  'media.edit': [
    _id('object_id'),
    _date('taken_at', opt: true, nul: true),
    _coord('lat_e7', 900000000, nul: true),
    _coord('lon_e7', 1800000000, nul: true),
  ],
  'thumbs.add': [
    _id('pack_id'),
    Field(
      'entries',
      FieldKind.structList,
      nested: [
        _id('object_id'),
        _uint('size_class', min: 1, max: 2),
        _uint('idx'),
      ],
    ),
  ],
  'texts.add': [
    _id('pack_id'),
    Field(
      'entries',
      FieldKind.structList,
      nested: [_id('object_id'), _uint('idx')],
    ),
  ],
  'packs.repack': [
    Field('old_pack_ids', FieldKind.idList),
    _id('new_pack_id'),
    Field(
      'entries',
      FieldKind.structList,
      nested: [
        _id('object_id'),
        _uint('idx'),
        _uint('size_class', opt: true, min: 1, max: 2),
      ],
    ),
  ],
  // Container repacked without collected files (SYNC-7.3-d).
  'container.repack': [
    _id('old_object_id'),
    _id('new_object_id'),
    Field(
      'entries',
      FieldKind.structList,
      nested: [_id('object_id'), ..._placeFields],
    ),
  ],
  'album.create': [
    _id('album_id'),
    _text('name'),
    _id('cover', opt: true),
    _uint('sort', opt: true),
  ],
  'album.update': [
    _id('album_id'),
    _text('name', opt: true),
    _id('cover', opt: true),
    _uint('sort', opt: true),
  ],
  'album.delete': [_id('album_id')],
  'album.add': [_id('album_id'), Field('node_ids', FieldKind.idList)],
  'album.remove': [_id('album_id'), Field('node_ids', FieldKind.idList)],
  'share.create': [
    _id('share_id'),
    _text('kind', oneOf: {'file', 'files', 'folder', 'album'}),
    _bool('live'),
    _key('mfk'),
    _bool('password'),
    _text('link_key', opt: true),
    _id('manifest_object', opt: true),
    _uint('manifest_msg_id', opt: true),
    _text('invite_hash', opt: true),
    Field('share_msg_ids', FieldKind.uintList),
    Field('node_ids', FieldKind.idList),
    _seconds('expires_at', opt: true),
    _text('title'),
    _text('note', opt: true),
    _text('owner', opt: true),
    _bool('allow_save'),
  ],
  'share.revoke': [_id('share_id'), _bool('expired', opt: true)],
  'share.update': [_id('share_id'), _uint('revision', min: 1)],
  // Share changes reach every owner device (SYNC-5.3-s, SHARE-6-g).
  'share.set': [
    _id('share_id'),
    _uint('revision', min: 1),
    _id('manifest_object'),
    _seconds('expires_at', opt: true, nul: true),
    _text('title', opt: true),
    _text('note', opt: true, nul: true),
    _text('owner', opt: true, nul: true),
    _bool('allow_save', opt: true),
  ],
  'share.rekey': [
    _id('share_id'),
    _uint('revision', min: 1),
    _key('mfk'),
    _bool('password'),
    _text('link_key', opt: true),
    _text('invite_hash', opt: true),
    _id('manifest_object'),
    _uint('manifest_msg_id', min: 1),
    Field('share_msg_ids', FieldKind.uintList),
  ],
  'share.publish': [
    _id('share_id'),
    _uint('revision', min: 1),
    _id('manifest_object'),
    Field('share_msg_ids', FieldKind.uintList),
  ],
  'setting.set': [
    _text('scope', oneOf: {'app', 'profile'}),
    _text('key'),
    const Field('value', FieldKind.any, optional: true, nullable: true),
  ],
  'object.gc': [_id('object_id')],
  'keys.update': [_uint('key_version', min: 1), _key('keys_hash')],
  'keys.rotate': [_uint('new_version', min: 2), _key('keys_hash')],
  'keys.reencrypt_progress': [_id('upto_object')],
  'checkpoint': [
    _uint('upto_msg'),
    _uint('rules_version', min: 1),
    _key('state_hash'),
  ],
  'rules.upgrade': [_uint('rules_version', min: 2)],
  'history.compact': [
    _id('snapshot_object'),
    _uint('upto_msg', min: 1),
    _key('state_hash'),
  ],
  'device.send': [
    _id('send_id'),
    _id('to_device'),
    _uint('kind', max: 2),
    _id('object_id', opt: true),
    _text('name', opt: true),
    _text('text', opt: true),
  ],
  'device.send_done': [_id('send_id')],
  'mirror.set': [
    _id('mirror_id'),
    _uint('kind', max: 1),
    _bool('enabled'),
    const Field('filter', FieldKind.bytes, optional: true),
    const Field('target', FieldKind.bytes, optional: true),
  ],
  'mirror.seen': [_id('mirror_id'), _uint('upto_msg')],
  'mirror.take': [_id('mirror_id')],
  'channel.switch': [
    _uint('epoch', min: 1),
    _id('storage_id'),
    _uint('from_upto_msg'),
    _id('snapshot_object'),
    _key('state_hash'),
  ],
};

/// One journal operation: type and validated fields.
///
/// Field values use the CBOR data model: `Uint8List` for ids, `int`, `String`,
/// `bool`, `List`, `Map<String, Object?>`. An absent optional field is not in
/// [fields]; a nullable field set to `null` is present with value `null`.
sealed class Op {
  const Op();

  String get type;

  /// Parses a decoded CBOR value. Never throws: whatever does not match the
  /// v1 schema becomes an [UnknownOp] (SYNC-4.2-u).
  static Op fromCbor(Object? value) {
    if (value is! Map<Object, Object?>) return UnknownOp('?', value);
    final t = value['t'];
    if (t is! String) return UnknownOp('?', value);
    final schema = opSchemas[t];
    if (schema == null) return UnknownOp(t, value);
    final fields = <String, Object?>{};
    for (final key in value.keys) {
      if (key is! String) return UnknownOp(t, value);
      if (key == 't') continue;
      if (!schema.any((f) => f.name == key)) return UnknownOp(t, value);
    }
    if (!_checkFields(schema, value, fields)) return UnknownOp(t, value);
    final op = KnownOp._(t, fields);
    if (!op._crossFieldValid()) return UnknownOp(t, value);
    return op;
  }

  /// The CBOR value (a map with `t`).
  Map<String, Object?> toCbor();
}

/// An operation of a v1 type that matched its schema.
final class KnownOp extends Op {
  KnownOp._(this.type, this.fields);

  /// Builds an operation and validates it like a parsed one. Throws
  /// [ArgumentError] when [fields] do not match the schema of [type].
  factory KnownOp(String type, Map<String, Object?> fields) {
    final op = Op.fromCbor({'t': type, ...fields});
    if (op is! KnownOp) {
      throw ArgumentError('operation $type does not match its schema');
    }
    return op;
  }

  @override
  final String type;
  final Map<String, Object?> fields;

  bool has(String name) => fields.containsKey(name);
  Object? operator [](String name) => fields[name];

  Uint8List id(String name) => fields[name]! as Uint8List;
  Uint8List? idOrNull(String name) => fields[name] as Uint8List?;
  int integer(String name) => fields[name]! as int;
  int? intOrNull(String name) => fields[name] as int?;
  String text(String name) => fields[name]! as String;
  String? textOrNull(String name) => fields[name] as String?;
  bool flag(String name) => fields[name]! as bool;
  List<Map<String, Object?>> structs(String name) => [
    for (final e in fields[name]! as List) (e as Map).cast<String, Object?>(),
  ];
  Map<String, Object?>? structOrNull(String name) =>
      (fields[name] as Map?)?.cast<String, Object?>();
  List<Uint8List> ids(String name) => [
    for (final e in fields[name]! as List) e as Uint8List,
  ];

  @override
  Map<String, Object?> toCbor() => {'t': type, ...fields};

  bool _crossFieldValid() {
    switch (type) {
      case 'node.create':
        final kind = integer('kind');
        final hasObj = has('object_id');
        final hasTarget = has('target_id');
        return switch (kind) {
          1 => !hasObj && !hasTarget,
          2 => hasObj && !hasTarget,
          _ => !hasObj && hasTarget,
        };
      case 'object.add':
        // `parts` is not empty exactly when there is no `in`; `in` only for
        // a file; a container has one part, padding, no `cid` and `media`
        // and at most 128 MiB of plaintext (INDEX_SYNC_SPEC.md 4.4 and 4.5,
        // CRYPTO-5.7-b).
        final parts = (fields['parts']! as List).length;
        final inside = has('in');
        if ((parts > 0) == inside) return false;
        return switch (integer('type')) {
          1 => true,
          7 =>
            !inside &&
                parts == 1 &&
                integer('size') <= maxContainerPlaintext &&
                flag('padded') &&
                !has('cid') &&
                !has('media'),
          _ => !inside,
        };
      case 'object.reencrypt':
        return (fields['parts']! as List).isNotEmpty != has('in') &&
            !bytesEqual(id('old_object_id'), id('new_object_id'));
      case 'container.repack':
        final entries = structs('entries');
        if (entries.isEmpty) return false;
        if (bytesEqual(id('old_object_id'), id('new_object_id'))) {
          return false;
        }
        final seen = <String>{};
        for (final e in entries) {
          if (!seen.add(hexOf(e['object_id']! as Uint8List))) return false;
        }
        // Places in the new container do not overlap (SYNC-7.3-d).
        final places = [
          for (final e in entries) (e['off']! as int, e['len']! as int),
        ]..sort((a, b) => a.$1.compareTo(b.$1));
        for (var i = 1; i < places.length; i++) {
          if (places[i - 1].$1 + places[i - 1].$2 > places[i].$1) return false;
        }
        return true;
      case 'conflict.resolve':
        return has('keep') != has('split') &&
            (!has('split') || (fields['split']! as List).isNotEmpty);
      case 'device.send':
        final kind = integer('kind');
        return switch (kind) {
          0 => has('object_id') && !has('text'),
          1 || 2 => !has('object_id') && has('text'),
          _ => false,
        };
      default:
        return true;
    }
  }
}

/// An operation this version does not understand (SYNC-4.2-u).
final class UnknownOp extends Op {
  const UnknownOp(this.type, this.raw);

  @override
  final String type;
  final Object? raw;

  @override
  Map<String, Object?> toCbor() =>
      raw is Map ? (raw! as Map).cast<String, Object?>() : {'t': type};
}

bool _checkFields(
  List<Field> schema,
  Map<Object, Object?> value,
  Map<String, Object?> out,
) {
  for (final f in schema) {
    if (!value.containsKey(f.name)) {
      if (f.optional) continue;
      return false;
    }
    final v = value[f.name];
    if (v == null) {
      if (!f.nullable) return false;
      out[f.name] = null;
      continue;
    }
    final checked = _checkValue(f, v);
    if (checked == null) return false;
    out[f.name] = checked;
  }
  return true;
}

/// Returns the (possibly normalised) value, or null if it does not match.
Object? _checkValue(Field f, Object v) {
  switch (f.kind) {
    case FieldKind.id:
      return v is Uint8List && v.length == 16 ? v : null;
    case FieldKind.key:
      return v is Uint8List && v.length == 32 ? v : null;
    case FieldKind.bytes:
      return v is Uint8List ? v : null;
    case FieldKind.uint:
      if (v is! int || v < 0) return null;
      if (f.min != null && v < f.min!) return null;
      if (f.max != null && v > f.max!) return null;
      return v;
    case FieldKind.text:
      if (v is! String) return null;
      if (f.oneOf != null && !f.oneOf!.contains(v)) return null;
      return v;
    case FieldKind.boolean:
      return v is bool ? v : null;
    case FieldKind.any:
      if (f.min != null || f.max != null) {
        // Signed bounded integer (coordinates).
        if (v is! int) return null;
        if (v < (f.min ?? -_signedMax) || v > (f.max ?? _signedMax)) {
          return null;
        }
      }
      return v;
    case FieldKind.idList:
      if (v is! List) return null;
      for (final e in v) {
        if (e is! Uint8List || e.length != 16) return null;
      }
      return v;
    case FieldKind.uintList:
      if (v is! List) return null;
      for (final e in v) {
        if (e is! int || e < 0) return null;
      }
      return v;
    case FieldKind.structList:
      if (v is! List) return null;
      final out = <Object?>[];
      for (final e in v) {
        final s = _checkStruct(f.nested!, e);
        if (s == null) return null;
        out.add(s);
      }
      return out;
    case FieldKind.struct:
      return _checkStruct(f.nested!, v);
  }
}

Map<String, Object?>? _checkStruct(List<Field> schema, Object? v) {
  if (v is! Map<Object, Object?>) return null;
  for (final k in v.keys) {
    if (k is! String || !schema.any((f) => f.name == k)) return null;
  }
  final out = <String, Object?>{};
  return _checkFields(schema, v, out) ? out : null;
}
