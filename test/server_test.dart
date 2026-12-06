import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:localfiles/core/file_server.dart';
import 'package:localfiles/core/peer_client.dart';
import 'package:localfiles/core/protocol.dart';
import 'package:path/path.dart' as p;

void main() {
  late Directory tmp;
  late Directory shared;
  late FileServer server;
  late PeerInfo peer;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('lf');
    shared = await Directory(p.join(tmp.path, 'shared')).create();
    await File(p.join(shared.path, 'hello.txt')).writeAsString('hello world');
    await Directory(p.join(shared.path, 'docs', 'deep')).create(recursive: true);
    await File(p.join(shared.path, 'docs', 'deep', 'Report Final.pdf')).writeAsBytes(List.filled(300000, 7));
    await File(p.join(tmp.path, 'secret.txt')).writeAsString('nope');
    server = FileServer(
      deviceId: 'dev-1',
      deviceName: 'Test Mac',
      platform: 'macos',
      pin: '1234',
      roots: [SharedRoot(id: 'r0', name: 'Shared', path: shared.path)],
    );
    final port = await server.start(port: 0);
    peer = PeerInfo(id: 'dev-1', name: 'Test Mac', platform: 'macos', host: '127.0.0.1', port: port);
  });

  tearDown(() async {
    await server.stop();
    await tmp.delete(recursive: true);
  });

  test('probe returns device info', () async {
    final info = await PeerClient.probe('127.0.0.1', peer.port);
    expect(info?.name, 'Test Mac');
    expect(info?.id, 'dev-1');
  });

  test('requires a PIN and rejects a wrong one', () async {
    final c = PeerClient(peer, clientName: 'Win');
    expect(() => c.roots(), throwsA(isA<PeerException>().having((e) => e.status, 'status', 401)));
    expect(() => c.login('0000'), throwsA(isA<PeerException>().having((e) => e.status, 'status', 401)));
    await c.login('1234');
    final r = await c.roots();
    expect(r.roots.single.name, 'Shared');
    c.close();
  });

  test('locks out after repeated wrong PINs', () async {
    final c = PeerClient(peer, clientName: 'Attacker');
    for (var i = 0; i < 5; i++) {
      await expectLater(c.login('9999'), throwsA(isA<PeerException>()));
    }
    await expectLater(c.login('1234'), throwsA(isA<PeerException>().having((e) => e.status, 'status', 429)));
    c.close();
  });

  test('lists, searches, downloads and uploads', () async {
    final c = PeerClient(peer, clientName: 'Win');
    await c.login('1234');
    final top = await c.list('r0', '');
    expect(top.map((e) => e.name).toSet(), {'hello.txt', 'docs'});
    final deep = await c.list('r0', 'docs/deep');
    expect(deep.single.path, 'docs/deep/Report Final.pdf');
    expect(deep.single.size, 300000);

    final s = await c.search('r0', '', 'report');
    expect(s.results.single.path, 'docs/deep/Report Final.pdf');

    final dest = p.join(tmp.path, 'out', 'r.pdf');
    var last = 0;
    await c.download('r0', 'docs/deep/Report Final.pdf', dest, onProgress: (d, t) => last = d);
    expect(await File(dest).length(), 300000);
    expect(last, 300000);

    final up = File(p.join(tmp.path, 'up.bin'))..writeAsBytesSync(List.filled(123456, 1));
    expect(await c.upload('r0', 'docs', up), 'up.bin');
    expect(await c.upload('r0', 'docs', up), 'up (1).bin');
    expect(File(p.join(shared.path, 'docs', 'up (1).bin')).lengthSync(), 123456);

    await c.mkdir('r0', '', 'New');
    expect(Directory(p.join(shared.path, 'New')).existsSync(), true);
    c.close();
  });

  test('refuses paths outside the shared folder', () async {
    final c = PeerClient(peer, clientName: 'Win');
    await c.login('1234');
    await expectLater(
      c.list('r0', '..'),
      throwsA(isA<PeerException>().having((e) => e.status, 'status', 400)),
    );
    await expectLater(
      c.download('r0', '../secret.txt', p.join(tmp.path, 'x')),
      throwsA(isA<PeerException>()),
    );
    final up = File(p.join(tmp.path, 'up.bin'))..writeAsStringSync('x');
    await expectLater(c.upload('r0', '', up, name: '../evil.txt'), throwsA(isA<PeerException>()));
    if (!Platform.isWindows) {
      Link(p.join(shared.path, 'escape')).createSync(tmp.path);
      await expectLater(
        c.list('r0', 'escape'),
        throwsA(isA<PeerException>().having((e) => e.status, 'status', 403)),
      );
    }
    c.close();
  });

  test('changing the PIN signs clients out', () async {
    final c = PeerClient(peer, clientName: 'Win');
    await c.login('1234');
    server.pin = '5678';
    await expectLater(c.roots(), throwsA(isA<PeerException>().having((e) => e.status, 'status', 401)));
    c.close();
  });
}
