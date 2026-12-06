import 'package:flutter/material.dart';

import '../models/models.dart';
import '../l10n/app_localizations.dart';
import '../l10n/chat_text.dart';
import '../theme/accent.dart';
import '../theme/motion.dart';
import '../theme/privio_colors.dart';
import 'appear.dart';
import 'avatar.dart';
import 'trust_badge.dart';

/// A row in the Chats list: avatar, name, preview, timestamp, unread pill.
class ChatListRow extends StatelessWidget {
  const ChatListRow({
    required this.chat,
    super.key,
    this.onTap,
    this.onLongPress,
    this.onAccept,
    this.onBlock,
  });

  final ChatSummary chat;
  final VoidCallback? onTap;

  /// Answers a contact request from the row itself. Shown only while
  /// [ChatSummary.isRequest] holds and both are given: somebody who did not
  /// ask to hear from this person should not have to open the chat to say so.
  final VoidCallback? onAccept;
  final VoidCallback? onBlock;

  /// Opens what can be done to the conversation itself, as opposed to opening
  /// it. Null where a row is only ever a way in — search results, for one.
  final VoidCallback? onLongPress;

  /// The two answers to a request: small enough to sit under a preview line,
  /// tall enough for a thumb.
  static const ButtonStyle _requestButton = ButtonStyle(
    minimumSize: WidgetStatePropertyAll(Size(0, 36)),
    padding: WidgetStatePropertyAll(
      EdgeInsets.symmetric(horizontal: PrivioSpacing.lg),
    ),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
    visualDensity: VisualDensity.compact,
  );

  /// How large the picture beside a chat is. Large enough to be a face and
  /// not a bullet point: the list is a list of people.
  static const double avatarSize = 52;

  static const Map<MessageKind, IconData> _previewIcons = {
    MessageKind.voice: Icons.mic_rounded,
    MessageKind.photo: Icons.photo_outlined,
    MessageKind.video: Icons.videocam_outlined,
    MessageKind.file: Icons.insert_drive_file_outlined,
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = AppText.of(context);
    final icon = _previewIcons[chat.previewKind];
    final hasUnread = chat.hasUnread;

    return InkWell(
      onTap: onTap,
      onLongPress: onLongPress,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: PrivioSpacing.gutter,
          vertical: PrivioSpacing.sm + 2,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            // Saved wears a bookmark rather than an avatar. Drawing your own
            // initials here would make the row look like a chat with somebody
            // who happens to share your name.
            if (chat.isSaved)
              Container(
                width: avatarSize,
                height: avatarSize,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [context.accents.dim, context.accents.surface],
                  ),
                  border: Border.all(color: context.accents.accent.withValues(alpha: 0.35)),
                ),
                child: Icon(
                  Icons.bookmark_rounded,
                  size: 24,
                  color: context.accents.accent,
                ),
              )
            else
              PrivioAvatar(
                label: chat.title,
                size: avatarSize,
                seed: chat.avatarSeed,
                isGroup: chat.isGroup,
                imageBytes: chat.avatarBytes,
              ),
            const SizedBox(width: PrivioSpacing.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      if (chat.pinned) ...[
                        const Icon(Icons.push_pin_rounded, size: 13, color: PrivioColors.textTertiary),
                        const SizedBox(width: 4),
                      ],
                      // Only ever drawn while the private chats are on show,
                      // so it is there to say which rows will go again.
                      if (chat.isPrivate) ...[
                        Semantics(
                          label: text.chatsPrivateLabel,
                          child: const Icon(
                            Icons.lock_outline_rounded,
                            size: 13,
                            color: PrivioColors.textTertiary,
                          ),
                        ),
                        const SizedBox(width: 4),
                      ],
                      // Flexible, so the mark sits right after the name rather
                      // than at the far edge, and a long name still gives way.
                      Flexible(
                        child: Text(
                          chat.isSaved ? text.savedTitle : chat.title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium,
                        ),
                      ),
                      TrustBadge(chat.trust),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Row(
                    children: [
                      if (icon != null && !chat.typing) ...[
                        Icon(icon, size: 14, color: PrivioColors.textSecondary),
                        const SizedBox(width: 4),
                      ],
                      Expanded(
                        child: Text(
                          previewWords(text, chat.preview),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: chat.typing
                              ? theme.textTheme.bodySmall?.copyWith(
                                  color: context.accents.accent,
                                )
                              // A chat with something new reads a step
                              // brighter, so the list can be scanned for
                              // what is waiting without reading the counts.
                              : theme.textTheme.bodySmall?.copyWith(
                                  fontSize: 14,
                                  color: hasUnread
                                      ? PrivioColors.textPrimary.withValues(alpha: 0.86)
                                      : PrivioColors.textSecondary,
                                ),
                        ),
                      ),
                    ],
                  ),
                  // A stranger with a contact's name: said on the row, before
                  // the chat is even opened.
                  if (chat.lookalikeOf case final clash?)
                    Padding(
                      padding: const EdgeInsets.only(top: PrivioSpacing.xs),
                      child: Text(
                        text.requestLookalike(clash.contact, clash.username),
                        key: const Key('request-lookalike'),
                        style: theme.textTheme.labelSmall?.copyWith(color: PrivioColors.warning),
                      ),
                    ),
                  Reveal(
                    visible: chat.isRequest && onAccept != null && onBlock != null,
                    child: Padding(
                      padding: const EdgeInsets.only(top: PrivioSpacing.sm),
                      // A Wrap, not a Row: beside a face-sized picture, in a
                      // long language or at large text, the two answers do not
                      // always fit on one line, and the second one moving down
                      // is better than either being cut off.
                      child: Wrap(
                        spacing: PrivioSpacing.sm,
                        runSpacing: PrivioSpacing.xs,
                        children: [
                          FilledButton(
                            onPressed: onAccept,
                            style: _requestButton,
                            child: Text(text.requestAccept),
                          ),
                          TextButton(
                            onPressed: onBlock,
                            style: _requestButton.copyWith(
                              foregroundColor:
                                  const WidgetStatePropertyAll(PrivioColors.danger),
                            ),
                            child: Text(text.chatBlock),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: PrivioSpacing.sm),
            Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  stampWords(text, chat.timestamp),
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: hasUnread ? context.accents.accent : PrivioColors.textTertiary,
                  ),
                ),
                const SizedBox(height: 6),
                // The count pops when it changes, so a new message in a chat
                // further down the list is noticed without reading every row.
                AnimatedSwitcher(
                  duration: PrivioMotion.quick,
                  transitionBuilder: PrivioMotion.swap(context),
                  child: chat.unreadCount > 0
                      ? Container(
                          key: ValueKey(chat.unreadCount),
                          constraints: const BoxConstraints(minWidth: 22),
                          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                          decoration: BoxDecoration(
                            color: context.accents.accent,
                            borderRadius: const BorderRadius.all(PrivioRadius.pill),
                            // Lit from within: the one thing in a row that is
                            // asking to be looked at.
                            boxShadow: [
                              BoxShadow(
                                color: context.accents.accent.withValues(alpha: 0.45),
                                blurRadius: 10,
                              ),
                            ],
                          ),
                          child: Text(
                            '${chat.unreadCount}',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              fontSize: 12,
                              height: 16 / 12,
                              fontWeight: FontWeight.w700,
                              color: context.accents.onAccent,
                            ),
                          ),
                        )
                      // Marked unread with nothing new: a dot, because a count
                      // would claim messages that are not there.
                      : chat.markedUnread
                          ? Semantics(
                              key: const ValueKey('marked'),
                              label: text.chatsMarkedUnread,
                              child: SizedBox(
                                height: 22,
                                child: Center(
                                  child: Container(
                                    width: 10,
                                    height: 10,
                                    decoration: BoxDecoration(
                                      color: context.accents.accent,
                                      shape: BoxShape.circle,
                                    ),
                                  ),
                                ),
                              ),
                            )
                          : const SizedBox(key: ValueKey(0), height: 22),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
