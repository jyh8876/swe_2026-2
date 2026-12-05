import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart' hide Route;

import '../app/app_model.dart';
import '../app/i18n.dart';
import '../app/platform_services.dart';
import '../app/theme.dart';
import '../core/lyrics.dart';
import '../core/models.dart';
import '../core/playback.dart';
import '../core/song_search.dart';
import 'components.dart';
import 'covers.dart';
import 'library.dart';
import 'spotify_library.dart';

/// FG-02 Song search. Results follow iTunes' order (the well-known recording first); songs with a
/// page on LRCLIB carry the "가사 있음" badge. Picking one opens the add screen with its title and artist; its "가사 검색" leads to the
/// LRCLIB page or the web search, where the user takes the lyrics. The app fetches no lyrics.
class SearchView extends StatefulWidget {
  final String initialQuery;
  final TrackKey? hint;
  const SearchView({super.key, required this.initialQuery, this.hint});
  @override
  State<SearchView> createState() => _SearchViewState();
}

enum _SearchTab { search, spotify }

class _SearchViewState extends State<SearchView> {
  late final _query = TextEditingController(text: widget.initialQuery);

  /// The demo song in demo mode; the shipped app has none.
  List<LyricsCandidate> demo = [];
  SongResults? results;
  bool searching = false;
  _SearchTab tab = _SearchTab.search;
  Timer? _debounce;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _query.addListener(_onQueryChanged);
    if (widget.initialQuery.isNotEmpty) _schedule();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    _query.dispose();
    super.dispose();
  }

  String _last = '';
  void _onQueryChanged() {
    if (_query.text == _last) return;
    _last = _query.text;
    setState(_schedule);
  }

  void _schedule() {
    _debounce?.cancel();
    _generation++;
    final empty = _query.text.trim().isEmpty;
    searching = !empty;
    if (empty) results = null;
    // Debounce typing.
    if (!empty) _debounce = Timer(const Duration(milliseconds: 500), _search);
  }

  Future<void> _search() async {
    _debounce?.cancel();
    final q = _query.text.trim();
    if (q.isEmpty) return;
    final gen = ++_generation;
    final model = context.readModel;
    if (!searching) setState(() => searching = true);
    final local = await model.lyricsProvider.search(q);
    // Both services are awaited, so nothing moves under the finger when the slower one answers.
    final found = await model.songSearch.search(q, duration: _hintForQuery?.duration);
    if (!mounted || gen != _generation) return;
    setState(() {
      demo = local;
      results = found;
      searching = false;
    });
  }

  /// The known track (recommendation, now playing) when the query is still the one it came with.
  TrackKey? get _hintForQuery {
    final hint = widget.hint;
    return hint != null && _query.text.trim() == widget.initialQuery.trim()
        ? hint
        : null;
  }

  void _select(SongHit h) {
    final model = context.readModel;
    final existing = model.collection.existingSong(h.trackKey);
    if (existing != null) {
      model.push(PlayerRoute(existing.id));
      return;
    }
    FocusScope.of(context).unfocus();
    model.push(AddRoute(AddSongDraft.forTrack(h.trackKey)
      ..coverURL = h.artworkURL
      ..setLyricsPage(h.lyricsPage, synced: h.synced)));
  }

  /// "직접 입력하기": empty, or the known track's names.
  void _manual() {
    final hint = _hintForQuery;
    FocusScope.of(context).unfocus();
    context.readModel.push(AddRoute(hint == null ? AddSongDraft() : AddSongDraft.forTrack(hint)));
  }

  void _setQuery(String q) {
    _query.text = q;
    _query.selection = TextSelection.collapsed(offset: q.length);
  }

  @override
  Widget build(BuildContext context) {
    final model = context.model;
    final t = context.theme;
    final spotifyLinked = model.settings.connectedSources.contains(
      SourceID.spotify,
    );
    return Scaffold(
      appBar: AppBar(title: Text(tr('노래 추가')), centerTitle: true),
      body: SafeArea(
        top: false,
        child: Column(
          children: [
            // Users without Spotify see no empty playlist tab (FG-02 note).
            // iOS: the Apple Music library (Spotify login is Android only, feedback 11/22 #4).
            if (Platform.isIOS
                ? MusicApp.supported
                : SpotifyAuth.available && (spotifyLinked || model.spotifyAuth.isConfigured))
              Padding(
                padding: const EdgeInsets.fromLTRB(0, 0, 0, 4),
                child: Row(
                  children: [
                    _tabButton(tr('검색'), _SearchTab.search),
                    _tabButton(tr('내 플레이리스트'), _SearchTab.spotify),
                  ],
                ),
              ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 8, 20, 0),
              child: Container(
                decoration: BoxDecoration(
                  color: t.surface,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: TextField(
                  controller: _query,
                  autocorrect: false,
                  autofocus: widget.initialQuery.isEmpty,
                  textInputAction: TextInputAction.search,
                  onSubmitted: (_) => _search(),
                  style: TextStyle(color: t.textPrimary),
                  decoration: InputDecoration(
                    border: InputBorder.none,
                    prefixIcon: Icon(Icons.search, color: t.textSecondary),
                    hintText: tr('제목, 아티스트 검색'),
                    hintStyle: TextStyle(color: t.textTertiary),
                    suffixIcon: _query.text.isEmpty
                        ? null
                        : IconButton(
                            tooltip: tr('지우기'),
                            icon: Icon(
                              Icons.cancel,
                              color: t.textTertiary,
                              size: 20,
                            ),
                            onPressed: () => _setQuery(''),
                          ),
                    contentPadding: const EdgeInsets.symmetric(vertical: 14),
                  ),
                ),
              ),
            ),
            Expanded(child: _content()),
            Divider(
              height: 1,
              thickness: 1,
              color: t.stroke.withValues(alpha: 0.6),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
              child: Column(
                children: [
                  Text(
                    tr('원하는 노래가 없다면, 직접 추가할 수 있어요.'),
                    style: TextStyle(fontSize: 13, color: t.textTertiary),
                  ),
                  const SizedBox(height: 10),
                  SecondaryButton(
                    tr('직접 입력하기'),
                    icon: Icons.edit_outlined,
                    onPressed: _manual,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _tabButton(String title, _SearchTab value) {
    final t = context.theme;
    final on = tab == value;
    return Expanded(
      child: InkWell(
        onTap: () => setState(() => tab = value),
        child: Column(
          children: [
            const SizedBox(height: 4),
            Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 14,
                color: on ? t.textPrimary : t.textSecondary,
              ),
            ),
            const SizedBox(height: 8),
            Container(height: on ? 2 : 1, color: on ? t.textPrimary : t.stroke),
          ],
        ),
      ),
    );
  }

  Widget _content() {
    final model = context.model;
    if (tab == _SearchTab.spotify) return _spotifyPlaylists();
    if (_query.text.trim().isEmpty) {
      // Suggestions before searching: easy songs, popular songs and more.
      return SingleChildScrollView(
        padding: const EdgeInsets.only(top: 8, bottom: 20),
        child: CuratedShelvesView(
          shelves: model.shelves,
          onSelect: (e, _) => _setQuery('${e.title} ${e.artist}'),
        ),
      );
    }
    final r = results;
    if (searching || r == null) return const Center(child: CircularProgressIndicator());
    if (r.isEmpty && demo.isEmpty) {
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(
              r.failed ? tr('검색하지 못했어요. 인터넷 연결을 확인해 주세요.') : tr('검색 결과가 없어요.\n영어 제목으로 검색하거나 직접 입력해 주세요.'),
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: 14, height: 1.5, color: context.theme.textSecondary),
            ),
            if (r.failed) TextButton(onPressed: _search, child: Text(tr('다시 시도'))),
          ]),
        ),
      );
    }
    return ListView(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: const EdgeInsets.symmetric(vertical: 8),
      children: [
        for (final c in demo) _demoRow(c),
        for (final h in r.hits) _hitRow(h),
      ],
    );
  }

  /// The user's Spotify playlists, saved albums and liked songs, with cover art.
  Widget _spotifyPlaylists() => const SpotifyLibraryPanel();

  Widget _hitRow(SongHit h) {
    final t = context.theme;
    final owned = context.model.collection.existingSong(h.trackKey) != null;
    return InkWell(
      onTap: () => _select(h),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
        child: Row(
          children: [
            SizedBox(
              width: 48,
              height: 48,
              child: SpotifyArt(url: h.artworkURL, seed: '${h.artist}—${h.title}'),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    h.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 14, color: t.textPrimary),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    h.duration == null ? h.artist : '${h.artist} · ${h.duration!.mmss}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: t.textSecondary),
                  ),
                ],
              ),
            ),
            // Time-tagged lyrics in the theme colour, plain lyrics in grey.
            if (owned || h.lrclibID != null) ...[
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                decoration: BoxDecoration(
                  color: !owned && h.synced ? t.brand.withValues(alpha: 0.18) : t.surface,
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  owned ? tr('추가됨') : (h.synced ? tr('싱크 가사') : tr('가사 있음')),
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    color: !owned && h.synced ? t.brandInk : t.textTertiary,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _demoRow(LyricsCandidate c) {
    final t = context.theme;
    return InkWell(
      onTap: () => _selectDemo(c),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
        child: Row(
          children: [
            SizedBox(
              width: 48,
              height: 48,
              child: GeneratedCover(
                seed: '${c.artistName}—${c.trackName}',
                radius: 4,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    c.trackName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 14, color: t.textPrimary),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    '${TrackNormalizer.primaryArtist(c.artistName)} · ${(c.duration ?? 0).mmss}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: t.textSecondary),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 8),
            LyricsBadge(c.availability),
          ],
        ),
      ),
    );
  }

  void _selectDemo(LyricsCandidate c) {
    final model = context.readModel;
    final existing = model.collection.existingSong(c.trackKey);
    if (existing != null) {
      // Duplicate add → open the existing LP (RQ-6).
      model.push(PlayerRoute(existing.id));
      return;
    }
    // "No lyrics" results cannot be added without pasting (ONRQ-1) → manual add pre-filled.
    final draft = AddSongDraft.fromCandidate(c);
    if (c.availability == Availability.none) draft.lyrics = '';
    model.push(AddRoute(draft));
  }
}
