import 'dart:io';

import 'package:dsh_app/state/host_packages.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('dshgo-dpkg-test-');
  });

  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });

  Future<File> status(String name, String package, String version) async {
    final file = File('${root.path}/$name.status');
    await file.writeAsString('Package: $package\nStatus: install ok installed\nVersion: $version\n\n');
    return file;
  }

  test('a later jbroot is discovered even while the system database stays readable', () async {
    final system = await status('system', 'other-package', '1.0.0');
    final jbroot = await status('jbroot', 'com.dshgo.hosthelper', '1.1.9');
    var paths = <String>[system.path];
    var scans = 0;
    var now = DateTime.utc(2026, 12, 1);
    final reader = DpkgStatusReader(
      pathScanner: () async {
        scans++;
        return List.of(paths);
      },
      clock: () => now,
    );

    expect((await reader.read())?['com.dshgo.hosthelper'], isNull);
    expect(scans, 1);

    paths = [jbroot.path, system.path];
    now = now.add(const Duration(seconds: 5));
    expect((await reader.read())?['com.dshgo.hosthelper'], '1.1.9');
    expect(scans, 2);
  });

  test('the jbroot package wins over a stale system database entry', () async {
    final system = await status('system', 'com.dshgo.hosthelper', '1.1.8');
    final jbroot = await status('jbroot', 'com.dshgo.hosthelper', '1.1.9');
    final reader = DpkgStatusReader(pathScanner: () async => [jbroot.path, system.path]);

    expect((await reader.read())?['com.dshgo.hosthelper'], '1.1.9');
  });
}
