import 'dart:convert';

import 'package:http/http.dart' as http;

/// Google's front end answers HTTP 414 for addresses over roughly 8 KB. A list
/// filter such as `id=in.(...)` with a few hundred ids gets there, and the
/// screen then silently shows nothing. Longer addresses are cut into several
/// smaller requests and the rows are joined again.
const int kMaxRelayUrlLength = 7000;
const int _kBatchTargetLength = 5000;

List<String> _splitCsv(String s) {
  final out = <String>[];
  final b = StringBuffer();
  var quoted = false;
  for (var i = 0; i < s.length; i++) {
    final c = s[i];
    if (c == '"' && (i == 0 || s[i - 1] != r'\')) {
      quoted = !quoted;
      b.write(c);
    } else if (c == ',' && !quoted) {
      out.add(b.toString());
      b.clear();
    } else {
      b.write(c);
    }
  }
  out.add(b.toString());
  return out;
}

int _cmpVal(dynamic a, dynamic b) {
  if (a is num && b is num) return a.compareTo(b);
  if (a is bool && b is bool) return a == b ? 0 : (a ? 1 : -1);
  return a.toString().compareTo(b.toString());
}

/// Sends [request] in pieces when its address is too long because of one big
/// `column=in.(a,b,c)` filter. Returns null when the request is fine as it is
/// (or can't be split safely); the caller then sends it unchanged.
Future<http.StreamedResponse?> sendSplitByInFilter(
  http.Request request,
  Future<http.StreamedResponse> Function(http.BaseRequest) send,
) async {
  if (request.method != 'GET') return null;
  final url = request.url;
  if (url.toString().length <= kMaxRelayUrlLength) return null;

  for (final e in request.headers.entries) {
    final k = e.key.toLowerCase();
    final v = e.value.toLowerCase();
    if (k == 'range' || k == 'range-unit') return null;
    if (k == 'accept' && v.contains('vnd.pgrst.object')) return null; // single row
    if (k == 'prefer' && v.contains('count=')) return null; // needs the total
  }

  final params = <String, List<String>>{
    for (final e in url.queryParametersAll.entries) e.key: List<String>.from(e.value),
  };
  final offset = params['offset']?.first;
  if (offset != null && offset != '0') return null;

  String? key;
  var longest = 0;
  for (final e in params.entries) {
    if (e.key == 'or' || e.key == 'and' || e.value.length != 1) continue;
    final v = e.value.first;
    if (v.startsWith('in.(') && v.endsWith(')') && v.length > longest) {
      key = e.key;
      longest = v.length;
    }
  }
  if (key == null) return null;
  final listKey = key;

  final items = _splitCsv(params[listKey]!.first.substring(4, params[listKey]!.first.length - 1));
  if (items.length < 2) return null;

  final emptyUrl = url.replace(queryParameters: {...params, listKey: ['in.()']});
  var budget = _kBatchTargetLength - emptyUrl.toString().length;
  if (budget < 500) budget = 500;

  final batches = <List<String>>[];
  var cur = <String>[];
  var used = 0;
  for (final it in items) {
    final size = Uri.encodeQueryComponent(it).length + 3;
    if (cur.isNotEmpty && used + size > budget) {
      batches.add(cur);
      cur = <String>[];
      used = 0;
    }
    cur.add(it);
    used += size;
  }
  if (cur.isNotEmpty) batches.add(cur);
  if (batches.length < 2) return null;

  http.Request build(List<String> chunk) {
    final p = {...params, listKey: ['in.(${chunk.join(',')})']};
    return http.Request('GET', url.replace(queryParameters: p))
      ..headers.addAll(request.headers);
  }

  final responses = <http.Response>[];
  for (var i = 0; i < batches.length; i += 5) {
    final slice = batches.sublist(i, i + 5 > batches.length ? batches.length : i + 5);
    final got = await Future.wait(slice.map((b) async {
      final streamed = await send(build(b));
      return http.Response.fromStream(streamed);
    }));
    responses.addAll(got);
  }

  http.StreamedResponse asStreamed(http.Response r) => http.StreamedResponse(
        Stream<List<int>>.value(r.bodyBytes),
        r.statusCode,
        contentLength: r.bodyBytes.length,
        request: request,
        headers: r.headers,
        reasonPhrase: r.reasonPhrase,
      );

  final rows = <dynamic>[];
  for (final r in responses) {
    if (r.statusCode != 200) return asStreamed(r);
    final body = jsonDecode(utf8.decode(r.bodyBytes));
    if (body is! List) return asStreamed(r);
    rows.addAll(body);
  }

  // Put the rows back in the order the caller asked for.
  final order = params['order']?.first;
  if (order != null && order.isNotEmpty) {
    final specs = <({String col, bool desc, bool? nullsFirst})>[];
    for (final part in order.split(',')) {
      final bits = part.split('.');
      final desc = bits.contains('desc');
      bool? nf;
      if (bits.contains('nullsfirst')) nf = true;
      if (bits.contains('nullslast')) nf = false;
      specs.add((col: bits.first, desc: desc, nullsFirst: nf));
    }
    int cmp(dynamic ra, dynamic rb) {
      if (ra is! Map || rb is! Map) return 0;
      for (final s in specs) {
        final a = ra[s.col];
        final b = rb[s.col];
        if (a == null && b == null) continue;
        final nullsFirst = s.nullsFirst ?? s.desc; // Postgres default
        if (a == null) return nullsFirst ? -1 : 1;
        if (b == null) return nullsFirst ? 1 : -1;
        final c = _cmpVal(a, b);
        if (c != 0) return s.desc ? -c : c;
      }
      return 0;
    }

    final idx = List<int>.generate(rows.length, (i) => i);
    idx.sort((x, y) {
      final c = cmp(rows[x], rows[y]);
      return c != 0 ? c : x.compareTo(y);
    });
    final sorted = [for (final i in idx) rows[i]];
    rows
      ..clear()
      ..addAll(sorted);
  }

  final limit = int.tryParse(params['limit']?.first ?? '');
  final out = (limit != null && rows.length > limit) ? rows.sublist(0, limit) : rows;
  final bytes = utf8.encode(jsonEncode(out));
  return http.StreamedResponse(
    Stream<List<int>>.value(bytes),
    200,
    contentLength: bytes.length,
    request: request,
    headers: const {'content-type': 'application/json; charset=utf-8'},
    reasonPhrase: 'OK',
  );
}
