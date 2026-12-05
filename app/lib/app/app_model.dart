import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/collection.dart';
import '../core/llm.dart';
import '../core/lyrics.dart';
import '../core/models.dart';
import '../core/music_service.dart';
import '../core/playback.dart';
import '../core/quiz.dart';
import '../core/recommend.dart';
import '../core/song_search.dart';
import 'account.dart';
import 'apple_music_token.dart';
import 'google_auth.dart';
import 'i18n.dart';
import 'platform_services.dart';
import 'spotify_library.dart';
import 'web_artwork.dart';
import 'theme.dart';

/// Navigation inside the Library tab (SSRD 4.1.2: the add flow is linear,
/// Search → Add → Translating → Saved; the player is reached from an LP card).
sealed class Route {
  const Route();
}

class SearchRoute extends Route {
  final String prefill;

  /// The exact track when known (recommendations, now playing): fills in the title and artist
  /// for the web lyrics search and the add screen.
  final TrackKey? hint;
  const SearchRoute([this.prefill = '', this.hint]);
}

class AddRoute extends Route {
  final AddSongDraft draft;
  const AddRoute(this.draft);
}

/// Cover choice for a song being added (Figma 커버 이미지 선택, GitHub cover-select-prototype).
class CoverSelectRoute extends Route {
  final AddSongDraft draft;
  const CoverSelectRoute(this.draft);
}

class TranslatingRoute extends Route {
  final String songID;
  const TranslatingRoute(this.songID);
}

class SavedRoute extends Route {
  final String songID;
  const SavedRoute(this.songID);
}

class PlayerRoute extends Route {
  final String songID;

  /// Opens the timing (sync) menu right away (song menu → "싱크 맞추기").
  final bool openTiming;

  /// Opened by tapping the album on the home: the song starts too (see [AppModel.startFromHome]).
  final bool play;
  const PlayerRoute(this.songID, {this.openTiming = false, this.play = false});
}

/// Tracks of a Spotify playlist, saved album or the liked songs.
class SpotifyListRoute extends Route {
  final SpotifyList list;
  const SpotifyListRoute(this.list);
}

/// Pre-filled data for FG-03.
class AddSongDraft {
  String title = '';
  String artist = '';
  String? album;
  double? duration;
  String lyrics = '';
  String sourceProvider = 'manual';
  String? curatedShelfID;

  /// Album art from Spotify, downloaded by the add screen as the cover.
  String? coverURL;

  /// The lyrics page found by the song search (LRCLIB). "가사 검색" opens it while the title and
  /// artist are still the ones it was found for; otherwise it searches the web.
  Uri? lyricsPage;
  String _pageTitle = '', _pageArtist = '';

  /// The LRCLIB page has time-tagged lyrics; false: plain lyrics only (the guide says so).
  bool lyricsSynced = true;

  void setLyricsPage(Uri? page, {bool synced = true}) {
    lyricsPage = page;
    lyricsSynced = synced;
    _pageTitle = title.trim();
    _pageArtist = artist.trim();
  }

  Uri? lyricsPageFor(String title, String artist) =>
      title.trim() == _pageTitle && artist.trim() == _pageArtist ? lyricsPage : null;

  /// The Spotify track this song came from, so playback links to it exactly.
  String? spotifyTrackID;

  /// Translation language chosen on the add screen; null follows the app setting.
  String? targetLanguage;

  AddSongDraft();

  /// A known track (recommendation, now playing): title and artist go in their own fields.
  AddSongDraft.forTrack(TrackKey k) {
    title = k.title.trim();
    artist = TrackNormalizer.primaryArtist(k.artist);
    album = k.album;
    duration = k.duration;
  }

  AddSongDraft.fromCandidate(LyricsCandidate c, {String? shelfID}) {
    title = c.trackName;
    artist = TrackNormalizer.primaryArtist(c.artistName);
    album = c.albumName;
    duration = c.duration;
    lyrics = c.bestLyricsText ?? '';
    sourceProvider = c.id < 0 ? 'demo' : 'manual';
    curatedShelfID = shelfID;
  }
}

/// User preferences (FG-09). Stored in SharedPreferences; secrets live in the SecureStore.
class AppSettings {
  bool hasOnboarded = false;
  EngineKind engine = EngineKind.onDevice;
  String targetLanguage = Language.korean.code;

  /// App interface language: ko, en, zh or ja.
  String uiLanguage = Language.korean.code;
  bool showTranslation = true;

  /// 발음 above each original line, when the translation has one.
  bool showReading = false;

  /// The player's repeat button: at the end of the song it starts over instead of stopping.
  bool repeatSong = false;


  /// Which set of defaults these settings were saved with; see [defaultsNow].
  int defaults = defaultsNow;

  /// 1 (0.18.5): 발음 off and the stack home are the new defaults, also for people updating.
  static const defaultsNow = 1;
  Set<SourceID> connectedSources = {};

  /// The signed-in account, Google or Apple (profile only; null when signed out).
  AccountInfo? account;

  // Engine settings that are not secrets (keys live in the SecureStore).
  String vinyloURL = VinyloServerEngine.defaultURL;
  String vinyloModel = '';
  String gatewayURL = '';
  String gatewayModel = '';
  String claudeModel = ClaudeEngine.defaultModel;

  // Look (My page → 테마). Figma dark grey by default.
  ThemeBase themeBase = ThemeBase.light;
  AccentColor accent = AccentColor.mint;
  LibraryLayout libraryLayout = LibraryLayout.stack;

  /// Stack design trial (My page → 스택 디자인): where the front song's names go, and where its
  /// featured lyric line goes (or none).
  StackInfo stackInfo = StackInfo.bottomRight;
  StackLyric stackLyric = StackLyric.none;

  /// Stack trial: the settled front album slides out to the right.
  bool stackLift = true;

  /// The music app the user mostly listens with ([MusicService.id]); null until chosen.
  String? musicService;

  EngineConfig get engineConfig => EngineConfig(
      vinyloURL: vinyloURL, vinyloModel: vinyloModel, gatewayURL: gatewayURL, gatewayModel: gatewayModel, claudeModel: claudeModel);

  static const key = 'app.settings.v1';

  Language get target => Language.named(targetLanguage);

  Map<String, dynamic> toJson() => {
        'hasOnboarded': hasOnboarded,
        'engine': engine.name,
        'targetLanguage': targetLanguage,
        'uiLanguage': uiLanguage,
        'showTranslation': showTranslation,
        'showReading': showReading,
        'repeatSong': repeatSong,
        'defaults': defaults,
        'connectedSources': connectedSources.map((s) => s.name).toList(),
        'account': account?.toJson(),
        'vinyloURL': vinyloURL,
        'vinyloModel': vinyloModel,
        'gatewayURL': gatewayURL,
        'gatewayModel': gatewayModel,
        'claudeModel': claudeModel,
        'themeBase': themeBase.name,
        'accent': accent.name,
        'libraryLayout': libraryLayout.name,
        'stackInfo': stackInfo.name,
        'stackLyric': stackLyric.name,
        'stackLift': stackLift,
        'musicService': musicService,
      };

  static AppSettings fromJson(Map j) {
    final s = AppSettings();
    s.hasOnboarded = j['hasOnboarded'] == true;
    // Before 0.18.2 the server engine and its settings were spelled 'vynilo'.
    final engine = j['engine'] == 'vynilo' ? EngineKind.vinylo.name : j['engine'];
    s.engine = EngineKind.values.firstWhere((e) => e.name == engine, orElse: () => EngineKind.onDevice);
    if (!s.engine.isOffered) s.engine = EngineKind.gemini;
    s.targetLanguage = j['targetLanguage'] as String? ?? Language.korean.code;
    s.uiLanguage = j['uiLanguage'] as String? ?? Language.korean.code;
    s.showTranslation = j['showTranslation'] != false;
    s.showReading = j['showReading'] == true;
    s.repeatSong = j['repeatSong'] == true;
    // Nothing saved yet (a new install) has nothing to migrate.
    s.defaults = (j['defaults'] as num?)?.toInt() ?? (j.isEmpty ? defaultsNow : 0);
    s.connectedSources = ((j['connectedSources'] as List?) ?? const [])
        .map((n) => SourceID.values.where((s) => s.name == n).firstOrNull)
        .whereType<SourceID>()
        .toSet();
    // 0.14 kept a Google account under 'googleAccount'.
    s.account = AccountInfo.fromJson(j['account'] ?? j['googleAccount']);
    s.vinyloURL = (j['vinyloURL'] ?? j['vyniloURL']) as String? ?? VinyloServerEngine.defaultURL;
    s.vinyloModel = (j['vinyloModel'] ?? j['vyniloModel']) as String? ?? '';
    s.gatewayURL = j['gatewayURL'] as String? ?? '';
    s.gatewayModel = j['gatewayModel'] as String? ?? '';
    s.claudeModel = j['claudeModel'] as String? ?? ClaudeEngine.defaultModel;
    s.themeBase = ThemeBase.values.firstWhere((e) => e.name == j['themeBase'], orElse: () => ThemeBase.light);
    s.accent = AccentColor.values.firstWhere((e) => e.name == j['accent'], orElse: () => AccentColor.mint);
    s.libraryLayout = LibraryLayout.values.firstWhere((e) => e.name == j['libraryLayout'], orElse: () => LibraryLayout.stack);
    s.stackInfo = StackInfo.values.firstWhere((e) => e.name == j['stackInfo'], orElse: () => StackInfo.bottomRight);
    s.stackLyric = StackLyric.values.firstWhere((e) => e.name == j['stackLyric'], orElse: () => StackLyric.none);
    s.stackLift = j['stackLift'] as bool? ?? true;
    s.musicService = MusicService.byId(j['musicService'] as String?)?.id;
    return s;
  }
}

/// How the home shows the collection, in the order of the folding button next to "노래 추가".
/// The stack is the default.
enum LibraryLayout { stack, carousel, grid, list }

/// Stack trial: the front song's names at the bottom right or the top left.
enum StackInfo { bottomRight, topLeft }

/// Stack trial: the front song's featured lyric line, one long line, at the bottom right, across
/// the middle at the bottom, or none.
enum StackLyric { none, bottomRight, center }

/// Bottom tabs (Notion "홈화면 하단 바"): library, quiz, saved phrases, my page.
enum AppTab { library, quiz, phrases, my }

class AppBanner {
  final String message;
  final String? actionTitle;

  /// What the action button does; without it the button opens settings.
  final VoidCallback? onAction;
  AppBanner(this.message, {this.actionTitle, this.onAction});
}

/// App-wide state. Views read from it; all business rules live in lib/core (PR-5).
class AppModel extends ChangeNotifier {
  // ── State ──
  CollectionSnapshot collection;
  AppSettings settings;
  List<Route> libraryPath = [];
  AppTab selectedTab = AppTab.library;
  final Map<String, TranslationProgress> progress = {};
  PlaybackSnapshot? nowPlaying;
  SourceID? activeSourceID;
  AppBanner? banner;
  final List<CuratedShelf> shelves;

  // ── Dependencies ──
  final CollectionRepository repository;
  final SecureStore secureStore;
  final LyricsProvider lyricsProvider;
  final SharedPreferences prefs;
  final Directory baseDir;
  final mastery = const MasteryRules();
  final Map<String, CancelToken> _jobs = {};
  StreamSubscription<PlaybackSnapshot>? _sourceSub;
  StreamSubscription<Uri>? _linkSub;
  /// The source the screens follow and control: whichever reported playing most recently.
  NowPlayingSource? source;

  /// Spotify's App Remote (or a test source), attached explicitly.
  NowPlayingSource? _primary;

  /// Any music app, through Android's media sessions (needs notification access).
  MusicAppSource? _musicApp;
  late final SpotifyAuth spotifyAuth = SpotifyAuth(secureStore);
  late final SpotifyLibrary spotifyLibrary = SpotifyLibrary(spotifyAuth);
  late final WebArtwork webArtwork = WebArtwork(appleMusicToken: _appleMusicToken.get, storefront: () => _storefront);

  /// Song names for "노래 추가"; tests replace it.
  /// Song search for "노래 추가": LRCLIB with Apple Music's catalog (Korean storefront for Korea or
  /// the app in Korean), iTunes when Apple Music can't be reached.
  late SongSearch songSearch = SongSearch(appleMusicToken: _appleMusicToken.get, storefront: () => _storefront);
  final _appleMusicToken = AppleMusicDeveloperToken();
  String get _storefront {
    final c = _deviceCountry;
    if (c == 'KR' || settings.uiLanguage == 'ko') return 'kr';
    return c?.toLowerCase() ?? 'us';
  }

  AppModel._({
    required this.repository,
    required this.secureStore,
    required this.lyricsProvider,
    required this.prefs,
    required this.settings,
    required this.collection,
    required this.shelves,
    required this.baseDir,
  }) {
    _resumeUnfinishedJobs();
  }

  /// Starts listening for OAuth redirects (Spotify). Not called in widget tests.
  void listenForLinks() {
    _linkSub ??= Links.stream.listen((uri) async {
      try {
        if (openLink(uri)) return;
        if (await spotifyAuth.finishLogin(uri)) {
          updateSettings((st) => st
            ..connectedSources.add(SourceID.spotify)
            ..hasOnboarded = true);
          await attachSpotify(retryRemote: true);
          showBanner(AppBanner(tr('Spotify에 연결됐어요. 플레이리스트와 앨범을 불러올 수 있어요.')));
          fillCovers();
        }
      } catch (e) {
        showBanner(AppBanner('$e'));
      }
    });
  }

  /// In-memory model for widget tests and screenshots.
  @visibleForTesting
  factory AppModel.test({required CollectionSnapshot collection, required AppSettings settings, required SharedPreferences prefs, required Directory baseDir, List<CuratedShelf> shelves = const []}) {
    ModelManager.baseDir = baseDir;
    CoverStore.dir = Directory('${baseDir.path}/Covers');
    return AppModel._(
      repository: InMemoryRepository(collection),
      secureStore: SecureStore(),
      lyricsProvider: StaticLyricsProvider(DemoContent.candidates),
      prefs: prefs,
      settings: settings,
      collection: collection,
      shelves: shelves,
      baseDir: baseDir,
    );
  }

  static Future<AppModel> create() async {
    final support = await getApplicationSupportDirectory();
    final base = Directory('${support.path}/LyricsTranslator');
    ModelManager.baseDir = base;
    ModelManager.removeLegacy();
    CoverStore.dir = Directory('${base.path}/Covers');
    final repo = JSONFileRepository(File('${base.path}/collection.json'));
    final prefs = await SharedPreferences.getInstance();
    AppSettings settings;
    try {
      settings = AppSettings.fromJson(jsonDecode(prefs.getString(AppSettings.key) ?? '{}') as Map);
    } catch (_) {
      settings = AppSettings();
    }
    final secure = SecureStore();
    await secure.load();
    CollectionSnapshot snap;
    try {
      snap = repo.load();
    } catch (_) {
      snap = CollectionSnapshot();
    }
    final shelves = CuratedShelf.parseFile(await rootBundle.loadString('assets/curated_shelves.json'));
    // People updating from a version without onboarding already use the app: skip it for them.
    if (!settings.hasOnboarded && snap.songs.isNotEmpty) settings.hasOnboarded = true;
    return AppModel._(
      repository: repo,
      secureStore: secure,
      // No lyrics server: users find lyrics with a web search (".lrc") and paste them.
      // The bundled demo song is left out of the shipped app.
      lyricsProvider: const StaticLyricsProvider([]),
      prefs: prefs,
      settings: settings,
      collection: snap,
      shelves: shelves,
      baseDir: base,
    )
      .._applyNewDefaults()
      ..listenForLinks()
      ..refreshSourceConnection()
      ..fillCovers()
      ..resumeServerSync();
  }

  /// Moves settings saved by an older version to the current defaults, once.
  void _applyNewDefaults() {
    if (settings.defaults >= AppSettings.defaultsNow) return;
    for (final song in [...collection.songs]) {
      if (song.showReading != null) _mutate((s) => s.updateSong(song.id, (x) => x.showReading = false));
    }
    flushSave();
    updateSettings((s) => s
      ..showReading = false
      ..libraryLayout = LibraryLayout.stack
      ..defaults = AppSettings.defaultsNow);
  }

  @visibleForTesting
  void debugApplyNewDefaults() => _applyNewDefaults();

  // ── Persistence ──

  Timer? _saveTimer;
  DateTime? _dirtySince;

  /// Applies a change, then saves shortly after. Translation commits arrive line by line, and
  /// re-encoding the whole collection for each one stalled the UI, so writes are batched: at most
  /// 0.4 s after the last change and never more than 1.5 s after the first unsaved one. Pending
  /// changes are flushed when the app goes to the background.
  void _mutate(void Function(CollectionSnapshot) change) {
    change(collection);
    collection.touch();
    _dirtySince ??= DateTime.now();
    _saveTimer?.cancel();
    final waited = DateTime.now().difference(_dirtySince!);
    _saveTimer = Timer(waited >= const Duration(milliseconds: 1500) ? Duration.zero : const Duration(milliseconds: 400), flushSave);
    notifyListeners();
  }

  /// Writes pending changes now.
  void flushSave() {
    _saveTimer?.cancel();
    _saveTimer = null;
    if (_dirtySince == null) return;
    _dirtySince = null;
    try {
      repository.save(collection);
    } catch (_) {
      banner = AppBanner(tr('저장하지 못했어요: 저장 공간을 확인해 주세요.'));
      notifyListeners();
    }
  }

  void updateSettings(void Function(AppSettings) change) {
    change(settings);
    prefs.setString(AppSettings.key, jsonEncode(settings.toJson()));
    notifyListeners();
  }

  // ── Navigation ──

  void push(Route r) {
    libraryPath = [...libraryPath, r];
    notifyListeners();
  }

  /// "+ 노래 추가": the song search, with the track's names searched when it is known
  /// (recommendation, now playing). A song already in the collection opens its LP. [replace]
  /// starts a new path.
  void openAdd([TrackKey? track, bool replace = false]) {
    final existing = track == null ? null : collection.existingSong(track);
    final Route r = existing != null
        ? PlayerRoute(existing.id)
        : track == null
            ? const SearchRoute()
            : SearchRoute('${TrackNormalizer.cleanTitle(track.title)} ${TrackNormalizer.primaryArtist(track.artist)}'.trim(), track);
    replace ? setPath([r]) : push(r);
  }

  void setPath(List<Route> path) {
    libraryPath = path;
    notifyListeners();
  }

  void pop() {
    if (libraryPath.isEmpty) return;
    libraryPath = libraryPath.sublist(0, libraryPath.length - 1);
    notifyListeners();
  }

  void selectTab(AppTab t) {
    selectedTab = t;
    notifyListeners();
  }

  void showBanner(AppBanner? b) {
    banner = b;
    notifyListeners();
  }

  /// Screen links `vinylo://open/<screen>`: `library`, `search` (optional `?q=`), `add`, `quiz`,
  /// `saved` and `my`. Used by Play's pre-launch report and for sharing. Returns false for other
  /// links (such as the Spotify login redirect).
  bool openLink(Uri uri) {
    if (uri.scheme != 'vinylo' || uri.host != 'open') return false;
    banner = null;
    final screen = uri.pathSegments.isEmpty ? 'library' : uri.pathSegments.first;
    switch (screen) {
      case 'search':
        selectedTab = AppTab.library;
        final q = uri.queryParameters['q'] ?? '';
        libraryPath = [SearchRoute(q)];
      case 'add':
        selectedTab = AppTab.library;
        libraryPath = [AddRoute(AddSongDraft())];
      case 'quiz':
        selectedTab = AppTab.quiz;
      case 'saved':
        selectedTab = AppTab.phrases;
      case 'my':
        selectedTab = AppTab.my;
      default:
        selectedTab = AppTab.library;
        libraryPath = [];
    }
    notifyListeners();
    return true;
  }

  /// Settings live in the "My page" tab.
  void openSettings() {
    banner = null;
    selectedTab = AppTab.my;
    notifyListeners();
  }

  // ── Engines ──

  Language get target => settings.target;

  /// The language a song is translated into: its own choice from the add screen, else the app's.
  Language targetFor(String songID) {
    final code = collection.song(songID)?.targetLanguage;
    return code == null ? target : Language.named(code);
  }

  AppTheme get theme => AppTheme.of(settings.themeBase, settings.accent);

  String? apiKey(EngineKind kind) {
    final k = SecretKey.apiKeyFor(kind);
    return k == null ? null : secureStore.value(k);
  }

  TranslationEngine currentEngine() => EngineFactory.make(settings.engine, apiKey(settings.engine), settings.engineConfig);

  // ── Add flow (RQ-6, RQ-7) ──

  /// Saves the song and starts pre-translation. Returns the new song id.
  String addSong(AddSongDraft draft, {String? coverSourcePath}) {
    final doc = LRCParser.parse(draft.lyrics);
    final song = Song(
      title: draft.title.trim(),
      artist: draft.artist.trim(),
      album: draft.album,
      duration: draft.duration,
      lyricsType: doc.type,
      sourceProvider: draft.sourceProvider,
      curatedShelfID: draft.curatedShelfID,
      targetLanguage: draft.targetLanguage,
      // A new song starts from the 마이페이지 default; its toggle changes only this song.
      showReading: settings.showReading,
    );
    if (coverSourcePath != null) song.coverPath = CoverStore.save(coverSourcePath, song.id);
    _mutate((s) {
      s.addSong(song, doc);
      // Language identification on the device (RQ-15).
      for (final l in s.lines.where((l) => l.songID == song.id)) {
        l.detectedLanguage = LanguageGuess.detect(l.text);
      }
    });
    startTranslation(song.id);
    if (draft.spotifyTrackID != null) _rememberSpotifyID(song.id, draft.spotifyTrackID!);
    _toServer((api, token) => api.putSong(token, songID: song.id, title: song.title, artist: song.artist, addedAt: song.addedAt));
    if (song.coverPath == null) fillCovers();
    return song.id;
  }

  /// Engine id recorded for songs left untranslated because they are already in the target language.
  static const sameLanguageEngine = 'same-language';

  /// True when the song was not translated because its lyrics are already in the target language.
  /// 발음 for this song: its own toggle, else the default for new songs (마이페이지).
  bool readingOn(String songID) => collection.song(songID)?.showReading ?? settings.showReading;

  void setReading(String songID, bool on) => _mutate((s) => s.updateSong(songID, (song) => song.showReading = on));

  bool translationSkipped(String songID) {
    final first = collection.linesFor(songID).firstOrNull;
    return first != null && collection.translation(songID, first.index, targetFor(songID).code)?.engineID == sameLanguageEngine;
  }

  void startTranslation(String songID, {TranslationEngine? forceEngine, bool skipSameLanguage = true}) {
    if (_jobs.containsKey(songID)) return;
    final engine = forceEngine ?? currentEngine();
    final lines = collection.linesFor(songID);
    final target = targetFor(songID);
    // Lyrics already in the target language are not sent to any engine (no cost, no waiting).
    final untouched = collection.translatedCount(songID, targetFor(songID).code) == 0;
    if (skipSameLanguage && forceEngine == null && untouched && LanguageGuess.songLanguage(lines.map((l) => l.text)) == targetFor(songID).code) {
      _mutate((s) {
        for (final l in lines) {
          s.commit(Copied(l.index), songID: songID, target: targetFor(songID).code, engineID: sameLanguageEngine);
        }
        s.updateSong(songID, (song) => song.status = SongStatus.done);
      });
      showBanner(AppBanner(tr('가사가 이미 {0}(이)라서 해석을 생략했어요.', [target.nativeName])));
      return;
    }
    final done = collection.translations
        .where((t) => t.songID == songID && t.targetLanguage == targetFor(songID).code && t.outcome != Outcome.failed)
        .map((t) => t.index)
        .toSet();
    _mutate((s) => s.updateSong(songID, (song) => song.status = SongStatus.translating));

    final token = CancelToken();
    _jobs[songID] = token;
    final job = TranslationJob(songID: songID, lines: lines, target: target, engine: engine);
    job
        .run(
          alreadyDone: done,
          token: token,
          commit: (r) {
            if (!token.isCancelled) {
              _mutate((s) => s.commit(r, songID: songID, target: targetFor(songID).code, engineID: engine.id));
            }
          },
          progress: (p) {
            if (!token.isCancelled) {
              progress[songID] = p;
              notifyListeners();
            }
          },
        )
        .then((_) => _finishTranslation(songID, token, null), onError: (Object e) => _finishTranslation(songID, token, e));
  }

  void _finishTranslation(String songID, CancelToken token, Object? error) {
    if (_jobs[songID] == token) _jobs.remove(songID);
    // Paused (backgrounded) or deleted: keep "translating" so the job resumes on return.
    if (error is CancelledException || token.isCancelled) {
      notifyListeners();
      return;
    }
    final lines = collection.linesFor(songID).length;
    final ok = collection.translatedCount(songID, targetFor(songID).code);
    _mutate((s) => s.updateSong(
        songID, (song) => song.status = (error == null && ok == lines) ? SongStatus.done : SongStatus.failed));
    if (error is LLMError) {
      final fixable = error.kind == LLMErrorKind.invalidKey || error.kind == LLMErrorKind.missingAPIKey || error.kind == LLMErrorKind.unavailable;
      banner = AppBanner(tr(error.userMessage), actionTitle: fixable ? tr('설정') : null);
      notifyListeners();
    }
  }

  bool isTranslating(String songID) => _jobs.containsKey(songID);

  /// On relaunch only untranslated lines are processed (RQ-7).
  void _resumeUnfinishedJobs() {
    for (final song in [...collection.songs]) {
      if (song.status == SongStatus.translating) startTranslation(song.id);
    }
  }

  /// ONRQ-9: on-device inference pauses when the app leaves the foreground.
  void handleLifecycle(AppLifecycleState state) {
    if (state == AppLifecycleState.paused || state == AppLifecycleState.inactive || state == AppLifecycleState.detached) flushSave();
    if (state == AppLifecycleState.paused && settings.engine == EngineKind.onDevice) {
      for (final t in _jobs.values) {
        t.cancel();
      }
      LocalLlama.cancel();
      _jobs.clear();
      notifyListeners();
    } else if (state == AppLifecycleState.resumed) {
      _resumeUnfinishedJobs();
      refreshSourceConnection();
    }
  }

  // ── Library actions ──

  bool toggleSaved(String songID, int index) {
    var saved = false;
    _mutate((s) => saved = s.toggleSaved(songID, index));
    Haptics.light();
    return saved;
  }

  void setConquered(String songID, bool conquered) {
    final at = conquered ? DateTime.now() : null;
    _mutate((s) => s.updateSong(songID, (song) => song.conqueredAt = at));
    _toServer((api, token) => api.setConquered(token, songID, at));
  }

  /// Song edit (Figma "가사 수정"): title, artist and, when given, new lyrics and translation
  /// language. Changed lines and a new language are translated again; unchanged lines keep theirs.
  void editSong(String songID, {required String title, required String artist, String? lyrics, String? targetLanguage, bool setTarget = false}) {
    final ti = title.trim(), ar = artist.trim();
    if (ti.isEmpty || ar.isEmpty) return;
    final before = collection.song(songID);
    if (before == null) return;
    final lyricsChanged = lyrics != null && lyrics.trim().isNotEmpty && lyrics.trim() != LRCParser.format(collection.linesFor(songID)).trim();
    final targetChanged = setTarget && targetLanguage != before.targetLanguage;
    if (lyricsChanged || targetChanged) _jobs.remove(songID)?.cancel();
    _mutate((s) {
      s.updateSong(songID, (song) {
        song.title = ti;
        song.artist = ar;
        if (targetChanged) song.targetLanguage = targetLanguage;
      });
      if (lyricsChanged) {
        s.replaceLyrics(songID, LRCParser.parse(lyrics));
        for (final l in s.lines.where((l) => l.songID == songID)) {
          l.detectedLanguage = LanguageGuess.detect(l.text);
        }
      }
    });
    if (lyricsChanged || targetChanged) startTranslation(songID);
    final song = collection.song(songID);
    if (song != null) _toServer((api, token) => api.putSong(token, songID: songID, title: ti, artist: ar, addedAt: song.addedAt));
  }

  void setOffset(String songID, double offset) => _mutate((s) => s.updateSong(songID, (song) => song.offset = offset));

  void deleteSong(String songID, {required bool keepPhrases}) {
    _jobs.remove(songID)?.cancel();
    final cover = collection.song(songID)?.coverPath;
    if (cover != null) CoverStore.delete(cover);
    _mutate((s) => s.deleteSong(songID, keepPhrases: keepPhrases));
    quiz.forget(songID);
    _toServer((api, token) => api.deleteSong(token, songID));
  }

  void retranslate(String songID) {
    _jobs.remove(songID)?.cancel();
    _mutate((s) => s.translations.removeWhere((t) => t.songID == songID && t.targetLanguage == targetFor(songID).code));
    startTranslation(songID, skipSameLanguage: false);
  }

  // ── Explanations (RQ-11) ──

  Explanation? cachedExplanation(String songID, int index) =>
      collection.explanation(songID, index, targetFor(songID).code)?.explanation;

  Future<Explanation> explain(String songID, int index, {TranslationEngine? engine}) async {
    if (engine == null) {
      final cached = cachedExplanation(songID, index);
      if (cached != null) return cached;
    }
    final lines = collection.linesFor(songID);
    final line = lines.where((l) => l.index == index).firstOrNull;
    if (line == null) throw LLMError(LLMErrorKind.unavailable, detail: tr('줄을 찾을 수 없어요.'));
    final e = engine ?? currentEngine();
    final explanation = await e.explain(line, Prompts.context(line, lines), targetFor(songID));
    _mutate((s) => s.cacheExplanation(ExplanationRecord(
          songID: songID,
          index: index,
          targetLanguage: targetFor(songID).code,
          engineID: e.id,
          promptVersion: Prompts.version,
          explanation: explanation,
        )));
    return explanation;
  }

  // ── Listen sessions (RQ-13) ──

  void recordSession(ListenSession session) {
    if (session.linesReached.isEmpty && session.explanationsOpened.isEmpty) return;
    _mutate((s) => s.sessions.add(session));
  }

  bool shouldSuggestConquered(String songID) => mastery.shouldSuggest(songID, collection);
  bool canMarkConquered(String songID) => mastery.canMarkConquered(songID, collection);

  // ── Now playing (RQ-2, RQ-3, RQ-4) ──

  /// The collection song matching what the source is playing, if any.
  Song? get nowPlayingSong {
    // A song just started from the app shows at once, before the music app reports it.
    final pending = _seek == null ? null : collection.song(_seek!.songID);
    if (pending != null && _seekValid(pending)) return pending;
    final snap = nowPlaying;
    if (snap == null) return null;
    final byID = collection.songs.where((s) => isNowPlaying(s)).firstOrNull;
    return byID ?? TrackMatcher.match(snap.track, collection.songs);
  }

  /// Music-app track ids (Spotify id, or "package|media id") seen playing a collection song. Music
  /// apps show titles in the display language (レモン / Lemon), so once a track has matched a song
  /// by title, its id keeps matching when the title changes.
  late final Map<String, String> _trackSongs = () {
    try {
      return Map<String, String>.from(jsonDecode(prefs.getString(_trackSongsKey) ?? '{}') as Map);
    } catch (_) {
      return <String, String>{};
    }
  }();
  static const _trackSongsKey = 'track.songs.v1';

  /// [snap] plays [song]: remember its track id, and take the music app's length when ours is off.
  void _linkPlaying(Song song, PlaybackSnapshot snap) {
    final id = snap.trackID;
    if (id != null && _trackSongs[id] != song.id) {
      _trackSongs[id] = song.id;
      prefs.setString(_trackSongsKey, jsonEncode(_trackSongs));
    }
    final d = snap.track.duration;
    if (d != null && d > 0 && (song.duration == null || (song.duration! - d).abs() > TrackMatcher.durationTolerance)) {
      _mutate((c) => c.updateSong(song.id, (x) => x.duration = d));
    }
  }

  void _learnTrackID(PlaybackSnapshot snap) {
    final id = snap.trackID;
    final known = id == null ? null : _trackSongs[id];
    if (id == null || (known != null && collection.song(known) != null)) return;
    final song = TrackMatcher.match(snap.track, collection.songs);
    if (song == null) return;
    _trackSongs[id] = song.id;
    prefs.setString(_trackSongsKey, jsonEncode(_trackSongs));
  }

  /// Whether the music app is playing [song]: the Spotify track the app started for it, or the
  /// same title, artist and length.
  bool isNowPlaying(Song song) {
    final snap = nowPlaying;
    if (snap == null) return false;
    final id = _spotifyIDs[song.id];
    if (id != null && snap.trackID == id) return true;
    final learned = snap.trackID == null ? null : _trackSongs[snap.trackID];
    // A remembered song that was deleted no longer counts.
    if (learned != null && collection.song(learned) != null) return learned == song.id;
    return TrackMatcher.matches(song.trackKey, snap.track) ||
        TrackMatcher.looselyMatches(song.trackKey, snap.track, collection.songs.map((s) => s.trackKey));
  }

  /// The user connected Spotify (optional since 0.11.0): songs then start in the Spotify app.
  bool get spotifyConnected => settings.connectedSources.contains(SourceID.spotify);

  /// Google sign-in is offered only in builds that have the client IDs.
  bool get googleAvailable => GoogleAuth.isConfigured;

  /// Sign in with Apple is offered on iOS.
  bool get appleAvailable => AppleAuth.isSupported;
  AccountInfo? get account => settings.account;

  /// The account server; null keeps the account on this device only.
  AccountApi accountApi = AccountApi();

  /// Revokes the Google grant on account deletion; tests replace it.
  @visibleForTesting
  Future<void> Function() googleDisconnect = GoogleAuth.disconnect;

  /// Throws [GoogleSignInException] on failure; a cancelled sign-in changes nothing.
  Future<void> signInGoogle() => _signIn(GoogleAuth.signIn);

  /// Throws [SignInWithAppleException] on failure; a cancelled sign-in changes nothing.
  Future<void> signInApple() => _signIn(AppleAuth.signIn);

  /// Signs in, registers the user on the account server (when the build has one), then keeps
  /// the profile. A server failure leaves the app signed out and is rethrown.
  Future<void> _signIn(Future<SignInResult?> Function() provider) async {
    final r = await provider();
    if (r != null) await completeSignIn(r);
  }

  /// The part of sign-in after the provider answered; tests call it directly.
  @visibleForTesting
  Future<void> completeSignIn(SignInResult r) async {
    if (accountApi.isConfigured) {
      final token = r.idToken;
      if (token == null) throw const AccountApiException('no ID token');
      final session = await accountApi.register(token, name: r.account.name, country: _deviceCountry, musicApp: settings.musicService);
      await secureStore.set(session.encode(), SecretKey.vinyloSession);
    }
    updateSettings((s) => s.account = r.account);
    if (accountApi.isConfigured) await syncToServer();
  }

  /// Signs out on this device. The account stays on the server.
  Future<void> signOut() async {
    if (settings.account?.provider == 'google') await GoogleAuth.signOut();
    await secureStore.delete(SecretKey.vinyloSession);
    updateSettings((s) => s.account = null);
  }

  // ── The music app the user listens with ──

  MusicService? get musicService => MusicService.byId(settings.musicService);

  /// The choices for this phone's country (KR: YouTube Music, Spotify, Melon, Apple Music + more).
  (List<MusicService>, List<MusicService>) get musicServiceChoices => MusicService.choices(_deviceCountry, language: settings.uiLanguage);

  /// Chooses the music app; kept on the server for a signed-in user (for the team's statistics).
  void setMusicService(MusicService? s) {
    updateSettings((x) => x.musicService = s?.id);
    _toServer((api, token) => api.setMusicApp(token, s?.id));
  }

  /// iOS plays in Vinylo only with Apple Music: chosen, or not chosen and Apple Music connected.
  Future<bool> get _playsInApp async {
    final s = musicService;
    if (s != null && s != MusicService.appleMusic) return false;
    return attachMusicApp();
  }

  /// Home → album → lyrics. The song starts where Vinylo can start it, unless it is already the
  /// one in the music app: Apple Music on iOS at once; on Android the chosen app (or the last one
  /// used) a second after the lyrics are up, since an app that is not running comes to the front.
  /// Returns true when the user has to start it in their music app (iOS, any other app).
  Future<bool> startFromHome(Song song) async {
    if (isNowPlaying(song)) return false;
    if (isIOS) {
      if (!await _playsInApp) return true;
      await playSong(song);
      return false;
    }
    await Future<void>.delayed(const Duration(seconds: 1));
    if (!isNowPlaying(song)) await playSong(song);
    return false;
  }

  /// iOS, any other app: opens [song]'s search in the chosen app. Without a search link (Melon,
  /// Genie, FLO) the name goes on the clipboard and the app opens; the web search is the last way.
  Future<void> openInMusicService(Song song, MusicService s) async {
    final q = searchQuery(song);
    Future<bool> open(Uri? u) async {
      if (u == null) return false;
      try {
        await Links.open(u);
        return true;
      } catch (_) {
        return false;
      }
    }

    if (await open(s.searchLink(q))) return;
    if (s.appLink != null) {
      await Clipboard.setData(ClipboardData(text: q));
      if (await open(s.appLink)) {
        showBanner(AppBanner(tr('곡 이름을 복사했어요. {0}에서 붙여넣어 검색해 주세요.', [tr(s.label)])));
        return;
      }
    }
    if (!await open(s.webSearch(q))) showBanner(AppBanner(tr('음악 앱을 열지 못했어요. 음악 앱에서 직접 검색해 주세요.')));
  }

  // ── Server sync (metadata only: no lyrics, translations or covers) ──

  String? get _deviceCountry {
    final c = PlatformDispatcher.instance.locale.countryCode;
    return c != null && RegExp(r'^[A-Za-z]{2}$').hasMatch(c) ? c.toUpperCase() : null;
  }

  /// The session token while signed in on a build with a server; null otherwise.
  String? get _serverToken {
    if (!accountApi.isConfigured || settings.account == null) return null;
    final s = AccountSession.decode(secureStore.value(SecretKey.vinyloSession));
    return s != null && s.isValid ? s.token : null;
  }

  static const _syncPendingKey = 'server.syncPending.v1';

  /// Sends one change in the background. A failure (offline, server down) is not shown; it
  /// marks a full sync, which runs on the next start.
  void _toServer(Future<void> Function(AccountApi api, String token) send) {
    final token = _serverToken;
    if (token == null) return;
    unawaited(send(accountApi, token).then((_) {}, onError: (Object _) => prefs.setBool(_syncPendingKey, true)));
  }

  /// Uploads every song's metadata, conquered state and best quiz scores. Runs after sign-in and,
  /// when an earlier change did not reach the server, on the next start.
  Future<void> syncToServer() async {
    final token = _serverToken;
    if (token == null) return;
    final scores = quiz.scores;
    try {
      for (final song in [...collection.songs]) {
        await accountApi.putSong(token, songID: song.id, title: song.title, artist: song.artist, addedAt: song.addedAt);
        if (song.conqueredAt != null) await accountApi.setConquered(token, song.id, song.conqueredAt);
        for (final e in (scores[song.id] ?? const <int, int>{}).entries) {
          await accountApi.putQuiz(token, song.id, e.key, score: e.value);
        }
      }
      await prefs.setBool(_syncPendingKey, false);
    } on AccountApiException {
      await prefs.setBool(_syncPendingKey, true);
    }
  }

  /// Runs the full sync left over from an earlier failure.
  void resumeServerSync() {
    if (prefs.getBool(_syncPendingKey) == true) unawaited(syncToServer());
  }

  /// At most this many lines go with a translation report (server: REPORT_LINES).
  static const reportLines = 3;

  /// This install's random id: anonymous reports carry it so the server can limit them per phone.
  String get _installID => prefs.getString(_installKey) ?? () {
        final id = newUUID();
        prefs.setString(_installKey, id);
        return id;
      }();
  static const _installKey = 'install.id.v1';

  String get _platform => isIOS ? 'ios' : 'android';

  Future<void> _report(Map<String, Object?> body) async {
    if (!accountApi.isConfigured) throw const AccountApiException('not configured');
    String? cut(String? s, int n) => s == null || s.trim().isEmpty ? null : (s.trim().length <= n ? s.trim() : s.trim().substring(0, n));
    if (body['comment'] is String) body['comment'] = cut(body['comment'] as String, 500);
    await accountApi.sendReport({...body, 'appVersion': appVersion, 'platform': _platform}..removeWhere((_, v) => v == null),
        token: _serverToken, device: _installID);
  }

  /// Reports an AI translation of [songID], signed in or not. With [lines] (up to [reportLines]),
  /// those lines' original and translation go along, as an exception for reviewing the
  /// translation; without, only the song's names, the reason and the engine. Throws
  /// [AccountApiException] when it cannot be sent.
  Future<void> reportTranslation(String songID, {required ReportReason reason, List<int> lines = const [], String? comment}) async {
    final song = collection.song(songID);
    if (song == null) return;
    final target = targetFor(songID).code;
    final picked = (lines.toSet().toList()..sort()).take(reportLines).toList();
    final first = picked.isEmpty ? null : collection.translation(songID, picked.first, target);
    final engineID = first?.engineID ??
        collection.translations.where((x) => x.songID == songID && x.targetLanguage == target).map((x) => x.engineID).firstOrNull ??
        currentEngine().id;
    final text = {for (final l in collection.linesFor(songID)) l.index: l.text};
    String? cut(String? s) => s == null ? null : (s.length <= 300 ? s : s.substring(0, 300));
    await _report({
      'kind': 'translation',
      'reason': reason.name,
      'title': song.title,
      'artist': song.artist,
      if (picked.isNotEmpty)
        'lines': [
          for (final i in picked) {'index': i, 'original': cut(text[i] ?? ''), 'translation': cut(collection.translation(songID, i, target)?.text)},
        ],
      'comment': comment,
      'engine': engineID.split('@').first.split(':').first,
      'model': engineID,
      'promptVersion': first?.promptVersion ?? Prompts.version,
      'targetLanguage': target,
    });
    for (final i in picked.isEmpty ? [null] : picked) {
      _reported.add('$songID#${i ?? '*'}');
    }
    notifyListeners();
  }

  /// Reports the lyrics [songID] was added with (another song's, time tags off, lines missing):
  /// the song's names and length and where the lyrics came from (the LRCLIB upload), no lyrics.
  Future<void> reportLyrics(String songID, {required LyricsReportReason reason, String? comment}) async {
    final song = collection.song(songID);
    if (song == null) return;
    final lrclib = RegExp(r'^lrclib:(\d+)$').firstMatch(song.sourceProvider)?.group(1);
    await _report({
      'kind': 'lyrics',
      'reason': reason.id,
      'title': song.title,
      'artist': song.artist,
      'duration': song.duration,
      'lrclibId': lrclib == null ? null : int.parse(lrclib),
      'source': lrclib == null ? song.sourceProvider : 'lrclib',
      'comment': comment,
    });
    _reported.add('$songID#lyrics');
    notifyListeners();
  }

  /// My page → 피드백 보내기. [email] only when the user wants an answer.
  Future<void> sendFeedback({required FeedbackKind kind, required String message, String? email}) => _report({
        'kind': 'feedback',
        'category': kind.name,
        'message': message.trim().length <= 2000 ? message.trim() : message.trim().substring(0, 2000),
        'email': email?.trim().isEmpty ?? true ? null : email!.trim(),
      });

  final _reported = <String>{};

  /// True once the song (or line) was reported in this run of the app.
  bool wasReported(String songID, [int? lineIndex]) => _reported.contains('$songID#${lineIndex ?? '*'}');

  /// Deletes the account: the user signs in once more so the server can check who is asking
  /// (and, for Apple, revoke the Apple tokens), then everything on the server is deleted, a Google
  /// account's grant to Vinylo is revoked, and the app signs out.
  /// Returns false when the user cancels. Songs and lyrics on the device are not touched.
  Future<bool> deleteAccount() async {
    final current = settings.account;
    if (current == null) return true;
    if (accountApi.isConfigured) {
      final r = current.isApple ? await AppleAuth.signIn() : await GoogleAuth.signIn();
      if (r == null) return false;
      final token = r.idToken;
      if (token == null) throw const AccountApiException('no ID token');
      await accountApi.delete(token, authorizationCode: r.authorizationCode);
    }
    if (!current.isApple) await googleDisconnect();
    await signOut();
    return true;
  }

  /// Opens the Spotify login (PKCE) or, when already logged in, connects to the Spotify app.
  Future<void> connect(SourceID id) async {
    if (id != SourceID.spotify || !spotifyAuth.isConfigured) return;
    if (!spotifyAuth.hasToken) {
      try {
        await spotifyAuth.startLogin();
      } catch (_) {
        showBanner(AppBanner(tr('브라우저를 열지 못했어요.')));
      }
      return;
    }
    updateSettings((st) => st.connectedSources.add(id));
    await attachSpotify();
    fillCovers();
  }

  /// Logs out of Spotify; any other music app is still followed.
  Future<void> disconnect(SourceID id) async {
    if (id != SourceID.spotify) return;
    await spotifyAuth.logout();
    await SpotifyRemote.disconnect();
    _spotifyLists = null;
    _detachPrimary();
    updateSettings((s) => s.connectedSources.remove(id));
  }

  // ── Playback position shared by the player, its controls and the line popup ──

  _SeekOverride? _seek;

  bool _seekValid(Song song) {
    final o = _seek;
    if (o == null || o.songID != song.id) return false;
    final snap = nowPlaying;
    // The music app has reported back after the seek, or the seek is stale.
    final caughtUp = snap != null && isNowPlaying(song) && snap.reportedAt.isAfter(o.at.add(const Duration(milliseconds: 800)));
    // Spotify can take a few seconds (search, play, its own status lag) to report a new song.
    if (caughtUp || DateTime.now().difference(o.at) > const Duration(seconds: 10)) {
      _seek = null;
      return false;
    }
    return true;
  }

  /// Position of [song] in seconds while the music app plays it, or null. Right after a seek or a
  /// play/pause the requested state is used until the music app reports back (Spotify is polled
  /// every 3 s), so lyrics and the seek bar move at once.
  /// True while another song has just been started and the music app has not caught up yet.
  bool _supersededBy(Song song) {
    final o = _seek;
    if (o == null || o.songID == song.id) return false;
    final pending = collection.song(o.songID);
    return pending != null && _seekValid(pending);
  }

  double? positionOf(Song song) {
    if (_supersededBy(song)) return null;
    if (_seekValid(song)) {
      final o = _seek!;
      return o.position + (o.playing ? DateTime.now().difference(o.at).inMicroseconds / 1e6 : 0);
    }
    if (isNowPlaying(song)) return (SyncEngine()..update(nowPlaying!)).position();
    return tapSynced(song) ? _tapSync!.position() : null;
  }

  bool isPlayingSong(Song song) {
    if (_supersededBy(song)) return false;
    if (_seekValid(song)) return _seek!.playing;
    if (isNowPlaying(song)) return nowPlaying?.isPlaying ?? false;
    return tapSynced(song) && _tapSync!.isPlaying;
  }

  // ── Tap to sync: lyrics on the phone's clock, for music the app can't follow ──

  TapSyncClock? _tapSync;

  /// [song] runs on the tap-to-sync clock. A music app that reports the song takes over.
  bool tapSynced(Song song) => _tapSync?.songID == song.id && !isNowPlaying(song);

  /// The user tapped the line being sung: the lyrics run from [position] (seconds).
  void startTapSync(Song song, double position) {
    _seek = null;
    _tapSync = TapSyncClock(song.id, position);
    notifyListeners();
  }

  void stopTapSync() {
    if (_tapSync == null) return;
    _tapSync = null;
    notifyListeners();
  }

  /// Saves the times tapped for each line; the song then has synced lyrics. Unless a music app
  /// follows the song, the lyrics keep running from [now] (the last tap's time plus the delay).
  void saveTapTimings(String songID, List<double> starts, {double? now}) {
    _mutate((c) => c.setLineStarts(songID, starts));
    final song = collection.song(songID);
    if (song != null && now != null && !isNowPlaying(song)) _tapSync = TapSyncClock(songID, now);
    notifyListeners();
  }

  /// Moves [song] to [position] seconds; starts it (Spotify or practice mode) when it is not playing.
  void seekSong(Song song, double position) {
    final linked = isNowPlaying(song);
    final at = max(0.0, position);
    if (!linked && tapSynced(song)) {
      _tapSync!.seek(at);
      notifyListeners();
      return;
    }
    if (linked && !(source?.capabilities.contains(SourceCapability.seek) ?? true)) {
      showBanner(AppBanner(tr('이 음악 앱은 구간 이동을 지원하지 않아요.')));
      return;
    }
    _seek = _SeekOverride(song.id, at, DateTime.now(), linked ? isPlayingSong(song) : true);
    notifyListeners();
    if (linked) {
      source?.seek(at);
    } else {
      playSong(song, at: at);
    }
  }

  void togglePlaySong(Song song) {
    if (!isNowPlaying(song) && !_seekValid(song) && tapSynced(song)) {
      _tapSync!.setPlaying(!_tapSync!.isPlaying);
      notifyListeners();
      return;
    }
    if (!isNowPlaying(song) && !_seekValid(song)) {
      playSong(song);
      return;
    }
    final playing = isPlayingSong(song);
    _seek = _SeekOverride(song.id, positionOf(song) ?? 0, DateTime.now(), !playing);
    notifyListeners();
    playing ? source?.pause() : source?.play();
  }

  // ── End of the song (feedback 11/22 #8) ──

  /// How long before the end the song is caught, so the music app does not move on to its next track.
  static const endMargin = 1.2;
  DateTime? _endCaught;

  /// Called by the player on screen. Just before [song] ends it goes back to the start: it plays
  /// again with the repeat button on, otherwise it stops there. Needs a music app that reports the
  /// song's length and can seek. Returns whether the end was caught.
  bool catchSongEnd(Song song) {
    final s = source, snap = nowPlaying;
    if (s == null || snap == null || !snap.isPlaying || !isNowPlaying(song) || _supersededBy(song)) return false;
    if (!s.capabilities.contains(SourceCapability.seek)) return false;
    final length = snap.track.duration;
    if (length == null || length < 10) return false;
    final position = (SyncEngine()..update(snap)).position();
    if (position == null || position < length - endMargin) return false;
    // The music app takes a moment to report the new position.
    final now = DateTime.now();
    if (_endCaught != null && now.difference(_endCaught!) < const Duration(seconds: 4)) return false;
    _endCaught = now;
    final repeat = settings.repeatSong;
    _seek = _SeekOverride(song.id, 0, now, repeat);
    notifyListeners();
    unawaited(_restart(s, play: repeat));
    return true;
  }

  Future<void> _restart(NowPlayingSource s, {required bool play}) async {
    try {
      if (!play) await s.pause();
      await s.seek(0);
    } catch (_) {
      // The music app went away.
    }
  }

  late final Map<String, String> _spotifyIDs = () {
    try {
      return Map<String, String>.from(jsonDecode(prefs.getString(_spotifyIDsKey) ?? '{}') as Map);
    } catch (_) {
      return <String, String>{};
    }
  }();
  static const _spotifyIDsKey = 'spotify.trackIDs.v1';

  void _rememberSpotifyID(String songID, String trackID) {
    _spotifyIDs[songID] = trackID;
    prefs.setString(_spotifyIDsKey, jsonEncode(_spotifyIDs));
  }
  /// Spotify track id for a song: remembered, or looked up once with Spotify search.
  Future<String?> _trackIDFor(Song song) async {
    final known = _spotifyIDs[song.id];
    if (known != null || !spotifyAuth.hasToken) return known;
    final hit = await spotifyLibrary.findTrack(song.title, song.artist);
    if (hit == null) return null;
    _rememberSpotifyID(song.id, hit.id);
    // Use Spotify's length so the playing track links to this song's lyrics.
    final d = hit.duration;
    if (d != null && (song.duration == null || (song.duration! - d).abs() > TrackMatcher.durationTolerance)) {
      _mutate((c) => c.updateSong(song.id, (x) => x.duration = d));
    }
    return hit.id;
  }

  /// Plays a song. With Spotify connected it starts in the Spotify app (App Remote SDK); otherwise
  /// the music app being followed is asked to find and play it. The screens switch at once and the
  /// music app confirms a moment later.
  Future<void> playSong(Song song, {double at = 0}) async {
    _seek = _SeekOverride(song.id, at, DateTime.now(), true);
    notifyListeners();
    void fail(String message, {String? action, VoidCallback? onAction}) {
      if (_seek?.songID == song.id) _seek = null;
      _pendingStart = null;
      showBanner(AppBanner(message, actionTitle: action, onAction: onAction));
    }

    try {
      if (spotifyConnected) {
        final player = await attachSpotify();
        if (player != null) {
          final id = await _trackIDFor(song);
          if (id == null) {
            fail(tr('Spotify에서 이 곡을 찾지 못했어요.'));
            return;
          }
          final err = await player.playTrack('spotify:track:$id', position: at);
          if (err != null) fail(err);
          return;
        }
      }
      final app = await attachMusicApp() ? _musicApp : null;
      if (app == null) {
        if (spotifyConnected && !MusicApp.supported) {
          fail(spotifyRemoteIssue ?? tr('Spotify 앱과 연결하지 못했어요 ({0}).', ['—']), action: tr('다시 연결'), onAction: () {
            showBanner(null);
            attachSpotify(retryRemote: true);
          });
        } else if (!MusicApp.supported) {
          // Nothing to follow: the user plays the song in their music app and the lyrics run on
          // tap to sync from [at].
          if (song.lyricsType != LyricsType.synced) {
            fail(tr('음악 앱에서 이 곡을 틀어 주세요. 싱크가 없는 가사는 메뉴에서 탭으로 싱크를 만들 수 있어요.'));
            return;
          }
          startTapSync(song, at);
          showBanner(AppBanner(tr('음악 앱에서 이 곡을 틀어 주세요. 어긋나면 듣고 있는 줄을 탭하세요.')));
        } else {
          fail(tr('음악 앱과 연결되지 않았어요. 연결하면 듣는 곡의 가사가 따라와요.'), action: tr('연결하기'), onAction: () {
            showBanner(null);
            requestMusicAppAccess();
          });
        }
        return;
      }
      // Already the track in the music app: just resume there.
      if (app.last != null && TrackMatcher.matches(song.trackKey, app.last!.track)) {
        source = app;
        activeSourceID = app.id;
        if (at > 0) await app.seek(at);
        await app.play();
        return;
      }
      _pendingStart = _PendingStart(song.id, at, DateTime.now());
      // The app the user chose, and only that one; otherwise the last one used.
      final chosen = musicService?.androidPackage;
      final err = await app.playFromSearch(searchQuery(song), package: chosen ?? _lastMusicPackage, only: chosen != null, opened: () {
        _pendingStart = null;
        Clipboard.setData(ClipboardData(text: searchQuery(song)));
        showBanner(AppBanner(tr('곡 이름을 복사했어요. {0}에서 붙여넣어 검색해 주세요.', [tr(musicService!.label)])));
      });
      if (err != null) fail(err);
    } catch (e) {
      fail('$e');
    }
  }

  /// What a music app is searched for to find [song].
  String searchQuery(Song song) => '${TrackNormalizer.primaryArtist(song.artist)} ${song.title}'.trim();

  /// A song asked to start in another music app; seeks to [at] once the app reports it.
  _PendingStart? _pendingStart;

  String? get _lastMusicPackage => prefs.getString(_musicPackageKey);
  static const _musicPackageKey = 'musicApp.lastPackage.v1';

  /// Tests drive playback with a simulated source.
  @visibleForTesting
  void debugAttach(NowPlayingSource s) => _attach(s);

  /// Tests: a report from the music app, as _onSnapshot takes it.
  @visibleForTesting
  void debugReport(PlaybackSnapshot snap) {
    nowPlaying = snap;
    _learnTrackID(snap);
    notifyListeners();
  }

  void _attach(NowPlayingSource s) {
    _sourceSub?.cancel();
    if (_primary != s) _primary?.dispose();
    _primary = s;
    source = s;
    activeSourceID = s.id;
    _sourceSub = s.snapshots.listen((snap) => _onSnapshot(s, snap));
    notifyListeners();
  }

  void _detachPrimary() {
    _sourceSub?.cancel();
    _primary?.dispose();
    if (source == _primary) {
      source = _musicApp;
      activeSourceID = _musicApp?.id;
      nowPlaying = _musicApp?.last;
    }
    _primary = null;
    notifyListeners();
  }

  /// A report from either source. The screens follow whichever app is playing; a paused report
  /// from another source doesn't take over from one that is playing.
  void _onSnapshot(NowPlayingSource from, PlaybackSnapshot snap) {
    // With the App Remote connected, Spotify's own media session would only duplicate it.
    if (from == _musicApp && _primary is SpotifyRemoteSource && snap.appPackage == 'com.spotify.music') return;
    if (from != source && source != null && (nowPlaying?.isPlaying ?? false) && !snap.isPlaying) return;
    source = from;
    activeSourceID = from.id;
    nowPlaying = snap;
    _learnTrackID(snap);
    if (from == _musicApp && snap.appPackage != null && snap.isPlaying && prefs.getString(_musicPackageKey) != snap.appPackage) {
      prefs.setString(_musicPackageKey, snap.appPackage!);
    }
    final p = _pendingStart;
    if (p != null) {
      final song = collection.song(p.songID);
      if (song == null || DateTime.now().difference(p.at) > const Duration(seconds: 20)) {
        _pendingStart = null;
      } else if (TrackMatcher.sameNames(song.trackKey, snap.track)) {
        // The song the app asked for: it is this song whatever length the music app's release
        // has. Its id and length are kept so the lyrics follow it from now on.
        _pendingStart = null;
        _linkPlaying(song, snap);
        if (p.position > 1) from.seek(p.position);
      }
    }
    if (from == _musicApp) _artFromMusicApp(snap);
    notifyListeners();
  }

  // ── Any music app (Android media sessions) ──

  /// Notification access is granted, so other music apps can be followed.
  bool musicAppAccess = false;

  /// Starts following other music apps when notification access is granted. Returns whether it is.
  Future<bool> attachMusicApp() async {
    if (_musicApp != null) return true;
    if (!MusicApp.supported) return false;
    musicAppAccess = await MusicApp.hasAccess();
    if (!musicAppAccess) {
      notifyListeners();
      return false;
    }
    final app = MusicAppSource(onIdle: _onMusicAppIdle);
    try {
      await app.start();
    } catch (_) {
      app.dispose();
      musicAppAccess = false;
      notifyListeners();
      return false;
    }
    _musicApp = app;
    // Lives as long as the app: the music-app source is never replaced.
    app.snapshots.listen((snap) => _onSnapshot(app, snap));
    // iOS: the Apple Music playlists load as soon as it is connected (feedback 11/23).
    if (appleMusicLibraryReady) spotifyLists(refresh: true);
    notifyListeners();
    return true;
  }

  void _onMusicAppIdle() {
    if (source != _musicApp) return;
    source = _primary;
    activeSourceID = _primary?.id;
    nowPlaying = null;
    notifyListeners();
  }

  /// The library suggests connecting a music app until access is granted or the card is closed.
  bool get showMusicAppPrompt => MusicApp.supported && !musicAppAccess && !(prefs.getBool(_musicPromptKey) ?? false);
  static const _musicPromptKey = 'musicApp.promptDismissed.v1';

  void dismissMusicAppPrompt() {
    prefs.setBool(_musicPromptKey, true);
    notifyListeners();
  }

  /// Explains notification access, then opens the Android settings screen for it. The app
  /// connects when the user comes back (see [refreshSourceConnection]).
  Future<void> requestMusicAppAccess() async {
    if (!MusicApp.supported) return;
    try {
      await MusicApp.openAccessSettings();
    } catch (_) {
      showBanner(AppBanner(tr('설정을 열지 못했어요.')));
      return;
    }
    // iOS asks for permission in a system sheet and answers when it is closed: connect right away.
    if (Platform.isIOS) await attachMusicApp();
  }

  /// Follows other music apps (when allowed) and reconnects to the Spotify app, at launch and
  /// when the app becomes active again (RQ-2).
  Future<void> refreshSourceConnection() async {
    if (_musicApp == null) await attachMusicApp();
    if (_primary is SpotifyRemoteSource || !spotifyConnected || !spotifyAuth.isConfigured || !spotifyAuth.hasToken) return;
    await attachSpotify();
  }

  final _artTries = <String, int>{};
  final _artBusy = <String>{};

  /// Saves the music app's album art for a collection song that has no cover yet. The art can come
  /// a moment after the song, so a miss is tried again on the next reports.
  Future<void> _artFromMusicApp(PlaybackSnapshot snap) async {
    final song = TrackMatcher.match(snap.track, collection.songs);
    if (song == null || song.coverPath != null || _artBusy.contains(song.id)) return;
    final tries = _artTries[song.id] ?? 0;
    if (tries >= 5) return;
    _artTries[song.id] = tries + 1;
    _artBusy.add(song.id);
    final bytes = await MusicApp.artwork(title: snap.track.title);
    _artBusy.remove(song.id);
    if (bytes == null || collection.song(song.id)?.coverPath != null) return;
    final name = CoverStore.saveBytes(bytes, song.id, ext: 'jpg');
    if (name != null) _mutate((s) => s.updateSong(song.id, (x) => x.coverPath = name));
  }

  /// The cover Apple Music shows for the song being added, when that song is the one playing.
  Future<Uint8List?> playingCoverFor(TrackKey track) async {
    final snap = nowPlaying;
    if (snap == null || activeSourceID != SourceID.musicApp || !TrackMatcher.matches(snap.track, track)) return null;
    if (snap.appPackage != 'com.apple.android.music' && snap.appName != 'Apple Music') return null;
    return MusicApp.artwork(title: snap.track.title);
  }

  // ── Covers chosen while translating (Notion "LLM이 번역하는 동안") ──

  void setCoverFromFile(String songID, String path) => _replaceCover(songID, CoverStore.save(path, songID));

  /// A generated "CD colour" cover rendered to PNG by the UI.
  void setCoverBytes(String songID, Uint8List png) => _replaceCover(songID, CoverStore.saveBytes(png, songID));

  void _replaceCover(String songID, String? name) {
    if (name == null) {
      showBanner(AppBanner(tr('커버를 저장하지 못했어요.')));
      return;
    }
    final old = collection.song(songID)?.coverPath;
    if (old != null && old != name) CoverStore.delete(old);
    _mutate((s) => s.updateSong(songID, (song) => song.coverPath = name));
  }

  // ── Spotify library (playlists, saved albums, liked songs) ──

  /// Logged in with the scopes needed to read the library.
  bool get spotifyLibraryReady =>
      spotifyAuth.isConfigured && spotifyAuth.hasToken && spotifyAuth.hasLibraryScopes && settings.connectedSources.contains(SourceID.spotify);

  /// iOS: Apple Music is connected (MusicKit), so its library is read through the Apple Music API.
  bool get appleMusicLibraryReady => Platform.isIOS && musicAppAccess;

  /// The playlists shown in "내 플레이리스트" and on the home shelf: Apple Music on iOS, Spotify elsewhere.
  bool get libraryReady => appleMusicLibraryReady || spotifyLibraryReady;

  Future<(List<SpotifyList>, List<SpotifyList>)>? _spotifyLists;

  /// Playlists and saved albums, fetched once per session unless [refresh] is set.
  Future<(List<SpotifyList>, List<SpotifyList>)> spotifyLists({bool refresh = false}) {
    if (refresh || _spotifyLists == null) {
      final f = appleMusicLibraryReady
          ? AppleMusicLibrary.lists()
          : Future.wait([spotifyLibrary.playlists(), spotifyLibrary.savedAlbums()]).then((r) => (r[0], r[1]));
      _spotifyLists = f;
      // A failed load is retried next time.
      f.catchError((Object _) {
        if (_spotifyLists == f) _spotifyLists = null;
        return (const <SpotifyList>[], const <SpotifyList>[]);
      });
    }
    return _spotifyLists!;
  }

  /// The tracks of one list, from wherever it came from.
  Future<List<SpotifyTrack>> listTracks(SpotifyList list) =>
      list.appleMusic ? AppleMusicLibrary.tracks(list) : spotifyLibrary.tracks(list);

  final Set<String> _coverTried = {};
  bool _fillingCovers = false;

  /// Gives songs without a cover their album art (one search per song per session): from Spotify
  /// when it is connected, otherwise from the iTunes Search API.
  Future<void> fillCovers() async {
    if (_fillingCovers) return;
    final useSpotify = spotifyAuth.isConfigured && spotifyAuth.hasToken;
    _fillingCovers = true;
    try {
      for (final song in [...collection.songs]) {
        if (song.coverPath != null || song.sourceProvider == 'demo' || !_coverTried.add(song.id)) continue;
        try {
          final url = useSpotify
              ? (await spotifyLibrary.findTrack(song.title, song.artist))?.imageUrl
              : await webArtwork.find(song.title, song.artist);
          if (url == null) continue;
          final bytes = await SpotifyLibrary.download(url);
          if (bytes == null || collection.song(song.id)?.coverPath != null) continue;
          final name = CoverStore.saveBytes(bytes, song.id, ext: 'jpg');
          if (name != null) _mutate((s) => s.updateSong(song.id, (x) => x.coverPath = name));
        } on SpotifyLibraryException catch (e) {
          if (e.status == 401 || e.status == 403 || e.status == 429) break;
        } catch (_) {
          // Offline: try again next session.
          _coverTried.remove(song.id);
          break;
        }
      }
    } finally {
      _fillingCovers = false;
    }
  }

  // ── Spotify playback: only through the Spotify app (App Remote SDK) ──

  /// Why the Spotify app cannot be used right now, or null (shown in settings and banners).
  String? spotifyRemoteIssue;
  bool _remoteFailed = false;

  bool get usingSpotifyApp => _primary is SpotifyRemoteSource;

  /// Hook for tests: replaces the platform connection.
  @visibleForTesting
  static Future<void> Function()? debugConnectRemote;

  /// The Spotify app connection, connecting first if needed. Returns null (with
  /// [spotifyRemoteIssue] set) when the Spotify app is missing or refuses. A failed connection is
  /// not retried on every play, only when [retryRemote] is set or the app becomes active again.
  Future<SpotifyRemoteSource?> attachSpotify({bool retryRemote = false}) async {
    final current = _primary;
    if (current is SpotifyRemoteSource) return current;
    if (_remoteFailed && !retryRemote) return null;
    if (!SpotifyRemote.supported) {
      spotifyRemoteIssue = tr('이 기기에서는 Spotify 재생을 지원하지 않아요.');
      _remoteFailed = true;
      notifyListeners();
      return null;
    }
    try {
      if (debugConnectRemote != null) {
        await debugConnectRemote!();
      } else {
        if (!await SpotifyRemote.installed()) throw const SpotifyRemoteException('CouldNotFindSpotifyApp');
        await SpotifyRemote.connect();
      }
      spotifyRemoteIssue = null;
      _remoteFailed = false;
      final s = SpotifyRemoteSource(onError: (m) => showBanner(AppBanner(m)), onDisconnected: _onSpotifyAppLost);
      _attach(s);
      return s;
    } on SpotifyRemoteException catch (e) {
      spotifyRemoteIssue = e.userMessage;
    } catch (e) {
      spotifyRemoteIssue = '$e';
    }
    _remoteFailed = true;
    notifyListeners();
    return null;
  }

  /// The Spotify app closed the connection; the next play reconnects.
  void _onSpotifyAppLost() {
    if (_primary is! SpotifyRemoteSource) return;
    _remoteFailed = false;
    if (source == _primary) nowPlaying = null;
    _detachPrimary();
  }

  // ── Recommendations ──

  final Map<String, List<ShelfEntry>> _recommendCache = {};
  int _recommendVersion = -1;

  /// Cached per collection version: the library rebuilds on every playback tick.
  List<ShelfEntry> recommendations({Song? after, int limit = 10}) {
    if (_recommendVersion != collection.version) {
      _recommendCache.clear();
      _recommendVersion = collection.version;
    }
    return _recommendCache['${after?.id}:$limit'] ??= Recommender.pick(shelves, collection, after: after, limit: limit);
  }

  final Map<String, bool> _quizable = {};
  int _quizVersion = -1;

  /// Whether a song has enough lyric lines for a quiz, cached per collection version.
  bool canQuiz(String songID) {
    if (_quizVersion != collection.version) {
      _quizable.clear();
      _quizVersion = collection.version;
    }
    return _quizable[songID] ??= QuizBuilder.canQuiz(collection.linesFor(songID));
  }

  /// A line to show under an album: a saved phrase first, else an early translated line.
  (String, String?)? featuredLine(String songID) {
    final lines = collection.linesFor(songID);
    if (lines.isEmpty) return null;
    String? tr(int i) => collection.translations
        .where((t) => t.songID == songID && t.index == i && t.targetLanguage == targetFor(songID).code)
        .firstOrNull
        ?.text;
    final saved = collection.phrases.where((p) => p.songID == songID).map((p) => p.index).toList()..sort();
    for (final i in saved) {
      final l = lines.where((l) => l.index == i).firstOrNull;
      if (l != null) return (l.text, tr(i));
    }
    final pick = lines.where((l) => l.text.trim().split(RegExp(r'\s+')).length >= 4).firstOrNull ?? lines.first;
    return (pick.text, tr(pick.index));
  }

  // ── Quiz (Notion "가사 빈칸 문제", levels; clearing all marks the song conquered) ──

  late final QuizProgress quiz = QuizProgress(prefs);

  /// Lines with their translations for the quiz builder.
  Map<int, String> translationsFor(String songID) => {
        for (final t in collection.translations)
          if (t.songID == songID && t.targetLanguage == targetFor(songID).code && t.text != null) t.index: t.text!,
      };

  /// Records a passed level and its [score] (0 to 100). Returns true when this pass conquered
  /// the song.
  bool passQuizLevel(String songID, int level, {int? score}) {
    quiz.pass(songID, level);
    if (score != null) {
      final best = quiz.recordScore(songID, level, score);
      _toServer((api, token) => api.putQuiz(token, songID, level, score: best, completedAt: DateTime.now()));
    }
    notifyListeners();
    if (quiz.level(songID) >= QuizBuilder.levels && collection.song(songID)?.isConquered == false) {
      setConquered(songID, true);
      return true;
    }
    return false;
  }

  void recordQuizActivity() {
    quiz.markToday();
    notifyListeners();
  }

  // ── Data (RQ-18, PR-10) ──

  String exportData() => CollectionMerger.export(collection);

  ImportReport importData(String data) {
    final incoming = CollectionMerger.decode(data);
    late ImportReport report;
    _mutate((s) => report = CollectionMerger.merge(incoming, s));
    return report;
  }

  int get storageUsedBytes => StorageMeter.bytes(baseDir);

  /// Removes the database, covers, model file and stored keys (PR-10).
  Future<void> deleteAll() async {
    _saveTimer?.cancel();
    _dirtySince = null;
    for (final t in _jobs.values) {
      t.cancel();
    }
    _jobs.clear();
    progress.clear();
    try {
      repository.deleteAll();
    } catch (_) {}
    try {
      if (CoverStore.dir.existsSync()) CoverStore.dir.deleteSync(recursive: true);
    } catch (_) {}
    ModelManager.deleteModel();
    await secureStore.deleteAll();
    await prefs.remove(AppSettings.key);
    quiz.clear();
    await disconnect(SourceID.spotify);
    collection = CollectionSnapshot();
    settings = AppSettings();
    libraryPath = [];
    selectedTab = AppTab.library;
    notifyListeners();
  }
}

/// Makes the AppModel available to the widget tree and rebuilds dependents on change.
class AppScope extends InheritedNotifier<AppModel> {
  const AppScope({super.key, required AppModel model, required super.child}) : super(notifier: model);

  static AppModel of(BuildContext context) => context.dependOnInheritedWidgetOfExactType<AppScope>()!.notifier!;
  static AppModel read(BuildContext context) => context.getInheritedWidgetOfExactType<AppScope>()!.notifier!;
}

extension ModelContext on BuildContext {
  AppModel get model => AppScope.of(this);
  AppModel get readModel => AppScope.read(this);
}

/// Exposes kDebugMode-free platform name for copy that differs between Android and iOS.
/// The app's version as people see it (pubspec.yaml's name), sent with reports.
const appVersion = '0.18.7';

bool get isIOS => defaultTargetPlatform == TargetPlatform.iOS;

/// A seek or play/pause the music app has not confirmed yet.
class _SeekOverride {
  final String songID;
  final double position;
  final DateTime at;
  final bool playing;
  const _SeekOverride(this.songID, this.position, this.at, this.playing);
}

class _PendingStart {
  final String songID;
  final double position;
  final DateTime at;
  const _PendingStart(this.songID, this.position, this.at);
}
