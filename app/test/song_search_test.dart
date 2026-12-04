import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:lyrics_translator/app/app_model.dart';
import 'package:lyrics_translator/core/collection.dart';
import 'package:lyrics_translator/core/models.dart';
import 'package:lyrics_translator/core/song_search.dart';
import 'package:lyrics_translator/main.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, Object?> lr(int id, String title, String artist, double d, {bool synced = true, bool plain = true, bool instrumental = false}) => {
      'id': id, 'trackName': title, 'artistName': artist, 'albumName': '', 'duration': d,
      'instrumental': instrumental, 'hasPlainLyrics': plain, 'hasSyncedLyrics': synced,
    };
Map<String, Object?> it(String title, String artist, int ms) =>
    {'trackName': title, 'artistName': artist, 'trackTimeMillis': ms, 'artworkUrl100': 'https://x.test/a/100x100bb.jpg'};

void main() {
  final asked = <Uri>[];
  /// [byName]: LRCLIB's answer to a search for these exact words (the lookup by title and artist).
  SongSearch search(List<Map> lrclib, List<Map> itunes, {int lrclibStatus = 200, int itunesStatus = 200, Map<String, List<Map>> byName = const {}}) {
    asked.clear();
    return SongSearch(client: MockClient((r) async {
      asked.add(r.url);
      http.Response json(Object o, int status) => http.Response.bytes(utf8.encode(jsonEncode(o)), status);
      if (r.url.host != 'lrclib.net') return json({'results': itunes}, itunesStatus);
      return json(byName[r.url.queryParameters['q']] ?? lrclib, lrclibStatus);
    }));
  }

  test('asks both services and only the LRCLIB search that sends no lyrics', () async {
    await search([], []).search('Ditto NewJeans');
    expect(asked.map((u) => u.host).toSet(), {'lrclib.net', 'itunes.apple.com'});
    expect(asked.firstWhere((u) => u.host == 'lrclib.net').path, '/api/v2/search');
  });

  test('iTunes order: the well-known song first with its cover, LRCLIB page found by title and artist', () async {
    // LRCLIB answers "Yellow" with lesser-known songs; asked "Yellow Coldplay" it has Coldplay's.
    final r = await search([
      lr(1, 'YELLOW', 'Yellow Generation', 248),
      lr(2, 'Yellow Magic', 'Yellow Magic Orchestra', 377),
    ], [
      it('Yellow', 'Coldplay', 269000),
      it('Yellow', 'Katherine Ho', 249000),
    ], byName: {
      'Yellow Coldplay': [lr(9, 'Coldplay - Yellow (Official Video)', 'Coldplay', 272), lr(10, 'Yellow', 'Coldplay', 270)],
    }).search('Yellow');
    expect([for (final h in r.hits) (h.title, h.artist, h.lrclibID)], [
      ('Yellow', 'Coldplay', 10),
      ('Yellow', 'Katherine Ho', null),
      ('YELLOW', 'Yellow Generation', 1),
      ('Yellow Magic', 'Yellow Magic Orchestra', 2),
    ]);
    expect(r.hits.first.artworkURL, 'https://x.test/a/600x600bb.jpg');
    expect(r.hits.first.lyricsPage.toString(), 'https://lrclib.net/tracks/10');
    expect(asked.where((u) => u.host == 'lrclib.net').map((u) => u.queryParameters['q']), containsAll(['Yellow', 'Yellow Coldplay', 'Yellow Katherine Ho']));
  });

  test('a feat. part is the same song, a remix with a feat. part is not', () {
    expect(SongSearch.withoutFeat('Song (feat. X) [Chromatics Remix]'), 'Song [Chromatics Remix]');
    expect(SongSearch.withoutFeat('Song feat. X'), 'Song');
    expect(const SongHit(title: 'Blinding Lights (feat. Chromatics) [Chromatics Remix]', artist: 'The Weeknd').key,
        isNot(const SongHit(title: 'Blinding Lights', artist: 'The Weeknd').key));
    expect(const SongHit(title: 'Hype Boy (하입보이)', artist: 'NewJeans (뉴진스)').key, const SongHit(title: 'Hype Boy', artist: 'NewJeans').key);
  });

  test("a Korean query keeps iTunes' first answers under their English names", () async {
    final r = await search([], [it('Through the Night', 'IU', 253000), it('Lilac', 'IU', 214000), it('Song', 'Someone', 1000), it('A', 'B', 1), it('C', 'D', 1), it('Far', 'Down', 1)]).search('밤편지');
    expect(r.hits.map((h) => h.title), ['Through the Night', 'Lilac', 'Song', 'A', 'C']);
    // Latin words still have to match.
    expect((await search([], [it('Lilac', 'IU', 1)]).search('zxqv')).isEmpty, isTrue);
  });

  test('one row per song, the upload as long as the real track; iTunes keeps what LRCLIB lacks', () async {
    final r = await search([
      lr(1, 'Ditto', 'NewJeans', 110),
      lr(2, 'Ditto', 'NewJeans', 186),
      lr(3, 'NewJeans - Ditto (Official Video)', 'NewJeans', 330),
    ], [
      it('Ditto', 'NewJeans', 185507),
      it('Ditto (250 Remix)', 'NewJeans', 201867),
    ]).search('Ditto NewJeans');
    expect(r.withLyrics.single.lyricsPage.toString(), 'https://lrclib.net/tracks/2');
    expect(r.withLyrics.single.artworkURL, 'https://x.test/a/600x600bb.jpg');
    expect(r.hits.map((h) => h.title), ['Ditto', 'Ditto (250 Remix)']);
  });

  test('the same song under messy names is shown once; a cover by someone else stays', () async {
    final r = await search([
      lr(1, 'Shape of You', 'Ed Sheeran', 234),
      lr(2, 'Ed_Sheeran_-_Shape_of_You_[Official_Music_Video]', 'Ed Sheeran', 263),
      lr(3, 'Shape of You', 'Ed Sheeran - Shape of You', 233),
      lr(4, 'Shape of You', 'Shape of You', 231),
      lr(5, 'Ed Sheeran - Shape of You', '7clouds', 231),
      lr(6, 'Shape of You (Ed Sheeran Cover)', 'Boyce', 231),
    ], [it('Shape of You', 'Ed Sheeran', 233713)]).search('Shape of You Ed Sheeran');
    expect(r.withLyrics.map((h) => h.lrclibID), [1, 6]);
  });

  test('tracks without lyrics and unrelated answers are left out', () async {
    final r = await search([
      lr(1, 'hold fast', 'catharsis', 223),
      lr(2, 'Yellow', 'Coldplay', 270, synced: false, plain: false),
      lr(3, 'Yellow', 'Coldplay', 270, instrumental: true),
    ], [it('He About To Lose Me', 'Britney Spears', 200000)]).search('hold me');
    expect(r.isEmpty, isTrue);
    expect(r.failed, isFalse);
  });

  test('matching: typos, apostrophes, a word in another script', () {
    const yellow = SongHit(title: 'Yellow', artist: 'Coldplay');
    expect(SongSearch.matches('yellow coldpaly', yellow), isFalse); // two letters swapped: two edits
    expect(SongSearch.matches('yelow coldplay', yellow), isTrue);
    expect(SongSearch.matches("dont look back", const SongHit(title: "Don't Look Back in Anger", artist: 'Oasis')), isTrue);
    expect(SongSearch.matches('뉴진스 Ditto', const SongHit(title: 'Ditto', artist: 'NewJeans')), isTrue);
    expect(SongSearch.matches('IU 밤편지', const SongHit(title: 'Lilac', artist: 'IU')), isFalse);
  });

  test('one service down still gives the other; both down is a failure', () async {
    expect((await search([], [it('Yellow', 'Coldplay', 1000)], lrclibStatus: 500).search('Yellow')).hits, hasLength(1));
    expect((await search([], [], lrclibStatus: 500, itunesStatus: 500).search('Yellow')).failed, isTrue);
  });

  test('the lyrics page belongs to the title and artist it was found for', () {
    final d = AddSongDraft()
      ..title = 'Yellow'
      ..artist = 'Coldplay'
      ..setLyricsPage(Uri.parse('https://lrclib.net/tracks/1'));
    expect(d.lyricsPageFor('Yellow ', 'Coldplay'), isNotNull);
    expect(d.lyricsPageFor('Clocks', 'Coldplay'), isNull);
  });

  Future<AppModel> app(WidgetTester t, SongSearch s) async {
    SharedPreferences.setMockInitialValues({});
    final m = AppModel.test(
        collection: CollectionSnapshot(), settings: AppSettings()..hasOnboarded = true, prefs: await SharedPreferences.getInstance(), baseDir: Directory.systemTemp.createTempSync())
      ..songSearch = s;
    await t.pumpWidget(LyricsTranslatorApp(model: m));
    await t.pumpAndSettle();
    return m;
  }

  testWidgets('search, pick, the add screen is filled and linked to the LRCLIB page', (t) async {
    final m = await app(t, search([lr(7, 'Yellow', 'Coldplay', 270)], [it('Yellow', 'Coldplay', 270000), it('Yellow (Live)', 'Coldplay', 280000)]));
    m.openAdd(const TrackKey(title: 'Yellow', artist: 'Coldplay'));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    await t.pump(const Duration(seconds: 1));
    expect(find.text('가사 있음'), findsOneWidget);
    expect(find.text('직접 입력하기'), findsOneWidget);
    final top = t.getTopLeft(find.text('Yellow')).dy, below = t.getTopLeft(find.text('Yellow (Live)')).dy;
    expect(top, lessThan(below));
    await t.tap(find.text('Yellow'));
    await t.pumpAndSettle();
    final d = (m.libraryPath.last as AddRoute).draft;
    expect((d.title, d.artist), ('Yellow', 'Coldplay'));
    expect(d.lyricsPageFor('Yellow', 'Coldplay').toString(), 'https://lrclib.net/tracks/7');
    m.pop();
    await t.pumpAndSettle();
    await t.tap(find.text('Yellow (Live)'));
    await t.pumpAndSettle();
    expect((m.libraryPath.last as AddRoute).draft.lyricsPage, isNull);
  });

  testWidgets('no results: the manual way is still there', (t) async {
    final m = await app(t, search([], []));
    m.push(const SearchRoute('zzzz'));
    await t.pump();
    await t.pump(const Duration(seconds: 1));
    await t.pump(const Duration(seconds: 1));
    expect(find.textContaining('검색 결과가 없어요'), findsOneWidget);
    await t.tap(find.text('직접 입력하기'));
    await t.pumpAndSettle();
    expect(m.libraryPath.last, isA<AddRoute>());
  });

  testWidgets('My page has no add-flow switch; "+ 노래 추가" opens the search', (t) async {
    final m = await app(t, search([], []));
    m.openSettings();
    await t.pumpAndSettle();
    expect(find.text('Old'), findsNothing);
    m.setPath([]);
    m.openAdd();
    expect(m.libraryPath.single, isA<SearchRoute>());
  });
}
