import 'dart:io';

import 'disk_write_audit.dart' show attributeModule;

/// One recorded outbound network attempt during an audit run.
class RecordedNetworkCall {
  final String destination;
  final String stackTrace;

  const RecordedNetworkCall({
    required this.destination,
    required this.stackTrace,
  });

  /// Same module-attribution logic as [RecordedWrite] — see
  /// [attributeModule] (the shared audited-module list lives in
  /// disk_write_audit.dart).
  String? get attributedModule => attributeModule(stackTrace);
}

/// Records every outbound `dart:io` HttpClient request inside an
/// [HttpOverrides.runZoned] block. The pipeline must run without
/// any outgoing request from the audited module paths.
///
/// Coverage scope (Dart-only):
///   - `HttpClient().getUrl(uri)`, `postUrl`, `openUrl`, `headUrl`, etc.
///   - Anything that internally constructs an `HttpClient` and dispatches.
///
/// Out of scope (must be covered separately):
///   - Native plugin network calls (platform-channel-side HTTP).
///   - Other transport layers (Dio with its own adapter — none in use).
final class NetworkAudit extends HttpOverrides {
  final List<RecordedNetworkCall> calls = [];

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return _AuditedHttpClient(super.createHttpClient(context), this);
  }

  /// Calls attributed to an audited module path. Any non-empty list is
  /// a violation of the no-network invariant.
  List<RecordedNetworkCall> get violations =>
      calls.where((c) => c.attributedModule != null).toList();

  void _record(Uri uri) {
    calls.add(RecordedNetworkCall(
      destination: uri.toString(),
      stackTrace: StackTrace.current.toString(),
    ));
  }
}

class _AuditedHttpClient implements HttpClient {
  final HttpClient _delegate;
  final NetworkAudit _audit;

  _AuditedHttpClient(this._delegate, this._audit);

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    _audit._record(url);
    return _delegate.openUrl(method, url);
  }

  @override
  Future<HttpClientRequest> getUrl(Uri url) {
    _audit._record(url);
    return _delegate.getUrl(url);
  }

  @override
  Future<HttpClientRequest> postUrl(Uri url) {
    _audit._record(url);
    return _delegate.postUrl(url);
  }

  @override
  Future<HttpClientRequest> putUrl(Uri url) {
    _audit._record(url);
    return _delegate.putUrl(url);
  }

  @override
  Future<HttpClientRequest> deleteUrl(Uri url) {
    _audit._record(url);
    return _delegate.deleteUrl(url);
  }

  @override
  Future<HttpClientRequest> headUrl(Uri url) {
    _audit._record(url);
    return _delegate.headUrl(url);
  }

  @override
  Future<HttpClientRequest> patchUrl(Uri url) {
    _audit._record(url);
    return _delegate.patchUrl(url);
  }

  @override
  void close({bool force = false}) => _delegate.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) {
    throw UnsupportedError(
      'NetworkAudit._AuditedHttpClient does not implement '
      'HttpClient.${invocation.memberName}; extend the audit if you '
      'need that surface.',
    );
  }
}
