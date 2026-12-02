import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lyrics_translator/app/app_model.dart';
import 'package:lyrics_translator/core/collection.dart';
import 'package:lyrics_translator/core/lyrics.dart';
import 'package:lyrics_translator/core/models.dart';
import 'package:lyrics_translator/core/playback.dart';
import 'package:lyrics_translator/main.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Source extends SimulatedSource {
  final calls = <String>[];
  _Source() : super(const TrackKey(title: 'Song', artist: 'Band', duration: 60));
  @override
  Future<void> pause() async => calls.add('pause');
  @override
  Future<void> play() async => calls.add('play');
  @override
  Future<void> seek(double position) async => calls.add('seek $position');
}

void main() {
  late AppModel m;
  late _Source source;
  late Song song;
  Future<void> setUpModel() async {
    SharedPreferences.setMockInitialValues({});
    final snap = CollectionSnapshot();
    song = Song(title: 'Song', artist: 'Band', duration: 60, lyricsType: LyricsType.synced, sourceProvider: 'manual', status: SongStatus.done, showReading: true);
    snap.addSong(song, LRCParser.parse('[00:01.00]one\n[00:50.00]two'));
    m = AppModel.test(collection: snap, settings: AppSettings()..hasOnboarded = true, prefs: await SharedPreferences.getInstance(), baseDir: Directory.systemTemp.createTempSync());
    source = _Source();
    m.debugAttach(source);
  }

  PlaybackSnapshot at(double p, {bool playing = true, String title = 'Song', double? length = 60}) =>
      PlaybackSnapshot(track: TrackKey(title: title, artist: 'Band', duration: length), position: p, isPlaying: playing);

  test('off: stops at the start; on: plays again', () async {
    await setUpModel();
    m.debugReport(at(30));
    expect(m.catchSongEnd(song), isFalse);
    m.debugReport(at(59.2));
    expect(m.catchSongEnd(song), isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(source.calls, ['pause', 'seek 0.0']);
    expect(m.isPlayingSong(song), isFalse);
    expect(m.positionOf(song), 0);
    expect(m.catchSongEnd(song), isFalse, reason: 'once per end');

    await setUpModel();
    m.updateSettings((s) => s.repeatSong = true);
    m.debugReport(at(59.2));
    expect(m.catchSongEnd(song), isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(source.calls, ['seek 0.0']);
    expect(m.isPlayingSong(song), isTrue);
  });

  test('left alone: paused, another song, unknown length', () async {
    await setUpModel();
    for (final s in [at(59.5, playing: false), at(59.5, title: 'Other'), at(59.5, length: null)]) {
      m.debugReport(s);
      expect(m.catchSongEnd(song), isFalse);
    }
    expect(source.calls, isEmpty);
  });

  testWidgets('only while the lyrics are on screen; the button switches repeat', (t) async {
    await setUpModel();
    await t.pumpWidget(LyricsTranslatorApp(model: m));
    await t.pump(const Duration(milliseconds: 300));
    m.debugReport(at(59.3));
    await t.pump(const Duration(milliseconds: 300));
    expect(source.calls, isEmpty, reason: 'home screen');
    m.setPath([PlayerRoute(song.id)]);
    await t.pump();
    await t.pump(const Duration(milliseconds: 600));
    m.debugReport(at(59.3));
    await t.pump(const Duration(milliseconds: 300));
    expect(source.calls, ['pause', 'seek 0.0']);
    await t.tap(find.byTooltip('한 곡 반복'));
    await t.pump(const Duration(milliseconds: 300));
    expect(m.settings.repeatSong, isTrue);
    expect(find.byTooltip('한 곡 반복 끄기'), findsOneWidget);
    await t.pump(const Duration(seconds: 6));
    await t.pumpWidget(const SizedBox());
  });

  test('defaults: 발음 off and the stack home, once, also for songs from before', () async {
    await setUpModel();
    expect(AppSettings().showReading, isFalse);
    expect(AppSettings.fromJson({}).libraryLayout, LibraryLayout.stack);
    expect(LibraryLayout.values, [LibraryLayout.stack, LibraryLayout.carousel, LibraryLayout.grid, LibraryLayout.list]);
    m.settings = AppSettings.fromJson({'showReading': true, 'libraryLayout': 'grid'});
    m.debugApplyNewDefaults();
    expect(m.settings.showReading, isFalse);
    expect(m.settings.libraryLayout, LibraryLayout.stack);
    expect(m.readingOn(song.id), isFalse);
    // Chosen after the update: kept.
    m.setReading(song.id, true);
    m.updateSettings((s) => s.libraryLayout = LibraryLayout.grid);
    m.settings = AppSettings.fromJson(m.settings.toJson());
    m.debugApplyNewDefaults();
    expect(m.readingOn(song.id), isTrue);
    expect(m.settings.libraryLayout, LibraryLayout.grid);
  });
}
