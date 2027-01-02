/// Keeps voucher lines in the order they were entered.
///
/// The database returns rows in whatever order it likes (an edited row can jump to the end), so lines
/// are put back in entry order here. A line's id carries its creation time ('soi_1798783435041',
/// 'sii_1798783435041_3'); the same order then follows the Sales Order into the Delivery Order and the
/// Sales Invoice, and into their prints.
class LineOrder {
  static final _idRe = RegExp(r'^[A-Za-z]+_(\d+)(?:_(\d+))?');

  /// (time in ms, index within the same instant), or null when the id holds no time.
  static List<int>? _key(Object? id) {
    final m = _idRe.firstMatch('$id');
    if (m == null) return null;
    var t = int.tryParse(m.group(1)!);
    if (t == null) return null;
    if (m.group(1)!.length >= 16) t = t ~/ 1000; // microseconds -> milliseconds
    return [t, int.tryParse(m.group(2) ?? '') ?? 0];
  }

  static int _cmp(List<int>? a, List<int>? b, int ia, int ib) {
    if (a != null && b != null) {
      final c = a[0].compareTo(b[0]);
      if (c != 0) return c;
      final d = a[1].compareTo(b[1]);
      if (d != 0) return d;
    } else if (a != null) {
      return -1; // lines with no time in their id go after the ones that have it
    } else if (b != null) {
      return 1;
    }
    return ia.compareTo(ib); // otherwise keep the order received
  }

  /// [rows] in entry order (by id).
  static List<Map<String, dynamic>> byEntry(Iterable<Map<String, dynamic>> rows) {
    final list = rows.toList();
    final idx = {for (var i = 0; i < list.length; i++) list[i]: i};
    list.sort((x, y) => _cmp(_key(x['id']), _key(y['id']), idx[x]!, idx[y]!));
    return list;
  }

  /// [rows] in the order of the lines they came from: each row's [refKey] names a line in [reference]
  /// (already in entry order). Rows that name no such line go after, in their own entry order.
  static List<Map<String, dynamic>> followingLines(
      Iterable<Map<String, dynamic>> rows, List<Map<String, dynamic>> reference, String refKey) {
    final pos = {for (var i = 0; i < reference.length; i++) '${reference[i]['id']}': i};
    final list = byEntry(rows); // own entry order is the tie-breaker
    final idx = {for (var i = 0; i < list.length; i++) list[i]: i};
    list.sort((x, y) {
      final px = pos['${x[refKey]}'], py = pos['${y[refKey]}'];
      if (px != null && py != null) return px.compareTo(py);
      if (px != null) return -1;
      if (py != null) return 1;
      return idx[x]!.compareTo(idx[y]!);
    });
    return list;
  }
}
