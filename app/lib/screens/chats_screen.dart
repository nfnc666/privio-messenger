import 'dart:async';

import 'package:flutter/material.dart';

import '../core/app_state.dart';
import '../core/message_search.dart';
import '../l10n/app_localizations.dart';
import '../l10n/channel_text.dart';
import '../l10n/chat_text.dart';
import '../l10n/failure_text.dart';
import '../models/models.dart';
import '../theme/accent.dart';
import '../theme/privio_colors.dart';
import '../widgets/appear.dart';
import '../widgets/avatar.dart';
import '../widgets/block_dialog.dart';
import '../widgets/chat_list_row.dart';
import '../widgets/private_code_dialog.dart';
import '../widgets/search_field.dart';
import 'chat_screen.dart';
import 'contacts_screen.dart';
import 'distribution_lists_screen.dart';
import 'new_group_screen.dart';
import 'private_chats_screen.dart';
import '../widgets/large_title.dart';
import '../widgets/empty_glyph.dart';
import '../widgets/privio_menu.dart';

/// What a search turns the list into: the chats whose name or last line
/// matched, and then everything that was ever said matching it.
///
/// The search field used to filter the list of chats and nothing else, which
/// made it a search that could not find a message — the one thing anybody
/// opens a search box in a messenger to do.
class _Results extends StatelessWidget {
  const _Results({
    required this.chats,
    required this.hits,
    required this.rowBuilder,
    required this.onOpenHit,
  });

  final List<ChatSummary> chats;
  final List<SearchHit> hits;
  final Widget Function(ChatSummary) rowBuilder;
  final void Function(SearchHit) onOpenHit;

  @override
  Widget build(BuildContext context) {
    if (chats.isEmpty && hits.isEmpty) return const _NoResults();

    return ListView.builder(
      itemCount: (chats.isEmpty ? 0 : chats.length + 1) +
          (hits.isEmpty ? 0 : hits.length + 1),
      itemBuilder: (context, index) {
        var at = index;
        if (chats.isNotEmpty) {
          if (at == 0) return _SectionHeader(AppText.of(context).chatsSectionChats);
          at -= 1;
          if (at < chats.length) return rowBuilder(chats[at]);
          at -= chats.length;
        }
        if (at == 0) return _SectionHeader(AppText.of(context).chatsSectionMessages);
        final hit = hits[at - 1];
        return _HitRow(hit: hit, onTap: () => onOpenHit(hit));
      },
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader(this.label);

  final String label;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(
          PrivioSpacing.gutter,
          PrivioSpacing.md,
          PrivioSpacing.gutter,
          PrivioSpacing.sm,
        ),
        child: Text(
          label.toUpperCase(),
          style: Theme.of(context).textTheme.labelSmall?.copyWith(
                color: PrivioColors.textTertiary,
                letterSpacing: 1.1,
              ),
        ),
      );
}

/// One matching message: who and when, and the part of it that matched.
class _HitRow extends StatelessWidget {
  const _HitRow({required this.hit, required this.onTap});

  final SearchHit hit;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final snippet = MessageSearch.snippet(hit);
    final body = theme.textTheme.bodySmall ?? const TextStyle();

    return ListTile(
      onTap: onTap,
      leading: PrivioAvatar(
        label: hit.title,
        seed: hit.conversationId.hashCode.abs(),
      ),
      title: Row(
        children: [
          Expanded(
            child: Text(
              hit.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.titleSmall,
            ),
          ),
          Text(
            _when(AppText.of(context), hit.message.sentAt),
            style: theme.textTheme.labelSmall?.copyWith(color: PrivioColors.textTertiary),
          ),
        ],
      ),
      subtitle: Text.rich(
        TextSpan(
          children: [
            if (hit.message.isMine)
              TextSpan(
                text: AppText.of(context).chatsYouPrefix,
                style: body.copyWith(color: PrivioColors.textTertiary),
              ),
            TextSpan(text: snippet.text.substring(0, snippet.start), style: body),
            // The match itself, so the eye lands on the word that was typed
            // rather than on the middle of a paragraph.
            TextSpan(
              text: snippet.text.substring(snippet.start, snippet.end),
              style: body.copyWith(
                color: context.accents.accent,
                fontWeight: FontWeight.w600,
              ),
            ),
            TextSpan(text: snippet.text.substring(snippet.end), style: body),
          ],
        ),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
    );
  }

  static String _when(AppText text, DateTime at) {
    final now = DateTime.now();
    if (at.year == now.year && at.month == now.month && at.day == now.day) {
      return '${at.hour.toString().padLeft(2, '0')}:'
          '${at.minute.toString().padLeft(2, '0')}';
    }
    return formatDate(text, at);
  }
}

class _NoResults extends StatelessWidget {
  const _NoResults();

  @override
  Widget build(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(PrivioSpacing.xxl),
          child: Text(
            AppText.of(context).chatsNoSearchResults,
            textAlign: TextAlign.center,
            style: Theme.of(context)
                .textTheme
                .bodyMedium
                ?.copyWith(color: PrivioColors.textTertiary),
          ),
        ),
      );
}

/// The home list, built from the conversations this device has decrypted.
class ChatsScreen extends StatefulWidget {
  const ChatsScreen({super.key});

  @override
  State<ChatsScreen> createState() => _ChatsScreenState();
}

class _ChatsScreenState extends State<ChatsScreen> {
  int _filter = 0;
  String _query = '';

  /// The list comes in a row at a time when it first fills, and a chat that
  /// starts later slides in at the top.
  final _entrances = Entrances();

  /// Filtering and search both run on already-decrypted local data — no query
  /// ever reaches the server.
  List<ChatSummary> _visible(AppText text, List<ChatSummary> chats) {
    final query = _query.trim().toLowerCase();
    return chats.where((chat) {
      final matchesFilter = switch (_filter) {
        1 => chat.hasUnread,
        2 => chat.isGroup,
        _ => true,
      };
      // The name as the row draws it. Saved carries this account's own
      // username as its title and shows the word "Saved", so matching the
      // stored title would answer a search for your own username and not one
      // for the thing on screen.
      final title = chat.isSaved ? text.savedTitle : chat.title;
      final matchesQuery = query.isEmpty ||
          title.toLowerCase().contains(query) ||
          previewWords(text, chat.preview).toLowerCase().contains(query);
      return matchesFilter && matchesQuery;
    }).toList();
  }

  /// What a row or a heading is known by, so each arrives once.
  static Object _idOf(Object item) => item is ChatSummary ? item.id : 'heading:$item';

  /// Whether the list holds nothing but the personal area.
  ///
  /// Which is what an account with no conversations now looks like, since
  /// Saved is there from the first sign-in.
  static bool _onlySaved(List<ChatSummary> chats) =>
      chats.length == 1 && chats.single.isSaved;

  /// The list as it is drawn when nothing narrows it: headings (a `String`)
  /// and rows (a [ChatSummary]), in order.
  ///
  /// Saved first, as ever. Then what waits for an answer (requests), what
  /// somebody put on top themselves (pinned), what has something new in it
  /// (unread), and the rest. Each chat is in exactly one part: a pinned chat
  /// with something new stays under Pinned, where its owner put it, and its
  /// count says the rest.
  ///
  /// A heading only where there is something to tell apart. A list that is
  /// all one part gets none — a caption over the only part of a list is a
  /// caption about nothing.
  static List<Object> _sectioned(AppText text, List<ChatSummary> chats) {
    final saved = <ChatSummary>[];
    final parts = <String, List<ChatSummary>>{
      text.chatsSectionRequests: [],
      text.chatsSectionPinned: [],
      text.chatsFilterUnread: [],
      text.navChats: [],
    };
    for (final chat in chats) {
      final part = switch (chat) {
        ChatSummary(isSaved: true) => saved,
        ChatSummary(isRequest: true) => parts[text.chatsSectionRequests]!,
        ChatSummary(pinned: true) => parts[text.chatsSectionPinned]!,
        ChatSummary(hasUnread: true) => parts[text.chatsFilterUnread]!,
        _ => parts[text.navChats]!,
      };
      part.add(chat);
    }
    parts.removeWhere((_, rows) => rows.isEmpty);
    if (parts.length < 2) return chats;
    return [
      ...saved,
      for (final MapEntry(key: heading, value: rows) in parts.entries) ...[heading, ...rows],
    ];
  }

  /// Adds the sender of a request to the contacts, and says how it went.
  Future<void> _acceptRequest(BuildContext context, AppState state, ChatSummary chat) async {
    final text = AppText.of(context);
    final accepted = await state.conversations.acceptRequest(chat.id);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          accepted
              ? text.requestAccepted(chat.title)
              : state.conversations.failure?.words(text) ?? text.contactsCouldNotAdd,
        ),
      ),
    );
  }

  /// Blocks the sender of a request, after asking. The chat goes with them.
  Future<void> _blockRequest(BuildContext context, AppState state, ChatSummary chat) async {
    final text = AppText.of(context);
    if (!await confirmBlock(context, chat.title) || !context.mounted) return;
    final blocked = await state.conversations.block(chat.id);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(blocked ? text.chatBlocked(chat.title) : text.chatCouldNotBlock)),
    );
  }

  Widget _row(BuildContext context, AppState state, ChatSummary chat) => ChatListRow(
        chat: chat,
        onLongPress: () => unawaited(_chatActions(context, state, chat)),
        onAccept: () => unawaited(_acceptRequest(context, state, chat)),
        onBlock: () => unawaited(_blockRequest(context, state, chat)),
        onTap: () {
          state.conversations.markRead(chat.id);
          Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => ChatScreen(
                accountId: chat.id,
                title: chat.title,
                isGroup: chat.isGroup,
              ),
            ),
          );
        },
      );

  /// What can be done to a conversation rather than in it.
  Future<void> _chatActions(
    BuildContext context,
    AppState state,
    ChatSummary chat,
  ) async {
    final pinned = state.conversations.isPinned(chat.id);
    // Marking read only does more than drop a mark when something is really
    // waiting, and then it is the same as opening the chat — receipts and all,
    // if they are on. The note says which of the two this is.
    final waiting = chat.unreadCount > 0;
    final sendsReceipts = waiting && state.conversations.readReceiptsEnabled;
    final text = AppText.of(context);
    final action = await showModalBottomSheet<String>(
      context: context,
      backgroundColor: PrivioColors.surface,
      builder: (sheetContext) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: PrivioSpacing.sm),
            ListTile(
              leading: Icon(
                pinned ? Icons.push_pin_outlined : Icons.push_pin_rounded,
              ),
              title: Text(pinned ? text.chatsUnpin : text.chatsPin),
              subtitle: Text(text.chatsPinNote),
              onTap: () => Navigator.of(sheetContext).pop('pin'),
            ),
            ListTile(
              leading: Icon(
                chat.hasUnread ? Icons.mark_chat_read_outlined : Icons.mark_chat_unread_outlined,
              ),
              title: Text(chat.hasUnread ? text.chatsMarkRead : text.chatsMarkUnread),
              subtitle: Text(sendsReceipts ? text.chatsMarkReadReceiptsNote : text.chatsMarkNote),
              onTap: () => Navigator.of(sheetContext).pop('unread'),
            ),
            // Saved is a place, not a chat with somebody, and stays in view.
            if (!chat.isSaved)
              ListTile(
                leading: Icon(
                  chat.isPrivate ? Icons.lock_open_rounded : Icons.lock_outline_rounded,
                ),
                title: Text(chat.isPrivate ? text.chatsMakeOrdinary : text.chatsMakePrivate),
                subtitle: Text(chat.isPrivate ? text.chatsMarkNote : text.chatsMakePrivateNote),
                onTap: () => Navigator.of(sheetContext).pop('private'),
              ),
            // Last, and red: the one thing here that cannot be taken back.
            // One-to-one chats only — a group is left, not deleted, and Saved
            // is a place, not a chat.
            if (!chat.isSaved && !chat.isGroup)
              ListTile(
                leading: const Icon(Icons.delete_outline_rounded, color: PrivioColors.danger),
                title: Text(text.chatsDeleteChat, style: const TextStyle(color: PrivioColors.danger)),
                subtitle: Text(text.chatsDeleteChatNote),
                onTap: () => Navigator.of(sheetContext).pop('delete'),
              ),
            const SizedBox(height: PrivioSpacing.sm),
          ],
        ),
      ),
    );
    switch (action) {
      case 'pin':
        await state.conversations.togglePin(chat.id);
      case 'unread' when waiting:
        state.conversations.markRead(chat.id);
      case 'unread':
        state.conversations.setMarkedUnread(chat.id, marked: !chat.markedUnread);
      case 'private' when context.mounted:
        await _togglePrivate(context, state, chat);
      case 'delete' when context.mounted:
        await _deleteChat(context, state, chat);
    }
  }

  /// Deletes a one-to-one chat from this device, after asking.
  Future<void> _deleteChat(BuildContext context, AppState state, ChatSummary chat) async {
    final text = AppText.of(context);
    final yes = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: PrivioColors.surface,
        title: Text(text.chatsDeleteChatTitle(chat.title)),
        content: Text(text.chatsDeleteChatBody(chat.title)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(text.commonCancel),
          ),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: PrivioColors.danger),
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(text.commonDelete),
          ),
        ],
      ),
    );
    if (!(yes ?? false) || !context.mounted) return;
    if (state.conversations.deleteChat(chat.id)) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text.chatsChatDeleted)));
    }
  }

  /// Makes a chat private, setting up a code first if there is none yet, or
  /// makes a private one ordinary again.
  Future<void> _togglePrivate(BuildContext context, AppState state, ChatSummary chat) async {
    final conversations = state.conversations;
    if (chat.isPrivate) {
      conversations.setPrivate(chat.id, isPrivate: false);
      return;
    }
    if (!conversations.hasPrivateChatsCode) {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const PrivateChatsScreen()),
      );
      if (!context.mounted || !conversations.hasPrivateChatsCode) return;
    }
    if (!conversations.setPrivate(chat.id, isPrivate: true) || !context.mounted) return;
    if (!conversations.privateChatsShown) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(AppText.of(context).chatsMadePrivate)),
      );
    }
  }

  void _openHit(BuildContext context, AppState state, SearchHit hit) {
    state.conversations.markRead(hit.conversationId);
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ChatScreen(
          accountId: hit.conversationId,
          title: hit.title,
          isGroup: hit.isGroup,
          jumpTo: hit.message.clientId,
        ),
      ),
    );
  }

  /// Creating a group drops straight into it, which is what someone who just
  /// named a group and picked its members expects to happen.
  Future<void> _startGroup(BuildContext context, AppState state) async {
    final fallbackName = AppText.of(context).chatsGroupFallbackName;
    final groupId = await Navigator.of(context).push<String>(
      MaterialPageRoute<String>(builder: (_) => const NewGroupScreen()),
    );
    if (groupId == null || !context.mounted) return;

    final title = state.conversations.groupInfo(groupId)?.name ?? fallbackName;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ChatScreen(accountId: groupId, title: title, isGroup: true),
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback(
      (_) => PrivioScope.of(context).conversations.refreshGroups(),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = PrivioScope.of(context);
    final text = AppText.of(context);

    return ListenableBuilder(
      listenable: state.conversations,
      builder: (context, _) {
        final chats = _visible(AppText.of(context), state.conversations.chats);
        // Headings only over the whole list. Under "Unread" or "Groups" the
        // question is which chats match, and the answer is one plain list.
        final List<Object> items = _filter == 0 ? _sectioned(text, chats) : chats;
        _entrances.see(items.map(_idOf));

        return Scaffold(
          appBar: AppBar(
            leading: MenuButton.maybeOf(context),
            title: const LargeTitle('Privio'),
            // No refresh button. Messages arrive on their own — over the open
            // socket, on a push wake, and on a two-minute fallback poll — so a
            // button that says "check for messages" invites the reading that
            // they might not otherwise arrive. `drain()` is still called from
            // all three of those places; nothing about delivery changed.
            //
            // The link button that used to sit first here is gone. Joining a
            // group by link still works and is unchanged: an invitation is a
            // `/g/<code>` link, the operating system hands it to the app, and
            // `DeepLinkController` holds it until there is somewhere to open
            // it — see `_DeepLinkOpener` in `app.dart`. What this button added
            // was a box to paste that same link into by hand.
            actions: [
              // Only once there is a code. Before that there is nothing it
              // could show, and a lock that asks for a code nobody has set is
              // a question with no answer.
              if (state.conversations.hasPrivateChatsCode)
                state.conversations.privateChatsShown
                    ? IconButton(
                        key: const Key('private-hide'),
                        onPressed: state.conversations.hidePrivateChats,
                        icon: const Icon(Icons.lock_open_rounded),
                        tooltip: text.chatsHidePrivate,
                      )
                    : IconButton(
                        key: const Key('private-show'),
                        onPressed: () => showPrivateChatsWithCode(context),
                        icon: const Icon(Icons.lock_outline_rounded),
                        tooltip: text.chatsShowPrivate,
                      ),
              IconButton(
                key: const Key('lists-open'),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const DistributionListsScreen()),
                ),
                // Not the megaphone: that is the Channels tab, one row below
                // on the same screen, and one picture meaning two things is a
                // picture that means neither. A list sends one text out to
                // several people, each in their own chat.
                icon: const Icon(Icons.forward_to_inbox_outlined),
                tooltip: text.listsTitle,
              ),
              IconButton(
                onPressed: () => _startGroup(context, state),
                icon: const Icon(Icons.group_add_outlined),
                tooltip: text.chatsNewGroupTooltip,
              ),
              IconButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const ContactsScreen()),
                ),
                icon: const Icon(Icons.edit_square),
                tooltip: text.chatsNewChatTooltip,
              ),
              const SizedBox(width: PrivioSpacing.xs),
            ],
          ),
          body: Column(
            children: [
              PrivioSearchField(
                hintText: text.commonSearch,
                onChanged: (value) => setState(() => _query = value),
              ),
              const SizedBox(height: PrivioSpacing.xs),
              FilterChips(
                labels: [
                  text.chatsFilterAll,
                  text.chatsFilterUnread,
                  text.chatsFilterGroups,
                ],
                selectedIndex: _filter,
                onSelected: (index) => setState(() => _filter = index),
              ),
              const SizedBox(height: PrivioSpacing.sm),
              Expanded(
                child: _query.trim().isEmpty
                    ? (chats.isEmpty
                        ? const _EmptyChats()
                        : RefreshIndicator(
                            color: context.accents.accent,
                            backgroundColor: PrivioColors.surface,
                            onRefresh: state.conversations.drain,
                            child: ListView.builder(
                              // Saved is always in the list, so "no chats yet"
                              // is now a list of exactly one row. The panel
                              // that says where to start goes under it rather
                              // than instead of it — losing the way to add a
                              // first contact would be a steep price for a
                              // notebook nobody has written in yet.
                              itemCount: items.length + (_onlySaved(chats) ? 1 : 0),
                              itemBuilder: (context, index) => index < items.length
                                  ? _entrances.wrap(
                                      id: _idOf(items[index]),
                                      child: switch (items[index]) {
                                        final ChatSummary chat => _row(context, state, chat),
                                        final heading => _SectionHeader('$heading'),
                                      },
                                    )
                                  : const Padding(
                                      padding: EdgeInsets.only(top: PrivioSpacing.xxxl),
                                      child: Appear(child: _EmptyChats()),
                                    ),
                            ),
                          ))
                    : _Results(
                        chats: chats,
                        hits: state.conversations.searchMessages(_query),
                        rowBuilder: (chat) => _row(context, state, chat),
                        onOpenHit: (hit) => _openHit(context, state, hit),
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _EmptyChats extends StatelessWidget {
  const _EmptyChats();

  static Future<void> _addAndOpen(BuildContext context) async {
    final username = await showAddContactSheet(context);
    if (username == null || !context.mounted) return;
    final state = PrivioScope.of(context);
    final accountId = await state.conversations.openConversation(username);
    if (accountId == null || !context.mounted) return;
    final contact = state.conversations.contacts
        .where((c) => c.username == username)
        .firstOrNull;
    await Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => ChatScreen(
          accountId: accountId,
          title: contact?.displayName ?? username,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final text = AppText.of(context);
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: PrivioSpacing.xxxl),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const EmptyGlyph(Icons.chat_bubble_outline_rounded),
            const SizedBox(height: PrivioSpacing.md),
            Text(text.chatsEmptyTitle, style: theme.textTheme.titleMedium),
            const SizedBox(height: PrivioSpacing.xs),
            Text(
              text.chatsEmptyBody,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall,
            ),
            const SizedBox(height: PrivioSpacing.xl),
            // The button says "add a contact", so it asks for one, and then
            // opens the conversation the sentence above promised. It used to
            // open the contact list, where the obvious next move — typing the
            // name into the search — found nobody.
            FilledButton(
              onPressed: () => unawaited(_addAndOpen(context)),
              child: Text(text.chatsAddContact),
            ),
          ],
        ),
      ),
    );
  }
}

