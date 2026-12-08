import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:flutter_patcher/src/cli/build/outputs.dart';
import 'package:flutter_patcher/src/cli/core.dart';
import 'package:flutter_patcher/src/cli/patch/resources.dart';
import 'package:flutter_patcher/src/cli/sdk/abis.dart';

import 'host_tools.dart';

class AaptFixture extends Commands {
  AaptFixture(super.cache);
  @override
  Future<String> run(
    String executable,
    List<String> args, {
    String? cwd,
    List<int>? inputBytes,
    String code = 'TOOL_FAILED',
    Duration timeout = const Duration(minutes: 15),
    Map<String, String>? extraEnvironment,
  }) async => "package: name='example.fixture' versionCode='7'";
}

void main() {
  test(
    'cache policy allows only home/project cache trees after normalization',
    () {
      final home = p.absolute('fixture-home'),
          project = p.absolute('fixture-project');
      String resolve(String? value) =>
          managedCache(value, home: home, project: project, windows: false);
      final base = p.join(home, '.flutter_patcher');
      expect(resolve(null), base);
      expect(resolve(p.join(base, 'build')), p.join(base, 'build'));
      final local = p.join(project, '.dart_tool', 'flutter_patcher');
      expect(resolve(local), local);
      for (final path in [
        home,
        project,
        '$base-other',
        p.join(base, '..', 'outside'),
      ]) {
        expect(() => resolve(path), throwsA(isA<Failure>()));
      }
    },
  );

  test('the project of the command, not the current directory, names the '
      'project cache tree', () {
    final home = p.absolute('fixture-home');
    final elsewhere = p.join(
      Directory.systemTemp.path,
      'fixture-elsewhere',
      'app',
    );
    final cache = p.join(elsewhere, '.dart_tool', 'flutter_patcher', 'c');
    expect(
      managedCache(cache, home: home, project: elsewhere, windows: false),
      cache,
    );
    // A project given relative to the current directory.
    expect(
      managedCache(
        p.join('sub', 'app', '.dart_tool', 'flutter_patcher'),
        home: home,
        project: p.join('sub', 'app'),
        windows: false,
      ),
      p.absolute('sub', 'app', '.dart_tool', 'flutter_patcher'),
    );
    expect(
      () => managedCache(cache, home: home, windows: false),
      throwsA(
        isA<Failure>().having(
          (f) => f.message,
          'message',
          contains('Cache must be under'),
        ),
      ),
    );
    // A relative --cache-dir is taken from the current directory, as every
    // path option is; refused, it is named as taken, beside the project's
    // own place.
    final relative = p.join('.dart_tool', 'flutter_patcher', 'c');
    expect(
      () => managedCache(
        relative,
        home: home,
        project: elsewhere,
        windows: false,
      ),
      throwsA(
        isA<Failure>()
            .having((f) => f.code, 'code', 'CONFIG_INVALID')
            .having(
              (f) => f.message,
              'message',
              allOf(
                contains(p.absolute(relative)),
                contains(p.join(elsewhere, '.dart_tool', 'flutter_patcher')),
                contains('current directory'),
              ),
            ),
      ),
    );
  });

  test('a ~/.flutter_patcher that links to a directory elsewhere is used as '
      'that directory; a link under it or in its target is refused', () async {
    final temp = await Directory.systemTemp.createTemp('cache-link-');
    addTearDown(() => temp.delete(recursive: true));
    final home = p.join(temp.path, 'home'), data = p.join(temp.path, 'data');
    final target = p.join(data, 'fp');
    await Directory(home).create();
    await Directory(target).create(recursive: true);
    final named = p.join(home, '.flutter_patcher');
    await Link(named).create(target);
    String resolve(String? value) =>
        managedCache(value, home: home, windows: false);
    expect(resolve(null), target);
    expect(patcherHome(home: home), target);
    // --cache-dir given under the link is the same place in its target.
    expect(resolve(p.join(named, 'build')), p.join(target, 'build'));
    expect(resolve(p.join(target, 'build')), p.join(target, 'build'));
    // What the commands then check, as before, passes there...
    await rejectLinks(p.join(resolve(null), 'doctor.lock'));
    // ...and still refuses a link below the root.
    await Link(p.join(target, 'builds')).create(data);
    await expectLater(
      rejectLinks(p.join(resolve(null), 'builds', 'run')),
      throwsA(isA<Failure>().having((f) => f.code, 'code', 'CACHE_INVALID')),
    );
    Matcher refused(String text) => throwsA(
      isA<Failure>()
          .having((f) => f.code, 'code', 'CACHE_INVALID')
          .having((f) => f.message, 'message', contains(text)),
    );
    // A target written through another link is refused...
    final hop = p.join(temp.path, 'hop');
    await Link(hop).create(data);
    await Link(named).delete();
    await Link(named).create(p.join(hop, 'fp'));
    expect(() => resolve(null), refused('contains a symbolic link: $hop'));
    // ...and so is a link to nothing.
    final gone = await Directory(p.join(data, 'gone')).create();
    await Link(named).delete();
    await Link(named).create(gone.path);
    await gone.delete();
    expect(() => resolve(null), refused('which is not a directory'));
  }, skip: skipUnlessDirectoryLinks);

  test('a home reached through a symbolic link is used as the directory it '
      'is; a link under its ~/.flutter_patcher is still refused', () async {
    // As when /home is a link to a data disk.
    final temp = await Directory.systemTemp.createTemp('home-link-');
    addTearDown(() => temp.delete(recursive: true));
    final real = p.join(temp.path, 'disk', 'home');
    await Directory(real).create(recursive: true);
    final linked = p.join(temp.path, 'home');
    await Link(linked).create(real);
    // The real path as the file system names it (8.3 names expanded).
    final home = Directory(real).resolveSymbolicLinksSync();
    final base = p.join(home, '.flutter_patcher');
    String resolve(String? value) =>
        managedCache(value, home: linked, windows: false);
    expect(patcherHome(home: linked), base);
    expect(resolve(null), base);
    // --cache-dir written through the link or as the real path: one place.
    expect(resolve(p.join(linked, '.flutter_patcher', 'b')), p.join(base, 'b'));
    expect(resolve(p.join(base, 'b')), p.join(base, 'b'));
    await rejectLinks(p.join(resolve(null), 'doctor.lock'));
    // ~/.flutter_patcher may itself link elsewhere, as before.
    final data = p.join(temp.path, 'data');
    await Directory(data).create();
    await Link(p.join(real, '.flutter_patcher')).create(data);
    final target = Directory(data).resolveSymbolicLinksSync();
    expect(patcherHome(home: linked), target);
    expect(
      resolve(p.join(linked, '.flutter_patcher', 'b')),
      p.join(target, 'b'),
    );
    // A link below the root is refused, as before.
    await Link(p.join(data, 'builds')).create(temp.path);
    await expectLater(
      rejectLinks(p.join(resolve(null), 'builds', 'run')),
      throwsA(isA<Failure>().having((f) => f.code, 'code', 'CACHE_INVALID')),
    );
  }, skip: skipUnlessDirectoryLinks);

  test('a cache that will hold builds has a path Windows builds fit under', () {
    final home = p.absolute('h');
    final base = p.join(home, '.flutter_patcher');
    final long = p.join(base, 'x' * 80);
    Matcher tooLong = throwsA(
      isA<Failure>()
          .having((f) => f.code, 'code', 'CONFIG_INVALID')
          .having(
            (f) => f.message,
            'message',
            allOf(contains('${long.length} characters'), contains('80')),
          ),
    );
    expect(() => managedCache(long, home: home, windows: true), tooLong);
    expect(managedCache(long, home: home, windows: false), long);
    // baseline and publish keep no build tree under theirs.
    expect(
      managedCache(long, home: home, windows: true, buildTrees: false),
      long,
    );
    expect(
      () => managedCache(p.join(base, 'a,b'), home: home, windows: false),
      throwsA(isA<Failure>()),
    );
  });

  for (final bundle in [false, true]) {
    final form = bundle ? 'app bundle' : 'APK';
    test(
      'one verified $form provides matching engine, libapp and resource receipts',
      () async {
        final temp = await Directory.systemTemp.createTemp('apk-cleanup-');
        addTearDown(() => temp.delete(recursive: true));
        final apk = File(p.join(temp.path, bundle ? 'app.aab' : 'app.apk'));
        final engineBytes = [1, 2, 3],
            appBytes = [4, 5, 6],
            assetBytes = [7, 8];
        final engine = <String, dynamic>{
          'files': [
            {
              'role': 'engine',
              'contents': [
                {
                  'size': engineBytes.length,
                  'sha256': sha256.convert(engineBytes).toString(),
                },
              ],
            },
          ],
        };
        final manifest = AssetCodec.encode({
          'message.txt': [
            {'asset': 'message.txt'},
          ],
        });
        Future<void> write({
          bool wrongEngine = false,
          String? extraLibrary,
          String asset = 'message.txt',
        }) async {
          final archive = Archive();
          // An app bundle keeps an APK's files in its base module, beside
          // files of its own that never reach a device.
          final prefix = bundle ? 'base/' : '';
          void add(String name, List<int> bytes) =>
              archive.addFile(ArchiveFile('$prefix$name', bytes.length, bytes));
          add('lib/arm64-v8a/libflutter.so', wrongEngine ? [0] : engineBytes);
          add('lib/arm64-v8a/libapp.so', appBytes);
          if (extraLibrary != null) add(extraLibrary, appBytes);
          add('assets/flutter_assets/$asset', assetBytes);
          add('assets/flutter_assets/AssetManifest.bin', manifest);
          if (bundle) {
            add(
              'manifest/AndroidManifest.xml',
              protoManifest('example.fixture', '7'),
            );
            archive.addFile(ArchiveFile('BundleConfig.pb', 1, [0]));
          }
          await apk.writeAsBytes(ZipEncoder().encode(archive));
        }

        Future<Map<String, dynamic>> verify() async =>
            (await verifyBuildPackage(
              apk.path,
              {AndroidAbi.arm64: temp.path},
              'fixture-aapt',
              AaptFixture(temp.path),
              {AndroidAbi.arm64: engine},
            ))[AndroidAbi.arm64]!;
        await write();
        final receipt = await verify();
        expect(receipt['application_id'], 'example.fixture');
        expect(receipt['version_code'], '7');
        expect(receipt['apk_sha256'], await hashFile(apk.path));
        expect(
          await File(p.join(temp.path, 'libapp.so')).readAsBytes(),
          appBytes,
        );
        expect(receipt['libapp_sha256'], sha256.convert(appBytes).toString());
        expect(receipt['resources'], {
          'schema': 1,
          'files': {
            'message.txt': {
              'length': 2,
              'sha256': sha256.convert(assetBytes).toString(),
            },
            'AssetManifest.bin': {
              'length': manifest.length,
              'sha256': sha256.convert(manifest).toString(),
            },
          },
          'manifest': {
            'message.txt': [
              {'asset': 'message.txt'},
            ],
          },
        });
        for (final (scenario, code) in [
          ('wrong engine', 'ENGINE_INJECTION_FAILED'),
          ('libapp for another ABI', 'BUILD_APK_INVALID'),
          // What the Flutter Gradle plugin's ABI list puts beside the engine.
          ('a plugin library for another ABI', 'BUILD_APK_INVALID'),
          ('escaping asset', 'PATCH_ASSET_INVALID'),
        ]) {
          await write(
            wrongEngine: scenario == 'wrong engine',
            extraLibrary: switch (scenario) {
              'libapp for another ABI' => 'lib/x86_64/libapp.so',
              'a plugin library for another ABI' =>
                'lib/armeabi-v7a/libpatcher_boot.so',
              _ => null,
            },
            asset: scenario == 'escaping asset' ? '../escape' : 'message.txt',
          );
          await expectLater(
            verify(),
            throwsA(isA<Failure>().having((e) => e.code, 'code', code)),
            reason: scenario,
          );
        }
      },
    );
  }
}

/// An app bundle manifest as aapt2 writes it: an `XmlNode` protocol buffer
/// whose root `<manifest>` has [package] and `android:versionCode`.
List<int> protoManifest(String package, String versionCode) {
  List<int> varint(int value) => [
    for (; value >= 0x80; value >>= 7) (value & 0x7f) | 0x80,
    value,
  ];
  List<int> field(int number, List<int> bytes) => [
    ...varint(number << 3 | 2),
    ...varint(bytes.length),
    ...bytes,
  ];
  List<int> text(int number, String value) => field(number, utf8.encode(value));
  return field(1, [
    ...text(3, 'manifest'),
    ...field(4, [...text(2, 'package'), ...text(3, package)]),
    ...field(4, [
      ...text(1, 'http://schemas.android.com/apk/res/android'),
      ...text(2, 'versionCode'),
      ...text(3, versionCode),
      // resource_id, a varint the reader skips.
      ...varint(5 << 3),
      ...varint(0x0101021b),
    ]),
  ]);
}
