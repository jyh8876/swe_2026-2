import 'dart:convert';

import 'package:http/http.dart' as http;

import 'account.dart';

/// Apple Music's developer token for the catalog search, from our server (`GET /apple-music/token`,
/// server/aws). The server signs it with the MusicKit key, which never leaves the server; the token
/// itself is meant to sit in apps and expires. Kept until a day before it does.
class AppleMusicDeveloperToken {
  final http.Client client;
  AppleMusicDeveloperToken({http.Client? client}) : client = client ?? http.Client();

  String? _token;
  DateTime? _until;
  Future<String?>? _loading;

  /// The token, or null when the server can't be reached (the search then uses iTunes).
  Future<String?> get() async {
    final until = _until;
    if (_token != null && until != null && DateTime.now().isBefore(until)) return _token;
    return _loading ??= _fetch().whenComplete(() => _loading = null);
  }

  Future<String?> _fetch() async {
    try {
      final r = await client.get(Uri.parse('${AccountApi.productionUrl}/apple-music/token')).timeout(const Duration(seconds: 6));
      if (r.statusCode != 200) return null;
      final j = jsonDecode(r.body) as Map;
      final token = j['token'], expires = j['expiresAt'];
      if (token is! String || expires is! num) return null;
      _token = token;
      _until = DateTime.fromMillisecondsSinceEpoch(expires.toInt() * 1000).subtract(const Duration(days: 1));
      return token;
    } catch (_) {
      return null;
    }
  }
}
