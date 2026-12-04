import 'dart:async';
import 'dart:math';

import 'package:flutter/material.dart' hide Route;
import 'package:flutter/services.dart';

import '../app/app_model.dart';
import '../app/i18n.dart';
import '../app/platform_services.dart';
import '../app/theme.dart';
import '../core/models.dart';
import '../core/playback.dart';
import 'components.dart';
import 'line_detail.dart';
import 'player_controls.dart';
import 'library.dart' show askDelete;
import 'song_actions.dart';
import 'music_app_dialog.dart';

/// FG-06 Player · Lyrics, following the UI prototype (Figma 06 플레이어 · 가사 v2):
/// dark drifting backdrop, lyrics that follow the current line until the user scrolls,
/// "현재 줄로 이동" to resume, and a seek bar that marks saved lines and snaps to them.
/// Requirements: RQ-4, RQ-10, RQ-13, SSRD 3.1.1 modes, DCR-4, DCR-6, DCR-7.
class PlayerView extends StatefulWidget {
  final String songID;
  final bool openTiming;

  /// Opened from the home's album: the song starts (see [AppModel.startFromHome]).
  final bool play;
  const PlayerView({super.key, required this.songID, this.openTiming = false, this.play = false});
  @override
  State<PlayerView> createState() => _PlayerViewState();
}

enum _Mode { linkedSynced, linkedPlain, studyOnly }

class _PlayerViewState extends State<PlayerView> with TickerProviderStateMixin {
  late ListenSession _session = ListenSession(songID: widget.songID);
  late final AnimationController _drift = AnimationController(vsync: this, duration: const Duration(seconds: 240));
  late final Timer _ticker;
  late AppModel _model;
  final _scroll = ScrollController();
  final _keys = <int, GlobalKey>{};
  int? _lastIndex;
  bool _following = true;
  bool _programmaticScroll = false;
  int? _scrubLine;
  bool _goldBurst = false;

  /// After the user scrolls the lyrics, following resumes once they leave them alone this long
  /// (as in Spotify's and Apple Music's lyrics).
  static const resumeAfter = Duration(seconds: 3);
  Timer? _resume;
  bool _userScroll = false;

  /// Tap to sync: writing line times by tapping as each line starts.
  TapRecorder? _rec;
  DateTime? _recFirstTap;

  String get id => widget.songID;

  @override
  void initState() {
    super.initState();
    // Only the current-line change rebuilds the lyrics; the controls run their own clock.
    _ticker = Timer.periodic(const Duration(milliseconds: 100), (_) {
      if (!mounted) return;
      final song = _model.collection.song(id);
      if (song == null) return;
      if (_watched && _model.catchSongEnd(song)) _toTop();
      if (_currentIndex(_model, song, _model.collection.linesFor(id)) != _lastIndex) setState(() {});
    });
    if (widget.play) {
      WidgetsBinding.instance.addPostFrameCallback((_) async {
        final song = _model.collection.song(id);
        if (!mounted || song == null) return;
        if (await _model.startFromHome(song) && mounted) await showMusicAppDialog(context, song);
      });
    }
    if (widget.openTiming) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final song = _model.collection.song(id);
        if (mounted && song != null) _timing(_model, song, _model.collection.linesFor(id));
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _model = context.readModel;
    if (MediaQuery.of(context).disableAnimations) {
      _drift.stop();
    } else if (!_drift.isAnimating) {
      _drift.repeat();
    }
  }

  @override
  void dispose() {
    _ticker.cancel();
    _resume?.cancel();
    _drift.dispose();
    _scroll.dispose();
    _recordLater(_session);
    super.dispose();
  }

  /// The song went back to its start: so do the lyrics.
  void _toTop() {
    _resume?.cancel();
    _following = true;
    if (!_scroll.hasClients) return;
    _programmaticScroll = true;
    _scroll
        .animateTo(0, duration: const Duration(milliseconds: 500), curve: Curves.easeInOutCubic)
        .whenComplete(() => _programmaticScroll = false);
  }

  /// This song's lyrics are what the user is looking at: the top screen of the Home tab, with the
  /// app in front. Only then is the end of the song caught (music just playing is left alone).
  bool get _watched {
    final life = WidgetsBinding.instance.lifecycleState;
    if (life == AppLifecycleState.paused || life == AppLifecycleState.hidden || life == AppLifecycleState.detached) return false;
    if (_rec != null || _model.selectedTab != AppTab.library) return false;
    final top = _model.libraryPath.lastOrNull;
    return top is PlayerRoute && top.songID == id;
  }

  // ── Derived state ──

  /// Linked while the music app plays this song, or right after a seek the app has not confirmed.
  _Mode _mode(AppModel model, Song song) {
    if (model.positionOf(song) == null) return _Mode.studyOnly;
    return song.lyricsType == LyricsType.synced ? _Mode.linkedSynced : _Mode.linkedPlain;
  }

  int? _currentIndex(AppModel model, Song song, List<LyricLine> lines) {
    if (song.lyricsType != LyricsType.synced) return null;
    final p = model.positionOf(song);
    return p == null ? null : SyncEngine.lineIndex(p - song.offset, lines);
  }

  // ── Build ──

  @override
  Widget build(BuildContext context) {
    final model = context.model;
    final song = model.collection.song(id);
    if (song == null) {
      return Scaffold(
        backgroundColor: PlayerPalette.background,
        body: Center(child: Text(tr('노래를 찾을 수 없어요'), style: TextStyle(color: PlayerPalette.subtle))),
      );
    }
    final lines = model.collection.linesFor(id);
    final mode = _mode(model, song);
    // While recording, the list follows the line to tap, not the playhead.
    final current = mode == _Mode.linkedSynced && _rec == null ? _currentIndex(model, song, lines) : null;
    _onCurrentChanged(current, lines);

    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: PlayerPalette.background,
        body: Stack(children: [
          Positioned.fill(child: _Backdrop(animation: _drift)),
          SafeArea(
            child: Column(children: [
              _header(model, song, lines),
              if (_rec != null)
                _recordingNote(lines)
              else if (mode == _Mode.studyOnly)
                _studyOnlyNote(song)
              else if (model.tapSynced(song))
                _tapSyncNote(model),
              if (model.translationSkipped(id)) _skippedNote(model),
              Expanded(child: _lyrics(model, song, lines, current, mode)),
              Container(
                decoration: const BoxDecoration(border: Border(top: BorderSide(color: PlayerPalette.line))),
                padding: const EdgeInsets.fromLTRB(21, 5, 21, 12),
                child: _rec != null
                    ? _recordButton(model, song, lines)
                    : PlaybackControls(songID: id, onScrub: (p) => _onScrub(song, lines, p), onSeek: (p) => _onSeek(song, lines, p)),
              ),
            ]),
          ),
          if (_goldBurst) _goldOverlay(),
        ]),
      ),
    );
  }

  Widget _header(AppModel model, Song song, List<LyricLine> lines) {
    return SizedBox(
      height: 72,
      child: Row(children: [
        IconButton(
          tooltip: tr('홈으로 돌아가기'),
          onPressed: () => model.pop(),
          icon: const Icon(Icons.chevron_left_rounded, size: 30, color: PlayerPalette.fg),
        ),
        Container(
          width: 46,
          height: 46,
          decoration: BoxDecoration(color: PlayerPalette.weak, borderRadius: BorderRadius.circular(10.2)),
          clipBehavior: Clip.antiAlias,
          child: song.coverPath != null ? CoverArt(path: song.coverPath, radius: 0) : const Icon(Icons.music_note_rounded, color: PlayerPalette.subtle),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Flexible(
                child: Text(song.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 16, height: 22 / 16, fontWeight: FontWeight.w700, letterSpacing: -0.24, color: PlayerPalette.fg)),
              ),
              if (song.isConquered) const Padding(padding: EdgeInsets.only(left: 6), child: Icon(Icons.emoji_events_rounded, size: 16, color: Color(0xFFE3B341))),
            ]),
            const SizedBox(height: 2),
            Text(song.artist,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 14, height: 18 / 14, letterSpacing: -0.21, color: PlayerPalette.subtle)),
          ]),
        ),
        IconButton(
          tooltip: tr('더보기'),
          onPressed: () => _menu(model, song, lines),
          icon: const Icon(Icons.more_vert_rounded, color: PlayerPalette.fg),
        ),
        const SizedBox(width: 8),
      ]),
    );
  }

  /// DCR-7: study-only state, stated once and quietly. Synced lyrics follow a tap on the line
  /// being heard; plain lyrics can get their times by tapping along.
  Widget _studyOnlyNote(Song song) {
    final synced = song.lyricsType == LyricsType.synced;
    return _note(
      synced ? Icons.touch_app_outlined : Icons.menu_book_rounded,
      synced ? tr('듣고 있는 줄을 탭하면 가사가 따라와요') : tr('가사 공부 모드 · 싱크 정보가 없는 가사예요'),
      [if (!synced) _noteAction(tr('싱크 만들기'), () => _startRecording(song, _model.collection.linesFor(id)))],
    );
  }

  Widget _tapSyncNote(AppModel model) => _note(
        Icons.touch_app_outlined,
        tr('탭 싱크 · 어긋나면 듣고 있는 줄을 탭하세요'),
        [_noteAction(tr('끄기'), model.stopTapSync)],
      );

  Widget _recordingNote(List<LyricLine> lines) => _note(
        Icons.fiber_manual_record_rounded,
        tr('줄이 시작될 때마다 탭하세요 · {0}/{1}', [_rec!.next, lines.length]),
        [
          if (_rec!.next > 0) _noteAction(tr('되돌리기'), _undoMark),
          _noteAction(tr('취소'), _cancelRecording),
        ],
      );

  Widget _note(IconData icon, String text, List<Widget> actions) => Padding(
        padding: const EdgeInsets.fromLTRB(21, 0, 9, 4),
        child: Row(children: [
          Icon(icon, size: 14, color: PlayerPalette.placeholder),
          const SizedBox(width: 6),
          Expanded(child: Text(text, style: const TextStyle(fontSize: 12, color: PlayerPalette.placeholder))),
          ...actions,
        ]),
      );

  Widget _noteAction(String label, VoidCallback onPressed) => TextButton(
        onPressed: onPressed,
        style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 8), minimumSize: const Size(0, 32), visualDensity: VisualDensity.compact),
        child: Text(label, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: PlayerPalette.fg)),
      );

  /// The song is already in the target language, so there are no translations to show.
  Widget _skippedNote(AppModel model) => Padding(
        padding: const EdgeInsets.fromLTRB(21, 0, 21, 4),
        child: Row(children: [
          const Icon(Icons.translate_rounded, size: 14, color: PlayerPalette.placeholder),
          const SizedBox(width: 6),
          Expanded(
            child: Text(tr('가사가 이미 {0}(이)라서 해석을 생략했어요.', [model.targetFor(id).nativeName]), style: const TextStyle(fontSize: 12, color: PlayerPalette.placeholder)),
          ),
        ]),
      );

  // ── Seeking: the lyrics move to the target at once, before the music app reports back ──

  /// While dragging the seek bar, the list glides to the line under the playhead.
  void _onScrub(Song song, List<LyricLine> lines, double? position) {
    if (position == null) {
      _scrubLine = null;
      return;
    }
    final i = SyncEngine.lineIndex(position - song.offset, lines);
    if (i == null || i == _scrubLine) return;
    _scrubLine = i;
    if (!_following) setState(() => _following = true);
    _placeList(i);
  }

  void _onSeek(Song song, List<LyricLine> lines, double position) {
    final i = SyncEngine.lineIndex(position - song.offset, lines);
    if (!_following) setState(() => _following = true);
    if (i != null && i != _lastIndex) {
      _lastIndex = i;
      _placeList(i);
      setState(() {});
    }
  }

  /// Tap to sync: the tapped line is the one being heard, so the lyrics run from its time.
  void _tapSyncFrom(Song song, List<LyricLine> lines, LyricLine line) {
    final target = max(0.0, line.start! + song.offset);
    HapticFeedback.selectionClick();
    _model.startTapSync(song, target);
    _onSeek(song, lines, target);
  }

  // ── Tap to sync: recording line times ──

  void _startRecording(Song song, List<LyricLine> lines) {
    if (lines.isEmpty) return;
    _model.stopTapSync();
    setState(() {
      _rec = TapRecorder(lines.length);
      _recFirstTap = null;
      _following = true;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) => _placeList(0));
  }

  /// The music app's position when it plays the song, otherwise seconds since the first tap.
  double _recordTime(Song song) {
    final live = _model.isNowPlaying(song) ? _model.positionOf(song) : null;
    if (live != null) return live;
    final now = DateTime.now();
    _recFirstTap ??= now;
    return now.difference(_recFirstTap!).inMicroseconds / 1e6;
  }

  void _mark(Song song, List<LyricLine> lines) {
    final rec = _rec;
    if (rec == null) return;
    HapticFeedback.selectionClick();
    final t = _recordTime(song);
    setState(() => rec.mark(t));
    if (!rec.done) {
      _placeList(rec.next);
      return;
    }
    _model.saveTapTimings(id, rec.starts, now: rec.starts.last);
    setState(() => _rec = null);
    _lastIndex = null;
    showMessage(context, tr('싱크를 저장했어요. 어긋나면 듣고 있는 줄을 탭하세요.'));
  }

  void _undoMark() {
    final rec = _rec;
    if (rec == null) return;
    setState(rec.undo);
    if (rec.next == 0) _recFirstTap = null;
    _placeList(rec.next);
  }

  void _cancelRecording() => setState(() => _rec = null);

  Widget _recordButton(AppModel model, Song song, List<LyricLine> lines) {
    final first = _rec!.next == 0;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: SizedBox(
        width: double.infinity,
        height: 64,
        child: FilledButton.icon(
          style: FilledButton.styleFrom(backgroundColor: Colors.white, foregroundColor: const Color(0xFF15171C), shape: const StadiumBorder()),
          onPressed: () => _mark(song, lines),
          icon: const Icon(Icons.touch_app_rounded),
          label: Text(first ? tr('첫 줄 시작') : tr('다음 줄 시작'), style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
        ),
      ),
    );
  }

  void _seekToLine(Song song, List<LyricLine> lines, LyricLine line) {
    final target = max(0.0, line.start! + song.offset);
    HapticFeedback.selectionClick();
    _model.seekSong(song, target);
    _onSeek(song, lines, target);
  }

  // ── Lyrics ──

  void _onCurrentChanged(int? index, List<LyricLine> lines) {
    if (index == _lastIndex) return;
    _lastIndex = index;
    if (index == null) return;
    _session.linesReached.add(index);
    if (_following) WidgetsBinding.instance.addPostFrameCallback((_) => _placeList(index));
    // End of a play-through: store the session and maybe suggest "Conquered" (RQ-13).
    if (index == lines.length - 1) {
      _endSession();
      if (_model.shouldSuggestConquered(id)) WidgetsBinding.instance.addPostFrameCallback((_) => _suggestConquer());
    }
  }

  /// Puts the current line at 42 % of the lyrics viewport, as in the prototype.
  void _placeList(int index, {bool instant = false, double at = 0.42}) {
    if (!mounted) return;
    final ctx = _keys[index]?.currentContext;
    if (ctx == null) return;
    _programmaticScroll = true;
    Scrollable.ensureVisible(
      ctx,
      alignment: at,
      duration: instant || MediaQuery.of(context).disableAnimations ? Duration.zero : const Duration(milliseconds: 380),
      curve: Curves.easeInOutCubic,
    ).whenComplete(() => _programmaticScroll = false);
  }

  void _setFollowing(bool on, {double at = 0.42}) {
    _resume?.cancel();
    if (on == _following) {
      if (on && _lastIndex != null) _placeList(_lastIndex!, at: at);
      return;
    }
    setState(() => _following = on);
    if (on && _lastIndex != null) _placeList(_lastIndex!, at: at);
  }

  /// The toggle shows only for songs that have a reading (발음) to show.
  bool _hasReadings(AppModel model) {
    if (model.translationSkipped(id)) return false;
    final target = model.targetFor(id).code;
    return model.collection.linesFor(id).any((l) => (model.collection.readingText(id, l.index, target) ?? '').isNotEmpty);
  }

  Widget _lyrics(AppModel model, Song song, List<LyricLine> lines, int? current, _Mode mode) {
    return Stack(children: [
      NotificationListener<ScrollNotification>(
        onNotification: (n) {
          if (n is ScrollStartNotification && n.dragDetails != null && !_programmaticScroll) {
            _userScroll = true;
            _setFollowing(false);
          }
          // The user let go (and any fling settled): back to the playing line after a quiet moment.
          if (n is ScrollEndNotification && _userScroll) {
            _userScroll = false;
            if (_following || _rec != null) return false;
            _resume = Timer(resumeAfter, () {
              if (mounted && !_following) _setFollowing(true);
            });
          }
          return false;
        },
        child: ShaderMask(
          // Lyrics fade out at the top and bottom edges.
          shaderCallback: (r) => const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Colors.transparent, Colors.black, Colors.black, Colors.transparent],
            stops: [0, 0.14, 0.78, 1],
          ).createShader(r),
          blendMode: BlendMode.dstIn,
          // Every line is laid out (not a lazy list), so any line, however far away, can be
          // scrolled to: the current line and "현재 줄로 이동" need the line's position.
          child: LayoutBuilder(
            builder: (context, c) => SingleChildScrollView(
              controller: _scroll,
              padding: EdgeInsets.fromLTRB(21, c.maxHeight * 0.3, 13, c.maxHeight * 0.5),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [for (final line in lines) _lyricRow(model, song, lines, line, current, mode)],
              ),
            ),
          ),
        ),
      ),
      if (_hasReadings(model))
        Positioned(top: 0, right: 0, child: _ReadingToggle(on: model.readingOn(id), onChanged: (v) => model.setReading(id, v))),
      if (!_following && current != null)
        Positioned(
          left: 0,
          right: 0,
          bottom: 14,
          child: Center(
            child: Material(
              color: Colors.white,
              shape: const StadiumBorder(),
              child: InkWell(
                customBorder: const StadiumBorder(),
                onTap: () => _setFollowing(true, at: 0.5),
                child: Padding(
                  padding: EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                  child: Text(tr('현재 줄로 이동'), style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: Color(0xFF15171C))),
                ),
              ),
            ),
          ),
        ),
    ]);
  }

  Widget _lyricRow(AppModel model, Song song, List<LyricLine> lines, LyricLine line, int? current, _Mode mode) {
    // In study-only or plain mode every line is readable at full strength; while recording, the
    // line to tap next stands out.
    final rec = _rec;
    final active = rec != null ? line.index == rec.next : mode != _Mode.linkedSynced || line.index == current;
    final target = model.targetFor(id).code;
    final translation = model.translationSkipped(id) ? null : model.collection.translationText(id, line.index, target);
    final reading = model.readingOn(id) && !model.translationSkipped(id) ? model.collection.readingText(id, line.index, target) : null;
    // While the song plays, a tap moves the music to that line; tapping the current line (or a
    // long press) opens the explanation.
    final seekable = mode == _Mode.linkedSynced && line.start != null && (model.isPlayingSong(song) || model.tapSynced(song));
    // With nothing to follow, a tap on a synced line starts tap to sync from it.
    final tapSync = mode == _Mode.studyOnly && line.start != null && song.lyricsType == LyricsType.synced;
    final failed = model.collection.translation(id, line.index, target)?.outcome == Outcome.failed;
    final saved = model.collection.isSaved(id, line.index);

    return Padding(
      key: _keys.putIfAbsent(line.index, GlobalKey.new),
      padding: const EdgeInsets.symmetric(vertical: 16),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Expanded(
          child: Semantics(
            button: true,
            hint: tapSync
                ? tr('듣고 있는 줄이면 탭해서 가사를 맞춰요 · 길게 누르면 세부 설명')
                : seekable
                    ? tr('탭하면 이 줄로 이동해요 · 길게 누르면 세부 설명')
                    : tr('탭하면 세부 설명을 볼 수 있어요'),
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              // While recording, only the big button marks lines.
              onTap: rec != null
                  ? null
                  : () => tapSync
                      ? _tapSyncFrom(song, lines, line)
                      : seekable && line.index != current
                          ? _seekToLine(song, lines, line)
                          : _openLine(line.index, mode),
              onLongPress: rec != null ? null : () => _openLine(line.index, mode),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                // 발음 sits right above the original line, small, like ruby text.
                if (reading != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 2),
                    child: AnimatedDefaultTextStyle(
                      duration: const Duration(milliseconds: 200),
                      style: TextStyle(
                        fontFamily: AppTheme.fontFamilyOverride,
                        fontSize: 12,
                        height: 16 / 12,
                        letterSpacing: -0.12,
                        color: active ? PlayerPalette.subtle : PlayerPalette.placeholder,
                      ),
                      child: Text(reading),
                    ),
                  ),
                AnimatedDefaultTextStyle(
                  duration: const Duration(milliseconds: 200),
                  style: TextStyle(
                    fontFamily: AppTheme.fontFamilyOverride,
                    fontSize: 18,
                    height: 24 / 18,
                    fontWeight: FontWeight.w700,
                    letterSpacing: -0.36,
                    color: active ? PlayerPalette.fg : PlayerPalette.placeholder,
                  ),
                  child: Text(line.text),
                ),
                // The translation is always shown (feedback 11/19 #8).
                // A translation fades and grows in the moment it arrives.
                  AnimatedSize(
                    duration: const Duration(milliseconds: 260),
                    curve: Curves.easeOutCubic,
                    alignment: Alignment.topLeft,
                    child: AnimatedSwitcher(
                      duration: const Duration(milliseconds: 360),
                      switchInCurve: Curves.easeOutCubic,
                      transitionBuilder: (c, a) => FadeTransition(
                        opacity: a,
                        child: SlideTransition(position: Tween(begin: const Offset(0, 0.35), end: Offset.zero).animate(a), child: c),
                      ),
                      child: translation != null
                          ? Padding(
                              key: const ValueKey('t'),
                              padding: const EdgeInsets.only(top: 4),
                              child: AnimatedDefaultTextStyle(
                                duration: const Duration(milliseconds: 200),
                                style: TextStyle(
                                    fontFamily: AppTheme.fontFamilyOverride,
                                    fontSize: 14,
                                    height: 18 / 14,
                                    letterSpacing: -0.21,
                                    color: active ? PlayerPalette.subtle : PlayerPalette.placeholder),
                                child: Text(translation),
                              ),
                            )
                          : failed
                              ? Padding(
                                  key: const ValueKey('f'),
                                  padding: const EdgeInsets.only(top: 4),
                                  child: GestureDetector(
                                    onTap: () => model.startTranslation(id),
                                    child: Text(tr('번역 실패 — 다시 시도'),
                                        style: const TextStyle(fontSize: 12, color: PlayerPalette.placeholder, decoration: TextDecoration.underline, decorationColor: PlayerPalette.placeholder)),
                                  ),
                                )
                              : model.isTranslating(id)
                                  ? Padding(
                                      key: const ValueKey('w'),
                                      padding: const EdgeInsets.only(top: 4),
                                      child: Text(tr('번역 중…'), style: const TextStyle(fontSize: 12, color: PlayerPalette.placeholder)),
                                    )
                                  : const SizedBox(key: ValueKey('n')),
                    ),
                  ),
              ]),
            ),
          ),
        ),
        const SizedBox(width: 4),
        SizedBox(
          width: 36,
          height: 36,
          child: IconButton(
            padding: EdgeInsets.zero,
            tooltip: saved ? tr('저장한 문장에서 빼기') : tr('문장 저장'),
            onPressed: () {
              HapticFeedback.lightImpact();
              model.toggleSaved(id, line.index);
            },
            icon: AnimatedSwitcher(
              duration: const Duration(milliseconds: 180),
              transitionBuilder: (c, a) => ScaleTransition(scale: a, child: c),
              child: Icon(saved ? Icons.star_rounded : Icons.star_outline_rounded,
                  key: ValueKey(saved), size: 22, color: saved ? PlayerPalette.brand : PlayerPalette.placeholder),
            ),
          ),
        ),
      ]),
    );
  }

  Future<void> _openLine(int index, _Mode mode) async {
    _session.explanationsOpened.add(index);
    final wasFollowing = _following;
    _setFollowing(false);
    _placeList(index, at: 0.18);
    final replay = await showLineDetail(context, songID: id, index: index, canReplay: _model.collection.line(id, index)?.start != null);
    if (!mounted) return;
    if (replay == true) {
      _replayLine(index);
    } else if (wasFollowing) {
      _setFollowing(true);
    }
  }

  // ── Transport (RQ-4) ──

  /// "이 줄 다시 듣기": jump to the line and play (starts the demo link in study-only mode).
  void _replayLine(int index) {
    final song = _model.collection.song(id);
    final line = _model.collection.line(id, index);
    if (song == null || line?.start == null) return;
    _setFollowing(true);
    _seekToLine(song, _model.collection.linesFor(id), line!);
    if (_model.isNowPlaying(song) && !_model.isPlayingSong(song)) _model.togglePlaySong(song);
  }

  // ── Song settings (Notion 11/19): edit, cover, retranslate, report, sync, quiz; conquer (RQ-13) ──

  Future<void> _menu(AppModel model, Song song, List<LyricLine> lines) async {
    final action = await showActionSheet<String>(
      context,
      title: tr('엔진: {0}', [EngineFactory.label(model.settings.engine)]),
      actions: [
        // Feedback 11/19 #5–7: seven items; conquering follows the quiz, wrong lyrics are edited.
        SheetAction(tr('노래·가사 수정'), 'edit', icon: Icons.edit_outlined),
        SheetAction(tr('앨범 커버 수정'), 'cover', icon: Icons.album_outlined),
        SheetAction(tr('현재 엔진으로 다시 번역'), 'retranslate', icon: Icons.translate),
        SheetAction(tr('싱크 맞추기'), 'timing', icon: Icons.av_timer),
        SheetAction(tr('이 노래 퀴즈 풀기'), 'quiz', icon: Icons.quiz_outlined, enabled: lines.isNotEmpty),
        SheetAction(tr('AI 번역 신고하기'), 'report', icon: Icons.flag_outlined),
        // Figma 248:1806: "노래 삭제" in red at the end of the player menu.
        SheetAction(tr('노래 삭제'), 'delete', icon: Icons.delete_outline, destructive: true),
      ],
    );
    if (!mounted) return;
    switch (action) {
      case 'edit':
        await showEditSong(context, song);
      case 'cover':
        await showCoverPicker(context, song);
      case 'report':
        await showReportTranslation(context, id);
      case 'timing':
        await _timing(model, song, lines);
      case 'quiz':
        openSongQuiz(context, song);
      case 'delete':
        if (await askDelete(context, song) != null) model.pop();
      case 'retranslate':
        model.retranslate(id);
    }
  }

  /// Timing: shift the lyrics by half seconds (the sheet stays open for repeated steps), reset,
  /// or tap along to make a sync (RQ-10).
  Future<void> _timing(AppModel model, Song song, List<LyricLine> lines) async {
    while (mounted) {
      final s = model.collection.song(id) ?? song;
      final action = await showActionSheet<String>(
        context,
        title: tr('싱크 맞추기'),
        message: tr('타이밍 조절 (현재 {0}{1}초)', [s.offset >= 0 ? '+' : '', s.offset.toStringAsFixed(1)]),
        actions: [
          SheetAction(tr('가사 0.5초 빠르게'), 'faster', icon: Icons.remove),
          SheetAction(tr('가사 0.5초 느리게'), 'slower', icon: Icons.add),
          if (s.offset != 0) SheetAction(tr('타이밍 초기화'), 'reset', icon: Icons.restart_alt),
          SheetAction(tr('탭으로 싱크 만들기'), 'record', icon: Icons.touch_app_outlined),
        ],
      );
      switch (action) {
        case 'faster':
          model.setOffset(id, s.offset - SyncEngine.offsetStep);
        case 'slower':
          model.setOffset(id, s.offset + SyncEngine.offsetStep);
        case 'reset':
          model.setOffset(id, 0);
          return;
        case 'record':
          _startRecording(s, lines);
          return;
        default:
          return;
      }
    }
  }

  // ── Mastery (RQ-13) — signature motion #3: the LP turns gold ──

  void _endSession() {
    _recordLater(_session);
    _session = ListenSession(songID: id);
  }

  /// Sessions end during build or dispose, when the model must not notify listeners;
  /// the write happens right after the current frame work.
  void _recordLater(ListenSession s) {
    final model = _model;
    scheduleMicrotask(() => model.recordSession(s));
  }

  Future<void> _suggestConquer() async {
    if (!mounted) return;
    final ok = await confirmDialog(context,
        title: tr('이 노래를 정복한 것 같아요!'), message: tr('세 번 넘게 끝까지 들으며 공부했어요. 골드 LP로 바꿀까요?'), confirm: tr('정복 완료'), cancel: tr('아직이에요'));
    if (ok) _conquer();
  }

  void _conquer() {
    _model.setConquered(id, true);
    Haptics.success();
    if (MediaQuery.of(context).disableAnimations) return;
    setState(() => _goldBurst = true);
    Future.delayed(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _goldBurst = false);
    });
  }

  Widget _goldOverlay() {
    const gold = Color(0xFFE3B341);
    return IgnorePointer(
      child: TweenAnimationBuilder<double>(
        tween: Tween(begin: 0.6, end: 1),
        duration: const Duration(milliseconds: 400),
        curve: Curves.easeOutBack,
        builder: (_, s, _) => Container(
          color: Colors.black54,
          alignment: Alignment.center,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Transform.scale(
              scale: s,
              child: Container(
                width: 220,
                height: 220,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: gold, width: 4),
                  boxShadow: [BoxShadow(color: gold.withValues(alpha: 0.6), blurRadius: 30)],
                ),
                child: const VinylRecord(labelColor: gold, grooves: 4, filled: true),
              ),
            ),
            const SizedBox(height: 40),
            Text(tr('골드 LP 획득!'), style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold, color: gold)),
          ]),
        ),
      ),
    );
  }
}

/// Soft lights that glide slowly across the dark player. No blur filter and no bounce: each light
/// follows its own long closed path (periods of 80, 120 and 240 s share one 240 s loop), so the
/// background moves continuously, never jumps, and costs only three gradient fills per frame.
class _Backdrop extends StatelessWidget {
  final Animation<double> animation;
  const _Backdrop({required this.animation});

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: Stack(fit: StackFit.expand, children: [
        CustomPaint(painter: _LightsPainter(animation)),
        const DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Color(0x1F0A0C10), Color(0x6B0A0C10)]),
          ),
        ),
      ]),
    );
  }
}

class _LightsPainter extends CustomPainter {
  final Animation<double> t;
  _LightsPainter(this.t) : super(repaint: t);

  static const _tau = 2 * pi;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = PlayerPalette.background);
    final w = size.width, h = size.height, v = t.value;
    void light(double fx, double fy, double radius, Color c) {
      final center = Offset(fx * w, fy * h);
      final r = radius * w;
      final shader = RadialGradient(colors: [c, c.withValues(alpha: c.a * 0.45), c.withValues(alpha: 0)], stops: const [0, 0.5, 1]).createShader(Rect.fromCircle(center: center, radius: r));
      canvas.drawCircle(center, r, Paint()..shader = shader);
    }

    light(0.5 + 0.38 * sin(_tau * 3 * v), 0.30 + 0.22 * cos(_tau * 2 * v + 1.0), 0.95, const Color(0x2EFFFFFF));
    light(0.5 + 0.42 * cos(_tau * 2 * v + 2.0), 0.66 + 0.24 * sin(_tau * 3 * v + 0.5), 1.0, const Color(0x2A8A8F99));
    light(0.5 + 0.30 * sin(_tau * v + 4.0), 0.50 + 0.34 * cos(_tau * 2 * v + 3.0), 0.8, PlayerPalette.brand.withValues(alpha: 0.10));
  }

  @override
  bool shouldRepaint(_LightsPainter old) => old.t != t;
}

/// Seek bar from the prototype: saved lines are mint segments with star pins; while scrubbing
/// the track thickens and the playhead snaps onto saved lines.

/// 발음 on/off, floating at the top right of the lyrics (feedback 11/19 #8): ON shows the reading,
/// the original and the translation; OFF the original and the translation. Kept per song.
/// Figma "06 플레이어 · 가사 v2" › 독음 토글: a label and a small black/white switch. The label
/// names what a tap does: "발음 보기" while hidden, "발음 가리기" while shown.
class _ReadingToggle extends StatelessWidget {
  final bool on;
  final ValueChanged<bool> onChanged;
  const _ReadingToggle({required this.on, required this.onChanged});

  static const _white = Color(0xFFF3F4F6);
  static const _offTrack = Color(0xFF2B2E35);
  static const _offStroke = Color(0xFF393D46);

  @override
  Widget build(BuildContext context) {
    final label = on ? tr('발음 가리기') : tr('발음 보기');
    final duration = MediaQuery.of(context).disableAnimations ? Duration.zero : const Duration(milliseconds: 180);
    return Semantics(
      button: true,
      label: label,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () {
          HapticFeedback.selectionClick();
          onChanged(!on);
        },
        child: Padding(
          // Figma: 20 px from the edge, 4 px above and below; the padding also widens the tap area.
          padding: const EdgeInsets.fromLTRB(20, 4, 20, 4),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Text(label, style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w700, letterSpacing: -0.24, color: _white)),
            const SizedBox(width: 8),
            AnimatedContainer(
              duration: duration,
              curve: Curves.easeOut,
              width: 28,
              height: 16,
              // The 1 px border plus 1 px padding keeps the 12 px knob 2 px from the edge, as in Figma.
              padding: const EdgeInsets.all(1),
              decoration: BoxDecoration(
                color: on ? _white : _offTrack,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: on ? _white : _offStroke, width: 1),
              ),
              child: AnimatedAlign(
                duration: duration,
                curve: Curves.easeOut,
                alignment: on ? Alignment.centerRight : Alignment.centerLeft,
                child: Container(width: 12, height: 12, decoration: const BoxDecoration(shape: BoxShape.circle, color: Colors.black)),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}
