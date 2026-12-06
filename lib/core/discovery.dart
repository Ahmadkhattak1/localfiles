import 'dart:async';
import 'dart:io';

import 'package:bonsoir/bonsoir.dart';
import 'package:flutter/foundation.dart';

import 'peer_client.dart';
import 'protocol.dart';

/// Finds other LocalFiles devices on the LAN (Bonjour/mDNS, plus an optional
/// subnet scan and manual addresses) and announces this one.
class Discovery extends ChangeNotifier {
  Discovery({required this.selfId});

  final String selfId;
  final Map<String, PeerInfo> _peers = {}; // by device id
  final Map<String, String> _mdnsNameToId = {};

  BonsoirDiscovery? _discovery;
  BonsoirBroadcast? _broadcast;
  StreamSubscription? _sub;
  bool scanning = false;
  String? lastError;

  List<PeerInfo> get peers =>
      _peers.values.toList()..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));

  void _add(PeerInfo info) {
    if (info.id == selfId) return;
    final existing = _peers[info.id];
    // Keep a manual address if mDNS later finds the same device.
    _peers[info.id] = existing != null && existing.manual && !info.manual ? existing : info;
    notifyListeners();
  }

  void remove(String id) {
    _peers.remove(id);
    notifyListeners();
  }

  Future<void> startBrowsing() async {
    if (_discovery != null) return;
    try {
      final d = BonsoirDiscovery(type: kServiceType);
      await d.initialize();
      _sub = d.eventStream?.listen((event) async {
        switch (event) {
          case BonsoirDiscoveryServiceFoundEvent():
            event.service.resolve(d.serviceResolver);
          case BonsoirDiscoveryServiceResolvedEvent():
          case BonsoirDiscoveryServiceUpdatedEvent():
            await _onResolved(event.service!);
          case BonsoirDiscoveryServiceLostEvent():
            final id = _mdnsNameToId.remove(event.service.name);
            if (id != null && !(_peers[id]?.manual ?? true)) remove(id);
          default:
            break;
        }
      });
      await d.start();
      _discovery = d;
    } catch (e) {
      lastError = 'Automatic discovery unavailable: $e';
      notifyListeners();
    }
  }

  Future<void> _onResolved(BonsoirService s) async {
    if (s.attributes['id'] == selfId) return;
    // Prefer IPv4: simpler, and what every platform here can reach.
    final addrs = [...s.hostAddresses]..sort((a, b) => (a.contains(':') ? 1 : 0) - (b.contains(':') ? 1 : 0));
    if (addrs.isEmpty && s.hostname != null) addrs.add(s.hostname!);
    for (final a in addrs) {
      final host = a.split('%').first; // strip IPv6 zone
      final info = await PeerClient.probe(host, s.port);
      if (info != null) {
        _mdnsNameToId[s.name] = info.id;
        _add(info);
        return;
      }
    }
  }

  Future<void> refresh() async {
    await stopBrowsing();
    _peers.removeWhere((_, p) => !p.manual);
    notifyListeners();
    await startBrowsing();
  }

  Future<void> stopBrowsing() async {
    await _sub?.cancel();
    _sub = null;
    try {
      await _discovery?.stop();
    } catch (_) {}
    _discovery = null;
  }

  Future<void> announce({required String name, required int port}) async {
    await stopAnnouncing();
    try {
      final b = BonsoirBroadcast(
        service: BonsoirService(name: name, type: kServiceType, port: port, attributes: {'id': selfId}),
      );
      await b.initialize();
      await b.start();
      _broadcast = b;
    } catch (e) {
      lastError = 'Could not announce this device: $e';
      notifyListeners();
    }
  }

  Future<void> stopAnnouncing() async {
    try {
      await _broadcast?.stop();
    } catch (_) {}
    _broadcast = null;
  }

  /// Adds a device by "host" or "host:port". Returns the device or null.
  Future<PeerInfo?> addManual(String address) async {
    var host = address.trim();
    var port = kDefaultPort;
    final m = RegExp(r'^(.*):(\d+)$').firstMatch(host);
    if (m != null && !host.startsWith('[') && host.split(':').length == 2) {
      host = m.group(1)!;
      port = int.parse(m.group(2)!);
    }
    final info = await PeerClient.probe(host, port, manual: true);
    if (info != null) _add(info);
    return info;
  }

  /// Fallback for networks where mDNS is blocked: tries every address in the
  /// local /24 subnets on the default port.
  Future<int> scanSubnet() async {
    if (scanning) return 0;
    scanning = true;
    notifyListeners();
    var found = 0;
    try {
      final hosts = <String>[];
      for (final ni in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
        for (final a in ni.addresses) {
          final parts = a.address.split('.');
          if (a.isLoopback || parts.length != 4) continue;
          final prefix = parts.take(3).join('.');
          for (var i = 1; i < 255; i++) {
            final h = '$prefix.$i';
            if (h != a.address) hosts.add(h);
          }
        }
      }
      const batch = 64;
      for (var i = 0; i < hosts.length; i += batch) {
        final chunk = hosts.sublist(i, i + batch > hosts.length ? hosts.length : i + batch);
        final results = await Future.wait(
          chunk.map((h) => PeerClient.probe(h, kDefaultPort, timeout: const Duration(milliseconds: 800))),
        );
        for (final r in results) {
          if (r != null && r.id != selfId) {
            _add(r);
            found++;
          }
        }
      }
    } finally {
      scanning = false;
      notifyListeners();
    }
    return found;
  }

  /// This device's LAN IPv4 addresses, for showing to the user.
  static Future<List<String>> localAddresses() async {
    final out = <String>[];
    try {
      for (final ni in await NetworkInterface.list(type: InternetAddressType.IPv4)) {
        for (final a in ni.addresses) {
          if (!a.isLoopback && !a.isLinkLocal) out.add(a.address);
        }
      }
    } catch (_) {}
    return out;
  }
}
