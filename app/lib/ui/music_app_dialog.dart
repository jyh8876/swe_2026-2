import 'dart:math';

import 'package:flutter/material.dart';

import '../app/app_model.dart';
import '../app/i18n.dart';
import '../app/platform_services.dart';
import '../app/theme.dart';
import '../core/models.dart';

const _logo = 'assets/brand/vinylo_logo.png';

/// Music apps the dialog links to. The app can't control them on iOS: it only opens their search
/// for the song, and the user comes back by themselves.
enum _MusicSite {
  spotify('Spotify', 'assets/brand/spotify_icon_green.png'),
  youtubeMusic('YouTube Music', 'assets/brand/youtube_music_icon.png');

  final String label;
  final String icon;
  const _MusicSite(this.label, this.icon);

  Uri search(String query) => switch (this) {
        spotify => Uri.parse('https://open.spotify.com/search/results/${Uri.encodeComponent(query)}'),
        youtubeMusic => Uri.parse('https://music.youtube.com/search?q=${Uri.encodeComponent(query)}'),
      };
}

/// iOS without Apple Music: asks the user to play [song] in their music app and come back.
Future<void> showMusicAppDialog(BuildContext context, Song song) => showDialog<void>(
      context: context,
      useRootNavigator: true,
      barrierColor: const Color(0x8C000000),
      builder: (_) => _MusicAppDialog(song: song),
    );

class _MusicAppDialog extends StatelessWidget {
  final Song song;
  const _MusicAppDialog({required this.song});

  Future<void> _open(BuildContext context, _MusicSite site) async {
    final model = context.readModel;
    final url = site.search(model.searchQuery(song));
    // Closed first, so the player is what the user comes back to.
    Navigator.of(context).pop();
    try {
      await Links.open(url);
    } catch (_) {
      model.showBanner(AppBanner(tr('음악 앱을 열지 못했어요. 음악 앱에서 직접 검색해 주세요.')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.theme;
    TextStyle suit(double size, FontWeight weight, Color color, [double? height]) =>
        TextStyle(fontFamily: 'SUIT', fontSize: size, fontWeight: weight, height: height, color: color);
    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      backgroundColor: t.isDark ? t.surface : t.background,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400),
        child: SizedBox(
          width: double.infinity,
          child: Stack(children: [
            SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(20, 22, 20, 18),
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                const SizedBox(height: 24),
                const ExcludeSemantics(child: Center(child: FittedBox(fit: BoxFit.scaleDown, child: _ReturnGraphic()))),
                const SizedBox(height: 18),
                Text(tr('음악 앱에서 노래를 재생하고\nVinylo로 돌아오세요'),
                    textAlign: TextAlign.center, style: suit(17, FontWeight.w700, t.textPrimary, 1.4)),
                const SizedBox(height: 20),
                for (final site in _MusicSite.values) ...[
                  if (site != _MusicSite.values.first) const SizedBox(height: 8),
                  FilledButton(
                    onPressed: () => _open(context, site),
                    style: FilledButton.styleFrom(
                      backgroundColor: t.surfaceRaised,
                      foregroundColor: t.textPrimary,
                      minimumSize: const Size.fromHeight(48),
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                      shape: const StadiumBorder(),
                    ),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      Image.asset(site.icon, width: 20, height: 20),
                      const SizedBox(width: 8),
                      Flexible(child: Text(tr('{0}에서 듣기', [site.label]), textAlign: TextAlign.center, style: suit(15, FontWeight.w700, t.textPrimary))),
                    ]),
                  ),
                ],
                const SizedBox(height: 12),
                Text(tr('다른 음악 앱에서 재생해도 돼요'), textAlign: TextAlign.center, style: suit(13, FontWeight.w400, t.textTertiary, 1.5)),
              ]),
            ),
            Positioned(
              top: 6,
              right: 6,
              child: IconButton(
                tooltip: tr('닫기'),
                onPressed: () => Navigator.of(context).pop(),
                constraints: const BoxConstraints.tightFor(width: 44, height: 44),
                padding: EdgeInsets.zero,
                icon: CustomPaint(size: const Size.square(24), painter: _ClosePainter(t.textSecondary)),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

/// Two screens, the music app behind and Vinylo in front, with an arrow coming back to Vinylo.
class _ReturnGraphic extends StatelessWidget {
  const _ReturnGraphic();

  @override
  Widget build(BuildContext context) {
    final t = context.theme;
    final dark = t.isDark;
    final notch = dark ? const Color(0xFF555D6D) : const Color(0xFFD1D3D8);
    const corners = BorderRadius.vertical(top: Radius.circular(18));

    Widget bar(double width, double above) => Container(
        width: width,
        height: 6,
        margin: EdgeInsets.only(top: above),
        decoration: BoxDecoration(color: t.stroke, borderRadius: BorderRadius.circular(3)));

    Widget screen(List<Widget> children) => Padding(
          padding: const EdgeInsets.fromLTRB(10, 7, 10, 0),
          child: Column(children: [
            Container(width: 32, height: 9, decoration: BoxDecoration(color: notch, borderRadius: BorderRadius.circular(5))),
            const SizedBox(height: 10),
            ...children,
          ]),
        );

    final musicApp = Container(
      width: 96,
      height: 150,
      decoration: BoxDecoration(color: dark ? t.background : t.surface, borderRadius: corners),
      child: screen([
        Row(mainAxisAlignment: MainAxisAlignment.center, children: [
          Image.asset(_MusicSite.spotify.icon, width: 24, height: 24),
          const SizedBox(width: 10),
          Image.asset(_MusicSite.youtubeMusic.icon, width: 24, height: 24),
        ]),
        bar(60, 10),
        const SizedBox(height: 9),
        CustomPaint(size: const Size.square(26), painter: _PlayPainter(t.textPrimary, dark ? t.surface : t.background)),
      ]),
    );

    final vinylo = Container(
      width: 116,
      height: 150,
      decoration: const BoxDecoration(
        borderRadius: corners,
        boxShadow: [BoxShadow(color: Color(0x24000000), offset: Offset(6, 0), blurRadius: 18)],
      ),
      child: CustomPaint(
        painter: _FrontScreenPainter(dark ? t.surfaceRaised : t.background, t.stroke),
        child: screen([
          Image.asset(_logo, width: 24, height: 24),
          bar(72, 10),
          bar(52, 7),
          bar(64, 7),
        ]),
      ),
    );

    return SizedBox(
      width: 279,
      height: 148,
      child: Stack(clipBehavior: Clip.none, children: [
        // Both screens fade out towards the bottom.
        Positioned(
          left: 0,
          top: 0,
          width: 279,
          height: 152,
          child: ShaderMask(
            blendMode: BlendMode.dstIn,
            shaderCallback: (rect) => const LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Colors.black, Colors.black, Colors.transparent],
              stops: [0, 0.72, 0.98],
            ).createShader(rect),
            child: ClipRect(
              child: Stack(children: [
                Positioned(left: 150, top: 6, child: Transform.rotate(angle: 9 * pi / 180, child: musicApp)),
                Positioned(left: 48, top: 16, child: Transform.rotate(angle: -4 * pi / 180, child: vinylo)),
              ]),
            ),
          ),
        ),
        Positioned(left: 131, top: -19, child: CustomPaint(size: const Size(36, 18), painter: _ReturnArrowPainter(t.textPrimary))),
      ]),
    );
  }
}

Paint _line(Color color, double width) => Paint()
  ..color = color
  ..style = PaintingStyle.stroke
  ..strokeWidth = width
  ..strokeCap = StrokeCap.round
  ..strokeJoin = StrokeJoin.round;

class _ReturnArrowPainter extends CustomPainter {
  final Color color;
  const _ReturnArrowPainter(this.color);

  @override
  void paint(Canvas canvas, Size size) => canvas.drawPath(
      Path()
        ..moveTo(32, 14)
        ..cubicTo(27, 4, 14, 2, 5, 11)
        ..moveTo(5.4, 5)
        ..lineTo(5, 11)
        ..lineTo(11, 11.4),
      _line(color, 2.4));

  @override
  bool shouldRepaint(_ReturnArrowPainter old) => old.color != color;
}

class _ClosePainter extends CustomPainter {
  final Color color;
  const _ClosePainter(this.color);

  @override
  void paint(Canvas canvas, Size size) {
    final paint = _line(color, 2);
    canvas.drawLine(const Offset(6, 6), const Offset(18, 18), paint);
    canvas.drawLine(const Offset(18, 6), const Offset(6, 18), paint);
  }

  @override
  bool shouldRepaint(_ClosePainter old) => old.color != color;
}

class _PlayPainter extends CustomPainter {
  final Color circle;
  final Color triangle;
  const _PlayPainter(this.circle, this.triangle);

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawCircle(size.center(Offset.zero), size.width / 2, Paint()..color = circle);
    canvas.drawPath(
        Path()
          ..moveTo(10, 7)
          ..lineTo(19, 13)
          ..lineTo(10, 19)
          ..close(),
        Paint()..color = triangle);
  }

  @override
  bool shouldRepaint(_PlayPainter old) => old.circle != circle || old.triangle != triangle;
}

/// The front screen's fill and its outline, which is open at the bottom.
class _FrontScreenPainter extends CustomPainter {
  final Color fill;
  final Color outline;
  const _FrontScreenPainter(this.fill, this.outline);

  @override
  void paint(Canvas canvas, Size size) {
    const r = Radius.circular(18);
    canvas.drawRRect(RRect.fromRectAndCorners(Offset.zero & size, topLeft: r, topRight: r), Paint()..color = fill);
    const inner = Radius.circular(17.5);
    canvas.drawPath(
        Path()
          ..moveTo(0.5, size.height)
          ..lineTo(0.5, 18)
          ..arcToPoint(const Offset(18, 0.5), radius: inner)
          ..lineTo(size.width - 18, 0.5)
          ..arcToPoint(Offset(size.width - 0.5, 18), radius: inner)
          ..lineTo(size.width - 0.5, size.height),
        Paint()
          ..color = outline
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1);
  }

  @override
  bool shouldRepaint(_FrontScreenPainter old) => old.fill != fill || old.outline != outline;
}
