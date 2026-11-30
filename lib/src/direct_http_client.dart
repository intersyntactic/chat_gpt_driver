import 'dart:io';

/// An [HttpClient] that sends every request straight to its host. dart:io's
/// own default reads `http_proxy` and `https_proxy` from the environment,
/// which would let whatever starts the driver route its tokens.
HttpClient directHttpClient() => HttpClient()..findProxy = _direct;

String _direct(Uri url) => 'DIRECT';
