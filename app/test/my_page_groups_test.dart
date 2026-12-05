import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lyrics_translator/app/app_model.dart';
import 'package:lyrics_translator/core/collection.dart';
import 'package:lyrics_translator/main.dart';
import 'package:shared_preferences/shared_preferences.dart';

// My page: every group starts closed with its current setting beside it; one opens at a time.
void main() {
  testWidgets('groups start closed and open one at a time', (tester) async {
    tester.view.physicalSize = const Size(390, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    final m = AppModel.test(
      collection: CollectionSnapshot(),
      settings: AppSettings()..hasOnboarded = true,
      prefs: await SharedPreferences.getInstance(),
      baseDir: Directory.systemTemp.createTempSync(),
    );
    await tester.pumpWidget(LyricsTranslatorApp(model: m));
    await tester.pumpAndSettle();
    m.selectTab(AppTab.my);
    await tester.pumpAndSettle();
    for (final g in ['디자인 실험', '테마', '번역 엔진', '언어', '가사 기본 설정', '음악 앱', '계정 및 데이터']) {
      expect(find.text(g), findsOneWidget, reason: g);
    }
    expect(find.text('발음 표시'), findsNothing);
    expect(find.text('발음 끔'), findsOneWidget, reason: 'the closed row shows the setting');
    expect(find.text('Spotify 계정'), findsNothing);

    await tester.tap(find.text('가사 기본 설정'));
    await tester.pumpAndSettle();
    expect(find.text('발음 표시'), findsOneWidget);
    await tester.tap(find.text('디자인 실험'));
    await tester.pumpAndSettle();
    expect(find.text('앞으로 나오기'), findsOneWidget);
    expect(find.text('발음 표시'), findsNothing, reason: 'one group at a time');
    await tester.tap(find.text('디자인 실험'));
    await tester.pumpAndSettle();
    expect(find.text('앞으로 나오기'), findsNothing);
  });
}
