import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:lyrics_translator/app/app_model.dart';
import 'package:lyrics_translator/core/collection.dart';
import 'package:lyrics_translator/core/lyrics.dart';
import 'package:lyrics_translator/core/models.dart';
import 'package:lyrics_translator/core/music_service.dart';
import 'package:lyrics_translator/core/playback.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('Korea (or the app in Korean): YouTube Music, Spotify, Melon, Apple Music, then Genie, FLO, SoundCloud; every app is offered', () {
    final (main, more) = MusicService.choices('kr');
    expect(main, [MusicService.youtubeMusic, MusicService.spotify, MusicService.melon, MusicService.appleMusic]);
    expect(more, [MusicService.genie, MusicService.flo, MusicService.soundcloud]);
    expect(MusicService.choices('US', language: 'ko').$1, contains(MusicService.melon));
    final (us, usMore) = MusicService.choices('US', language: 'en');
    expect(us, isNot(contains(MusicService.melon)));
    expect({...us, ...usMore}, MusicService.values.toSet());
  });

  test('search links: Spotify and YouTube Music open on the song; Melon, Genie and FLO only open the app', () {
    expect(MusicService.spotify.searchLink('Coldplay Yellow').toString(), 'spotify:search:Coldplay%20Yellow');
    expect(MusicService.youtubeMusic.searchLink('Coldplay Yellow').toString(), 'https://music.youtube.com/search?q=Coldplay+Yellow');
    for (final s in [MusicService.melon, MusicService.genie, MusicService.flo]) {
      expect(s.searchLink('x'), isNull, reason: s.id);
      expect(s.appLink, isNotNull, reason: s.id);
    }
    expect(MusicService.byId('melon'), MusicService.melon);
    expect(MusicService.byId('vibe'), isNull);
    expect(AppSettings.fromJson({'musicService': 'nope'}).musicService, isNull);
    expect(AppSettings.fromJson((AppSettings()..musicService = 'flo').toJson()).musicService, 'flo');
  });

  group('a release of another length is still the song (lyrics no longer stall)', () {
    const playing = TrackKey(title: 'Yellow', artist: 'Coldplay', duration: 272);
    test('same names, 12 s longer, no other song by these names', () {
      const ours = TrackKey(title: 'Yellow', artist: 'Coldplay', duration: 260);
      expect(TrackMatcher.matches(ours, playing), isFalse);
      expect(TrackMatcher.looselyMatches(ours, playing, [ours]), isTrue);
      expect(TrackMatcher.looselyMatches(ours, playing, [ours, const TrackKey(title: 'Yellow', artist: 'Coldplay', duration: 180)]), isFalse);
      expect(TrackMatcher.looselyMatches(const TrackKey(title: 'Yellow', artist: 'Coldplay', duration: 150), playing, const []), isFalse);
      expect(TrackMatcher.looselyMatches(const TrackKey(title: 'Clocks', artist: 'Coldplay', duration: 272), playing, const []), isFalse);
    });

    test('the player follows it', () async {
      SharedPreferences.setMockInitialValues({});
      final snap = CollectionSnapshot();
      final song = Song(title: 'Yellow', artist: 'Coldplay', duration: 260, lyricsType: LyricsType.synced, sourceProvider: 'manual', status: SongStatus.done);
      snap.addSong(song, LRCParser.parse('[00:01.00]look at the stars'));
      final m = AppModel.test(
          collection: snap, settings: AppSettings()..hasOnboarded = true, prefs: await SharedPreferences.getInstance(), baseDir: Directory.systemTemp.createTempSync());
      m.debugReport(PlaybackSnapshot(track: playing, position: 30, isPlaying: true));
      expect(m.isNowPlaying(song), isTrue);
      expect(m.positionOf(song), closeTo(30, 1));
    });
  });
}
