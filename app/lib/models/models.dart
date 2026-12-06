import 'package:flutter/foundation.dart';

import '../media/attachment.dart' show CustomEmojiRef;
import 'geo_point.dart';


@immutable
class Contact {
  const Contact({
    required this.id,
    required this.username,
    required this.displayName,
    this.lastSeenAt,
    this.avatarSeed = 0,
    this.avatarBytes,
  });

  final String id;
  final String username;
  final String displayName;

  /// When the server last heard from them, or null.
  ///
  /// Null is the normal answer, not an error: it is what the server returns
  /// when this person's own last-seen setting does not include the person
  /// asking. Nothing here infers anything from it — a timestamp is what the
  /// server has, and "online" is not.
  final DateTime? lastSeenAt;
  final int avatarSeed;

  /// Set once the picture has been downloaded and decrypted on this device.
  final Uint8List? avatarBytes;

  String get initials {
    final parts = displayName.trim().split(RegExp(r'\s+'));
    if (parts.isEmpty || parts.first.isEmpty) return '?';
    if (parts.length == 1) return parts.first.characters1();
    return '${parts.first.characters1()}${parts.last.characters1()}';
  }
}

extension on String {
  String characters1() => isEmpty ? '' : substring(0, 1).toUpperCase();
}

/// Why something is being reported.
///
/// One enum for a channel and for a person, because the server takes the same
/// five words for both and the person choosing one is answering the same
/// question. The wire values are what the server checks and never change; the
/// words shown are translations, in `l10n/channel_text.dart`.
///
/// A fixed set, never free text: a text box is where somebody pastes the
/// content they are reporting, which would put the very thing the encryption
/// protects into a column the server can read.
enum ReportReason {
  spam('spam'),
  abuse('abuse'),
  illegal('illegal'),
  impersonation('impersonation'),
  other('other');

  const ReportReason(this.wire);

  final String wire;
}

/// The longest a disappearing message may live: twenty-four hours.
///
/// The same number the server enforces (`MAX_DISAPPEAR_SECONDS` in
/// `server/src/util/validate.ts`), and it is in both places on purpose: the
/// server's copy is what a direct API call meets, this one is what keeps the
/// app from offering — or restoring from an older archive — a timer the server
/// would refuse.
const int maxDisappearSeconds = 86400;

/// How long a group's description may be, as a reader counts it.
///
/// Measured in characters rather than bytes and checked in the field, so
/// somebody writing in a language with wide characters gets the same room as
/// anybody else. The server does not check it: the text is sealed before it
/// leaves, so the server could not measure it if it wanted to — which makes
/// this a courtesy to whoever reads the group, not a security boundary.
const int groupDescriptionMaxLength = 300;

/// What a chat's disappearing-message timer is set to.
///
/// Three states, and the third is the reason this is a type rather than a
/// `Duration?`. "Off" and "follow the account's default" look identical when
/// both are written as null, and they are not the same answer: one is a chat
/// somebody deliberately kept permanent, the other is a chat that has never
/// been decided and should move when the default moves.
///
/// There is still only one timer. [ConversationController.disappearAfter]
/// resolves this against the account default and hands every send path the
/// same effective duration it always had.
@immutable
class ChatTimer {
  /// This chat has no answer of its own and takes the account's.
  const ChatTimer.followDefault()
      : explicit = false,
        after = null;

  /// Deliberately permanent, whatever the account default says.
  const ChatTimer.off()
      : explicit = true,
        after = null;

  /// This chat's own duration.
  const ChatTimer.after(Duration this.after) : explicit = true;

  /// Whether this chat was decided rather than left to follow.
  final bool explicit;

  /// The chosen duration, null for off *or* for following — read [explicit]
  /// to tell those apart, or use [resolve].
  final Duration? after;

  /// What actually applies, given what the account is set to.
  Duration? resolve(Duration? accountDefault) => explicit ? after : accountDefault;

  /// Whether this chat differs from what the account would give it. What
  /// "Manage exceptions" lists, and deliberately not the same as [explicit]:
  /// a chat set by hand to the same thing as the default is not an exception
  /// to anything.
  bool isExceptionTo(Duration? accountDefault) => explicit && after != accountDefault;

  @override
  bool operator ==(Object other) =>
      other is ChatTimer && other.explicit == explicit && other.after == after;

  @override
  int get hashCode => Object.hash(explicit, after);

  @override
  String toString() => explicit ? 'ChatTimer(${after ?? 'off'})' : 'ChatTimer(follow)';
}

enum MessageKind {
  text,
  voice,
  photo,
  video,
  file,

  /// A sticker: a picture sent on its own, drawn without a bubble.
  ///
  /// Its own kind rather than a photo, because the two are not the same thing
  /// to look at or to handle — a sticker has no caption, no bubble, no download
  /// and no save, and it is the pack it came from that a tap should open.
  sticker,

  /// What is left after someone took a message back. It keeps its place in the
  /// conversation and carries nothing else.
  deleted,

  /// A line the app writes itself, to record something that changed about the
  /// conversation rather than something somebody said — today, only the
  /// disappearing-message timer.
  ///
  /// It is never sent anywhere: both sides write their own from the same fact,
  /// which is also why it carries no sender and no client id.
  notice,

  /// A poll: the question is the body, the answers and votes are in
  /// [Message.poll].
  poll,

  /// A place: the coordinates are in [Message.location], and the same two
  /// numbers as text in the body.
  location,

  /// Something arrived and could not be read.
  ///
  /// Its own kind rather than a [notice], because it is not housekeeping: a
  /// message was sent to this person and they will never see it. The one thing
  /// worse than saying so is not saying so — a conversation with a silent hole
  /// in it reads as a conversation where nobody answered.
  undelivered,
}

/// A poll inside a chat or a group.
///
/// Unlike a channel poll, nothing about it is counted by the server: the
/// question and the answers travel sealed in the message that asks, each vote
/// travels sealed to every member, and every device keeps its own tally. The
/// server relays bytes it cannot read and never learns that a poll exists.
@immutable
class ChatPoll {
  const ChatPoll({
    required this.options,
    this.maxChoices = 1,
    this.votes = const {},
    this.closed = false,
  });

  static const int minOptions = 2;
  static const int maxOptions = 12;
  static const int maxOptionLength = 100;
  static const int maxQuestionLength = 300;

  /// Whether a poll as received is one this app will show. Anything outside the
  /// limits is dropped rather than trimmed: a poll with an option quietly cut
  /// off would ask a different question than the one that was sent.
  static bool isValid(String question, List<String> options, int maxChoices) =>
      question.trim().isNotEmpty &&
      question.length <= maxQuestionLength &&
      options.length >= minOptions &&
      options.length <= maxOptions &&
      options.every((o) => o.trim().isNotEmpty && o.length <= maxOptionLength) &&
      maxChoices >= 1 &&
      maxChoices <= options.length;

  final List<String> options;
  final int maxChoices;

  /// Who chose what: account id to the option indexes they picked. One entry
  /// per person, replaced when they change their mind, removed when they take
  /// their vote back — the same shape as a reaction, for the same reason.
  final Map<String, Set<int>> votes;

  /// Ended by the person who asked. Votes that arrive afterwards are dropped.
  final bool closed;

  bool get takesSeveral => maxChoices > 1;
  int get voters => votes.length;
  int countFor(int index) => votes.values.where((chosen) => chosen.contains(index)).length;
  Set<int> choicesOf(String accountId) => votes[accountId] ?? const {};

  /// Against the busiest option, as for a channel poll: with several answers
  /// per person the counts add up to more than the people.
  double shareOf(int index) {
    var highest = 0;
    for (var i = 0; i < options.length; i++) {
      final count = countFor(i);
      if (count > highest) highest = count;
    }
    return highest == 0 ? 0 : countFor(index) / highest;
  }

  /// Whether [choices] is a vote this poll can take: in range, no repeats, not
  /// more than allowed. Empty is allowed and means "take my vote back".
  bool accepts(Iterable<int> choices) {
    final list = choices.toList();
    return list.length <= maxChoices &&
        list.toSet().length == list.length &&
        list.every((i) => i >= 0 && i < options.length);
  }

  ChatPoll withVote(String accountId, Set<int> choices) => ChatPoll(
        options: options,
        maxChoices: maxChoices,
        closed: closed,
        votes: {
          for (final entry in votes.entries)
            if (entry.key != accountId) entry.key: entry.value,
          if (choices.isNotEmpty) accountId: Set.unmodifiable(choices),
        },
      );

  ChatPoll asClosed() =>
      ChatPoll(options: options, maxChoices: maxChoices, votes: votes, closed: true);

  Map<String, dynamic> toJson() => {
        'options': options,
        'maxChoices': maxChoices,
        if (votes.isNotEmpty)
          'votes': {for (final entry in votes.entries) entry.key: entry.value.toList()..sort()},
        if (closed) 'closed': true,
      };

  static ChatPoll? fromJson(Map<String, dynamic>? raw) {
    if (raw == null) return null;
    final options = (raw['options'] as List<dynamic>?)?.whereType<String>().toList();
    if (options == null || options.length < minOptions) return null;
    return ChatPoll(
      options: options,
      maxChoices: raw['maxChoices'] as int? ?? 1,
      closed: raw['closed'] as bool? ?? false,
      votes: {
        for (final entry in (raw['votes'] as Map<String, dynamic>? ?? const {}).entries)
          entry.key: Set.unmodifiable((entry.value as List<dynamic>).whereType<int>()),
      },
    );
  }
}

/// An attachment a message points at.
///
/// The id addresses ciphertext on the server; the key opens it and exists only
/// here and inside the sealed message that delivered it. The file name is the
/// sender's, and it never travelled outside the encrypted envelope.
@immutable
class Attachment {
  const Attachment({
    required this.mediaId,
    required this.mediaKey,
    required this.mediaType,
    required this.byteSize,
    this.fileName,
    this.mediaToken,
  });

  final String mediaId;
  final String mediaKey;

  /// What the server accepts as permission to download the bytes.
  ///
  /// Kept with the message rather than fetched again, because it is issued once
  /// at upload and the server stores only its hash. Null on anything filed
  /// before this existed, and on an attachment of one's own — the uploader is
  /// always allowed.
  final String? mediaToken;
  final String mediaType;
  final int byteSize;
  final String? fileName;

  bool get isImage => mediaType.startsWith('image/');
  bool get isVideo => mediaType.startsWith('video/');

  /// A readable size for the file row.
  String get readableSize {
    if (byteSize < 1024) return '$byteSize B';
    if (byteSize < 1024 * 1024) return '${(byteSize / 1024).toStringAsFixed(0)} KB';
    return '${(byteSize / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
}

/// Delivery state of an outgoing message, mirrored in the tick marks.
///
/// [failed] is its own state rather than an absence: a message that did not go
/// out must say so and offer a retry, not sit looking like it is still trying.
/// [queued] is the offline case — nothing is wrong, there is simply no network.
enum DeliveryState { queued, sending, sent, delivered, read, failed }

/// What a system notice is about, as a fact rather than a sentence.
///
/// The sentence used to be all there was: `_noteTimerChange` wrote "Anna set
/// disappearing messages to 1 hour" into `body` and that string was the record.
/// It cannot be, once the app has five languages — the notice was written in
/// whatever the *writer's* app was set to at the time, and it would still say
/// that years later to a reader who has since switched, because a stored
/// sentence has no way to change its mind.
///
/// So what is stored is the event and its parameters, and the sentence is built
/// at the moment it is drawn, in the language of whoever is looking.
enum NoticeKind {
  /// A disappearing-messages timer was set. Carries [SystemNotice.duration].
  timerSet,

  /// A disappearing-messages timer was turned off.
  timerOff,

  /// Messages arrived that this device has no key for. Carries
  /// [SystemNotice.count].
  unreadable,

  /// A timer longer than a day was shortened to a day when this chat was read
  /// back. Written once, where the change happened, because a setting that
  /// silently changes itself is something somebody otherwise discovers from a
  /// message that vanished earlier than they expected.
  timerCapped,
}

/// One system notice: what happened, and the few things the sentence needs.
///
/// Deliberately small and typed rather than a free map. Every parameter here
/// is something a translation has to be able to place — a name, a count, a
/// duration — and anything that is not one of those belongs in the event kind
/// instead.
@immutable
class SystemNotice {
  const SystemNotice(this.kind, {this.who, this.duration, this.count});

  final NoticeKind kind;

  /// Who did it, as a label to show. **Null means this account**, which every
  /// language renders as its own word for "you" — the name is not stored for
  /// the reader's own actions because there is no name that reads right in
  /// every language.
  final String? who;

  /// The timer that was set, for [NoticeKind.timerSet].
  final Duration? duration;

  /// How many messages, for [NoticeKind.unreadable].
  final int? count;

  Map<String, dynamic> toJson() => {
        'kind': kind.name,
        if (who != null) 'who': who,
        if (duration != null) 'durationSeconds': duration!.inSeconds,
        if (count != null) 'count': count,
      };

  /// Null for anything this build does not recognise, which is the honest
  /// answer: an archive written by a newer version may hold a notice kind that
  /// did not exist here, and the stored `body` is still a readable sentence.
  static SystemNotice? fromJson(Map<String, dynamic>? raw) {
    if (raw == null) return null;
    final name = raw['kind'] as String?;
    NoticeKind? kind;
    for (final value in NoticeKind.values) {
      if (value.name == name) kind = value;
    }
    if (kind == null) return null;
    final seconds = raw['durationSeconds'] as int?;
    return SystemNotice(
      kind,
      who: raw['who'] as String?,
      duration: seconds == null ? null : Duration(seconds: seconds),
      count: raw['count'] as int?,
    );
  }
}

/// Which sticker a message is, and where its picture comes from.
///
/// All three ids together, because each answers a different question and the
/// message has to go on answering all of them after the pack has changed:
/// [itemId] is what a reaction or a favourite points at, [packId] is what a tap
/// offers, and [mediaId] is what draws it. A pack that has been deleted leaves
/// the first two naming nothing — and the message still renders, from the
/// third, or from the fallback character in its body.
@immutable
class StickerRef {
  const StickerRef({
    required this.itemId,
    required this.packId,
    required this.mediaId,
  });

  static StickerRef? fromJson(Map<String, dynamic>? raw) {
    if (raw == null) return null;
    final itemId = raw['itemId'] as String?;
    final mediaId = raw['mediaId'] as String?;
    if (itemId == null || mediaId == null) return null;
    return StickerRef(
      itemId: itemId,
      packId: raw['packId'] as String? ?? '',
      mediaId: mediaId,
    );
  }

  final String itemId;
  final String packId;
  final String mediaId;

  Map<String, dynamic> toJson() => {
        'itemId': itemId,
        'packId': packId,
        'mediaId': mediaId,
      };

  @override
  bool operator ==(Object other) =>
      other is StickerRef &&
      other.itemId == itemId &&
      other.packId == packId &&
      other.mediaId == mediaId;

  @override
  int get hashCode => Object.hash(itemId, packId, mediaId);
}

@immutable
class Message {
  const Message({
    required this.id,
    required this.body,
    required this.sentAt,
    required this.isMine,
    this.kind = MessageKind.text,
    // Not `read`: the default used to claim every message had been read by the
    // other side, including ones that had only just been typed. A message knows
    // it was sent; anything beyond that has to be told to it.
    this.state = DeliveryState.sent,
    this.voiceDuration,
    this.waveform,
    this.senderName,
    this.senderAccountId,
    this.attachment,
    this.expiresAt,
    this.clientId,
    this.replyToId,
    this.replyPreview,
    this.replySender,
    this.reactions = const {},
    this.receipts = const {},
    this.notice,
    this.sticker,
    this.customEmoji,
    this.reactionStickers = const {},
    this.pinned = false,
    this.editedAt,
    this.poll,
    this.location,
    this.viewOnce = false,
  });

  final String id;
  final String body;
  final DateTime sentAt;
  final bool isMine;
  final MessageKind kind;

  /// How far one of this account's messages has got.
  ///
  /// On a message from the other side it says one thing only: whether this
  /// device has read it, which is `read` from the moment the chat is marked
  /// read. That is what keeps a read receipt from naming a message twice.
  final DeliveryState state;
  final Duration? voiceDuration;

  /// The bars the sender's recorder measured, 0..1. Drawn as the waveform, and
  /// available before the audio itself has been downloaded.
  final List<double>? waveform;

  /// Only set in groups, where the sender has to be labelled.
  final String? senderName;

  /// Who wrote it, for messages that arrived. Null on this account's own, and
  /// on anything filed by a build that predates the field.
  ///
  /// Kept because "delete for everyone" has to be checked against something: a
  /// request may only remove a message its own sender wrote.
  final String? senderAccountId;

  /// Set when this message carries a file rather than only text.
  final Attachment? attachment;

  /// Set when this message *is* a sticker.
  ///
  /// [body] still holds the character it stands for, so a message whose picture
  /// cannot be fetched — a pack deleted, a device offline — is still something
  /// rather than a grey square.
  final StickerRef? sticker;

  /// Custom emoji to draw over spans of [body], if the reader has the packs.
  ///
  /// An overlay: [body] already reads correctly without it. See
  /// [CustomEmojiRef].
  final List<CustomEmojiRef>? customEmoji;

  /// For the reactions that were made with a custom emoji: who used which item.
  ///
  /// Keyed by account id, like [reactions], and always a *subset* of it — the
  /// character in `reactions` is what a reader without the pack sees, and this
  /// says which ones can be drawn as pictures instead. Kept apart rather than
  /// making `reactions` a richer type, so every existing reader of `reactions`
  /// goes on working and an unknown pack degrades by simply not being here.
  final Map<String, StickerRef> reactionStickers;

  /// When this message disappears, if the chat has a timer running.
  ///
  /// Both sides compute it from the same number carried inside the sealed
  /// payload, so neither has to trust the server's clock or its goodwill.
  final DateTime? expiresAt;

  /// The sender's own id, which survives a retry. Used to recognise the same
  /// message arriving twice.
  final String? clientId;

  /// Set when this message replies to another. The quote travelled with it, so
  /// it renders even if the original is gone from this device.
  final String? replyToId;
  final String? replyPreview;
  final String? replySender;

  /// Who reacted with what: account id to emoji, one each.
  ///
  /// One per person rather than a list, because a reaction is a position and
  /// somebody changing theirs should replace it, not add to it.
  final Map<String, String> reactions;

  /// In a group, how far each member has got with this message: their account
  /// id to the furthest state they have reported.
  ///
  /// A group has no single answer to "did it arrive", and [state] cannot hold
  /// one honestly — two ticks that light up because one of seven people opened
  /// the app say something that is not true. So the per-member answers are kept
  /// and [state] moves only when everybody has. Empty on a direct message,
  /// where the two are the same thing.
  final Map<String, DeliveryState> receipts;

  /// How many members have at least received it.
  int get deliveredCount => receipts.length;

  /// How many have read it.
  int get readCount =>
      receipts.values.where((state) => state == DeliveryState.read).length;

  bool get isReply => replyToId != null;

  bool get isVoice => kind == MessageKind.voice;

  /// What this notice is about, for a notice written by a build that records
  /// it. Null on everything else, and on notices filed before this existed —
  /// those still have their sentence in [body], in whatever language it was
  /// written in, and that is the best that can be done for them.
  final SystemNotice? notice;

  /// Kept at the top of the Saved area.
  ///
  /// On the message rather than on the conversation, because what is pinned
  /// here is one entry out of many — unlike `Conversation.pinned`, which is a
  /// whole chat held at the top of the list. The two are different things with
  /// the same word, and giving them one field would make "pin" mean whichever
  /// the caller happened to be holding.
  final bool pinned;

  /// When the sender last corrected this message, if they did.
  ///
  /// Shown next to the time as "edited", and never hidden: a line that changed
  /// after somebody read it has to say so, or a correction becomes a way to
  /// make the other person doubt what they saw. Only the newest text is kept —
  /// keeping the old one on this device would be keeping what the sender took
  /// back.
  final DateTime? editedAt;

  bool get isEdited => editedAt != null;

  /// Set when this message *is* a poll; the question is in [body].
  final ChatPoll? poll;

  /// Set when this message *is* a place.
  final GeoPoint? location;

  /// A photo to be viewed once. See `MessagePayload.viewOnce`.
  ///
  /// Received and not yet opened, it has its [attachment], and with it the
  /// only key there is. Opened, sent by this account, or restored from a
  /// backup, it has none, and nothing on this device can show it again.
  final bool viewOnce;

  /// Whether this is a photo to be viewed once that this device can still open.
  bool get canOpenOnce => viewOnce && !isMine && attachment != null;

  /// A line about the conversation rather than in it. Not a bubble, not unread,
  /// not something to reply to, react to, search or take back.
  bool get isNotice => kind == MessageKind.notice || kind == MessageKind.undelivered;

  bool hasExpiredAt(DateTime now) => expiresAt != null && !expiresAt!.isAfter(now);

  Message copyWith({
    /// A corrected text, from an edit. Drops the custom-emoji overlay with it:
    /// its spans point into the old text and would no longer fit the new one.
    String? body,
    DateTime? editedAt,
    ChatPoll? poll,
    DeliveryState? state,
    Attachment? attachment,
    DateTime? expiresAt,
    Map<String, String>? reactions,
    Map<String, DeliveryState>? receipts,
    Map<String, StickerRef>? reactionStickers,
    bool? pinned,
    /// Drops the copy of a quoted message kept inside this one.
    ///
    /// Its own flag because `copyWith(replyPreview: null)` cannot mean
    /// "clear it" — null is how every other field says "leave it alone". What
    /// needs it: the original expired, and an excerpt of an expired message is
    /// the message, sitting in the transcript under a different bubble.
    bool forgetQuote = false,
  }) =>
      Message(
        id: id,
        body: body ?? this.body,
        sentAt: sentAt,
        isMine: isMine,
        kind: kind,
        state: state ?? this.state,
        voiceDuration: voiceDuration,
        waveform: waveform,
        senderName: senderName,
        senderAccountId: senderAccountId,
        attachment: attachment ?? this.attachment,
        expiresAt: expiresAt ?? this.expiresAt,
        clientId: clientId,
        replyToId: replyToId,
        replyPreview: forgetQuote ? null : replyPreview,
        replySender: replySender,
        reactions: reactions ?? this.reactions,
        receipts: receipts ?? this.receipts,
        reactionStickers: reactionStickers ?? this.reactionStickers,
        notice: notice,
        sticker: sticker,
        customEmoji: body != null ? null : customEmoji,
        pinned: pinned ?? this.pinned,
        editedAt: editedAt ?? this.editedAt,
        poll: poll ?? this.poll,
        location: location,
        viewOnce: viewOnce,
      );

  /// The same message with its attachment gone, key and all.
  ///
  /// What opening a photo meant to be viewed once leaves behind: the bubble,
  /// with nothing in it that could open the picture again.
  Message withoutAttachment() => Message(
        id: id,
        body: body,
        sentAt: sentAt,
        isMine: isMine,
        kind: kind,
        state: state,
        voiceDuration: voiceDuration,
        waveform: waveform,
        senderName: senderName,
        senderAccountId: senderAccountId,
        expiresAt: expiresAt,
        clientId: clientId,
        replyToId: replyToId,
        replyPreview: replyPreview,
        replySender: replySender,
        reactions: reactions,
        receipts: receipts,
        reactionStickers: reactionStickers,
        notice: notice,
        sticker: sticker,
        customEmoji: customEmoji,
        pinned: pinned,
        editedAt: editedAt,
        poll: poll,
        location: location,
        viewOnce: viewOnce,
      );
}

/// What the last line of a chat row says, as a case.
///
/// The controller cannot write it: "Photo" is a word, and which word depends on
/// the reader. [text] is the one part that is never translated — a message
/// somebody wrote, or the name they gave a file.
/// What a chat list row shows on its second line.
///
/// [savedEmpty] is the one that is not a message: the personal area exists
/// before anything is in it, and an empty second line there reads as a chat
/// somebody abandoned rather than as a notebook nobody has written in yet.
enum ChatPreviewKind {
  empty,
  savedEmpty,
  typing,
  deleted,
  body,
  notice,
  photo,
  video,
  voice,
  file,

  /// A poll; [ChatPreview.text] is its question.
  poll,

  /// A place. Never its coordinates: the chat list is on screen far more
  /// often than the chat, and has no business showing where somebody is.
  location,
}

@immutable
class ChatPreview {
  const ChatPreview(this.kind, {this.text, this.notice});

  static const ChatPreview empty = ChatPreview(ChatPreviewKind.empty);

  final ChatPreviewKind kind;

  /// Written by a person: a message body or a file name. Shown as it was typed.
  final String? text;

  /// Set when [kind] is [ChatPreviewKind.notice] — the stored event, said in
  /// the reader's language at the moment the row is drawn.
  final SystemNotice? notice;
}

/// When the last message arrived, as a case rather than a formatted string.
///
/// "Yesterday" is a word, and 04.09. is one language's idea of a date. Both
/// belong to the screen.
enum ChatStampKind { none, time, yesterday, date }

@immutable
class ChatStamp {
  const ChatStamp(this.kind, {this.at});

  static const ChatStamp none = ChatStamp(ChatStampKind.none);

  final ChatStampKind kind;
  final DateTime? at;
}

/// What a list row says about how far somebody's keys have been checked.
///
/// Two marks and no third. "Not checked" is where every conversation starts,
/// and a mark on every row for it would be noise that teaches people to look
/// past the one mark that matters: a number that changed.
enum TrustMark {
  none,

  /// Compared, and every key still matches what was compared.
  verified,

  /// A key changed: since the comparison, or under a message that has not
  /// been looked at yet.
  changed,
}

@immutable
class ChatSummary {
  const ChatSummary({
    required this.id,
    required this.title,
    required this.preview,
    required this.timestamp,
    this.unreadCount = 0,
    this.isGroup = false,
    this.pinned = false,
    this.markedUnread = false,
    this.isPrivate = false,
    this.trust = TrustMark.none,
    this.previewKind = MessageKind.text,
    this.typing = false,
    this.avatarSeed = 0,
    this.avatarBytes,
    this.isSaved = false,
    this.isRequest = false,
    this.lookalikeOf,
  });

  /// Set when this is a request from somebody carrying the name of one of
  /// this account's contacts: that contact, and the username of whoever is
  /// really writing. See `ConversationController.lookalikeOf`.
  final ({String contact, String username})? lookalikeOf;

  final String id;
  final String title;

  /// Somebody not in the contacts wrote, and nobody has answered. The row
  /// offers to accept or block. See `ConversationController.isRequest`.
  final bool isRequest;

  /// Whether this row is the account's own Saved area.
  ///
  /// A flag rather than a title, because the word for it is translated and a
  /// model does not know which language the row will be drawn in.
  final bool isSaved;

  final ChatPreview preview;

  /// When, as a case. The row formats it for the locale it is drawn in — the
  /// same message reads "11:32" and "Gestern" on two phones in one chat.
  final ChatStamp timestamp;
  final int unreadCount;
  final bool isGroup;
  final bool pinned;

  /// Set on this device to come back to, with nothing new in it.
  final bool markedUnread;

  /// What the row and the Unread filter go by: something new, or a mark.
  bool get hasUnread => unreadCount > 0 || markedUnread;

  /// One of the private chats, on show because the code was typed. A hidden
  /// one never becomes a row at all.
  final bool isPrivate;

  /// For a person. Always [TrustMark.none] for a group, which has several
  /// people with several numbers and is never looked up, and for Saved, which
  /// is this account itself and has nobody to compare a number with.
  final TrustMark trust;

  final MessageKind previewKind;

  /// True while the other side is typing, which the row shows in the accent
  /// colour instead of the last message.
  final bool typing;

  final int avatarSeed;

  /// The decrypted profile picture, when this device has it.
  final Uint8List? avatarBytes;
}

// Calls and linked devices used to have models here, shaped for the demo data
// that fed them: a call had a `timestamp` that was the string "Yesterday", and
// a device had a `lastActive` that was the string "Last active: 2h ago". Both
// are gone with the fabricated lists. Devices are described by
// `LinkedDevice` in `core/security_controller.dart`, from what the server
// says; calls will get a model when there are calls.
