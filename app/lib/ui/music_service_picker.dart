import 'package:flutter/material.dart';

import '../app/app_model.dart';
import '../app/i18n.dart';
import '../app/theme.dart';
import '../core/music_service.dart';

/// A music app's round icon: its logo file when the app ships one, else its first letter (or a
/// note for Apple Music, a cloud for SoundCloud) on the brand colour.
class MusicServiceIcon extends StatelessWidget {
  final MusicService service;
  final double size;
  const MusicServiceIcon(this.service, {super.key, this.size = 40});

  @override
  Widget build(BuildContext context) {
    final asset = service.asset;
    // Round like the Spotify and YouTube Music logos, whatever shape the file has.
    if (asset != null) return ClipOval(child: Image.asset(asset, width: size, height: size, fit: BoxFit.cover));
    final glyph = switch (service) {
      MusicService.appleMusic => Icon(Icons.music_note_rounded, color: Colors.white, size: size * 0.58),
      MusicService.soundcloud => Icon(Icons.cloud_rounded, color: Colors.white, size: size * 0.58),
      _ => Text(service == MusicService.flo ? 'F' : service.label.characters.first,
          style: TextStyle(color: Colors.white, fontSize: size * 0.42, fontWeight: FontWeight.w800, height: 1)),
    };
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(color: service.color, shape: BoxShape.circle),
      child: glyph,
    );
  }
}

/// "주로 쓰는 음악 앱": the big choices for the country, the others under "기타". The chosen one is
/// ringed in the theme colour; tapping it again clears the choice.
class MusicServiceChooser extends StatefulWidget {
  final MusicService? value;
  final ValueChanged<MusicService?> onChanged;
  const MusicServiceChooser({super.key, required this.value, required this.onChanged});
  @override
  State<MusicServiceChooser> createState() => _MusicServiceChooserState();
}

class _MusicServiceChooserState extends State<MusicServiceChooser> {
  late bool _more = widget.value != null && context.readModel.musicServiceChoices.$2.contains(widget.value);

  @override
  Widget build(BuildContext context) {
    final t = context.theme;
    final (main, more) = context.model.musicServiceChoices;
    Widget tile(MusicService s, {double icon = 48}) {
      final on = widget.value == s;
      return Semantics(
        button: true,
        selected: on,
        label: tr(s.label),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: () => widget.onChanged(on ? null : s),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Container(
                padding: const EdgeInsets.all(3),
                decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: on ? t.brandInk : Colors.transparent, width: 2.5)),
                child: MusicServiceIcon(s, size: icon),
              ),
              const SizedBox(height: 6),
              Text(tr(s.label),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 12, fontWeight: on ? FontWeight.w700 : FontWeight.w500, color: on ? t.brandInk : t.textSecondary)),
            ]),
          ),
        ),
      );
    }

    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [for (final s in main) Expanded(child: tile(s))]),
      if (more.isNotEmpty) ...[
        TextButton.icon(
          onPressed: () => setState(() => _more = !_more),
          icon: Icon(_more ? Icons.expand_less_rounded : Icons.expand_more_rounded, color: t.textSecondary),
          label: Text(tr('기타'), style: TextStyle(color: t.textSecondary)),
        ),
        if (_more) Row(children: [for (final s in more) Expanded(child: tile(s, icon: 40)), for (var i = more.length; i < main.length; i++) const Spacer()]),
      ],
    ]);
  }
}

/// My page → 주로 쓰는 음악 앱: the chooser in a bottom sheet.
Future<void> showMusicServicePicker(BuildContext context) => showModalBottomSheet<void>(
      context: context,
      useRootNavigator: true,
      showDragHandle: true,
      backgroundColor: context.theme.background,
      builder: (context) {
        final model = context.model;
        final t = context.theme;
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text(tr('주로 쓰는 음악 앱'), style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: t.textPrimary)),
              const SizedBox(height: 4),
              Text(tr('앨범을 누르면 이 앱에서 노래를 틀어요'), style: TextStyle(fontSize: 13, color: t.textTertiary)),
              const SizedBox(height: 12),
              MusicServiceChooser(
                value: model.musicService,
                onChanged: (s) {
                  model.setMusicService(s);
                  if (s != null) Navigator.of(context).pop();
                },
              ),
            ]),
          ),
        );
      },
    );
