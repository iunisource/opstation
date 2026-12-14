import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// A Storekeeper phone counts through the count functions only. Nothing under
/// lib/features/storekeeper may read or write a table directly.
void main() {
  test('storekeeper code never touches a table', () {
    final bad = <String>[];
    for (final f in Directory('lib/features/storekeeper').listSync(recursive: true).whereType<File>()) {
      if (!f.path.endsWith('.dart')) continue;
      final lines = f.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final l = lines[i];
        if (l.trimLeft().startsWith('//') || l.trimLeft().startsWith('///')) continue;
        if (RegExp(r'(_db|client|Supabase\.instance\.client)\s*\.\s*(from|storage|channel)\(|appDatabaseProvider').hasMatch(l)) bad.add('${f.path}:${i + 1}');
      }
    }
    expect(bad, isEmpty, reason: 'direct table access found: $bad');
  });
}
