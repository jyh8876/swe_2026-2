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
  /// "Through the Night (밤편지)", "아이유 (IU)".
  String get key => keys.first;

  /// Every way the song is named: the names without their bracketed other-script alias first, then
  /// with the alias in their place. LRCLIB often writes both ("Through the Night (밤편지) · IU
  /// (아이유)"), the Korean Apple Music storefront one ("밤편지 · 아이유").
  List<String> get keys {
    final titles = _names(SongSearch.withoutFeat(title)), artists = _names(TrackNormalizer.primaryArtist(artist));
    return [
      for (final t in titles)
        for (final a in artists) '${SongSearch.words(t).join(' ')}|${SongSearch.words(a).join(' ')}',
    ];
  }

  static final _bracketed = RegExp(r'\s*[\(\[]([^\)\]]*)[\)\]]');

  /// [name] without its other-script brackets, then each of those brackets as a name of its own.
  static List<String> _names(String name) {
    final rest = name.replaceAll(_bracketed, '').trim();
    if (rest.isEmpty) return [name];
    // Only a name wholly in one script has an alias in the other: "한강 gang (Megamix)" mixes both,
    // so its "(Megamix)" is part of the title.
    bool asian(String s) => SongSearch._asian.hasMatch(s);
    bool latin(String s) => SongSearch._latin.hasMatch(s.toLowerCase());
    final asianOnly = asian(rest) && !latin(rest), latinOnly = latin(rest) && !asian(rest);
    bool alias(String inside) => (asianOnly && latin(inside) && !asian(inside)) || (latinOnly && asian(inside) && !latin(inside));
    final aliases = [for (final m in _bracketed.allMatches(name)) if (alias(m[1]!)) m[1]!.trim()];
    final plain = name.replaceAllMapped(_bracketed, (m) => alias(m[1]!) ? '' : m[0]!).trim();
    return [plain, ...aliases];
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

/// Song search for "노래 추가": LRCLIB and a music catalog at the same time.
///
/// The catalog is Apple Music's search (with the developer token from our server; no Apple Music
/// account needed): it ranks the well-known recording first, forgives typos and plurals ("pyramid
/// frank" → Pyramids, Frank Ocean) and knows Korean names in the Korean storefront (밤편지, 아이유).
/// Without a token, or when it fails, the iTunes Search API takes its place. LRCLIB has no ranking
/// ("Yellow" gives Yellow Magic Orchestra before Coldplay), so the list follows the catalog and each
/// song gets its LRCLIB page; the top songs LRCLIB's answer missed are looked up once more by title
/// and artist. Songs whose names hold every word typed, the artist included, come first.
///
/// Only song names are fetched. LRCLIB's v2 search says whether a track has lyrics but does not
/// send them; v1 does, so there is no fallback to it. The user opens the page and takes the lyrics.
class SongSearch {
  final http.Client client;

  /// Apple Music's developer token, or null (no server, offline): the iTunes search is used then.
  final Future<String?> Function()? appleMusicToken;

  /// Apple Music storefront for the user ("kr", "us").
  final String Function() storefront;
  SongSearch({http.Client? client, this.appleMusicToken, String Function()? storefront})
      : client = client ?? http.Client(),
        storefront = storefront ?? (() => 'us');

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
      _try(() async => await _try(() => appleMusic(q)) ?? await itunes(q)),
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
    final names = song.keys.toSet();
    final found = [for (final h in hits ?? const <SongHit>[]) if (h.keys.any(names.contains)) h];
    if (found.isNotEmpty || song.duration == null) return found;
    // The artist may be written in another script there (더콰이엇 / The Quiett): the title alone,
    // kept when the title and the length (within [sameLength] s) agree.
    final byTitle = await _try(() => lrclib(withoutFeat(song.title)));
    return [for (final h in byTitle ?? const <SongHit>[]) if (sameByLength(song, h)) h];
  }

  /// How far two lengths of the same recording may be apart, in seconds.
  static const sameLength = 3.0;

  /// The same title (feat. parts aside, in either script of a bracketed alias) and the same length
  /// within [sameLength] s: the same song even when the artist is written in another script.
  /// Only when the two artists are written in different scripts: two Latin names that differ are
  /// two songs (Katherine Ho's and Yellow Generation's "Yellow" are both about 4 minutes).
  static bool sameByLength(SongHit a, SongHit b) {
    final x = a.duration, y = b.duration;
    if (x == null || y == null || (x - y).abs() > sameLength) return false;
    if (_asian.hasMatch(a.artist) == _asian.hasMatch(b.artist)) return false;
    String titleOf(String key) => key.split('|').first;
    final titles = {for (final k in a.keys) titleOf(k)}..remove('');
    return b.keys.map(titleOf).any(titles.contains);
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
            title: _title('${m['trackName'] ?? ''}', _artist('${m['artistName'] ?? ''}')),
            artist: _artist('${m['artistName'] ?? ''}'),
            album: m['albumName'] as String?,
            duration: (m['duration'] as num?)?.toDouble(),
            lrclibID: (m['id'] as num).toInt(),
            synced: m['hasSyncedLyrics'] == true,
          ),
    ];
  }

  /// Apple Music's catalog search; null when there is no token.
  Future<List<SongHit>> appleMusic(String q) async {
    final token = await appleMusicToken?.call();
    if (token == null) throw http.ClientException('no Apple Music token');
    final r = await client.get(
      Uri.https('api.music.apple.com', '/v1/catalog/${storefront()}/search', {'term': q, 'types': 'songs', 'limit': '25'}),
      headers: {'Authorization': 'Bearer $token'},
    ).timeout(const Duration(seconds: 6));
    if (r.statusCode != 200) throw http.ClientException('Apple Music ${r.statusCode}');
    final songs = ((((jsonDecode(utf8.decode(r.bodyBytes)) as Map)['results'] as Map?)?['songs'] as Map?)?['data'] as List?) ?? const [];
    return [
      for (final s in songs.whereType<Map>())
        if (s['attributes'] case final Map a when '${a['name'] ?? ''}'.isNotEmpty)
          SongHit(
            title: '${a['name']}',
            artist: '${a['artistName'] ?? ''}',
            album: a['albumName'] as String?,
            duration: a['durationInMillis'] is num ? (a['durationInMillis'] as num) / 1000 : null,
            artworkURL: (a['artwork'] as Map?)?['url'] is String
                ? ((a['artwork'] as Map)['url'] as String).replaceAll('{w}', '600').replaceAll('{h}', '600')
                : null,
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

  /// "Frank Ocean - Topic" → "Frank Ocean": YouTube's automatic artist channels, where many LRCLIB
  /// uploads come from.
  static String _artist(String name) => name
      .replaceFirst(RegExp(r"\s*'[^']*'\s*$"), '') // NewJeans (뉴진스) 'Hype Boy (하입보이)': a title pasted in
      .replaceFirst(RegExp(r'\s*-\s*Topic\s*$', caseSensitive: false), '')
      .trim();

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
    // Every name of the catalog's songs, to the song's own key.
    final owner = <String, String>{};
    for (final s in songs) {
      for (final k in s.keys) {
        owner.putIfAbsent(k, () => s.key);
      }
    }
    String? ownerOf(SongHit h) => h.keys.map((k) => owner[k]).whereType<String>().firstOrNull;
    final known = {for (final h in songs) h.key};
    final groups = <String, List<SongHit>>{};
    for (final h in lrclib) {
      // An upload found by the song's own names (in either script) belongs to it even if the query
      // words differ.
      final o = ownerOf(h);
      if (o != null || matches(q, h)) groups.putIfAbsent(o ?? h.key, () => []).add(h);
    }
    // Uploads with the song's title and length but the artist in another script (The Quiett for
    // 더콰이엇) are that song.
    for (final key in [...groups.keys]) {
      if (known.contains(key)) continue;
      final hits = groups[key]!;
      final s = songs.where((s) => hits.any((h) => sameByLength(s, h))).firstOrNull;
      if (s == null) continue;
      groups.remove(key);
      groups.putIfAbsent(s.key, () => []).addAll(hits);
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
    SongHit best(List<SongHit> all, double? want) {
      final lengths = [for (final h in all) h.duration ?? 0]..sort();
      final target = want ?? lengths[lengths.length ~/ 2];
      double off(SongHit h) => ((h.duration ?? 0) - target).abs();
      // With time tags when any upload of about this length has them: the plain ones are dropped.
      final synced = [for (final h in all) if (h.synced && off(h) <= max(10.0, target * 0.05)) h];
      final uploads = synced.isEmpty ? all : synced;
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
    // The songs named by every word typed, the artist included ("pyramids frank"), before covers
    // and other artists that only share the title or an album name.
    final named = [for (final h in hits) if (namedBy(q, h)) h];
    final ranked = [...named, for (final h in hits) if (!named.contains(h)) h];
    return SongResults(ranked.take(maxHits).toList(), failed: failed);
  }

  /// The user named this very song: every word typed is a word of its title or artist (whole
  /// words, give or take a typo or a plural: "pyramid" → Pyramids), most of the title is typed, and
  /// another word names the artist ("pyramids frank"). Little words (of, the, you) never name the
  /// artist, and one word for both ("yellow" for Yellow Generation's "YELLOW") does not count.
  static bool namedBy(String q, SongHit h) {
    final title = words(withoutFeat(h.title)), artist = words(TrackNormalizer.primaryArtist(h.artist));
    bool same(String w, String x) => x == w || _close(w, x) || (w.length >= 4 && x.startsWith(w) && x.length - w.length <= 2);
    bool has(List<String> list, String w) => list.any((x) => same(w, x)) || (w.length >= 4 && list.join() == w);
    final typed = words(q);
    if (typed.isEmpty || !typed.every((w) => has(title, w) || has(artist, w))) return false;
    final titleTyped = title.where((x) => typed.any((w) => same(w, x))).length;
    if (titleTyped * 2 < title.length) return false;
    for (var i = 0; i < typed.length; i++) {
      for (var j = 0; j < typed.length; j++) {
        final a = typed[j];
        if (i != j && has(title, typed[i]) && a.length >= 3 && !_little.contains(a) && has(artist, a)) return true;
      }
    }
    return false;
  }

  static const _little = {'the', 'and', 'for', 'you', 'your', 'not', 'with', 'from', 'feat', 'ft'};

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
