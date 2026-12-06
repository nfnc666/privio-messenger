import 'dart:convert';

import 'package:cryptography/cryptography.dart' as dc;
import 'package:flutter/foundation.dart';
import 'package:libsignal/libsignal.dart' as rs;
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';

import 'crypto_storage.dart';
import 'padding.dart';
import 'privio_signal_store.dart';
import 'safety_number.dart';

/// One sealed copy of a message, addressed to a single recipient device.
class SealedCopy {
  const SealedCopy({
    required this.deviceId,
    required this.registrationId,
    required this.type,
    required this.content,
  });

  /// The server's routing id for the device (a UUID).
  final String deviceId;
  final int registrationId;

  /// `prekey` opens a new session; `ciphertext` continues an existing one.
  final String type;

  /// Base64 ciphertext, exactly as it goes on the wire.
  final String content;

  Map<String, dynamic> toJson() => {
        'deviceId': deviceId,
        'registrationId': registrationId,
        'type': type,
        'content': content,
      };
}

/// What a sealed envelope turned out to be: who the certificate inside says
/// sent it, and the message.
class SealedOpened {
  const SealedOpened({
    required this.senderAccountId,
    required this.senderDeviceIndex,
    required this.opened,
  });

  final String senderAccountId;
  final int senderDeviceIndex;
  final OpenedEnvelope opened;
}

/// A sealed envelope whose certificate and inner message do not belong
/// together. Never opened.
class SealedSenderMismatch implements Exception {
  const SealedSenderMismatch(this.reason);

  final String reason;

  @override
  String toString() => 'Sealed sender refused: $reason';
}

/// A recipient device, as the server describes it.
class DeviceBundle {
  const DeviceBundle({
    required this.deviceId,
    required this.deviceIndex,
    required this.registrationId,
    required this.identityKey,
    required this.signedPreKeyId,
    required this.signedPreKey,
    required this.signedPreKeySignature,
    this.preKeyId,
    this.preKey,
  });

  factory DeviceBundle.fromJson(Map<String, dynamic> json) {
    final signed = json['signedPreKey'] as Map<String, dynamic>;
    final oneTime = json['oneTimePreKey'] as Map<String, dynamic>?;
    return DeviceBundle(
      deviceId: json['deviceId'] as String,
      deviceIndex: json['deviceIndex'] as int,
      registrationId: json['registrationId'] as int,
      identityKey: base64Decode(json['identityKey'] as String),
      signedPreKeyId: signed['keyId'] as int,
      signedPreKey: base64Decode(signed['publicKey'] as String),
      signedPreKeySignature: base64Decode(signed['signature'] as String),
      preKeyId: oneTime?['keyId'] as int?,
      preKey: oneTime == null ? null : base64Decode(oneTime['publicKey'] as String),
    );
  }

  final String deviceId;
  final int deviceIndex;
  final int registrationId;
  final Uint8List identityKey;
  final int signedPreKeyId;
  final Uint8List signedPreKey;
  final Uint8List signedPreKeySignature;
  final int? preKeyId;
  final Uint8List? preKey;

  PreKeyBundle toPreKeyBundle() => PreKeyBundle(
        registrationId,
        deviceIndex,
        preKeyId,
        preKey == null ? null : Curve.decodePoint(preKey!, 0),
        signedPreKeyId,
        Curve.decodePoint(signedPreKey, 0),
        signedPreKeySignature,
        IdentityKey.fromBytes(identityKey, 0),
      );
}

/// Raised when a peer's identity key has changed since it was first pinned.
///
/// This is what a server swapping in its own key looks like from the client, so
/// it is never handled silently — the user has to accept the new safety number.
class IdentityChangedException implements Exception {
  const IdentityChangedException(this.accountId, this.deviceIndex);

  final String accountId;
  final int deviceIndex;

  @override
  String toString() => 'Identity key changed for $accountId.$deviceIndex';
}

/// The client's end-to-end encryption layer.
///
/// Wraps the Signal Protocol — X3DH to agree a key, the Double Ratchet to move
/// it forward — so the rest of the app only ever handles sealed bytes. Nothing
/// here implements a cryptographic primitive; it composes an implementation of
/// the protocol.
///
/// Note on the implementation: `libsignal_protocol_dart` is a pure-Dart port of
/// libsignal, not the official audited Rust build. That is a real difference and
/// it is recorded in docs/security-model.md — the pre-launch target is the
/// official library behind this same interface, which is why every call site
/// goes through this class rather than touching the port directly.
class PrivioCrypto {
  PrivioCrypto(this._store);

  /// Not final: a wipe replaces it, because the identity it holds is loaded
  /// once and would otherwise outlive the storage it came from.
  PrivioSignalStore _store;

  /// How many one-time prekeys a device publishes, and when it tops up. Signal
  /// uses the same shape: a pool large enough that it never empties between
  /// refreshes, because an empty pool costs forward secrecy on new sessions.
  static const int preKeyBatchSize = 100;
  static const int preKeyLowWaterMark = 20;

  /// Opens this device's existing identity, creating one on first run.
  static Future<PrivioCrypto> open(CryptoStorage storage) async {
    final existing = await PrivioSignalStore.open(storage);
    return PrivioCrypto(existing ?? await PrivioSignalStore.create(storage));
  }

  PrivioSignalStore get store => _store;

  /// Generates this device's published key material and returns the payload the
  /// registration and login endpoints expect. Only public halves are returned;
  /// the private halves stay in the keystore.
  Future<Map<String, dynamic>> buildRegistration({
    required String name,
    required String platform,
    int preKeyCount = preKeyBatchSize,
  }) async {
    final identity = await _store.getIdentityKeyPair();
    final signedPreKey = generateSignedPreKey(identity, 1);
    await _store.storeSignedPreKey(signedPreKey.id, signedPreKey);

    final preKeys = await _generatePreKeys(preKeyCount);

    return {
      'name': name,
      'platform': platform,
      'registrationId': await _store.getLocalRegistrationId(),
      'identityKey': base64Encode(identity.getPublicKey().serialize()),
      'signedPreKey': {
        'keyId': signedPreKey.id,
        'publicKey': base64Encode(signedPreKey.getKeyPair().publicKey.serialize()),
        'signature': base64Encode(signedPreKey.signature),
      },
      'oneTimePreKeys': [
        for (final preKey in preKeys)
          {
            'keyId': preKey.id,
            'publicKey': base64Encode(preKey.getKeyPair().publicKey.serialize()),
          },
      ],
    };
  }

  /// Fresh one-time prekeys to publish when the server's pool runs low.
  Future<List<Map<String, dynamic>>> buildPreKeyTopUp({
    int count = preKeyBatchSize,
  }) async {
    final preKeys = await _generatePreKeys(count);
    return [
      for (final preKey in preKeys)
        {
          'keyId': preKey.id,
          'publicKey': base64Encode(preKey.getKeyPair().publicKey.serialize()),
        },
    ];
  }

  Future<List<PreKeyRecord>> _generatePreKeys(int count) async {
    // Ids continue from the highest already issued, so a top-up can never
    // collide with a prekey still sitting on the server.
    final start = await _store.highestPreKeyId() + 1;
    final preKeys = generatePreKeys(start, count);
    for (final preKey in preKeys) {
      await _store.storePreKey(preKey.id, preKey);
    }
    return preKeys;
  }

  /// How long a signed prekey is the one on offer before a new one replaces it.
  ///
  /// The signed prekey is what a stranger seals their first message to when the
  /// one-time pool is empty, and it is the same key for everyone until it is
  /// replaced. Two days is the window a stolen one buys an attacker.
  static const Duration signedPreKeyLifetime = Duration(hours: 48);

  /// How long a replaced one is kept.
  ///
  /// Deleting it the moment it is replaced would drop every message already
  /// sealed against it and not yet collected — someone who fetched a bundle,
  /// went into a tunnel, and sent it an hour later.
  static const Duration signedPreKeyGrace = Duration(days: 30);

  /// When the newest signed prekey was generated, or null if there is none.
  Future<DateTime?> newestSignedPreKeyAt() async {
    final records = await _store.loadSignedPreKeys();
    if (records.isEmpty) return null;
    final newest = records
        .map((record) => record.timestamp.toInt())
        .reduce((a, b) => a > b ? a : b);
    return DateTime.fromMillisecondsSinceEpoch(newest);
  }

  /// Whether the signed prekey has been on offer for longer than it should be.
  Future<bool> signedPreKeyIsDue(DateTime now) async {
    final newest = await newestSignedPreKeyAt();
    // No signed prekey at all is overdue by definition, not up to date.
    if (newest == null) return true;
    return now.difference(newest) >= signedPreKeyLifetime;
  }

  /// Deletes signed prekeys past the grace period, never the newest one.
  ///
  /// Returns how many went, so a caller can say nothing happened rather than
  /// claiming it did.
  Future<int> pruneSignedPreKeys(DateTime now) async {
    final records = await _store.loadSignedPreKeys();
    if (records.length < 2) return 0;
    final newestId = records
        .reduce((a, b) => a.timestamp.toInt() >= b.timestamp.toInt() ? a : b)
        .id;

    var removed = 0;
    for (final record in records) {
      if (record.id == newestId) continue;
      final at = DateTime.fromMillisecondsSinceEpoch(record.timestamp.toInt());
      if (now.difference(at) < signedPreKeyGrace) continue;
      await _store.removeSignedPreKey(record.id);
      removed++;
    }
    return removed;
  }

  /// Rotates the signed prekey. Clients do this on a schedule so a compromised
  /// signed prekey only exposes a bounded window.
  Future<Map<String, dynamic>> rotateSignedPreKey() async {
    final identity = await _store.getIdentityKeyPair();
    final existing = await _store.loadSignedPreKeys();
    final nextId = existing.fold<int>(0, (max, r) => r.id > max ? r.id : max) + 1;
    final signedPreKey = generateSignedPreKey(identity, nextId);
    await _store.storeSignedPreKey(signedPreKey.id, signedPreKey);
    return {
      'keyId': signedPreKey.id,
      'publicKey': base64Encode(signedPreKey.getKeyPair().publicKey.serialize()),
      'signature': base64Encode(signedPreKey.signature),
    };
  }

  /// Destroys this device's identity and every session with it.
  ///
  /// After this the device is a stranger to everyone it had spoken to, and
  /// nothing that was sealed to the old identity will ever open again. Used by
  /// the duress wipe and by deleting an account.
  ///
  /// A fresh identity is created immediately rather than on the next start.
  /// Clearing the storage alone leaves the old identity loaded in memory, and
  /// an account registered before the next restart would publish a key whose
  /// private half is no longer stored anywhere — an account that works until
  /// the app is closed and can never open a message again after that.
  Future<void> wipe() async {
    final storage = _store.storage;
    await storage.wipe();
    _store = await PrivioSignalStore.create(storage);
  }

  SignalProtocolAddress _address(String accountId, int deviceIndex) =>
      SignalProtocolAddress(accountId, deviceIndex);

  /// Whether a session already exists with that device.
  ///
  /// Checked before fetching a prekey bundle, because fetching one consumes a
  /// one-time prekey from the other side's pool.
  Future<bool> hasSessionWith(String accountId, int deviceIndex) =>
      _store.containsSession(_address(accountId, deviceIndex));

  /// Throws away the session with one device, so the next message sent to it
  /// starts a new one from a fresh prekey bundle.
  ///
  /// The repair for a ratchet that has gone out of step — a peer restored from
  /// a backup, reinstalled, or two devices that once shared a session. Nothing
  /// already sent under the old session can be recovered by this; what it buys
  /// is that the *next* message works, instead of every message from that
  /// device failing forever.
  Future<void> resetSession(String accountId, int deviceIndex) =>
      _oneAtATime(() => _store.deleteSession(_address(accountId, deviceIndex)));

  /// The end of the line of session operations, which run one at a time.
  Future<void> _ratchet = Future<void>.value();

  /// Runs [work] after every session operation already started, never beside
  /// one.
  ///
  /// A session is read, advanced and written back, with awaits in between.
  /// Two of those at once — a typing notice and the message after it, or a
  /// send while a read receipt is being opened — both read the same state,
  /// and the second write throws away the first: two messages go out under
  /// the same key, or a step of the ratchet is lost, and the other side says
  /// a message "could not be read". Seen between two accounts in a browser.
  /// Opening, sealing, starting and resetting a session all take their turn.
  Future<T> _oneAtATime<T>(Future<T> Function() work) {
    final result = _ratchet.then((_) => work());
    _ratchet = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  /// Opens a session from a server-issued prekey bundle. Safe to call when a
  /// session already exists — it is a no-op then.
  Future<void> ensureSession(String accountId, DeviceBundle bundle) =>
      _oneAtATime(() => _ensureSession(accountId, bundle));

  Future<void> _ensureSession(String accountId, DeviceBundle bundle) async {
    final address = _address(accountId, bundle.deviceIndex);
    if (await _store.containsSession(address)) return;
    final builder = SessionBuilder.fromSignalStore(_store, address);
    try {
      await builder.processPreKeyBundle(bundle.toPreKeyBundle());
    } on UntrustedIdentityException {
      throw IdentityChangedException(accountId, bundle.deviceIndex);
    }
  }

  /// Seals [plaintext] for one device. The session must already exist.
  Future<SealedCopy> seal({
    required String accountId,
    required String deviceId,
    required int deviceIndex,
    required int registrationId,
    required String plaintext,
  }) =>
      _oneAtATime(
        () => _seal(
          accountId: accountId,
          deviceId: deviceId,
          deviceIndex: deviceIndex,
          registrationId: registrationId,
          plaintext: plaintext,
        ),
      );

  Future<SealedCopy> _seal({
    required String accountId,
    required String deviceId,
    required int deviceIndex,
    required int registrationId,
    required String plaintext,
  }) async {
    final address = _address(accountId, deviceIndex);
    final cipher = SessionCipher.fromStore(_store, address);
    final CiphertextMessage message;
    try {
      // Padded before sealing, so the ciphertext length says nothing about how
      // much was written.
      message = await cipher.encrypt(MessagePadding.pad(utf8.encode(plaintext)));
    } on UntrustedIdentityException {
      throw IdentityChangedException(accountId, deviceIndex);
    }
    return SealedCopy(
      deviceId: deviceId,
      registrationId: registrationId,
      type: message.getType() == CiphertextMessage.prekeyType ? 'prekey' : 'ciphertext',
      content: base64Encode(message.serialize()),
    );
  }

  /// Seals one copy per recipient device, opening sessions as needed.
  Future<List<SealedCopy>> sealForDevices({
    required String accountId,
    required List<DeviceBundle> devices,
    required String plaintext,
  }) async {
    final sealed = <SealedCopy>[];
    for (final device in devices) {
      await ensureSession(accountId, device);
      sealed.add(
        await seal(
          accountId: accountId,
          deviceId: device.deviceId,
          deviceIndex: device.deviceIndex,
          registrationId: device.registrationId,
          plaintext: plaintext,
        ),
      );
    }
    return sealed;
  }

  // --- Sealed sender --------------------------------------------------------

  /// Seals one copy per recipient device and wraps each in sealed sender's
  /// outer layer, so the envelope does not say who sent it.
  ///
  /// The inner message is exactly what [sealForDevices] makes, from the same
  /// sessions. The outer layer is libsignal's: it is encrypted to the
  /// recipient device's identity key and carries [senderCertificate], which
  /// only that device can read. See docs/sealed-sender.md.
  Future<List<SealedCopy>> sealSealedForDevices({
    required String accountId,
    required List<DeviceBundle> devices,
    required String plaintext,
    required Uint8List senderCertificate,
  }) async {
    final sealed = <SealedCopy>[];
    for (final device in devices) {
      await ensureSession(accountId, device);
      sealed.add(
        await sealSealedCopy(
          accountId: accountId,
          deviceId: device.deviceId,
          deviceIndex: device.deviceIndex,
          registrationId: device.registrationId,
          plaintext: plaintext,
          senderCertificate: senderCertificate,
        ),
      );
    }
    return sealed;
  }

  /// One sealed copy for one device this device already has a session with.
  ///
  /// What [sealSealedForDevices] does per device, without opening a session:
  /// a group send opens the sessions it lacks first, for every member at once.
  Future<SealedCopy> sealSealedCopy({
    required String accountId,
    required String deviceId,
    required int deviceIndex,
    required int registrationId,
    required String plaintext,
    required Uint8List senderCertificate,
  }) async {
    final inner = await seal(
      accountId: accountId,
      deviceId: deviceId,
      deviceIndex: deviceIndex,
      registrationId: registrationId,
      plaintext: plaintext,
    );
    final usmc = rs.UnidentifiedSenderMessageContent(
      messageType: inner.type == 'prekey' ? CiphertextMessage.prekeyType : CiphertextMessage.whisperType,
      senderCertificate: senderCertificate,
      contents: base64Decode(inner.content),
      contentHint: 0,
    );
    final outer = await rs.sealedSenderEncryptFromUsmcWithCallbacks(
      recipientName: accountId,
      recipientDeviceId: deviceIndex,
      usmc: usmc.serialize(),
      getIdentityKeyPair: () async => (await _store.getIdentityKeyPair()).serialize(),
      getLocalRegistrationId: _store.getLocalRegistrationId,
      getIdentity: _identityBytes,
    );
    return SealedCopy(
      deviceId: deviceId,
      registrationId: registrationId,
      type: 'sealed',
      content: base64Encode(outer),
    );
  }

  // --- The sending device's own copy of a sealed group message --------------
  //
  // A sealed group send has to reach every device of every member, this one
  // included: a send that left one device out would name its sender by the
  // gap. This device cannot seal a message to itself, so it gets bytes that
  // look like any other copy and that only it recognises: a random nonce, an
  // HMAC-SHA256 tag over it under a key only this device can derive, and
  // random padding to the length of a real copy. Nothing is kept between the
  // send and the drain, so a restart in between changes nothing.

  static const int _decoyNonceLength = 16;
  static const int _decoyTagLength = 16;

  Future<dc.SecretKey> _decoyKey() async {
    final identity = await _store.getIdentityKeyPair();
    return dc.Hkdf(hmac: dc.Hmac.sha256(), outputLength: 32).deriveKey(
      secretKey: dc.SecretKey(identity.getPrivateKey().serialize()),
      nonce: const <int>[],
      info: utf8.encode('Privio sealed group self copy'),
    );
  }

  Future<List<int>> _decoyTag(List<int> nonce) async {
    final mac = await dc.Hmac.sha256().calculateMac(nonce, secretKey: await _decoyKey());
    return mac.bytes.sublist(0, _decoyTagLength);
  }

  /// This device's registration id, which its own copy carries like any other.
  Future<int> localRegistrationId() => _store.getLocalRegistrationId();

  /// This device's own copy of a sealed group message, [length] bytes long.
  Future<Uint8List> ownGroupCopy(int length) async {
    final size = length < _decoyNonceLength + _decoyTagLength
        ? _decoyNonceLength + _decoyTagLength
        : length;
    final random = generateRandomBytes(size);
    final nonce = random.sublist(0, _decoyNonceLength);
    final tag = await _decoyTag(nonce);
    return Uint8List.fromList([...nonce, ...tag, ...random.sublist(nonce.length + tag.length)]);
  }

  /// Whether [bytes] are a copy [ownGroupCopy] made on this device.
  Future<bool> isOwnGroupCopy(List<int> bytes) async {
    if (bytes.length < _decoyNonceLength + _decoyTagLength) return false;
    final tag = await _decoyTag(bytes.sublist(0, _decoyNonceLength));
    final presented = bytes.sublist(_decoyNonceLength, _decoyNonceLength + _decoyTagLength);
    var difference = 0;
    for (var i = 0; i < _decoyTagLength; i++) {
      difference |= tag[i] ^ presented[i];
    }
    return difference == 0;
  }

  /// Opens a sealed envelope: who sent it comes out of the certificate inside,
  /// and then the message opens like any other.
  ///
  /// The library checks the certificate against [trustRoot] and its expiry at
  /// [sentAt], and refuses this device's own message reflected back. It is
  /// **not** asked to compare the sender's key with the one stored here: it
  /// would refuse a changed key outright, and the message would be lost
  /// without even saying whose it was. A changed key is Privio's to handle
  /// as it handles one on any message — accepted, and put in front of the
  /// user — which [_openEnvelope] does.
  ///
  /// What is checked here instead is that the certificate and the message
  /// inside it name the same key. Without it a certificate for one person
  /// could carry a message from somebody else's session.
  Future<SealedOpened> openSealed({
    required String content,
    required Uint8List trustRoot,
    required DateTime sentAt,
    required String localAccountId,
    required int localDeviceIndex,
  }) =>
      _oneAtATime(() async {
        final unsealed = await rs.sealedSenderDecryptToUsmcWithCallbacks(
          ciphertext: base64Decode(content),
          trustRoot: trustRoot,
          timestamp: BigInt.from(sentAt.millisecondsSinceEpoch),
          localName: localAccountId,
          localDeviceId: localDeviceIndex,
          getIdentityKeyPair: () async => (await _store.getIdentityKeyPair()).serialize(),
          getLocalRegistrationId: _store.getLocalRegistrationId,
          getIdentity: (_, _) => null,
        );
        final usmc = rs.UnidentifiedSenderMessageContent.deserialize(data: unsealed);
        final certificate = usmc.senderCertificate();
        final sender = rs.senderCertificateGetSenderName(certificate: certificate);
        final device = rs.senderCertificateGetSenderDeviceId(certificate: certificate);
        final certified = rs.senderCertificateGetKey(certificate: certificate);
        final contents = usmc.contents();

        // Before anything is decrypted, so a mismatch changes no session.
        final List<int>? innerKey;
        final String type;
        switch (usmc.messageType()) {
          case CiphertextMessage.prekeyType:
            type = 'prekey';
            innerKey = PreKeySignalMessage(contents).getIdentityKey().serialize();
          case CiphertextMessage.whisperType:
            type = 'ciphertext';
            innerKey = (await _store.getIdentity(_address(sender, device)))?.serialize();
          default:
            throw const SealedSenderMismatch('not a one-to-one message');
        }
        if (innerKey == null || !listEquals(innerKey, certified)) {
          throw const SealedSenderMismatch('the certificate names a different key');
        }

        final opened = await _openEnvelope(
          senderAccountId: sender,
          senderDeviceIndex: device,
          type: type,
          content: base64Encode(contents),
        );
        return SealedOpened(senderAccountId: sender, senderDeviceIndex: device, opened: opened);
      });

  /// The identity stored for one device, for the library's callbacks, which
  /// must never throw: the Rust side treats a Dart exception as a panic.
  Future<Uint8List?> _identityBytes(String accountId, int deviceIndex) async {
    try {
      return (await _store.getIdentity(_address(accountId, deviceIndex)))?.serialize();
    } on Object {
      return null;
    }
  }

  /// Decrypts one envelope from the queue.
  ///
  /// A `prekey` envelope also establishes the session and consumes the one-time
  /// prekey it used, which is why the store deletes it rather than keeping it.
  ///
  /// Returns the key that *opened* it as well as the text, because those are
  /// two different facts and only one of them comes from this device. The
  /// account the envelope claims to be from is a label the server wrote; the
  /// identity key is what the session actually authenticated. Anything that
  /// has to be sure who it is talking to — a call — needs the second one.
  Future<OpenedEnvelope> openEnvelope({
    required String senderAccountId,
    required int senderDeviceIndex,
    required String type,
    required String content,
  }) =>
      _oneAtATime(
        () => _openEnvelope(
          senderAccountId: senderAccountId,
          senderDeviceIndex: senderDeviceIndex,
          type: type,
          content: content,
        ),
      );

  Future<OpenedEnvelope> _openEnvelope({
    required String senderAccountId,
    required int senderDeviceIndex,
    required String type,
    required String content,
  }) async {
    final address = _address(senderAccountId, senderDeviceIndex);
    final before = await _store.getIdentity(address);
    final replacementsBefore = _store.replacedIdentities.length;
    final cipher = SessionCipher.fromStore(_store, address);
    final bytes = Uint8List.fromList(base64Decode(content));

    final plaintext = switch (type) {
      'prekey' => await cipher.decrypt(PreKeySignalMessage(bytes)),
      'ciphertext' => await cipher.decryptFromSignal(SignalMessage.fromSerialized(bytes)),
      _ => throw ArgumentError.value(type, 'type', 'Not a decryptable envelope'),
    };

    // Read after decryption: a prekey envelope pins the sender's key on the way
    // through, so before it there may have been nothing to read.
    final after = await _store.getIdentity(address);
    final replaced = _store.replacedIdentities
        .skip(replacementsBefore)
        .any((candidate) => candidate == address);

    return OpenedEnvelope(
      body: utf8.decode(MessagePadding.unpad(plaintext)),
      identityKey: after == null ? null : base64Encode(after.serialize()),
      trust: switch (true) {
        _ when replaced => PeerTrust.replaced,
        _ when before == null => PeerTrust.firstContact,
        _ => PeerTrust.pinned,
      },
    );
  }

  /// True when the published pool has run down far enough to warrant a top-up.
  bool needsPreKeyTopUp(int remainingOnServer) => remainingOnServer <= preKeyLowWaterMark;

  /// The key this account's profile picture is sealed with.
  ///
  /// Long-lived and shared with contacts inside end-to-end encrypted messages —
  /// never with the server, which therefore holds an avatar it cannot open.
  /// Generated once, on first use.
  Future<Uint8List> profileKey() async {
    final existing = await _store.readProfileKey();
    if (existing != null) return existing;
    final generated = generateRandomBytes();
    await _store.writeProfileKey(generated);
    return generated;
  }

  /// A new profile key, not yet in use. See [replaceProfileKey].
  Uint8List freshProfileKey() => generateRandomBytes();

  /// Puts [key] in place of the profile key. Everybody this account writes to
  /// gets it with the next message; until then their copy still opens the old
  /// picture, and no longer opens sealed sender's door.
  Future<void> replaceProfileKey(Uint8List key) => _store.writeProfileKey(key);

  /// This device's identity fingerprint, for the safety-number screen.
  Future<String> identityFingerprint() async {
    final identity = await _store.getIdentityKeyPair();
    return base64Encode(identity.getPublicKey().serialize());
  }

  // --- Safety numbers -------------------------------------------------------

  /// Accounts whose key changed under an incoming message, and the device it
  /// was, drained so each change is reported once.
  ///
  /// A send to a changed key is refused; a *receipt* from one is not, so this
  /// is what stands between "someone else's key is now pinned for your friend"
  /// and the user never hearing about it.
  List<({String accountId, int deviceIndex})> takeIdentityReplacements() {
    final taken = [
      for (final address in _store.replacedIdentities)
        (accountId: address.getName(), deviceIndex: address.getDeviceId()),
    ];
    _store.replacedIdentities.clear();
    return taken;
  }

  /// The numbers to compare with [remoteAccountId], one per device of theirs
  /// this device has pinned, and what the user has already made of them.
  ///
  /// Ordered by device index so the list on two screens reads the same way.
  Future<SafetyNumbers> safetyNumbers({
    required String localAccountId,
    required String remoteAccountId,
  }) async {
    final identity = await _store.getIdentityKeyPair();
    final pinned = await _store.pinnedIdentities(remoteAccountId);
    final indices = pinned.keys.toList()..sort();

    final numbers = [
      for (final index in indices)
        // One computation per device, and both forms come out of it: the digits
        // that are read aloud and the fingerprint a QR code carries. They
        // describe the same pair of keys by construction.
        if (SafetyNumberDigits.compute(
              localAccountId: localAccountId,
              localIdentity: identity.getPublicKey(),
              remoteAccountId: remoteAccountId,
              remoteIdentity: pinned[index]!,
            )
            case final print)
          SafetyNumber(
            deviceIndex: index,
            digits: print.displayableFingerprint.getDisplayText(),
            identityKey: base64Encode(pinned[index]!.serialize()),
            fingerprint: print.scannableFingerprint,
          ),
    ];

    final checked = await _store.readVerification(remoteAccountId);
    final state = switch (checked) {
      null => VerificationState.unverified,
      _ => mapEquals(checked, {
          for (final number in numbers) '${number.deviceIndex}': number.identityKey,
        })
          ? VerificationState.verified
          : VerificationState.changed,
    };
    return SafetyNumbers(numbers: numbers, state: state);
  }

  /// Accounts whose key changed and whose owner has not been shown the new
  /// number yet.
  Future<Set<String>> keyChangeAlerts() => _store.keyChangeAlerts();

  Future<void> raiseKeyChangeAlert(String accountId) =>
      _store.raiseKeyChangeAlert(accountId);

  /// Called when the user has been shown the number for that account, which is
  /// the only thing that answers the notice.
  Future<void> clearKeyChangeAlert(String accountId) =>
      _store.clearKeyChangeAlert(accountId);

  /// How many contacts are verified **and still match what was verified**.
  ///
  /// The second half is the whole value of the number. A count of "contacts I
  /// once ticked" would keep counting somebody whose key changed yesterday,
  /// which is precisely the case the tick is supposed to stop covering. The
  /// comparison is against the keys pinned now, so a changed key or a new
  /// device drops the contact out of the count without anything having to
  /// remember to clear a flag.
  Future<int> verifiedContactCount() async {
    final recorded = await _store.allVerifications();
    var count = 0;
    for (final entry in recorded.entries) {
      if (mapEquals(entry.value, await _pinnedSnapshot(entry.key))) count++;
    }
    return count;
  }

  /// What [safetyNumbers] would say about [remoteAccountId], without working
  /// out a single digit.
  ///
  /// For the lists, which want the answer for every row and redraw often. A
  /// safety number is 5200 hash rounds per device; the state is only whether
  /// what was verified is still what is pinned, and that is a comparison.
  Future<VerificationState> verificationState(String remoteAccountId) async {
    final checked = await _store.readVerification(remoteAccountId);
    if (checked == null) return VerificationState.unverified;
    return mapEquals(checked, await _pinnedSnapshot(remoteAccountId))
        ? VerificationState.verified
        : VerificationState.changed;
  }

  /// The keys pinned for an account now, in the shape a verification records.
  Future<Map<String, String>> _pinnedSnapshot(String accountId) async {
    final pinned = await _store.pinnedIdentities(accountId);
    return {
      for (final device in pinned.entries) '${device.key}': base64Encode(device.value.serialize()),
    };
  }

  /// Records that the user compared these numbers and they matched.
  Future<void> markVerified(String remoteAccountId, SafetyNumbers numbers) =>
      _store.writeVerification(remoteAccountId, numbers.snapshot);

  /// Forgets that anything was ever compared. Not the same as a key changing:
  /// this is the user saying they no longer stand behind the check.
  Future<void> clearVerified(String remoteAccountId) =>
      _store.clearVerification(remoteAccountId);

  /// Accepts a changed identity key: unpins it so the next send re-pins
  /// whatever is on the server now, and drops any verification, because what
  /// was verified is by definition no longer what is there.
  ///
  /// Only ever called from a screen the user is looking at. Doing it
  /// automatically would make [IdentityChangedException] a delay rather than a
  /// question, and the question is the entire point of pinning.
  Future<void> acceptIdentityChange(String accountId, int deviceIndex) async {
    await _store.forgetIdentity(_address(accountId, deviceIndex));
    await _store.clearVerification(accountId);
  }
}

/// How much this device already knew about the key that opened an envelope.
///
/// Trust on first use is the whole app's policy and this does not change it.
/// What it does is make the distinction *legible* to the code above, so a part
/// of the app that cannot afford first-use trust — a call, where the far end
/// is about to be handed a microphone — can decide for itself.
enum PeerTrust {
  /// The key was already pinned for this address and has not changed.
  pinned,

  /// Nothing was pinned for this address before. It is now.
  firstContact,

  /// A *different* key replaced the pinned one, under this very envelope.
  replaced,
}

/// One decrypted envelope, and who actually opened it.
class OpenedEnvelope {
  const OpenedEnvelope({
    required this.body,
    required this.identityKey,
    required this.trust,
  });

  final String body;

  /// The peer's identity key, base64, as pinned after this envelope. Null only
  /// if the store somehow held none after a successful decryption, which is a
  /// state nothing should trust.
  final String? identityKey;

  final PeerTrust trust;
}
