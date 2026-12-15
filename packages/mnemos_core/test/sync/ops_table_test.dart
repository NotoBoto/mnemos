// The field table of INDEX_SYNC_SPEC.md 4.4 (SYNC-4.4-a, independent reader
// question Q11) must be exactly the schema of `sync/ops.dart`: a second
// implementation writes its operation schema from the table alone.
//
// On a mismatch the test prints the table rendered from the code; the spec
// is fixed by hand (spec first, then code).
import 'dart:io';

import 'package:mnemos_core/mnemos_core.dart';
import 'package:test/test.dart';

const _begin = '<!-- ops-table:begin -->';
const _end = '<!-- ops-table:end -->';

String _type(Field f) {
  String range(String base) {
    if (f.min == null && f.max == null) return base;
    final lo = f.min ?? 0;
    return f.max == null ? '$base ≥ $lo' : '$base $lo…${f.max}';
  }

  final t = switch (f.kind) {
    FieldKind.id => 'id',
    FieldKind.key => 'key',
    FieldKind.bytes => 'bytes',
    FieldKind.uint => range('uint'),
    FieldKind.text =>
      f.oneOf == null ? 'text' : 'text ∈ {${f.oneOf!.join(', ')}}',
    FieldKind.boolean => 'bool',
    FieldKind.any =>
      f.min == null && f.max == null ? 'any' : 'int ${f.min}…${f.max}',
    FieldKind.idList => '[id]',
    FieldKind.uintList => '[uint]',
    FieldKind.structList => '[{${f.nested!.map(_field).join('; ')}}]',
    FieldKind.struct => '{${f.nested!.map(_field).join('; ')}}',
  };
  return f.nullable ? '$t \\| null' : t;
}

String _field(Field f) => '${f.name}${f.optional ? '?' : ''}: ${_type(f)}';

String renderOpsTable() {
  final b = StringBuffer()
    ..writeln('| Операция | Поля |')
    ..writeln('|---|---|');
  for (final e in opSchemas.entries) {
    b.writeln(
      '| `${e.key}` | ${e.value.map((f) => '`${_field(f)}`').join('; ')} |',
    );
  }
  return b.toString();
}

void main() {
  test('INDEX_SYNC_SPEC.md 4.4 field table equals ops.dart (SYNC-4.4-a)', () {
    final spec = File('../../docs/INDEX_SYNC_SPEC.md').readAsStringSync();
    final a = spec.indexOf(_begin);
    final z = spec.indexOf(_end);
    expect(a, greaterThan(0), reason: 'table markers missing');
    final table = spec
        .substring(a + _begin.length, z)
        .replaceAll('\r\n', '\n')
        .trim();
    final expected = renderOpsTable().trim();
    if (table != expected) {
      stdout.writeln(expected);
    }
    expect(table, expected);
  });
}
