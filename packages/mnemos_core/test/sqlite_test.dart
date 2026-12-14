import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

void main() {
  test('in-memory SQLite works for core tests', () {
    final db = sqlite3.openInMemory();
    addTearDown(db.close);
    db.execute('CREATE TABLE t (x INTEGER)');
    db.execute('INSERT INTO t VALUES (42)');
    expect(db.select('SELECT x FROM t').single['x'], 42);
  });

  test('workspace links SQLCipher (PRAGMA cipher_version)', () {
    final db = sqlite3.openInMemory();
    addTearDown(db.close);
    final rows = db.select('PRAGMA cipher_version');
    expect(
      rows,
      isNotEmpty,
      reason: 'plain SQLite was loaded instead of SQLCipher',
    );
  });
}
