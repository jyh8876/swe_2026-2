import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/cupertino.dart' show CupertinoIcons;
import 'package:flutter/material.dart' hide Route;
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';

import '../app/i18n.dart';
import '../app/platform_services.dart';
import '../app/theme.dart';
import '../core/lyrics.dart';
import '../core/models.dart';
import 'components.dart';
import 'lyrics_import_guide_graphic.dart';

/// Opens the in-app browser (Android System WebView = Chromium, iOS WKWebView) on the web search
/// for the song's LRC. Resolves to the text the user selected on a page, or null when they close
/// it. The app never reads or extracts a page by itself (feedback 11/19 #13, option 2): only what
/// the user selects is taken, as with copy and paste.
///
/// Toolbar like KakaoTalk's in-app browser (feedback 11/22 #14): back, forward, reload and "open in
/// the browser" along the bottom. The last one is the way out when a site's bot check (Cloudflare on
/// Lyricsify) does not pass inside a web view (#3): the user copies there and pastes on return.
///
/// [page] opens that page (the song on LRCLIB) instead of the web search.
/// [plainOnly]: the [page] has plain lyrics only, so the guide says "Plain lyrics" there.
Future<String?> openLyricsBrowser(BuildContext context, {required String title, String artist = '', Uri? page, bool plainOnly = false}) {
  return Navigator.of(context, rootNavigator: true).push<String>(MaterialPageRoute(
    fullscreenDialog: true,
    builder: (_) => LyricsBrowserView(query: LyricsWebSearch.query(title: title, artist: artist), page: page, plainOnly: plainOnly),
  ));
}

class LyricsBrowserView extends StatefulWidget {
  final String query;
  final Uri? page;
  final bool plainOnly;
  const LyricsBrowserView({super.key, required this.query, this.page, this.plainOnly = false});
  @override
  State<LyricsBrowserView> createState() => _LyricsBrowserViewState();
}

class _LyricsBrowserViewState extends State<LyricsBrowserView> with SingleTickerProviderStateMixin {
  /// "가사 가져오기 가이드": closed under the address bar; tapping it lets the steps drop down one
  /// after another over the page, and any tap closes them again.
  late final AnimationController _guide = AnimationController(vsync: this, duration: const Duration(milliseconds: 520))
    ..addListener(() => setState(() {}));
  bool get _guideShown => _guide.status == AnimationStatus.forward || _guide.status == AnimationStatus.completed;
  void _toggleGuide() => _guideShown ? _guide.reverse() : _guide.forward();

  late final WebViewController _web;
  late final _bar = TextEditingController(text: widget.page?.toString() ?? widget.query);
  final _barFocus = FocusNode();
  int _progress = 0;
  bool _canBack = false, _canForward = false;

  /// The text the user has selected on the page, reported by the page as it changes.
  String _selection = '';

  /// What the page's own copy button copied (LRCLIB's "Copy as"), on LRCLIB only.
  String _copied = '';

  /// The page shown now.
  Uri? _url;
  bool get _onLrclib => _url?.host == 'lrclib.net';

  static const _safariUserAgent =
      'Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1';

  /// Reads the current selection. Polled from the app rather than reported by the page: a listener
  /// and a JavaScript channel would leave app objects in every page, including Cloudflare's bot check,
  /// which can take them for automation (feedback 11/22 #3, hypothesis 4).
  static const _readSelection =
      "JSON.stringify([window.getSelection ? String(window.getSelection()) : '', window.__vinyloCopied || ''])";

  /// On LRCLIB only (no bot check there): keeps a copy of what its "Copy as" button puts on the
  /// clipboard, so the app can offer it without reading the clipboard (iOS would ask each time).
  static const _watchCopy = '''(function () {
  var c = navigator.clipboard;
  if (window.__vinyloWatch) return;
  window.__vinyloWatch = true;
  if (c && c.writeText) {
    var write = c.writeText.bind(c);
    c.writeText = function (text) {
      window.__vinyloCopied = String(text);
      return write(text).catch(function () {});
    };
  }
  document.addEventListener('copy', function (e) {
    var el = e.target;
    window.__vinyloCopied = (el && el.value) || String(window.getSelection());
  }, true);
})()''';
  Timer? _poll;
  bool _reading = false;

  @override
  void initState() {
    super.initState();
    _web = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      // WKWebView's own user agent lacks the Version/Safari tokens, so sites with a bot check (Lyricsify)
      // fail to verify; a regular mobile Safari agent passes.
      ..setUserAgent(Platform.isIOS ? _safariUserAgent : null)
      ..setNavigationDelegate(NavigationDelegate(
        onProgress: (p) {
          if (mounted) setState(() => _progress = p);
        },
        onPageStarted: (url) {
          if (!mounted) return;
          setState(() {
            _selection = '';
            _copied = '';
            _url = Uri.tryParse(url);
          });
          if (!_barFocus.hasFocus) _bar.text = _display(url);
          _syncHistory();
        },
        onPageFinished: (_) {
          _syncHistory();
          _watch();
        },
        // Pages that change the address without loading (search results, single-page sites) would leave
        // the arrows stale, which is why they seemed not to work on Android.
        onUrlChange: (c) {
          if (mounted && c.url != null) setState(() => _url = Uri.tryParse(c.url!));
          _syncHistory();
          _watch();
        },
        onNavigationRequest: _onNavigation,
      ))
      ..loadRequest(widget.page ?? LyricsWebSearch.urlFor(widget.query));
    // iOS: swipe from the left edge for the previous page, as in Safari.
    final platform = _web.platform;
    if (platform is WebKitWebViewController) platform.setAllowsBackForwardNavigationGestures(true);
    _poll = Timer.periodic(const Duration(milliseconds: 400), (_) => _pollSelection());
  }

  Future<void> _watch() async {
    if (!_onLrclib) return;
    try {
      await _web.runJavaScript(_watchCopy);
    } catch (_) {
      // Still loading: the next page event tries again.
    }
  }

  Future<void> _pollSelection() async {
    if (_reading || !mounted) return;
    _reading = true;
    try {
      final r = await _web.runJavaScriptReturningResult(_readSelection);
      var json = r is String ? r : '$r';
      // Android returns the value JSON-encoded once more, iOS as it is.
      if (Platform.isAndroid && json.startsWith('"')) json = jsonDecode(json) as String;
      final both = (jsonDecode(json) as List).cast<String>();
      final text = both[0], copied = _onLrclib ? both[1] : '';
      if (mounted && (text != _selection || copied != _copied)) {
        setState(() {
          _selection = text;
          _copied = copied;
        });
      }
    } catch (_) {
      // Page still loading or navigating: try again on the next tick.
    } finally {
      _reading = false;
    }
  }

  @override
  void dispose() {
    _guide.dispose();
    _poll?.cancel();
    _bar.dispose();
    _barFocus.dispose();
    super.dispose();
  }

  /// Whether the page history has somewhere to go, for the arrow buttons.
  Future<void> _syncHistory() async {
    final back = await _web.canGoBack(), forward = await _web.canGoForward();
    if (mounted && (back != _canBack || forward != _canForward)) {
      setState(() {
        _canBack = back;
        _canForward = forward;
      });
    }
  }

  /// The search words on a search page, the address elsewhere.
  String _display(String url) {
    final u = Uri.tryParse(url);
    if (u == null) return url;
    if (u.host.contains('google.') && u.path == '/search') return u.queryParameters['q'] ?? url;
    return url;
  }

  Future<NavigationDecision> _onNavigation(NavigationRequest r) async {
    final u = Uri.tryParse(r.url);
    // App links (intent://, market://) would leave the app; stay on the web.
    if (u == null || (u.scheme != 'https' && u.scheme != 'http')) return NavigationDecision.prevent;
    // A file download (.lrc) cannot be shown here, and the app does not fetch it itself.
    if (u.path.toLowerCase().endsWith('.lrc')) {
      if (mounted) showMessage(context, tr('파일은 열 수 없어요. 가사가 보이는 페이지에서 선택해 주세요.'));
      return NavigationDecision.prevent;
    }
    return NavigationDecision.navigate;
  }

  int get _selectedLines => _selection.split('\n').where((l) => l.trim().isNotEmpty).length;

  /// "가사 붙여넣기" (what LRCLIB's copy button copied) or "선택한 가사 가져오기" (the selection).
  Future<void> _take() async {
    final text = (_copied.trim().isNotEmpty ? _copied : _selection).trim();
    if (text.isEmpty) return;
    Navigator.pop(context, PageLyrics.lrc(text) ?? text);
  }

  void _go(String input) {
    if (input.trim().isEmpty) return;
    _barFocus.unfocus();
    _web.loadRequest(LyricsWebSearch.urlFor(input));
  }

  Future<void> _goBack() async {
    await _web.goBack();
    _syncHistory();
  }

  Future<void> _goForward() async {
    await _web.goForward();
    _syncHistory();
  }

  /// Opens this page in the phone's browser and closes the in-app one: lyrics copied there are offered
  /// for pasting in the lyrics field on return.
  Future<void> _openOutside() async {
    final url = await _web.currentUrl();
    final u = url == null ? null : Uri.tryParse(url);
    if (u == null || !mounted) return;
    try {
      await Links.open(u);
    } catch (_) {
      if (mounted) showMessage(context, tr('브라우저를 열지 못했어요.'));
      return;
    }
    if (!mounted) return;
    showMessage(context, tr('가사를 복사해서 돌아오면 가사 칸에 붙여넣을 수 있어요.'));
    Navigator.pop(context);
  }

  /// The system back button goes back in the page history before it closes the browser.
  Future<void> _back() async {
    if (await _web.canGoBack()) {
      await _web.goBack();
    } else if (mounted) {
      Navigator.pop(context);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.theme;
    final n = _selectedLines;
    final copied = _copied.trim().isNotEmpty;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _back();
      },
      child: Scaffold(
        backgroundColor: t.background,
        appBar: AppBar(
          backgroundColor: t.background,
          titleSpacing: 0,
          leading: IconButton(tooltip: tr('닫기'), icon: const Icon(Icons.close), onPressed: () => Navigator.pop(context)),
          title: Container(
            height: 40,
            margin: const EdgeInsets.only(right: 12),
            decoration: BoxDecoration(color: t.surfaceRaised, borderRadius: BorderRadius.circular(20)),
            child: TextField(
              controller: _bar,
              focusNode: _barFocus,
              textInputAction: TextInputAction.search,
              onSubmitted: _go,
              onTap: () => _bar.selection = TextSelection(baseOffset: 0, extentOffset: _bar.text.length),
              style: TextStyle(fontSize: 14, color: t.textPrimary),
              decoration: InputDecoration(
                border: InputBorder.none,
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                prefixIcon: Icon(Icons.search, size: 18, color: t.textTertiary),
                prefixIconConstraints: const BoxConstraints(minWidth: 36),
              ),
            ),
          ),
          bottom: PreferredSize(
            preferredSize: const Size.fromHeight(2),
            child: _progress > 0 && _progress < 100
                ? LinearProgressIndicator(value: _progress / 100, minHeight: 2, color: t.brand, backgroundColor: Colors.transparent)
                : const SizedBox(height: 2),
          ),
        ),
        body: Column(children: [
          // 가사 가져오기 가이드: a bar that drops the steps down over the page.
          _guideBar(),
          Expanded(
            child: Stack(children: [
              Positioned.fill(child: WebViewWidget(controller: _web)),
              if (_guide.value > 0) ...[
                // Any tap on the page closes the guide.
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onTap: _guide.reverse,
                    child: ColoredBox(color: Colors.black.withValues(alpha: 0.18 * _guide.value)),
                  ),
                ),
                Positioned(left: 0, right: 0, top: 0, child: _guideSteps()),
              ],
            ]),
          ),
          SafeArea(
            top: false,
            child: Container(
              decoration: BoxDecoration(color: t.background, border: Border(top: BorderSide(color: t.stroke))),
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                SizedBox(
                  width: double.infinity,
                  height: 48,
                  child: FilledButton.icon(
                    onPressed: n == 0 && !copied ? null : _take,
                    style: FilledButton.styleFrom(
                      backgroundColor: t.accent,
                      foregroundColor: t.onAccent,
                      disabledBackgroundColor: t.surfaceRaised,
                      disabledForegroundColor: t.textTertiary,
                    ),
                    icon: Icon(copied ? Icons.content_paste_rounded : Icons.download_rounded, size: 18),
                    label: Text(copied
                        ? tr('가사 붙여넣기')
                        : n > 0
                            ? tr('선택한 가사 가져오기 ({0}줄)', ['$n'])
                            : _onLrclib
                                ? tr('가사를 복사해 주세요')
                                : tr('가사를 선택해 주세요')),
                  ),
                ),
                // KakaoTalk-style toolbar: evenly spaced, greyed out when there is nowhere to go.
                Row(mainAxisAlignment: MainAxisAlignment.spaceAround, children: [
                  IconButton(tooltip: tr('이전 페이지'), onPressed: _canBack ? _goBack : null, icon: const Icon(Icons.chevron_left_rounded, size: 30)),
                  IconButton(tooltip: tr('다음 페이지'), onPressed: _canForward ? _goForward : null, icon: const Icon(Icons.chevron_right_rounded, size: 30)),
                  IconButton(tooltip: tr('새로고침'), onPressed: _web.reload, icon: const Icon(Icons.refresh_rounded, size: 24)),
                  // Open in the phone's browser: Safari's compass on iOS, a globe on Android (the default
                  // browser differs from phone to phone there).
                  IconButton(
                      tooltip: tr('브라우저에서 열기'),
                      onPressed: _openOutside,
                      icon: Icon(_browserIcon, size: Platform.isIOS ? 26 : 24)),
                ]),
              ]),
            ),
          ),
        ]),
      ),
    );
  }

  /// One step of the guide: "1. [icon] words" in a pill tinted like the lyrics search chip.
  /// The page opened is the song's and it has no time tags.
  bool get _plainHere => widget.plainOnly && widget.page != null && _url?.path == widget.page!.path;

  /// The steps for this page: LRCLIB's "Copy as" menu and "Synced lyrics (LRC)" (with the icons
  /// the page shows), then the paste button below; elsewhere select the lyrics and take them.
  List<(String, IconData)> get _steps => _onLrclib
      ? [
          (tr('Copy as 누르기'), Icons.content_copy_outlined),
          // The song's own page with plain lyrics only: "T Plain lyrics" in LRCLIB's menu.
          _plainHere ? (tr('Plain lyrics 선택'), Icons.title_rounded) : (tr('Synced lyrics (LRC) 선택'), Icons.data_object),
          (tr('아래 가사 붙여넣기 누르기'), Icons.content_paste_rounded),
        ]
      : [
          (tr('가사를 길게 눌러 선택'), Icons.touch_app_outlined),
          (tr('아래 선택한 가사 가져오기 누르기'), Icons.download_rounded),
        ];

  Widget _guideBar() {
    final t = context.theme;
    final style = TextStyle(fontFamily: 'SUIT', fontSize: 14, fontWeight: FontWeight.w700, color: t.brandInk, letterSpacing: -0.28);
    return Material(
      color: Color.alphaBlend(t.brand.withValues(alpha: 0.12), t.background),
      child: InkWell(
        onTap: _toggleGuide,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 12, 10),
          child: Row(children: [
            Icon(Icons.lightbulb_outline_rounded, size: 18, color: t.brandInk),
            const SizedBox(width: 6),
            Expanded(child: Text(tr('가사 가져오기 가이드'), style: style)),
            RotationTransition(turns: Tween(begin: 0.0, end: 0.5).animate(_guide), child: Icon(Icons.expand_more_rounded, color: t.brandInk)),
          ]),
        ),
      ),
    );
  }

  /// The steps one under another, each dropping down a moment after the one above.
  Widget _guideSteps() {
    final t = context.theme;
    final steps = _steps;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
      decoration: BoxDecoration(
        color: t.background,
        border: Border(bottom: BorderSide(color: t.stroke)),
        boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.12 * _guide.value), blurRadius: 16, offset: const Offset(0, 6))],
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
        for (final (i, (text, icon)) in steps.indexed) ...[
          if (i > 0) const SizedBox(height: 8),
          _dropIn(i, steps.length + (_onLrclib ? 0 : 1), _step('${i + 1}', text, icon)),
        ],
        // Elsewhere the page can also go to the phone's browser (the bottom right button, same icon),
        // and the lyrics copied there are pasted in the lyrics field.
        if (!_onLrclib)
          _dropIn(steps.length, steps.length + 1, Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 10, 0, 6),
              child: Text(tr('또는'), style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.textTertiary)),
            ),
            _step(null, tr('브라우저에서 직접 복사해서 붙여넣기'), _browserIcon),
          ])),
      ]),
    );
  }

  /// Step [i] of [n] slides down and fades in after the ones above it.
  Widget _dropIn(int i, int n, Widget child) {
    final start = i / (n + 1) * 0.6;
    final a = CurvedAnimation(parent: _guide, curve: Interval(start, (start + 0.55).clamp(0.0, 1.0), curve: Curves.easeOutCubic));
    return FadeTransition(
      opacity: a,
      child: SlideTransition(position: Tween(begin: const Offset(0, -0.8), end: Offset.zero).animate(a), child: child),
    );
  }

  /// The "open in the browser" button's icon: Safari's compass on iOS, a globe on Android.
  static IconData get _browserIcon => Platform.isIOS ? CupertinoIcons.compass : Icons.public_rounded;

  /// One step: "1. [icon] words" in a pill tinted like the lyrics search chip ([n] null: no number).
  Widget _step(String? n, String text, IconData? icon) {
    final t = context.theme;
    final ink = t.brandInk;
    final style = TextStyle(fontFamily: 'SUIT', fontSize: 14, fontWeight: FontWeight.w700, color: ink, letterSpacing: -0.28, height: 18 / 14);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: ShapeDecoration(color: t.brand.withValues(alpha: 0.18), shape: const StadiumBorder()),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        if (n != null) ...[
          Text('$n.', style: style),
          const SizedBox(width: 5),
        ],
        if (icon != null) ...[
          Icon(icon, size: 16, color: ink),
          const SizedBox(width: 4),
        ],
        Flexible(child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis, style: style)),
      ]),
    );
  }
}

/// "가사는 어떻게 불러오나요?" (Figma 가사 불러오는 법): the how-to graphic, steps 1–3 and the
/// "LRC 가사는 무엇인가요?" box. SUIT applies to this screen only.
Future<void> showLyricsGuide(BuildContext context) =>
    Navigator.of(context, rootNavigator: true).push(MaterialPageRoute(builder: (_) => const LyricsGuideView()));

class LyricsGuideView extends StatelessWidget {
  const LyricsGuideView({super.key});

  @override
  Widget build(BuildContext context) {
    final t = context.theme;
    final base = Theme.of(context);
    TextStyle s(double size, FontWeight w, Color c, double ls, double h) =>
        TextStyle(fontSize: size, fontWeight: w, color: c, letterSpacing: ls, height: h / size);

    Widget step(int n, String title, String desc) => Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Container(
            width: 24,
            height: 24,
            alignment: Alignment.center,
            decoration: BoxDecoration(color: t.surfaceRaised, borderRadius: BorderRadius.circular(12)),
            child: Text('$n', style: s(14, FontWeight.w700, t.textSecondary, -0.28, 18)),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, style: s(16, FontWeight.w700, t.textPrimary, -0.24, 22)),
              const SizedBox(height: 4),
              Text(desc, style: s(14, FontWeight.w400, t.textTertiary, -0.21, 18)),
            ]),
          ),
        ]);

    return Theme(
      data: base.copyWith(
        textTheme: base.textTheme.apply(fontFamily: 'SUIT'),
        appBarTheme: base.appBarTheme.copyWith(
          titleTextStyle: (base.appBarTheme.titleTextStyle ?? base.textTheme.titleLarge)?.copyWith(fontFamily: 'SUIT'),
        ),
      ),
      child: Scaffold(
        appBar: AppBar(title: Text(tr('가사 불러오는 법')), centerTitle: true),
        body: ListView(padding: const EdgeInsets.fromLTRB(20, 24, 20, 24), children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(12),
            child: LyricsImportGuideGraphic(background: t.background, fontFamily: 'SUIT', translate: tr),
          ),
          const SizedBox(height: 24),
          step(1, tr('가사 검색 버튼을 눌러요'), tr('입력한 제목과 아티스트명으로 자동으로 검색해요.')),
          const SizedBox(height: 24),
          step(2, tr('가사를 웹사이트에서 복사해요'), tr('처음부터 끝까지 드래그해서 선택하거나,\n웹사이트에서 제공되는 복사 버튼을 활용해요.')),
          const SizedBox(height: 24),
          step(3, tr('가사 칸에 붙여넣어요'), tr('시간 정보가 있는 LRC 가사를 가져오면,\n노래에 맞춰 자동으로 가사가 넘어가요.')),
          const SizedBox(height: 24),
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(color: t.isDark ? t.surface : const Color(0xFFF3F4F5), borderRadius: BorderRadius.circular(12)),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(tr('LRC 가사는 무엇인가요?'), style: s(16, FontWeight.w700, t.textPrimary, -0.24, 22)),
              const SizedBox(height: 6),
              Text(tr('[00:13.04] 처럼 시간 정보가 있는 가사가 LRC 가사예요. LRC 가사가 없으면 일반 가사를 붙여넣어도 돼요.'),
                  style: s(14, FontWeight.w400, t.textSecondary, -0.21, 18)),
            ]),
          ),
        ]),
      ),
    );
  }
}


/// "곡명 – 아티스트  가사 검색 ↗": opens the in-app lyrics search for the song being typed. In the
/// brand color (as "가사 있음" in the song search) until it has been opened for these names.
class LyricsSearchChip extends StatelessWidget {
  final String title, artist;
  final VoidCallback onTap;

  /// Opened already for this title and artist: grey.
  final bool opened;
  const LyricsSearchChip({super.key, required this.title, required this.artist, required this.onTap, this.opened = false});

  @override
  Widget build(BuildContext context) {
    final t = context.theme;
    final name = [title.trim(), artist.trim()].where((x) => x.isNotEmpty).join(' - ');
    TextStyle s(Color c) => TextStyle(fontFamily: 'SUIT', fontSize: 14, fontWeight: FontWeight.w700, color: c, letterSpacing: -0.28, height: 18 / 14);
    return Align(
      alignment: Alignment.centerLeft,
      child: Material(
        color: opened ? t.surfaceRaised : t.brand.withValues(alpha: 0.18),
        shape: const StadiumBorder(),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Flexible(child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis, style: s(opened ? t.textSecondary : t.brandInk))),
              const SizedBox(width: 4),
              Text(tr('가사 검색'), style: s(opened ? t.textPrimary : t.brandInk)),
              const SizedBox(width: 4),
              Icon(Icons.north_east, size: 20, color: opened ? t.textPrimary : t.brandInk),
            ]),
          ),
        ),
      ),
    );
  }
}


/// The lyrics field of "노래 추가" and "노래·가사 수정" (Figma): "가사" with the how-to link, the lyrics
/// search chip, the 226px box with the clipboard bar inside while it is empty, and what was recognised.
class LyricsInput extends StatelessWidget {
  final TextEditingController controller;
  final bool showSearch;
  final String searchTitle, searchArtist;
  final VoidCallback onSearch, onChanged;

  /// The lyrics search was opened for these names: the chip turns grey.
  final bool searched;
  const LyricsInput({
    super.key,
    required this.controller,
    required this.showSearch,
    required this.searchTitle,
    required this.searchArtist,
    required this.onSearch,
    required this.onChanged,
    this.searched = false,
  });

  static const _info = Color(0xFF217CF9); // bg/informative/solid
  static const _placeholder = Color(0xFFB0B3BA); // fg/placeholder

  static TextStyle _s(double size, FontWeight w, Color c, double ls, double h) =>
      TextStyle(fontFamily: 'SUIT', fontSize: size, fontWeight: w, color: c, letterSpacing: ls, height: h / size);

  Future<void> _paste() async {
    final text = (await Clipboard.getData(Clipboard.kTextPlain))?.text?.trim() ?? '';
    if (text.isEmpty) return;
    controller.text = PageLyrics.lrc(text) ?? text;
    onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final t = context.theme;
    final hasLyrics = controller.text.trim().isNotEmpty;
    // Timestamps such as [00:13.04] are recognised by themselves; no switch to set.
    final type = hasLyrics ? LRCParser.parse(controller.text).type : null;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
          Text(tr('가사'), style: _s(12, FontWeight.w700, t.textTertiary, -0.24, 16)),
          InkWell(
            onTap: () => showLyricsGuide(context),
            child: Text(tr('가사는 어떻게 불러오나요?'),
                style: _s(12, FontWeight.w700, t.textPrimary, -0.24, 16).copyWith(decoration: TextDecoration.underline)),
          ),
        ]),
        const SizedBox(height: 6),
        if (showSearch) ...[
          LyricsSearchChip(title: searchTitle, artist: searchArtist, onTap: onSearch, opened: searched),
          const SizedBox(height: 6),
        ],
        Container(
          height: 226,
          decoration: BoxDecoration(border: Border.all(color: t.stroke), borderRadius: BorderRadius.circular(10)),
          child: Column(children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.all(12),
                child: TextField(
                  controller: controller,
                  expands: true,
                  maxLines: null,
                  minLines: null,
                  textAlignVertical: TextAlignVertical.top,
                  autocorrect: false,
                  onChanged: (_) => onChanged(),
                  style: _s(14, FontWeight.w400, t.textPrimary, -0.21, 18),
                  decoration: InputDecoration(
                    isDense: true,
                    filled: false,
                    contentPadding: EdgeInsets.zero,
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    hintText: tr('이곳에 가사를 붙여넣어 주세요.'),
                    hintStyle: _s(14, FontWeight.w400, _placeholder, -0.21, 18),
                  ),
                ),
              ),
            ),
            if (!hasLyrics)
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 0, 8, 4),
                child: InkWell(
                  onTap: _paste,
                  child: Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(border: Border(top: BorderSide(color: t.stroke))),
                    child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                      Icon(Icons.content_paste_rounded, size: 18, color: t.textPrimary),
                      const SizedBox(width: 4),
                      Text(tr('클립보드에서 붙여넣기'), style: _s(14, FontWeight.w700, t.textPrimary, -0.28, 18)),
                    ]),
                  ),
                ),
              ),
          ]),
        ),
        if (type != null) ...[
          const SizedBox(height: 6),
          Row(children: [
            const Icon(Icons.check, size: 16, color: _info),
            const SizedBox(width: 2),
            Text(type == LyricsType.synced ? tr('싱크 가사를 인식했어요') : tr('가사를 인식했어요'),
                style: _s(12, FontWeight.w700, _info, -0.24, 16)),
          ]),
        ],
      ]);
  }
}
