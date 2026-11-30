import 'dart:io';

/// How a request to [url] reaches it: `DIRECT`, or `PROXY host:port`, in
/// the form [HttpClient.findProxy] takes.
typedef ChoosesProxy = String Function(Uri url);

/// Every request goes straight to its host. dart:io's own default reads
/// `http_proxy` and `https_proxy` from the environment, which would let
/// whatever starts the driver route its tokens.
String connectDirectly(Uri url) => 'DIRECT';

/// An [HttpClient] whose every request goes the way [proxy] chooses.
HttpClient httpClientChoosingProxy(ChoosesProxy proxy) =>
    HttpClient()..findProxy = proxy;
