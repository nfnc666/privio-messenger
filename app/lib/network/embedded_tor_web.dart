import 'embedded_tor.dart';

/// Browsers manage their own network; the proxy settings are hidden there.
EmbeddedTor create() => throw UnsupportedError('Tor is not available in a browser');
