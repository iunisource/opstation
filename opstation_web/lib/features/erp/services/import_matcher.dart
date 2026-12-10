// Matching of names printed on an imported document to the organisation's own
// products and customers. Plain Dart (no Flutter) so it can be tested on its own.
//
// The rule that matters: numbers and units are part of the name. "Tube Light 18W"
// and "Tube Light 9W" share every word but are different products, so a
// disagreement in the numbers caps the score and the line is never auto-picked.

enum MatchKind {
  /// Same name after cleaning, or the printed code is the product's SKU / barcode.
  exact,

  /// A match the user confirmed on an earlier import.
  alias,

  /// One clear best match. Pre-selected, but the user confirms it.
  suggested,

  /// Several close candidates (or one weak one). The user picks.
  ambiguous,

  /// Nothing close.
  none,
}

class MatchCandidate {
  MatchCandidate(this.id, this.name, this.score, {this.sku, this.conflict = false});
  final String id;
  final String name;
  final String? sku;
  final double score;

  /// A number printed on the document (12 in "12W") that this product's name does not have.
  final bool conflict;
}

class MatchResult {
  MatchResult(this.kind, this.candidates);
  final MatchKind kind;

  /// Best first. For [MatchKind.exact], [MatchKind.alias] and [MatchKind.suggested] the first is the match.
  final List<MatchCandidate> candidates;
  MatchCandidate? get best => candidates.isEmpty ? null : candidates.first;
}

/// One thing to match against: id, display name, and the codes that identify it exactly.
class MatchItem {
  MatchItem(this.id, this.name, {this.sku, this.barcode, this.code})
      : _norm = normalizeName(name),
        _tokens = tokensOf(name) {
    _words = [for (final t in _tokens) if (!_isNum(t)) t];
    _nums = {for (final t in _tokens) if (_isNum(t)) t};
    _tri = _trigrams(_norm);
  }
  final String id;
  final String name;
  final String? sku;
  final String? barcode;
  final String? code;
  final String _norm;
  final List<String> _tokens;
  late final List<String> _words;
  late final Set<String> _nums;
  late final Set<String> _tri;

  String get norm => _norm;
}

bool _isNum(String t) => t.isNotEmpty && t.codeUnitAt(0) >= 48 && t.codeUnitAt(0) <= 57;

const Map<String, String> _synonyms = {
  'ctns': 'ctn', 'carton': 'ctn', 'cartons': 'ctn', 'cartan': 'ctn',
  'pcs': 'pc', 'piece': 'pc', 'pieces': 'pc', 'nos': 'pc', 'no': 'pc',
  'feet': 'ft', 'foot': 'ft',
  'watt': 'w', 'watts': 'w',
  'litre': 'l', 'liter': 'l', 'ltr': 'l', 'ltrs': 'l', 'litres': 'l', 'liters': 'l',
  'and': '', 'the': '', 'of': '',
};

/// Lower case, '&' read as "and", punctuation removed, letters and digits split
/// ("18W" becomes "18 w"), units and common words made uniform.
List<String> tokensOf(String s) {
  var t = s.toLowerCase().replaceAll('&', ' and ');
  t = t.replaceAll(RegExp(r'[^a-z0-9؀-ۿ]+'), ' ');
  t = t.replaceAllMapped(RegExp(r'(\d)([a-z])'), (m) => '${m[1]} ${m[2]}');
  t = t.replaceAllMapped(RegExp(r'([a-z])(\d)'), (m) => '${m[1]} ${m[2]}');
  final out = <String>[];
  for (final w in t.split(' ')) {
    if (w.isEmpty) continue;
    final m = _synonyms[w] ?? w;
    if (m.isEmpty) continue;
    out.add(m);
  }
  return out;
}

String normalizeName(String s) => tokensOf(s).join(' ');

/// A code with only letters and digits, for comparing SKUs and barcodes.
String normalizeCode(String s) => s.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '');

Set<String> _trigrams(String s) {
  final p = '  $s ';
  final out = <String>{};
  for (var i = 0; i + 3 <= p.length; i++) {
    out.add(p.substring(i, i + 3));
  }
  return out;
}

int _lev(String a, String b) {
  if (a == b) return 0;
  if (a.isEmpty) return b.length;
  if (b.isEmpty) return a.length;
  var prev = List<int>.generate(b.length + 1, (i) => i);
  for (var i = 1; i <= a.length; i++) {
    final cur = List<int>.filled(b.length + 1, 0);
    cur[0] = i;
    for (var j = 1; j <= b.length; j++) {
      final c = a[i - 1] == b[j - 1] ? 0 : 1;
      final x = prev[j] + 1, y = cur[j - 1] + 1, z = prev[j - 1] + c;
      cur[j] = x < y ? (x < z ? x : z) : (y < z ? y : z);
    }
    prev = cur;
  }
  return prev[b.length];
}

double _wordSim(String a, String b) {
  if (a == b) return 1;
  final m = a.length > b.length ? a.length : b.length;
  if (m < 4) return 0;
  final s = 1 - _lev(a, b) / m;
  return s >= 0.75 ? s : 0;
}

/// 0..1: how alike two names are. Words count most, then the numbers, then
/// spelling closeness. A number printed on the document that the product does not
/// have caps the score. (The product having extra numbers, like a pack size of 50,
/// only lowers it a little.)
double similarity(MatchItem q, MatchItem c) => _score(q, c).score;

({double score, bool conflict}) _score(MatchItem q, MatchItem c) {
  if (q._norm.isEmpty || c._norm.isEmpty) return (score: 0, conflict: false);
  if (q._norm == c._norm) return (score: 1, conflict: false);
  double side(List<String> from, List<String> to) {
    var sum = 0.0;
    for (final w in from) {
      var best = 0.0;
      for (final x in to) {
        final s = _wordSim(w, x);
        if (s > best) best = s;
        if (best == 1) break;
      }
      sum += best;
    }
    return sum;
  }

  final aw = q._words, bw = c._words;
  double wordScore;
  if (aw.isEmpty && bw.isEmpty) {
    wordScore = 1;
  } else if (aw.isEmpty || bw.isEmpty) {
    wordScore = 0;
  } else {
    wordScore = (side(aw, bw) + side(bw, aw)) / (aw.length + bw.length);
  }

  double numScore;
  final conflict = q._nums.isNotEmpty && c._nums.isNotEmpty && q._nums.difference(c._nums).isNotEmpty;
  if (q._nums.isEmpty && c._nums.isEmpty) {
    numScore = 1;
  } else if (q._nums.isEmpty || c._nums.isEmpty) {
    numScore = 0.6;
  } else {
    final inter = q._nums.intersection(c._nums).length;
    numScore = (inter / q._nums.length) * (c._nums.length > inter ? 0.9 : 1);
  }

  final inter = q._tri.intersection(c._tri).length;
  final tri = q._tri.isEmpty || c._tri.isEmpty ? 0.0 : inter / q._tri.union(c._tri).length;

  var score = 0.55 * wordScore + 0.30 * numScore + 0.15 * tri;
  if (conflict && score > 0.62) score = 0.62;
  if (wordScore < 0.3 && score > 0.4) score = 0.4;
  return (score: score, conflict: conflict);
}

/// Ranks [items] for the printed [text]. [code] is a code printed beside it (SKU or barcode), if any.
/// [aliasId] is a remembered answer for this text, if the caller found one.
MatchResult matchOne(String text, List<MatchItem> items, {String? code, String? aliasId, int limit = 5}) {
  if (aliasId != null) {
    final hit = items.where((i) => i.id == aliasId);
    if (hit.isNotEmpty) {
      return MatchResult(MatchKind.alias, [MatchCandidate(hit.first.id, hit.first.name, 1, sku: hit.first.sku)]);
    }
  }
  final q = MatchItem('?', text);
  final nc = code == null ? '' : normalizeCode(code);
  if (nc.length >= 3) {
    final hits = items.where((i) =>
        (i.sku != null && normalizeCode(i.sku!) == nc) ||
        (i.barcode != null && normalizeCode(i.barcode!) == nc) ||
        (i.code != null && normalizeCode(i.code!) == nc)).toList();
    if (hits.length == 1) {
      return MatchResult(MatchKind.exact, [MatchCandidate(hits.first.id, hits.first.name, 1, sku: hits.first.sku)]);
    }
  }
  final scored = <MatchCandidate>[];
  for (final i in items) {
    final r = _score(q, i);
    if (r.score >= 0.3) scored.add(MatchCandidate(i.id, i.name, r.score, sku: i.sku, conflict: r.conflict));
  }
  scored.sort((a, b) => b.score.compareTo(a.score));
  final top = scored.take(limit).toList();
  if (top.isEmpty) return MatchResult(MatchKind.none, const []);
  // Two different items with the very same cleaned name cannot be told apart: the user picks.
  final sameAsTop = top.where((c) => c.score >= 0.999).length;
  if (top.first.score >= 0.999 && sameAsTop == 1) return MatchResult(MatchKind.exact, top);
  final second = top.length > 1 ? top[1].score : 0.0;
  final gap = top.first.score - second;
  if (!top.first.conflict && ((top.first.score >= 0.90 && gap >= 0.07) || (top.first.score >= 0.80 && gap >= 0.15))) {
    return MatchResult(MatchKind.suggested, top);
  }
  if (top.first.score >= 0.45) return MatchResult(MatchKind.ambiguous, top);
  return MatchResult(MatchKind.none, top);
}
