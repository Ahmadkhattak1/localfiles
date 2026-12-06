import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'protocol.dart';

/// A folder on this device that peers may browse.
class SharedRoot {
  SharedRoot({required this.id, required this.name, required this.path});
  final String id;
  final String name;
  final String path;
}

/// Something a peer did, shown in the host's activity log.
class ServerActivity {
  ServerActivity(this.message) : time = DateTime.now();
  final String message;
  final DateTime time;
}

class _Session {
  _Session(this.clientName, this.address);
  final String clientName;
  final String address;
  DateTime lastSeen = DateTime.now();
}

class _HttpError implements Exception {
  _HttpError(this.status, this.message);
  final int status;
  final String message;
}

/// Computes the PIN proof a client must send for a given server nonce.
String pinProof(String pin, String nonce) =>
    Hmac(sha256, utf8.encode(pin)).convert(utf8.encode(nonce)).toString();

String _randomToken(int bytes) {
  final r = Random.secure();
  return base64Url.encode(List<int>.generate(bytes, (_) => r.nextInt(256))).replaceAll('=', '');
}

/// The HTTP server that exposes this device's shared folders to peers.
///
/// Pure dart:io so it can be unit tested without Flutter.
class FileServer {
  FileServer({
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required String pin,
    required List<SharedRoot> roots,
    this.allowUploads = true,
    this.onActivity,
  }) : _pin = pin, // ignore: prefer_initializing_formals
       _roots = roots;

  final String deviceId;
  String deviceName;
  final String platform;
  bool allowUploads;
  void Function(ServerActivity)? onActivity;

  String _pin;
  List<SharedRoot> _roots;
  HttpServer? _server;

  final Map<String, DateTime> _nonces = {};
  final Map<String, _Session> _sessions = {};
  final Map<String, int> _failures = {};
  final Map<String, DateTime> _lockedUntil = {};

  int? get port => _server?.port;
  bool get running => _server != null;

  /// Names of peers that have signed in with the PIN.
  List<String> get connectedClients =>
      _sessions.values.map((s) => '${s.clientName} (${s.address})').toSet().toList();

  set pin(String value) {
    if (value != _pin) {
      _pin = value;
      _sessions.clear(); // a new PIN signs everybody out
    }
  }

  set roots(List<SharedRoot> value) => _roots = value;

  Future<int> start({int port = kDefaultPort}) async {
    if (_server != null) return _server!.port;
    HttpServer server;
    try {
      server = await HttpServer.bind(InternetAddress.anyIPv4, port, shared: false);
    } on SocketException {
      // Preferred port is busy (e.g. another copy running): take any free one.
      server = await HttpServer.bind(InternetAddress.anyIPv4, 0);
    }
    server.idleTimeout = const Duration(seconds: 30);
    _server = server;
    server.listen(_handle, onError: (_) {});
    return server.port;
  }

  Future<void> stop() async {
    final s = _server;
    _server = null;
    _sessions.clear();
    await s?.close(force: true);
  }

  void _log(String msg) => onActivity?.call(ServerActivity(msg));

  Future<void> _handle(HttpRequest req) async {
    final res = req.response;
    res.headers.set('Cache-Control', 'no-store');
    try {
      final path = req.uri.path;
      switch ((req.method, path)) {
        case ('GET', '/api/info'):
          return await _json(res, {
            'app': kAppId,
            'protocol': kProtocolVersion,
            'id': deviceId,
            'name': deviceName,
            'platform': platform,
          });
        case ('GET', '/api/challenge'):
          return await _challenge(res);
        case ('POST', '/api/auth'):
          return await _auth(req);
      }

      final session = _authorize(req);
      final q = req.uri.queryParameters;
      switch ((req.method, path)) {
        case ('GET', '/api/roots'):
          return await _json(res, {
            'roots': [
              for (final r in _roots) {'id': r.id, 'name': r.name},
            ],
            'allowUploads': allowUploads,
          });
        case ('GET', '/api/list'):
          return await _list(res, q);
        case ('GET', '/api/search'):
          return await _search(res, q);
        case ('GET', '/api/file'):
          return await _download(req, session, q);
        case ('PUT', '/api/upload'):
          return await _upload(req, session, q);
        case ('POST', '/api/mkdir'):
          return await _mkdir(res, session, q);
        case ('POST', '/api/logout'):
          _sessions.removeWhere((_, s) => identical(s, session));
          return await _json(res, {'ok': true});
      }
      throw _HttpError(404, 'Not found');
    } on _HttpError catch (e) {
      await _error(res, e.status, e.message);
    } on FileSystemException catch (e) {
      final denied = e.osError?.errorCode == 13 || e.osError?.errorCode == 1 || e.osError?.errorCode == 5;
      await _error(res, denied ? 403 : 500, denied ? 'Permission denied' : e.message);
    } catch (e) {
      await _error(res, 500, '$e');
    }
  }

  Future<void> _json(HttpResponse res, Object body, [int status = 200]) async {
    res.statusCode = status;
    res.headers.contentType = ContentType.json;
    res.write(jsonEncode(body));
    await res.close();
  }

  Future<void> _error(HttpResponse res, int status, String message) async {
    try {
      await _json(res, {'error': message}, status);
    } catch (_) {
      // Headers already sent (e.g. failure mid-download); just drop the connection.
      try {
        await res.close();
      } catch (_) {}
    }
  }

  // ---- auth ---------------------------------------------------------------

  Future<void> _challenge(HttpResponse res) {
    final now = DateTime.now();
    _nonces.removeWhere((_, t) => now.difference(t) > const Duration(minutes: 2));
    final nonce = _randomToken(16);
    _nonces[nonce] = now;
    return _json(res, {'nonce': nonce});
  }

  Future<void> _auth(HttpRequest req) async {
    final ip = req.connectionInfo?.remoteAddress.address ?? '?';
    final locked = _lockedUntil[ip];
    if (locked != null && DateTime.now().isBefore(locked)) {
      final secs = locked.difference(DateTime.now()).inSeconds + 1;
      throw _HttpError(429, 'Too many wrong PINs. Try again in $secs s.');
    }
    final body = jsonDecode(await utf8.decodeStream(req)) as Map<String, dynamic>;
    final nonce = body['nonce'] as String? ?? '';
    final proof = body['proof'] as String? ?? '';
    final clientName = (body['clientName'] as String?)?.trim();
    if (_nonces.remove(nonce) == null) throw _HttpError(400, 'Challenge expired, try again');
    if (!_constantTimeEquals(proof, pinProof(_pin, nonce))) {
      final n = (_failures[ip] ?? 0) + 1;
      _failures[ip] = n;
      if (n >= 5) {
        _lockedUntil[ip] = DateTime.now().add(Duration(seconds: 30 * (n - 4)));
      }
      _log('Wrong PIN from ${clientName ?? ip}');
      throw _HttpError(401, 'Wrong PIN');
    }
    _failures.remove(ip);
    final token = _randomToken(32);
    _sessions[token] = _Session((clientName == null || clientName.isEmpty) ? ip : clientName, ip);
    _log('${_sessions[token]!.clientName} connected');
    return _json(req.response, {'token': token});
  }

  _Session _authorize(HttpRequest req) {
    var token = req.headers.value(HttpHeaders.authorizationHeader);
    if (token != null && token.startsWith('Bearer ')) {
      token = token.substring(7);
    } else {
      token = req.uri.queryParameters['t'];
    }
    final s = token == null ? null : _sessions[token];
    if (s == null) throw _HttpError(401, 'PIN required');
    s.lastSeen = DateTime.now();
    return s;
  }

  static bool _constantTimeEquals(String a, String b) {
    if (a.length != b.length) return false;
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }

  // ---- path safety --------------------------------------------------------

  SharedRoot _root(Map<String, String> q) {
    final id = q['root'];
    for (final r in _roots) {
      if (r.id == id) return r;
    }
    throw _HttpError(404, 'Shared folder not found');
  }

  /// Turns a client relative path into an absolute path inside [root],
  /// refusing anything that would escape it.
  Future<String> _resolve(SharedRoot root, String rel, {bool mustExist = true}) async {
    final parts = rel.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty).toList();
    for (final s in parts) {
      if (s == '.' || s == '..' || s.contains('\u0000') || (Platform.isWindows && s.contains(':'))) {
        throw _HttpError(400, 'Invalid path');
      }
    }
    final abs = p.joinAll([root.path, ...parts]);
    final rootReal = await _real(root.path);
    // Check the deepest existing ancestor so symlinks can't lead outside.
    var probe = abs;
    while (!await FileSystemEntity.isDirectory(probe) && !await FileSystemEntity.isFile(probe)) {
      if (mustExist) throw _HttpError(404, 'Not found');
      final parent = p.dirname(probe);
      if (parent == probe) break;
      probe = parent;
    }
    final real = await _real(probe);
    if (!(p.equals(real, rootReal) || p.isWithin(rootReal, real))) {
      throw _HttpError(403, 'Outside shared folder');
    }
    return abs;
  }

  Future<String> _real(String path) async {
    try {
      return await Directory(path).resolveSymbolicLinks();
    } on FileSystemException {
      return p.normalize(path);
    }
  }

  String _relOf(SharedRoot root, String abs) =>
      p.split(p.relative(abs, from: root.path)).join('/').replaceAll(RegExp(r'^\.$'), '');

  Future<RemoteEntry?> _entry(SharedRoot root, FileSystemEntity e) async {
    try {
      final st = await e.stat();
      final isDir = st.type == FileSystemEntityType.directory;
      if (!isDir && st.type != FileSystemEntityType.file) return null;
      return RemoteEntry(
        name: p.basename(e.path),
        path: _relOf(root, e.path),
        isDir: isDir,
        size: isDir ? 0 : st.size,
        modified: st.modified,
      );
    } catch (_) {
      return null;
    }
  }

  // ---- file operations ----------------------------------------------------

  Future<void> _list(HttpResponse res, Map<String, String> q) async {
    final root = _root(q);
    final abs = await _resolve(root, q['path'] ?? '');
    final dir = Directory(abs);
    if (!await dir.exists()) throw _HttpError(404, 'Not a folder');
    final entries = <RemoteEntry>[];
    await for (final e in dir.list(followLinks: true).handleError((_) {})) {
      final r = await _entry(root, e);
      if (r != null) entries.add(r);
    }
    return _json(res, {'entries': entries.map((e) => e.toJson()).toList()});
  }

  static const _skipDirs = {'node_modules', r'$RECYCLE.BIN', 'System Volume Information'};

  Future<void> _search(HttpResponse res, Map<String, String> q) async {
    final root = _root(q);
    final start = await _resolve(root, q['path'] ?? '');
    final term = (q['q'] ?? '').trim().toLowerCase();
    if (term.isEmpty) throw _HttpError(400, 'Empty search');
    final limit = int.tryParse(q['limit'] ?? '') ?? 300;
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    final results = <RemoteEntry>[];
    final queue = <String>[start];
    var truncated = false;
    outer:
    while (queue.isNotEmpty) {
      final dir = queue.removeAt(0);
      try {
        await for (final e in Directory(dir).list(followLinks: false).handleError((_) {})) {
          final name = p.basename(e.path);
          final isDir = e is Directory;
          if (name.toLowerCase().contains(term)) {
            final r = await _entry(root, e);
            if (r != null) results.add(r);
          }
          if (isDir && !name.startsWith('.') && !_skipDirs.contains(name)) queue.add(e.path);
          if (results.length >= limit || DateTime.now().isAfter(deadline)) {
            truncated = true;
            break outer;
          }
        }
      } catch (_) {
        // unreadable folder: skip
      }
    }
    return _json(res, {'results': results.map((e) => e.toJson()).toList(), 'truncated': truncated});
  }

  Future<void> _download(HttpRequest req, _Session s, Map<String, String> q) async {
    final root = _root(q);
    final abs = await _resolve(root, q['path'] ?? '');
    final file = File(abs);
    if (!await file.exists()) throw _HttpError(404, 'Not a file');
    final len = await file.length();
    final res = req.response;
    res.headers.contentType = ContentType.binary;
    res.headers.contentLength = len;
    res.headers.set(
      'Content-Disposition',
      "attachment; filename*=UTF-8''${Uri.encodeComponent(p.basename(abs))}",
    );
    _log('${s.clientName} is downloading ${p.basename(abs)}');
    await res.addStream(file.openRead());
    await res.close();
  }

  Future<void> _upload(HttpRequest req, _Session s, Map<String, String> q) async {
    if (!allowUploads) throw _HttpError(403, 'This device does not accept uploads');
    final root = _root(q);
    final name = (q['name'] ?? '').trim();
    if (name.isEmpty || name.contains(RegExp(r'[/\\\u0000]')) || name == '.' || name == '..') {
      throw _HttpError(400, 'Invalid file name');
    }
    final dirAbs = await _resolve(root, q['path'] ?? '');
    if (!await Directory(dirAbs).exists()) throw _HttpError(404, 'Folder not found');
    final target = await _freeName(dirAbs, name);
    final part = File(p.join(dirAbs, '.${p.basename(target)}.localfiles-part'));
    final sink = part.openWrite();
    try {
      await sink.addStream(req);
      await sink.close();
      final expected = req.contentLength;
      if (expected >= 0 && await part.length() != expected) {
        throw _HttpError(400, 'Upload incomplete');
      }
      await part.rename(target);
    } catch (e) {
      try {
        await sink.close();
      } catch (_) {}
      if (await part.exists()) await part.delete();
      rethrow;
    }
    _log('${s.clientName} sent you ${p.basename(target)}');
    return _json(req.response, {'name': p.basename(target), 'path': _relOf(root, target)});
  }

  Future<void> _mkdir(HttpResponse res, _Session s, Map<String, String> q) async {
    if (!allowUploads) throw _HttpError(403, 'This device does not accept uploads');
    final root = _root(q);
    final name = (q['name'] ?? '').trim();
    if (name.isEmpty || name.contains(RegExp(r'[/\\\u0000]')) || name == '.' || name == '..') {
      throw _HttpError(400, 'Invalid folder name');
    }
    final dirAbs = await _resolve(root, q['path'] ?? '');
    final target = p.join(dirAbs, name);
    if (await FileSystemEntity.type(target) != FileSystemEntityType.notFound) {
      throw _HttpError(409, 'Already exists');
    }
    await Directory(target).create();
    return _json(res, {'path': _relOf(root, target)});
  }

  /// Returns a path in [dir] for [name] that doesn't exist yet: "a.txt", "a (1).txt", ...
  static Future<String> _freeName(String dir, String name) async {
    final ext = p.extension(name);
    final base = p.basenameWithoutExtension(name);
    var candidate = p.join(dir, name);
    var i = 1;
    while (await FileSystemEntity.type(candidate) != FileSystemEntityType.notFound) {
      candidate = p.join(dir, '$base ($i)$ext');
      i++;
    }
    return candidate;
  }
}
