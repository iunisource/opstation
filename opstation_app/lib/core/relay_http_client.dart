import 'package:http/http.dart' as http;

import 'long_url_split.dart';

/// Everything goes through the Firebase relay (Jazz blocks supabase.co).
///
/// - Google's front end rejects a body-less POST with a bare HTML 400. Supabase
///   RPCs that take no arguments (my_org_memberships, current_org, ...) are sent
///   that way, so give them an empty JSON object body.
/// - Addresses that are too long (big id lists) are split into several requests.
class RelayHttpClient extends http.BaseClient {
  final http.Client _inner = http.Client();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request is http.Request) {
      if (request.method == 'POST' &&
          (request.bodyBytes.isEmpty || request.body == 'null') &&
          request.url.path.contains('/rest/v1/rpc/')) {
        request.body = '{}';
      }
      final split = await sendSplitByInFilter(request, _inner.send);
      if (split != null) return split;
    }
    return _inner.send(request);
  }

  @override
  void close() {
    _inner.close();
    super.close();
  }
}
