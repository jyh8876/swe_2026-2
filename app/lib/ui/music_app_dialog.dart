import 'dart:math';

import 'package:flutter/material.dart';

import '../app/app_model.dart';
import '../app/i18n.dart';
import '../app/theme.dart';
import '../core/models.dart';
import '../core/music_service.dart';
import 'music_service_picker.dart';

const _logo = 'assets/brand/vinylo_logo.png';

/// iOS without Apple Music: the lyrics opened from the home, but Vinylo can't start the song in
/// another app. Two choices: the song is already on ("이미 듣고 있어요"), or open it in the user's
/// music app ("○○에서 틀고 올래요": its search for the song, so one tap plays it there).
Future<void> showMusicAppDialog(BuildContext context, Song song) => showDialog<void>(
      context: context,
      useRootNavigator: true,
      barrierColor: const Color(0x8C000000),
      builder: (_) => _MusicAppDialog(song: song),
    );

class _MusicAppDialog extends StatelessWidget {
  final Song song;
  const _MusicAppDialog({required this.song});

  /// Closed first, so the lyrics are what the user comes back to. Without a chosen app the user
  /// picks one first (and keeps it).
  Future<void> _open(BuildContext context) async {
    final model = context.readModel;
    final root = Navigator.of(context, rootNavigator: true);
    Navigator.of(context).pop();
    if (model.musicService == null) {
      await showMusicServicePicker(root.context);
      if (model.musicService == null) return;
    }
    await model.openInMusicService(song, model.musicService!);
  }

  @override
  Widget build(BuildContext context) {
    final t = context.theme;
    final service = context.model.musicService;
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
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(20, 30, 20, 18),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              ExcludeSemantics(child: Center(child: FittedBox(fit: BoxFit.scaleDown, child: _ReturnGraphic(service: service)))),
              const SizedBox(height: 18),
              Text(tr('음악 앱에서 노래를 틀면\n가사가 따라와요'), textAlign: TextAlign.center, style: suit(17, FontWeight.w700, t.textPrimary, 1.4)),
              const SizedBox(height: 20),
              FilledButton(
                onPressed: () => _open(context),
                style: FilledButton.styleFrom(
                  backgroundColor: t.accent,
                  foregroundColor: t.onAccent,
                  minimumSize: const Size.fromHeight(50),
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  shape: const StadiumBorder(),
                ),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  if (service != null) ...[MusicServiceIcon(service, size: 22), const SizedBox(width: 8)],
                  Flexible(
                    child: Text(service == null ? tr('음악 앱에서 틀고 올래요') : tr('{0}에서 틀고 올래요', [tr(service.label)]),
                        textAlign: TextAlign.center, style: suit(15, FontWeight.w700, t.onAccent)),
                  ),
                ]),
              ),
              const SizedBox(height: 8),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(),
                style: FilledButton.styleFrom(
                  backgroundColor: t.surfaceRaised,
                  foregroundColor: t.textPrimary,
                  minimumSize: const Size.fromHeight(50),
                  shape: const StadiumBorder(),
                ),
                child: Text(tr('이미 듣고 있어요'), style: suit(15, FontWeight.w700, t.textPrimary)),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

/// Two screens, the music app behind and Vinylo in front, with an arrow coming back to Vinylo.
class _ReturnGraphic extends StatelessWidget {
  final MusicService? service;
  const _ReturnGraphic({this.service});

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
          if (service != null)
            MusicServiceIcon(service!, size: 24)
          else ...[
            const MusicServiceIcon(MusicService.spotify, size: 24),
            const SizedBox(width: 10),
            const MusicServiceIcon(MusicService.youtubeMusic, size: 24),
          ],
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
