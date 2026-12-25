import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../calls/call.dart';
import '../calls/call_peer.dart';
import '../calls/call_security.dart';
import '../calls/call_signal.dart';
import '../calls/group_call.dart';
import '../core/failure.dart';
import '../crypto/privio_crypto.dart';
import '../crypto/safety_number.dart';
import '../network/proxy_controller.dart';

/// Calls between the people of a small group, by voice.
///
/// There is no server in the middle that mixes or forwards, and so nobody who
/// could listen or say who spoke. Everybody has a connection of their own to
/// everybody else, encrypted between the two devices at its ends exactly as a
/// call between two people is, and checked by the same [CallGuard]. That is
/// also why the group is small: each phone sends its voice once per person.
///
/// Two rules carry most of what is below:
///
/// * **Who offers.** Both ends of a connection learn of each other at about the
///   same time and would both start. The one whose account id sorts first does;
///   the other waits.
/// * **Whom to believe.** A signal counts only from somebody the server lists
///   as a member of that group, opened under the key this device holds for
///   them. Nobody can bring somebody else along: each device decides about
///   each person for itself, and shows everybody it is connected to.
class GroupCallService extends ChangeNotifier {
  GroupCallService({
    required Future<void> Function(String username, CallSignal signal) send,
    required GroupCallMedia Function() media,
    required Future<List<CallParty>> Function(String groupId) membersOf,
    required Future<String?> Function() self,
    required String? Function(String groupId) nameOf,
    Future<VerificationState> Function(String accountId)? verificationOf,
    bool Function()? requireVerified,
    bool Function()? busyElsewhere,
    Future<void> Function(CallRecord record)? record,
    Future<void> Function(String groupId, CallSignal signal)? tellOwnDevices,
    List<Map<String, dynamic>> Function()? iceServers,
    this.ringTimeout = const Duration(seconds: 45),
    this.answerTimeout = const Duration(seconds: 20),
    this.linkTimeout = const Duration(seconds: 30),
    DateTime Function() now = DateTime.now,
    Random? random,
  })  : _deliver = send,
        _newMedia = media,
        _membersOf = membersOf,
        _self = self,
        _nameOf = nameOf,
        _verificationOf = verificationOf,
        _requireVerified = requireVerified,
        _busyElsewhere = busyElsewhere,
        _record = record,
        _tellOwn = tellOwnDevices,
        _iceServers = iceServers,
        _now = now,
        _random = random ?? Random.secure();

  /// Everybody in the group, this account included.
  ///
  /// Each phone sends its voice once per other person and holds a connection
  /// to each. Six is where that stays comfortable for a phone on mobile data.
  static const int maxPeople = 6;

  final Future<void> Function(String username, CallSignal signal) _deliver;
  final GroupCallMedia Function() _newMedia;
  final Future<List<CallParty>> Function(String groupId) _membersOf;
  final Future<String?> Function() _self;
  final String? Function(String groupId) _nameOf;
  final Future<VerificationState> Function(String accountId)? _verificationOf;
  final bool Function()? _requireVerified;
  final bool Function()? _busyElsewhere;
  final Future<void> Function(CallRecord record)? _record;
  final Future<void> Function(String groupId, CallSignal signal)? _tellOwn;
  final List<Map<String, dynamic>> Function()? _iceServers;
  final DateTime Function() _now;
  final Random _random;

  /// How long it rings, and how old a signal may be and still mean anything.
  final Duration ringTimeout;

  /// How long somebody coming in waits for anybody to answer.
  final Duration answerTimeout;

  /// How long one connection may take.
  final Duration linkTimeout;

  ActiveGroupCall? _call;
  GroupCallMedia? _media;
  Failure? _failure;

  /// Set from the moment somebody asks for a call until there is one, so that
  /// a second tap does not start a second.
  bool _starting = false;

  /// Nobody is connected yet, and somebody still may be.
  Timer? _waiting;

  final Map<String, _Link> _links = {};

  /// Who everybody is: the device they came in with, and the key that opened
  /// what it sent. Held until they come in again. Another key for that device
  /// is refused; another device of theirs is not in this call, and is not
  /// listened to.
  final Map<String, CallPeerIdentity> _identities = {};

  /// Calls this device knows to be on, by group, whether it is in them or not.
  final Map<String, _Ongoing> _ongoing = {};

  /// Who is in a group, as last asked.
  ///
  /// Asked afresh whenever somebody starts a call or comes into one, because
  /// that is where being a member decides something. For everything in between
  /// the last answer does: asking with every signal would tell the server, by
  /// the sheer rhythm of it, that this group is on a call.
  final Map<String, List<CallParty>> _known = {};

  /// Calls that have rung here. One does not ring twice.
  final List<String> _rung = [];

  /// Signals to one person leave in the order they were made.
  final Map<String, Future<void>> _sending = {};

  ActiveGroupCall? get current => _call;
  Failure? get failure => _failure;
  bool get isLive => _starting || (_call?.isLive ?? false);

  void clearFailure() {
    if (_failure == null) return;
    _failure = null;
    notifyListeners();
  }

  /// How many people are in a call in [groupId] that this device could join,
  /// or zero.
  int othersInCall(String groupId) {
    if (_call != null && _call!.isLive && _call!.groupId == groupId) return 0;
    return _ongoing[groupId]?.present.length ?? 0;
  }

  CallGuard get _guard => CallGuard(requireVerified: _requireVerified?.call() ?? false);

  // --- What the person does --------------------------------------------------

  /// Starts a call in a group, or joins the one that is on.
  Future<void> start(String groupId) async {
    if (_ongoing.containsKey(groupId)) return join(groupId);
    await _begin(groupId, () async {
      final others = await _others(groupId);
      if (others == null) return;
      final call = ActiveGroupCall(
        id: _newCallId(),
        groupId: groupId,
        name: _title(groupId, others),
        direction: CallDirection.outgoing,
        state: GroupCallState.waiting,
        startedAt: _now(),
      );
      await _enter(call, others, GroupCallAction.ring, ringTimeout);
    });
  }

  /// Comes into the call that is on in a group.
  Future<void> join(String groupId) async {
    final ongoing = _ongoing[groupId];
    if (ongoing == null) return;
    await _begin(groupId, () async {
      final others = await _others(groupId);
      if (others == null) return;
      final call = ActiveGroupCall(
        id: ongoing.callId,
        groupId: groupId,
        name: _title(groupId, others),
        direction: CallDirection.incoming,
        state: GroupCallState.waiting,
        startedAt: _now(),
      );
      await _enter(call, others, GroupCallAction.join, answerTimeout);
    });
  }

  /// Picks up the group call that is ringing.
  Future<void> accept() async {
    final call = _call;
    if (call == null || call.state != GroupCallState.ringing || _starting) return;
    if (_proxyBlocks()) return;
    _starting = true;
    try {
      _stopWaiting();
      final others = await _others(call.groupId);
      if (!identical(_call, call) || !call.isLive) return;
      if (others == null) {
        await _end(CallEnding.failed);
        return;
      }
      call
        ..state = GroupCallState.waiting
        ..members = const [];
      await _enter(call, others, GroupCallAction.join, answerTimeout);
    } finally {
      _starting = false;
      notifyListeners();
    }
  }

  /// Stops the ringing. The others are not told: they are talking.
  Future<void> decline() async {
    final call = _call;
    if (call == null || call.state != GroupCallState.ringing) return;
    _tellOwnDevices(call, GroupCallAction.leave);
    await _end(CallEnding.declined);
  }

  /// Another of this account's devices came into the call, or turned it down.
  Future<void> handledElsewhere(GroupCallSignal signal) async {
    if (!_rung.contains(signal.callId)) _rung.add(signal.callId);
    final call = _call;
    if (!_isAbout(signal, call)) return;
    if (call!.isIn) {
      // Moved to the other device. This one's microphone closes now, not when
      // its connections have noticed. The others are told, and know that it is
      // this device that leaves and not the one that came.
      if (signal.action == GroupCallAction.join) await _end(CallEnding.hungUp);
      return;
    }
    _stopWaiting();
    call
      ..state = GroupCallState.ended
      ..ending = CallEnding.hungUp;
    notifyListeners();
  }

  Future<void> leave() => _end(CallEnding.hungUp);

  Future<void> toggleMute() async {
    final call = _call;
    if (call == null || _media == null) return;
    call.muted = !call.muted;
    await _media!.setMuted(call.muted);
    notifyListeners();
  }

  Future<void> toggleSpeaker() async {
    final call = _call;
    if (call == null || _media == null) return;
    call.speakerOn = !call.speakerOn;
    await _media!.setSpeakerOn(call.speakerOn);
    notifyListeners();
  }

  /// The account is leaving this device, by signing out or by being wiped. A
  /// call that is up ends, and the microphone with it.
  Future<void> forget({required bool tell}) async {
    await _end(CallEnding.hungUp, tell: tell);
    _call = null;
    _failure = null;
    _ongoing.clear();
    _known.clear();
    _rung.clear();
    _sending.clear();
    notifyListeners();
  }

  // --- What arrives ----------------------------------------------------------

  /// One signal, opened from a sealed message. [senderIdentityKey] is the key
  /// that opened it; the account id beside it is only what the server says.
  Future<void> handle(
    String sender,
    GroupCallSignal signal, {
    DateTime? sentAt,
    String? senderIdentityKey,
    PeerTrust senderTrust = PeerTrust.pinned,
    int? senderDeviceIndex,
  }) async {
    final self = await _self();
    // Not from another device of this account: it is one person, and the call
    // is on the device they picked up.
    if (self == null || sender == self) return;

    if (signal.action == GroupCallAction.leave) {
      if (senderTrust == PeerTrust.replaced) return;
      _noteGone(signal, sender, senderDeviceIndex);
      final call = _call;
      final known = _identities[sender];
      // Only the device that is in it can leave it.
      if (_isAbout(signal, call) &&
          (known == null ||
              known.deviceIndex == senderDeviceIndex && known.identityKey == senderIdentityKey)) {
        await _gone(call!, sender);
      }
      notifyListeners();
      return;
    }

    // Everything else is about right now. A ring that waited out the night is
    // a call somebody missed; the rest of it means nothing any more.
    final late = sentAt != null && _now().difference(sentAt) > ringTimeout;
    if (late && signal.action != GroupCallAction.ring) return;

    final arriving =
        signal.action == GroupCallAction.ring || signal.action == GroupCallAction.join;
    final everyone = await _everyone(signal.groupId, now: arriving);
    if (everyone == null ||
        everyone.length > maxPeople ||
        !everyone.any((p) => p.accountId == self) ||
        !everyone.any((p) => p.accountId == sender)) {
      return;
    }
    final party = everyone.firstWhere((p) => p.accountId == sender);
    final from = _From(party, senderIdentityKey, senderTrust, senderDeviceIndex);

    if (signal.action == GroupCallAction.ring) {
      if (_rung.contains(signal.callId)) return;
      _rung.add(signal.callId);
      if (_rung.length > 100) _rung.removeAt(0);
      if (late) {
        await _missed(signal, everyone, self, at: sentAt);
        return;
      }
      _notePresent(signal, sender, senderDeviceIndex);
      await _ring(signal, from, everyone, self);
      return;
    }

    if (signal.action == GroupCallAction.join || signal.action == GroupCallAction.here) {
      _notePresent(signal, sender, senderDeviceIndex);
    }
    final call = _call;
    if (!_isAbout(signal, call) || !call!.isIn) {
      if (_isAbout(signal, call)) _showWhoIsIn(call!, everyone);
      notifyListeners();
      return;
    }
    switch (signal.action) {
      case GroupCallAction.join:
        await _came(call, from, self);
      case GroupCallAction.here:
        // They answered this device's own arrival. If theirs came first, the
        // connection is already being made.
        if (_links[sender]?.isAlive ?? false) return;
        if (!await _admit(call, from)) return;
        await _connectTo(call, party, self);
      case GroupCallAction.offer:
        await _offered(call, from, signal.sdp, self);
      case GroupCallAction.answer:
        await _answered(call, from, signal.sdp);
      case GroupCallAction.ice:
        await _paths(from, signal.candidates);
      case GroupCallAction.ring:
      case GroupCallAction.leave:
        break;
    }
  }

  Future<void> _ring(
    GroupCallSignal signal,
    _From from,
    List<CallParty> everyone,
    String self,
  ) async {
    if (isLive || (_busyElsewhere?.call() ?? false) || ProxyController.instance.blocksCalls) {
      // Not a ring over the call somebody is on. It is in the list, and the
      // group's chat offers to join for as long as it lasts.
      await _missed(signal, everyone, self, at: _now());
      return;
    }
    final admitted = await _check(from);
    if (admitted.refusal != null) {
      _failure = callFailure(admitted.refusal!, who: from.party.username);
      _ongoing.remove(signal.groupId);
      await _file(signal.callId, signal.groupId, everyone, self, CallEnding.failed, at: _now());
      notifyListeners();
      return;
    }
    if (isLive) return;
    _failure = null;
    _identities
      ..clear()
      ..[from.party.accountId] = admitted.identity!;
    final call = ActiveGroupCall(
      id: signal.callId,
      groupId: signal.groupId,
      name: _title(signal.groupId, [...everyone.where((p) => p.accountId != self)]),
      direction: CallDirection.incoming,
      state: GroupCallState.ringing,
      startedAt: _now(),
    );
    _call = call;
    _showWhoIsIn(call, everyone);
    _waitFor(ringTimeout, () => _end(CallEnding.unanswered));
    notifyListeners();
  }

  /// Somebody came in. Whatever connection there was to them is from before
  /// they left, or before their app was restarted.
  Future<void> _came(ActiveGroupCall call, _From from, String self) async {
    await _drop(from.party.accountId);
    if (!await _admit(call, from, arriving: true)) return;
    unawaited(_tell(call, from.party, GroupCallAction.here));
    await _connectTo(call, from.party, self);
  }

  Future<void> _offered(ActiveGroupCall call, _From from, String? sdp, String self) async {
    // Theirs to offer only if their id sorts first. Taking it the other way
    // round would leave two half-made connections where there should be one.
    if (sdp == null || from.party.accountId.compareTo(self) >= 0) return;
    if (!await _admit(call, from)) return;
    final checked = _guard.admitSdp(sdp);
    if (checked.refusal != null) {
      await _refuse(call, from.party, checked.refusal!);
      return;
    }
    final existing = _links[from.party.accountId];
    // The same offer, delivered twice.
    if (existing != null && existing.isAlive && existing.fingerprint == checked.fingerprint) return;

    final link = await _open(call, from.party);
    if (link == null) return;
    link.fingerprint = checked.fingerprint;
    try {
      final answer = await link.peer!.answerTo(sdp);
      final mine = _guard.admitSdp(answer);
      if (mine.refusal != null) {
        await _refuse(call, from.party, mine.refusal!);
        return;
      }
      if (!_isCurrent(call, link)) return;
      unawaited(_tell(call, from.party, GroupCallAction.answer, sdp: answer));
      link
        ..described = true
        ..ready = true;
      await _drain(link);
    } on Object {
      await _lost(call, link);
    }
  }

  Future<void> _answered(ActiveGroupCall call, _From from, String? sdp) async {
    final link = _links[from.party.accountId];
    if (sdp == null || link == null || !link.offered || link.answered || link.peer == null) return;
    if (!await _admit(call, from)) return;
    final checked = _guard.admitSdp(sdp);
    if (checked.refusal != null) {
      await _refuse(call, from.party, checked.refusal!);
      return;
    }
    link
      ..answered = true
      ..fingerprint = checked.fingerprint;
    try {
      await link.peer!.acceptAnswer(sdp);
      link.ready = true;
      await _drain(link);
    } on Object {
      await _lost(call, link);
    }
  }

  Future<void> _paths(_From from, List<String> candidates) async {
    final link = _links[from.party.accountId];
    final known = _identities[from.party.accountId];
    if (link == null || known == null) return;
    // Paths steer where this device tries to send. DTLS would still refuse
    // anybody else the sound, but only the person at the other end may say.
    if (_guard.admitSignal(
          expected: known,
          accountId: from.party.accountId,
          identityKey: from.identityKey,
          trust: from.trust,
        ) !=
        null) {
      return;
    }
    final room = _pathsPerLink - link.early.length;
    if (room > 0) link.early.addAll(candidates.take(room));
    if (link.ready) await _drain(link);
  }

  // --- Connections -----------------------------------------------------------

  Future<void> _connectTo(ActiveGroupCall call, CallParty party, String self) async {
    if (self.compareTo(party.accountId) < 0) {
      await _offer(call, party, attempt: 1);
      return;
    }
    // Theirs to start. On screen as somebody who is on the way, and given up
    // on if nothing comes.
    if (_links.length >= maxPeople - 1) return;
    final link = _links[party.accountId] = _Link(GroupCallMember(party));
    link.member.security = _identities[party.accountId]?.security;
    _limit(call, link);
    _publish(call);
  }

  Future<void> _offer(ActiveGroupCall call, CallParty party, {required int attempt}) async {
    final link = await _open(call, party);
    if (link == null) return;
    link
      ..offered = true
      ..attempt = attempt;
    try {
      final offer = await link.peer!.createOffer();
      // Held to the same rule as theirs: a description that could end in plain
      // sound is not sent either.
      final mine = _guard.admitSdp(offer);
      if (mine.refusal != null) {
        await _refuse(call, party, mine.refusal!);
        return;
      }
      if (!_isCurrent(call, link)) return;
      unawaited(_tell(call, party, GroupCallAction.offer, sdp: offer));
      link.described = true;
    } on Object {
      await _lost(call, link);
    }
  }

  /// A new connection to [party], in place of any there was.
  Future<_Link?> _open(ActiveGroupCall call, CallParty party) async {
    await _drop(party.accountId);
    final media = _media;
    if (media == null || !identical(_call, call) || !call.isIn) return null;
    if (_links.length >= maxPeople - 1) return null;
    final link = _Link(GroupCallMember(party));
    link.member.security = _identities[party.accountId]?.security;
    _links[party.accountId] = link;
    _limit(call, link);
    _publish(call);
    try {
      // What was fetched when the app connected, never now: asking for a relay
      // as a call starts would tell the server that one does.
      final peer = link.peer = media.connect(_iceServers?.call() ?? const []);
      link.watching
        ..add(peer.localCandidates.listen((candidate) => _found(call, link, candidate)))
        ..add(peer.states.listen((state) => _changed(call, link, state)));
      await peer.open(media: CallMedia.audio);
    } on Object {
      await _lost(call, link);
      return null;
    }
    return _isCurrent(call, link) ? link : null;
  }

  void _found(ActiveGroupCall call, _Link link, String candidate) {
    link.found.add(candidate);
    link.batch ??= Timer(_pathBatch, () => _sendPaths(call, link));
  }

  void _sendPaths(ActiveGroupCall call, _Link link) {
    link.batch = null;
    if (link.found.isEmpty || !_isCurrent(call, link)) return;
    if (!link.described) {
      // The description they belong to has not gone out yet.
      link.batch = Timer(_pathBatch, () => _sendPaths(call, link));
      return;
    }
    unawaited(
      _tell(call, link.member.party, GroupCallAction.ice, candidates: [...link.found]),
    );
    link.found.clear();
  }

  void _changed(ActiveGroupCall call, _Link link, CallPeerState state) {
    if (!_isCurrent(call, link)) return;
    switch (state) {
      case CallPeerState.connected:
        link.limit?.cancel();
        link.member.state = GroupLinkState.connected;
        _stopWaiting();
        call
          ..connectedAt ??= _now()
          ..state = GroupCallState.connected;
        _publish(call);
      case CallPeerState.interrupted:
        // It may come back by itself; libwebrtc says so when it will not.
        link.member.state = GroupLinkState.connecting;
        _publish(call);
      case CallPeerState.failed:
        unawaited(_lost(call, link));
      case CallPeerState.idle:
      case CallPeerState.connecting:
      case CallPeerState.closed:
        break;
    }
  }

  /// One connection did not come up, or went. The one who offered tries once
  /// more; after that the person is shown as not reached, and the call goes on
  /// with everybody else.
  Future<void> _lost(ActiveGroupCall call, _Link link) async {
    if (!_isCurrent(call, link)) return;
    if (link.offered && link.attempt < 2) {
      await _offer(call, link.member.party, attempt: link.attempt + 1);
      return;
    }
    link.member.state = GroupLinkState.lost;
    await link.close();
    _publish(call);
    await _endIfAlone(call);
  }

  Future<void> _refuse(ActiveGroupCall call, CallParty party, CallRefusal refusal) async {
    await _drop(party.accountId);
    // Shown rather than dropped from the screen: the others may well hear this
    // person, and somebody should know why they do not.
    final link = _links[party.accountId] = _Link(GroupCallMember(party));
    link.member
      ..state = GroupLinkState.lost
      ..refusal = refusal;
    _publish(call);
    await _endIfAlone(call);
  }

  Future<void> _gone(ActiveGroupCall call, String accountId) async {
    await _drop(accountId);
    // They may come back, with a key looked at afresh against the one held.
    if (call.state == GroupCallState.ringing) {
      final others = _ongoing[call.groupId]?.present.keys.toSet() ?? const <String>{};
      if (others.isEmpty) {
        await _end(CallEnding.unanswered);
      } else {
        call.members = [
          for (final m in call.members)
            if (others.contains(m.party.accountId)) m,
        ];
      }
      return;
    }
    _publish(call);
    await _endIfAlone(call);
  }

  Future<void> _endIfAlone(ActiveGroupCall call) async {
    if (!identical(_call, call) || !call.isIn || _waiting != null) return;
    if (_links.values.any((l) => l.isAlive)) return;
    _sayWhoWasRefused();
    await _end(call.connectedAt == null ? CallEnding.failed : CallEnding.hungUp);
  }

  /// A call that ends with nobody in it because of a check says which one.
  /// While it goes on, the person's own place on the screen does.
  void _sayWhoWasRefused() {
    for (final link in _links.values) {
      final refusal = link.member.refusal;
      if (refusal == null) continue;
      _failure = callFailure(refusal, who: link.member.party.username);
      return;
    }
  }

  Future<void> _drop(String accountId) async => _links.remove(accountId)?.close();

  Future<void> _drain(_Link link) async {
    final queued = [...link.early];
    link.early.clear();
    for (final candidate in queued) {
      try {
        await link.peer?.addRemoteCandidate(candidate);
      } on Object {
        // One path that makes no sense is one path fewer.
      }
    }
  }

  void _limit(ActiveGroupCall call, _Link link) {
    link.limit = Timer(linkTimeout, () => unawaited(_lost(call, link)));
  }

  // --- Whom to believe -------------------------------------------------------

  Future<({CallPeerIdentity? identity, CallRefusal? refusal})> _check(_From from) async =>
      _guard.admit(
        accountId: from.party.accountId,
        identityKey: from.identityKey,
        trust: from.trust,
        deviceIndex: from.deviceIndex,
        verification: await _verification(from.party.accountId),
      );

  /// Whether to have a connection with whoever sent this. Refuses out loud,
  /// except where it is merely the wrong one of somebody's devices.
  ///
  /// [arriving] is somebody coming in: looked at from the beginning, because
  /// it may be with another device than the last time.
  Future<bool> _admit(ActiveGroupCall call, _From from, {bool arriving = false}) async {
    final known = arriving ? null : _identities[from.party.accountId];
    final CallRefusal? refusal;
    if (known != null) {
      if (from.deviceIndex != known.deviceIndex) return false;
      refusal = _guard.admitSignal(
        expected: known,
        accountId: from.party.accountId,
        identityKey: from.identityKey,
        trust: from.trust,
      );
    } else {
      final checked = await _check(from);
      refusal = checked.refusal;
      if (checked.identity != null) _identities[from.party.accountId] = checked.identity!;
    }
    if (!identical(_call, call) || !call.isIn) return false;
    if (refusal == null) return true;
    await _refuse(call, from.party, refusal);
    return false;
  }

  Future<VerificationState> _verification(String accountId) async =>
      await _verificationOf?.call(accountId) ?? VerificationState.unverified;

  // --- Beginning and ending --------------------------------------------------

  Future<void> _begin(String groupId, Future<void> Function() work) async {
    if (isLive || (_busyElsewhere?.call() ?? false) || _proxyBlocks()) return;
    _starting = true;
    _failure = null;
    _identities.clear();
    try {
      await work();
    } finally {
      _starting = false;
      notifyListeners();
    }
  }

  bool _proxyBlocks() {
    if (!ProxyController.instance.blocksCalls) return false;
    _failure = const Failure(FailureKind.proxyCallsBlocked);
    notifyListeners();
    return true;
  }

  /// The others in the group, once it is settled that a call with them may
  /// happen. Null after saying why not.
  Future<List<CallParty>?> _others(String groupId) async {
    final self = await _self();
    final everyone = await _everyone(groupId, now: true);
    if (self == null || everyone == null) {
      _failure = const Failure(FailureKind.unreachableCheckConnection);
      return null;
    }
    final others = [...everyone.where((p) => p.accountId != self)];
    if (others.isEmpty) {
      _failure = const Failure(FailureKind.groupCallNobodyElse);
      return null;
    }
    if (everyone.length > maxPeople) {
      _failure = const Failure(FailureKind.groupCallTooMany);
      return null;
    }
    // Before the microphone opens and anybody's phone rings: somebody whose
    // number changed, or who is not confirmed where only confirmed people are
    // called, is a reason not to start rather than a gap in the call.
    for (final party in others) {
      final verification = await _verification(party.accountId);
      final refusal = verification == VerificationState.changed
          ? CallRefusal.identityChanged
          : _guard.requireVerified && verification != VerificationState.verified
              ? CallRefusal.notVerified
              : null;
      if (refusal != null) {
        _failure = callFailure(refusal, who: party.username);
        return null;
      }
    }
    return others;
  }

  Future<void> _enter(
    ActiveGroupCall call,
    List<CallParty> others,
    GroupCallAction announce,
    Duration patience,
  ) async {
    _call = call;
    notifyListeners();
    final media = _newMedia();
    try {
      await media.open();
    } on Object catch (error) {
      await media.close();
      _failure = error is CallPeerException
          ? error.failure
          : const Failure(FailureKind.callMicrophoneUnavailable);
      await _end(CallEnding.failed);
      return;
    }
    if (!identical(_call, call) || !call.isIn) {
      await media.close();
      return;
    }
    _media = media;
    if (announce == GroupCallAction.join) _tellOwnDevices(call, announce);
    _waitFor(patience, () async {
      if (_links.values.any((l) => l.isAlive)) return;
      // Whoever was in it is not any more, whether or not they said so.
      _ongoing.remove(call.groupId);
      if (call.direction == CallDirection.incoming) {
        _failure = const Failure(FailureKind.groupCallOver);
      }
      _sayWhoWasRefused();
      await _end(CallEnding.unanswered);
    });
    var reached = 0;
    await Future.wait([
      for (final party in others)
        _tell(call, party, announce).then((ok) {
          if (ok) reached += 1;
        }),
    ]);
    if (reached == 0 && identical(_call, call) && call.isIn) {
      _failure = const Failure(FailureKind.unreachableCheckConnection);
      await _end(CallEnding.failed);
    }
  }

  /// The one way out, whoever wanted it: anything that skipped it would leave
  /// the microphone on.
  Future<void> _end(CallEnding ending, {bool tell = true}) async {
    final call = _call;
    if (call == null || !call.isLive) return;
    final wasIn = call.isIn;
    _stopWaiting();
    call
      ..state = GroupCallState.ended
      ..ending = ending;
    notifyListeners();

    // The microphone first, and whatever becomes of the rest: a connection
    // that will not close must not keep it open.
    final media = _media;
    _media = null;
    final links = [..._links.values];
    _links.clear();
    _identities.clear();
    try {
      await media?.close();
    } on Object {
      // There is nothing further to try, and the call still has to end.
    }
    for (final link in links) {
      unawaited(link.close().catchError((Object _) {}));
    }

    if (wasIn && tell) {
      // To everybody, not only those connected: for the ones still ringing it
      // is what stops the ringing.
      final everyone = await _everyone(call.groupId) ?? const <CallParty>[];
      final self = await _self();
      for (final party in everyone) {
        if (party.accountId != self) unawaited(_tell(call, party, GroupCallAction.leave));
      }
    }
    await _record?.call(
      CallRecord(
        id: call.id,
        accountId: call.groupId,
        username: call.name,
        direction: call.direction,
        media: CallMedia.audio,
        at: call.startedAt,
        duration: call.durationAt(_now()) ?? Duration.zero,
        ending: ending,
        isGroup: true,
      ),
    );
    notifyListeners();
  }

  Future<void> _missed(
    GroupCallSignal signal,
    List<CallParty> everyone,
    String self, {
    required DateTime at,
  }) async {
    await _file(signal.callId, signal.groupId, everyone, self, CallEnding.unanswered, at: at);
    notifyListeners();
  }

  Future<void> _file(
    String callId,
    String groupId,
    List<CallParty> everyone,
    String self,
    CallEnding ending, {
    required DateTime at,
  }) async =>
      _record?.call(
        CallRecord(
          id: callId,
          accountId: groupId,
          username: _title(groupId, [...everyone.where((p) => p.accountId != self)]),
          direction: CallDirection.incoming,
          media: CallMedia.audio,
          at: at,
          duration: Duration.zero,
          ending: ending,
          isGroup: true,
        ),
      );

  // --- Small things ----------------------------------------------------------

  bool _isAbout(GroupCallSignal signal, ActiveGroupCall? call) =>
      call != null && call.isLive && call.id == signal.callId && call.groupId == signal.groupId;

  bool _isCurrent(ActiveGroupCall call, _Link link) =>
      identical(_call, call) &&
      call.isIn &&
      identical(_links[link.member.party.accountId], link);

  void _notePresent(GroupCallSignal signal, String accountId, int? device) {
    final known = _ongoing[signal.groupId];
    // A group has one call at a time. A newer one takes the place of one that
    // nobody ended properly.
    if (known == null || known.callId != signal.callId) {
      _ongoing[signal.groupId] = _Ongoing(signal.callId)..present[accountId] = device;
    } else {
      known.present[accountId] = device;
    }
  }

  void _noteGone(GroupCallSignal signal, String accountId, int? device) {
    final known = _ongoing[signal.groupId];
    if (known == null || known.callId != signal.callId) return;
    if (known.present[accountId] != device) return;
    known.present.remove(accountId);
    if (known.present.isEmpty) _ongoing.remove(signal.groupId);
  }

  void _showWhoIsIn(ActiveGroupCall call, List<CallParty> everyone) {
    if (call.state != GroupCallState.ringing) return;
    final present = _ongoing[call.groupId]?.present ?? const <String, int?>{};
    call.members = [
      for (final party in everyone)
        if (present.containsKey(party.accountId))
          GroupCallMember(party)..security = _identities[party.accountId]?.security,
    ];
  }

  void _publish(ActiveGroupCall call) {
    if (!identical(_call, call)) return;
    call.members = [for (final link in _links.values) link.member];
    notifyListeners();
  }

  /// Null when it cannot be asked: then nobody is taken for a member. [now]
  /// asks again whatever was known; see [_known].
  Future<List<CallParty>?> _everyone(String groupId, {bool now = false}) async {
    final before = _known[groupId];
    if (before != null && !now) return before;
    try {
      return _known[groupId] = await _membersOf(groupId);
    } on Object {
      return null;
    }
  }

  String _title(String groupId, List<CallParty> others) {
    final name = _nameOf(groupId)?.trim() ?? '';
    return name.isEmpty ? others.map((p) => p.label).join(', ') : name;
  }

  void _waitFor(Duration time, FutureOr<void> Function() then) {
    _stopWaiting();
    _waiting = Timer(time, () {
      _waiting = null;
      unawaited(Future<void>.sync(then));
    });
  }

  void _stopWaiting() {
    _waiting?.cancel();
    _waiting = null;
  }

  Future<bool> _tell(
    ActiveGroupCall call,
    CallParty party,
    GroupCallAction action, {
    String? sdp,
    List<String> candidates = const [],
  }) {
    final signal = CallSignal.forGroup(
      GroupCallSignal(
        callId: call.id,
        groupId: call.groupId,
        action: action,
        sdp: sdp,
        candidates: candidates,
      ),
    );
    final before = _sending[party.accountId] ?? Future<void>.value();
    final sent = before
        .then((_) => _deliver(party.username, signal))
        .then((_) => true, onError: (Object _) => false);
    _sending[party.accountId] = sent;
    return sent;
  }

  /// Stops this account's other devices ringing for a call that has been dealt
  /// with on this one.
  void _tellOwnDevices(ActiveGroupCall call, GroupCallAction action) => unawaited(
        _tellOwn
            ?.call(
              call.groupId,
              CallSignal.forGroup(
                GroupCallSignal(callId: call.id, groupId: call.groupId, action: action),
              ),
            )
            .catchError((Object _) {}),
      );

  String _newCallId() => [
        for (var i = 0; i < 16; i++) _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ].join();

  static const Duration _pathBatch = Duration(milliseconds: 250);
  static const int _pathsPerLink = 64;

  @override
  void dispose() {
    _stopWaiting();
    unawaited(_media?.close());
    for (final link in _links.values) {
      unawaited(link.close());
    }
    _links.clear();
    super.dispose();
  }
}

class _Ongoing {
  _Ongoing(this.callId);
  final String callId;

  /// Who is in it, and with which of their devices.
  final Map<String, int?> present = {};
}

class _From {
  const _From(this.party, this.identityKey, this.trust, this.deviceIndex);
  final CallParty party;
  final String? identityKey;
  final PeerTrust trust;
  final int? deviceIndex;
}

class _Link {
  _Link(this.member);

  final GroupCallMember member;
  CallPeer? peer;

  /// This side made the offer, and how many times.
  bool offered = false;
  int attempt = 0;
  bool answered = false;

  /// This side's description has gone out, so its paths may follow.
  bool described = false;

  /// Theirs has been taken in, so their paths mean something to the connection.
  bool ready = false;
  String? fingerprint;

  /// Their paths, until there is a description to give them to.
  final List<String> early = [];

  /// Ours, until the next batch.
  final List<String> found = [];
  Timer? batch;
  Timer? limit;
  final List<StreamSubscription<void>> watching = [];

  bool get isAlive => member.state != GroupLinkState.lost;

  Future<void> close() async {
    batch?.cancel();
    limit?.cancel();
    batch = null;
    limit = null;
    for (final subscription in watching) {
      await subscription.cancel();
    }
    watching.clear();
    final closing = peer;
    peer = null;
    await closing?.close();
  }
}
