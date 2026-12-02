import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;

import 'lyrics.dart';
import 'models.dart';

/// One song found by the search: names, length, cover address and, from LRCLIB, its page.
/// Lyrics are never part of it.
class SongHit {
  final String title, artist;
  final String? album;
  final double? duration;
  final String? artworkURL;

  /// The track's number on LRCLIB; null for an iTunes result.
  final int? lrclibID;
  final bool synced;

  const SongHit({required this.title, required this.artist, this.album, this.duration, this.artworkURL, this.lrclibID, this.synced = false});

  Uri? get lyricsPage => lrclibID == null ? null : Uri.https('lrclib.net', '/tracks/$lrclibID');
  TrackKey get trackKey => TrackKey(title: title, artist: artist, album: album, duration: duration);

  /// Songs with the same key are the same song in the list.
  String get key {
    final plain = title.replaceAll(RegExp(r'\s*[\(\[]?\b(feat\.?|ft\.?|featuring)\s.*$', caseSensitive: false), '');
    return '${SongSearch.words(plain).join(' ')}|${SongSearch.words(TrackNormalizer.primaryArtist(artist)).join(' ')}';
  }

  SongHit withArtwork(String? url) =>
      SongHit(title: title, artist: artist, album: album, duration: duration, artworkURL: url, lrclibID: lrclibID, synced: synced);
}

/// Results of one search: [withLyrics] have a page on LRCLIB, [others] come from iTunes.
class SongResults {
  final List<SongHit> withLyrics, others;

  /// Neither service could be reached.
  final bool failed;
  const SongResults(this.withLyrics, this.others, {this.failed = false});
  bool get isEmpty => withLyrics.isEmpty && others.isEmpty;
}

/// Song search for "노래 추가": LRCLIB and the iTunes Search API at the same time.
///
/// Only song names are fetched. LRCLIB's v2 search says whether a track has lyrics but does not
/// send them; v1 does, so there is no fallback to it. The user opens the page and takes the lyrics.
class SongSearch {
  final http.Client client;
  SongSearch({http.Client? client}) : client = client ?? http.Client();

  static const maxWithLyrics = 8, maxOthers = 12;
  final _cache = <String, SongResults>{};

  /// [duration] is the length of the wanted track when it is known (recommendation, now playing).
  Future<SongResults> search(String query, {double? duration}) async {
    final q = query.trim();
    if (q.isEmpty) return const SongResults([], []);
    final cacheKey = '${q.toLowerCase()}|${duration?.round()}';
    final known = _cache[cacheKey];
    if (known != null) return known;
    final found = await Future.wait([
      _try(() => lrclib(q)),
      _try(() => itunes(q)),
    ]);
    final lr = found[0], it = found[1];
    final results = merge(q, lr ?? const [], it ?? const [], duration: duration, failed: lr == null && it == null);
    // A half-failed search is tried again next time.
    if (lr != null && it != null) _cache[cacheKey] = results;
    return results;
  }

  static Future<List<SongHit>?> _try(Future<List<SongHit>> Function() f) async {
    try {
      return await f();
    } catch (_) {
      return null;
    }
  }

  Future<List<SongHit>> lrclib(String q) async {
    final r = await client
        .get(Uri.https('lrclib.net', '/api/v2/search', {'q': q}), headers: {'User-Agent': 'Vinylo (song search)'})
        .timeout(const Duration(seconds: 6));
    if (r.statusCode != 200) throw http.ClientException('LRCLIB ${r.statusCode}');
    return [
      for (final m in (jsonDecode(utf8.decode(r.bodyBytes)) as List).whereType<Map>())
        if (m['id'] is num && m['instrumental'] != true && (m['hasPlainLyrics'] == true || m['hasSyncedLyrics'] == true))
          SongHit(
            title: _title('${m['trackName'] ?? ''}', '${m['artistName'] ?? ''}'),
            artist: '${m['artistName'] ?? ''}'.trim(),
            album: m['albumName'] as String?,
            duration: (m['duration'] as num?)?.toDouble(),
            lrclibID: (m['id'] as num).toInt(),
            synced: m['hasSyncedLyrics'] == true,
          ),
    ];
  }

  Future<List<SongHit>> itunes(String q) async {
    final r = await client
        .get(Uri.https('itunes.apple.com', '/search', {'term': q, 'media': 'music', 'entity': 'song', 'limit': '25'}))
        .timeout(const Duration(seconds: 6));
    if (r.statusCode != 200) throw http.ClientException('iTunes ${r.statusCode}');
    return [
      for (final m in ((jsonDecode(utf8.decode(r.bodyBytes)) as Map)['results'] as List? ?? const []).whereType<Map>())
        if ('${m['trackName'] ?? ''}'.isNotEmpty)
          SongHit(
            title: '${m['trackName']}',
            artist: '${m['artistName'] ?? ''}',
            album: m['collectionName'] as String?,
            duration: m['trackTimeMillis'] is num ? (m['trackTimeMillis'] as num) / 1000 : null,
            artworkURL: (m['artworkUrl100'] as String?)?.replaceFirst(RegExp(r'/\d+x\d+bb\.'), '/600x600bb.'),
          ),
    ];
  }

  /// "Coldplay - Yellow (Official Video)" by Coldplay → "Yellow": LRCLIB has many video titles.
  static String _title(String title, String artist) {
    var t = title.replaceAll('_', ' ').trim();
    final name = artist.trim().toLowerCase();
    for (final lead in ['$name - ', '$name-']) {
      if (name.isNotEmpty && t.toLowerCase().startsWith(lead)) {
        t = t.substring(lead.length);
        break;
      }
    }
    t = t.replaceAll(RegExp(r'\s*[\(\[][^\)\]]*\b(official|lyrics?|audio|video|m/?v|visualizer)\b[^\)\]]*[\)\]]', caseSensitive: false), '');
    return t.trim().isEmpty ? title.trim() : t.trim();
  }

  /// Keeps what matches the words of [q], shows each song once and drops from iTunes what LRCLIB has.
  static SongResults merge(String q, List<SongHit> lrclib, List<SongHit> itunes, {double? duration, bool failed = false}) {
    final byItunes = <String, SongHit>{};
    for (final h in itunes) {
      if (matches(q, h)) byItunes.putIfAbsent(h.key, () => h);
    }
    final groups = <String, List<SongHit>>{};
    for (final h in lrclib) {
      if (matches(q, h)) groups.putIfAbsent(h.key, () => []).add(h);
    }
    // Uploads named after the same song in another way ("Ed Sheeran - Shape of You" by 7clouds) are
    // the song iTunes also knows, when that one is here already.
    final known = [for (final e in groups.entries) if (byItunes.containsKey(e.key)) {...words(e.value.first.title), ...words(e.value.first.artist)}];
    groups.removeWhere((key, hits) {
      if (byItunes.containsKey(key)) return false;
      final title = words(hits.first.title).toSet(), both = {...title, ...words(hits.first.artist)};
      return known.any((k) => title.difference(k).difference(_noise).isEmpty && (both.containsAll(k) || k.containsAll(both)));
    });
    final withLyrics = <SongHit>[];
    for (final e in groups.entries) {
      // Several uploads of one song: the one as long as the real track (not a sped-up or cut one),
      // with time tags when there is a choice.
      final lengths = [for (final h in e.value) h.duration ?? 0]..sort();
      final want = (e.key == groups.keys.first ? duration : null) ?? byItunes[e.key]?.duration ?? lengths[lengths.length ~/ 2];
      double off(SongHit h) => ((h.duration ?? 0) - want).abs();
      final best = e.value.reduce((a, b) {
        final nearA = off(a) <= 3, nearB = off(b) <= 3;
        if (nearA != nearB) return nearA ? a : b;
        if (nearA && a.synced != b.synced) return a.synced ? a : b;
        return off(a) <= off(b) ? a : b;
      });
      withLyrics.add(best.withArtwork(byItunes[e.key]?.artworkURL));
    }
    return SongResults(
      withLyrics.take(maxWithLyrics).toList(),
      [for (final e in byItunes.entries) if (!groups.containsKey(e.key)) e.value].take(maxOthers).toList(),
      failed: failed,
    );
  }

  static const _noise = {'official', 'music', 'video', 'audio', 'lyric', 'lyrics', 'mv', 'hd', '4k'};
  static final _apostrophe = RegExp("['’`´]");
  static final _other = RegExp(r'[^\p{L}\p{N}\p{M}]+', unicode: true);

  static List<String> words(String s) =>
      s.toLowerCase().replaceAll(_apostrophe, '').split(_other).where((w) => w.isNotEmpty).toList();

  static final _latin = RegExp('[a-zà-ɏ]');
  static final _asian = RegExp('[぀-ヿ㐀-鿿가-힣]');

  /// Every word of [q] is in the song's title, artist or album, give or take a typo. A word in a
  /// script the song's names do not use (뉴진스 Ditto → "Ditto, NewJeans") is passed over when
  /// another word is in the title. Both services answer unknown Korean words with unrelated songs.
  static bool matches(String q, SongHit h) {
    final title = words(h.title);
    final all = [...title, ...words(h.artist), ...words(h.album ?? '')];
    final text = all.join(' '), squeezed = all.join();
    var passed = false, titleHit = false;
    for (final w in words(q)) {
      if (text.contains(w) || squeezed.contains(w) || all.any((x) => _close(w, x))) {
        if (title.any((x) => x.contains(w) || _close(w, x))) titleHit = true;
      } else if ((_asian.hasMatch(w) && !_asian.hasMatch(text)) || (_latin.hasMatch(w) && !_latin.hasMatch(text))) {
        passed = true;
      } else {
        return false;
      }
    }
    return !passed || titleHit;
  }

  /// One typo in a word of five letters or more, two from nine.
  static bool _close(String a, String b) {
    final allowed = a.length >= 9 ? 2 : (a.length >= 5 ? 1 : 0);
    if (allowed == 0 || (a.length - b.length).abs() > allowed) return false;
    var row = List<int>.generate(b.length + 1, (i) => i);
    for (var i = 1; i <= a.length; i++) {
      final next = [i, ...List.filled(b.length, 0)];
      for (var j = 1; j <= b.length; j++) {
        next[j] = min(min(next[j - 1] + 1, row[j] + 1), row[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1));
      }
      row = next;
    }
    return row.last <= allowed;
  }
}
