import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:web_socket_channel/web_socket_channel.dart';
import 'embedded_tor.dart';
import 'proxy_config.dart';
import 'proxy_transport.dart';

/// Where the built-in Tor client is. Only meaningful while Tor is chosen.
enum TorState { off, connecting, ready, failed }

/// One network policy per installation, also available before login.
class ProxyController extends ChangeNotifier {
  ProxyController({Future<String?> Function()? read,
    Future<void> Function(String?)? write,
    ProxyTransport Function(ProxyConfig?)? factory,
    EmbeddedTor Function()? tor})
      : _read = read ?? _readStored, _write = write ?? _writeStored,
        _factory = factory ?? createProxyTransport,
        _torFactory = tor ?? EmbeddedTor.native;

  static final instance = ProxyController();
  static const supported = !kIsWeb;
  static const storageKey = 'privio.network.proxy';
  static const _storage = FlutterSecureStorage();
  static const _ios = IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device);
  static const _android = AndroidOptions();
  static Future<String?> _readStored() => _storage.read(key: storageKey,
    iOptions: _ios, aOptions: _android);
  static Future<void> _writeStored(String? value) => value == null
    ? _storage.delete(key: storageKey, iOptions: _ios, aOptions: _android)
    : _storage.write(key: storageKey, value: value, iOptions: _ios, aOptions: _android);

  final Future<String?> Function() _read;
  final Future<void> Function(String?) _write;
  final ProxyTransport Function(ProxyConfig?) _factory;
  final EmbeddedTor Function() _torFactory;
  EmbeddedTor? _tor;
  StreamSubscription<void>? _torFailures;
  TorState _torState = TorState.off;

  /// Bumped whenever the routing choice changes, so a Tor start that finishes
  /// after the user chose something else does not take over again.
  int _torGeneration = 0;

  /// The built-in Tor client's state, [TorState.off] unless it is chosen.
  TorState get torState => _torState;
  ProxyTransport? _transport;
  ProxyConfig? _config;
  bool _busy = false;
  bool _loadFailed = false;
  ProxyConfig? get config => _config;
  bool get enabled => _loadFailed || (_config?.enabled ?? false);
  bool get blocksCalls => enabled || _busy;
  ProxyTransport get transport {
    if (_loadFailed) throw StateError('Review proxy settings before connecting');
    return _transport ??= _factory(_config);
  }

  Future<void> load() async {
    if (!supported) return;
    try {
    final raw = await _read();
    if (raw == null) return;
    // Corrupt/unreadable credentials must never silently select a direct path.
    final config = ProxyConfig.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    final next = _transportFor(config);
    final previous = _transport;
    _config = config;
    _transport = next;
    previous?.close();
    _loadFailed = false;
    _followTor(config);
    } on Object {
      _transport?.close();
      _transport = null;
      _loadFailed = true;
    }
  }

  /// Where a security event goes, or null when nothing is listening.
  ///
  /// The proxy is device-wide rather than per account, and this callback is
  /// what lets the account that is signed in record that its traffic started or
  /// stopped going through somebody else's server. Set by [AppState].
  void Function({required bool enabled})? onRoutingChanged;

  Future<void> save(ProxyConfig? config) async {
    if (_busy) throw StateError('Network settings are being saved');
    if (!supported) throw UnsupportedError('Browser proxy settings');
    config?.validate();
    _busy = true;
    ProxyTransport? next;
    try {
      next = _transportFor(config);
      await _write(config == null ? null : jsonEncode(config.toJson()));
      final previous = _transport;
      _config = config;
      _loadFailed = false;
      _transport = next;
      next = null;
      previous?.close();
      _followTor(config);
      notifyListeners();
      onRoutingChanged?.call(enabled: config != null);
    } finally {
      next?.close();
      _busy = false;
    }
  }

  /// The transport for [config]. With Tor chosen, one that refuses every
  /// connection until Tor has a circuit: never a direct connection instead.
  ProxyTransport _transportFor(ProxyConfig? config) =>
      config != null && config.tor && config.enabled ? _ClosedTransport() : _factory(config);

  /// Starts or stops the built-in Tor client to match [config].
  void _followTor(ProxyConfig? config) {
    final generation = ++_torGeneration;
    final wanted = config != null && config.tor && config.enabled;
    if (!wanted) {
      if (_tor != null) unawaited(_stopTor());
      _setTorState(TorState.off);
      return;
    }
    _setTorState(TorState.connecting);
    unawaited(_startTor(generation));
  }

  Future<void> _startTor(int generation) async {
    final tor = _tor ??= _torFactory();
    await _torFailures?.cancel();
    _torFailures = tor.failures.listen((_) => _torFailed(generation));
    try {
      final port = await tor.start();
      if (generation != _torGeneration) return;
      final previous = _transport;
      _transport = _factory(ProxyConfig(host: '127.0.0.1', port: port, enabled: true));
      previous?.close();
      _setTorState(TorState.ready);
    } on Object {
      _torFailed(generation);
    }
  }

  /// Tor did not start, or stopped working: everything stays refused, and the
  /// screen says so. Never a direct connection instead.
  void _torFailed(int generation) {
    if (generation != _torGeneration) return;
    final previous = _transport;
    _transport = _ClosedTransport();
    previous?.close();
    _setTorState(TorState.failed);
  }

  /// Tries again after [TorState.failed].
  Future<void> retryTor() async {
    final config = _config;
    if (config == null || !config.tor || !config.enabled) return;
    _followTor(config);
  }

  Future<void> _stopTor() async {
    await _torFailures?.cancel();
    _torFailures = null;
    try {
      await _tor?.stop();
    } on Object {
      // Already stopped, or never got that far.
    }
  }

  void _setTorState(TorState state) {
    if (_torState == state) return;
    _torState = state;
    notifyListeners();
  }

  /// Logout clears account secrets, but must not change device routing.
  Future<void> persistAfterLogout() async {
    if (_config != null) await _write(jsonEncode(_config!.toJson()));
  }

  WebSocketChannel connect(Uri uri, {Iterable<String>? protocols}) =>
      transport.connect(uri, protocols: protocols);
  http.Client newClient() => _PolicyClient(this);

  /// Checks the actual Privio endpoint, without authentication or redirects.
  Future<void> test(ProxyConfig config, Uri baseUrl) async {
    config.validate();
    if (!config.enabled) throw StateError('Enable proxy for the test');
    if (config.tor) {
      // The running Tor client, the only way a Tor test can go.
      if (_torState != TorState.ready || !(_config?.tor ?? false)) {
        throw StateError('Tor is not connected yet');
      }
      final request = http.Request('GET', baseUrl.replace(path: '/v1/server',
        query: '', fragment: ''))..followRedirects = false;
      final response = await transport.client.send(request).timeout(const Duration(seconds: 60));
      await response.stream.drain<void>().timeout(const Duration(seconds: 60));
      if (response.statusCode != 200) throw StateError('Endpoint unreachable');
      return;
    }
    final temporary = _factory(config);
    try {
      final request = http.Request('GET', baseUrl.replace(path: '/v1/server',
        query: '', fragment: ''))..followRedirects = false;
      final response = await temporary.client.send(request).timeout(const Duration(seconds: 20));
      await response.stream.drain<void>().timeout(const Duration(seconds: 20));
      if (response.statusCode != 200) throw StateError('Endpoint unreachable');
    } finally { temporary.close(); }
  }
}

/// Refuses everything. Stands in while Tor is chosen but not ready, so that
/// nothing leaves the device outside Tor in the meantime.
class _ClosedTransport implements ProxyTransport {
  @override
  final http.Client client = _RefusingClient();
  @override
  WebSocketChannel connect(Uri uri, {Iterable<String>? protocols}) =>
      throw StateError('Tor is not connected yet');
  @override
  void close() {}
}

class _RefusingClient extends http.BaseClient {
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      Future.error(http.ClientException('Tor is not connected yet', request.url));
}

class _PolicyClient extends http.BaseClient {
  _PolicyClient(this.owner);
  final ProxyController owner;
  bool _closed = false;
  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (_closed) throw http.ClientException('Client is closed');
    return owner.transport.client.send(request);
  }
  @override
  void close() { _closed = true; }
}
