import 'dart:async';
import 'dart:convert';
import 'dart:math';
import '../network/proxy_config.dart';
import '../network/proxy_controller.dart';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'accent_controller.dart';
import 'app_icon.dart';
import 'app_icon_controller.dart';
import 'api_client.dart';
import 'channel_controller.dart';
import 'conversation_controller.dart';
import '../disguise/launcher_disguise.dart';
import '../disguise/skin.dart';
import 'passcode.dart';
import 'edition.dart';
import 'failure.dart';
import 'license_controller.dart';
import '../security/screen_shield.dart';
import '../services/push_wake.dart';
import '../services/sealed_sender_service.dart';
import 'deep_links.dart';
import '../services/wake_up.dart';
import 'privio_services.dart';
import '../models/security_event.dart';
import 'security_controller.dart';
import 'security_event_controller.dart';
import 'screen_shield_controller.dart';
import 'phone_controller.dart';
import 'sticker_controller.dart';
import 'profile_name_controller.dart';
import 'status_controller.dart';
import 'locale_controller.dart';
import 'secure_store.dart';
import '../media/picked_file.dart';

/// Where the app is in the launch sequence, matching screens 1-5 of the design.
///
/// [activation] is the key screen, and it is reached from two directions.
///
/// Before the account, on a fresh install of a build that is activated with a
/// key: what the hosted service is paid for is asked for first, and the key is
/// held until there is an account to bind it to. And after signing in, once
/// per account, for anyone who walked past it the first time and is still
/// unlicensed — because walking past is allowed, and being nagged every launch
/// is not.
///
/// Neither is a wall. The server lets an unlicensed account sign in and read
/// what has already arrived; only sending is gated. A screen that refused
/// entry would be claiming a restriction the server does not apply.
enum AppStage { splash, initialising, activation, welcome, locked, ready }

/// App-wide session and lock state.
///
/// Owns [PrivioServices] and the stage transitions between them. Feature state
/// belongs in the feature; this is only what every screen needs to know.
class AppState extends ChangeNotifier {
  AppState({
    PrivioServices? services,
    SecureStore? store,
    PrivioEdition? edition,
    LauncherDisguise? launcher,
    ScreenShield? screenShield,
    PushWakeListener? pushWake,
    IncomingLinks? links,
    bool? supportsDisguise,
  })  : _injectedServices = services,
        _pushWake = pushWake,
        deepLinks = DeepLinkController(source: links ?? const NoIncomingLinks()),
        _store = store ?? KeystoreSecureStore(),
        _launcherDisguise = launcher ?? const PlatformLauncherDisguise(),
        _screenShield = screenShield ?? PlatformScreenShield(),
        disguiseSupported = supportsDisguise ?? platformSupportsDisguise,
        edition = edition ?? PrivioEdition.current;

  /// Whether this platform can wear the disguise at all.
  ///
  /// iOS cannot, so it is not offered there. An app's display name on iOS is
  /// fixed when it is built and there is no public API to change it, which
  /// would leave an iPhone showing a calculator icon still labelled Privio —
  /// a disguise that says its own name underneath itself. Half a disguise is
  /// not a small version of one; it is the thing it was meant to prevent.
  static bool get platformSupportsDisguise =>
      defaultTargetPlatform != TargetPlatform.iOS;

  /// False on iOS. Injectable so a test can be either kind of device.
  final bool disguiseSupported;

  final PrivioServices? _injectedServices;

  /// The platform's push callbacks, wired in by whoever built this.
  ///
  /// Null in a test, and null on a platform with nothing to listen to. The
  /// alternative — reaching for a method channel from inside sign-in — needs a
  /// binding this class has no business assuming, and made every test that
  /// merely signs somebody in fail on a channel it never asked for.
  final PushWakeListener? _pushWake;
  final SecureStore _store;

  /// The app's entry in the launcher. Injectable so a test can drive a device
  /// that refuses the change, which is a case no emulator here can produce.
  final LauncherDisguise _launcherDisguise;
  final ScreenShield _screenShield;

  /// Which build this is. Injectable only so a test can be a store build; a
  /// shipped app has exactly one, fixed at compile time.
  final PrivioEdition edition;

  PrivioServices? _services;
  ConversationController? _conversations;
  ChannelController? _channels;
  LicenseController? _license;
  SecurityController? _security;
  StatusController? _profileStatus;
  ProfileNameController? _names;
  StickerController? _stickers;
  SecurityEventController? _securityEvents;
  PhoneController? _phone;
  WakeUpController? _wakeUp;

  /// Channel links that arrived from outside the app.
  ///
  /// Owned here rather than created per screen because a link can arrive at any
  /// stage — cold start, lock screen, halfway through signing up — and has to
  /// outlive whatever is on screen when it does.
  final DeepLinkController deepLinks;

  /// Which language the interface is in.
  ///
  /// Its own notifier rather than a field here, because the `MaterialApp` has
  /// to rebuild on a change and nothing else does: a language change is not a
  /// reason to rebuild every listener of [AppState].
  ///
  /// Loaded per account in [_onSignedIn] and reset by the sign-out and wipe
  /// paths, which is the same rule as the rest of the per-account state.
  late final LocaleController locale = LocaleController(_store);

  /// Which colour this account's interface is drawn in. Same rule as the
  /// language: per account, loaded at sign-in, reset by every path that ends an
  /// account's use of this device.
  late final AccentController accent = AccentController(_store);

  /// Which colour the home-screen icon wears. Per installation rather than per
  /// account — see [AppIconController].
  late final AppIconController appIcon = AppIconController(_store, _launcherDisguise);

  /// Whether this account has asked the operating system to protect its screen.
  ///
  /// Per account, like the accent and the language beside it — and unlike the
  /// icon, which belongs to the phone. What the two platforms actually do about
  /// it differs, and [ScreenShieldController] carries the capability rather
  /// than flattening it.
  late final ScreenShieldController screenShield =
      ScreenShieldController(_screenShield, _store);

  AppStage _stage = AppStage.splash;
  String? _username;
  String? _accountId;
  double _initProgress = 0;
  String? _sessionToken;
  bool _screenLockSet = false;
  bool _selfDestructArmed = false;
  int _failedUnlocks = 0;
  PasscodeKind? _passcodeKind;
  CalculatorSkin? _disguise;
  LauncherCapability _launcher = LauncherCapability.none;
  String? _disguiseError;
  double _textScale = 1;
  bool _busy = false;
  Failure? _authFailure;

  /// Which tab of the shell is showing.
  ///
  /// The tabs are kept alive by an `IndexedStack`, so `initState` fires once
  /// and a screen that loaded something on the way in never loads it again.
  /// This is how one finds out it is being looked at.
  int get selectedTab => _selectedTab;
  int _selectedTab = 0;

  set selectedTab(int index) {
    if (_selectedTab == index) return;
    _selectedTab = index;
    notifyListeners();
  }

  AppStage get stage => _stage;
  String? get username => _username;
  String? get accountId => _accountId;
  double get initProgress => _initProgress;

  /// Whether this device has a passcode on the app. Read at launch, because the
  /// stage machine needs it anyway.
  bool get screenLockSet => _screenLockSet;

  /// How many wrong codes in a row destroy the account, where that is on.
  static const int selfDestructLimit = 5;

  /// Whether this account destroys itself after [selfDestructLimit] wrong
  /// codes at this device's lock screen. Off unless somebody turned it on.
  bool get selfDestructArmed => _selfDestructArmed;

  /// Whether it can be turned on here at all. It needs a lock to count wrong
  /// codes at, and it cannot share a phone with the calculator disguise: there
  /// every sum that happens to be as long as the code is a wrong code, and a
  /// calculator that deletes an account after five sums is not a protection.
  bool get selfDestructAvailable => _screenLockSet && _disguise == null;

  /// How many more wrong codes the account survives, or null while that is
  /// nobody's concern — it is off, or nothing has been got wrong yet.
  int? get unlocksLeft =>
      _selfDestructArmed && _failedUnlocks > 0 ? selfDestructLimit - _failedUnlocks : null;

  /// What shape it has, so the lock screen knows what to draw before anything
  /// is typed.
  PasscodeKind? get passcodeKind => _passcodeKind;

  /// Which calculator this device opens to when locked, or null for the lock
  /// screen.
  CalculatorSkin? get disguise => _disguise;

  /// True when a disguise could be switched on at all.
  ///
  /// A calculator has ten keys and no letters, so a passphrase cannot be typed
  /// into one. Rather than quietly offering a disguise that could never be got
  /// past, the setting says so and points at the screen lock.
  bool get disguiseAvailable =>
      disguiseSupported && _screenLockSet && (_passcodeKind?.isNumeric ?? false);

  /// What this device can change about the launcher entry: on Android both the
  /// icon and the name, on iOS the icon only, and on the web neither.
  LauncherCapability get launcherCapability => _launcher;

  /// Set when the launcher refused a change, so the screen can say the icon did
  /// not move rather than leaving someone to find out from the home screen.
  String? get disguiseError => _disguiseError;

  /// How much larger or smaller than the design's size text is drawn. The one
  /// appearance setting that does something: the rest of that screen used to be
  /// four rows that did nothing at all.
  double get textScale => _textScale;

  /// The sizes offered, as multipliers of the design.
  ///
  /// Keyed by an id rather than by the word on the row: the word is different
  /// in each of the app's five languages, and a map keyed by "Large" would have
  /// stopped matching the moment somebody switched.
  static const Map<String, double> textScales = {
    'small': 0.9,
    'medium': 1,
    'large': 1.15,
    'larger': 1.3,
  };

  /// Which of [textScales] is in force. The screen turns it into a word.
  String get textScaleId => textScales.entries
      .firstWhere(
        (entry) => (entry.value - _textScale).abs() < 0.01,
        orElse: () => const MapEntry('medium', 1),
      )
      .key;

  Future<void> setTextScale(double scale) async {
    _textScale = scale;
    notifyListeners();
    await _store.writeTextScale(scale);
  }

  /// True while a sign-in or sign-up is in flight.
  bool get busy => _busy;

  /// Whether there is a session behind the current screen.
  ///
  /// The activation screen asks this to know which of its two jobs it is
  /// doing: holding a key for an account that does not exist yet, or redeeming
  /// one for an account that does.
  bool get signedIn => _sessionToken != null;

  /// The last authentication failure, as a case. Sign-in happens before there
  /// is an account to have a language, so the screen says it in English — but
  /// it is the same typed value everywhere, and the screen decides.
  Failure? get authFailure => _authFailure;

  PrivioServices get services {
    final services = _services;
    if (services == null) throw StateError('Services are not ready yet');
    return services;
  }

  ConversationController get conversations {
    return _conversations ??= ConversationController(services)
      // Channel posts are sealed into the same archive as the chats, by the
      // one object that knows how sealing works. Joined here because this is
      // where both controllers exist and neither should reach for the other.
      ..onChannelPostsRestored = (posts) => channels.restorePosts(posts);
  }

  ChannelController get channels =>
      _channels ??= ChannelController(services)
        ..onPostsChanged = (posts) => conversations.cacheChannelPosts(posts);

  /// Activation state. Created lazily like the others, and refreshed on sign-in
  /// so the settings entry knows whether it has anything to say.
  LicenseController get license => _license ??= LicenseController(services.api, store: _store);

  /// How this device asks to be told that something arrived.
  WakeUpController get wakeUp => _wakeUp ??= WakeUpController(services.api);

  /// The second factor, who may see your last-seen, and who is blocked.
  SecurityController get security =>
      // The store is what lets it notice a device somebody else linked: the
      // detection is a diff against what this phone last saw, and without a
      // place to keep that it silently does nothing.
      _security ??= SecurityController(
        services.api,
        store: _store,
        onUnblocked: services.messaging.refreshBlocked,
      );

  /// The line this account published about itself.
  ///
  /// Its own controller rather than a field on [SecurityController], because a
  /// status is not a security setting and the two are read at different moments
  /// — this one on every sign-in, that one only when a settings screen opens.
  StatusController get profileStatus => _profileStatus ??= StatusController(services.api);

  /// This account's own username and display name.
  ///
  /// Held here rather than made by the screen that edits them, because the
  /// account screen, the edit screen and the sign-in path all need the same
  /// answer — and because two screens each holding their own copy is how one
  /// of them ends up showing a name the other has already changed.
  ProfileNameController get names => _names ??= ProfileNameController(services.api);

  /// This account's sticker and custom-emoji packs.
  ///
  /// Held here rather than made by the picker, because the picker is not the
  /// only reader: the message list asks it which pack a received sticker comes
  /// from, and a controller created per screen would have nothing to answer
  /// with until that screen had been opened.
  StickerController get stickers => _stickers ??= StickerController(services.api);

  /// The optional phone number, its two consents, and contact matching.
  PhoneController get phone => _phone ??= PhoneController(services.api);

  /// What has happened to this account's security, kept on this device only.
  ///
  /// Reads and writes `services.securityLog`, which seals with the archive key
  /// — so the list lives exactly as long as the message history on this phone
  /// and dies in the same instant. There is no server side to it, on purpose:
  /// see `screens/security_activity_screen.dart`.
  SecurityEventController get securityEvents =>
      _securityEvents ??= SecurityEventController(services.securityLog);

  /// Files a security event for whoever is signed in.
  ///
  /// Routed through here rather than handed the controller directly, so the
  /// things that *produce* events — the security controller, the proxy, the
  /// crypto layer — never hold a reference to the list that displays them, and
  /// an account switch between the action and the write is caught in one place.
  void _recordSecurityEvent(SecurityEventKind kind, {String? subject}) =>
      detached(securityEvents.record(kind, subject: subject));

  /// Runs the "initialising secure environment" step: opens the keystore, loads
  /// this device's identity, restores a session if there is one, and reads
  /// whether this device has an app lock.
  Future<void> initialise() async {
    _stage = AppStage.initialising;
    notifyListeners();

    // Before anything that can fail or take a while. A link the app was
    // launched by is already waiting at this point, and picking it up first
    // means it survives whatever the rest of start-up decides to do — a lock
    // screen, an activation step, or a welcome screen with no account behind
    // it.
    unawaited(deepLinks.start());

    // Whatever a file picker left in the cache last time — a pick that was
    // abandoned, or a copy made before the app cleaned up after itself.
    unawaited(forgetPickedFiles());

    _setProgress(0.15);
    // The store goes in rather than being made again inside: it holds the
    // archive key the passcode opened, and two instances would mean the lock
    // screen unlocking one of them while the archive waits on the other.
    _services = _injectedServices ?? await PrivioServices.create(secureStore: _store);
    _setProgress(0.45);

    final token = await _store.readToken();
    _username = await _store.readUsername();
    _accountId = await _store.readAccountId();
    // Awaited, unlike most of start-up: the accent decides what colour the
    // first frame after the splash is. Loading it afterwards would show the
    // brand green for a frame on every launch of an app somebody had set to
    // something else — which is the one thing this setting must not do.
    final storedAccountId = _accountId;
    if (storedAccountId != null) await accent.load(storedAccountId);
    // The screen protection is deliberately **not** read here, unlike the accent
    // above it. Two reasons, and the second is the one that decided it:
    //
    // 1. It would be redundant. `_onSignedIn` runs at the end of this method on
    //    a cold start with a session, and loads it there — the same call that
    //    covers the account-switch path.
    // 2. It must not be awaited. Reading it asks the platform, and awaiting a
    //    channel round-trip inside `initialise` is awaiting the splash on
    //    something that may never answer: it deadlocked every widget test that
    //    boots an `AppState`, and on a device with a slow or wedged channel it
    //    would park the app on the splash screen for a setting the app works
    //    perfectly well without.
    //
    // The cost is a few frames at the very start of a cold launch during which
    // the flag is being applied. What is on screen for those frames is the
    // splash, which shows nothing worth protecting.
    _setProgress(0.7);

    _textScale = await _store.readTextScale() ?? 1;
    final hasPasscode = await _store.hasPasscode();
    _screenLockSet = hasPasscode;
    _selfDestructArmed = hasPasscode && await _store.readSelfDestructSecret() != null;
    _failedUnlocks = await _store.readFailedUnlocks();
    _passcodeKind = await _store.passcodeKind();
    _disguise = CalculatorSkin.parse(await _store.readDisguise());
    if (!disguiseSupported && _disguise != null) {
      // A device that cannot wear it must not be left locked behind it — a
      // restored install, or a build where support was withdrawn.
      _disguise = null;
      await _store.writeDisguise(null);
    }
    // Deliberately not awaited. Nothing about starting up depends on what the
    // launcher can do — only the wording on one settings screen does — and a
    // start-up that blocks on a platform channel is a start-up that hangs
    // wherever the channel has nobody on the other end.
    unawaited(_readLauncherCapability());
    _setProgress(1);

    unawaited(license.restore());

    if (token == null) {
      _stage = await _needsActivationFirst() ? AppStage.activation : AppStage.welcome;
    } else {
      services.api.useToken(token);
      _sessionToken = token;
      _stage = hasPasscode ? AppStage.locked : AppStage.ready;
      if (_stage == AppStage.ready) _onSignedIn();
    }
    notifyListeners();
  }

  /// Whether to put the key screen in front of a brand-new install.
  ///
  /// Three ways to answer no, and all of them matter: this build is sold
  /// through a store, a key is already waiting to be redeemed, or the server
  /// does not require one. The last is the only question that needs the
  /// network — and if it cannot be reached, the answer is still no. A launch
  /// screen that a flaky connection can turn into a paywall would be a bug
  /// worse than a missed prompt.
  Future<bool> _needsActivationFirst() async {
    if (!edition.usesLicenseKey) return false;
    if (await _store.readPendingLicenseKey() != null) return false;
    try {
      final info = await services.api.serverInfo();
      return info['licenseRequired'] as bool? ?? false;
    } on Object {
      return false;
    }
  }

  void _setProgress(double value) {
    _initProgress = value;
    notifyListeners();
  }

  // --- Authentication -------------------------------------------------------

  /// Registers a new account and this device's key material in one step.
  /// Creates the account. [displayName] is optional and separate from the
  /// username on purpose: one of the two can be changed afterwards.
  Future<bool> register({
    required String username,
    required String password,
    String? displayName,
  }) =>
      _authenticate(
        () async => services.api.register(
          username: username,
          password: password,
          displayName: displayName,
          device: await _deviceRegistration(),
        ),
      );

  /// Whether a username is still free, for the field that asks before the
  /// form is sent. Null means the question could not be answered — offline,
  /// or rate-limited — which the field draws as nothing rather than as a no.
  Future<bool?> usernameAvailable(String username) async {
    try {
      final answer = await services.api.usernameAvailable(username);
      return answer['available'] as bool?;
    } on Object {
      return null;
    }
  }

  Future<bool> signIn({
    required String username,
    required String password,
    String? totpCode,
  }) =>
      _authenticate(
        () async => services.api.login(
          username: username,
          password: password,
          totpCode: totpCode,
          device: await _deviceRegistration(),
        ),
      );

  Future<bool> _authenticate(Future<Map<String, dynamic>> Function() call) async {
    _busy = true;
    _authFailure = null;
    notifyListeners();
    try {
      final result = await call();
      final token = result['token'] as String;
      _sessionToken = token;
      _username = result['username'] as String;
      _accountId = result['accountId'] as String;
      services.api.useToken(token);
      await _store.writeSession(
        token: token,
        username: _username!,
        accountId: _accountId!,
      );
      _stage = AppStage.ready;
      _onSignedIn();
      return true;
    } on ApiException catch (failure) {
      _authFailure = _explain(failure);
      return false;
    } on Object catch (error) {
      _authFailure = Failure.reaching(error, FailureKind.unreachableCheckConnection);
      return false;
    } finally {
      _busy = false;
      notifyListeners();
    }
  }

  /// Server error codes turned into cases a person can be told about.
  static Failure _explain(ApiException failure) => switch (failure.code) {
        'username_taken' => const Failure(FailureKind.usernameTaken),
        'invalid_credentials' => const Failure(FailureKind.invalidCredentials),
        'totp_required' => const Failure(FailureKind.totpRequired),
        'invalid_totp' => const Failure(FailureKind.invalidTwoFactorCode),
        'invalid_request' =>
          Failure(FailureKind.checkUsernameAndPassword, detail: failure.message),
        'rate_limited' => const Failure(FailureKind.tooManyAttempts),
        // The limit on one account's name, as against the one on an address:
        // the same thing to be told, and the same thing to do about it.
        'too_many_attempts' => const Failure(FailureKind.tooManyAttempts),
        'too_many_devices' => const Failure(FailureKind.tooManyDevices),
        _ => Failure.server(failure.message),
      };

  /// The public key material this device publishes when it registers.
  Future<Map<String, dynamic>> _deviceRegistration() => services.crypto.buildRegistration(
        name: _deviceName(),
        platform: _platformName(),
      );

  static String _deviceName() => switch (defaultTargetPlatform) {
        TargetPlatform.iOS => 'iPhone',
        TargetPlatform.android => 'Android phone',
        TargetPlatform.macOS => 'Mac',
        TargetPlatform.windows => 'Windows PC',
        TargetPlatform.linux => 'Linux PC',
        _ => 'Privio device',
      };

  static String _platformName() {
    if (kIsWeb) return 'web';
    return switch (defaultTargetPlatform) {
      TargetPlatform.iOS => 'ios',
      TargetPlatform.android => 'android',
      _ => 'desktop',
    };
  }

  void _onSignedIn() {
    // The interface language, before anything else is read: it decides what
    // every screen that is about to appear is written in. `load` resets to
    // English first and notifies again when the stored choice arrives, so a
    // slow keystore shows English for a frame rather than the last account's
    // language.
    final account = _accountId;
    if (account != null) {
      detached(locale.load(account));
      // Already loaded on a cold start; this is the account-switch path, where
      // the app is on screen and the reset-then-read is what keeps one
      // account's colour off the next account's screen.
      if (accent.accountId != account) detached(accent.load(account));
      // The account-switch path. Already loaded on a cold start, and the reset
      // inside `load` is what stops one account's protection covering the next
      // account's screen.
      if (screenShield.accountId != account) detached(screenShield.load(account));
      // Whether this account takes calls only from confirmed contacts. Read at
      // sign-in rather than at the first call: a security setting that waits
      // for a restart is one somebody will believe is on when it is not.
      detached(services.calls.loadSettings(account));
      // The account's own status line. `load` resets to nothing first and takes
      // the id it is loading for, so the previous account's status is never on
      // screen while this one's read is in flight, and an answer that arrives
      // after another switch is dropped rather than applied.
      detached(profileStatus.load(account));
      // The account's own two names, under the same rule: loaded per account,
      // and an answer that arrives after a switch is dropped.
      detached(names.load(account));
      // The packs, for the same reason and with the same guard: they belong to
      // the account, and an answer that arrives after a switch is dropped.
      if (stickers.accountId != account) detached(stickers.load(account));
      // The phone link, under the same rule: per account, and an answer that
      // arrives after a switch is dropped rather than applied.
      if (phone.accountId != account) detached(phone.load(account));
      phone.onSecurityEvent = _recordSecurityEvent;
      // The local security log, and the wire that feeds it. Both before any
      // screen can ask for them, so an event that happens in the first seconds
      // after sign-in is filed under the account it belongs to rather than
      // dropped for want of an owner.
      if (securityEvents.accountId != account) detached(securityEvents.load(account));
      security
        ..accountId = account
        ..onSecurityEvent = _recordSecurityEvent;
      conversations.onSecurityEvent = _recordSecurityEvent;
      // Whether a changed safety number locks the chat. Read at sign-in rather
      // than when a chat opens: a security setting that waits for a screen is
      // one somebody will believe is on when it is not.
      detached(conversations.loadKeyChangeBlocking(account));
      detached(conversations.loadShareLocation(account));
      ProxyController.instance.onRoutingChanged = ({required bool enabled}) =>
          _recordSecurityEvent(
            enabled ? SecurityEventKind.proxyEnabled : SecurityEventKind.proxyDisabled,
          );
      ProxyController.instance.onTorReady = _catchUpAfterTor;
    }
    // Read the sealed history back first, then start draining the queue and top
    // up prekeys — but never block the UI on any of it.
    final controller = conversations..accountId = _accountId;
    detached(
      controller.restore().then((_) {
        // Saved exists from sign-in rather than from the first visit, so both
        // ways in open the same conversation and the chat list can show it
        // without somebody having had to go looking first. Idempotent: it is
        // keyed on the account id, and there is one of those.
        final name = _username;
        if (name != null) controller.ensureSaved(username: name);
        controller.start(token: _sessionToken);
        // The marks in the lists come from the keystore, for the chats just
        // read back. After the restore, not beside it: asked any earlier, the
        // store is still empty and the answer is about nobody. The contact
        // list may never answer, and a phone offline still knows whom it has
        // verified.
        detached(controller.refreshTrust());
      }),
    );
    // The store builds register themselves; the free ones do not, because
    // choosing a distributor is a disclosure and therefore the user's to make.
    // Either way this must not block the chat list from appearing.
    detached(wakeUp.ensureRegistered());
    // The platform's side of push: a wake-up means fetch, and a reissued token
    // means tell the server before it goes on posting to the old one.
    //
    // Null unless something wired it in. Listening on a method channel needs a
    // binding and a platform behind it, and neither is a thing this class
    // should assume it has — the composition root in `main.dart` knows, and a
    // test that never asked for push should not have to stub one out.
    _pushWake?.listen(
      onWake: () => controller.drain(),
      onTokenChanged: (token) => wakeUp.handleTokenChanged(token),
    );
    detached(controller.refreshContacts());
    // A key request arrives on the socket, and the channels' keys live in a
    // different controller: the conversation one answers for groups and calls
    // this for the rest.
    controller.onKeyRequest = () => channels.deliverPendingKeys();
    detached(controller.maintainKeys());
    // A "their key changed" notice raised in an earlier run is still owed to
    // the user, so it is read back before anything else can bury it.
    detached(controller.loadKeyChangeAlerts());
    detached(controller.loadPrivateChatsCode());
    // So a send can address this account's own other devices. Without it the
    // copy has nowhere to go and a second device's history quietly diverges.
    services.messaging.identifyAs(_username);
    // Sealed sender: whose access key to derive for a send, which accounts'
    // sealed messages to drop, and the trust root and certificate. None of it
    // blocks the app; until it is ready every send goes the way it always has.
    services.messaging.profileKeyOf = (accountId) {
      final key = services.store.conversationWith(accountId)?.user?.profileKey;
      return key == null ? null : base64Decode(key);
    };
    detached(services.messaging.refreshBlocked());
    final sealedAccount = _accountId;
    if (sealedAccount != null) detached(services.sealedSender.start(sealedAccount));
    // Where a call would find a relay, fetched now rather than when someone
    // dials: asking at the moment of a call tells the server a call is about
    // to happen, and everything else about a call is sealed from it.
    unawaited(services.ice.ensure());
    // Whether this server sells access is a property of the server, so it has
    // to be asked rather than assumed. Never blocks the UI.
    //
    // A key entered before the account existed is spent first, the moment there
    // is an account to bind it to; redeeming already brings the status back, so
    // only the case where there was nothing to redeem needs the extra call. A
    // failure here leaves a signed-in, readable app and a message on the
    // licence screen, not a blocked launch.
    unawaited(
      license.redeemPending().then((redeemed) async {
        if (!redeemed) await license.refresh();
        await _askAboutLicense();
      }),
    );
  }

  /// The second chance: shows the key screen to someone who is signed in,
  /// still unlicensed, and has not been asked before.
  ///
  /// The first chance is the launch screen, before the account. This one exists
  /// because that screen can be walked past — deliberately — and an account
  /// that skipped it would otherwise only ever learn it needs a key by trying
  /// to send and being refused.
  ///
  /// Never in front of the app: the answer arrives over the network, and a
  /// launch that waits on a licence server is a launch that fails when the
  /// licence server does.
  Future<void> _askAboutLicense() async {
    if (!license.needsActivation) return;
    // Only the builds that are activated with a key ask for one. An App Store
    // or Play build was paid for at the moment it was installed, so there is
    // nothing for its owner to type — putting a key field in front of them
    // would be asking for something this build cannot have. If such a build
    // still comes back unlicensed, that is a receipt to settle with the store,
    // and the License row in Settings is where it says so.
    if (!edition.usesLicenseKey) return;
    // Never over the lock screen, and never over a sign-out that happened while
    // the request was in flight.
    if (_stage != AppStage.ready) return;
    final accountId = _accountId;
    if (accountId == null) return;
    // Asked once per account. Someone who said "Not now" is not asked again on
    // every launch — the Settings row and the send error are enough after that.
    if (await _store.readActivationAskedFor() == accountId) return;
    if (_stage != AppStage.ready) return;
    _stage = AppStage.activation;
    notifyListeners();
  }

  /// Turns the app lock on, or changes the passcode.
  ///
  /// Nothing in the app could do this until recently: `AppStage.locked` existed,
  /// the lock screen existed, and no code path ever set a passcode, so the lock
  /// could never come on.
  Future<void> setScreenLock(String passcode, PasscodeKind kind) async {
    await _store.setPasscode(passcode, kind);
    _screenLockSet = true;
    _passcodeKind = kind;
    _recordSecurityEvent(SecurityEventKind.screenLockChanged);
    notifyListeners();
  }

  /// Turns it off. Takes the duress code with it: a code that unlocks nothing
  /// cannot be typed at a lock screen that is not there, and leaving it behind
  /// would be a wipe waiting on a screen nobody sees.
  Future<void> clearScreenLock() async {
    await _store.clearPasscode();
    await _store.setDuressCode(null);
    await _store.writeDisguise(null);
    await _disarmSelfDestructHere();
    _screenLockSet = false;
    _passcodeKind = null;
    _disguise = null;
    // One event for both, and deliberately without saying which: the log lives
    // on the phone, and a line reading "screen lock removed" tells whoever
    // picked the phone up that there is nothing in their way.
    _recordSecurityEvent(SecurityEventKind.screenLockChanged);
    notifyListeners();
  }

  Future<void> _readLauncherCapability() async {
    final capability = await _launcherDisguise.capability();
    if (capability == _launcher) return;
    _launcher = capability;
    notifyListeners();
  }

  /// Puts the disguise on, or takes it off.
  ///
  /// Turning the lock off takes it with it, so this cannot outlive the code
  /// that opens it: a calculator nobody can get past is a locked-out phone.
  Future<void> setDisguise(CalculatorSkin? skin) async {
    if (skin != null && !disguiseAvailable) return;
    // The two cannot share a phone — see [selfDestructAvailable].
    if (skin != null) await _disarmSelfDestructHere();
    await _store.writeDisguise(skin?.name);
    _disguise = skin;
    _disguiseError = null;
    // The lock screen is Privio's to change and the launcher is the platform's
    // to refuse. The setting takes effect either way — a disguise that is on
    // everywhere except the home screen is still worth having — and the failure
    // is reported rather than swallowed.
    try {
      // Taking the disguise off puts back what this device chose, not the
      // default: somebody who set a purple icon — or one of the artwork styles
      // — and then used the disguise for an evening should get it back, not a
      // surprise. The style is asked for first, because it is the one that
      // would otherwise be silently replaced by a colour.
      final style = appIcon.style;
      await _launcherDisguise.show(
        skin != null
            ? const LauncherEntry.calculator()
            : style != null
                ? LauncherEntry.styled(style)
                : LauncherEntry.icon(appIcon.colour),
      );
    } on LauncherDisguiseException catch (failure) {
      _disguiseError = failure.message;
    }
    notifyListeners();
  }

  /// Whether [code] is this device's app-lock passcode.
  ///
  /// Exists so a duress code that *is* the unlock code can be refused before it
  /// is set. The lock screen checks duress first, on purpose, so the two being
  /// equal turns every unlock into a wipe — and the wipe is deliberately silent,
  /// which leaves "my code stopped working" as the only visible symptom of an
  /// account being destroyed.
  ///
  /// Deliberately not routed through `unlockWithPasscode`: that one wipes.
  Future<bool> isScreenLockPasscode(String code) => _store.verifyPasscode(code);

  /// Stores the duress code locally so the lock screen can recognise it with no
  /// network. Only ever called with what the server has just accepted.
  Future<void> rememberDuressCode(String? code) => _store.setDuressCode(code);

  /// Leaves the activation step, for wherever it was entered from.
  ///
  /// Before the account there is nothing signed in yet, so it goes back to the
  /// welcome flow; afterwards it goes into the app. [asked] records that this
  /// account has now seen the question, which is what "Not now" means — a
  /// successful activation does not need recording, because the server stops
  /// saying a key is needed. There is nothing to record before an account
  /// exists, and nothing that needs it: that screen is only ever shown to an
  /// install with no session at all.
  Future<void> leaveActivation({bool asked = true}) async {
    if (_stage != AppStage.activation) return;
    final accountId = _accountId;
    if (asked && accountId != null && _sessionToken != null) {
      await _store.writeActivationAskedFor(accountId);
    }
    _stage = _sessionToken == null ? AppStage.welcome : AppStage.ready;
    notifyListeners();
  }

  // --- Lock -----------------------------------------------------------------

  Future<bool> unlockWithPasscode(String passcode) async {
    // Nothing to unlock. The only way to be locked with no passcode set is a
    // duress wipe that has already happened: it destroyed the passcode along
    // with everything else, so the lock screen it left behind has no input
    // that opens it — not the attacker's, and not the owner's either. Until
    // now that was a dead end for as long as the app kept running, and the way
    // out was to kill it and start it again, which nothing says.
    //
    // The wipe still passes unremarked at the moment it happens; this is the
    // entry after it. Leaving here rather than there is what keeps a wipe
    // looking like a typo to whoever is watching the screen, and what it
    // leaves is where a fresh install starts: nothing signed in, nothing on
    // disk, no lock to get past. It is the same decision the wipe already made
    // about the disguise, which it clears for the same reason — an app its own
    // owner cannot get back into is not a safer app.
    if (!_screenLockSet) {
      _stage = AppStage.welcome;
      notifyListeners();
      return false;
    }

    // Both checks below derive an Argon2id key, which is the point of them and
    // costs about a tenth of a second each. Something that cannot be either
    // code must not pay that: in the calculator disguise this runs on every
    // equals press, and a calculator that pauses before answering is exactly
    // the tell the disguise exists to avoid. The length is not a secret — the
    // lock screen draws four dots or six.
    final expected = _passcodeKind?.length;
    if (expected != null && passcode.length != expected) return false;

    // The duress code is checked first and answers false either way: from the
    // outside, a wipe and a wrong passcode are the same event.
    if (await _store.verifyDuressCode(passcode)) {
      await _duressWipe(passcode);
      return false;
    }

    final secret = _selfDestructArmed ? await _store.readSelfDestructSecret() : null;
    if (secret == null) {
      final ok = await _store.verifyPasscode(passcode);
      if (ok) unlock();
      return ok;
    }

    // Armed. The attempt is written down *before* the code is looked at: if
    // it were counted afterwards, closing the app between the check and the
    // write would be a way to guess for ever. A right code takes it back.
    _failedUnlocks += 1;
    await _store.writeFailedUnlocks(_failedUnlocks);
    if (await _store.verifyPasscode(passcode)) {
      _failedUnlocks = 0;
      await _store.writeFailedUnlocks(0);
      unlock();
      return true;
    }
    if (_failedUnlocks >= selfDestructLimit) {
      // Exactly the wipe the duress code performs, by the same code path:
      // this device first and unconditionally, then the server, with the
      // credential this device was given for it. And as quiet — the screen
      // shows one more wrong code.
      await _duressWipe(secret);
      _selfDestructArmed = false;
      _failedUnlocks = 0;
      return false;
    }
    notifyListeners();
    return false;
  }

  /// Turns self-destruction on or off for this account.
  ///
  /// Asks for the account password either way, and the server checks it: a
  /// phone left unlocked on a table must not be something a passer-by can
  /// arm. Returns what went wrong, or null.
  Future<Failure?> setSelfDestruct({required bool armed, required String password}) async {
    final services = _services;
    if (services == null) return const Failure(FailureKind.unreachableCheckConnection);
    if (armed && !selfDestructAvailable) return const Failure(FailureKind.unreachableCheckConnection);
    final secret = armed ? base64Encode(_randomBytes(32)) : null;
    try {
      await services.api.setSelfDestruct(currentPassword: password, secret: secret);
    } on ApiException catch (failure) {
      return failure.code == 'invalid_credentials'
          ? const Failure(FailureKind.invalidPassword)
          : failure.code == 'rate_limited'
              ? const Failure(FailureKind.tooManyAttempts)
              : Failure.server(failure.message);
    } on Object catch (error) {
      return Failure.reaching(error, FailureKind.unreachableCheckConnection);
    }
    await _store.writeSelfDestructSecret(secret);
    await _store.writeFailedUnlocks(0);
    _selfDestructArmed = armed;
    _failedUnlocks = 0;
    _recordSecurityEvent(SecurityEventKind.screenLockChanged);
    notifyListeners();
    return null;
  }

  /// Forgets this device's credential for it. The server may still hold the
  /// digest; with nothing left that matches it, it opens nothing.
  Future<void> _disarmSelfDestructHere() async {
    await _store.writeSelfDestructSecret(null);
    await _store.writeFailedUnlocks(0);
    _selfDestructArmed = false;
    _failedUnlocks = 0;
  }

  static Uint8List _randomBytes(int length) {
    final random = Random.secure();
    return Uint8List.fromList([for (var i = 0; i < length; i++) random.nextInt(256)]);
  }

  /// Destroys everything this device holds, and asks the server to destroy what
  /// it holds, after the duress code was entered at the lock screen.
  ///
  /// Local first, and unconditionally: the phone is in someone else's hands, and
  /// the network is the part that might not be there. The server call carries
  /// the code rather than the password, because under duress the password is
  /// the one thing nobody is about to type.
  Future<void> _duressWipe(String code) async {
    final services = _services;
    if (services != null) {
      _conversations?.stop();
      services.messaging.identifyAs(null);
      services.ice.clear();
      services.store.clear();
      try {
        // A call that is up keeps the microphone open behind the lock screen.
        // Nobody is told anything: there may be no time for it.
        await services.forgetCalls(tell: false);
      } on Object {
        // Same as below.
      }
      try {
        await services.archive.clear();
      } on Object {
        // Nothing here may stop the rest of the wipe.
      }
      try {
        await services.crypto.wipe();
      } on Object {
        // Same.
      }
      unawaited(_wipeOnServer(services, code));
    }
    await _store.wipe();
    // Silently: see [LocaleController.signedOut]. Everything else here is
    // equally quiet, for the same reason.
    locale.signedOut(notify: false);
    accent.signedOut(notify: false);
    detached(screenShield.signedOut(notify: false));
    _conversations?.dispose();
    _conversations = null;
    _channels?.dispose();
    _channels = null;
    _license?.dispose();
    _license = null;
    _security?.dispose();
    _security = null;
    _profileStatus?.dispose();
    _profileStatus = null;
    _names?.dispose();
    _names = null;
    _stickers?.dispose();
    _stickers = null;
    // The security log goes with the history it is sealed beside. Keeping a
    // list of when this account changed its password, on a phone the account is
    // no longer on, would be a record with an owner and no owner's consent.
    //
    // Straight at the log rather than through the controller: the controller
    // may never have been built — nobody opened the screen — and building one
    // here only to dispose it two lines later leaves a `notifyListeners` from
    // the in-flight clear landing on a disposed object.
    detached(_services?.securityLog.clear() ?? Future<void>.value());
    _securityEvents?.dispose();
    _securityEvents = null;
    _phone?.dispose();
    _phone = null;
    _pushWake?.stop();
    _wakeUp?.dispose();
    _wakeUp = null;
    _screenLockSet = false;
    _passcodeKind = null;
    // In memory as well as on disk. A disguise left set after a wipe would send
    // whoever holds the phone next to a calculator with no code to get past it.
    _disguise = null;
    _sessionToken = null;
    _username = null;
    _accountId = null;
    // Deliberately not `_stage` and not `notifyListeners()`: the screen must not
    // move while somebody is watching it. What happens instead is one entry
    // later, in [unlockWithPasscode] — see the note there.
  }

  /// Best effort, and deliberately not awaited by the caller: a phone with no
  /// signal must still lose its local copy immediately.
  Future<void> _wipeOnServer(PrivioServices services, String code) async {
    try {
      await services.api.wipeAccount(code);
    } on Object {
      // The local wipe has already happened. There is nothing to report to a
      // screen that is about to be showing a wrong-PIN error.
    } finally {
      // Here and not with the rest of the teardown: this request is the last
      // thing the session token is for, and it is the request that authorises
      // it. Clearing the token first would leave the server holding the
      // account the wipe was supposed to empty.
      services.api.useToken(null);
    }
  }

  void unlock() {
    _stage = AppStage.ready;
    _onSignedIn();
    notifyListeners();
  }

  /// Re-locks on backgrounding, so a shoulder-surfer gets the PIN pad.
  ///
  /// Also the moment an automatic backup happens: the history has just been
  /// flushed, the app is not being used, and it is the point at which "I lost
  /// my phone" starts being a possibility.
  void lock() {
    // Private chats go back into hiding whenever the app is left, lock or no
    // lock: showing them is for this visit.
    _conversations?.hidePrivateChats();
    // A device with no passcode has nothing to unlock with. Arming the lock
    // there is not a stricter lock, it is a device its own owner cannot get
    // back into: the lock screen has exactly one way past it, and on a device
    // that never set one, no input is the right one. Backgrounding the app
    // used to do this.
    if (!_screenLockSet) return;
    // Activation counts as being inside the app: the account is signed in, and
    // what is on screen is a key someone is typing. Unlocking runs the license
    // question again, so the step comes back rather than being skipped.
    if (_stage == AppStage.ready || _stage == AppStage.activation) {
      _conversations
        ?..stop()
        ..flush();
      unawaited(_services?.backup.backUpIfDue() ?? Future<bool>.value(false));
      _stage = AppStage.locked;
      notifyListeners();
    }
  }

  /// Deletes the account on the server, then destroys everything here.
  ///
  /// The server asks for the password, which is what stops a session somebody
  /// picked up from ending an account. Nothing local is touched until the
  /// server has actually done it: a failed delete that had already wiped the
  /// phone would be the worst of both.
  ///
  /// Returns null on success, or the case to tell the user about.
  Future<Failure?> deleteAccount(String currentPassword) async {
    try {
      await services.api.deleteAccount(currentPassword);
    } on ApiException catch (failure) {
      return Failure.server(failure.message);
    } on Object catch (error) {
      return Failure.reaching(error, FailureKind.unreachable);
    }

    _conversations?.stop();
    try {
      await services.forgetCalls(tell: false);
    } on Object {
      // As below.
    }
    services.api.useToken(null);
    services.messaging.identifyAs(null);
    services.ice.clear();
    services.store.clear();
    try {
      await services.archive.clear();
    } on Object {
      // The account is gone; nothing here may stop the rest.
    }
    try {
      // Unlike signing out, the identity goes too. There is no account left
      // for these keys to belong to, and keeping them is only a liability.
      await services.crypto.wipe();
    } on Object {
      // Same.
    }
    _conversations?.dispose();
    _conversations = null;
    _channels?.dispose();
    _channels = null;
    _license?.dispose();
    _license = null;
    _security?.dispose();
    _security = null;
    _profileStatus?.dispose();
    _profileStatus = null;
    _names?.dispose();
    _names = null;
    _stickers?.dispose();
    _stickers = null;
    // The security log goes with the history it is sealed beside. Keeping a
    // list of when this account changed its password, on a phone the account is
    // no longer on, would be a record with an owner and no owner's consent.
    //
    // Straight at the log rather than through the controller: the controller
    // may never have been built — nobody opened the screen — and building one
    // here only to dispose it two lines later leaves a `notifyListeners` from
    // the in-flight clear landing on a disposed object.
    detached(_services?.securityLog.clear() ?? Future<void>.value());
    _securityEvents?.dispose();
    _securityEvents = null;
    _phone?.dispose();
    _phone = null;
    _pushWake?.stop();
    _wakeUp?.dispose();
    _wakeUp = null;
    await _store.wipe();
    locale.signedOut();
    accent.signedOut();
    detached(screenShield.signedOut());
    _screenLockSet = false;
    _passcodeKind = null;
    _disguise = null;
    _sessionToken = null;
    _username = null;
    _accountId = null;
    _stage = AppStage.welcome;
    notifyListeners();
    return null;
  }

  /// Ends the session and leaves nothing of this account behind.
  ///
  /// The rule this has to satisfy is simple to state and was not being met:
  /// **whatever the next account sees must be its own.** A sign-out is the only
  /// boundary between two people on one phone, so everything that was built
  /// while signed in has to be taken down here — not stopped, taken down.
  ///
  /// Stopping was the bug. `_conversations?.stop()` cancels the timers and
  /// closes the socket but clears nothing, and the controller was then handed
  /// to the next account by the `??=` in its getter, still holding the previous
  /// one's profile picture, contacts and decrypted attachments. The fix is the
  /// same shape [deleteAccount] and the duress wipe already had: dispose it and
  /// drop it, so the next read builds a new one.
  Future<void> signOut() async {
    _conversations?.stop();
    try {
      await services.forgetCalls(tell: true);
    } on Object {
      // Leaving comes first.
    }
    // Nothing somebody chose to attach outlives the account on this device.
    unawaited(forgetPickedFiles());
    // Before the session goes: clearing the push token needs the token that
    // authorises it. A device that signs out while still registered leaves the
    // relay posting wake-ups to a phone that is no longer this account's — and
    // on a resold or handed-on phone, to somebody else's.
    await wakeUp.signOutOfPush();
    try {
      await services.api.logout();
    } on Object {
      // A dead session on the server is no reason to keep one on the device.
    }
    // Bumps the transport's session counter, which is what makes every request
    // still in flight refuse to apply its answer. Kept before the teardown
    // below so a reply that lands during it has already been disowned.
    services.api.useToken(null);
    services.messaging.identifyAs(null);
    _sessionToken = null;
    services.ice.clear();
    services.store.clear();
    _pushWake?.stop();
    _conversations?.dispose();
    _conversations = null;
    _channels?.dispose();
    _channels = null;
    _license?.dispose();
    _wakeUp?.dispose();
    _license = null;
    _security?.dispose();
    _security = null;
    _profileStatus?.dispose();
    _profileStatus = null;
    _names?.dispose();
    _names = null;
    _stickers?.dispose();
    _stickers = null;
    // The security log goes with the history it is sealed beside. Keeping a
    // list of when this account changed its password, on a phone the account is
    // no longer on, would be a record with an owner and no owner's consent.
    //
    // Straight at the log rather than through the controller: the controller
    // may never have been built — nobody opened the screen — and building one
    // here only to dispose it two lines later leaves a `notifyListeners` from
    // the in-flight clear landing on a disposed object.
    detached(_services?.securityLog.clear() ?? Future<void>.value());
    _securityEvents?.dispose();
    _securityEvents = null;
    _phone?.dispose();
    _phone = null;
    _screenLockSet = false;
    _passcodeKind = null;
    _disguise = null;
    await services.archive.clear();
    try {
      // The identity goes too, and this is not the same trade-off as it looks.
      //
      // It used to stay, on the reasoning that signing back into the same
      // account should keep its sessions. But the keys here are not the
      // device's, they are the *account's*: the identity key a safety number is
      // computed from, the Signal sessions with every contact, and the channel
      // and group keys. Leaving them meant the next account on this phone
      // signed as the previous one — same fingerprint, same safety number — and
      // held the keys to private channels it had never been in.
      //
      // It costs nothing to take them: both `register` and `login` send a fresh
      // device registration, and the server inserts a new device row for each
      // sign-in either way, so re-registering is what already happened.
      await services.crypto.wipe();
    } on Object {
      // A keystore that will not clear must not strand somebody on a screen
      // belonging to an account they have just left.
    }
    await _store.wipe();
    await ProxyController.instance.persistAfterLogout();
    locale.signedOut();
    accent.signedOut();
    detached(screenShield.signedOut());
    _username = null;
    _accountId = null;
    _stage = AppStage.welcome;
    notifyListeners();
  }

  /// Tor has a circuit. Everything asked for before that was refused, so what
  /// a start normally fetches is fetched now.
  ///
  /// Sealed sender above all: without its certificate this device sends the
  /// ordinary way, naming its account to the server, for as long as the app
  /// runs. Somebody who turned Tor on is the last person that should happen to.
  void _catchUpAfterTor() {
    final account = _accountId;
    if (_stage != AppStage.ready || account == null || _sessionToken == null) return;
    // First, because opening a sealed message waits for it: an empty list
    // would let through what somebody blocked had sealed.
    detached(services.messaging.refreshBlocked());
    _conversations?.stop();
    _conversations?.start(token: _sessionToken);
    if (services.sealedSender.status != SealedSenderStatus.on) {
      detached(services.sealedSender.start(account));
    }
    final conversations = _conversations;
    if (conversations == null) return;
    detached(conversations.refreshContacts());
    // Once per start is all prekeys get, and with Tor that one attempt always
    // comes too early: they would never be replenished or replaced again.
    detached(conversations.maintainKeys());
  }

  Future<void> setProxy(ProxyConfig? config) async {
    if (services.calls.isBusy) throw StateError('End the call first');
    await ProxyController.instance.save(config);
    services.api.invalidateTransportRequests();
    _conversations?.stop();
    if (_stage == AppStage.ready && _sessionToken != null) {
      _conversations?.start(token: _sessionToken);
    }
    notifyListeners();
  }

  @override
  void dispose() {
    deepLinks.dispose();
    locale.dispose();
    accent.dispose();
    _security?.dispose();
    _license?.dispose();
    _channels?.dispose();
    _conversations?.dispose();
    _services?.dispose();
    super.dispose();
  }
}

/// Makes [AppState] available to the widget tree without a state-management
/// package: `PrivioScope.of(context)` rebuilds dependents on change.
class PrivioScope extends InheritedNotifier<AppState> {
  const PrivioScope({required AppState super.notifier, required super.child, super.key});

  static AppState of(BuildContext context) {
    final scope = context.dependOnInheritedWidgetOfExactType<PrivioScope>();
    assert(scope?.notifier != null, 'PrivioScope is missing from the tree');
    return scope!.notifier!;
  }

  /// The state, or null when there is none above this widget.
  ///
  /// For widgets that are *better* with the app around them and still correct
  /// without it — a message bubble that can draw a custom emoji when there is
  /// somewhere to fetch it from, and the plain character when there is not. A
  /// widget that asserts its way out of rendering is a widget that cannot be
  /// put in a preview, a test, or a screen that has not signed in yet.
  static AppState? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<PrivioScope>()?.notifier;
}
