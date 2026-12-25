import 'package:privio/calls/call_peer.dart';
import 'package:privio/services/group_call_service.dart';

import 'fake_call_peer.dart';
import 'fake_sdp.dart';

/// A microphone that records nothing, and the connections made from it.
class FakeGroupMedia implements GroupCallMedia {
  FakeGroupMedia({this.failsWith, this.sdpOf});

  final CallPeerException? failsWith;

  /// What a connection describes itself as, for a test that needs a bad one.
  final String Function(String kind, String fingerprint)? sdpOf;

  static int _certificates = 0;

  bool isOpen = false;
  bool closed = false;
  bool muted = false;
  bool speakerOn = false;
  final List<FakeCallPeer> peers = [];

  Iterable<FakeCallPeer> get up => peers.where((peer) => !peer.closed);

  @override
  Future<void> open() async {
    if (failsWith != null) throw failsWith!;
    isOpen = true;
  }

  @override
  CallPeer connect(List<Map<String, dynamic>> iceServers) {
    // A certificate of its own for every connection, as libwebrtc makes one.
    final number = (++_certificates).toRadixString(16).padLeft(4, '0').toUpperCase();
    final fingerprint = 'sha-256 ${[
      for (var i = 0; i < 16; i++) i.isEven ? number.substring(0, 2) : number.substring(2),
    ].join(':')}';
    String describe(String kind) =>
        sdpOf?.call(kind, fingerprint) ?? fakeSdp(kind: kind, fingerprint: fingerprint);
    final peer = FakeCallPeer(offers: describe('offer'), answers: describe('answer'))
      ..iceServers = iceServers;
    peers.add(peer);
    return peer;
  }

  @override
  Future<void> setMuted(bool muted) async => this.muted = muted;

  @override
  Future<void> setSpeakerOn(bool on) async => speakerOn = on;

  @override
  Future<void> close() async {
    isOpen = false;
    closed = true;
  }
}

/// Every connection that has both descriptions finds its path.
void connectAll(Iterable<FakeGroupMedia> media) {
  for (final one in media) {
    for (final peer in one.up) {
      if (peer.remoteOffer == null && peer.remoteAnswer == null) continue;
      if (peer.state != CallPeerState.connected) peer.connect();
    }
  }
}

/// How many people a call has room for, said once for the tests.
const int roomFor = GroupCallService.maxPeople;
