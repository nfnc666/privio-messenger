import 'call.dart';
import 'call_security.dart';
import 'call_signal.dart';

/// What one signal of a group call says.
///
/// A group call has no middle. Every two people in it have a connection of
/// their own, set up between the two of them the way a call between two people
/// is, and these are the messages that do it. Each goes to one person, sealed
/// to them like a sentence.
enum GroupCallAction {
  /// "I have started a call in this group, and I am in it."
  ring,

  /// "I am coming in." To everybody, whoever may be in it.
  join,

  /// "I am in it already." The answer to a [join].
  here,

  /// The connection between two of them: a description, the answer to it, and
  /// the network paths to try.
  offer,
  answer,
  ice,

  /// "I have left."
  leave;

  /// Stable names. All of them new to a build that knows only calls between
  /// two: it reads an action it does not know as the end of a call it does not
  /// have, and does nothing. Reusing `offer` would have made it ring.
  String get wireName => 'g-$name';

  static GroupCallAction? parse(String? raw) {
    for (final action in GroupCallAction.values) {
      if (action.wireName == raw) return action;
    }
    return null;
  }
}

class GroupCallSignal {
  const GroupCallSignal({
    required this.callId,
    required this.groupId,
    required this.action,
    this.sdp,
    this.candidates = const [],
  });

  /// Null for anything that is not one: no group, or an action from a newer
  /// build than this.
  static GroupCallSignal? fromJson(Map<String, dynamic> json) {
    final action = GroupCallAction.parse(json['a'] as String?);
    final group = json['g'];
    final id = json['id'];
    if (action == null || group is! String || id is! String || id.isEmpty) return null;
    return GroupCallSignal(
      callId: id,
      groupId: group,
      action: action,
      sdp: json['s'] as String?,
      candidates: [
        for (final candidate in json['c'] as List<dynamic>? ?? const [])
          if (candidate is String) candidate,
      ],
    );
  }

  final String callId;
  final String groupId;
  final GroupCallAction action;
  final String? sdp;

  /// Several at once. A path a message, times everybody in the call, is
  /// dozens of messages in the first second; the server limits how many one
  /// address may send, and people calling from one home share theirs.
  final List<String> candidates;

  Map<String, dynamic> toJson() => {
        'id': callId,
        'a': action.wireName,
        'g': groupId,
        if (sdp != null) 's': sdp,
        if (candidates.isNotEmpty) 'c': candidates,
      };

  @override
  String toString() => 'GroupCallSignal(${action.wireName}, $callId)';
}

/// Where a group call is, from this device's point of view.
enum GroupCallState {
  /// Somebody started one; this device is ringing.
  ringing,

  /// In it, and nobody else is connected yet.
  waiting,

  /// In it, with at least one other person.
  connected,

  ended,
}

/// How the connection to one other person stands.
enum GroupLinkState { connecting, connected, lost }

/// One other person in the call.
///
/// Every connection is one of these on the screen. There is no way to be in a
/// group call without being shown in it.
class GroupCallMember {
  GroupCallMember(this.party);

  final CallParty party;
  GroupLinkState state = GroupLinkState.connecting;

  /// What was checked about them; null until something has been.
  CallSecurity? security;

  /// Why there is no connection to them, when it was refused.
  CallRefusal? refusal;
}

class ActiveGroupCall {
  ActiveGroupCall({
    required this.id,
    required this.groupId,
    required this.name,
    required this.direction,
    required this.state,
    required this.startedAt,
  });

  final String id;
  final String groupId;

  /// The group's name, or who is in it where this device cannot open the name.
  final String name;
  final CallDirection direction;
  final DateTime startedAt;

  GroupCallState state;
  DateTime? connectedAt;
  CallEnding? ending;
  bool muted = false;
  bool speakerOn = false;

  /// While it rings: who is in it. Once in it: everybody else who is.
  List<GroupCallMember> members = const [];

  bool get isLive => state != GroupCallState.ended;

  /// Whether this device is taking part, rather than being rung.
  bool get isIn => state == GroupCallState.waiting || state == GroupCallState.connected;

  /// Verified only when every single connection is. One person nobody has
  /// compared numbers with is one person who might be somebody else.
  bool get allVerified {
    final connected = members.where((m) => m.state == GroupLinkState.connected);
    return connected.isNotEmpty && connected.every((m) => m.security == CallSecurity.verified);
  }

  Duration? durationAt(DateTime now) => connectedAt == null ? null : now.difference(connectedAt!);
}
