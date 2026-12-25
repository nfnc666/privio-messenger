import 'dart:async';
import 'dart:convert';
import 'dart:math';
import '../network/proxy_controller.dart';

import 'package:flutter/widgets.dart';

import '../calls/call.dart';
import '../calls/ice_servers.dart';
import '../calls/call_peer.dart';
import '../calls/call_security.dart';
import '../calls/call_signal.dart';
import '../crypto/privio_crypto.dart';
import '../crypto/safety_number.dart';
import '../core/failure.dart';
import '../core/secure_store.dart';
import '../media/attachment.dart';
import 'messaging_service.dart';

/// Runs calls: who is ringing, what a late signal means, and when it is over.
///
/// The media itself is libwebrtc's business, behind [CallPeer]. What lives
/// here is the part that goes wrong — a `hangUp` arriving for a call that
/// already ended, an ICE candidate arriving before the callee picked up, two
/// people calling each other at the same second — and all of it is testable
/// without a microphone or a second machine.
///
/// Signalling rides on the ordinary sealed payloads this app already sends, so
/// the SDP, which lists the addresses each device can be reached on, is
/// encrypted to the other device exactly as a sentence is.
class CallService extends ChangeNotifier {
  CallService({
    required MessagingService messaging,
    required CallPeerFactory peers,
    required Future<CallParty?> Function(String accountId) lookUp,
    Future<VerificationState> Function(String accountId)? verificationOf,
    IceServerCache? ice,
    SecureStore? store,
    Duration ringTimeout = const Duration(seconds: 45),
    DateTime Function() now = DateTime.now,
    Random? random,
  })  : _messaging = messaging,
        _peers = peers,
        _lookUp = lookUp,
        _verificationOf = verificationOf,
        _ice = ice,
        _store = store,
        _ringTimeout = ringTimeout,
        _now = now,
        _random = random ?? Random.secure();

  final MessagingService _messaging;
  final CallPeerFactory _peers;
  final Future<CallParty?> Function(String accountId) _lookUp;

  /// Whether the user has compared safety numbers with an account.
  ///
  /// A callback rather than a dependency on the crypto object, for the same
  /// reason [_peers] is one: the rules about when a call may happen should be
  /// testable without a Signal store behind them.
  final Future<VerificationState> Function(String accountId)? _verificationOf;
  final IceServerCache? _ice;
  final SecureStore? _store;
  final Duration _ringTimeout;
  final DateTime Function() _now;
  final Random _random;

  ActiveCall? _call;
  CallPeer? _peer;
  Timer? _ringing;
  StreamSubscription<String>? _candidates;
  StreamSubscription<CallPeerState>? _peerStates;
  StreamSubscription<void>? _video;

  /// The offer this device has been sent and not yet answered.
  String? _pendingOffer;

  /// Strict mode: only call people whose safety number has been confirmed.
  ///
  /// Off unless the user turned it on. Read from the store at sign-in, because
  /// a setting that only takes effect after a restart is a setting somebody
  /// will believe is on when it is not.
  bool _requireVerified = false;

  bool get requireVerified => _requireVerified;

  /// Clears the last refusal, once the person has read it.
  void clearFailure() {
    if (_failure == null) return;
    _failure = null;
    notifyListeners();
  }

  /// Turns strict mode on or off for the account signed in now.
  ///
  /// Takes effect on the next call, not on the next launch: a security setting
  /// that waits for a restart is one somebody will believe is on when it is not.
  Future<void> setRequireVerified(bool only, {String? accountId}) async {
    if (_requireVerified == only && accountId == null) return;
    _requireVerified = only;
    if (accountId != null) await _store?.writeVerifiedCallsOnly(accountId, only);
    notifyListeners();
  }

  /// Reads the setting back for [accountId] at sign-in.
  Future<void> loadSettings(String accountId) async {
    final only = await _store?.readVerifiedCallsOnly(accountId) ?? false;
    if (only == _requireVerified) return;
    _requireVerified = only;
    notifyListeners();
  }

  CallGuard get _guard => CallGuard(requireVerified: _requireVerified);

  /// Who the far end of the current call is, cryptographically. Fixed when the
  /// call is admitted and checked against every signal after that.
  CallPeerIdentity? _peerIdentity;

  /// The far end's DTLS certificate, as committed to in the description that
  /// set this call up. A second description naming another one is refused.
  String? _pinnedFingerprint;

  /// Calls that are over, newest last.
  ///
  /// A call ends once. Everything after that — a `hangUp` the other side sent
  /// twice, an envelope redelivered because the acknowledgement was lost, an
  /// offer this device is only now draining from a queue it could not reach
  /// while it was asleep — is about a call that is finished, and the phone
  /// must not ring for any of it.
  ///
  /// Bounded, because it is unbounded state on a long-running app otherwise,
  /// and a call from far enough back that it has fallen out of here would have
  /// been refused by [_isStale] long before.
  final List<String> _settled = [];

  /// Serialises outgoing signals; see [_send].
  Future<void> _sending = Future<void>.value();

  /// Candidates that arrived before there was a connection to give them to.
  ///
  /// The other side starts sending paths the moment it has any, which is
  /// routinely before the callee has picked up. Dropping them is not fatal —
  /// WebRTC will find another path or time out — but it costs seconds on every
  /// call, and on a restrictive network it is the difference between connecting
  /// and not.
  final List<String> _earlyCandidates = [];

  List<CallRecord> _history = const [];
  Failure? _failure;

  ActiveCall? get current => _call;

  /// The call's own video surfaces, or null when there is nothing to show.
  ///
  /// Exposed rather than the peer itself, so the screen can draw the picture
  /// without being handed the connection to poke at.
  Widget? get remoteVideo => _peer?.remoteView();
  Widget? get localVideo => _peer?.localView();
  List<CallRecord> get history => List.unmodifiable(_history);
  /// Why the last call could not be opened, as a case for the screen to say.
  Failure? get failure => _failure;

  /// True when a new call cannot be started because one is already up, here
  /// or in a group.
  bool get isBusy => (_call?.isLive ?? false) || (busyElsewhere?.call() ?? false);

  /// Whether this device is on a group call. Set by [PrivioServices]; the two
  /// kinds share one microphone and one pair of ears.
  bool Function()? busyElsewhere;

  /// Files a call of the other kind in the one list there is.
  Future<void> record(CallRecord record) async {
    await _remember(record);
    notifyListeners();
  }

  /// Reads the call log written by earlier runs.
  Future<void> load() async {
    final raw = await _store?.readCallLog();
    if (raw == null) {
      // Nothing written is nothing to show, not a reason to keep what was
      // shown before: the store may have been emptied since.
      if (_history.isEmpty) return;
      _history = const [];
      notifyListeners();
      return;
    }
    try {
      final decoded = jsonDecode(raw) as List<dynamic>;
      _history = [
        for (final entry in decoded) CallRecord.fromJson(entry as Map<String, dynamic>),
      ];
      notifyListeners();
    } on FormatException {
      // A log we cannot read is a log we drop. It is history, not a message,
      // and refusing to start over it would lock someone out of the screen.
      _history = const [];
    }
  }

  /// Places a call.
  ///
  /// Opens the microphone first: being told "Privio cannot use your
  /// microphone" before anyone's phone rings is better than after.
  Future<void> place(CallParty party, {CallMedia media = CallMedia.audio}) async {
    if (ProxyController.instance.blocksCalls) {
      _failure = const Failure(FailureKind.proxyCallsBlocked);
      notifyListeners();
      return;
    }
    if (isBusy) return;
    _failure = null;

    // Checked before the microphone opens, so somebody whose number changed is
    // told that rather than being shown a dialling screen that dies a second
    // later. The far end's key is not known yet — the answer brings it — so
    // what is checked here is what this device already holds about them.
    final verification = await _verification(party.accountId);
    if (verification == VerificationState.changed) {
      _failure = callFailure(CallRefusal.identityChanged, who: party.username);
      notifyListeners();
      return;
    }
    if (_requireVerified && verification != VerificationState.verified) {
      _failure = callFailure(CallRefusal.notVerified, who: party.username);
      notifyListeners();
      return;
    }

    final call = ActiveCall(
      id: _newCallId(),
      party: party,
      direction: CallDirection.outgoing,
      media: media,
      state: CallState.dialling,
      startedAt: _now(),
      cameraOn: media.isVideo,
      security: verification == VerificationState.verified
          ? CallSecurity.verified
          : CallSecurity.encrypted,
    );
    _call = call;
    notifyListeners();

    final peer = await _openPeer(media);
    if (peer == null) return;

    final offer = await peer.createOffer();
    // Our own description, checked with the same policy as theirs. If this
    // device's own stack ever produced something that could end in plain RTP,
    // sending it would be offering the other side the downgrade — and the
    // check that catches it is the one already written.
    final mine = _guard.admitSdp(offer);
    if (mine.refusal != null) {
      await _refuse(mine.refusal!);
      return;
    }

    try {
      await _send(
        party.username,
        CallSignal(
          callId: call.id,
          action: CallAction.offer,
          media: media,
          sdp: offer,
        ),
      );
    } on Object catch (error) {
      // The offer never left, so nothing is ringing anywhere. It used to stay
      // "dialling" with the microphone open while the error escaped to
      // nobody; now the call ends here, says why, and frees the microphone.
      await _finish(CallEnding.failed, tell: null);
      _failure = Failure.of(error, FailureKind.unreachableCheckConnection);
      notifyListeners();
      return;
    }
    _startRingTimeout();
  }

  /// Picks up the call that is ringing.
  Future<void> accept() async {
    if (ProxyController.instance.blocksCalls) {
      _failure = const Failure(FailureKind.proxyCallsBlocked);
      notifyListeners();
      return;
    }
    final call = _call;
    final offer = _pendingOffer;
    if (call == null || call.state != CallState.ringing || offer == null) return;
    _cancelRingTimeout();

    final peer = await _openPeer(call.media);
    if (peer == null) return;

    final answer = await peer.answerTo(offer);
    final mine = _guard.admitSdp(answer);
    if (mine.refusal != null) {
      await _refuse(mine.refusal!);
      return;
    }
    _pendingOffer = null;
    call.state = CallState.connecting;
    notifyListeners();
    _tellOwnDevices(call, CallAction.answer);
    await _send(
      call.party.username,
      CallSignal(
        callId: call.id,
        action: CallAction.answer,
        sdp: answer,
      ),
    );
    await _flushEarlyCandidates(peer);
  }

  /// Refuses the call that is ringing.
  Future<void> decline() async {
    final call = _call;
    if (call != null && call.isLive) _tellOwnDevices(call, CallAction.decline);
    await _finish(CallEnding.declined, tell: CallAction.decline);
  }

  /// Stops this account's other devices ringing for a call that has been
  /// dealt with on this one.
  void _tellOwnDevices(ActiveCall call, CallAction action) => unawaited(
        _messaging
            .tellOwnDevices(
              conversationId: call.party.accountId,
              isGroup: false,
              payload: MessagePayload.callSignal(CallSignal(callId: call.id, action: action)),
            )
            .catchError((Object _) {}),
      );

  /// Another of this account's devices picked the call up, or turned it down.
  ///
  /// Silent: the caller is told nothing, because from here there is nothing
  /// to tell, and it is not in the list as a call somebody missed.
  Future<void> handledElsewhere(CallSignal signal) async {
    final call = _call;
    final ringingHere =
        call != null && call.id == signal.callId && call.state == CallState.ringing;
    // Settled first, and whether or not it rang: the offer may still be on
    // its way.
    if (call?.id != signal.callId || ringingHere) _markSettled(signal.callId);
    if (ringingHere) {
      _cancelRingTimeout();
      call
        ..state = CallState.ended
        ..ending = CallEnding.hungUp;
      _pendingOffer = null;
      _earlyCandidates.clear();
      _peerIdentity = null;
      _pinnedFingerprint = null;
    }
    final kept = [
      for (final record in _history)
        if (record.id != signal.callId || !record.wasMissed) record,
    ];
    if (kept.length != _history.length) {
      _history = kept;
      await _store?.writeCallLog(jsonEncode([for (final r in kept) r.toJson()]));
    }
    notifyListeners();
  }

  /// The account is leaving this device, by signing out or by being wiped.
  ///
  /// A call that is up ends, which is what closes the microphone. And the list
  /// goes from memory as well as from disk: left here, it was the next
  /// account's list of whom the last one had spoken to, and the next call
  /// wrote it back.
  Future<void> forget({required bool tell}) async {
    await _finish(CallEnding.hungUp, tell: tell ? CallAction.hangUp : null);
    _call = null;
    _failure = null;
    _requireVerified = false;
    _settled.clear();
    await clearHistory();
  }

  /// Ends the call that is up, or gives up on one that is still ringing.
  Future<void> hangUp() => _finish(CallEnding.hungUp, tell: CallAction.hangUp);

  Future<void> toggleMute() async {
    final call = _call;
    if (call == null || _peer == null) return;
    call.muted = !call.muted;
    await _peer!.setMuted(call.muted);
    notifyListeners();
  }

  Future<void> toggleCamera() async {
    final call = _call;
    if (call == null || _peer == null) return;
    call.cameraOn = !call.cameraOn;
    await _peer!.setCameraOn(call.cameraOn);
    notifyListeners();
  }

  Future<void> toggleSpeaker() async {
    final call = _call;
    if (call == null || _peer == null) return;
    call.speakerOn = !call.speakerOn;
    await _peer!.setSpeakerOn(call.speakerOn);
    notifyListeners();
  }

  /// Forgets the call history on this device.
  Future<void> clearHistory() async {
    _history = const [];
    await _store?.writeCallLog(null);
    notifyListeners();
  }

  /// Handles one signal that arrived over the sealed channel.
  ///
  /// Everything that can arrive at the wrong moment arrives here, so this is
  /// where the rules about *which* call a signal belongs to live.
  /// [sentAt] is when the server stored the envelope this signal arrived in.
  /// It is what tells a call that is happening now from one that was over
  /// before this device woke up, so it is worth threading through from the
  /// envelope rather than reading the clock here.
  Future<void> handleSignal(
    String senderAccountId,
    CallSignal signal, {
    DateTime? sentAt,
    String? senderIdentityKey,
    PeerTrust senderTrust = PeerTrust.pinned,
    int? senderDeviceIndex,
  }) async {
    // A call that has already ended is not started again by anything that
    // arrives afterwards, whichever path it arrives on. This is the one check
    // that has to come before every other: the redelivered offer is the case
    // where everything below would otherwise do exactly the wrong thing.
    if (_settled.contains(signal.callId)) return;

    final call = _call;

    // An offer for the call that is already ringing, arriving a second time.
    // Rebuilding the call from it would restart the ring timeout, which is how
    // a duplicate delivery turns a missed call into one that rings forever.
    //
    // Unless it is not a duplicate. The same call id with a *different*
    // certificate in it is a replayed offer with the far end swapped out, and
    // the ringing screen already says who is calling. That one ends the call
    // rather than being quietly dropped.
    if (signal.action == CallAction.offer && call != null && call.id == signal.callId) {
      final sdp = signal.sdp;
      final pinned = _pinnedFingerprint;
      if (sdp != null && pinned != null) {
        final second = _guard.admitSdp(sdp, pinned: pinned);
        if (second.refusal != null) {
          await _refuse(second.refusal!);
        }
      }
      return;
    }

    // An offer that was already too old to answer when it got here. The device
    // was asleep, or off the network, and the caller has long since given up:
    // ringing now would be a phone going off for a call nobody is on the other
    // end of. It is filed as the missed call it is, and the caller is told
    // nothing, because there is nobody left listening.
    if (signal.action == CallAction.offer && _isStale(sentAt)) {
      await _missed(senderAccountId, signal, sentAt!);
      return;
    }

    // A signal about some other call. The common case is a `hangUp` for a call
    // that already ended on this side, which is not an error and must not
    // touch the call that is up now.
    if (call != null && call.isLive && signal.callId != call.id) {
      if (signal.action == CallAction.offer) {
        await _tellBusy(senderAccountId, signal.callId);
      }
      return;
    }

    // Everything from here on is about a call this device is on, so it has to
    // come from the person on it. The account id is the server's label and the
    // key is not, which is why both are checked: see [CallGuard.admitSignal].
    if (signal.action != CallAction.offer) {
      final expected = _peerIdentity;
      if (expected != null) {
        // Somebody with two devices picked up on one. What the other says —
        // that nobody answered, that it was turned down there — is about its
        // own ringing. It used to end the call that was up, three quarters of
        // a minute in, with a warning about a changed safety number. Not
        // followed either: this call is with the device it was made with.
        if (senderAccountId == expected.accountId && senderDeviceIndex != expected.deviceIndex) {
          return;
        }
        final refusal = _guard.admitSignal(
          expected: expected,
          accountId: senderAccountId,
          identityKey: senderIdentityKey,
          trust: senderTrust,
        );
        if (refusal != null) {
          await _refuse(refusal);
          return;
        }
      } else if (call != null && call.isLive && senderAccountId != call.party.accountId) {
        // An outgoing call that has not been answered yet has no key to check
        // against — the answer is the first thing that arrives through a
        // session. It does have a name: the one that was dialled. Without this,
        // anyone who learned the call id could feed network paths into a call
        // they are not on. DTLS would still refuse them the media, but they
        // would be steering where this device tries to send it.
        await _refuse(CallRefusal.wrongParty);
        return;
      }
    }

    switch (signal.action) {
      case CallAction.offer:
        await _ring(
          senderAccountId,
          signal,
          identityKey: senderIdentityKey,
          trust: senderTrust,
          deviceIndex: senderDeviceIndex,
        );
      case CallAction.answer:
        await _answered(
          senderAccountId,
          signal,
          identityKey: senderIdentityKey,
          trust: senderTrust,
          deviceIndex: senderDeviceIndex,
        );
      case CallAction.ice:
        await _candidate(signal);
      case CallAction.decline:
        await _remoteEnded(CallEnding.declined);
      case CallAction.busy:
        await _remoteEnded(CallEnding.busy);
      case CallAction.hangUp:
        await _remoteEnded(signal.ending ?? CallEnding.hungUp);
    }
  }

  /// Ends a call because a security check failed, and says which one.
  ///
  /// There is no other branch. A check that does not pass does not downgrade
  /// the call, retry it, or connect it and warn — it ends it, and the screen
  /// carries the reason.
  Future<void> _refuse(CallRefusal refusal) async {
    final who = _call?.party.username ?? '';
    _failure = callFailure(refusal, who: who);
    // The other side is told the call is over. It is not told why: the reason
    // is this device's finding about them, and a relay that learns which check
    // fired learns which check to avoid next time.
    await _finish(CallEnding.failed, tell: CallAction.hangUp);
    notifyListeners();
  }

  Future<void> _ring(
    String senderAccountId,
    CallSignal signal, {
    String? identityKey,
    PeerTrust trust = PeerTrust.pinned,
    int? deviceIndex,
  }) async {
    if (isBusy) {
      await _tellBusy(senderAccountId, signal.callId);
      return;
    }
    final party = await _lookUp(senderAccountId) ??
        CallParty(accountId: senderAccountId, username: 'unknown');

    // Both checks happen before the phone makes a sound. A call that is going
    // to be refused should not ring first: the ring is the claim that somebody
    // this device can name is on the line.
    final admitted = _guard.admit(
      accountId: senderAccountId,
      identityKey: identityKey,
      trust: trust,
      deviceIndex: deviceIndex,
      verification: await _verification(senderAccountId),
    );
    final offer = signal.sdp;
    final sdp = offer == null
        ? (fingerprint: null, refusal: CallRefusal.farEndNotBound)
        : _guard.admitSdp(offer);

    final refusal = admitted.refusal ?? sdp.refusal;
    if (refusal != null) {
      await _refuseIncoming(signal.callId, party, refusal);
      return;
    }

    _peerIdentity = admitted.identity;
    _pinnedFingerprint = sdp.fingerprint;
    _pendingOffer = offer;
    _earlyCandidates.clear();
    _call = ActiveCall(
      id: signal.callId,
      party: party,
      direction: CallDirection.incoming,
      media: signal.media,
      state: CallState.ringing,
      startedAt: _now(),
      security: admitted.identity!.security,
    );
    _startRingTimeout();
    notifyListeners();
  }

  /// Turns away an offer that failed a check, without ever ringing.
  ///
  /// It is still filed: a call that was refused is a thing that happened to
  /// the user, and a log that hides it is a log that hides exactly the events
  /// worth noticing.
  Future<void> _refuseIncoming(String callId, CallParty party, CallRefusal refusal) async {
    _markSettled(callId);
    _failure = callFailure(refusal, who: party.username);
    await _send(
      party.username,
      CallSignal(callId: callId, action: CallAction.hangUp, ending: CallEnding.failed),
    ).catchError((Object _) {});
    await _remember(
      CallRecord(
        id: callId,
        accountId: party.accountId,
        username: party.username,
        direction: CallDirection.incoming,
        media: CallMedia.audio,
        at: _now(),
        duration: Duration.zero,
        ending: CallEnding.failed,
      ),
    );
    notifyListeners();
  }

  /// What the user has made of that account's safety number.
  ///
  /// Unverified when nothing can answer, which is the honest reading: a call
  /// is never *called* verified on the strength of a question nobody asked.
  Future<VerificationState> _verification(String accountId) async =>
      await _verificationOf?.call(accountId) ?? VerificationState.unverified;

  /// Whether an offer stored at [sentAt] is older than anyone would still wait.
  ///
  /// The timestamp is the server's and the comparison is against this device's
  /// clock, so the two can disagree. A device running behind produces a
  /// negative age, which is read as "just now" rather than as a reason to
  /// throw the call away — the failure that matters is refusing a live call,
  /// not ringing for a stale one a moment longer than needed.
  bool _isStale(DateTime? sentAt) {
    if (sentAt == null) return false;
    final age = _now().difference(sentAt);
    return age > _ringTimeout;
  }

  /// Files an offer that arrived too late as the missed call it already was.
  Future<void> _missed(String senderAccountId, CallSignal signal, DateTime sentAt) async {
    _markSettled(signal.callId);
    final party = await _lookUp(senderAccountId) ??
        CallParty(accountId: senderAccountId, username: 'unknown');
    await _remember(
      CallRecord(
        id: signal.callId,
        accountId: party.accountId,
        username: party.username,
        direction: CallDirection.incoming,
        media: signal.media,
        // When they called, not when this device found out.
        at: sentAt,
        duration: Duration.zero,
        ending: CallEnding.unanswered,
      ),
    );
    notifyListeners();
  }

  void _markSettled(String callId) {
    if (_settled.contains(callId)) return;
    _settled.add(callId);
    if (_settled.length > _settledLimit) _settled.removeAt(0);
  }

  Future<void> _answered(
    String senderAccountId,
    CallSignal signal, {
    String? identityKey,
    PeerTrust trust = PeerTrust.pinned,
    int? deviceIndex,
  }) async {
    final call = _call;
    final peer = _peer;
    final answer = signal.sdp;
    if (call == null || peer == null || answer == null) return;
    if (call.state != CallState.dialling) return;

    // An outgoing call learns who it is really talking to here. Up to this
    // point it had a username the user picked; the answer is the first thing
    // that arrives through a session, so it is the first thing that proves
    // anything — including that the person who picked up is the person dialled.
    if (senderAccountId != call.party.accountId) {
      await _refuse(CallRefusal.wrongParty);
      return;
    }
    final admitted = _guard.admit(
      accountId: senderAccountId,
      identityKey: identityKey,
      trust: trust,
      deviceIndex: deviceIndex,
      verification: await _verification(senderAccountId),
    );
    if (admitted.refusal != null) {
      await _refuse(admitted.refusal!);
      return;
    }
    final sdp = _guard.admitSdp(answer, pinned: _pinnedFingerprint);
    if (sdp.refusal != null) {
      await _refuse(sdp.refusal!);
      return;
    }
    _peerIdentity = admitted.identity;
    _pinnedFingerprint = sdp.fingerprint;
    call.security = admitted.identity!.security;

    _cancelRingTimeout();
    call.state = CallState.connecting;
    notifyListeners();
    await peer.acceptAnswer(answer);
    await _flushEarlyCandidates(peer);
  }

  Future<void> _candidate(CallSignal signal) async {
    final candidate = signal.candidate;
    if (candidate == null) return;
    final peer = _peer;
    // Before there is a connection — the callee has not picked up yet — the
    // candidate is kept rather than dropped.
    if (peer == null) {
      _earlyCandidates.add(candidate);
      return;
    }
    await peer.addRemoteCandidate(candidate);
  }

  Future<void> _flushEarlyCandidates(CallPeer peer) async {
    final queued = List<String>.from(_earlyCandidates);
    _earlyCandidates.clear();
    for (final candidate in queued) {
      await peer.addRemoteCandidate(candidate);
    }
  }

  Future<void> _remoteEnded(CallEnding ending) => _finish(ending, tell: null);

  Future<void> _tellBusy(String senderAccountId, String callId) async {
    final party = await _lookUp(senderAccountId);
    if (party == null) return;
    await _send(
      party.username,
      CallSignal(callId: callId, action: CallAction.busy, ending: CallEnding.busy),
    );
    // Their call never rang here, but it happened: it belongs in the log as a
    // call that was not taken, not as nothing at all.
    await _remember(
      CallRecord(
        id: callId,
        accountId: party.accountId,
        username: party.username,
        direction: CallDirection.incoming,
        media: CallMedia.audio,
        at: _now(),
        duration: Duration.zero,
        ending: CallEnding.busy,
      ),
    );
  }

  /// The single way a call ends, whoever ended it and for whatever reason.
  ///
  /// One path rather than one per reason: every early return that skipped
  /// closing the peer would leave the microphone on after the call.
  Future<void> _finish(CallEnding ending, {required CallAction? tell}) async {
    final call = _call;
    if (call == null || !call.isLive) return;
    _cancelRingTimeout();
    call.state = CallState.ended;
    call.ending = ending;

    if (tell != null) {
      // Best effort: the other side may already be gone, and a call that
      // cannot be waved goodbye to still has to end here.
      unawaited(
        _send(call.party.username, CallSignal(callId: call.id, action: tell, ending: ending))
            .catchError((Object _) {}),
      );
    }

    await _closePeer();
    await _remember(
      CallRecord(
        id: call.id,
        accountId: call.party.accountId,
        username: call.party.username,
        direction: call.direction,
        media: call.media,
        at: call.startedAt,
        duration: call.connectedAt == null ? Duration.zero : _now().difference(call.connectedAt!),
        ending: ending,
      ),
    );
    _pendingOffer = null;
    _earlyCandidates.clear();
    // Bound to the call that just ended, and to nothing else. Carrying either
    // of these into the next call is how one call's far end becomes another
    // call's assumption.
    _peerIdentity = null;
    _pinnedFingerprint = null;
    _markSettled(call.id);
    notifyListeners();
  }

  Future<CallPeer?> _openPeer(CallMedia media) async {
    // Whatever was already fetched. Deliberately not a fresh request: asking
    // the server for relay details the moment a call starts would tell it a
    // call is starting, and the signalling is sealed precisely so it cannot
    // know that.
    final peer = _peers(_ice?.current.servers ?? const []);
    try {
      await peer.open(media: media);
    } on CallPeerException catch (failure) {
      _failure = failure.failure;
      await peer.close();
      await _finish(CallEnding.failed, tell: CallAction.hangUp);
      return null;
    }
    _peer = peer;
    _candidates = peer.localCandidates.listen(_sendCandidate);
    _peerStates = peer.states.listen(_onPeerState);
    // A picture turning up is a reason to redraw and nothing else, so it is
    // simply forwarded as a change.
    _video = peer.videoChanged.listen((_) => notifyListeners());
    return peer;
  }

  void _sendCandidate(String candidate) {
    final call = _call;
    if (call == null || !call.isLive) return;
    unawaited(
      _send(
        call.party.username,
        CallSignal(callId: call.id, action: CallAction.ice, candidate: candidate),
      ).catchError((Object _) {}),
    );
  }

  void _onPeerState(CallPeerState state) {
    final call = _call;
    if (call == null || !call.isLive) return;
    switch (state) {
      case CallPeerState.connected:
        call.connectedAt ??= _now();
        call.state = CallState.connected;
        notifyListeners();
      case CallPeerState.failed:
        unawaited(_finish(CallEnding.failed, tell: CallAction.hangUp));
      case CallPeerState.interrupted:
      case CallPeerState.connecting:
      case CallPeerState.idle:
      case CallPeerState.closed:
        break;
    }
  }

  Future<void> _closePeer() async {
    await _candidates?.cancel();
    await _peerStates?.cancel();
    await _video?.cancel();
    _candidates = null;
    _peerStates = null;
    _video = null;
    await _peer?.close();
    _peer = null;
  }

  /// Nobody picked up. Ends it the same way a person would.
  void _startRingTimeout() {
    _cancelRingTimeout();
    _ringing = Timer(_ringTimeout, () {
      unawaited(_finish(CallEnding.unanswered, tell: CallAction.hangUp));
    });
  }

  void _cancelRingTimeout() {
    _ringing?.cancel();
    _ringing = null;
  }

  /// Signals leave in the order they were made.
  ///
  /// They are sealed to a Signal session, which is a ratchet with a state:
  /// starting a second seal before the first has finished is asking one
  /// stateful thing to do two things at once. It also put candidates on the
  /// wire in whatever order the seals happened to finish, and `hangUp` could
  /// overtake the `answer` it was ending.
  Future<void> _send(String username, CallSignal signal) {
    // `then<void>`, because what comes back is a count of devices: a caller
    // that swallows a failed goodbye with a handler returning nothing was
    // answered with a second error about the type of the first.
    final next = _sending.then<void>(
      (_) => _messaging.sendPayload(username, MessagePayload.callSignal(signal)),
    );
    // The chain must survive a failed send: one unreachable candidate cannot be
    // allowed to block every signal after it, including the goodbye.
    _sending = next.then((_) {}).catchError((Object _) {});
    return next;
  }

  Future<void> _remember(CallRecord record) async {
    // Newest first, and capped: a call log is a record of who someone talks to,
    // so keeping it forever is keeping a target on the device forever.
    _history = [record, ..._history].take(_historyLimit).toList(growable: false);
    await _store?.writeCallLog(jsonEncode([for (final r in _history) r.toJson()]));
  }

  String _newCallId() {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    return bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  }

  static const int _historyLimit = 200;

  /// How many finished calls are remembered for the sake of refusing late
  /// signals about them. Generous: the entries are a hex string each.
  static const int _settledLimit = 100;

  @override
  void dispose() {
    _cancelRingTimeout();
    unawaited(_closePeer());
    super.dispose();
  }
}
