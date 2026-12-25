import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../core/api_client.dart';
import '../crypto/privio_crypto.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import '../data/message_store.dart';
import '../core/failure.dart';
import '../media/attachment.dart';
import '../media/avatar.dart';
import '../media/voice.dart';
import '../media/metadata_scrubber.dart';
import 'sealed_sender_service.dart';

/// A decrypted incoming message, with the routing facts that came with it.
class IncomingMessage {
  const IncomingMessage({
    required this.envelopeId,
    required this.senderAccountId,
    required this.payload,
    required this.receivedAt,
    this.groupId,
    this.senderDeviceIndex,
    this.senderIdentityKey,
    this.senderTrust = PeerTrust.pinned,
  });

  final int envelopeId;

  /// Who the server says sent it.
  ///
  /// Good enough to file a message under, and not good enough to hand a
  /// microphone to: see [senderIdentityKey].
  final String senderAccountId;

  /// Which of their devices, as the envelope named it.
  final int? senderDeviceIndex;

  /// The identity key that actually opened this envelope, base64.
  ///
  /// This one is not the server's word. Decryption succeeded against the
  /// session pinned to this key, so it is the only part of "who sent this"
  /// that a malicious relay cannot write.
  final String? senderIdentityKey;

  /// Whether that key was already known, brand new, or a replacement.
  final PeerTrust senderTrust;

  /// Text or an attachment pointer — the server cannot tell which.
  final MessagePayload payload;

  final DateTime receivedAt;
  final String? groupId;

  String get body => payload.body;
}

/// What a send of a file yields: the scrub report, and the pointer the sender
/// needs to render its own bubble without asking anyone.
typedef SentAttachment = ({
  ScrubReport report,
  String mediaId,
  String mediaKey,
  String? mediaToken,
  String mediaType,
  int byteSize,
  String? fileName,
});

/// An envelope that could not be decrypted.
///
/// Surfaced rather than swallowed: a message that will not open is a fact the
/// user needs, whether it means a lost session or a tampered envelope.
/// An envelope that arrived and could not be opened.
///
/// Carries where it came from as well as why: a message that cannot be read is
/// still a message somebody sent, and the conversation it belongs to is the one
/// place a hole in the transcript can honestly be shown. The device index is
/// what a session reset needs — the session that broke is with one device, not
/// with an account.
class UndecryptableMessage {
  const UndecryptableMessage(
    this.envelopeId,
    this.senderAccountId,
    this.reason, {
    this.senderDeviceIndex,
    this.groupId,
  });

  final int envelopeId;
  final String? senderAccountId;
  final int? senderDeviceIndex;
  final String? groupId;
  final Object reason;
}

class ReceiveResult {
  const ReceiveResult(
    this.messages,
    this.failures,
    this.more, {
    this.highestHandled = 0,
  });

  final List<IncomingMessage> messages;
  final List<UndecryptableMessage> failures;

  /// True when the queue held more than one batch.
  final bool more;

  /// The highest envelope id that was processed, acknowledged or not. Zero when
  /// nothing was.
  final int highestHandled;
}

/// Joins the transport to the crypto layer.
///
/// This is the only place that turns text into ciphertext and back, so nothing
/// above it ever holds a key and nothing below it ever sees plaintext.
/// A picture the app refused before it went anywhere.
///
/// Its own type rather than a bool, so a caller cannot forget that the reason
/// is a case a screen has to turn into a sentence.
class GroupAvatarRejected implements Exception {
  const GroupAvatarRejected(this.failure);

  final Failure failure;

  @override
  String toString() => 'GroupAvatarRejected($failure)';
}

class MessagingService {
  MessagingService({required PrivioApiClient api, required PrivioCrypto crypto})
      : _api = api,
        _crypto = crypto;

  final PrivioApiClient _api;
  final PrivioCrypto _crypto;

  /// Sealed sender, once the services are put together. Null, or not started,
  /// means every send goes the way it always has.
  SealedSenderService? sealedSender;

  /// The profile key somebody gave this account, by account id, which is what
  /// their access key is derived from. Set by the conversation layer, which
  /// is where profile keys are kept.
  List<int>? Function(String accountId)? profileKeyOf;

  /// Accounts this one has blocked, as the server last listed them.
  ///
  /// The server drops an ordinary message from a blocked account. It cannot
  /// drop a sealed one, because it does not know who sent it, so this device
  /// does: a sealed message whose certificate names somebody here is
  /// acknowledged and never shown.
  Set<String> _blocked = const {};
  Future<void>? _blockedLoaded;

  /// Reads the blocked list again. Called at start and after a block or an
  /// unblock.
  Future<void> refreshBlocked() => _blockedLoaded = _loadBlocked();

  @visibleForTesting
  bool dropsSealedFrom(String accountId) => _blocked.contains(accountId);

  Future<void> _loadBlocked() async {
    try {
      final body = await _api.blocks();
      _blocked = {
        // `id` is what the server calls it. Reading another name threw, the
        // throw was taken for being offline, and the list stayed empty:
        // everything a blocked account sealed was shown.
        for (final entry in body['blocked'] as List<dynamic>? ?? const [])
          (entry as Map<String, dynamic>)['id'] as String,
      };
    } on Object {
      // Keep the list held; the next refresh tries again.
    }
  }

  /// The highest envelope id this device has already decrypted.
  ///
  /// Envelopes reach the app twice by design: the socket pushes one, and the
  /// fallback poll fetches whatever is still unacknowledged, which includes
  /// the envelope currently being decrypted. The ratchet refuses the second
  /// copy — correctly, it cannot tell a redelivery from a replay — and the
  /// user would be told a message they can plainly read did not decrypt. So
  /// the redelivery is dropped here instead, before it reaches the ratchet.
  int _handledThrough = 0;

  /// Serialises the two delivery paths. Decryption moves the ratchet forward,
  /// so two batches must never be inside it at once, whichever channel they
  /// arrived on.
  Future<void> _decrypting = Future<void>.value();

  /// Seals [plaintext] for every device [username] has, and sends it.
  ///
  /// A `device_mismatch` means the recipient added or removed a device between
  /// the bundle fetch and the send. The fix is to fetch again and re-seal —
  /// once. A second mismatch is not a race, it is a bug or an attack, and it
  /// propagates rather than looping.
  Future<int> sendToUser(String username, String plaintext) =>
      sendPayload(username, MessagePayload.text(plaintext));

  /// Keeps an attachment past the ordinary retention, for a saved entry.
  ///
  /// The blob itself does not change: it is the same ciphertext the server
  /// already had no key for. What changes is only whether the sweep may take
  /// it — see migration 034.
  Future<void> retainMedia(String mediaId) => _api.retainMedia(mediaId);

  /// The other half, for when a saved entry is deleted.
  ///
  /// Deliberately not a delete: the same blob may still be the attachment of
  /// an ordinary message in a real conversation, and removing a saved copy
  /// must not reach into that chat.
  Future<void> releaseMedia(String mediaId) => _api.releaseMedia(mediaId);

  Future<int> sendPayload(String username, MessagePayload payload) async {
    final encoded = (await _withProfileKey(payload)).encode();
    // The payload's own client id doubles as the send's idempotency key: a
    // retry of the same message is the same message, however it got retried.
    final key = payload.clientId;
    ({int delivered, String accountId}) result;
    // The chat's timer, in the clear, bounding how long the server keeps a copy
    // it could not deliver. The deletion that matters is still the one each
    // device does from the number sealed inside `encoded`.
    //
    // Never for the payload that *announces* a timer. Its number is the new
    // setting, not its own lifetime, and using it as both would have a
    // thirty-second timer delete the very message saying the timer is now
    // thirty seconds — off a device that happened to be asleep for half a
    // minute, which then keeps writing into a chat it thinks is permanent.
    final bound = payload.isTimerChange ? null : payload.expiresInSeconds;
    // Writing to oneself — the Saved area. Everything about it is an ordinary
    // send except one thing: on an account with a single device there is
    // nobody to seal for, and the server answers `no_devices`.
    //
    // That is not a failure. A note to yourself on your only device has
    // arrived; it is on the device. Treating the 404 as an error would leave
    // every saved entry marked failed with a retry button that could never
    // succeed, which is why this is handled here rather than at each call
    // site: it makes text, photos, voice, files and stickers all work in
    // Saved through exactly the machinery they already use.
    final toSelf = _selfUsername != null && username == _selfUsername;
    try {
      result = await _sealAndSend(
        username, encoded, idempotencyKey: key, expiresInSeconds: bound,
      );
    } on ApiException catch (error) {
      if (error.code == 'no_devices' && toSelf) {
        return 0;
      }
      if (error.code != 'device_mismatch') rethrow;
      _knownDevices.remove(username);
      result = await _sealAndSend(
        username, encoded, idempotencyKey: key, expiresInSeconds: bound,
      );
    }

    // Control payloads are machinery, not conversation: a receipt or a typing
    // notice on the other device would be filed as a message that was never
    // written. Three are exceptions — a deletion or a correction has to reach
    // this account's own devices or the message differs between them, and a
    // timer change has to or this account's phone and laptop disagree about
    // when things vanish.
    //
    // Never for a message addressed to this account itself: the send above
    // already went to every other device of this account, and a sync copy
    // would be the same payload reaching the same devices a second time.
    if (!toSelf &&
        (!payload.isControl ||
            payload.isDeletion ||
            payload.isEdit ||
            payload.isPollAction ||
            payload.isTimerChange)) {
      await _syncToOwnDevices(
        conversationId: result.accountId,
        isGroup: false,
        // A photo to be viewed once goes to this account's other devices
        // without its key: they show that it went, and cannot open it.
        encoded: payload.viewOnce ? payload.withoutViewOnceKey().encode() : encoded,
        idempotencyKey: key,
      );
    }
    return result.delivered;
  }

  /// Tells this account's other devices something about [conversationId],
  /// and nobody else. A failure is swallowed, as for any copy to them.
  Future<void> tellOwnDevices({
    required String conversationId,
    required bool isGroup,
    required MessagePayload payload,
  }) =>
      _syncToOwnDevices(
        conversationId: conversationId,
        isGroup: isGroup,
        encoded: payload.encode(),
        idempotencyKey: payload.clientId,
      );

  /// Sends a file: strips its metadata, pads it, seals it under its own key,
  /// uploads the ciphertext, and sends the key inside the encrypted message.
  ///
  /// Returns what was stripped, so the UI can tell the user rather than leaving
  /// them to assume.
  /// Everything the sender needs to draw its own copy of a file it just sent:
  /// what was stripped, and where the ciphertext ended up.
  ///
  /// Returned rather than kept, because a device that has just uploaded a file
  /// knows more about it than the placeholder it drew a moment ago — and a
  /// bubble that stays empty until the message comes back from somewhere is a
  /// bubble that never fills in, since one's own messages do not come back.
  /// How long the server should keep an attachment's ciphertext, for a message
  /// under a timer of [expiresInSeconds].
  ///
  /// Twice the timer plus a day, because the two clocks do not overlap: the
  /// sender's starts when the server takes the message, and the recipient's
  /// starts again when their device actually receives it — a phone that was off
  /// for an hour gets its full timer from the moment it comes back. So the blob
  /// has to outlive both runs, and the extra day covers a device that drains its
  /// queue late.
  ///
  /// Null for a chat with no timer, which means the ordinary retention. The
  /// server clamps this and will never keep anything *longer* because of it.
  static int? _mediaTtlFor(int? expiresInSeconds) =>
      expiresInSeconds == null ? null : expiresInSeconds * 2 + 86400;

  Future<SentAttachment> sendAttachment(
    String username, {
    required Uint8List file,
    String? fileName,
    String? declaredType,
    String caption = '',
    int? expiresInSeconds,
    String? clientId,
  }) async {
    final sealed = await AttachmentCipher.seal(file, declaredType: declaredType);
    final blob = await _api.uploadMedia(
      sealed.bytes,
      expiresInSeconds: _mediaTtlFor(expiresInSeconds),
    );

    await sendPayload(
      username,
      MessagePayload.media(
        mediaId: blob.id,
        mediaToken: blob.token,
        mediaKey: base64Encode(sealed.key),
        mediaType: sealed.report.mediaType,
        byteSize: sealed.plainLength,
        fileName: fileName,
        body: caption,
        expiresInSeconds: expiresInSeconds,
        clientId: clientId,
      ),
    );
    return (
      report: sealed.report,
      mediaId: blob.id,
      mediaKey: base64Encode(sealed.key),
      mediaToken: blob.token,
      mediaType: sealed.report.mediaType,
      byteSize: sealed.plainLength,
      fileName: fileName,
    );
  }

  /// Sends a voice message.
  ///
  /// The same pipeline as any attachment — sealed under its own random key,
  /// padded, uploaded as ciphertext — with the duration and waveform carried
  /// inside the sealed payload rather than beside the upload. The server sees a
  /// blob of a bucketed size and cannot tell it from a photo, let alone hear it.
  ///
  /// The recording's bytes are handed in from memory. Nothing on the way to
  /// here wrote them to disk in the clear.
  Future<void> sendVoice({
    required String username,
    required VoiceRecording recording,
    required String clientId,
    int? expiresInSeconds,
  }) async {
    final sealed = await AttachmentCipher.seal(
      recording.bytes,
      declaredType: recording.mediaType,
    );
    final blob = await _api.uploadMedia(
      sealed.bytes,
      expiresInSeconds: _mediaTtlFor(expiresInSeconds),
    );

    await sendPayload(
      username,
      MessagePayload.media(
        mediaId: blob.id,
        mediaToken: blob.token,
        mediaKey: base64Encode(sealed.key),
        mediaType: recording.mediaType,
        byteSize: sealed.plainLength,
        voiceDurationMs: recording.duration.inMilliseconds,
        waveform: recording.waveform,
        expiresInSeconds: expiresInSeconds,
        clientId: clientId,
      ),
    );
  }

  /// The group form of [sendVoice].
  Future<void> sendVoiceToGroup({
    required String groupId,
    required VoiceRecording recording,
    required String clientId,
    String? groupKey,
    int? expiresInSeconds,
  }) async {
    final sealed = await AttachmentCipher.seal(
      recording.bytes,
      declaredType: recording.mediaType,
    );
    final blob = await _api.uploadMedia(
      sealed.bytes,
      expiresInSeconds: _mediaTtlFor(expiresInSeconds),
    );

    await sendPayloadToGroup(
      groupId,
      MessagePayload.media(
        mediaId: blob.id,
        mediaToken: blob.token,
        mediaKey: base64Encode(sealed.key),
        mediaType: recording.mediaType,
        byteSize: sealed.plainLength,
        voiceDurationMs: recording.duration.inMilliseconds,
        waveform: recording.waveform,
        groupKey: groupKey,
        expiresInSeconds: expiresInSeconds,
        clientId: clientId,
      ),
    );
  }

  /// Tells [username] that their messages arrived, or were read.
  ///
  /// A receipt is a message like any other as far as the transport is
  /// concerned: sealed per device, opaque to the server. What the server can
  /// see is that *something* was sent — which is why a receipt is not sent at
  /// all when the setting is off, rather than sent and ignored.
  /// [groupId] names the conversation the messages were in, for a receipt about
  /// group messages. It still goes to the author alone — the group does not
  /// need telling who read what — so without it the receiving side would have
  /// no way to know which chat the ids belong to.
  Future<void> sendReceipt({
    required String username,
    required List<String> clientIds,
    required String kind,
    String? groupId,
  }) async {
    if (clientIds.isEmpty) return;
    await sendPayload(
      username,
      MessagePayload.receipt(
        receiptIds: clientIds,
        receiptKind: kind,
        receiptGroupId: groupId,
      ),
    );
  }

  /// "Typing." Cheap, frequent, and worthless a few seconds later, so it
  /// carries the moment it was sent and the reader decides whether that is
  /// still now.
  ///
  /// `async` with an `await` rather than a returned expression, and that is not
  /// a style choice: `sendPayload` answers `Future<int>`, so the shorter form
  /// returned a future whose *runtime* type was `Future<int>` behind a
  /// `Future<void>` signature. The one caller attaches
  /// `.catchError((_) {})` — and a handler returning nothing is not an `int`,
  /// so the moment a typing notice actually failed, the swallow threw
  /// `ArgumentError` instead of swallowing. Typing into a chat with no network
  /// is exactly when that happens.
  Future<void> sendTyping(String username) async {
    await sendPayload(
      username,
      MessagePayload.typing(DateTime.now().millisecondsSinceEpoch),
    );
  }

  /// Attaches this account's profile key, which is how contacts become able to
  /// open its profile picture without the server ever learning the key.
  Future<MessagePayload> _withProfileKey(MessagePayload payload) async {
    // A key delivery carries no profile key and no body; rebuilding it as text
    // would quietly throw the key away.
    if (payload.isKeyDelivery || payload.profileKey != null) return payload;
    return payload.withProfileKey(base64Encode(await _crypto.profileKey()));
  }

  /// Seals a profile picture under this account's profile key and uploads it.
  ///
  /// Same pipeline as any attachment, with one difference that matters: the key
  /// is the long-lived profile key rather than a fresh one, because every
  /// contact has to be able to open the same picture.
  ///
  /// [key] seals it under a profile key that is not in use yet, which is how
  /// the key is changed without the picture going dark in between.
  Future<String> uploadAvatar(Uint8List image, {Uint8List? key}) async {
    final sealed = await AttachmentCipher.sealWithKey(
      image,
      key: key ?? await _crypto.profileKey(),
      declaredType: 'image/jpeg',
    );
    final blob = await _api.uploadMedia(sealed, avatar: true);
    await _api.setAvatar(blob.id);
    return blob.id;
  }

  /// Opens someone's profile picture, given the profile key they sent.
  Future<Uint8List> openAvatar(String mediaId, Uint8List profileKey) async {
    final sealed = await _api.downloadMedia(mediaId);
    return AttachmentCipher.open(Uint8List.fromList(sealed), profileKey);
  }

  /// Downloads and opens an attachment a message points at.
  Future<Uint8List> openAttachment(MessagePayload payload) async {
    if (!payload.isMedia) {
      throw ArgumentError.value(payload, 'payload', 'Not an attachment');
    }
    final sealed = await _api.downloadMedia(payload.mediaId!, token: payload.mediaToken);
    return AttachmentCipher.open(
      Uint8List.fromList(sealed),
      base64Decode(payload.mediaKey!),
    );
  }

  /// Seals for every device of [username] and sends. Returns how many copies
  /// were delivered and whose account they went to — the account id is what a
  /// conversation is keyed by, and the caller needs it for the sync copy.
  Future<({int delivered, String accountId})> _sealAndSend(
    String username,
    String plaintext, {
    String? idempotencyKey,
    int? expiresInSeconds,
  }) async {
    final (:accountId, :devices) = await _devicesFor(username);

    // Sealed when it can be: the server is then told who it is for and not
    // who it is from. When it cannot be, or the recipient's door refuses this
    // key, it goes the way it always has.
    final route = await sealedSender?.routeTo(accountId, profileKeyOf?.call(accountId));
    if (route != null) {
      try {
        final copies = await _crypto.sealSealedForDevices(
          accountId: accountId,
          devices: devices,
          plaintext: plaintext,
          senderCertificate: route.certificate,
        );
        if (copies.isEmpty) return (delivered: 0, accountId: accountId);
        final result = await _api.sendSealedMessage(
          accountId: accountId,
          accessKey: route.accessKey,
          expiresInSeconds: expiresInSeconds,
          messages: [
            for (final copy in copies)
              {'deviceId': copy.deviceId, 'registrationId': copy.registrationId, 'content': copy.content},
          ],
        );
        return (delivered: result['deliveredTo'] as int? ?? copies.length, accountId: accountId);
      } on ApiException catch (error) {
        switch (error.code) {
          case 'unidentified_access_denied':
            sealedSender?.refused(accountId);
          case 'sealed_sender_unavailable':
            sealedSender?.serverWentOff();
          default:
            // A stale device list is the caller's to answer, exactly as for
            // an unsealed send; anything else is a send that failed.
            rethrow;
        }
      }
    }

    final sealed = await _crypto.sealForDevices(
      accountId: accountId,
      devices: devices,
      plaintext: plaintext,
    );
    // Nobody to seal for. The only way here is a self-addressed copy on an
    // account with one device: sending an empty list would be a request that
    // asks the server to deliver nothing.
    if (sealed.isEmpty) return (delivered: 0, accountId: accountId);

    final result = await _api.sendMessage(
      username: username,
      idempotencyKey: idempotencyKey,
      expiresInSeconds: expiresInSeconds,
      messages: [for (final copy in sealed) copy.toJson()],
    );
    return (
      delivered: result['deliveredTo'] as int? ?? sealed.length,
      accountId: accountId,
    );
  }

  /// Who this device is, so it can address its own other devices.
  ///
  /// Set at sign-in rather than looked up per send: a request to find out one's
  /// own name before every message is a request the server does not need.
  String? _selfUsername;

  void identifyAs(String? username) {
    // What this device knew about other accounts' devices belongs to the
    // account that learned it.
    if (username != _selfUsername) _knownDevices.clear();
    _selfUsername = username;
  }

  /// Each account's devices as the server last listed them, by username.
  ///
  /// A direct send used to fetch the recipient's prekey bundles every time —
  /// every message, every typing notice, every receipt, and again for the
  /// copy to this account's own devices. The server allows sixty such fetches
  /// an hour and **each one consumes one of the recipient's one-time
  /// prekeys**. A lively conversation hit the limit within the hour, sends
  /// started failing with "too many requests", and the other person's prekeys
  /// were used up for nothing, leaving new sessions with them on the weaker
  /// signed-prekey-only handshake. Group sends already avoided it.
  ///
  /// Now a list is fetched when there is none, or when a session with one of
  /// its devices is missing. The server checks every send against the real
  /// device list and answers `device_mismatch` when this one is out of date,
  /// which drops it and fetches again — so nothing goes to a stale list.
  final Map<String, _KnownDevices> _knownDevices = {};

  /// How long "this account has no other devices" is believed. Signing in on
  /// a second phone adds one, and with nothing to send to there is no send
  /// for the server to correct; so the answer is asked for again after this.
  static const Duration noOtherDevicesFor = Duration(minutes: 10);

  Future<({String accountId, List<DeviceBundle> devices})> _devicesFor(String username) async {
    final known = _knownDevices[username];
    if (known != null) {
      if (known.devices.isEmpty) {
        if (DateTime.now().difference(known.fetchedAt) < noOtherDevicesFor) {
          throw ApiException(404, 'no_devices', 'User has no active devices');
        }
      } else if (await _hasSessionsWithAll(known)) {
        return (accountId: known.accountId, devices: known.devices);
      }
    }
    final Map<String, dynamic> response;
    try {
      response = await _api.preKeyBundles(username);
    } on ApiException catch (error) {
      if (error.code == 'no_devices' && username == _selfUsername) {
        _knownDevices[username] = _KnownDevices('', const [], DateTime.now());
      }
      rethrow;
    }
    final fetched = _KnownDevices(
      response['accountId'] as String,
      [
        for (final device in response['devices'] as List<dynamic>)
          DeviceBundle.fromJson(device as Map<String, dynamic>),
      ],
      DateTime.now(),
    );
    _knownDevices[username] = fetched;
    return (accountId: fetched.accountId, devices: fetched.devices);
  }

  Future<bool> _hasSessionsWithAll(_KnownDevices known) async {
    for (final device in known.devices) {
      if (!await _crypto.hasSessionWith(known.accountId, device.deviceIndex)) return false;
    }
    return true;
  }

  /// Sends a copy of what was just sent to this account's own other devices.
  ///
  /// Awaited rather than fired off, so a send is finished when the copy is —
  /// it costs one more round trip and it means a message is never "sent" on
  /// one device and unknown to the next.
  ///
  /// A failure here does not fail the send. The message reached the person it
  /// was for; a second device that missed the copy shows an incomplete history,
  /// which is bad and is not worth turning into a message that did not go.
  Future<void> _syncToOwnDevices({
    required String conversationId,
    required bool isGroup,
    required String encoded,
    String? idempotencyKey,
  }) async {
    final me = _selfUsername;
    if (me == null) return;
    final envelope = SyncEnvelope(
      conversationId: conversationId,
      isGroup: isGroup,
      payload: encoded,
    );
    try {
      await _sealAndSend(
        me,
        MessagePayload.sync(envelope).encode(),
        // A distinct key from the original send: it is a different message to
        // a different set of devices, and sharing one would have the server
        // treat the second as a retry of the first.
        //
        // Interpolated, and that backslash is not a typo waiting to happen —
        // it was one. `'sync:\$idempotencyKey'` is a *constant* string in
        // Dart, so every sync this device ever sent claimed the same key, and
        // the server answered the second one and all that came after it with
        // `duplicate: true`. The copy was never delivered: a second device saw
        // exactly one of this account's outgoing messages and then nothing,
        // for the lifetime of the install.
        idempotencyKey: idempotencyKey == null ? null : 'sync:$idempotencyKey',
      );
    } on ApiException {
      // Swallowed on purpose, and this is the trade: the message reached the
      // person it was for. A second device that missed its copy shows an
      // incomplete history, which is bad; turning that into a send that failed
      // — so the sender retries, and the recipient gets it twice — is worse.
      //
      // 'no_devices' is the ordinary case and not a failure at all: an account
      // with one device has nobody to copy to. The rest are, and the copy is
      // not retried, which is a real limit: a device that was offline for that
      // one send has a gap in its history that nothing fills but a backup.
    }
  }

  /// Hands a channel or group key to everyone's devices for one account.
  ///
  /// The request that prompted this comes from a single device, but the key
  /// belongs to the account's membership, so every device of theirs gets it:
  /// otherwise their phone could read the channel and their laptop could not.
  Future<void> deliverKey({
    required String username,
    required String scope,
    required String scopeId,
    required String base64Key,
    int? keyEpoch,
  }) =>
      sendPayload(
        username,
        MessagePayload.key(
          keyScope: scope,
          keyScopeId: scopeId,
          deliveredKey: base64Key,
          // Channels only. Without it the receiver cannot tell which version
          // this is, and would file a superseded key over the current one.
          keyEpoch: keyEpoch,
        ),
      );

  /// Drains the queue, decrypts, and acknowledges only what was handled.
  ///
  /// The acknowledgement is deliberately last: an envelope stays on the server
  /// until this device has actually opened it, so a crash mid-batch costs a
  /// redelivery rather than a lost message.
  Future<ReceiveResult> receive({int limit = 100}) async {
    final response = await _api.fetchEnvelopes(limit: limit);
    final envelopes = response['envelopes'] as List<dynamic>;
    final result = await decryptEnvelopes(
      envelopes,
      more: response['more'] as bool? ?? false,
    );
    if (result.highestHandled > 0) await _api.acknowledge(result.highestHandled);
    return result;
  }

  /// Decrypts a batch of envelopes without acknowledging them.
  ///
  /// Split out because envelopes arrive two ways — pulled over HTTP, or pushed
  /// down the realtime socket — and only the acknowledgement differs. The
  /// caller acknowledges on whichever channel delivered them, and only after
  /// this has returned.
  Future<ReceiveResult> decryptEnvelopes(
    List<dynamic> envelopes, {
    bool more = false,
  }) async {
    if (envelopes.isEmpty) return const ReceiveResult([], [], false);

    // Queue behind whatever batch is already in the ratchet, then take the
    // turn. The completer is never completed with an error, so one failed
    // batch cannot wedge the queue.
    final previous = _decrypting;
    final turn = Completer<void>();
    _decrypting = turn.future;
    try {
      await previous;
      return await _decryptBatch(envelopes, more: more);
    } finally {
      turn.complete();
    }
  }

  Future<ReceiveResult> _decryptBatch(
    List<dynamic> envelopes, {
    required bool more,
  }) async {
    final messages = <IncomingMessage>[];
    final failures = <UndecryptableMessage>[];
    var highestHandled = 0;
    _groupMembersAsked.clear();

    for (final raw in envelopes) {
      final envelope = raw as Map<String, dynamic>;
      final envelopeId = envelope['id'] as int;
      final type = envelope['type'] as String;
      final senderAccountId = envelope['senderAccountId'] as String?;
      final senderDeviceIndex = envelope['senderDeviceIndex'] as int?;

      if (envelopeId <= _handledThrough) {
        // Already opened on the other channel. It still counts as handled, so
        // the acknowledgement moves past it rather than asking for it again.
        highestHandled = envelopeId > highestHandled ? envelopeId : highestHandled;
        continue;
      }

      if (type == 'sealed') {
        if (envelope['groupId'] != null &&
            await _crypto.isOwnGroupCopy(base64Decode(envelope['content'] as String))) {
          // This device's own copy of a group message it sent sealed.
          highestHandled = envelopeId > highestHandled ? envelopeId : highestHandled;
          continue;
        }
        await _openSealed(envelope, messages, failures);
        highestHandled = envelopeId > highestHandled ? envelopeId : highestHandled;
        continue;
      }

      if (type != 'prekey' && type != 'ciphertext') {
        // Receipts, typing and control envelopes are handled elsewhere; they
        // still count as processed so the queue drains.
        highestHandled = envelopeId > highestHandled ? envelopeId : highestHandled;
        continue;
      }

      if (senderAccountId == null || senderDeviceIndex == null) {
        failures.add(
          UndecryptableMessage(
            envelopeId,
            senderAccountId,
            StateError('Envelope has no identifiable sender device'),
            groupId: envelope['groupId'] as String?,
          ),
        );
        highestHandled = envelopeId > highestHandled ? envelopeId : highestHandled;
        continue;
      }

      try {
        final opened = await _crypto.openEnvelope(
          senderAccountId: senderAccountId,
          senderDeviceIndex: senderDeviceIndex,
          type: type,
          content: envelope['content'] as String,
        );
        messages.add(
          IncomingMessage(
            envelopeId: envelopeId,
            senderAccountId: senderAccountId,
            senderDeviceIndex: senderDeviceIndex,
            senderIdentityKey: opened.identityKey,
            senderTrust: opened.trust,
            payload: MessagePayload.decode(opened.body),
            receivedAt: DateTime.parse(envelope['createdAt'] as String),
            groupId: envelope['groupId'] as String?,
          ),
        );
      } on Object catch (error) {
        // Retrying will not help — the same bytes will fail the same way — so
        // acknowledge it and report it rather than blocking the queue forever.
        failures.add(
          UndecryptableMessage(
            envelopeId,
            senderAccountId,
            error,
            senderDeviceIndex: senderDeviceIndex,
            groupId: envelope['groupId'] as String?,
          ),
        );
      }
      highestHandled = envelopeId > highestHandled ? envelopeId : highestHandled;
    }

    if (highestHandled > _handledThrough) _handledThrough = highestHandled;
    return ReceiveResult(messages, failures, more, highestHandled: highestHandled);
  }

  /// Members of each group, as the server last listed them, for the check on
  /// sealed group messages. Asked again when a sender is not on the list, so
  /// somebody who joined a moment ago is not dropped; asked at most once per
  /// group per batch of messages.
  final Map<String, Set<String>> _groupMembers = {};
  final Set<String> _groupMembersAsked = {};

  Future<bool> _isGroupMember(String groupId, String accountId) async {
    if (_groupMembers[groupId]?.contains(accountId) ?? false) return true;
    if (!_groupMembersAsked.add(groupId)) return false;
    final detail = await _api.group(groupId);
    _groupMembers[groupId] = {
      for (final raw in detail['members'] as List<dynamic>? ?? const [])
        (raw as Map<String, dynamic>)['id'] as String,
    };
    return _groupMembers[groupId]!.contains(accountId);
  }

  /// Opens one sealed envelope: the sender comes out of the certificate
  /// inside, checked against the pinned trust root. Something sealed from a
  /// blocked account is dropped; something that will not open is reported,
  /// without a sender, because nothing that could be trusted named one.
  Future<void> _openSealed(
    Map<String, dynamic> envelope,
    List<IncomingMessage> messages,
    List<UndecryptableMessage> failures,
  ) async {
    final envelopeId = envelope['id'] as int;
    try {
      final sealed = sealedSender;
      if (sealed == null || !sealed.canOpen) {
        throw StateError('Sealed sender is not set up on this device');
      }
      await (_blockedLoaded ?? refreshBlocked());
      final receivedAt = DateTime.parse(envelope['createdAt'] as String);
      final result = await sealed.open(content: envelope['content'] as String, sentAt: receivedAt);
      if (_blocked.contains(result.senderAccountId)) return;
      final groupId = envelope['groupId'] as String?;
      // The server let it into the group on a key, not on a name, so it is
      // this device that checks the name: somebody removed from the group who
      // still holds everybody's profile key is dropped here.
      if (groupId != null && !await _isGroupMember(groupId, result.senderAccountId)) return;
      messages.add(
        IncomingMessage(
          envelopeId: envelopeId,
          senderAccountId: result.senderAccountId,
          senderDeviceIndex: result.senderDeviceIndex,
          senderIdentityKey: result.opened.identityKey,
          senderTrust: result.opened.trust,
          payload: MessagePayload.decode(result.opened.body),
          receivedAt: receivedAt,
          groupId: groupId,
        ),
      );
    } on Object catch (error) {
      failures.add(UndecryptableMessage(envelopeId, null, error));
    }
  }

  // --- Groups ---------------------------------------------------------------

  /// Creates a group with a sealed name.
  ///
  /// The name is encrypted with a fresh group key before it is uploaded, so the
  /// server stores a group it cannot name. The key then reaches members on the
  /// group's messages.
  Future<GroupInfo> createGroup(String name, List<String> memberIds) async {
    final key = await AesGcm.with256bits().newSecretKey();
    final keyBytes = Uint8List.fromList(await key.extractBytes());

    final created = await _api.createGroup(
      memberIds: memberIds,
      encryptedMetadata: base64Encode(await _sealGroupName(name, keyBytes)),
    );

    return GroupInfo(
      groupId: created['id'] as String,
      role: 'admin',
      name: name,
      groupKey: base64Encode(keyBytes),
      inviteCode: created['inviteCode'] as String?,
      memberCount: (created['members'] as List<dynamic>?)?.length ?? 0,
      memberIds: [
        for (final member in created['members'] as List<dynamic>)
          (member as Map<String, dynamic>)['id'] as String,
      ],
    );
  }

  /// Everyone in a group, as the server lists them.
  ///
  /// Fetched rather than remembered: membership changes when somebody joins by
  /// a link or is removed, and neither of those sends a message.
  Future<List<GroupMember>> groupMembers(String groupId) async {
    final detail = await _api.group(groupId);
    return [
      for (final raw in detail['members'] as List<dynamic>? ?? const [])
        GroupMember.fromJson(raw as Map<String, dynamic>),
    ];
  }

  /// Renames a group.
  ///
  /// The name is sealed with the group's own key before it goes, exactly as it
  /// was when the group was created, so the server stores a new blob it cannot
  /// read. Every other member opens it with the key they already have; nothing
  /// has to be sent to them.
  Future<void> renameGroup(String groupId, String name, String groupKey) async {
    final sealed = await _sealGroupName(name, base64Decode(groupKey));
    await _api.updateGroupMetadata(groupId, base64Encode(sealed));
  }

  /// Sets what the group says it is for, or clears it.
  ///
  /// Sealed with the same key as the name and stored in a column of its own —
  /// see migration 036. Putting both in one blob would make every group on an
  /// older build show its own JSON where its name should be.
  Future<void> describeGroup(String groupId, String? text, String groupKey) async {
    final trimmed = text?.trim();
    if (trimmed == null || trimmed.isEmpty) {
      await _api.updateGroupDescription(groupId, null);
      return;
    }
    final sealed = await _sealGroupName(trimmed, base64Decode(groupKey));
    await _api.updateGroupDescription(groupId, base64Encode(sealed));
  }

  /// Gives the group a picture, and returns the id to draw it by.
  ///
  /// Scrubbed, cropped square, resized and re-encoded before it goes, which is
  /// what strips a camera's location tag — a picture is the one file people
  /// upload without thinking about where it was taken.
  ///
  /// **Not sealed**, unlike everything else about a group. Migration 036 has
  /// the argument: a picture has to be drawable the moment the group is on
  /// screen, including before the group key has reached this device, and it
  /// must not be lost to a rotation that raced the upload. What replaces
  /// encryption is the server handing it to members only.
  Future<String> setGroupAvatar(String groupId, Uint8List picked) async {
    final prepared = await AvatarImage.prepare(picked);
    if (prepared == null) throw const GroupAvatarRejected(Failure(FailureKind.notAnImage));
    final blob = await _api.uploadMedia(prepared, groupAvatar: true);
    await _api.setGroupAvatar(groupId, blob.id);
    return blob.id;
  }

  Future<void> clearGroupAvatar(String groupId) => _api.clearGroupAvatar(groupId);

  /// The group's picture as bytes, or null when there is none.
  Future<Uint8List?> groupAvatarBytes(String? mediaId) async {
    if (mediaId == null) return null;
    try {
      return Uint8List.fromList(await _api.downloadMedia(mediaId));
    } on Object {
      // A picture that will not come is a group without one on screen, not an
      // error in front of a conversation.
      return null;
    }
  }

  /// The groups this account belongs to, with names opened where the key for
  /// them is already known.
  Future<List<GroupInfo>> listGroups(MessageStore store) async {
    final response = await _api.groups();
    final groups = <GroupInfo>[];

    // A missing key is not a crash: the network boundary is exactly where a
    // surprise should be absorbed rather than propagated into the UI.
    for (final raw in response['groups'] as List<dynamic>? ?? const []) {
      final entry = raw as Map<String, dynamic>;
      final groupId = entry['id'] as String;
      final knownKey = store.conversationWith(groupId)?.group?.groupKey;
      final sealed = entry['encryptedMetadata'] as String?;

      final sealedDescription = entry['encryptedDescription'] as String?;

      groups.add(
        GroupInfo(
          groupId: groupId,
          role: entry['role'] as String,
          groupKey: knownKey,
          inviteCode: entry['inviteCode'] as String?,
          // Carried rather than dropped: it is what says whether *everyone* has
          // read a message, which is the only honest reading of a group tick.
          memberCount: (entry['memberCount'] as num?)?.toInt() ?? 0,
          name: knownKey == null || sealed == null
              ? null
              : await _openGroupName(sealed, knownKey),
          // Opened with the same key and by the same rules as the name: no key
          // yet means no description yet, not an error.
          description: knownKey == null || sealedDescription == null
              ? null
              : await _openGroupName(sealedDescription, knownKey),
          // The picture is not sealed, so it arrives whether or not the key
          // has — which is the reason it is not sealed.
          avatarMediaId: entry['avatarMediaId'] as String?,
          avatarUpdatedAt: DateTime.tryParse(entry['avatarUpdatedAt'] as String? ?? ''),
        ),
      );
    }
    return groups;
  }

  /// Joins a group with the code from its link.
  ///
  /// The link carries no key, so the group's name stays sealed until a member
  /// delivers it — the same handshake channels use.
  Future<GroupInfo> joinGroupByCode(String code) async {
    final found = await _api.groupByInvite(code);
    final groupId = found['id'] as String;
    await _api.joinGroup(groupId, code);
    return GroupInfo(groupId: groupId, role: 'member', inviteCode: code);
  }

  /// Answers everyone waiting for a group's name key. Returns how many accounts
  /// were served.
  /// Asks the other members for a group's key.
  ///
  /// Joining records a request on the server already. This is for the device
  /// that never joined: a second phone signing in to an account that is
  /// already in the group, which has the membership and no key and would
  /// otherwise sit at "waiting for the group key" until somebody happened to
  /// speak.
  Future<void> requestGroupKey(String groupId) => _api.requestGroupKey(groupId);

  /// This device's id on the server, learned once from the device list.
  String? _ownDeviceId;

  /// Tells the server this device has the key it was waiting for.
  ///
  /// Only the waiting device may do this: the server refuses anybody else,
  /// because a member who could clear another device's request could starve
  /// it of the key for good. Key holders used to try after delivering, were
  /// refused every time, and so delivered the same key again on every pass.
  Future<void> acknowledgeKey({required String scope, required String scopeId}) async {
    final deviceId = _ownDeviceId ??= await _findOwnDeviceId();
    if (deviceId == null) return;
    if (scope == 'group') {
      await _api.clearGroupKeyRequest(scopeId, deviceId);
    } else if (scope == 'channel') {
      await _api.clearChannelKeyRequest(scopeId, deviceId);
    }
  }

  Future<String?> _findOwnDeviceId() async {
    final response = await _api.devices();
    for (final raw in response['devices'] as List<dynamic>? ?? const []) {
      final device = raw as Map<String, dynamic>;
      if (device['current'] == true) return device['id'] as String?;
    }
    return null;
  }

  Future<int> deliverGroupKeys(String groupId, String base64Key) async {
    final response = await _api.groupKeyRequests(groupId);
    final requests = [
      for (final raw in response['requests'] as List<dynamic>? ?? const [])
        raw as Map<String, dynamic>,
    ];
    if (requests.isEmpty) return 0;

    final byUsername = <String, List<String>>{};
    for (final request in requests) {
      byUsername
          .putIfAbsent(request['username'] as String, () => [])
          .add(request['deviceId'] as String);
    }

    var served = 0;
    for (final entry in byUsername.entries) {
      try {
        await deliverKey(
          username: entry.key,
          scope: 'group',
          scopeId: groupId,
          base64Key: base64Key,
        );
        // The request is the receiver's to clear, once the key has arrived —
        // see [acknowledgeKey].
        served++;
      } on Object {
        // Retried on the next refresh rather than blocking the others.
        continue;
      }
    }
    return served;
  }

  /// Sends text to a group.
  ///
  /// There is no group-wide message key: every device gets its own Signal
  /// ciphertext, so removing a member removes their ability to read what comes
  /// after, without re-keying anything.
  Future<int> sendToGroup(String groupId, String plaintext, {String? groupKey}) =>
      sendPayloadToGroup(
        groupId,
        MessagePayload.text(plaintext, groupKey: groupKey),
      );

  /// Sends a file to a group.
  ///
  /// The file itself is uploaded once, sealed under its own key; only the
  /// pointer and that key are fanned out per device. So a photo costs one
  /// upload however many members there are, and the server still holds bytes it
  /// cannot open.
  Future<SentAttachment> sendGroupAttachment(
    String groupId, {
    required Uint8List file,
    String? fileName,
    String? declaredType,
    String caption = '',
    String? groupKey,
    int? expiresInSeconds,
    String? clientId,
  }) async {
    final sealed = await AttachmentCipher.seal(file, declaredType: declaredType);
    final blob = await _api.uploadMedia(
      sealed.bytes,
      expiresInSeconds: _mediaTtlFor(expiresInSeconds),
    );

    await sendPayloadToGroup(
      groupId,
      MessagePayload.media(
        mediaId: blob.id,
        mediaToken: blob.token,
        mediaKey: base64Encode(sealed.key),
        mediaType: sealed.report.mediaType,
        byteSize: sealed.plainLength,
        fileName: fileName,
        body: caption,
        groupKey: groupKey,
        expiresInSeconds: expiresInSeconds,
        clientId: clientId,
      ),
    );
    return (
      report: sealed.report,
      mediaId: blob.id,
      mediaKey: base64Encode(sealed.key),
      mediaToken: blob.token,
      mediaType: sealed.report.mediaType,
      byteSize: sealed.plainLength,
      fileName: fileName,
    );
  }

  /// Seals [payload] once per member device and posts it to the group.
  Future<int> sendPayloadToGroup(String groupId, MessagePayload payload) async {
    final encoded = (await _withProfileKey(payload)).encode();
    // The fan-out includes this account's own other devices. A photo to be
    // viewed once reaches them without its key, as in a one-to-one chat.
    final forOwnDevices = payload.viewOnce ? payload.withoutViewOnceKey().encode() : encoded;

    final devices = await _api.groupDevices(groupId);
    final targets = [
      for (final raw in devices['devices'] as List<dynamic>? ?? const [])
        raw as Map<String, dynamic>,
    ];
    if (targets.isEmpty) return 0;

    // Open sessions only where one is missing. Fetching a prekey bundle
    // consumes a one-time prekey, so doing it per send would drain the pool for
    // no reason — most group sends already have a session for every device.
    final needBundles = <String>{};
    for (final device in targets) {
      final hasSession = await _crypto.hasSessionWith(
        device['accountId'] as String,
        device['deviceIndex'] as int,
      );
      if (!hasSession) needBundles.add(device['username'] as String);
    }
    for (final username in needBundles) {
      final response = await _api.preKeyBundles(username);
      final accountId = response['accountId'] as String;
      for (final raw in response['devices'] as List<dynamic>) {
        await _crypto.ensureSession(
          accountId,
          DeviceBundle.fromJson(raw as Map<String, dynamic>),
        );
      }
    }

    // Sealed when every member can be reached that way: the server then fans
    // it out without learning which member wrote it. An announcement of the
    // timer stays identified, because the server checks the sender's role.
    if (!payload.isTimerChange) {
      final delivered = await _sendGroupSealed(
        groupId,
        targets,
        encoded: encoded,
        forOwnDevices: forOwnDevices,
        expiresInSeconds: payload.expiresInSeconds,
      );
      if (delivered != null) return delivered;
    }

    final sealed = <Map<String, dynamic>>[];
    for (final device in targets) {
      final copy = await _crypto.seal(
        accountId: device['accountId'] as String,
        deviceId: device['deviceId'] as String,
        deviceIndex: device['deviceIndex'] as int,
        registrationId: device['registrationId'] as int,
        plaintext: device['username'] == _selfUsername ? forOwnDevices : encoded,
      );
      sealed.add(copy.toJson());
    }

    final result = await _api.sendGroupMessage(
      groupId: groupId,
      idempotencyKey: payload.clientId,
      // The chat's timer, in the clear, bounding how long the server keeps a
      // copy it could not deliver. The deletion that matters is still the one
      // each device does from the number sealed inside the payload — and never
      // the announcement of a timer, whose number is the setting rather than
      // its own lifetime. See `sendPayload`.
      expiresInSeconds: payload.isTimerChange ? null : payload.expiresInSeconds,
      messages: sealed,
    );
    return result['deliveredTo'] as int? ?? sealed.length;
  }

  /// Sends a group message sealed, or returns null when it cannot go that
  /// way and has to be sent the ordinary way. See docs/sealed-sender.md,
  /// "Groups".
  ///
  /// The server takes a sealed group message only with a copy for every device
  /// of every member, this one included: a send that left out its own device
  /// would name its sender by the gap. This device cannot seal to itself, so
  /// its copy is [PrivioCrypto.ownGroupCopy], the length of a real one, which
  /// it drops when it comes back.
  Future<int?> _sendGroupSealed(
    String groupId,
    List<Map<String, dynamic>> targets, {
    required String encoded,
    required String forOwnDevices,
    int? expiresInSeconds,
  }) async {
    final sealed = sealedSender;
    final self = sealed?.accountId;
    if (sealed == null || self == null) return null;

    final members = {self, for (final device in targets) device['accountId'] as String};
    final ownKey = await _crypto.profileKey();
    final route = await sealed.routeToGroup(groupId, [
      for (final member in members) member == self ? ownKey : profileKeyOf?.call(member),
    ]);
    if (route == null) return null;
    final ownDeviceId = _ownDeviceId ??= await _findOwnDeviceId();
    if (ownDeviceId == null) return null;

    final copies = <Map<String, dynamic>>[];
    for (final device in targets) {
      final copy = await _crypto.sealSealedCopy(
        accountId: device['accountId'] as String,
        deviceId: device['deviceId'] as String,
        deviceIndex: device['deviceIndex'] as int,
        registrationId: device['registrationId'] as int,
        plaintext: device['accountId'] == self ? forOwnDevices : encoded,
        senderCertificate: route.certificate,
      );
      copies.add({
        'deviceId': copy.deviceId,
        'registrationId': copy.registrationId,
        'content': copy.content,
      });
    }
    final typical = copies.isEmpty ? 256 : base64Decode(copies.first['content'] as String).length;
    copies.add({
      'deviceId': ownDeviceId,
      'registrationId': await _crypto.localRegistrationId(),
      'content': base64Encode(await _crypto.ownGroupCopy(typical)),
    });

    try {
      final result = await _api.sendSealedGroupMessage(
        groupId: groupId,
        accessKey: route.accessKey,
        expiresInSeconds: expiresInSeconds,
        messages: copies,
      );
      return result['deliveredTo'] as int? ?? copies.length;
    } on ApiException catch (error) {
      switch (error.code) {
        case 'unidentified_access_denied':
          sealed.refusedGroup(groupId);
          return null;
        case 'sealed_sender_unavailable':
          sealed.serverWentOff();
          return null;
        default:
          // A stale device list is answered as for an ordinary group send;
          // anything else is a send that failed, not one to repeat unsealed.
          rethrow;
      }
    }
  }

  static final AesGcm _groupCipher = AesGcm.with256bits();

  static Future<Uint8List> _sealGroupName(String name, Uint8List key) async {
    final box = await _groupCipher.encrypt(utf8.encode(name), secretKey: SecretKey(key));
    return Uint8List.fromList([...box.nonce, ...box.cipherText, ...box.mac.bytes]);
  }

  static Future<String?> _openGroupName(String sealed, String base64Key) async {
    try {
      final bytes = base64Decode(sealed);
      final macLength = _groupCipher.macAlgorithm.macLength;
      final plain = await _groupCipher.decrypt(
        SecretBox(
          bytes.sublist(12, bytes.length - macLength),
          nonce: bytes.sublist(0, 12),
          mac: Mac(bytes.sublist(bytes.length - macLength)),
        ),
        secretKey: SecretKey(base64Decode(base64Key)),
      );
      return utf8.decode(plain);
    } on Object {
      // A name we cannot open is not a reason to hide the group.
      return null;
    }
  }

  /// Replaces the signed prekey when it has been on offer too long.
  ///
  /// Published before anything is deleted, and the newest is never deleted, so
  /// there is no moment where the server offers a key this device cannot open.
  /// Returns whether a new one went up.
  Future<bool> rotateSignedPreKeyIfDue({DateTime? now}) async {
    final at = now ?? DateTime.now();
    if (!await _crypto.signedPreKeyIsDue(at)) return false;
    await _api.rotateSignedPreKey(await _crypto.rotateSignedPreKey());
    await _crypto.pruneSignedPreKeys(at);
    return true;
  }

  /// Republishes one-time prekeys when the server's pool runs low.
  ///
  /// Left to run down, new conversations fall back to the signed prekey alone,
  /// which costs forward secrecy — so this runs on every app start.
  Future<int> maintainPreKeys() async {
    final remaining = await _api.preKeyCount();
    if (!_crypto.needsPreKeyTopUp(remaining)) return remaining;
    final keys = await _crypto.buildPreKeyTopUp(
      count: PrivioCrypto.preKeyBatchSize - remaining,
    );
    await _api.uploadPreKeys(keys);
    return remaining + keys.length;
  }
}

/// What [MessagingService] remembers about one account's devices.
class _KnownDevices {
  _KnownDevices(this.accountId, this.devices, this.fetchedAt);

  final String accountId;
  final List<DeviceBundle> devices;
  final DateTime fetchedAt;
}
