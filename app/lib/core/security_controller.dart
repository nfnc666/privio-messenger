import 'dart:async';

import 'package:flutter/foundation.dart';

import '../models/security_event.dart';
import 'api_client.dart';
import 'failure.dart';
import 'secure_store.dart';

/// A device signed in to this account.
@immutable
class LinkedDevice {
  const LinkedDevice({
    required this.id,
    required this.name,
    required this.platform,
    required this.current,
    required this.lastSeenAt,
    required this.activeSessions,
  });

  factory LinkedDevice.fromJson(Map<String, dynamic> json) => LinkedDevice(
        id: json['id'] as String,
        name: json['name'] as String? ?? 'Unnamed device',
        platform: json['platform'] as String? ?? 'unknown',
        current: json['current'] as bool? ?? false,
        lastSeenAt: DateTime.tryParse(json['lastSeenAt'] as String? ?? '')?.toLocal(),
        activeSessions: json['activeSessions'] as int? ?? 0,
      );

  final String id;
  final String name;
  final String platform;

  /// Whether this row is the device reading it.
  final bool current;

  final DateTime? lastSeenAt;

  /// How many sessions on this device are still valid. Zero means it holds the
  /// keys but cannot reach the server until someone signs in on it again.
  final int activeSessions;
}

/// Someone this account has blocked.
@immutable
class BlockedUser {
  const BlockedUser({required this.accountId, required this.username, this.displayName});

  /// Reads what `GET /v1/blocks` returns.
  ///
  /// The server calls the field `id`; this read `accountId` and nothing caught
  /// it, because the test server invented a shape the real one does not send.
  /// Against a real deployment the cast threw and the blocked-users screen came
  /// up empty — a privacy screen that could not list what it was about. Both
  /// names are accepted so a client is never again the thing that breaks on a
  /// field being called what it has always been called.
  factory BlockedUser.fromJson(Map<String, dynamic> json) => BlockedUser(
        accountId: (json['id'] ?? json['accountId']) as String,
        username: json['username'] as String,
        displayName: json['displayName'] as String?,
      );

  final String accountId;
  final String username;
  final String? displayName;

  String get label => displayName ?? username;
}

/// The account settings that are security, not messaging: the second factor,
/// who may see when you were last online, and who has been blocked.
///
/// It exists because the Privacy screen used to state all three from constants
/// in the widget tree — "Two-Factor Authentication: On" over an account that
/// had none. A screen about security is the last place to guess.
class SecurityController extends ChangeNotifier {
  SecurityController(this._api, {SecureStore? store, Future<void> Function()? onUnblocked})
      : _store = store,
        _onUnblocked = onUnblocked;

  final PrivioApiClient _api;

  /// Told when somebody is unblocked, so a sealed message from them is shown
  /// again rather than dropped on this device.
  final Future<void> Function()? _onUnblocked;

  /// Where the last-known device list is remembered between launches. Null in
  /// a test that does not care; the device diff below simply does nothing then.
  final SecureStore? _store;

  /// Whose settings these are. Set by [AppState] on sign-in, and needed for
  /// the per-account entries this controller reads.
  String? accountId;

  /// Where a security event goes. A callback rather than a reference to
  /// [SecurityEventController], so the two do not have to know about each
  /// other and either can be exercised alone in a test.
  void Function(SecurityEventKind kind, {String? subject})? onSecurityEvent;

  void _record(SecurityEventKind kind, {String? subject}) =>
      onSecurityEvent?.call(kind, subject: subject);

  bool? _twoFactorEnabled;
  bool _duressCodeSet = false;
  String _lastSeen = 'everyone';
  String _profileStatus = 'everyone';
  String _displayNameVisibility = 'everyone';
  List<BlockedUser>? _blocked;
  bool _busy = false;
  Failure? _failure;

  /// Null until the server has answered. The screen shows nothing rather than
  /// claiming a state it has not been told.
  bool? get twoFactorEnabled => _twoFactorEnabled;

  bool get duressCodeSet => _duressCodeSet;

  /// One of `everyone`, `contacts`, `nobody`, matching what the server stores.
  String get lastSeen => _lastSeen;

  /// Who may read the profile status. Deliberately a second setting rather than
  /// a use of [lastSeen]: hiding when you were online and withholding the line
  /// you wrote for your friends are different decisions, and one switch for
  /// both would silently make the second one for you.
  String get profileStatus => _profileStatus;

  /// Who may read the display name: `everyone`, `contacts` or `nobody`.
  /// Hidden, this account is its `@username` to that reader, exactly as an
  /// account that never set a name is.
  String get displayNameVisibility => _displayNameVisibility;

  /// The whole privacy object from the last read, so a screen that needs the
  /// messaging switches as well does not have to ask for the account twice.
  /// Reading your own account is cheap but not free: it is rate limited, and a
  /// settings screen that spends two of that budget on one open is wasteful.
  Map<String, dynamic>? get privacy => _privacy;
  Map<String, dynamic>? _privacy;

  List<BlockedUser>? get blocked => _blocked;

  /// Null until the list has been read. The devices screen showed four
  /// invented ones for as long as it existed, on the screen whose whole job is
  /// answering "is anyone else signed in to my account".
  List<LinkedDevice>? get devices => _devices;
  List<LinkedDevice>? _devices;

  bool get busy => _busy;

  /// The last failure, as a case. The screen turns it into a sentence in the
  /// language of whoever is signed in.
  Failure? get failure => _failure;

  /// The secret behind the QR code, held only while setup is in progress.
  ///
  /// Cleared the moment the factor is enabled or the screen is left: it is the
  /// factor, and keeping it in memory for longer than the seconds it takes to
  /// scan is keeping the thing the second factor is supposed to be.
  String? get setUpSecret => _setUpSecret;
  String? get setUpUrl => _setUpUrl;
  String? _setUpSecret;
  String? _setUpUrl;

  static const List<String> lastSeenChoices = ['everyone', 'contacts', 'nobody'];

  /// The same three values, named separately so a change to one list cannot
  /// silently redefine the other.
  static const List<String> profileStatusChoices = ['everyone', 'contacts', 'nobody'];

  /// Deliberately no `labelForLastSeen` here any more.
  ///
  /// It used to return "My contacts" from this class, which is a sentence in
  /// one language written by something that cannot know which language the
  /// reader is in. The screen turns these values into words now; the controller
  /// only ever handles the values the server stores.

  /// Reads what the server says about this account. Never throws: this runs
  /// when a settings screen opens, and a failed read leaves the last known
  /// state on screen with the error under it.
  Future<void> load() async {
    try {
      final me = await _api.me();
      _twoFactorEnabled = me['twoFactorEnabled'] as bool? ?? false;
      _duressCodeSet = me['duressCodeSet'] as bool? ?? false;
      final privacy = me['privacy'] as Map<String, dynamic>? ?? const {};
      _privacy = privacy;
      _lastSeen = privacy['lastSeen'] as String? ?? 'everyone';
      // `everyone` where the server has never been told, matching the server's
      // own default in `services/status.ts` — a status exists because somebody
      // published it, so defaulting it to hidden would make the feature do
      // nothing for everyone who never opens this screen.
      _profileStatus = privacy['profileStatus'] as String? ?? 'everyone';
      _displayNameVisibility = privacy['displayName'] as String? ?? 'everyone';
      _failure = null;
      // The blocked count belongs to the same screen, and a row that says
      // nothing until you open it is only marginally better than one that
      // said 3 whatever the truth was.
      await loadBlocks();
    } on ApiException catch (failure) {
      _failure = Failure.server(failure.message);
    } on Object catch (error) {
      _failure = Failure.reaching(error, FailureKind.unreachable);
    }
    notifyListeners();
  }

  Future<void> setDisplayNameVisibility(String value) async {
    if (!profileStatusChoices.contains(value)) return;
    final previous = _displayNameVisibility;
    _displayNameVisibility = value;
    notifyListeners();
    try {
      await _api.updatePrivacy({'displayName': value});
    } on Object {
      _displayNameVisibility = previous;
      _failure = const Failure(FailureKind.couldNotSave);
      notifyListeners();
    }
  }

  Future<void> setProfileStatusVisibility(String value) async {
    if (!profileStatusChoices.contains(value)) return;
    final previous = _profileStatus;
    _profileStatus = value;
    notifyListeners();
    try {
      await _api.updatePrivacy({'profileStatus': value});
    } on Object {
      _profileStatus = previous;
      _failure = const Failure(FailureKind.couldNotSave);
      notifyListeners();
    }
  }

  Future<void> setLastSeen(String value) async {
    if (!lastSeenChoices.contains(value)) return;
    final previous = _lastSeen;
    _lastSeen = value;
    notifyListeners();
    try {
      await _api.updatePrivacy({'lastSeen': value});
    } on Object {
      // Put it back rather than show a setting the server did not accept.
      _lastSeen = previous;
      _failure = const Failure(FailureKind.couldNotSave);
      notifyListeners();
    }
  }

  /// Sets or clears the duress code.
  ///
  /// Pass null for [duressCode] to remove it. Both need the password: this is the
  /// setting that destroys the account, and an unlocked phone is not authority
  /// to change it in either direction.
  Future<bool> setDuressCode({
    required String currentPassword,
    required String? duressCode,
  }) async {
    _busy = true;
    _failure = null;
    notifyListeners();
    try {
      final body = await _api.setDuressCode(
        currentPassword: currentPassword,
        duressCode: duressCode,
      );
      _duressCodeSet = body['duressCodeSet'] as bool? ?? duressCode != null;
      // One event either way, and without saying which: the log is on the
      // phone, and a line reading "duress code removed" tells whoever is
      // standing over the owner that the code they should fear is gone.
      _record(SecurityEventKind.duressCodeChanged);
      return true;
    } on ApiException catch (failure) {
      _failure = _explain(failure);
      return false;
    } on Object catch (error) {
      _failure = Failure.reaching(error, FailureKind.unreachable);
      return false;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  /// Step one: ask the server for a secret to show as a QR code.
  Future<bool> beginTotpSetup() async {
    _busy = true;
    _failure = null;
    notifyListeners();
    try {
      final body = await _api.setUpTotp();
      _setUpSecret = body['secret'] as String?;
      _setUpUrl = body['otpauthUrl'] as String?;
      return _setUpSecret != null;
    } on ApiException catch (failure) {
      _failure = _explain(failure);
      return false;
    } on Object catch (error) {
      _failure = Failure.reaching(error, FailureKind.unreachable);
      return false;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  /// Step two: prove the authenticator produces the right code, which is what
  /// turns the factor on. Getting this wrong is why the step exists — a factor
  /// enabled without proof locks out the person who set it up.
  Future<bool> confirmTotp(String code) async {
    _busy = true;
    _failure = null;
    notifyListeners();
    try {
      await _api.enableTotp(code.trim());
      _twoFactorEnabled = true;
      _record(SecurityEventKind.twoFactorEnabled);
      _forgetSetup();
      return true;
    } on ApiException catch (failure) {
      _failure = _explain(failure);
      return false;
    } on Object catch (error) {
      _failure = Failure.reaching(error, FailureKind.unreachable);
      return false;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  Future<bool> disableTotp(String currentPassword) async {
    _busy = true;
    _failure = null;
    notifyListeners();
    try {
      await _api.disableTotp(currentPassword);
      _twoFactorEnabled = false;
      // One of the two events the activity screen marks. Switching the second
      // factor off is the single change an attacker who has the password would
      // most want to make, and it must not read like any other line.
      _record(SecurityEventKind.twoFactorDisabled);
      _forgetSetup();
      return true;
    } on ApiException catch (failure) {
      _failure = _explain(failure);
      return false;
    } on Object catch (error) {
      _failure = Failure.reaching(error, FailureKind.unreachable);
      return false;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  /// Drops a setup that was started and not finished. The server keeps the
  /// secret it issued until the next setup replaces it, and it is not in force
  /// until a code has been confirmed, so leaving mid-way is safe.
  void cancelTotpSetup() {
    if (_setUpSecret == null && _failure == null) return;
    _forgetSetup();
    _failure = null;
    notifyListeners();
  }

  void _forgetSetup() {
    _setUpSecret = null;
    _setUpUrl = null;
  }

  Future<void> loadDevices() async {
    try {
      final body = await _api.devices();
      _devices = [
        for (final entry in body['devices'] as List<dynamic>? ?? const [])
          LinkedDevice.fromJson(entry as Map<String, dynamic>),
      ];
      _failure = null;
      await _noticeDeviceChanges();
    } on ApiException catch (failure) {
      _failure = Failure.server(failure.message);
    } on Object catch (error) {
      _failure = Failure.reaching(error, FailureKind.unreachable);
    }
    notifyListeners();
  }

  /// Signs a device out for good: its sessions are revoked and whatever was
  /// still queued for it is deleted. It keeps the copy of the history it has
  /// already decrypted — nothing here can reach that.
  Future<bool> revokeDevice(String deviceId) async {
    try {
      await _api.revokeDevice(deviceId);
    } on ApiException catch (failure) {
      _failure = _explain(failure);
      notifyListeners();
      return false;
    } on Object catch (error) {
      _failure = Failure.reaching(error, FailureKind.unreachable);
      notifyListeners();
      return false;
    }
    final gone = _devices?.where((device) => device.id == deviceId).firstOrNull;
    _devices = [...?_devices?.where((device) => device.id != deviceId)];
    _record(SecurityEventKind.deviceRemoved, subject: gone?.name);
    // The device is no longer one of the known ones, so a later load must not
    // report it as having reappeared.
    unawaited(_rememberDevices());
    notifyListeners();
    return true;
  }

  Future<void> loadBlocks() async {
    try {
      final body = await _api.blocks();
      _blocked = [
        for (final entry in body['blocked'] as List<dynamic>? ?? const [])
          BlockedUser.fromJson(entry as Map<String, dynamic>),
      ];
      _failure = null;
    } on ApiException catch (failure) {
      _failure = Failure.server(failure.message);
    } on Object catch (error) {
      _failure = Failure.reaching(error, FailureKind.unreachable);
    }
    notifyListeners();
  }

  Future<void> unblock(String accountId) async {
    final before = _blocked;
    _blocked = [...?before?.where((user) => user.accountId != accountId)];
    notifyListeners();
    try {
      await _api.unblock(accountId);
      await _onUnblocked?.call();
    } on Object {
      _blocked = before;
      _failure = const Failure(FailureKind.couldNotLiftBlock);
      notifyListeners();
    }
  }

  void clearError() {
    if (_failure == null) return;
    _failure = null;
    notifyListeners();
  }

  /// The server's code as a case. Codes this app does not know fall back to the
  /// server's own wording, which arrives in English.
  /// Compares what the server just said against what this phone last saw, and
  /// files an event for anything new.
  ///
  /// **This is the only way a device can find out that somebody else linked
  /// one.** The server tells every client the same list; noticing that the list
  /// grew is what turns it from information into a warning, and it can only be
  /// noticed by remembering. Ids only are remembered — see
  /// [SecureStore.readKnownDevices].
  ///
  /// The first load after this shipped, and the first on a fresh install, emits
  /// nothing: with nothing stored to compare against, every device present
  /// would read as newly added, and a security screen that cries wolf on its
  /// first run is a security screen nobody reads twice. A test holds this.
  Future<void> _noticeDeviceChanges() async {
    final store = _store;
    final account = accountId;
    final devices = _devices;
    if (store == null || account == null || devices == null) return;

    final current = {for (final device in devices) device.id};
    final known = await store.readKnownDevices(account);
    if (known.isEmpty) {
      await store.writeKnownDevices(account, current);
      return;
    }

    for (final device in devices) {
      if (!known.contains(device.id)) {
        _record(SecurityEventKind.deviceAdded, subject: device.name);
      }
    }
    // Removals are recorded here too, for the ones this phone did not perform:
    // a device signed out from another phone, or revoked by an administrator.
    // There is no name left to give it — the server no longer lists it — and
    // inventing one would be worse than the neutral stand-in.
    final removedElsewhere = known.length - known.intersection(current).length;
    for (var i = 0; i < removedElsewhere; i++) {
      _record(SecurityEventKind.deviceRemoved);
    }
    await store.writeKnownDevices(account, current);
  }

  Future<void> _rememberDevices() async {
    final store = _store;
    final account = accountId;
    final devices = _devices;
    if (store == null || account == null || devices == null) return;
    await store.writeKnownDevices(account, {for (final device in devices) device.id});
  }

  static Failure _explain(ApiException failure) => switch (failure.code) {
        'invalid_totp' => const Failure(FailureKind.invalidTotp),
        'totp_already_enabled' => const Failure(FailureKind.totpAlreadyEnabled),
        'totp_not_set_up' => const Failure(FailureKind.totpNotSetUp),
        'invalid_credentials' => const Failure(FailureKind.invalidPassword),
        'duress_code_matches_password' => const Failure(FailureKind.duressMatchesPassword),
        'rate_limited' => const Failure(FailureKind.tooManyAttempts),
        'device_not_found' => const Failure(FailureKind.deviceNotFound),
        _ => Failure.server(failure.message),
      };
}
