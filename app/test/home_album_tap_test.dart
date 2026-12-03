import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lyrics_translator/app/app_model.dart';
import 'package:lyrics_translator/app/theme.dart';
import 'package:lyrics_translator/core/collection.dart';
import 'package:lyrics_translator/core/lyrics.dart';
import 'package:lyrics_translator/core/models.dart';
import 'package:lyrics_translator/main.dart';
import 'package:lyrics_translator/ui/library.dart';
import 'package:lyrics_translator/ui/music_app_dialog.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Every layout of the home, on iOS without Apple Music: a tap on the album opens the player with the
// music app dialog over it, which links to a search for the song.
void main() {
  for (final layout in LibraryLayout.values) {
    testWidgets('a tap on the album opens the player ($layout)', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      SharedPreferences.setMockInitialValues({});
      final snap = CollectionSnapshot();
      final song = Song(id: 'song-a', title: 'Morning', artist: 'Team', lyricsType: LyricsType.plain, sourceProvider: 'manual', status: SongStatus.failed);
      snap.addSong(song, LRCParser.parse('We walk along the river'));
      final m = AppModel.test(
        collection: snap,
        settings: AppSettings()
          ..hasOnboarded = true
          ..libraryLayout = layout,
        prefs: await SharedPreferences.getInstance(),
        baseDir: Directory.systemTemp.createTempSync(),
      );
      final opened = <String>[];
      const links = MethodChannel('vinylo/links');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(links, (call) async {
        if (call.method == 'open') opened.add((call.arguments as Map)['url'] as String);
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(links, null));
      await tester.pumpWidget(LyricsTranslatorApp(model: m));
      await tester.pump(const Duration(seconds: 1));
      final album = find.byWidgetPredicate((w) => w is AlbumPlate && w.song.id == song.id);
      final Finder target;
      if (layout == LibraryLayout.stack) {
        // The plate is drawn in perspective: its button is what gets the tap.
        final button = find.byWidgetPredicate((w) => w is Semantics && w.properties.label == 'Morning, Team 재생');
        target = find.descendant(of: button, matching: find.byType(GestureDetector)).first;
      } else {
        target = album.first;
      }
      final y = tester.getTopLeft(target).dy;
      await tester.tap(target, warnIfMissed: false);
      // While the player slides over it, the home keeps its height: the album does not drop.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(tester.getTopLeft(target).dy, moreOrLessEquals(y, epsilon: 0.5));
      expect(find.text('홈'), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      expect(m.libraryPath.single, isA<PlayerRoute>());
      expect(find.text('음악 앱에서 노래를 재생하고\nVinylo로 돌아오세요'), findsOneWidget);
      expect(find.text('Spotify에서 듣기'), findsOneWidget);
      expect(find.text('다른 음악 앱에서 재생해도 돼요'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('YouTube Music에서 듣기'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      expect(opened, ['https://music.youtube.com/search?q=Team%20Morning']);
      expect(find.text('YouTube Music에서 듣기'), findsNothing);
      expect(m.libraryPath.single, isA<PlayerRoute>());
      await tester.pumpWidget(const SizedBox());
      debugDefaultTargetPlatformOverride = null;
    });
  }

  testWidgets('the dialog fits a small phone in dark mode with large text', (tester) async {
    tester.view.physicalSize = const Size(375, 667);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final m = AppModel.test(
      collection: CollectionSnapshot(),
      settings: AppSettings()..hasOnboarded = true,
      prefs: await SharedPreferences.getInstance(),
      baseDir: Directory.systemTemp.createTempSync(),
    );
    final song = Song(id: 'song-a', title: 'Morning', artist: 'Team', lyricsType: LyricsType.plain, sourceProvider: 'manual', status: SongStatus.done);
    for (final scale in [1.0, 2.0]) {
      await tester.pumpWidget(AppScope(
        model: m,
        child: AppThemeScope(
          theme: AppTheme.dark,
          child: MaterialApp(
            builder: (context, child) => MediaQuery(data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale)), child: child!),
            home: Scaffold(body: Builder(builder: (context) => TextButton(onPressed: () => showMusicAppDialog(context, song), child: const Text('open')))),
          ),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      expect(find.text('YouTube Music에서 듣기'), findsOneWidget);
      expect(tester.takeException(), isNull, reason: '$scale');
      await tester.tap(find.byTooltip('닫기'));
      await tester.pumpAndSettle();
      expect(find.text('YouTube Music에서 듣기'), findsNothing);
    }
    // Spotify's web search only reads the song from the /search/results/ address.
    final opened = <String>[];
    const links = MethodChannel('vinylo/links');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(links, (call) async {
      if (call.method == 'open') opened.add((call.arguments as Map)['url'] as String);
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(links, null));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Spotify에서 듣기'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Spotify에서 듣기'));
    await tester.pumpAndSettle();
    expect(opened, ['https://open.spotify.com/search/results/Team%20Morning']);
  });
}
