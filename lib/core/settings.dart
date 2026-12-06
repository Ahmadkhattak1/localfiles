import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Persistent user settings.
class Settings {
  Settings._(this._prefs);
  final SharedPreferences _prefs;

  static Future<Settings> load() async => Settings._(await SharedPreferences.getInstance());

  static String get platformName {
    if (Platform.isMacOS) return 'macos';
    if (Platform.isWindows) return 'windows';
    if (Platform.isIOS) return 'ios';
    if (Platform.isAndroid) return 'android';
    if (Platform.isLinux) return 'linux';
    return 'unknown';
  }

  static bool get isMobile => Platform.isIOS || Platform.isAndroid;

  String get deviceId {
    var id = _prefs.getString('deviceId');
    if (id == null) {
      final r = Random.secure();
      id = List.generate(12, (_) => r.nextInt(16).toRadixString(16)).join();
      _prefs.setString('deviceId', id);
    }
    return id;
  }

  String get deviceName {
    final saved = _prefs.getString('deviceName');
    if (saved != null && saved.trim().isNotEmpty) return saved;
    var host = Platform.localHostname.replaceAll(RegExp(r'\.local$'), '');
    if (host.isEmpty || host == 'localhost') {
      host = switch (platformName) {
        'ios' => 'iPhone',
        'android' => 'Android phone',
        'macos' => 'Mac',
        'windows' => 'Windows PC',
        _ => 'Device',
      };
    }
    return host;
  }

  set deviceName(String v) => _prefs.setString('deviceName', v.trim());

  String get pin {
    var pin = _prefs.getString('pin');
    if (pin == null) {
      final r = Random.secure();
      pin = List.generate(6, (_) => r.nextInt(10)).join();
      _prefs.setString('pin', pin);
    }
    return pin;
  }

  set pin(String v) => _prefs.setString('pin', v);

  bool get sharingEnabled => _prefs.getBool('sharing') ?? false;
  set sharingEnabled(bool v) => _prefs.setBool('sharing', v);

  bool get allowUploads => _prefs.getBool('allowUploads') ?? true;
  set allowUploads(bool v) => _prefs.setBool('allowUploads', v);

  bool get showHidden => _prefs.getBool('showHidden') ?? false;
  set showHidden(bool v) => _prefs.setBool('showHidden', v);

  /// Folders shared on desktop. Null means "not chosen yet" (use defaults).
  List<String>? get sharedFolders => _prefs.getStringList('sharedFolders');
  set sharedFolders(List<String>? v) =>
      v == null ? _prefs.remove('sharedFolders') : _prefs.setStringList('sharedFolders', v);

  /// Peers added by IP address, as "host:port".
  List<String> get manualPeers => _prefs.getStringList('manualPeers') ?? [];
  set manualPeers(List<String> v) => _prefs.setStringList('manualPeers', v);

  /// PINs the user chose to remember, by peer device id.
  Map<String, String> get savedPins {
    final s = _prefs.getString('savedPins');
    return s == null ? {} : Map<String, String>.from(jsonDecode(s) as Map);
  }

  void savePin(String peerId, String? pin) {
    final m = savedPins;
    if (pin == null) {
      m.remove(peerId);
    } else {
      m[peerId] = pin;
    }
    _prefs.setString('savedPins', jsonEncode(m));
  }

  /// Where downloaded files are saved.
  static Future<Directory> downloadsDir() async {
    Directory d;
    if (Platform.isIOS) {
      d = Directory(p.join((await getApplicationDocumentsDirectory()).path, 'Received'));
    } else if (Platform.isAndroid) {
      final ext = await getExternalStorageDirectory();
      d = Directory(p.join((ext ?? await getApplicationDocumentsDirectory()).path, 'Received'));
    } else {
      final dl = await getDownloadsDirectory();
      d =
          dl ??
          Directory(
            p.join(Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '.', 'Downloads'),
          );
    }
    await d.create(recursive: true);
    return d;
  }

  /// Default folders to share when the user hasn't picked any.
  static Future<List<String>> defaultSharedFolders() async {
    if (Platform.isIOS) {
      return [(await getApplicationDocumentsDirectory()).path];
    }
    if (Platform.isAndroid) {
      final ext = await getExternalStorageDirectory();
      return [(ext ?? await getApplicationDocumentsDirectory()).path];
    }
    final home = Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
    return [?home];
  }
}
