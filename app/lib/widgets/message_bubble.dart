import 'dart:async';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/sticker_controller.dart';
import '../l10n/app_localizations.dart';
import '../l10n/notice_text.dart';
import '../models/models.dart';
import '../theme/accent.dart';
import '../theme/motion.dart';
import '../theme/privio_colors.dart';
import 'custom_emoji_text.dart';
import 'disappearing_timer_sheet.dart';
import 'photo_viewer.dart';
import 'sticker_tile.dart';
import 'voice_bubble.dart';
import 'avatar.dart';
import 'chat_poll_card.dart';
import 'location_card.dart';

/// One message in a conversation.
///
/// Incoming bubbles sit on `surfaceRaised`, outgoing on `accentDim`, both with a
/// squared corner on the tail side — the shape from the mockups.
class MessageBubble extends StatelessWidget {
  const MessageBubble({
    required this.message,
    super.key,
    this.onLongPress,
    this.onTap,
    this.onStickerTap,
    this.onSenderTap,
    this.highlighted = false,
    this.selected = false,
    this.chatWith,
    this.myAccountId,
    this.onVote,
    this.joinsPrevious = false,
    this.joinsNext = false,
    this.onOpenOnce,
  });

  /// Whether the message above is from the same person, moments earlier.
  /// Such a run is drawn as one thought in several lines: the bubbles sit
  /// close, and only the last of them points at who said it.
  final bool joinsPrevious;

  /// Whether the message below continues this one in the same way.
  final bool joinsNext;

  /// The corner a bubble has where it meets the next of a run.
  static const Radius _joined = Radius.circular(7);

  /// The corner that points at the sender, on the last bubble of a run.
  static const Radius _tail = Radius.circular(4);

  /// What an incoming bubble is edged with, so that it is a shape on the
  /// wallpaper and not a darker patch of it.
  static const Color incomingEdge = Color(0x14FFFFFF);

  /// The time, the ticks and "edited", on this account's own bubbles. White
  /// let down to 64 %: on the lit corner of every accent it still measures
  /// over 4.5:1, which the grey used on black did not.
  static final Color metaOnOutgoing = PrivioColors.textPrimary.withValues(alpha: 0.64);

  /// This account, to show which answers of a poll it picked.
  final String? myAccountId;

  /// Casts this account's vote on a poll. Null where it cannot vote.
  final ValueChanged<Set<int>>? onVote;

  /// Opens a photo meant to be viewed once. Null where there is nothing this
  /// device may open: one's own, or one already opened.
  final VoidCallback? onOpenOnce;

  final Message message;

  /// The account whose one-to-one chat this bubble is in, or null in a group.
  ///
  /// Only used by `@name` taps: a mention of the person you are already talking
  /// to should come back to this chat rather than open a second copy of it.
  final String? chatWith;

  /// Drawn lit when a search sent the reader here, so the message they were
  /// looking for is the one they see rather than one of twenty on screen.
  final bool highlighted;

  /// Opens the reply-and-react sheet. Null in places where neither applies.
  final VoidCallback? onLongPress;

  /// Picks the entry out, or puts it back. Set only while Saved is choosing
  /// what to delete — a tap on a bubble does nothing anywhere else, and giving
  /// it a meaning would make every chat feel like a list to be ticked.
  final VoidCallback? onTap;

  /// Whether this entry is one of the chosen ones.
  final bool selected;

  /// Offers the pack a sticker came from. Null where there is nowhere to go.
  final VoidCallback? onStickerTap;

  /// Opens the sender's profile. Set in groups, where a name is drawn above the
  /// message and somebody reading it may have no idea who that is.
  ///
  /// The parent supplies the authenticated sender id; a profile is never
  /// resolved from the name drawn here, which anybody may choose.
  final VoidCallback? onSenderTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final mine = message.isMine;
    final meta = mine ? metaOnOutgoing : PrivioColors.textSecondary;

    // Not a bubble: a notice is about the conversation, not part of it, and
    // giving it a side would make it look like somebody said it.
    if (message.isNotice) {
      final notice = message.notice;
      return _Notice(
        // Built here rather than stored, so it is in the language this reader
        // has the app set to. `body` is the fallback for a notice filed before
        // the event was recorded alongside it: the sentence it was written
        // with, in the language it was written in, which is all there is.
        text: notice == null
            ? message.body
            : describeNotice(AppText.of(context), notice),
        // A lost message is not housekeeping, and must not read as if it were.
        icon: message.kind == MessageKind.undelivered
            ? Icons.report_gmailerrorred_rounded
            : Icons.timer_outlined,
        tint: message.kind == MessageKind.undelivered
            ? PrivioColors.warning
            : PrivioColors.textTertiary,
      );
    }

    return Align(
      alignment: mine ? Alignment.centerRight : Alignment.centerLeft,
      child: GestureDetector(
        onLongPress: onLongPress,
        onTap: onTap,
        child: Column(
          crossAxisAlignment: mine ? CrossAxisAlignment.end : CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
      Container(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context).width * 0.76,
        ),
        // Close to its own kind, apart from the other side: three points
        // between the lines of one thought, ten before somebody else speaks.
        margin: EdgeInsets.only(
          left: PrivioSpacing.gutter,
          right: PrivioSpacing.gutter,
          top: joinsPrevious ? 1.5 : 5,
          bottom: joinsNext ? 1.5 : 5,
        ),
        padding: const EdgeInsets.symmetric(
          horizontal: PrivioSpacing.md + 2,
          vertical: PrivioSpacing.sm + 1,
        ),
        decoration: BoxDecoration(
          color: selected
              ? context.accents.surface
              : mine
                  ? null
                  : PrivioColors.surfaceRaised,
          // This account's own words are lit from the top left, the way the
          // screen is. A flat fill was a rectangle; this is a surface.
          gradient: mine && !selected
              ? LinearGradient(
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                  colors: [context.accents.bubbleOutgoingLit, context.accents.bubbleOutgoing],
                )
              : null,
          border: highlighted || selected
              ? Border.all(color: context.accents.accent)
              : mine
                  ? null
                  : Border.all(color: incomingEdge),
          boxShadow: const [
            BoxShadow(color: Color(0x40000000), blurRadius: 6, offset: Offset(0, 2)),
          ],
          borderRadius: BorderRadius.only(
            topLeft: !mine && joinsPrevious ? _joined : PrivioRadius.bubble,
            topRight: mine && joinsPrevious ? _joined : PrivioRadius.bubble,
            bottomLeft: mine ? PrivioRadius.bubble : (joinsNext ? _joined : _tail),
            bottomRight: mine ? (joinsNext ? _joined : _tail) : PrivioRadius.bubble,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            if (message.isReply) _QuotedMessage(message: message, mine: mine),
            if (message.senderName != null || onSenderTap != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 2),
                child: InkWell(
                  onTap: onSenderTap,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (onSenderTap != null) ...[
                        PrivioAvatar(
                          label: message.senderName ?? AppText.of(context).contactProfileYou,
                          size: 24,
                          seed: (message.senderAccountId ?? '').hashCode.abs(),
                        ),
                        const SizedBox(width: PrivioSpacing.xs),
                      ],
                      Flexible(child: Text(
                        message.senderName ?? AppText.of(context).contactProfileYou,
                        style: theme.textTheme.labelMedium?.copyWith(color: context.accents.bright),
                      ),),
                    ],
                  ),
                ),
              ),
            if (message.kind == MessageKind.deleted)
              // Not blank, and not "message unavailable" either: somebody took
              // it back, and saying so is the difference between a hole in a
              // conversation and a chat that quietly rewrote itself.
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const Icon(
                    Icons.block_rounded,
                    size: 14,
                    color: PrivioColors.textTertiary,
                  ),
                  const SizedBox(width: PrivioSpacing.xs + 2),
                  Text(
                    mine
                        ? AppText.of(context).bubbleYouDeleted
                        : AppText.of(context).bubbleMessageDeleted,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: PrivioColors.textTertiary,
                      fontStyle: FontStyle.italic,
                    ),
                  ),
                ],
              )
            else if (message.kind == MessageKind.poll && message.poll != null)
              ChatPollCard(
                question: message.body,
                poll: message.poll!,
                myChoices: myAccountId == null
                    ? const {}
                    : message.poll!.choicesOf(myAccountId!),
                onVote: onVote,
              )
            else if (message.kind == MessageKind.location && message.location != null)
              LocationCard(point: message.location!)
            else if (message.isVoice)
              // A voice message renders itself: the waveform and the duration
              // come out of the sealed payload, so it is complete before the
              // audio has been fetched.
              VoiceBubble(message: message, mine: mine)
            else if (message.sticker != null)
              // Inside the bubble's column but drawn as a picture: it keeps the
              // reply quote, the sender's name and the ticks that every other
              // message has, and loses only the background — which would fight
              // with the sticker's own transparency.
              StickerMessage(
                sticker: message.sticker!,
                fallback: message.body,
                controller: PrivioScope.maybeOf(context)?.stickers,
                onTap: onStickerTap,
              )
            else if (message.viewOnce) ...[
              // Before the attachment branch, and that order is the point:
              // that one fetches and draws the picture as soon as the bubble
              // is on screen.
              _ViewOnce(message: message, mine: mine, onOpen: onOpenOnce),
              if (mine) _PhotoStatus(state: message.state),
            ]
            else ...[
              if (message.attachment != null) ...[
                _AttachmentView(attachment: message.attachment!),
                if (message.body.isNotEmpty) const SizedBox(height: PrivioSpacing.sm),
              ]
              // A photo that has not been anywhere yet has no attachment to
              // draw: the bytes are sealed in the outbox and the pointer does
              // not exist until the server takes them. Without this the bubble
              // was empty — a picture sent on a bad connection looked like a
              // message that had failed to say anything.
              else if (message.kind == MessageKind.photo) ...[
                _PhotoInFlight(state: message.state),
                if (message.body.isNotEmpty) const SizedBox(height: PrivioSpacing.sm),
              ],
              if (mine && message.kind == MessageKind.photo)
                _PhotoStatus(state: message.state),
              if (message.body.isNotEmpty)
                CustomEmojiText(
                  message: message,
                  controller: PrivioScope.maybeOf(context)?.stickers,
                  style: theme.textTheme.bodyMedium,
                  fromChatWith: chatWith,
                ),
            ],
            const SizedBox(height: 3),
            Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                // Before the time and never hidden: a line that changed after
                // somebody read it has to say so where they look for when it
                // was written.
                if (message.isEdited) ...[
                  Text(
                    AppText.of(context).bubbleEdited,
                    style: theme.textTheme.labelSmall?.copyWith(color: meta),
                  ),
                  const SizedBox(width: 4),
                ],
                Text(
                  _formatTime(message.sentAt),
                  style: theme.textTheme.labelSmall?.copyWith(color: meta),
                ),
                if (message.expiresAt != null) ...[
                  const SizedBox(width: 4),
                  _ExpiryCountdown(expiresAt: message.expiresAt!),
                ],
                if (mine) ...[
                  const SizedBox(width: 4),
                  // In a group the ticks alone cannot say what happened, so the
                  // count goes beside them until everyone has caught up.
                  if (message.receipts.isNotEmpty &&
                      message.state != DeliveryState.read) ...[
                    Text(
                      '${message.readCount > 0 ? message.readCount : message.deliveredCount}',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: message.readCount > 0
                            ? context.accents.bright
                            : meta,
                      ),
                    ),
                    const SizedBox(width: 2),
                  ],
                  _DeliveryTicks(state: message.state, quiet: meta),
                ],
              ],
            ),
          ],
        ),
      ),
            if (message.reactions.isNotEmpty)
              _Reactions(
                reactions: message.reactions,
                stickers: message.reactionStickers,
                controller: PrivioScope.maybeOf(context)?.stickers,
                mine: mine,
              ),
          ],
        ),
      ),
    );
  }

  static String _formatTime(DateTime time) =>
      '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}';
}

/// How long a message under a disappearing timer has left, beside the time it
/// was sent: a small clock and "2 h".
///
/// It used to be the clock alone. A reader could see that a message would go,
/// not when — and when is the thing somebody deciding what to say next, or
/// whether to save a detail before it goes, needs to know.
///
/// Waits exactly as long as the label stays the same, then redraws: once an
/// hour while hours are left, once a second only in the last minute. Nothing
/// is sent anywhere; the expiry was agreed inside the sealed message, and this
/// only reads it against the device's own clock.
class _ExpiryCountdown extends StatefulWidget {
  const _ExpiryCountdown({required this.expiresAt});

  final DateTime expiresAt;

  @override
  State<_ExpiryCountdown> createState() => _ExpiryCountdownState();
}

class _ExpiryCountdownState extends State<_ExpiryCountdown> {
  Timer? _next;

  @override
  void dispose() {
    _next?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final text = AppText.of(context);
    final left = DisappearingTimerSheet.remaining(
      text,
      widget.expiresAt.difference(clock.now()),
    );
    _next?.cancel();
    final changesIn = left.changesIn;
    _next = changesIn == null
        ? null
        : Timer(changesIn, () {
            if (mounted) setState(() {});
          });

    final style = Theme.of(context).textTheme.labelSmall;
    return Semantics(
      label: text.bubbleDisappearsIn(describeDuration(text, left.exact)),
      excludeSemantics: true,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.timer_outlined, size: 12, color: style?.color ?? PrivioColors.textTertiary),
          const SizedBox(width: 2),
          Text(left.label, style: style),
        ],
      ),
    );
  }
}

/// Renders an attachment: images inline once decrypted, everything else as a
/// file row. Nothing is fetched until the bubble is on screen, and nothing is
/// ever written to disk in the clear.
class _AttachmentView extends StatelessWidget {
  const _AttachmentView({required this.attachment});

  final Attachment attachment;

  @override
  Widget build(BuildContext context) {
    final controller = PrivioScope.of(context).conversations;

    return FutureBuilder<Uint8List?>(
      future: controller.attachmentBytes(attachment),
      builder: (context, snapshot) {
        if (snapshot.connectionState != ConnectionState.done) {
          return const _AttachmentPlaceholder(child: CircularProgressIndicator(strokeWidth: 2));
        }
        final bytes = snapshot.data;
        if (bytes == null) {
          return _FileRow(attachment: attachment, failed: true);
        }
        if (!attachment.isImage) {
          return _FileRow(attachment: attachment);
        }
        // Said as "Photo" to a screen reader, which otherwise had nothing for
        // it but the time underneath.
        return Semantics(
          button: true,
          label: AppText.of(context).chatsPreviewPhoto,
          child: GestureDetector(
            // A picture in a bubble is a thumbnail; a tap is how anybody expects
            // to see the whole of it. The viewer is handed the bytes that are
            // already decrypted here, so opening it fetches nothing and writes
            // nothing.
            onTap: () => PhotoViewer.open(context, bytes: bytes, name: attachment.fileName),
            child: ClipRRect(
              borderRadius: const BorderRadius.all(Radius.circular(12)),
              child: Image.memory(
                bytes,
                fit: BoxFit.cover,
                // A file that claims to be an image but is not must not take the
                // bubble down with it.
                errorBuilder: (_, __, ___) => _FileRow(attachment: attachment, failed: true),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// A photo meant to be viewed once, as a line rather than a picture.
///
/// No thumbnail, and nothing fetched until it is opened: a preview drawn in the
/// chat would be a second viewing that nobody chose. Tappable only while this
/// device can still open it.
class _ViewOnce extends StatelessWidget {
  const _ViewOnce({required this.message, required this.mine, this.onOpen});

  final Message message;
  final bool mine;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final text = AppText.of(context);
    final theme = Theme.of(context);
    final open = !mine && message.canOpenOnce && onOpen != null;
    final (IconData icon, String line) = mine
        ? (Icons.looks_one_outlined, text.bubbleViewOnceMine)
        : message.canOpenOnce
            ? (Icons.looks_one, text.bubbleViewOnceTap)
            : (Icons.done_rounded, text.bubbleViewOnceOpened);
    final content = Padding(
      padding: const EdgeInsets.symmetric(vertical: PrivioSpacing.xs),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            icon,
            size: 28,
            color: open ? context.accents.bright : PrivioColors.textTertiary,
          ),
          const SizedBox(width: PrivioSpacing.sm),
          Flexible(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(text.bubbleViewOnce, style: theme.textTheme.titleSmall),
                Text(
                  line,
                  style: theme.textTheme.bodySmall?.copyWith(color: PrivioColors.textTertiary),
                ),
              ],
            ),
          ),
        ],
      ),
    );
    if (!open) return content;
    return Semantics(
      button: true,
      child: GestureDetector(
        key: Key('view-once-${message.id}'),
        behavior: HitTestBehavior.opaque,
        onTap: onOpen,
        child: content,
      ),
    );
  }
}

/// A picture that is still on its way out, in the space the picture will take.
///
/// The bytes are in the outbox, sealed; there is nothing to show yet and a
/// blank bubble is worse than a box that says what is happening.
class _PhotoInFlight extends StatelessWidget {
  const _PhotoInFlight({required this.state});

  final DeliveryState state;

  @override
  Widget build(BuildContext context) {
    final failed = state == DeliveryState.failed;
    return _AttachmentPlaceholder(
      child: failed
          ? const Icon(Icons.error_outline_rounded, color: PrivioColors.danger)
          : const SizedBox(
              width: 22,
              height: 22,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
    );
  }
}

/// "Sending", "Sent", or "Not sent", under one's own photos.
///
/// Only one's own, and only while it is worth saying. `sent` is included
/// because the brief asks for it and because it is the moment the picture
/// actually left the phone — and it is not permanent noise: a delivery receipt
/// moves the message on to `delivered`, and the line goes with it. A photo
/// sitting on "Sent" for a long time is itself information.
class _PhotoStatus extends StatelessWidget {
  const _PhotoStatus({required this.state});

  final DeliveryState state;

  @override
  Widget build(BuildContext context) {
    final text = AppText.of(context);
    final label = switch (state) {
      DeliveryState.sending => text.photoStateSending,
      DeliveryState.queued => text.photoStateQueued,
      DeliveryState.failed => text.photoStateFailed,
      DeliveryState.sent => text.photoStateSent,
      DeliveryState.delivered || DeliveryState.read => null,
    };
    if (label == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: PrivioSpacing.xs),
      child: Text(
        label,
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: state == DeliveryState.failed
                  ? PrivioColors.danger
                  : PrivioColors.textTertiary,
            ),
      ),
    );
  }
}

class _AttachmentPlaceholder extends StatelessWidget {
  const _AttachmentPlaceholder({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
        width: 180,
        height: 120,
        alignment: Alignment.center,
        decoration: const BoxDecoration(
          color: PrivioColors.surfaceHigh,
          borderRadius: BorderRadius.all(Radius.circular(12)),
        ),
        child: child,
      );
}

class _FileRow extends StatelessWidget {
  const _FileRow({required this.attachment, this.failed = false});

  final Attachment attachment;
  final bool failed;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 38,
          height: 38,
          alignment: Alignment.center,
          decoration: const BoxDecoration(
            color: PrivioColors.surfaceHigh,
            borderRadius: BorderRadius.all(Radius.circular(10)),
          ),
          child: Icon(
            failed
                ? Icons.error_outline_rounded
                : attachment.isVideo
                    ? Icons.videocam_outlined
                    : Icons.insert_drive_file_outlined,
            size: 20,
            color: failed ? PrivioColors.danger : PrivioColors.textSecondary,
          ),
        ),
        const SizedBox(width: PrivioSpacing.sm),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 180),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                attachment.fileName ?? AppText.of(context).commonFile,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodyMedium,
              ),
              Text(
                failed
                    ? AppText.of(context).bubbleCouldNotOpen
                    : attachment.readableSize,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: failed ? PrivioColors.danger : PrivioColors.textTertiary,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

/// Sent is a single grey tick, delivered two, read two in accent green.
/// The tick marks beside an outgoing message.
///
/// In a group they move only once *everyone* has got that far: two ticks that
/// light up because one of seven people opened the app say something that is
/// not true. Until then the bubble carries a count instead, so "three of them
/// have seen it" is on screen rather than implied.
class _DeliveryTicks extends StatelessWidget {
  const _DeliveryTicks({required this.state, required this.quiet});

  final DeliveryState state;

  /// The colour of a mark that has nothing to announce yet.
  final Color quiet;

  @override
  Widget build(BuildContext context) =>
      // A tick that changes is the message getting somewhere, so the new mark
      // grows in where the old one was rather than replacing it in a frame.
      AnimatedSwitcher(
        duration: PrivioMotion.quick,
        transitionBuilder: PrivioMotion.swap(context),
        child: KeyedSubtree(key: ValueKey(state), child: _mark(context)),
      );

  Widget _mark(BuildContext context) {
    // Queued and failed are their own marks. A message waiting for a network
    // must not look like one that is on its way, and one that gave up must not
    // look like either.
    if (state == DeliveryState.queued) {
      return Icon(Icons.cloud_off_rounded, size: 13, color: quiet);
    }
    if (state == DeliveryState.failed) {
      return const Icon(Icons.error_outline_rounded, size: 14, color: PrivioColors.danger);
    }
    if (state == DeliveryState.sending) {
      return Icon(Icons.schedule_rounded, size: 13, color: quiet);
    }
    final read = state == DeliveryState.read;
    return Icon(
      state == DeliveryState.sent ? Icons.check_rounded : Icons.done_all_rounded,
      size: 15,
      color: read ? context.accents.bright : quiet,
    );
  }
}

class EncryptionNotice extends StatelessWidget {
  const EncryptionNotice({super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.all(PrivioSpacing.lg),
      padding: const EdgeInsets.symmetric(
        horizontal: PrivioSpacing.md,
        vertical: PrivioSpacing.md,
      ),
      decoration: BoxDecoration(
        color: context.accents.surface,
        borderRadius: const BorderRadius.all(PrivioRadius.card),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(Icons.lock_rounded, size: 15, color: context.accents.accent),
          const SizedBox(width: PrivioSpacing.sm),
          Expanded(
            child: Text(
              AppText.of(context).bubbleEncryptedNotice,
              style: Theme.of(context).textTheme.bodySmall?.copyWith(height: 1.4),
            ),
          ),
        ],
      ),
    );
  }
}

/// A line the app wrote about the conversation itself.
///
/// Centred and quiet, in the middle of the transcript rather than at one edge,
/// because it belongs to both sides equally — and it has no long-press menu:
/// there is nothing here to reply to, react to or take back.
class _Notice extends StatelessWidget {
  const _Notice({required this.text, required this.icon, required this.tint});

  final String text;
  final IconData icon;
  final Color tint;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: PrivioSpacing.xxxl,
          vertical: PrivioSpacing.sm,
        ),
        child: Row(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(icon, size: 13, color: tint),
            ),
            const SizedBox(width: PrivioSpacing.xs),
            Flexible(
              child: Text(
                text,
                textAlign: TextAlign.center,
                style: Theme.of(context)
                    .textTheme
                    .labelSmall
                    ?.copyWith(color: tint, height: 1.4),
              ),
            ),
          ],
        ),
      );
}

/// The quote above a reply.
///
/// Drawn from what travelled with the reply rather than looked up locally: the
/// original may have been deleted here, or expired on this device's timer, and
/// a reply that quotes nothing is a reply to nothing.
class _QuotedMessage extends StatelessWidget {
  const _QuotedMessage({required this.message, required this.mine});

  final Message message;
  final bool mine;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      margin: const EdgeInsets.only(bottom: PrivioSpacing.sm),
      padding: const EdgeInsets.fromLTRB(PrivioSpacing.sm, 4, PrivioSpacing.sm, 4),
      decoration: BoxDecoration(
        color: (mine ? Colors.black : PrivioColors.background).withValues(alpha: 0.28),
        borderRadius: const BorderRadius.all(Radius.circular(8)),
        border: Border(
          left: BorderSide(color: context.accents.accent, width: 3),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            message.replySender ?? AppText.of(context).commonReply,
            style: theme.textTheme.labelSmall?.copyWith(color: context.accents.bright),
          ),
          Text(
            message.replyPreview ?? '',
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall,
          ),
        ],
      ),
    );
  }
}

/// The reaction chips under a bubble.
///
/// Grouped by emoji with a count, because five people agreeing is one fact and
/// five chips would be five.
class _Reactions extends StatelessWidget {
  const _Reactions({
    required this.reactions,
    required this.stickers,
    required this.controller,
    required this.mine,
  });

  final Map<String, String> reactions;

  /// The custom items behind some of those characters, by account id. Always a
  /// subset: every reaction has a character, and only some have a picture.
  final Map<String, StickerRef> stickers;

  /// Null with no app around this widget: the chips fall back to characters.
  final StickerController? controller;

  final bool mine;

  @override
  Widget build(BuildContext context) {
    // Grouped by what is *shown*, which is the character for a plain reaction
    // and the item for a custom one — two different custom emoji that fall back
    // to the same character are two chips, because they are two things.
    final counts = <String, int>{};
    final pictures = <String, StickerRef>{};
    final characters = <String, String>{};
    for (final entry in reactions.entries) {
      final sticker = stickers[entry.key];
      final key = sticker == null ? entry.value : 'item:${sticker.itemId}';
      counts[key] = (counts[key] ?? 0) + 1;
      characters[key] = entry.value;
      if (sticker != null) pictures[key] = sticker;
    }

    return Padding(
      padding: EdgeInsets.only(
        left: mine ? 0 : PrivioSpacing.gutter + PrivioSpacing.sm,
        right: mine ? PrivioSpacing.gutter + PrivioSpacing.sm : 0,
        bottom: PrivioSpacing.xs,
      ),
      child: Wrap(
        spacing: 4,
        children: [
          for (final entry in counts.entries)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(
                color: PrivioColors.surfaceHigh,
                borderRadius: const BorderRadius.all(PrivioRadius.pill),
                border: Border.all(color: PrivioColors.border),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (pictures[entry.key] != null && controller != null)
                    StickerTile(
                      controller: controller!,
                      mediaId: pictures[entry.key]!.mediaId,
                      // The character the sender sent, so a chip whose picture
                      // cannot be fetched is still a reaction.
                      emoji: characters[entry.key] ?? '',
                      size: 16,
                    )
                  else
                    Text(characters[entry.key] ?? '', style: const TextStyle(fontSize: 12)),
                  if (entry.value > 1)
                    Padding(
                      padding: const EdgeInsets.only(left: 3),
                      child: Text('${entry.value}', style: const TextStyle(fontSize: 12)),
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
