import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'dart:html' as html;

import 'package:flutter/foundation.dart' show kReleaseMode;
import 'package:http/http.dart' as http;

import 'long_url_split.dart';
import 'offline_cache.dart';

/// Where the data really lives. The app is built to talk to the Firebase relay
/// (`<this site>/sb/...`, because some networks block supabase.co), but the relay
/// costs money and is slower, so requests go straight to Supabase while that
/// works and only fall back to the relay on a network that blocks it.
const String _directOrigin = 'https://xgptodkasmytddmdnbtb.supabase.co';
const String _relayUntilKey = 'opstation_relay_until';
// Remembered across page loads, so a refresh does not start with a test request.
const String _directOkUntilKey = 'opstation_direct_ok_until';
const String _directEverKey = 'opstation_direct_ever_ok';

class RelayHttpClient extends http.BaseClient {
  final http.Client _inner = http.Client();
  static RelayHttpClient? instance;
  RelayHttpClient() {
    instance = this;
  }

  static const Duration _relayFor = Duration(minutes: 10);
  // A SLOW network is not a BLOCKED one. A timeout only sends us to the relay briefly (then direct is
  // tried again); a refused/failed connection, which is what a block looks like, keeps the long stay.
  static const Duration _relayForSlow = Duration(minutes: 2);
  static const Duration _directTrusted = Duration(minutes: 30);
  static const Duration _probeTimeout = Duration(seconds: 20);
  static const Duration _getTimeout = Duration(seconds: 45);

  int _relayUntil = 0; // epoch ms: use the relay until then
  int _directOkUntil = 0; // epoch ms: direct was reachable, no need to test
  Future<void>? _probing;

  static int _now() => DateTime.now().millisecondsSinceEpoch;

  bool get _inRelayMode {
    var until = _relayUntil;
    try {
      until = int.tryParse(html.window.localStorage[_relayUntilKey] ?? '') ?? until;
    } catch (_) {}
    return _now() < until;
  }

  void _enterRelayMode({bool slow = false}) {
    _relayUntil = _now() + (slow ? _relayForSlow : _relayFor).inMilliseconds;
    _directOkUntil = 0;
    try {
      html.window.localStorage[_relayUntilKey] = '$_relayUntil';
    } catch (_) {}
  }

  /// Is supabase.co reachable from this network? A cheap request decides; any
  /// answer from the server (even "unauthorised") means it is.
  Future<void> _probe(String apikey) async {
    try {
      await _inner
          .get(Uri.parse('$_directOrigin/auth/v1/health'), headers: {'apikey': apikey})
          .timeout(_probeTimeout);
      _directOkUntil = _now() + _directTrusted.inMilliseconds;
      try {
        html.window.localStorage[_directOkUntilKey] = '$_directOkUntil';
        html.window.localStorage[_directEverKey] = '1';
      } catch (_) {}
    } on TimeoutException {
      _enterRelayMode(slow: true);
    } catch (_) {
      _enterRelayMode();
    }
  }

  http.Request _copy(http.Request r, Uri u) => http.Request(r.method, u)
    ..headers.addAll(r.headers)
    ..bodyBytes = r.bodyBytes
    ..followRedirects = r.followRedirects
    ..persistentConnection = r.persistentConnection;

  Future<http.StreamedResponse> _viaRelay(http.BaseRequest request) async {
    if (request is http.Request) {
      final split = await sendSplitByInFilter(request, _inner.send);
      if (split != null) return split;
    }
    return _inner.send(request);
  }

  /// With a saved copy, wait this long for the network before showing the copy (the network answer
  /// still refreshes the copy for next time).
  static const Duration _staleAfter = Duration(seconds: 7);

  bool _isNetworkFailure(Object e) =>
      e is TimeoutException || e is http.ClientException;

  Future<http.StreamedResponse> _fromBytes(int status, String ct, List<int> body, http.BaseRequest req) =>
      Future.value(http.StreamedResponse(Stream.value(body), status,
          contentLength: body.length, request: req, headers: {'content-type': ct}));

  /// Reads go through here: network first, saved copy when the network fails or is very slow.
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final key = OfflineCache.keyFor(request);
    if (key == null) return _sendNetwork(request);
    // The network request starts at once; the saved copy is looked up beside it and only waited for
    // when the network fails or is slow. Saving the answer happens AFTER the screen has its data.
    final hitF = OfflineCache.get(key);

    Future<http.StreamedResponse> live() async {
      final resp = await _sendNetwork(request);
      final bytes = await resp.stream.toBytes();
      final ct = resp.headers['content-type'] ?? 'application/json';
      if (resp.statusCode == 200 && ct.contains('json')) {
        OfflineCache.showingSavedFrom.value = null;
        Future<void>.delayed(const Duration(milliseconds: 50), () {
          OfflineCache.put(key, 200, ct, Uint8List.fromList(bytes), request);
        });
      }
      return _fromBytes(resp.statusCode, ct, bytes, request);
    }

    Future<http.StreamedResponse> fromCopy(Map<String, dynamic> hit) {
      OfflineCache.showingSavedFrom.value = DateTime.fromMillisecondsSinceEpoch(hit['at'] as int);
      final body = utf8.encode(hit['body'] as String);
      return Future.value(http.StreamedResponse(Stream.value(body), (hit['status'] as num).toInt(),
          contentLength: body.length, request: request, headers: {'content-type': '${hit['ct']}'}));
    }

    final pending = live();
    try {
      return await pending.timeout(_staleAfter);
    } on TimeoutException {
      final hit = await hitF;
      if (hit == null) return await pending; // nothing saved: keep waiting for the network
      pending.then((_) {}, onError: (_) {}); // let it finish and refresh the copy
      return fromCopy(hit);
    } catch (e) {
      if (_isNetworkFailure(e)) {
        final hit = await hitF;
        if (hit != null) return fromCopy(hit);
      }
      rethrow;
    }
  }

  Future<http.StreamedResponse> _sendNetwork(http.BaseRequest request) async {
    if (request is http.Request &&
        request.method == 'POST' &&
        (request.bodyBytes.isEmpty || request.body == 'null') &&
        request.url.path.contains('/rest/v1/rpc/')) {
      request.body = '{}';
    }

    final url = request.url;
    final isRelayAddress =
        kReleaseMode && url.host == Uri.base.host && url.path.startsWith('/sb/');
    // Development builds, other hosts, and streamed uploads (can't be replayed)
    // keep the old behaviour.
    if (!isRelayAddress || request is! http.Request) return _viaRelay(request);

    if (_inRelayMode) return _viaRelay(request);

    // A refresh used to wait for a full test request (plus its CORS pre-check) before
    // the first real one. The last good result is now remembered across page loads.
    var directOk = _directOkUntil;
    try {
      directOk = int.tryParse(html.window.localStorage[_directOkUntilKey] ?? '') ?? directOk;
    } catch (_) {}
    if (_now() >= directOk) {
      final key = request.headers['apikey'];
      if (key != null && key.isNotEmpty) {
        _probing ??= _probe(key).whenComplete(() => _probing = null);
        var knownGood = false;
        try {
          knownGood = html.window.localStorage[_directEverKey] == '1';
        } catch (_) {}
        // This network reached the database before: re-test in the background and send
        // now. A read that fails still falls back to the relay (below).
        if (!knownGood) {
          await _probing;
          if (_inRelayMode) return _viaRelay(request);
        }
      }
    }

    final directUrl = Uri.parse(
        '$_directOrigin${url.path.substring(3)}${url.hasQuery ? '?${url.query}' : ''}');
    final isRead = request.method == 'GET' || request.method == 'HEAD';
    try {
      final pending = _inner.send(_copy(request, directUrl));
      return isRead ? await pending.timeout(_getTimeout) : await pending;
    } on TimeoutException {
      if (!isRead) rethrow;
      // Slow, not blocked: try the same read once more on the direct route (the connection is warm now)
      // before giving up on it; only then use the relay, and only for a short while.
      try {
        return await _inner.send(_copy(request, directUrl)).timeout(_getTimeout);
      } catch (_) {
        _enterRelayMode(slow: true);
        return _viaRelay(request);
      }
    } on http.ClientException {
      // Reads are safe to repeat; a failed write is reported as before.
      if (!isRead) rethrow;
      _enterRelayMode();
      return _viaRelay(request);
    }
  }

  @override
  void close() {
    _inner.close();
    super.close();
  }
}
