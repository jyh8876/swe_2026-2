import 'dart:convert';

import 'package:http/http.dart' as http;

import '../core/lyrics.dart';
import '../core/song_search.dart';

/// Album art for a song added without one: Apple Music's catalog (with the developer token), else
/// the iTunes Search API. Only a song with the same title counts; otherwise there is none and the
/// generated cover is used (it used to take the first answer, often another album).
class WebArtwork {
  final http.Client client;
  final Future<String?> Function()? appleMusicToken;
  final String Function() storefront;
  WebArtwork({http.Client? client, this.appleMusicToken, String Function()? storefront})
      : client = client ?? http.Client(),
        storefront = storefront ?? (() => 'us');

  /// The cover URL (600 px) of the song [title] by [artist], or null.
  Future<String?> find(String title, String artist) async {
    final term = '${TrackNormalizer.primaryArtist(artist)} ${TrackNormalizer.cleanTitle(title)}'.trim();
    final hits = await _appleMusic(term) ?? await _itunes(term);
    // The exact title first (not a live or remix version), then the same words, then the same
    // normalised title ("Yellow - Remastered 2021" is "Yellow").
    final exact = TrackNormalizer.cleanTitle(title).toLowerCase();
    final want = SongSearch.words(SongSearch.withoutFeat(title)).join(' ');
    final loose = TrackNormalizer.normalize(title);
    return (hits.where((h) => h.$1.toLowerCase() == exact).firstOrNull ??
            hits.where((h) => SongSearch.words(SongSearch.withoutFeat(h.$1)).join(' ') == want).firstOrNull ??
            hits.where((h) => TrackNormalizer.normalize(h.$1) == loose).firstOrNull)
        ?.$2;
  }

  /// (title, cover) of Apple Music's answers, or null when it can't be asked.
  Future<List<(String, String?)>?> _appleMusic(String term) async {
    try {
      final token = await appleMusicToken?.call();
      if (token == null) return null;
      final r = await client.get(
        Uri.https('api.music.apple.com', '/v1/catalog/${storefront()}/search', {'term': term, 'types': 'songs', 'limit': '10'}),
        headers: {'Authorization': 'Bearer $token'},
      ).timeout(const Duration(seconds: 8));
      if (r.statusCode != 200) return null;
      final songs = ((((jsonDecode(utf8.decode(r.bodyBytes)) as Map)['results'] as Map?)?['songs'] as Map?)?['data'] as List?) ?? const [];
      return [
        for (final s in songs.whereType<Map>())
          if (s['attributes'] case final Map a)
            ('${a['name'] ?? ''}', ((a['artwork'] as Map?)?['url'] as String?)?.replaceAll('{w}', '600').replaceAll('{h}', '600')),
      ];
    } catch (_) {
      return null;
    }
  }

  Future<List<(String, String?)>> _itunes(String term) async {
    final r = await client
        .get(Uri.https('itunes.apple.com', '/search', {'term': term, 'media': 'music', 'entity': 'song', 'limit': '10'}))
        .timeout(const Duration(seconds: 15));
    if (r.statusCode != 200) throw http.ClientException('iTunes search ${r.statusCode}');
    return [
      for (final e in ((jsonDecode(utf8.decode(r.bodyBytes)) as Map)['results'] as List? ?? const []).whereType<Map>())
        ('${e['trackName'] ?? ''}', (e['artworkUrl100'] as String?)?.replaceFirst(RegExp(r'/\d+x\d+bb\.'), '/600x600bb.')),
    ];
  }
}
