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
  /// A name in another script in brackets is the same name: "NewJeans (뉴진스)", "IU (아이유)",
  /// "Through the Night (밤편지)".
  String get key =>
      '${SongSearch.words(_withoutAlias(SongSearch.withoutFeat(title))).join(' ')}|${SongSearch.words(_withoutAlias(TrackNormalizer.primaryArtist(artist))).join(' ')}';

  static final _bracketed = RegExp(r'\s*[\(\[]([^\)\]]*)[\)\]]');
  static String _withoutAlias(String name) {
    final rest = name.replaceAll(_bracketed, '').trim();
    if (rest.isEmpty || SongSearch._asian.hasMatch(rest)) return name;
    return name.replaceAllMapped(_bracketed, (m) => SongSearch._asian.hasMatch(m[1]!) ? '' : m[0]!).trim();
  }
}

/// Results of one search, in iTunes order (the better-known songs first). A hit with a page on
/// LRCLIB carries [SongHit.lrclibID]; songs only LRCLIB knows come last.
class SongResults {
  final List<SongHit> hits;

  /// Neither service could be reached.
  final bool failed;
  const SongResults(this.hits, {this.failed = false});
  bool get isEmpty => hits.isEmpty;
  Iterable<SongHit> get withLyrics => hits.where((h) => h.lrclibID != null);
}

/// Song search for "노래 추가": LRCLIB and the iTunes Search API at the same time.
///
/// iTunes ranks the well-known recording first, LRCLIB does not ("Yellow" gives Yellow Magic
/// Orchestra before Coldplay), so the list follows iTunes and each song gets its LRCLIB page. The
/// top songs LRCLIB's answer missed are looked up once more by title and artist.
///
/// Only song names are fetched. LRCLIB's v2 search says whether a track has lyrics but does not
/// send them; v1 does, so there is no fallback to it. The user opens the page and takes the lyrics.
class SongSearch {
  final http.Client client;
  SongSearch({http.Client? client}) : client = client ?? http.Client();

  static const maxHits = 20, maxLookups = 5;
  final _cache = <String, SongResults>{};

  /// [duration] is the length of the wanted track when it is known (recommendation, now playing).
  Future<SongResults> search(String query, {double? duration}) async {
    final q = query.trim();
    if (q.isEmpty) return const SongResults([]);
    final cacheKey = '${q.toLowerCase()}|${duration?.round()}';
    final known = _cache[cacheKey];
    if (known != null) return known;
    final found = await Future.wait([
      _try(() => lrclib(q)),
      _try(() => itunes(q)),
    ]);
    final lr = found[0], it = found[1];
    final more = <SongHit>[];
    if (lr != null && it != null) {
      // The best-known songs LRCLIB's answer missed: asked by "title artist", which finds them.
      final have = {for (final h in lr) h.key};
      final missing = topSongs(q, it).where((h) => !have.contains(h.key)).take(maxLookups);
      for (final hits in await Future.wait([for (final h in missing) _lookup(h)])) {
        more.addAll(hits);
      }
    }
    final results = merge(q, [...?lr, ...more], it ?? const [], duration: duration, failed: lr == null && it == null);
    // A half-failed search is tried again next time.
    if (lr != null && it != null) _cache[cacheKey] = results;
    return results;
  }

  /// LRCLIB's uploads of [song] (same title and artist), or none.
  Future<List<SongHit>> _lookup(SongHit song) async {
    final hits = await _try(() => lrclib('${withoutFeat(song.title)} ${TrackNormalizer.primaryArtist(song.artist)}'.trim()));
    return [for (final h in hits ?? const <SongHit>[]) if (h.key == song.key) h];
  }

  /// "Song (feat. X)", "Song [feat. X]" and "Song feat. X" → "Song". Other brackets stay:
  /// "Song (feat. X) [Remix]" is the remix, not the song.
  static String withoutFeat(String title) => title
      .replaceAll(RegExp(r'\s*[\(\[](feat\.?|ft\.?|featuring)\s[^\)\]]*[\)\]]', caseSensitive: false), '')
      .replaceAll(RegExp(r'\s+(feat\.?|ft\.?|featuring)\s.*$', caseSensitive: false), '')
      .trim();

  /// How many of iTunes' first answers are kept for a query in another script: iTunes knows
  /// "밤편지" and "아이유" as IU's "Through the Night", whose names have no Korean in them.
  static const crossScriptTop = 5;

  /// Every word of [q] is in Korean, Japanese or Chinese script.
  static bool _onlyAsian(String q) {
    final w = words(q);
    return w.isNotEmpty && w.every((x) => _asian.hasMatch(x) && !_latin.hasMatch(x));
  }

  /// The iTunes songs that match [q], each once, in iTunes order.
  static List<SongHit> topSongs(String q, List<SongHit> itunes) {
    final otherScript = _onlyAsian(q);
    final byKey = <String, SongHit>{};
    for (final (i, h) in itunes.indexed) {
      final names = '${h.title} ${h.artist}';
      if (matches(q, h) || (otherScript && i < crossScriptTop && !_asian.hasMatch(names))) byKey.putIfAbsent(h.key, () => h);
    }
    return byKey.values.toList();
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

  /// One row per song in iTunes order, with the LRCLIB page and the iTunes cover; then the songs
  /// only LRCLIB has. Drops what does not match the words of [q]. [duration] is the length of the
  /// wanted track when it is known.
  static SongResults merge(String q, List<SongHit> lrclib, List<SongHit> itunes, {double? duration, bool failed = false}) {
    final songs = topSongs(q, itunes);
    final known = {for (final h in songs) h.key};
    final groups = <String, List<SongHit>>{};
    for (final h in lrclib) {
      // An upload found by the song's own names belongs to it even if the query words differ.
      if (known.contains(h.key) || matches(q, h)) groups.putIfAbsent(h.key, () => []).add(h);
    }
    // Uploads named after the same song in another way ("Ed Sheeran - Shape of You" by 7clouds) are
    // the song iTunes also knows, when that one is here already.
    final names = [for (final e in groups.entries) if (known.contains(e.key)) {...words(e.value.first.title), ...words(e.value.first.artist)}];
    groups.removeWhere((key, hits) {
      if (known.contains(key)) return false;
      final title = words(hits.first.title).toSet(), both = {...title, ...words(hits.first.artist)};
      return names.any((k) => title.difference(k).difference(_noise).isEmpty && (both.containsAll(k) || k.containsAll(both)));
    });

    /// Several uploads of one song: the one as long as the real track (not a sped-up or cut one),
    /// with time tags when there is a choice.
    SongHit best(List<SongHit> uploads, double? want) {
      final lengths = [for (final h in uploads) h.duration ?? 0]..sort();
      final target = want ?? lengths[lengths.length ~/ 2];
      double off(SongHit h) => ((h.duration ?? 0) - target).abs();
      return uploads.reduce((a, b) {
        final nearA = off(a) <= 3, nearB = off(b) <= 3;
        if (nearA != nearB) return nearA ? a : b;
        if (nearA && a.synced != b.synced) return a.synced ? a : b;
        return off(a) <= off(b) ? a : b;
      });
    }

    final hits = <SongHit>[];
    for (final (i, s) in songs.indexed) {
      final uploads = groups[s.key];
      if (uploads == null) {
        hits.add(s);
        continue;
      }
      final page = best(uploads, (i == 0 ? duration : null) ?? s.duration);
      // iTunes' names, length and cover; LRCLIB's page.
      hits.add(SongHit(title: s.title, artist: s.artist, album: s.album, duration: s.duration, artworkURL: s.artworkURL, lrclibID: page.lrclibID, synced: page.synced));
    }
    for (final e in groups.entries) {
      if (!known.contains(e.key)) hits.add(best(e.value, hits.isEmpty ? duration : null));
    }
    return SongResults(hits.take(maxHits).toList(), failed: failed);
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
