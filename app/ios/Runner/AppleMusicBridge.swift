import Flutter
import MediaPlayer
import MusicKit
import UIKit

/// iOS side of the Dart `vinylo/media_session` channels (see lib/app/platform_services.dart,
/// classes MusicApp and MusicAppSource). Android answers the same channels with media sessions
/// (MediaSessionBridge.kt); here Apple Music is followed and controlled through MusicKit.
///
/// Methods:
/// - `hasAccess`: Apple Music (MusicKit) authorization is granted.
/// - `openAccessSettings`: shows the system permission prompt the first time, then Settings.
/// - `start` / `stop`: begin / end reporting the playing track on the event channel.
/// - `play`, `pause`, `next`, `previous`, `seek` {positionMs}, `artwork`, `playFromSearch` {query}.
/// - `libraryArtwork` {kind: playlist|album|song, id, name, artist}: a library cover as image data.
/// - `libraryLists`: playlists and albums in the user's Apple Music library.
/// - `listTracks` {kind: playlist|album, id}: the tracks of one of them.
///
/// Events (`vinylo/media_session/state`): title, artist, album, durationMs, positionMs, ageMs,
/// playing, speed, mediaId, app ("Apple Music"), canSeek, canSkip; or {none: true} when idle.
final class AppleMusicBridge: NSObject, FlutterStreamHandler {
  private static var instance: AppleMusicBridge?

  static func attach(messenger: FlutterBinaryMessenger) {
    let bridge = AppleMusicBridge()
    instance = bridge
    let methods = FlutterMethodChannel(name: "vinylo/media_session", binaryMessenger: messenger)
    methods.setMethodCallHandler { call, result in bridge.handle(call, result) }
    FlutterEventChannel(name: "vinylo/media_session/state", binaryMessenger: messenger).setStreamHandler(bridge)
  }

  private var sink: FlutterEventSink?
  private var timer: Timer?
  private var following = false

  /// What was last sent, to report only changes and drift, plus a slow heartbeat.
  private var lastKey = ""
  private var lastPlaying = false
  private var lastPosition = 0.0
  private var lastSent = Date.distantPast
  private var wasIdle = false
  /// The track last seen playing. A paused queue entry is reported only if it is this one: Apple
  /// Music keeps its last song in the queue while the user listens in Spotify or another app, and
  /// that stale entry must not show as "connected" (feedback 11/23).
  private var playedKey = ""

  private var player: SystemMusicPlayer { SystemMusicPlayer.shared }
  private var authorized: Bool { MusicAuthorization.currentStatus == .authorized }

  // MARK: Method channel

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    switch call.method {
    case "hasAccess":
      result(authorized)
    case "openAccessSettings":
      Task { @MainActor in
        if MusicAuthorization.currentStatus == .notDetermined {
          _ = await MusicAuthorization.request()
        } else if let url = URL(string: UIApplication.openSettingsURLString) {
          await UIApplication.shared.open(url)
        }
        result(nil)
      }
    case "start":
      guard authorized else {
        result(FlutterError(code: "no_access", message: "Apple Music access is not granted", details: nil))
        return
      }
      following = true
      playedKey = ""
      startTimer()
      result(nil)
    case "stop":
      following = false
      stopTimer()
      result(nil)
    case "play":
      guard requireAccess(result) else { return }
      Task { @MainActor in await self.run(result) { try await self.player.play() } }
    case "pause":
      guard requireAccess(result) else { return }
      player.pause()
      result(nil)
    case "next":
      guard requireAccess(result) else { return }
      Task { @MainActor in await self.run(result) { try await self.player.skipToNextEntry() } }
    case "previous":
      guard requireAccess(result) else { return }
      Task { @MainActor in await self.run(result) { try await self.player.skipToPreviousEntry() } }
    case "seek":
      guard requireAccess(result) else { return }
      let ms = (call.arguments as? [String: Any])?["positionMs"] as? NSNumber
      player.playbackTime = max(0, (ms?.doubleValue ?? 0) / 1000)
      result(nil)
    case "artwork":
      let title = (call.arguments as? [String: Any])?["title"] as? String
      Task { @MainActor in result(await self.artworkData(title: title)) }
    case "libraryArtwork":
      guard requireAccess(result) else { return }
      let args = call.arguments as? [String: Any] ?? [:]
      let kind = args["kind"] as? String ?? "", id = args["id"] as? String ?? ""
      let name = args["name"] as? String ?? "", artist = args["artist"] as? String ?? ""
      Task {
        let data = await self.libraryArtwork(kind: kind, id: id, name: name, artist: artist)
        await MainActor.run { result(data.map { FlutterStandardTypedData(bytes: $0) }) }
      }
    case "libraryLists":
      guard requireAccess(result) else { return }
      Task { await self.libraryLists(result) }
    case "listTracks":
      guard requireAccess(result) else { return }
      let args = call.arguments as? [String: Any] ?? [:]
      let kind = args["kind"] as? String ?? "", id = args["id"] as? String ?? ""
      Task { await self.listTracks(kind: kind, id: id, result) }
    case "playFromSearch":
      guard requireAccess(result) else { return }
      let query = ((call.arguments as? [String: Any])?["query"] as? String ?? "").trimmingCharacters(in: .whitespaces)
      Task { @MainActor in await self.playFromSearch(query, result) }
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func requireAccess(_ result: FlutterResult) -> Bool {
    if authorized { return true }
    result(FlutterError(code: "no_access", message: "Apple Music access is not granted", details: nil))
    return false
  }

  private func run(_ result: FlutterResult, _ body: () async throws -> Void) async {
    do {
      try await body()
      result(nil)
    } catch {
      result(FlutterError(code: "player_error", message: "\(error)", details: nil))
    }
  }

  /// Finds the first Apple Music catalog match and plays it in the system Music player.
  @MainActor
  private func playFromSearch(_ query: String, _ result: FlutterResult) async {
    guard !query.isEmpty else {
      result(FlutterError(code: "empty_query", message: "Empty query", details: nil))
      return
    }
    do {
      var request = MusicCatalogSearchRequest(term: query, types: [Song.self])
      request.limit = 1
      let response = try await request.response()
      guard let song = response.songs.first else {
        result(FlutterError(code: "not_found", message: "No Apple Music match", details: nil))
        return
      }
      player.queue = [song]
      try await player.play()
      result(nil)
    } catch {
      result(FlutterError(code: "player_error", message: "\(error)", details: nil))
    }
  }

  // MARK: Library (Apple Music API through MusicKit)

  /// Library artwork is often a `musicKit://` URL that only MusicKit's own views can draw; those are
  /// left out here and the app asks for them with `libraryArtwork`.
  private static func artURL(_ art: Artwork?) -> String? {
    guard let url = art?.url(width: 300, height: 300), let scheme = url.scheme, scheme.hasPrefix("http") else { return nil }
    return url.absoluteString
  }

  private static func entry(_ pairs: [(String, Any?)]) -> [String: Any] {
    var out = [String: Any]()
    for (k, v) in pairs { if let v { out[k] = v } }
    return out
  }

  private func libraryLists(_ result: @escaping FlutterResult) async {
    do {
      var playlists = MusicLibraryRequest<Playlist>()
      playlists.limit = 100
      var albums = MusicLibraryRequest<Album>()
      albums.limit = 100
      let p = try await playlists.response().items
      let a = try await albums.response().items
      let out: [String: Any] = [
        "playlists": p.map { Self.entry([("id", $0.id.rawValue), ("name", $0.name), ("subtitle", $0.curatorName), ("imageUrl", Self.artURL($0.artwork))]) },
        "albums": a.map { Self.entry([("id", $0.id.rawValue), ("name", $0.title), ("subtitle", $0.artistName), ("imageUrl", Self.artURL($0.artwork)), ("total", $0.trackCount)]) },
      ]
      await MainActor.run { result(out) }
    } catch {
      await MainActor.run { result(FlutterError(code: "library_error", message: "\(error)", details: nil)) }
    }
  }

  private func listTracks(kind: String, id: String, _ result: @escaping FlutterResult) async {
    do {
      var first: MusicItemCollection<MusicKit.Track>?
      if kind == "album" {
        var r = MusicLibraryRequest<Album>()
        r.filter(matching: \.id, equalTo: MusicItemID(id))
        first = try await r.response().items.first?.with([.tracks]).tracks
      } else {
        var r = MusicLibraryRequest<Playlist>()
        r.filter(matching: \.id, equalTo: MusicItemID(id))
        first = try await r.response().items.first?.with([.tracks]).tracks
      }
      var all = Array(first ?? [])
      var page = first
      while all.count < 300, let current = page, current.hasNextBatch, let next = try await current.nextBatch() {
        all += next
        page = next
      }
      let out = all.map { t in
        Self.entry([("id", t.id.rawValue), ("title", t.title), ("artist", t.artistName), ("album", t.albumTitle),
                    ("duration", t.duration), ("imageUrl", Self.artURL(t.artwork))])
      }
      await MainActor.run { result(out) }
    } catch {
      await MainActor.run { result(FlutterError(code: "library_error", message: "\(error)", details: nil)) }
    }
  }

  // MARK: Event channel

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink) -> FlutterError? {
    sink = events
    if following { startTimer() }
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    stopTimer()
    return nil
  }

  private func startTimer() {
    guard timer == nil else { return }
    lastKey = ""
    let t = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.poll() }
    RunLoop.main.add(t, forMode: .common)
    timer = t
    poll()
  }

  private func stopTimer() {
    timer?.invalidate()
    timer = nil
  }

  private struct Track {
    var title = ""
    var artist = ""
    var album: String?
    var duration: TimeInterval = 0
    var id = ""
  }

  /// The current queue entry: MusicKit first, the system media library for what it lacks
  /// (songs from the user's own library often have no catalog item).
  private func currentTrack() -> Track? {
    guard let entry = player.queue.currentEntry else { return nil }
    var track = Track(title: entry.title, artist: entry.subtitle ?? "", id: "\(entry.id)")
    switch entry.item {
    case .song(let song):
      track.artist = song.artistName
      track.album = song.albumTitle
      track.duration = Self.finite(song.duration ?? 0, fallback: 0)
      track.id = song.id.rawValue
    case .musicVideo(let video):
      track.artist = video.artistName
      track.duration = Self.finite(video.duration ?? 0, fallback: 0)
      track.id = video.id.rawValue
    default:
      break
    }
    if let item = MPMusicPlayerController.systemMusicPlayer.nowPlayingItem {
      if track.title.isEmpty { track.title = item.title ?? "" }
      if track.artist.isEmpty { track.artist = item.artist ?? "" }
      if track.album == nil { track.album = item.albumTitle }
      if track.duration <= 0 { track.duration = Self.finite(item.playbackDuration, fallback: 0) }
    }
    return track.title.isEmpty ? nil : track
  }

  private func poll() {
    guard following, let sink = sink else { return }
    guard authorized, let track = currentTrack() else {
      if !wasIdle {
        wasIdle = true
        lastKey = ""
        sink(["none": true])
      }
      return
    }
    let status = player.state.playbackStatus
    let playing = status == .playing || status == .seekingForward || status == .seekingBackward
    let key = "\(track.id)|\(track.title)|\(track.artist)"
    if playing {
      playedKey = key
    } else if key != playedKey {
      // Paused and never seen playing: a leftover entry, not what the user is listening to.
      if !wasIdle {
        wasIdle = true
        lastKey = ""
        sink(["none": true])
      }
      return
    }
    wasIdle = false
    // MusicKit reports NaN or infinity for time and rate when the queue has an entry that is not
    // playing yet; converting those to Int traps and kills the app, so everything is made finite first.
    let rate = Self.finite(Double(player.state.playbackRate), fallback: 1)
    let position = max(0, Self.finite(player.playbackTime, fallback: 0))
    let now = Date()

    // Where the playhead should be if nothing changed since the last report.
    let expected = lastPlaying ? lastPosition + now.timeIntervalSince(lastSent) * (lastRate == 0 ? 1 : lastRate) : lastPosition
    let changed = key != lastKey || playing != lastPlaying
    let drifted = abs(position - expected) > 0.8
    guard changed || drifted || now.timeIntervalSince(lastSent) >= 5 else { return }

    lastKey = key
    lastPlaying = playing
    lastRate = rate
    lastPosition = position
    lastSent = now
    sink([
      "title": track.title,
      "artist": track.artist,
      "album": track.album as Any,
      "durationMs": Self.millis(track.duration),
      "positionMs": Self.millis(position),
      "ageMs": 0,
      "playing": playing,
      "speed": playing ? (rate > 0 ? rate : 1) : 0,
      "mediaId": track.id,
      "app": "Apple Music",
      "canSeek": true,
      "canSkip": true,
    ])
  }

  private var lastRate = 1.0

  /// [value] when it is a usable number, otherwise [fallback] (NaN and ±infinity are not).
  private static func finite(_ value: Double, fallback: Double) -> Double {
    value.isFinite ? value : fallback
  }

  /// Seconds as whole milliseconds; never traps (0 for NaN, infinity or out-of-range values).
  private static func millis(_ seconds: Double) -> Int {
    guard seconds.isFinite, seconds > 0, seconds < 31_536_000 else { return 0 }
    return Int(seconds * 1000)
  }

  /// The playing track's cover as JPEG: the media library item first (MusicKit artwork URLs are not
  /// plain http for library songs), then MusicKit's own address. Nil when [title] is no longer the
  /// track that plays.
  @MainActor
  private func artworkData(title: String?) async -> Any? {
    if let item = MPMusicPlayerController.systemMusicPlayer.nowPlayingItem, title == nil || item.title == title,
       let data = Self.jpeg(item.artwork) {
      return FlutterStandardTypedData(bytes: data)
    }
    guard let entry = player.queue.currentEntry, title == nil || entry.title == title,
          let address = Self.artURL(entry.artwork), let data = await Self.download(address) else { return nil }
    return FlutterStandardTypedData(bytes: data)
  }

  // MARK: Library covers

  private static func jpeg(_ art: MPMediaItemArtwork?, side: CGFloat = 800) -> Data? {
    art?.image(at: CGSize(width: side, height: side))?.jpegData(compressionQuality: 0.9)
  }

  private static func download(_ address: String) async -> Data? {
    guard let url = URL(string: address),
          let (data, response) = try? await URLSession.shared.data(from: url),
          (response as? HTTPURLResponse)?.statusCode == 200, UIImage(data: data) != nil else { return nil }
    return data
  }

  /// Covers of the library lists from the Apple Music API, by id and by name; read once per run.
  private var webCovers: [String: [String: String]] = [:]

  @MainActor
  private func webCover(kind: String, id: String, name: String) async -> String? {
    if webCovers[kind] == nil {
      var found: [String: String] = [:]
      var path: String? = "/v1/me/library/\(kind)s?limit=100"
      var pages = 0
      while let p = path, pages < 5, let url = URL(string: "https://api.music.apple.com" + p) {
        path = nil
        pages += 1
        guard let response = try? await MusicDataRequest(urlRequest: URLRequest(url: url)).response(),
              let json = (try? JSONSerialization.jsonObject(with: response.data)) as? [String: Any] else { break }
        for item in json["data"] as? [[String: Any]] ?? [] {
          guard let attributes = item["attributes"] as? [String: Any],
                let art = attributes["artwork"] as? [String: Any],
                let template = art["url"] as? String, template.hasPrefix("http") else { continue }
          let address = template.replacingOccurrences(of: "{w}", with: "300").replacingOccurrences(of: "{h}", with: "300")
          if let key = item["id"] as? String { found["id:" + key] = address }
          if let title = attributes["name"] as? String, found["name:" + title] == nil { found["name:" + title] = address }
        }
        path = json["next"] as? String
      }
      if !found.isEmpty { webCovers[kind] = found }
      return found["id:" + id] ?? found["name:" + name]
    }
    return webCovers[kind]?["id:" + id] ?? webCovers[kind]?["name:" + name]
  }

  /// A cover kept in the phone's media library.
  private static func localCover(kind: String, name: String, artist: String) -> Data? {
    switch kind {
    case "playlist":
      let query = MPMediaQuery.playlists()
      query.addFilterPredicate(MPMediaPropertyPredicate(value: name, forProperty: MPMediaPlaylistPropertyName))
      for item in (query.collections?.first?.items ?? []).prefix(10) {
        if let data = jpeg(item.artwork, side: 300) { return data }
      }
      return nil
    case "album":
      let query = MPMediaQuery.albums()
      query.addFilterPredicate(MPMediaPropertyPredicate(value: name, forProperty: MPMediaItemPropertyAlbumTitle))
      let items = query.items ?? []
      let same = items.first { $0.albumArtist == artist || $0.artist == artist } ?? (artist.isEmpty ? items.first : nil)
      return jpeg(same?.artwork, side: 300)
    default:
      let query = MPMediaQuery.songs()
      query.addFilterPredicate(MPMediaPropertyPredicate(value: name, forProperty: MPMediaItemPropertyTitle))
      return jpeg((query.items ?? []).first { $0.artist == artist }?.artwork, side: 300)
    }
  }

  /// The catalog's cover of a song or an album.
  private static func catalogCover(album: Bool, name: String, artist: String) async -> Data? {
    do {
      let term = "\(artist) \(name)".trimmingCharacters(in: .whitespaces)
      let address: String?
      if album {
        var request = MusicCatalogSearchRequest(term: term, types: [Album.self])
        request.limit = 1
        address = artURL(try await request.response().albums.first?.artwork)
      } else {
        var request = MusicCatalogSearchRequest(term: term, types: [Song.self])
        request.limit = 1
        address = artURL(try await request.response().songs.first?.artwork)
      }
      guard let address else { return nil }
      return await download(address)
    } catch {
      return nil
    }
  }

  /// A library cover: Apple Music's own picture, then the one on the phone, then the catalog's. A
  /// playlist without a picture shows the cover of its first songs.
  private func libraryArtwork(kind: String, id: String, name: String, artist: String) async -> Data? {
    if kind != "song", let address = await webCover(kind: kind, id: id, name: name), let data = await Self.download(address) {
      return data
    }
    if let data = Self.localCover(kind: kind, name: name, artist: artist) { return data }
    if kind != "playlist" { return await Self.catalogCover(album: kind == "album", name: name, artist: artist) }
    var request = MusicLibraryRequest<Playlist>()
    request.filter(matching: \.id, equalTo: MusicItemID(id))
    guard let playlist = try? await request.response().items.first,
          let tracks = try? await playlist.with([.tracks]).tracks else { return nil }
    for track in tracks.prefix(3) {
      if let address = Self.artURL(track.artwork), let data = await Self.download(address) { return data }
      if let data = await Self.catalogCover(album: false, name: track.title, artist: track.artistName) { return data }
    }
    return nil
  }
}
