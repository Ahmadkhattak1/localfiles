import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import 'discovery.dart';
import 'file_server.dart';
import 'peer_client.dart';
import 'protocol.dart';
import 'settings.dart';

enum TransferDirection { download, upload }

enum TransferStatus { running, done, failed, cancelled }

class Transfer extends ChangeNotifier {
  Transfer({required this.name, required this.direction, required this.peerName, this.localPath});

  final String name;
  final TransferDirection direction;
  final String peerName;
  String? localPath;
  int done = 0;
  int total = -1;
  TransferStatus status = TransferStatus.running;
  String? error;
  bool cancelRequested = false;

  double? get fraction => total > 0 ? done / total : null;

  void progress(int d, int t) {
    done = d;
    total = t;
    notifyListeners();
  }

  void finish(TransferStatus s, [String? err]) {
    status = s;
    error = err;
    notifyListeners();
  }
}

/// Top-level app state: settings, the local server, discovery, transfers.
class AppState extends ChangeNotifier {
  AppState._(this.settings) : discovery = Discovery(selfId: settings.deviceId);

  final Settings settings;
  final Discovery discovery;
  FileServer? _server;
  final List<Transfer> transfers = [];
  final List<ServerActivity> activity = [];
  List<String> localAddresses = [];
  List<String> sharedFolders = [];
  String? serverError;

  static Future<AppState> create() async {
    final s = AppState._(await Settings.load());
    s.sharedFolders = s.settings.sharedFolders ?? await Settings.defaultSharedFolders();
    for (final m in s.settings.manualPeers) {
      unawaited(s.discovery.addManual(m));
    }
    unawaited(s.discovery.startBrowsing());
    if (s.settings.sharingEnabled) unawaited(s.startSharing());
    s.localAddresses = await Discovery.localAddresses();
    return s;
  }

  bool get sharing => _server?.running ?? false;
  int? get port => _server?.port;
  List<String> get connectedClients => _server?.connectedClients ?? [];

  List<SharedRoot> _roots() {
    final used = <String>{};
    final out = <SharedRoot>[];
    for (var i = 0; i < sharedFolders.length; i++) {
      final path = sharedFolders[i];
      var name = p.basename(path);
      if (name.isEmpty) name = path; // e.g. "C:\"
      if (Platform.isIOS && i == 0) name = 'LocalFiles (On My iPhone)';
      var unique = name;
      var n = 2;
      while (!used.add(unique)) {
        unique = '$name ($n)';
        n++;
      }
      out.add(SharedRoot(id: 'r$i', name: unique, path: path));
    }
    return out;
  }

  Future<void> startSharing() async {
    serverError = null;
    try {
      final server = _server ??= FileServer(
        deviceId: settings.deviceId,
        deviceName: settings.deviceName,
        platform: Settings.platformName,
        pin: settings.pin,
        roots: _roots(),
        allowUploads: settings.allowUploads,
        onActivity: (a) {
          activity.insert(0, a);
          if (activity.length > 100) activity.removeLast();
          notifyListeners();
        },
      );
      final port = await server.start();
      await discovery.announce(name: settings.deviceName, port: port);
      settings.sharingEnabled = true;
      localAddresses = await Discovery.localAddresses();
    } catch (e) {
      serverError = 'Could not start sharing: $e';
    }
    notifyListeners();
  }

  Future<void> stopSharing() async {
    await discovery.stopAnnouncing();
    await _server?.stop();
    _server = null;
    settings.sharingEnabled = false;
    notifyListeners();
  }

  Future<void> _restartAnnounce() async {
    if (sharing) await discovery.announce(name: settings.deviceName, port: port!);
  }

  void setDeviceName(String name) {
    settings.deviceName = name;
    _server?.deviceName = settings.deviceName;
    unawaited(_restartAnnounce());
    notifyListeners();
  }

  void setPin(String pin) {
    settings.pin = pin;
    _server?.pin = pin;
    notifyListeners();
  }

  void setAllowUploads(bool v) {
    settings.allowUploads = v;
    _server?.allowUploads = v;
    notifyListeners();
  }

  void setSharedFolders(List<String> folders) {
    sharedFolders = folders;
    settings.sharedFolders = folders;
    _server?.roots = _roots();
    notifyListeners();
  }

  Future<PeerInfo?> addManualPeer(String address) async {
    final info = await discovery.addManual(address);
    if (info != null) {
      final list = settings.manualPeers;
      if (!list.contains(address.trim())) settings.manualPeers = [...list, address.trim()];
    }
    return info;
  }

  void forgetManualPeer(PeerInfo peer) {
    settings.manualPeers = settings.manualPeers
        .where((a) => a != peer.address && a != peer.host && a != '${peer.host}:${peer.port}')
        .toList();
    discovery.remove(peer.id);
  }

  Transfer _newTransfer(String name, TransferDirection dir, String peerName, [String? local]) {
    final t = Transfer(name: name, direction: dir, peerName: peerName, localPath: local);
    transfers.insert(0, t);
    notifyListeners();
    return t;
  }

  void clearFinishedTransfers() {
    transfers.removeWhere((t) => t.status != TransferStatus.running);
    notifyListeners();
  }

  int get activeTransfers => transfers.where((t) => t.status == TransferStatus.running).length;

  Future<void> _run(Transfer t, Future<void> Function() job) async {
    try {
      await job();
      t.finish(TransferStatus.done);
    } on TransferCancelled {
      t.finish(TransferStatus.cancelled);
    } catch (e) {
      t.finish(t.cancelRequested ? TransferStatus.cancelled : TransferStatus.failed, '$e');
    }
    notifyListeners();
  }

  /// Picks a free local file name in [dir].
  static String freeLocalPath(String dir, String name) {
    var candidate = p.join(dir, name);
    final ext = p.extension(name);
    final base = p.basenameWithoutExtension(name);
    var i = 1;
    while (FileSystemEntity.typeSync(candidate) != FileSystemEntityType.notFound) {
      candidate = p.join(dir, '$base ($i)$ext');
      i++;
    }
    return candidate;
  }

  /// Downloads a remote file or folder into the downloads directory.
  Future<Transfer> download(PeerClient c, String root, RemoteEntry e) async {
    final dir = (await Settings.downloadsDir()).path;
    final dest = freeLocalPath(dir, e.name);
    final t = _newTransfer(e.isDir ? '${e.name}/' : e.name, TransferDirection.download, c.peer.name, dest);
    await _run(t, () async {
      if (!e.isDir) {
        await c.download(root, e.path, dest, onProgress: t.progress, isCancelled: () => t.cancelRequested);
        return;
      }
      // Folder: walk it and download every file, keeping the structure.
      final files = <RemoteEntry>[];
      final queue = [e.path];
      while (queue.isNotEmpty) {
        final dirPath = queue.removeAt(0);
        await Directory(p.join(dest, p.joinAll(_rel(e.path, dirPath)))).create(recursive: true);
        for (final x in await c.list(root, dirPath)) {
          x.isDir ? queue.add(x.path) : files.add(x);
        }
        if (t.cancelRequested) throw TransferCancelled();
      }
      final total = files.fold<int>(0, (s, f) => s + f.size);
      var before = 0;
      for (final f in files) {
        await c.download(
          root,
          f.path,
          p.join(dest, p.joinAll(_rel(e.path, f.path))),
          onProgress: (d, _) => t.progress(before + d, total),
          isCancelled: () => t.cancelRequested,
        );
        before += f.size;
      }
      t.progress(total, total);
    });
    return t;
  }

  static List<String> _rel(String base, String full) {
    final rest = full.length > base.length ? full.substring(base.length + 1) : '';
    return rest.split('/').where((s) => s.isNotEmpty).toList();
  }

  /// Uploads local files into a remote folder.
  Future<void> uploadFiles(PeerClient c, String root, String remoteDir, List<String> paths) async {
    await Future.wait(
      paths.map((path) async {
        final type = FileSystemEntity.typeSync(path);
        if (type == FileSystemEntityType.directory) return uploadFolder(c, root, remoteDir, path);
        final f = File(path);
        final t = _newTransfer(p.basename(path), TransferDirection.upload, c.peer.name, path);
        await _run(
          t,
          () => c.upload(root, remoteDir, f, onProgress: t.progress, isCancelled: () => t.cancelRequested),
        );
      }),
    );
  }

  /// Uploads a whole local folder (keeping its structure) into a remote folder.
  Future<void> uploadFolder(PeerClient c, String root, String remoteDir, String localDir) async {
    final name = p.basename(localDir);
    final t = _newTransfer('$name/', TransferDirection.upload, c.peer.name, localDir);
    await _run(t, () async {
      final top = await c.mkdirUnique(root, remoteDir, name);
      final files = <File>[];
      await for (final e in Directory(localDir).list(recursive: true, followLinks: false)) {
        if (e is File) files.add(e);
      }
      final total = files.fold<int>(0, (s, f) => s + f.lengthSync());
      final made = <String>{};
      var before = 0;
      for (final f in files) {
        final relParts = p
            .split(p.relative(p.dirname(f.path), from: localDir))
            .where((s) => s != '.')
            .toList();
        var remote = top;
        for (final part in relParts) {
          final next = joinRel(remote, part);
          if (made.add(next)) {
            try {
              await c.mkdir(root, remote, part);
            } catch (_) {
              /* already exists */
            }
          }
          remote = next;
        }
        final len = f.lengthSync();
        await c.upload(
          root,
          remote,
          f,
          onProgress: (d, _) => t.progress(before + d, total),
          isCancelled: () => t.cancelRequested,
        );
        before += len;
      }
      t.progress(total, total);
    });
  }
}

extension on PeerClient {
  Future<String> mkdirUnique(String root, String dir, String name) async {
    var candidate = name;
    for (var i = 1; i < 100; i++) {
      try {
        return await mkdir(root, dir, candidate);
      } catch (_) {
        candidate = '$name ($i)';
      }
    }
    return mkdir(root, dir, candidate);
  }
}
