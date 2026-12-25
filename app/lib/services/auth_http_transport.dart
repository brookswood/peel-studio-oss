import 'package:http/http.dart' as http;

/// Minimal HTTP response model used by [AuthHttpTransport].
class AuthHttpResponse {
  const AuthHttpResponse({
    required this.statusCode,
    required this.body,
    this.headers = const <String, String>{},
  });

  final int statusCode;
  final String body;
  final Map<String, String> headers;
}

/// Injectable HTTP transport interface so [AuthService] works across
/// Flutter Web, Flutter iOS, and unit tests.
abstract interface class AuthHttpTransport {
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  });
}

/// Real cross-platform HTTP transport backed by `package:http` for both Web and iOS.
class HttpAuthTransport implements AuthHttpTransport {
  HttpAuthTransport({
    http.Client? client,
    this.timeout = const Duration(seconds: 15),
  }) : _client = client;

  final http.Client? _client;
  final Duration timeout;

  @override
  Future<AuthHttpResponse> send({
    required String method,
    required Uri uri,
    required Map<String, String> headers,
    String? body,
  }) async {
    final bool ownsClient = _client == null;
    final http.Client client = _client ?? http.Client();
    try {
      final http.Request request = http.Request(method, uri);
      request.headers.addAll(headers);
      if (body != null) {
        request.body = body;
      }
      final http.StreamedResponse streamed =
          await client.send(request).timeout(timeout);
      final http.Response response =
          await http.Response.fromStream(streamed).timeout(timeout);
      return AuthHttpResponse(
        statusCode: response.statusCode,
        body: response.body,
        headers: response.headers,
      );
    } finally {
      if (ownsClient) {
        client.close();
      }
    }
  }
}
