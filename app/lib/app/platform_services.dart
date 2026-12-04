import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import '../core/llm.dart';
import '../core/models.dart';
import '../core/playback.dart';
import 'i18n.dart';

// ─────────────────────────────── Secure store (LOS-10) ───────────────────────────────

enum SecretKey {
  claudeAPIKey('api.claude'),
  geminiAPIKey('api.gemini'),
  vinyloAPIKey('api.vinylo'),
  vinyloSession('vinylo.session'),
  gatewayAPIKey('api.gateway'),
  spotifyRefreshToken('spotify.refresh'),
  spotifyScope('spotify.scope');

  final String raw;
  const SecretKey(this.raw);

  static SecretKey? apiKeyFor(EngineKind e) => switch (e) {
    EngineKind.onDevice => null,
    EngineKind.vinylo => SecretKey.vinyloAPIKey,
    EngineKind.gateway => SecretKey.gatewayAPIKey,
    EngineKind.claude => SecretKey.claudeAPIKey,
    EngineKind.gemini => SecretKey.geminiAPIKey,
  };
}

/// Keychain on iOS, Android Keystore-backed encrypted storage on Android.
/// Values are mirrored in memory so the UI can read them synchronously.
class SecureStore {
  final _storage = const FlutterSecureStorage(
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock_this_device,
    ),
  );
  final _cache = <SecretKey, String>{};

  Future<void> load() async {
    for (final k in SecretKey.values) {
      try {
        final v = await _storage.read(key: k.raw);
        if (v != null) _cache[k] = v;
      } catch (_) {}
    }
  }

  String? value(SecretKey k) => _cache[k];

  Future<void> set(String value, SecretKey k) async {
    await _storage.write(key: k.raw, value: value);
    _cache[k] = value;
  }

  Future<void> delete(SecretKey k) async {
    _cache.remove(k);
    try {
      await _storage.delete(key: k.raw);
    } catch (_) {}
  }

  /// "Delete all" removes every secret explicitly — Keychain items can survive an uninstall (PR-10).
  Future<void> deleteAll() async {
    for (final k in SecretKey.values) {
      await delete(k);
    }
  }
}

/// Masks a key for display after saving (RQ-14): "sk-ant-…a1b2".
String maskSecret(String s) => s.length <= 8
    ? '•' * s.length
    : '${s.substring(0, 6)}…${s.substring(s.length - 4)}';

// ─────────────────────────────── Engines (Win-AGRE-4) ───────────────────────────────

/// Downloads, verifies, and deletes the GGUF model (PR-9): vinylo-e2b-lyrics, Gemma 4 E2B fine-tuned for
/// lyrics and quantized to 2 bits with QAT (0.98 GB, huggingface.co/jyh8876/vinylo-e2b-lyrics).
/// The download resumes from a `.part` file, and the size is checked before it counts as installed.
class ModelManager {
  static const modelName = 'vinylo-e2b-lyrics';
  static const fileName = 'vinylo-e2b-lyrics-Q2_K-qat.gguf';
  static const approximateBytes = 980080864;
  // Pinned to the uploaded revision, so a later upload cannot change the file under a fixed size.
  static const revision = '863dceb2577260ed93fd7f95e5096bfc9413d771';
  static const sha256Hex = 'e55aa877b0322886bc4a1884e27f0cebfea39b94bd5a400edb8777d1bb6dcf6a';
  static final url = Uri.parse('https://huggingface.co/jyh8876/vinylo-e2b-lyrics/resolve/$revision/$fileName');

  /// Earlier on-device model (stock Gemma 4 E2B QAT q4_0, 3.35 GB): removed to give the space back.
  static const _legacyFiles = ['gemma-4-E2B_q4_0-it.gguf', 'gemma-4-E2B_q4_0-it.gguf.part'];
  static late Directory baseDir;

  static File get modelFile => File('${baseDir.path}/Models/$fileName');
  static File get _partFile => File('${modelFile.path}.part');
  static bool get isInstalled =>
      modelFile.existsSync() && modelFile.lengthSync() == approximateBytes;
  static int get modelBytes => isInstalled ? modelFile.lengthSync() : 0;

  /// llama.cpp: built into the Android app (arm64, CPU) and the vinylo_llama plugin on iOS (Metal).
  static bool get isSupported => Platform.isAndroid || Platform.isIOS;

  /// Deletes the previous model's files, if any (called once the base directory is known).
  static void removeLegacy() {
    for (final name in _legacyFiles) {
      try {
        final f = File('${baseDir.path}/Models/$name');
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
  }

  static bool _cancel = false;
  static void cancelDownload() => _cancel = true;

  static Future<void> download(void Function(double) progress) async {
    _cancel = false;
    modelFile.parent.createSync(recursive: true);
    final client = http.Client();
    try {
      final have = _partFile.existsSync() ? _partFile.lengthSync() : 0;
      final req = http.Request('GET', url);
      if (have > 0) req.headers['range'] = 'bytes=$have-';
      final res = await client.send(req);
      if (res.statusCode != 200 && res.statusCode != 206) {
        throw HttpException('HTTP ${res.statusCode}');
      }
      final resumed = res.statusCode == 206;
      final sink = _partFile.openWrite(
        mode: resumed ? FileMode.append : FileMode.write,
      );
      var got = resumed ? have : 0;
      try {
        await for (final chunk in res.stream) {
          if (_cancel) throw const CancelledException();
          sink.add(chunk);
          got += chunk.length;
          progress(got / approximateBytes);
        }
      } finally {
        await sink.close();
      }
      if (_partFile.lengthSync() != approximateBytes ||
          '${await sha256.bind(_partFile.openRead()).first}' != sha256Hex) {
        _partFile.deleteSync();
        throw const FileSystemException('checksum mismatch');
      }
      _partFile.renameSync(modelFile.path);
      await LocalLlama.excludeFromBackup(modelFile.path);
    } finally {
      client.close();
    }
  }

  static void deleteModel() {
    LocalLlama.unload();
    for (final f in [modelFile, _partFile]) {
      try {
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
  }
}

/// Platform channel to llama.cpp: android/app/src/main/cpp on Android, packages/vinylo_llama on iOS,
/// both over the same C++ core.
class LocalLlama {
  static const _channel = MethodChannel('vinylo/llama');

  /// System prompt (~330 tokens) + one lyric line + its answer, or an explanation, fit easily.
  static const contextTokens = 2048;

  /// [closeDepth] > 0: the prompt ends inside that many open JSON objects/arrays and generation stops
  /// as soon as the model closes them.
  static Future<String> complete(String prompt, int maxTokens, {int closeDepth = 0}) async {
    try {
      final out = await _channel.invokeMethod<String>('complete', {
        'path': ModelManager.modelFile.path,
        'prompt': prompt,
        'maxTokens': maxTokens,
        'nCtx': contextTokens,
        'closeDepth': closeDepth,
      });
      return out ?? '';
    } on PlatformException catch (e) {
      throw LLMError(
        LLMErrorKind.unavailable,
        detail: e.code == 'too_long'
            ? tr('가사가 길어 온디바이스 모델이 한 번에 처리하지 못했어요.')
            : tr('온디바이스 모델을 실행하지 못했어요: {0}', [e.message]),
      );
    } on MissingPluginException {
      throw LLMError(
        LLMErrorKind.unavailable,
        detail: tr('이 기기에서는 온디바이스 모델을 아직 쓸 수 없어요.'),
      );
    }
  }

  /// iOS: the model can be downloaded again, so it stays out of iCloud backups (App Store rule 2.23).
  static Future<void> excludeFromBackup(String path) async {
    if (!Platform.isIOS) return;
    try {
      await _channel.invokeMethod('excludeFromBackup', {'path': path});
    } catch (_) {}
  }

  static Future<void> cancel() async {
    try {
      await _channel.invokeMethod('cancel');
    } catch (_) {}
  }

  static Future<void> unload() async {
    try {
      await _channel.invokeMethod('unload');
    } catch (_) {}
  }
}

/// Non-secret engine settings handed to the factory (server URL, gateway URL, chosen models).
class EngineConfig {
  final String vinyloURL;
  final String vinyloModel;
  final String gatewayURL;
  final String gatewayModel;
  final String claudeModel;
  const EngineConfig({
    this.vinyloURL = VinyloServerEngine.defaultURL,
    this.vinyloModel = '',
    this.gatewayURL = '',
    this.gatewayModel = '',
    this.claudeModel = ClaudeEngine.defaultModel,
  });
}

class EngineFactory {
  static TranslationEngine make(
    EngineKind kind,
    String? apiKey, [
    EngineConfig config = const EngineConfig(),
  ]) => switch (kind) {
    EngineKind.claude => ClaudeEngine(apiKey ?? '', model: config.claudeModel),
    EngineKind.gemini => GeminiEngine(apiKey ?? ''),
    EngineKind.vinylo => VinyloServerEngine(
      config.vinyloURL,
      apiKey ?? '',
      model: config.vinyloModel.isEmpty ? null : config.vinyloModel,
    ),
    EngineKind.gateway => GatewayEngine(
      config.gatewayURL,
      apiKey ?? '',
      config.gatewayModel,
    ),
    // Without the downloaded model there is no on-device engine; nothing is faked.
    EngineKind.onDevice =>
      ModelManager.isSupported && ModelManager.isInstalled
          ? LocalLlamaEngine(LocalLlama.complete, modelName: ModelManager.modelName)
          : const UnavailableEngine(
              EngineKind.onDevice,
              '온디바이스 모델을 먼저 내려받아 주세요. 마이페이지 → 번역 엔진에서 받을 수 있어요.',
            ),
  };

  /// The engine currently answering for a choice, for the badge (SIR-3).
  static String label(EngineKind kind) {
    if (kind != EngineKind.onDevice) return kind.badgeLabel;
    return ModelManager.isSupported && ModelManager.isInstalled
        ? 'On-device · Vinylo E2B'
        : 'On-device · 모델 필요';
  }
}

// ─────────────────────────────── Links (OAuth redirects) ───────────────────────────────

/// Opens URLs in the browser and receives `vinylo://…` redirects from the Android activity.
class Links {
  static const _channel = MethodChannel('vinylo/links');
  static final _controller = StreamController<Uri>.broadcast();
  static bool _ready = false;

  static Stream<Uri> get stream {
    if (!_ready) {
      _ready = true;
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'link') {
          _controller.add(Uri.parse(call.arguments as String));
        }
      });
      _channel.invokeMethod<String>('initialLink').then((v) {
        if (v != null) _controller.add(Uri.parse(v));
      }, onError: (_) {});
    }
    return _controller.stream;
  }

  static Future<void> open(Uri url) =>
      _channel.invokeMethod('open', {'url': url.toString()});
}

// ─────────────────────────────── Spotify (SIR-5) ───────────────────────────────

/// Spotify Web API with Authorization Code + PKCE: no client secret on the device.
/// The client ID is passed at build time: `--dart-define=SPOTIFY_CLIENT_ID=…`.
class SpotifyAuth {
  static const clientID = String.fromEnvironment('SPOTIFY_CLIENT_ID');

  /// iOS has no way to follow or control Spotify without Spotify's own SDK, so there the app supports
  /// Apple Music only and shows no Spotify screens. Android follows Spotify through media sessions.
  static bool get available => !Platform.isIOS;
  static const redirect = 'vinylo://spotify-callback';

  /// Playback plus library reads (playlists, saved albums, liked songs) for the Spotify browser.
  static const scopes =
      'user-read-currently-playing user-read-playback-state user-modify-playback-state '
      'playlist-read-private playlist-read-collaborative user-library-read';

  final SecureStore store;
  final http.Client client;
  String? _verifier;
  String? _state;
  String? _access;
  DateTime _expiry = DateTime(0);

  SpotifyAuth(this.store, {http.Client? client})
    : client = client ?? http.Client();

  bool get isConfigured => clientID.isNotEmpty;
  bool get hasToken =>
      (store.value(SecretKey.spotifyRefreshToken) ?? '').isNotEmpty;

  /// False for logins made before the library scopes were added (0.3.1 and older); those must
  /// log in again before playlists and albums can be read.
  bool get hasLibraryScopes {
    final granted = (store.value(SecretKey.spotifyScope) ?? '').split(' ');
    return granted.contains('playlist-read-private') &&
        granted.contains('user-library-read');
  }

  static String _b64(List<int> bytes) =>
      base64Url.encode(bytes).replaceAll('=', '');

  Future<void> startLogin() async {
    final rnd = Random.secure();
    _verifier = _b64(List.generate(64, (_) => rnd.nextInt(256)));
    _state = _b64(List.generate(16, (_) => rnd.nextInt(256)));
    final challenge = _b64(sha256.convert(ascii.encode(_verifier!)).bytes);
    await Links.open(
      Uri.https('accounts.spotify.com', '/authorize', {
        'client_id': clientID,
        'response_type': 'code',
        'redirect_uri': redirect,
        'code_challenge_method': 'S256',
        'code_challenge': challenge,
        'state': _state,
        'scope': scopes,
      }),
    );
  }

  /// Handles `vinylo://spotify-callback?code=…&state=…`. Returns false if it is not a Spotify redirect.
  Future<bool> finishLogin(Uri uri) async {
    if (uri.scheme != 'vinylo' || uri.host != 'spotify-callback') return false;
    final err = uri.queryParameters['error'];
    if (err != null) {
      throw SpotifyException(tr('Spotify 로그인이 취소됐어요 ({0}).', [err]));
    }
    if (uri.queryParameters['state'] != _state || _verifier == null) {
      throw SpotifyException(tr('Spotify 로그인을 다시 시도해 주세요.'));
    }
    await _token({
      'grant_type': 'authorization_code',
      'code': uri.queryParameters['code'] ?? '',
      'redirect_uri': redirect,
      'client_id': clientID,
      'code_verifier': _verifier!,
    });
    return true;
  }

  Future<void> _token(Map<String, String> form) async {
    final r = await client
        .post(Uri.parse('https://accounts.spotify.com/api/token'), body: form)
        .timeout(const Duration(seconds: 20));
    if (r.statusCode != 200) {
      throw SpotifyException(tr('Spotify 인증에 실패했어요 ({0}).', [r.statusCode]));
    }
    final j = jsonDecode(r.body) as Map;
    _access = j['access_token'] as String;
    _expiry = DateTime.now().add(
      Duration(seconds: ((j['expires_in'] as num?) ?? 3600).toInt() - 60),
    );
    final refresh = j['refresh_token'] as String?;
    if (refresh != null) {
      await store.set(refresh, SecretKey.spotifyRefreshToken);
    }
    final scope = j['scope'] as String?;
    if (scope != null) await store.set(scope, SecretKey.spotifyScope);
  }

  Future<String> accessToken() async {
    if (_access == null || DateTime.now().isAfter(_expiry)) {
      final refresh = store.value(SecretKey.spotifyRefreshToken);
      if (refresh == null || refresh.isEmpty) {
        throw SpotifyException(tr('Spotify가 연결되어 있지 않아요.'));
      }
      await _token({
        'grant_type': 'refresh_token',
        'refresh_token': refresh,
        'client_id': clientID,
      });
    }
    return _access!;
  }

  /// Lets tests skip the OAuth round-trip.
  void debugSetAccessToken(String token) {
    _access = token;
    _expiry = DateTime.now().add(const Duration(hours: 1));
  }

  Future<void> logout() async {
    _access = null;
    await store.delete(SecretKey.spotifyRefreshToken);
    await store.delete(SecretKey.spotifyScope);
  }
}

class SpotifyException implements Exception {
  final String message;
  SpotifyException(this.message);
  @override
  String toString() => message;
}

// ─────────────────────────────── Spotify App Remote (Android) ───────────────────────────────

/// Spotify App Remote SDK through the Android bridge (SpotifyRemoteBridge.kt). It plays through the
/// installed Spotify app in the background — the Spotify app is never brought to the front — and
/// pushes player state the moment it changes. Library reads and search still use the Web API.
class SpotifyRemote {
  static const _channel = MethodChannel('vinylo/spotify_remote');
  static const _events = EventChannel('vinylo/spotify_remote/state');

  /// Tests set this to run the Android path on the desktop.
  static bool? debugSupported;
  static bool get supported => debugSupported ?? Platform.isAndroid;

  static Future<bool> installed() async {
    if (!supported) return false;
    try {
      return await _channel.invokeMethod<bool>('installed') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Connects to the Spotify app. The first time, Spotify asks the user to approve the app.
  /// Throws [SpotifyRemoteException] with Spotify's reason when it cannot connect.
  static Future<void> connect() async {
    try {
      await _channel.invokeMethod('connect', {
        'clientId': SpotifyAuth.clientID,
        'redirectUri': SpotifyAuth.redirect,
      });
    } on PlatformException catch (e) {
      throw SpotifyRemoteException(e.code, e.message);
    }
  }

  static Future<void> disconnect() async {
    try {
      await _channel.invokeMethod('disconnect');
    } catch (_) {}
  }

  static Future<void> call(String method, [Map<String, Object?>? args]) async {
    try {
      await _channel.invokeMethod(method, args);
    } on PlatformException catch (e) {
      throw SpotifyRemoteException(e.code, e.message);
    }
  }

  static Stream<Object?> get events => _events.receiveBroadcastStream();
}

class SpotifyRemoteException implements Exception {
  final String code;
  final String? detail;
  const SpotifyRemoteException(this.code, [this.detail]);

  /// What to tell the user, by the SDK's exception name.
  String get userMessage => switch (code) {
    'CouldNotFindSpotifyApp' => tr('Spotify 앱이 설치되어 있지 않아요.'),
    'NotLoggedInException' => tr('Spotify 앱에 로그인해 주세요.'),
    'UserNotAuthorizedException' || 'AuthenticationFailedException' => tr(
      'Spotify가 이 앱을 아직 허용하지 않았어요. 대시보드에 패키지 이름과 SHA-1을 등록했는지 확인해 주세요.',
    ),
    'UnsupportedFeatureVersionException' => tr('Spotify 앱을 최신 버전으로 업데이트해 주세요.'),
    'OfflineModeException' => tr('Spotify가 오프라인 모드예요.'),
    _ => tr('Spotify 앱과 연결하지 못했어요 ({0}).', [code]),
  };

  @override
  String toString() => userMessage;
}

/// Now-playing and playback through the Spotify app (App Remote). No polling: Spotify pushes a state
/// on every play, pause, seek and track change, and the sync engine extrapolates in between.
class SpotifyRemoteSource implements NowPlayingSource {
  final void Function(String message) onError;

  /// Called when the Spotify app drops the connection (closed, logged out); the model falls back.
  final void Function()? onDisconnected;
  final _controller = StreamController<PlaybackSnapshot>.broadcast();
  StreamSubscription<Object?>? _sub;
  PlaybackSnapshot? _last;

  SpotifyRemoteSource({required this.onError, this.onDisconnected}) {
    _sub = SpotifyRemote.events.listen((e) {
      if (e is! Map) return;
      if (e['disconnected'] == true) {
        onDisconnected?.call();
        return;
      }
      if (e['isEpisode'] == true) return;
      final uri = '${e['uri'] ?? ''}';
      final snap = PlaybackSnapshot(
        track: TrackKey(
          title: '${e['title'] ?? ''}',
          artist: '${e['artist'] ?? ''}',
          album: e['album'] as String?,
          duration: ((e['durationMs'] as num?) ?? 0) / 1000,
        ),
        position: ((e['positionMs'] as num?) ?? 0) / 1000,
        isPlaying: e['paused'] != true,
        rate: (e['speed'] as num?)?.toDouble() == 0
            ? 1
            : ((e['speed'] as num?)?.toDouble() ?? 1),
        trackID: uri.startsWith('spotify:track:') ? uri.split(':').last : null,
      );
      _last = snap;
      if (!_controller.isClosed) _controller.add(snap);
    }, onError: (_) {});
  }

  @override
  SourceID get id => SourceID.spotify;
  @override
  Set<SourceCapability> get capabilities => SourceCapability.values.toSet();

  @override
  Stream<PlaybackSnapshot> get snapshots async* {
    if (_last != null) yield _last!;
    yield* _controller.stream;
  }

  Future<void> _do(String method, [Map<String, Object?>? args]) async {
    try {
      await SpotifyRemote.call(method, args);
    } on SpotifyRemoteException catch (e) {
      onError(
        e.code.contains('Restriction') || (e.detail ?? '').contains('PREMIUM')
            ? SourceError.premiumRequired.userMessage
            : e.userMessage,
      );
    }
  }

  /// Starts a track at [position] seconds. Returns a message when Spotify refuses.
  Future<String?> playTrack(String uri, {double position = 0}) async {
    try {
      await SpotifyRemote.call('play', {
        'uri': uri,
        'positionMs': (position * 1000).round(),
      });
      return null;
    } on SpotifyRemoteException catch (e) {
      return (e.detail ?? '').toUpperCase().contains('PREMIUM')
          ? SourceError.premiumRequired.userMessage
          : e.userMessage;
    }
  }

  @override
  Future<void> play() => _do('resume');
  @override
  Future<void> pause() => _do('pause');
  @override
  Future<void> next() => _do('next');
  @override
  Future<void> previous() => _do('previous');
  @override
  Future<void> seek(double position) =>
      _do('seek', {'positionMs': (position * 1000).round()});

  @override
  void dispose() {
    _sub?.cancel();
    _controller.close();
  }
}

// ─────────────────────────────── Any music app (media sessions) ───────────────────────────────

/// What the music app is playing, and its controls. Android follows any app through media
/// sessions (needs notification access, granted once in Android settings); iOS follows Apple Music
/// through MusicKit (`AppleMusicBridge.swift`, needs Apple Music access). Same channel on both.
class MusicApp {
  static const _channel = MethodChannel('vinylo/media_session');
  static const events = EventChannel('vinylo/media_session/state');

  /// On for Android again (Play Store builds): `MediaSessionBridge.kt` follows and controls
  /// Spotify (preferred) or another music app once notification access is granted. Play Protect
  /// may warn about sideloaded APKs that declare a notification listener. Tests set this to run
  /// the Dart path on the desktop.
  static bool? debugSupported;
  static bool get supported =>
      debugSupported ?? (Platform.isAndroid || Platform.isIOS);

  static Future<bool> hasAccess() async {
    if (!supported) return false;
    try {
      return await _channel.invokeMethod<bool>('hasAccess') ?? false;
    } catch (_) {
      return false;
    }
  }

  static Future<void> openAccessSettings() =>
      _channel.invokeMethod('openAccessSettings');

  static Future<Object?> call(String method, [Map<String, Object?>? args]) =>
      _channel.invokeMethod<Object?>(method, args);

  /// The playing track's album art as JPEG, or null. With [title], null also when another track
  /// has started in the meantime.
  static Future<Uint8List?> artwork({String? title}) async {
    try {
      return await _channel.invokeMethod<Uint8List>('artwork', {'title': title});
    } catch (_) {
      return null;
    }
  }
}

/// Follows whichever app is playing (Spotify, YouTube Music, Apple Music, Melon, …) and controls it.
class MusicAppSource implements NowPlayingSource {
  /// Nothing is playing any more (the music app closed its session).
  final void Function()? onIdle;
  final _controller = StreamController<PlaybackSnapshot>.broadcast();
  StreamSubscription<Object?>? _sub;
  PlaybackSnapshot? last;
  bool _canSeek = true;
  bool _canSkip = true;

  MusicAppSource({this.onIdle});

  /// Starts following the sessions. Throws a [PlatformException] without notification access.
  Future<void> start() async {
    await MusicApp.call('start');
    _sub = MusicApp.events.receiveBroadcastStream().listen((e) {
      if (e is! Map) return;
      if (e['none'] == true) {
        last = null;
        onIdle?.call();
        return;
      }
      _canSeek = e['canSeek'] != false;
      _canSkip = e['canSkip'] != false;
      final speed = (e['speed'] as num?)?.toDouble() ?? 1;
      final snap = PlaybackSnapshot(
        track: TrackKey(
          title: '${e['title'] ?? ''}',
          artist: '${e['artist'] ?? ''}',
          album: e['album'] as String?,
          duration: switch ((e['durationMs'] as num?) ?? 0) {
            > 0 && final ms => ms / 1000,
            _ => null,
          },
        ),
        position: ((e['positionMs'] as num?) ?? 0) / 1000,
        reportedAt: DateTime.now().subtract(
          Duration(milliseconds: ((e['ageMs'] as num?) ?? 0).toInt()),
        ),
        isPlaying: e['playing'] == true,
        // A paused session reports speed 0; the sync engine only advances while playing anyway.
        rate: speed <= 0 ? 1 : speed,
        trackID: mediaTrackID(e['package'] as String?, e['mediaId'] as String?),
        appName: e['app'] as String?,
        appPackage: e['package'] as String?,
      );
      last = snap;
      if (!_controller.isClosed) _controller.add(snap);
    }, onError: (_) {});
  }

  @override
  SourceID get id => SourceID.musicApp;
  @override
  Set<SourceCapability> get capabilities => {
    SourceCapability.read,
    SourceCapability.playPause,
    if (_canSkip) SourceCapability.skip,
    if (_canSeek) SourceCapability.seek,
  };

  @override
  Stream<PlaybackSnapshot> get snapshots async* {
    if (last != null) yield last!;
    yield* _controller.stream;
  }

  Future<void> _do(String method, [Map<String, Object?>? args]) async {
    try {
      await MusicApp.call(method, args);
    } catch (_) {}
  }

  /// Asks a music app to find and play [query]: the followed app first, then [package], then any.
  /// Returns a message when no app can.
  /// Asks a music app to play [query]. With [only], just [package] (the app the user chose); when
  /// it cannot play from a search it is opened and [opened] is called, for the user to search there.
  Future<String?> playFromSearch(String query, {String? package, bool only = false, void Function()? opened}) async {
    try {
      final how = await MusicApp.call('playFromSearch', {
        'query': query,
        'package': package,
        'only': only,
      });
      if (how == 'opened') opened?.call();
      return null;
    } on PlatformException catch (e) {
      if (e.code == 'not_installed') return tr('고른 음악 앱이 이 폰에 없어요. 마이페이지에서 음악 앱을 바꿔 주세요.');
      return tr('이 곡을 틀어 줄 음악 앱을 찾지 못했어요. 음악 앱에서 직접 재생해 주세요.');
    }
  }

  @override
  Future<void> play() => _do('play');
  @override
  Future<void> pause() => _do('pause');
  @override
  Future<void> next() => _do('next');
  @override
  Future<void> previous() => _do('previous');
  @override
  Future<void> seek(double position) =>
      _do('seek', {'positionMs': (position * 1000).round()});

  @override
  void dispose() {
    _sub?.cancel();
    _controller.close();
    MusicApp.call('stop').catchError((_) => null);
  }
}

// ─────────────────────────────── Covers (RQ-6) ───────────────────────────────

class CoverStore {
  static late Directory dir;

  /// Copies the picked (already downscaled to ≤1024 px) image into app storage. The name changes
  /// each time: reusing `<songID>.jpg` overwrote the file in place, and Flutter's image cache
  /// (keyed by path) kept showing the old cover, so "앨범 커버 수정" seemed to do nothing.
  static String? save(String sourcePath, String songID) {
    try {
      dir.createSync(recursive: true);
      final name = '$songID-${DateTime.now().millisecondsSinceEpoch}.jpg';
      File(sourcePath).copySync('${dir.path}/$name');
      return name;
    } catch (_) {
      return null;
    }
  }

  /// Writes a generated cover. The name changes each time so cached images are not reused.
  static String? saveBytes(
    Uint8List bytes,
    String songID, {
    String ext = 'png',
  }) {
    try {
      dir.createSync(recursive: true);
      final name = '$songID-${DateTime.now().millisecondsSinceEpoch}.$ext';
      File('${dir.path}/$name').writeAsBytesSync(bytes);
      return name;
    } catch (_) {
      return null;
    }
  }

  static File file(String path) => File('${dir.path}/$path');

  static void delete(String path) {
    try {
      file(path).deleteSync();
    } catch (_) {}
  }
}

// ─────────────────────────────── Storage meter / haptics ───────────────────────────────

class StorageMeter {
  static int bytes(Directory d) {
    var total = 0;
    if (!d.existsSync()) return 0;
    for (final f in d.listSync(recursive: true)) {
      if (f is File) {
        try {
          total += f.lengthSync();
        } catch (_) {}
      }
    }
    return total;
  }

  static String format(int bytes) {
    if (bytes < 1000) return '$bytes bytes';
    const units = ['KB', 'MB', 'GB'];
    var v = bytes / 1000;
    var u = 0;
    while (v >= 1000 && u < units.length - 1) {
      v /= 1000;
      u++;
    }
    return '${v.toStringAsFixed(v >= 100 ? 0 : 1)} ${units[u]}';
  }
}

// ─────────────────────────────── Quiz progress ───────────────────────────────

/// Quiz levels passed per song and the days a quiz was played. Kept in SharedPreferences, outside
/// the collection file, so the export format shared with iOS does not change.
class QuizProgress {
  final SharedPreferences prefs;
  static const _levelsKey = 'quiz.levels.v1',
      _daysKey = 'quiz.days.v1',
      _scoresKey = 'quiz.scores.v1';
  QuizProgress(this.prefs);

  Map<String, int> get _levels {
    try {
      return Map<String, int>.from(
        jsonDecode(prefs.getString(_levelsKey) ?? '{}') as Map,
      );
    } catch (_) {
      return {};
    }
  }

  int level(String songID) => _levels[songID] ?? 0;

  /// Best score (0 to 100) per song and level, for the server's quiz progress.
  Map<String, Map<int, int>> get scores {
    try {
      final raw = jsonDecode(prefs.getString(_scoresKey) ?? '{}') as Map;
      return {
        for (final e in raw.entries)
          '${e.key}': {
            for (final l in (e.value as Map).entries)
              int.parse('${l.key}'): (l.value as num).toInt(),
          },
      };
    } catch (_) {
      return {};
    }
  }

  /// Keeps [score] when it beats the stored one; returns the best score.
  int recordScore(String songID, int level, int score) {
    final m = scores;
    final best = max(score, m[songID]?[level] ?? 0);
    (m[songID] ??= {})[level] = best;
    prefs.setString(
      _scoresKey,
      jsonEncode({
        for (final e in m.entries)
          e.key: {for (final l in e.value.entries) '${l.key}': l.value},
      }),
    );
    return best;
  }

  void pass(String songID, int level) {
    final m = _levels;
    if ((m[songID] ?? 0) >= level) return;
    m[songID] = level;
    prefs.setString(_levelsKey, jsonEncode(m));
  }

  void forget(String songID) {
    final m = _levels..remove(songID);
    prefs.setString(_levelsKey, jsonEncode(m));
    final s = scores..remove(songID);
    prefs.setString(
      _scoresKey,
      jsonEncode({
        for (final e in s.entries)
          e.key: {for (final l in e.value.entries) '${l.key}': l.value},
      }),
    );
  }

  /// Days with at least one finished quiz, as yyyy-mm-dd.
  Set<String> get days => (prefs.getStringList(_daysKey) ?? const []).toSet();

  static String dayKey(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';

  void markToday() => prefs.setStringList(
    _daysKey,
    (days..add(dayKey(DateTime.now()))).toList()..sort(),
  );

  /// Consecutive days up to today (or yesterday, so the streak survives until the day ends).
  int get streak {
    final d = days;
    var day = DateTime.now();
    if (!d.contains(dayKey(day))) day = day.subtract(const Duration(days: 1));
    var n = 0;
    while (d.contains(dayKey(day))) {
      n++;
      day = day.subtract(const Duration(days: 1));
    }
    return n;
  }

  void clear() {
    prefs.remove(_levelsKey);
    prefs.remove(_daysKey);
  }
}

class Haptics {
  static void light() => HapticFeedback.lightImpact();
  static void success() => HapticFeedback.mediumImpact();
}

/// A stable id for the playing track from a media session: Spotify's bare track id (the same one
/// the Web API and App Remote use), or "package|media id" for other apps. Null without an id.
String? mediaTrackID(String? package, String? mediaId) {
  final id = mediaId?.trim() ?? '';
  if (id.isEmpty) return null;
  if (id.startsWith('spotify:track:')) {
    return id.substring('spotify:track:'.length);
  }
  return '${package ?? ''}|$id';
}
