import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lyrics_translator/app/app_model.dart';
import 'package:lyrics_translator/app/platform_services.dart';
import 'package:lyrics_translator/core/collection.dart';
import 'package:lyrics_translator/core/lyrics.dart';
import 'package:lyrics_translator/core/models.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Feedback 11/19 (1차 테스트): add flow without the search step, per-song 발음.
void main() {
  Future<AppModel> model(CollectionSnapshot snap, {bool reading = true}) async {
    SharedPreferences.setMockInitialValues({});
    return AppModel.test(
        collection: snap,
        settings: AppSettings()
          ..hasOnboarded = true
          ..addFlow = AddFlow.form
          ..showReading = reading,
        prefs: await SharedPreferences.getInstance(),
        baseDir: Directory.systemTemp.createTempSync());
  }

  test('#3/#10 a recommended track opens the add screen with title and artist in their own fields', () async {
    final m = await model(CollectionSnapshot());
    m.openAdd(const TrackKey(title: 'Count on Me', artist: 'Bruno Mars, Someone', duration: 197));
    final route = m.libraryPath.last as AddRoute;
    expect(route.draft.title, 'Count on Me');
    expect(route.draft.artist, 'Bruno Mars');
    expect(route.draft.duration, 197);

    // "+ 노래 추가" goes straight to an empty add screen.
    m.setPath([]);
    m.openAdd();
    expect((m.libraryPath.single as AddRoute).draft.title, '');
  });

  test('#3 a track already in the collection opens its LP instead', () async {
    final snap = CollectionSnapshot();
    final song = Song(title: 'Count on Me', artist: 'Bruno Mars', lyricsType: LyricsType.plain, sourceProvider: 'manual', status: SongStatus.done);
    snap.addSong(song, LRCParser.parse('a'));
    final m = await model(snap);
    m.openAdd(const TrackKey(title: 'Count on Me', artist: 'Bruno Mars'), true);
    expect((m.libraryPath.single as PlayerRoute).songID, song.id);
  });

  test('#8 발음 is kept per song; the 마이페이지 switch is the default for new songs', () async {
    final m = await model(CollectionSnapshot(), reading: false);
    final a = m.addSong(AddSongDraft()
      ..title = 'A'
      ..artist = 'X'
      ..lyrics = 'line');
    expect(m.readingOn(a), isFalse);
    m.setReading(a, true);
    expect(m.readingOn(a), isTrue);
    // Changing the default later leaves existing songs alone.
    m.updateSettings((s) => s.showReading = false);
    expect(m.readingOn(a), isTrue);
    m.updateSettings((s) => s.showReading = true);
    final b = m.addSong(AddSongDraft()
      ..title = 'B'
      ..artist = 'Y'
      ..lyrics = 'line');
    expect(m.readingOn(b), isTrue);
    m.setReading(b, false);
    expect(m.readingOn(b), isFalse);
    expect(m.readingOn(a), isTrue);
  });

  test('#8 the per-song 발음 choice survives saving', () {
    final s = Song(title: 'A', artist: 'X', lyricsType: LyricsType.plain, sourceProvider: 'manual', showReading: false);
    final c = DateCodec.local;
    expect(Song.fromJson(s.toJson(c), c).showReading, isFalse);
    final legacy = s.toJson(c)..remove('showReading');
    expect(Song.fromJson(legacy, c).showReading, isNull);
  });

  test('앨범 커버 수정: a new photo gets a new file, so the old cached image is not shown again', () async {
    final m = await model(CollectionSnapshot());
    final id = m.addSong(AddSongDraft()
      ..title = 'A'
      ..artist = 'X'
      ..lyrics = 'line');
    final tmp = Directory.systemTemp.createTempSync();
    final first = File('${tmp.path}/1.jpg')..writeAsBytesSync([1, 2, 3]);
    final second = File('${tmp.path}/2.jpg')..writeAsBytesSync([4, 5, 6]);
    m.setCoverFromFile(id, first.path);
    final a = m.collection.song(id)!.coverPath!;
    await Future<void>.delayed(const Duration(milliseconds: 2));
    m.setCoverFromFile(id, second.path);
    final b = m.collection.song(id)!.coverPath!;
    expect(b, isNot(a));
    expect(CoverStore.file(b).readAsBytesSync(), [4, 5, 6]);
    expect(CoverStore.file(a).existsSync(), isFalse);
  });
}
