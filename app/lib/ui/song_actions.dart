import 'package:flutter/material.dart';

import '../app/account.dart';
import '../app/app_model.dart';
import '../app/i18n.dart';
import '../app/platform_services.dart';
import '../app/theme.dart';
import '../core/lyrics.dart';
import '../core/models.dart';
import '../core/quiz.dart';
import 'components.dart';
import 'cover_select.dart';
import 'lyrics_browser.dart';
import 'quiz.dart';

// Song settings shared by the library's long-press menu and the player's menu (Notion 11/19):
// edit song, change cover, retranslate, report the AI translation, sync, quiz this song.

/// Opens the quiz at the next level not yet passed (the last level once all are passed).
void openSongQuiz(BuildContext context, Song song) {
  final level = context.readModel.quiz.level(song.id);
  openQuiz(context, song.id, level >= QuizBuilder.levels ? QuizBuilder.levels : level + 1);
}

/// "앨범 커버 수정": the same "커버 이미지 추가" screen as when adding a song (album cover,
/// gallery, Pinterest, default covers), saved with "저장".
Future<void> showCoverPicker(BuildContext context, Song song) => Navigator.of(context, rootNavigator: true).push(MaterialPageRoute(
    builder: (_) => CoverSelectView(
        draft: AddSongDraft()
          ..title = song.title
          ..artist = song.artist
          ..album = song.album,
        songID: song.id)));

/// Song edit (Figma "가사 수정", 249:2145): title, artist, lyrics and translation language on one
/// screen, saved with "수정 완료". Unchanged lines keep their translations and saved state.
Future<void> showEditSong(BuildContext context, Song song) =>
    Navigator.of(context, rootNavigator: true).push(MaterialPageRoute(builder: (_) => EditSongView(song: song)));

class EditSongView extends StatefulWidget {
  final Song song;
  const EditSongView({super.key, required this.song});
  @override
  State<EditSongView> createState() => _EditSongViewState();
}

class _EditSongViewState extends State<EditSongView> {
  late final _title = TextEditingController(text: widget.song.title);
  late final _artist = TextEditingController(text: widget.song.artist);
  late final _lyrics = TextEditingController(text: LRCParser.format(context.readModel.collection.linesFor(widget.song.id)));
  late String? _target = widget.song.targetLanguage;

  @override
  void dispose() {
    _title.dispose();
    _artist.dispose();
    _lyrics.dispose();
    super.dispose();
  }

  /// In-app browser on the LRC search; what the user takes there replaces the lyrics field.
  /// The title and artist the lyrics search was last opened for.
  String? _searchedFor;
  String get _names => '${_title.text.trim()}|${_artist.text.trim()}';

  Future<void> _searchWeb() async {
    setState(() => _searchedFor = _names);
    final lyrics = await openLyricsBrowser(context, title: _title.text, artist: _artist.text);
    if (!mounted || lyrics == null || lyrics.trim().isEmpty) return;
    setState(() => _lyrics.text = lyrics.trim());
  }

  bool get _valid => _title.text.trim().isNotEmpty && _artist.text.trim().isNotEmpty && _lyrics.text.trim().isNotEmpty;

  @override
  Widget build(BuildContext context) {
    final model = context.model;
    return Scaffold(
      appBar: AppBar(title: Text(tr('노래·가사 수정')), centerTitle: true),
      body: ListView(padding: const EdgeInsets.all(20), children: [
        SectionLabel(tr('제목')),
        const SizedBox(height: 8),
        OutlinedField(controller: _title, hint: tr('제목'), onChanged: (_) => setState(() {})),
        const SizedBox(height: 18),
        SectionLabel(tr('아티스트')),
        const SizedBox(height: 8),
        OutlinedField(controller: _artist, hint: tr('아티스트'), onChanged: (_) => setState(() {})),
        const SizedBox(height: 18),
        LyricsInput(
          controller: _lyrics,
          showSearch: _title.text.trim().isNotEmpty || _artist.text.trim().isNotEmpty,
          searchTitle: _title.text,
          searchArtist: _artist.text,
          onSearch: _searchWeb,
          searched: _searchedFor == _names,
          onChanged: () => setState(() {}),
        ),
        const SizedBox(height: 18),
        SectionLabel(tr('번역 언어')),
        const SizedBox(height: 8),
        LanguageSelectField(value: _target, appTarget: model.target, onChanged: (v) => setState(() => _target = v)),
      ]),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 12),
          child: PrimaryButton(tr('수정 완료'), onPressed: _valid ? _save : null),
        ),
      ),
    );
  }

  Future<void> _save() async {
    FocusScope.of(context).unfocus();
    final model = context.readModel;
    final id = widget.song.id;
    final lyricsChanged = _lyrics.text.trim() != LRCParser.format(model.collection.linesFor(id)).trim();
    var all = false;
    if (lyricsChanged) {
      // Changed lines are translated again anyway; the whole song only when the user wants it.
      final choice = await showActionSheet<String>(
        context,
        title: tr('가사를 바꿨어요. 현재 엔진으로 다시 번역할까요?'),
        message: tr('엔진: {0}', [EngineFactory.label(model.settings.engine)]),
        actions: [
          SheetAction(tr('노래 전체 다시 번역'), 'all', icon: Icons.translate),
          SheetAction(tr('바꾼 줄만 번역'), 'changed', icon: Icons.edit_note),
          SheetAction(tr('취소'), 'cancel'),
        ],
      );
      if (!mounted || choice == null || choice == 'cancel') return;
      all = choice == 'all';
    }
    model.editSong(id, title: _title.text, artist: _artist.text, lyrics: _lyrics.text, targetLanguage: _target, setTarget: true);
    if (all) model.retranslate(id);
    if (mounted) Navigator.pop(context);
  }
}

/// 신고하기 (player and song menus): first what is wrong, the lyrics the song was added with or the
/// AI translation. Reporting a line (line popup) goes straight to the translation, that line ticked.
Future<void> showReport(BuildContext context, String songID, {int? lineIndex}) async {
  if (lineIndex != null) return _openReportSheet(context, _TranslationReportSheet(songID: songID, preselected: lineIndex));
  final t = context.theme;
  final kind = await showModalBottomSheet<String>(
    context: context,
    useRootNavigator: true,
    backgroundColor: t.surfaceRaised,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
    builder: (context) => SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 12),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(tr('신고하기'), style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: t.textPrimary)),
          const SizedBox(height: 8),
          for (final (id, icon, title, sub) in [
            ('lyrics', Icons.lyrics_outlined, tr('가사 불러오기 신고'), tr('다른 노래 가사가 들어왔거나, 싱크가 안 맞아요')),
            ('translation', Icons.translate_rounded, tr('AI 번역 신고'), tr('번역이 틀렸거나 어색해요')),
          ])
            ListTile(
              contentPadding: EdgeInsets.zero,
              leading: Icon(icon, color: t.textPrimary),
              title: Text(title, style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: t.textPrimary)),
              subtitle: Text(sub, style: TextStyle(fontSize: 12, color: t.textTertiary)),
              trailing: Icon(Icons.chevron_right_rounded, color: t.textTertiary),
              onTap: () => Navigator.pop(context, id),
            ),
        ]),
      ),
    ),
  );
  if (kind == null || !context.mounted) return;
  return _openReportSheet(context, kind == 'lyrics' ? _LyricsReportSheet(songID: songID) : _TranslationReportSheet(songID: songID));
}

/// My page → 피드백 보내기.
Future<void> showFeedback(BuildContext context) => _openReportSheet(context, const _FeedbackSheet());

Future<void> _openReportSheet(BuildContext context, Widget sheet) {
  final t = context.theme;
  return showModalBottomSheet<void>(
    context: context,
    useRootNavigator: true,
    isScrollControlled: true,
    backgroundColor: t.surfaceRaised,
    shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
    builder: (_) => sheet,
  );
}

String reportReasonLabel(ReportReason r) => switch (r) {
      ReportReason.wrong => tr('뜻이 틀려요'),
      ReportReason.awkward => tr('어색해요'),
      ReportReason.offensive => tr('비속어·불쾌한 표현이 있어요'),
      ReportReason.reading => tr('발음이 틀려요'),
      ReportReason.other => tr('기타'),
    };

String lyricsReportReasonLabel(LyricsReportReason r) => switch (r) {
      LyricsReportReason.wrongSong => tr('다른 노래 가사예요'),
      LyricsReportReason.sync => tr('싱크가 안 맞아요'),
      LyricsReportReason.missing => tr('가사가 빠졌거나 잘렸어요'),
      LyricsReportReason.other => tr('기타'),
    };

/// The frame every report sheet shares: title, subtitle, body, what is sent, the send button.
/// [send] throws [AccountApiException]; the message for it is shown here.
class _ReportFrame extends StatefulWidget {
  final String title;
  final String? subtitle;
  final List<Widget> body;
  final String note;
  final bool ready;
  final Future<void> Function() send;
  final String done;
  const _ReportFrame({required this.title, this.subtitle, required this.body, required this.note, required this.ready, required this.send, required this.done});
  @override
  State<_ReportFrame> createState() => _ReportFrameState();
}

class _ReportFrameState extends State<_ReportFrame> {
  bool _sending = false;

  Future<void> _go() async {
    setState(() => _sending = true);
    try {
      await widget.send();
      if (!mounted) return;
      Navigator.pop(context);
      showMessage(context, widget.done);
    } on AccountApiException catch (e) {
      if (!mounted) return;
      setState(() => _sending = false);
      showMessage(
        context,
        e.message == 'not configured'
            ? tr('이 버전은 신고 서버에 연결되어 있지 않아요.')
            : e.status == 429
                ? tr('오늘은 더 보낼 수 없어요. 내일 다시 시도해 주세요.')
                : e.message == 'network'
                    ? tr('인터넷 연결을 확인해 주세요.')
                    : tr('보내지 못했어요. 잠시 후 다시 시도해 주세요.'),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = context.theme;
    return Padding(
      padding: EdgeInsets.fromLTRB(20, 16, 20, 20 + MediaQuery.of(context).viewInsets.bottom),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(widget.title, style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: t.textPrimary)),
            if (widget.subtitle != null) ...[
              const SizedBox(height: 4),
              Text(widget.subtitle!, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: t.textSecondary)),
            ],
            const SizedBox(height: 12),
            ...widget.body,
            const SizedBox(height: 8),
            Text(widget.note, style: TextStyle(fontSize: 12, height: 1.4, color: t.textTertiary)),
            const SizedBox(height: 16),
            PrimaryButton(_sending ? tr('보내는 중…') : tr('보내기'), onPressed: !widget.ready || _sending ? null : _go),
          ]),
        ),
      ),
    );
  }
}

Widget _reasons<T>(BuildContext context, List<T> values, T? value, String Function(T) label, ValueChanged<T?> onChanged) {
  final t = context.theme;
  return RadioGroup<T>(
    groupValue: value,
    onChanged: onChanged,
    child: Column(children: [
      for (final r in values)
        RadioListTile<T>(
          value: r,
          contentPadding: EdgeInsets.zero,
          dense: true,
          activeColor: t.brand,
          title: Text(label(r), style: TextStyle(fontSize: 15, color: t.textPrimary)),
        ),
    ]),
  );
}

/// AI 번역 신고: the reason, and up to three lines to point at (optional). The chosen lines'
/// original and translation go along, as an exception, for the translation to be reviewed.
class _TranslationReportSheet extends StatefulWidget {
  final String songID;
  final int? preselected;
  const _TranslationReportSheet({required this.songID, this.preselected});
  @override
  State<_TranslationReportSheet> createState() => _TranslationReportSheetState();
}

class _TranslationReportSheetState extends State<_TranslationReportSheet> {
  ReportReason? _reason;
  final _comment = TextEditingController();
  late final _picked = <int>{?widget.preselected};
  late bool _showLines = widget.preselected != null;

  @override
  void dispose() {
    _comment.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = context.theme;
    final model = context.model;
    final song = model.collection.song(widget.songID);
    final target = model.targetFor(widget.songID).code;
    final lines = [for (final l in model.collection.linesFor(widget.songID)) if (l.text.trim().isNotEmpty) l];
    final full = _picked.length >= AppModel.reportLines;
    return _ReportFrame(
      title: tr('AI 번역 신고하기'),
      subtitle: _picked.isEmpty
          ? tr('{0} · 노래 전체', [song?.title ?? ''])
          : tr('{0} · {1}줄 선택', [song?.title ?? '', '${_picked.length}']),
      body: [
        _reasons<ReportReason>(context, ReportReason.values, _reason, reportReasonLabel, (v) => setState(() => _reason = v)),
        const SizedBox(height: 4),
        // Which lines (optional, up to three): the lyrics as on the phone, ticked to send.
        InkWell(
          onTap: () => setState(() => _showLines = !_showLines),
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Row(children: [
              Icon(Icons.format_list_bulleted_rounded, size: 18, color: t.textSecondary),
              const SizedBox(width: 6),
              Expanded(child: Text(tr('줄 선택 (선택, 최대 {0}줄)', ['${AppModel.reportLines}']), style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.textPrimary))),
              Icon(_showLines ? Icons.expand_less_rounded : Icons.expand_more_rounded, color: t.textSecondary),
            ]),
          ),
        ),
        if (_showLines)
          Container(
            constraints: const BoxConstraints(maxHeight: 260),
            decoration: BoxDecoration(border: Border.all(color: t.stroke), borderRadius: BorderRadius.circular(10)),
            child: ListView(shrinkWrap: true, padding: EdgeInsets.zero, children: [
              for (final l in lines)
                CheckboxListTile(
                  value: _picked.contains(l.index),
                  dense: true,
                  activeColor: t.brand,
                  controlAffinity: ListTileControlAffinity.leading,
                  onChanged: !_picked.contains(l.index) && full ? null : (v) => setState(() => v == true ? _picked.add(l.index) : _picked.remove(l.index)),
                  title: Text(l.text, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 14, color: t.textPrimary)),
                  subtitle: switch (model.collection.translation(widget.songID, l.index, target)?.text) {
                    final String tx => Text(tx, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: t.textTertiary)),
                    _ => null,
                  },
                ),
            ]),
          ),
        const SizedBox(height: 10),
        OutlinedField(controller: _comment, hint: tr('자세한 내용 (선택)'), minLines: 2, maxLines: 4),
      ],
      note: _picked.isEmpty
          ? tr('노래 제목·아티스트, 사용한 번역 엔진만 보내요. 가사와 번역문은 보내지 않아요.')
          : tr('번역 품질 확인을 위해, 선택한 줄의 가사와 번역문이 예외적으로 함께 전송돼요. 1년 뒤 삭제돼요.'),
      ready: _reason != null,
      send: () => model.reportTranslation(widget.songID, reason: _reason!, lines: _picked.toList(), comment: _comment.text),
      done: tr('신고를 보냈어요. 고마워요!'),
    );
  }
}

/// 가사 불러오기 신고: another song's lyrics, time tags off, lines missing. No lyrics are sent.
class _LyricsReportSheet extends StatefulWidget {
  final String songID;
  const _LyricsReportSheet({required this.songID});
  @override
  State<_LyricsReportSheet> createState() => _LyricsReportSheetState();
}

class _LyricsReportSheetState extends State<_LyricsReportSheet> {
  LyricsReportReason? _reason;
  final _comment = TextEditingController();

  @override
  void dispose() {
    _comment.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final model = context.model;
    final song = model.collection.song(widget.songID);
    return _ReportFrame(
      title: tr('가사 불러오기 신고'),
      subtitle: song == null ? null : '${song.title} · ${song.artist}',
      body: [
        _reasons<LyricsReportReason>(context, LyricsReportReason.values, _reason, lyricsReportReasonLabel, (v) => setState(() => _reason = v)),
        const SizedBox(height: 8),
        OutlinedField(controller: _comment, hint: tr('자세한 내용 (선택)'), minLines: 2, maxLines: 4),
      ],
      note: tr('노래 제목·아티스트, 길이, 가사를 가져온 곳(LRCLIB 번호)만 보내요. 가사는 보내지 않아요.'),
      ready: _reason != null,
      send: () => model.reportLyrics(widget.songID, reason: _reason!, comment: _comment.text),
      done: tr('신고를 보냈어요. 고마워요!'),
    );
  }
}

/// 피드백 보내기: bug, idea or other, the message, and an email only for a reply.
class _FeedbackSheet extends StatefulWidget {
  const _FeedbackSheet();
  @override
  State<_FeedbackSheet> createState() => _FeedbackSheetState();
}

class _FeedbackSheetState extends State<_FeedbackSheet> {
  FeedbackKind _kind = FeedbackKind.idea;
  final _message = TextEditingController(), _email = TextEditingController();

  @override
  void dispose() {
    _message.dispose();
    _email.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = context.theme;
    final model = context.model;
    final email = _email.text.trim();
    final emailOk = email.isEmpty || RegExp(r'^[^\s@]+@[^\s@]+\.[^\s@]+$').hasMatch(email);
    return _ReportFrame(
      title: tr('피드백 보내기'),
      subtitle: tr('불편한 점이나 바라는 점을 알려 주세요'),
      body: [
        SizedBox(
          width: double.infinity,
          child: SegmentedButton<FeedbackKind>(
            showSelectedIcon: false,
            style: SegmentedButton.styleFrom(
              selectedBackgroundColor: t.accent,
              selectedForegroundColor: t.onAccent,
              foregroundColor: t.textSecondary,
              side: BorderSide(color: t.stroke),
            ),
            segments: [
              ButtonSegment(value: FeedbackKind.bug, label: Text(tr('버그'))),
              ButtonSegment(value: FeedbackKind.idea, label: Text(tr('제안'))),
              ButtonSegment(value: FeedbackKind.other, label: Text(tr('기타'))),
            ],
            selected: {_kind},
            onSelectionChanged: (v) => setState(() => _kind = v.first),
          ),
        ),
        const SizedBox(height: 12),
        OutlinedField(controller: _message, hint: tr('내용을 적어 주세요'), minLines: 4, maxLines: 8, onChanged: (_) => setState(() {})),
        const SizedBox(height: 8),
        OutlinedField(controller: _email, hint: tr('답장 받을 이메일 (선택)'), onChanged: (_) => setState(() {})),
        if (!emailOk)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text(tr('이메일 주소를 확인해 주세요'), style: const TextStyle(fontSize: 12, color: Color(0xFFE5484D))),
          ),
      ],
      note: tr('앱 버전과 기기 종류가 함께 전송돼요. 이메일은 답장할 때만 쓰고, 1년 뒤 삭제돼요.'),
      ready: _message.text.trim().isNotEmpty && emailOk,
      send: () => model.sendFeedback(kind: _kind, message: _message.text, email: _email.text),
      done: tr('피드백을 보냈어요. 고마워요!'),
    );
  }
}
