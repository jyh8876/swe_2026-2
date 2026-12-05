import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lyrics_translator/app/app_model.dart';
import 'package:lyrics_translator/core/collection.dart';
import 'package:lyrics_translator/core/lyrics.dart';
import 'package:lyrics_translator/core/models.dart';
import 'package:lyrics_translator/main.dart';
import 'package:shared_preferences/shared_preferences.dart';

// The stack draws its albums turned in 3D and the front one slid out to the right: a tap anywhere on
// the album as drawn opens its lyrics, not only where it overlaps its unturned square.
void main() {
  testWidgets('the slid-out front album is tappable past its own box', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final snap = CollectionSnapshot();
    for (final (i, title) in ['Morning', 'Noon', 'Night'].indexed) {
      snap.addSong(Song(id: 'song-$i', title: title, artist: 'Team', lyricsType: LyricsType.plain, sourceProvider: 'manual', status: SongStatus.done),
          LRCParser.parse('line'));
    }
    final m = AppModel.test(
      collection: snap,
      settings: AppSettings()
        ..hasOnboarded = true
        ..libraryLayout = LibraryLayout.stack,
      prefs: await SharedPreferences.getInstance(),
      baseDir: Directory.systemTemp.createTempSync(),
    );
    await tester.pumpWidget(LyricsTranslatorApp(model: m));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(seconds: 1));
    // Each plate's area as drawn (turned and slid); the front one reaches lowest.
    Rect drawn(Song s) => tester.getRect(find.descendant(
        of: find.byWidgetPredicate((w) => w is Semantics && w.properties.label == '${s.title}, Team 재생'), matching: find.byType(GestureDetector)).first);
    final front = (m.collection.songs.toList()..sort((a, b) => drawn(b).bottom.compareTo(drawn(a).bottom))).first;
    final box = drawn(front);
    // Near the right edge of the album as drawn: past its unturned square once it has slid out.
    await tester.tapAt(Offset(box.right - box.width * 0.06, box.center.dy + box.height * 0.1));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect(m.libraryPath.single, isA<PlayerRoute>());
    expect((m.libraryPath.single as PlayerRoute).songID, front.id);
    await tester.pumpWidget(const SizedBox());
  });
}
