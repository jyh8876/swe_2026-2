import 'dart:ui' show Color;

/// The music app the user mostly listens with (My page → 주로 쓰는 음악 앱, onboarding).
///
/// - Android: songs started from Vinylo go to this app (its play-from-search request).
/// - iOS: Apple Music is played by Vinylo itself (MusicKit); any other app is opened on the song's
///   search, where the user taps it once.
/// - Kept on the server for signed-in users (`musicApp` on the profile), by [id].
enum MusicService {
  youtubeMusic('youtube_music', 'YouTube Music', 'com.google.android.apps.youtube.music', Color(0xFFFF0000), asset: 'assets/brand/youtube_music_icon.png'),
  spotify('spotify', 'Spotify', 'com.spotify.music', Color(0xFF1ED760), asset: 'assets/brand/spotify_icon_green.png'),
  melon('melon', '멜론', 'com.iloen.melon', Color(0xFF00CD3C), asset: 'assets/brand/melon_icon.png'),
  appleMusic('apple_music', 'Apple Music', 'com.apple.android.music', Color(0xFFFA2D48), asset: 'assets/brand/apple_music_icon.png'),
  genie('genie', '지니뮤직', 'com.ktmusic.geniemusic', Color(0xFF2F80ED)),
  flo('flo', 'FLO', 'skplanet.musicmate', Color(0xFF3F3FFF)),
  soundcloud('soundcloud', 'SoundCloud', 'com.soundcloud.android', Color(0xFFFF5500), asset: 'assets/brand/soundcloud_icon.png');

  /// Stored in the settings and on the server.
  final String id;

  /// The app's name; Korean apps are named in Korean (translated with `tr`).
  final String label;
  final String androidPackage;

  /// Brand colour, for the letter badge when there is no icon file.
  final Color color;
  final String? asset;
  const MusicService(this.id, this.label, this.androidPackage, this.color, {this.asset});

  static MusicService? byId(String? id) => MusicService.values.where((s) => s.id == id).firstOrNull;

  /// The big choices for the user's country (KR, or the app in Korean: Korean apps first); every
  /// other app is under "기타". Other countries get their own lists before Vinylo is sold there.
  static (List<MusicService>, List<MusicService>) choices(String? country, {String? language}) {
    final korea = country?.toUpperCase() == 'KR' || language == 'ko';
    final main = korea ? [youtubeMusic, spotify, melon, appleMusic] : [spotify, appleMusic, youtubeMusic, soundcloud];
    final order = korea ? [genie, flo, soundcloud] : [youtubeMusic, melon, genie, flo];
    return (main, [for (final s in order) if (!main.contains(s)) s]);
  }

  /// Where the song's search opens in this app on iOS. Spotify's and YouTube Music's links open
  /// the app on the results; Apple Music's and SoundCloud's web addresses open their apps when
  /// installed. Null: no search link is known (Melon, Genie, FLO); see [appLink] and [webSearch].
  Uri? searchLink(String query) => switch (this) {
        spotify => Uri.parse('spotify:search:${Uri.encodeComponent(query)}'),
        youtubeMusic => Uri.https('music.youtube.com', '/search', {'q': query}),
        appleMusic => Uri.https('music.apple.com', '/search', {'term': query}),
        soundcloud => Uri.https('soundcloud.com', '/search', {'q': query}),
        _ => null,
      };

  /// Opens the app itself (no search): the song's name is on the clipboard for the user to paste.
  /// From community lists, not the services' documentation: to be checked on a phone.
  Uri? get appLink => switch (this) {
        melon => Uri.parse('meloniphone://'),
        genie => Uri.parse('ktolleh00167://'),
        flo => Uri.parse('flomobile://'),
        _ => null,
      };

  /// The service's web search, when the app does not open.
  Uri webSearch(String query) => switch (this) {
        spotify => Uri.parse('https://open.spotify.com/search/results/${Uri.encodeComponent(query)}'),
        youtubeMusic => Uri.https('music.youtube.com', '/search', {'q': query}),
        appleMusic => Uri.https('music.apple.com', '/search', {'term': query}),
        soundcloud => Uri.https('soundcloud.com', '/search', {'q': query}),
        melon => Uri.https('m2.melon.com', '/search/index.htm', {'kwd': query}),
        genie => Uri.https('www.genie.co.kr', '/search/searchMain', {'query': query}),
        flo => Uri.https('www.music-flo.com', '/search/all', {'keyword': query}),
      };
}
