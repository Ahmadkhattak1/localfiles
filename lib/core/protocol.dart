/// Shared constants and small data types for the LocalFiles wire protocol.
library;

const String kAppId = 'localfiles';
const int kProtocolVersion = 1;
const int kDefaultPort = 47862;
const String kServiceType = '_localfiles._tcp';

/// A device seen on the network (or added by hand).
class PeerInfo {
  PeerInfo({
    required this.id,
    required this.name,
    required this.platform,
    required this.host,
    required this.port,
    this.manual = false,
  });

  final String id;
  final String name;
  final String platform;
  final String host;
  final int port;
  final bool manual;

  Uri uri(String path, [Map<String, String>? query]) =>
      Uri(scheme: 'http', host: host, port: port, path: path, queryParameters: query);

  String get address => host.contains(':') ? '[$host]:$port' : '$host:$port';

  factory PeerInfo.fromInfoJson(Map<String, dynamic> j, String host, int port, {bool manual = false}) =>
      PeerInfo(
        id: j['id'] as String,
        name: j['name'] as String,
        platform: (j['platform'] as String?) ?? 'unknown',
        host: host,
        port: port,
        manual: manual,
      );
}

/// One entry in a directory listing or search result.
class RemoteEntry {
  RemoteEntry({
    required this.name,
    required this.path,
    required this.isDir,
    required this.size,
    required this.modified,
  });

  final String name;

  /// Path relative to the shared root, '/'-separated, no leading slash.
  final String path;
  final bool isDir;
  final int size;
  final DateTime? modified;

  bool get hidden => name.startsWith('.');

  Map<String, dynamic> toJson() => {
    'name': name,
    'path': path,
    'dir': isDir,
    'size': size,
    'mtime': modified?.millisecondsSinceEpoch,
  };

  factory RemoteEntry.fromJson(Map<String, dynamic> j) => RemoteEntry(
    name: j['name'] as String,
    path: j['path'] as String,
    isDir: j['dir'] as bool,
    size: (j['size'] as num?)?.toInt() ?? 0,
    modified: j['mtime'] == null ? null : DateTime.fromMillisecondsSinceEpoch((j['mtime'] as num).toInt()),
  );
}

class RemoteRoot {
  RemoteRoot(this.id, this.name);
  final String id;
  final String name;
}

/// Joins two '/'-separated relative paths.
String joinRel(String a, String b) {
  if (a.isEmpty) return b;
  if (b.isEmpty) return a;
  return '$a/$b';
}

String parentRel(String p) {
  final i = p.lastIndexOf('/');
  return i < 0 ? '' : p.substring(0, i);
}

String formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  const units = ['KB', 'MB', 'GB', 'TB'];
  double v = bytes / 1024;
  var u = 0;
  while (v >= 1024 && u < units.length - 1) {
    v /= 1024;
    u++;
  }
  return '${v.toStringAsFixed(v < 10 ? 1 : 0)} ${units[u]}';
}
