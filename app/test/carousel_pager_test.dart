import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lyrics_translator/app/app_model.dart';
import 'package:lyrics_translator/core/collection.dart';
import 'package:lyrics_translator/core/lyrics.dart';
import 'package:lyrics_translator/core/models.dart';
import 'package:lyrics_translator/main.dart';
import 'package:shared_preferences/shared_preferences.dart';

// The carousel's pager bar: dragging it moves the albums with the finger, one tick per album passed
// (it used to restart an animation and buzz on every move).
void main() {
  testWidgets('dragging the pager goes album by album, one tick each', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final snap = CollectionSnapshot();
    for (var i = 0; i < 5; i++) {
      snap.addSong(Song(id: 'song-$i', title: 'Song $i', artist: 'Team', lyricsType: LyricsType.plain, sourceProvider: 'manual', status: SongStatus.done),
          LRCParser.parse('line'));
    }
    final m = AppModel.test(
      collection: snap,
      settings: AppSettings()
        ..hasOnboarded = true
        ..libraryLayout = LibraryLayout.carousel,
      prefs: await SharedPreferences.getInstance(),
      baseDir: Directory.systemTemp.createTempSync(),
    );
    var ticks = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'HapticFeedback.vibrate') ticks++;
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, null));
    await tester.pumpWidget(LyricsTranslatorApp(model: m));
    await tester.pump(const Duration(seconds: 1));
    final bar = find.descendant(of: find.byWidgetPredicate((w) => w is Semantics && w.properties.label == '앨범 위치'), matching: find.byType(GestureDetector)).first;
    final r = tester.getRect(bar);
    final g = await tester.startGesture(r.centerLeft + const Offset(2, 0));
    for (var x = 2.0; x <= r.width - 2; x += 6) {
      await g.moveTo(r.centerLeft + Offset(x, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await tester.pump(const Duration(seconds: 1));
    expect(ticks, inInclusiveRange(1, 4), reason: 'one tick per album passed');
    expect(find.text('5 / 5'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
