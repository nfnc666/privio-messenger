import 'dart:async';

import 'package:flutter/material.dart';

import '../calls/call_security.dart';
import '../calls/group_call.dart';
import '../core/app_state.dart';
import '../l10n/app_localizations.dart';
import '../theme/accent.dart';
import '../theme/privio_colors.dart';
import '../widgets/avatar.dart';
import 'call_screen.dart';

/// The screen a call in a group happens on.
///
/// Everybody this device has a connection with is on it, each with what was
/// checked about them. That is the whole protection against somebody listening
/// in: there is no server in the middle to add anybody, and a connection
/// nobody can see does not exist.
class GroupCallScreen extends StatefulWidget {
  const GroupCallScreen({required this.call, super.key});

  final ActiveGroupCall call;

  @override
  State<GroupCallScreen> createState() => _GroupCallScreenState();
}

class _GroupCallScreenState extends State<GroupCallScreen> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && widget.call.state == GroupCallState.connected) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final calls = PrivioScope.of(context).services.groupCalls;
    final text = AppText.of(context);
    final theme = Theme.of(context);
    final call = widget.call;
    final ringing = call.state == GroupCallState.ringing;

    return Scaffold(
      backgroundColor: PrivioColors.background,
      body: SafeArea(
        child: Column(
          children: [
            const SizedBox(height: PrivioSpacing.xxl),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: PrivioSpacing.gutter),
              child: Text(
                call.name,
                textAlign: TextAlign.center,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.headlineSmall,
              ),
            ),
            const SizedBox(height: PrivioSpacing.sm),
            Text(_status(text, call), style: theme.textTheme.bodyMedium),
            const SizedBox(height: PrivioSpacing.md),
            _Padlock(verified: call.allVerified),
            const SizedBox(height: PrivioSpacing.lg),
            Expanded(
              child: Center(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(PrivioSpacing.gutter),
                  child: Column(
                    children: [
                      Wrap(
                        alignment: WrapAlignment.center,
                        spacing: PrivioSpacing.lg,
                        runSpacing: PrivioSpacing.xl,
                        children: [
                          for (final member in call.members)
                            _Person(
                              key: ValueKey('group-call-${member.party.accountId}'),
                              member: member,
                              ringing: ringing,
                            ),
                        ],
                      ),
                      if (!ringing)
                        for (final member in call.members)
                          if (member.refusal case final refusal?)
                            _Refused(who: member.party.label, refusal: refusal),
                    ],
                  ),
                ),
              ),
            ),
            if (ringing)
              RingingCallControls(onAccept: calls.accept, onDecline: calls.decline)
            else
              InCallControls(
                muted: call.muted,
                speakerOn: call.speakerOn,
                video: false,
                cameraOn: false,
                onMute: calls.toggleMute,
                onSpeaker: calls.toggleSpeaker,
                onCamera: () async {},
                onHangUp: calls.leave,
              ),
            const SizedBox(height: PrivioSpacing.xxxl),
          ],
        ),
      ),
    );
  }

  String _status(AppText text, ActiveGroupCall call) {
    switch (call.state) {
      case GroupCallState.ringing:
        return text.groupCallIncoming;
      case GroupCallState.waiting:
        return text.groupCallWaiting;
      case GroupCallState.connected:
        final duration = call.durationAt(DateTime.now()) ?? Duration.zero;
        final minutes = duration.inMinutes.toString().padLeft(2, '0');
        final seconds = (duration.inSeconds % 60).toString().padLeft(2, '0');
        return '$minutes:$seconds';
      case GroupCallState.ended:
        return text.callEnded;
    }
  }
}

class _Padlock extends StatelessWidget {
  const _Padlock({required this.verified});

  final bool verified;

  @override
  Widget build(BuildContext context) {
    final text = AppText.of(context);
    return Row(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(
          verified ? Icons.verified_user_rounded : Icons.lock_rounded,
          size: 12,
          color: PrivioColors.textTertiary,
        ),
        const SizedBox(width: PrivioSpacing.xs),
        Flexible(
          child: Text(
            verified ? text.callEncryptedVerified : text.callEncrypted,
            style: Theme.of(context).textTheme.labelSmall,
          ),
        ),
      ],
    );
  }
}

class _Person extends StatelessWidget {
  const _Person({required this.member, required this.ringing, super.key});

  final GroupCallMember member;
  final bool ringing;

  @override
  Widget build(BuildContext context) {
    final text = AppText.of(context);
    final theme = Theme.of(context);
    final state = PrivioScope.of(context);
    final party = member.party;
    final here = ringing || member.state == GroupLinkState.connected;
    final refused = !ringing && member.refusal != null;

    final line = switch (member.state) {
      _ when ringing => null,
      GroupLinkState.connected => null,
      GroupLinkState.connecting => text.callConnecting,
      GroupLinkState.lost => text.groupCallNotReached,
    };

    return SizedBox(
      width: 104,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Stack(
            clipBehavior: Clip.none,
            children: [
              Opacity(
                opacity: here ? 1 : 0.4,
                child: PrivioAvatar(
                  label: party.label,
                  size: 72,
                  seed: party.accountId.hashCode.abs(),
                  imageBytes: state.conversations.avatarFor(party.accountId),
                ),
              ),
              if (member.security == CallSecurity.verified)
                Positioned(
                  right: -2,
                  bottom: -2,
                  child: Container(
                    padding: const EdgeInsets.all(3),
                    decoration: const BoxDecoration(
                      color: PrivioColors.background,
                      shape: BoxShape.circle,
                    ),
                    child: Icon(
                      Icons.verified_user_rounded,
                      size: 18,
                      color: context.accents.accent,
                      semanticLabel: text.callEncryptedVerified,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: PrivioSpacing.sm),
          Text(
            party.label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleSmall,
          ),
          if (line != null)
            Text(
              line,
              textAlign: TextAlign.center,
              style: theme.textTheme.labelSmall?.copyWith(
                color: refused ? PrivioColors.danger : null,
              ),
            ),
        ],
      ),
    );
  }
}

/// Why somebody was refused, by name and by check. Somebody whose security
/// number changed is not the same news as somebody in a tunnel, and that the
/// call goes on without them is part of it.
class _Refused extends StatelessWidget {
  const _Refused({required this.who, required this.refusal});

  final String who;
  final CallRefusal refusal;

  @override
  Widget build(BuildContext context) {
    final text = AppText.of(context);
    return Container(
      margin: const EdgeInsets.only(top: PrivioSpacing.xl),
      padding: const EdgeInsets.all(PrivioSpacing.md),
      decoration: BoxDecoration(
        color: PrivioColors.surface,
        borderRadius: const BorderRadius.all(PrivioRadius.card),
        border: Border.all(color: PrivioColors.danger.withValues(alpha: 0.4)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Icon(Icons.gpp_bad_outlined, size: 20, color: PrivioColors.danger),
          const SizedBox(width: PrivioSpacing.sm),
          Expanded(
            child: Text(
              switch (refusal) {
                CallRefusal.identityChanged => text.groupCallKeyChanged(who),
                CallRefusal.notVerified => text.groupCallNotVerified(who),
                CallRefusal.mediaNotEncrypted => text.groupCallNotEncrypted(who),
                CallRefusal.farEndNotBound ||
                CallRefusal.certificateChanged ||
                CallRefusal.wrongParty =>
                  text.groupCallNotProven(who),
              },
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ),
        ],
      ),
    );
  }
}
