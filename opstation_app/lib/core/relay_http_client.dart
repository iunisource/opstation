import 'package:http/http.dart' as http;

/// Google's front end rejects a body-less POST with a bare HTML 400. Supabase
/// RPCs that take no arguments (my_org_memberships, current_org, ...) are sent
/// that way, so give them an empty JSON object body.
class RelayHttpClient extends http.BaseClient {
  final http.Client _inner = http.Client();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (request is http.Request &&
        request.method == 'POST' &&
        (request.bodyBytes.isEmpty || request.body == 'null') &&
        request.url.path.contains('/rest/v1/rpc/')) {
      request.body = '{}';
    }
    return _inner.send(request);
  }

  @override
  void close() {
    _inner.close();
    super.close();
  }
}
