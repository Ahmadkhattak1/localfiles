import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'file_server.dart' show pinProof;
import 'protocol.dart';

class PeerException implements Exception {
  PeerException(this.status, this.message);
  final int status;
  final String message;
  bool get needsPin => status == 401;
  @override
  String toString() => message;
}

/// Raised when the user cancels a transfer.
class TransferCancelled implements Exception {}

/// Talks to another device's [FileServer].
class PeerClient {
  PeerClient(this.peer, {required this.clientName});

  final PeerInfo peer;
  final String clientName;
  String? token;

  final HttpClient _http = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5)
    ..idleTimeout = const Duration(seconds: 15);

  void close() => _http.close(force: true);

  /// Fetches /api/info from an address. Returns null if nothing answers.
  static Future<PeerInfo?> probe(
    String host,
    int port, {
    Duration timeout = const Duration(seconds: 2),
    bool manual = false,
  }) async {
    final http = HttpClient()..connectionTimeout = timeout;
    try {
      final req = await http
          .getUrl(Uri(scheme: 'http', host: host, port: port, path: '/api/info'))
          .timeout(timeout);
      final res = await req.close().timeout(timeout);
      if (res.statusCode != 200) return null;
      final j = jsonDecode(await utf8.decodeStream(res).timeout(timeout)) as Map<String, dynamic>;
      if (j['app'] != kAppId) return null;
      return PeerInfo.fromInfoJson(j, host, port, manual: manual);
    } catch (_) {
      return null;
    } finally {
      http.close(force: true);
    }
  }

  Future<dynamic> _call(
    String method,
    String path, {
    Map<String, String>? query,
    Object? body,
    bool auth = true,
  }) async {
    final req = await _http.openUrl(method, peer.uri(path, query));
    if (auth && token != null) req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    if (body != null) {
      req.headers.contentType = ContentType.json;
      req.write(jsonEncode(body));
    }
    final res = await req.close();
    final text = await utf8.decodeStream(res);
    final j = text.isEmpty ? null : jsonDecode(text);
    if (res.statusCode != 200) {
      throw PeerException(
        res.statusCode,
        (j is Map && j['error'] is String) ? j['error'] as String : 'Error ${res.statusCode}',
      );
    }
    return j;
  }

  /// Signs in with the PIN. Throws [PeerException] with status 401 if wrong.
  Future<void> login(String pin) async {
    final ch = await _call('GET', '/api/challenge', auth: false);
    final nonce = ch['nonce'] as String;
    final r = await _call(
      'POST',
      '/api/auth',
      body: {'nonce': nonce, 'proof': pinProof(pin, nonce), 'clientName': clientName},
      auth: false,
    );
    token = r['token'] as String;
  }

  Future<({List<RemoteRoot> roots, bool allowUploads})> roots() async {
    final j = await _call('GET', '/api/roots');
    return (
      roots: [for (final r in (j['roots'] as List)) RemoteRoot(r['id'] as String, r['name'] as String)],
      allowUploads: j['allowUploads'] as bool? ?? false,
    );
  }

  Future<List<RemoteEntry>> list(String root, String path) async {
    final j = await _call('GET', '/api/list', query: {'root': root, 'path': path});
    return [for (final e in (j['entries'] as List)) RemoteEntry.fromJson(e as Map<String, dynamic>)];
  }

  Future<({List<RemoteEntry> results, bool truncated})> search(String root, String path, String q) async {
    final j = await _call('GET', '/api/search', query: {'root': root, 'path': path, 'q': q});
    return (
      results: [for (final e in (j['results'] as List)) RemoteEntry.fromJson(e as Map<String, dynamic>)],
      truncated: j['truncated'] as bool? ?? false,
    );
  }

  Future<String> mkdir(String root, String path, String name) async {
    final j = await _call('POST', '/api/mkdir', query: {'root': root, 'path': path, 'name': name});
    return j['path'] as String;
  }

  /// Downloads a remote file to [destPath]. Writes to a temporary file first.
  Future<void> download(
    String root,
    String path,
    String destPath, {
    void Function(int done, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final req = await _http.getUrl(peer.uri('/api/file', {'root': root, 'path': path}));
    req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    final res = await req.close();
    if (res.statusCode != 200) {
      final text = await utf8.decodeStream(res);
      String msg = 'Error ${res.statusCode}';
      try {
        msg = (jsonDecode(text) as Map)['error'] as String;
      } catch (_) {}
      throw PeerException(res.statusCode, msg);
    }
    final total = res.contentLength;
    final part = File('$destPath.part');
    await part.parent.create(recursive: true);
    final sink = part.openWrite();
    var done = 0;
    try {
      await for (final chunk in res) {
        if (isCancelled?.call() ?? false) throw TransferCancelled();
        sink.add(chunk);
        done += chunk.length;
        onProgress?.call(done, total);
      }
      await sink.close();
      if (total >= 0 && done != total) throw PeerException(0, 'Connection lost during download');
      final dest = File(destPath);
      if (await dest.exists()) await dest.delete();
      await part.rename(destPath);
    } catch (_) {
      try {
        await sink.close();
      } catch (_) {}
      if (await part.exists()) await part.delete();
      rethrow;
    }
  }

  /// Uploads a local file into a remote folder. Returns the name it was saved as.
  Future<String> upload(
    String root,
    String dirPath,
    File file, {
    String? name,
    void Function(int done, int total)? onProgress,
    bool Function()? isCancelled,
  }) async {
    final total = await file.length();
    final req = await _http.putUrl(
      peer.uri('/api/upload', {'root': root, 'path': dirPath, 'name': name ?? p.basename(file.path)}),
    );
    req.headers.set(HttpHeaders.authorizationHeader, 'Bearer $token');
    req.headers.contentType = ContentType.binary;
    req.contentLength = total;
    var done = 0;
    await req.addStream(
      file.openRead().map((chunk) {
        if (isCancelled?.call() ?? false) throw TransferCancelled();
        done += chunk.length;
        onProgress?.call(done, total);
        return chunk;
      }),
    );
    final res = await req.close();
    final text = await utf8.decodeStream(res);
    final j = jsonDecode(text) as Map<String, dynamic>;
    if (res.statusCode != 200) throw PeerException(res.statusCode, j['error'] as String? ?? 'Upload failed');
    return j['name'] as String;
  }
}
