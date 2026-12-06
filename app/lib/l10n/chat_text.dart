import 'package:intl/intl.dart';

import '../models/models.dart';
import 'app_localizations.dart';
import 'notice_text.dart';

/// The last line of a chat row, in the reader's language.
///
/// Everything a person typed — the message, the file name — comes through
/// untouched. Only the app's own words are translated, which is the rule the
/// whole language feature rests on.
String previewWords(AppText text, ChatPreview preview) => switch (preview.kind) {
      ChatPreviewKind.empty => '',
      ChatPreviewKind.savedEmpty => text.savedEmptyPreview,
      ChatPreviewKind.typing => text.chatTyping,
      ChatPreviewKind.deleted => text.chatsPreviewDeleted,
      ChatPreviewKind.body => preview.text ?? '',
      ChatPreviewKind.notice =>
        preview.notice == null ? '' : describeNotice(text, preview.notice!),
      ChatPreviewKind.photo => text.chatsPreviewPhoto,
      ChatPreviewKind.video => text.chatsPreviewVideo,
      ChatPreviewKind.voice => text.chatsPreviewVoice,
      ChatPreviewKind.file => text.chatsPreviewFile,
      ChatPreviewKind.poll => text.chatsPreviewPoll(preview.text ?? ''),
      ChatPreviewKind.location => text.chatsPreviewLocation,
    };

/// When the last message arrived, written the way the reader's language writes
/// it: 24-hour or am/pm, day-first or month-first, all from `intl`.
String stampWords(AppText text, ChatStamp stamp) => switch (stamp.kind) {
      ChatStampKind.none => '',
      ChatStampKind.yesterday => text.dayYesterday,
      ChatStampKind.time => _format(() => DateFormat.Hm(text.localeName), stamp.at!),
      ChatStampKind.date => _format(() => DateFormat.Md(text.localeName), stamp.at!),
    };

/// Falls back to the locale-independent format rather than throwing: a phone
/// whose date symbols did not load should still show a time.
String _format(DateFormat Function() build, DateTime at) {
  try {
    return build().format(at);
  } on Object {
    return DateFormat.Hm().format(at);
  }
}

/// The day a run of messages belongs to, for the line between two days in a
/// chat: "Today", "Yesterday", "Monday, 3 November", "3 November 2025".
///
/// The weekday while the year is this one — which Monday is what somebody
/// scrolling back is trying to find — and the year once it is not. [now] is
/// passed in so the answer can be checked on any day.
String dayWords(AppText text, DateTime day, {required DateTime now}) {
  bool same(DateTime other) =>
      day.year == other.year && day.month == other.month && day.day == other.day;
  if (same(now)) return text.dayToday;
  // The calendar day before, not twenty-four hours ago: across a clock change
  // those are different days.
  if (same(DateTime(now.year, now.month, now.day - 1))) return text.dayYesterday;
  return day.year == now.year
      ? _formatDay(() => DateFormat.MMMMEEEEd(text.localeName), day)
      : _formatDay(() => DateFormat.yMMMMd(text.localeName), day);
}

/// As [_format], for a day: without the locale's symbols it is still a date.
String _formatDay(DateFormat Function() build, DateTime day) {
  try {
    return build().format(day);
  } on Object {
    return DateFormat('yyyy-MM-dd').format(day);
  }
}

/// A date and a time together, the way the reader's language writes both.
///
/// Used by the security activity list, where "yesterday" is not enough: the
/// question somebody brings to that screen is *when exactly* a device was
/// linked, and an answer that says "14:32" with no date cannot be checked
/// against anything.
String formatEventTime(AppText text, DateTime at) {
  final day = _format(() => DateFormat.yMMMd(text.localeName), at);
  final time = _format(() => DateFormat.Hm(text.localeName), at);
  return '$day · $time';
}
