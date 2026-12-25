import 'dart:async';
import '../network/proxy_controller.dart';

import '../calls/call.dart';
import '../calls/call_peer.dart';
import '../calls/ice_servers.dart';
import '../calls/webrtc_call_peer.dart';
import '../crypto/crypto_storage.dart';
import '../crypto/privio_crypto.dart';
import '../contacts/address_book.dart';
import '../location/device_location.dart';
import '../crypto/safety_number.dart';
import '../data/archive.dart';
import '../data/message_store.dart';
import '../data/security_log.dart';
import '../media/attachment.dart';
import '../media/voice_player.dart';
import '../media/photo_source.dart';
import '../media/voice_recorder.dart';
import '../services/backup_service.dart';
import '../services/call_service.dart';
import '../services/channel_service.dart';
import '../services/group_call_service.dart';
import '../services/messaging_service.dart';
import '../services/sealed_sender_service.dart';
import 'api_client.dart';
import 'secure_store.dart';

/// Everything the app needs that is not a widget, assembled once.
///
/// Deliberately a plain object rather than a service-locator package: it is
/// created at startup, handed down through the widget tree, and swapped whole
/// in tests.
class PrivioServices {
  PrivioServices({
    required this.api,
    required this.crypto,
    required this.messaging,
    required this.channels,
    CallService? calls,
    CallPeerFactory? callPeers,
    GroupCallMedia Function()? groupCallMedia,
    required this.recorder,
    required this.player,
    PhotoSource? photos,
    AddressBook? addressBook,
    DeviceLocation? deviceLocation,
    required this.backup,
    required this.store,
    required this.secureStore,
    MessageArchive? archive,
    SecurityLog? securityLog,
  })  : photos = photos ?? const NoPhotoSource(),
        addressBook = addressBook ?? const NoAddressBook(),
        deviceLocation = deviceLocation ?? const NoDeviceLocation(),
        securityLog = securityLog ?? const NoSecurityLog(),
        archive = archive ?? const NoArchive() {
    // Assembled here rather than in the initialiser list because it is built
    // out of three of the fields above. A caller may still pass its own, which
    // is how a test drives a call without a microphone in the room.
    ice = IceServerCache(api: api);
    // Inert until started at sign-in; until then every send goes unsealed.
    sealedSender = SealedSenderService(api: api, crypto: crypto, store: secureStore);
    messaging.sealedSender = sealedSender;
    this.calls = calls ??
        CallService(
          messaging: messaging,
          // Both kinds of media can be handed in, so a test drives this very
          // wiring rather than one of its own.
          peers: callPeers ?? (iceServers) => WebRtcCallPeer(iceServers: iceServers),
          ice: ice,
          lookUp: (accountId) async {
            final known = store.conversationWith(accountId)?.user;
            return known == null
                ? null
                : CallParty(
                    accountId: accountId,
                    username: known.username,
                    displayName: known.displayName,
                  );
          },
          // What the user has made of that account's safety number. Read from
          // the same place the chat header reads it, so a call and a chat never
          // disagree about whether a key has been checked.
          verificationOf: _verificationOf,
          store: secureStore,
        );
    final ordinary = this.calls;
    final inGroups = groupCalls = GroupCallService(
      send: (username, signal) =>
          messaging.sendPayload(username, MessagePayload.callSignal(signal)),
      tellOwnDevices: (groupId, signal) => messaging.tellOwnDevices(
        conversationId: groupId,
        isGroup: true,
        payload: MessagePayload.callSignal(signal),
      ),
      media: groupCallMedia ?? WebRtcGroupMedia.new,
      iceServers: () => ice.current.servers,
      membersOf: (groupId) async => [
        for (final member in await messaging.groupMembers(groupId))
          CallParty(
            accountId: member.accountId,
            username: member.username,
            displayName: member.displayName,
          ),
      ],
      self: secureStore.readAccountId,
      nameOf: (groupId) => store.conversationWith(groupId)?.group?.name,
      verificationOf: _verificationOf,
      // The one switch for "only people I have checked", for both kinds.
      requireVerified: () => ordinary.requireVerified,
      busyElsewhere: () => ordinary.current?.isLive ?? false,
      record: ordinary.record,
    );
    ordinary.busyElsewhere = () => inGroups.isLive;
  }

  Future<VerificationState> _verificationOf(String accountId) async {
    final me = await secureStore.readAccountId();
    if (me == null) return VerificationState.unverified;
    final numbers = await crypto.safetyNumbers(localAccountId: me, remoteAccountId: accountId);
    return numbers.state;
  }

  /// Ends whatever call is up and takes the list of calls with it. For an
  /// account that is leaving this device.
  Future<void> forgetCalls({required bool tell}) async {
    await groupCalls.forget(tell: tell);
    await calls.forget(tell: tell);
  }

  /// Where the API lives. Overridden at build time:
  /// `flutter run --dart-define=PRIVIO_API_URL=https://api.privio.app`
  static const String apiBaseUrl = String.fromEnvironment(
    'PRIVIO_API_URL',
    defaultValue: 'http://localhost:8080',
  );

  static Future<PrivioServices> create({
    String? baseUrl,
    CryptoStorage? cryptoStorage,
    SecureStore? secureStore,
  }) async {
    // One instance, shared: it holds the archive key the passcode opened, and
    // two of them would mean one half of the app locked out of the other.
    await ProxyController.instance.load();
    final secure = secureStore ?? KeystoreSecureStore();
    final api = PrivioApiClient(baseUrl: Uri.parse(baseUrl ?? apiBaseUrl));
    final crypto = await PrivioCrypto.open(cryptoStorage ?? const KeystoreCryptoStorage());
    final messaging = MessagingService(api: api, crypto: crypto);
    final store = InMemoryMessageStore();
    return PrivioServices(
      api: api,
      crypto: crypto,
      messaging: messaging,
      channels: ChannelService(api: api, crypto: crypto, messaging: messaging),
      recorder: PluginVoiceRecorder(),
      player: JustAudioVoicePlayer(),
      photos: ImagePickerPhotoSource(),
      addressBook: const ChannelAddressBook(),
      deviceLocation: const ChannelDeviceLocation(),
      backup: BackupService(api: api, store: secure, messages: store),
      store: store,
      secureStore: secure,
      securityLog: EncryptedSecurityLog(
        storage: const KeystoreSecurityLogStorage(),
        keyStore: secure,
      ),
      archive: EncryptedMessageArchive(
        storage: const KeystoreArchiveStorage(),
        keyStore: secure,
      ),
    );
  }

  final PrivioApiClient api;
  final PrivioCrypto crypto;
  final MessagingService messaging;
  final ChannelService channels;

  /// Calls. The media is libwebrtc's; the signalling that sets it up travels
  /// as ordinary sealed payloads, so the addresses inside it are not the
  /// server's to read.
  late final CallService calls;

  /// Calls in small groups, by voice and without a server in the middle.
  late final GroupCallService groupCalls;

  /// Sealed sender: the trust root, the certificate and the access key. See
  /// docs/sealed-sender.md.
  late final SealedSenderService sealedSender;

  /// Where this deployment's STUN and TURN servers are, held between calls.
  ///
  /// Filled when the app is up rather than when a call starts: asking at the
  /// moment of a call would tell the server that one is about to happen, and
  /// the signalling is sealed precisely so it cannot know that.
  late final IceServerCache ice;

  /// Recording and playback sit behind interfaces for the same reason the
  /// keystore does: the whole voice-message path is testable without hardware,
  /// and the one part that genuinely needs a microphone stays in one file.
  final VoiceRecorder recorder;
  final VoicePlayer player;

  /// The camera and the system photo picker, behind an interface for the same
  /// reason the microphone is: a refusal, a cancel and a device with no camera
  /// all have to be reachable in a test, and none of them can be produced on a
  /// build machine. Defaults to the one that answers "no camera here", so a
  /// test that does not care never touches a plugin.
  final PhotoSource photos;

  /// The device's address book, behind an interface, and **defaulting to the
  /// one that reads nothing**.
  ///
  /// The default matters more here than it does for the camera: a test that
  /// never mentions contacts must not be able to touch an address book by
  /// accident, and neither must any screen that was not written to. The only
  /// thing that ever calls this is the contact-matching button, after the
  /// account's own consent is already on.
  final AddressBook addressBook;

  /// Where the phone is, asked only when somebody shares a place. Defaults to
  /// the one that knows nothing, for the same reason as [addressBook]: nothing
  /// that was not written to share a place can ask by accident.
  final DeviceLocation deviceLocation;

  /// The local, sealed security activity log. Defaults to the one that keeps
  /// nothing, so a test that does not care about it never writes a keystore
  /// entry — and a build with no storage degrades to an empty list rather than
  /// to a crash on a security screen.
  final SecurityLog securityLog;

  /// Backups: sealed here, opaque everywhere else.
  final BackupService backup;
  final MessageStore store;
  final SecureStore secureStore;

  /// Where the decrypted history is kept between launches, sealed at rest.
  final MessageArchive archive;

  void dispose() {
    groupCalls.dispose();
    calls.dispose();
    unawaited(recorder.dispose());
    unawaited(player.dispose());
    api.close();
  }
}
