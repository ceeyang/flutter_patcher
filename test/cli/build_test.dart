import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:flutter_patcher/src/cli/core.dart';
import 'package:flutter_patcher/src/cli/build/pipeline.dart';
import 'package:flutter_patcher/src/cli/build/workspace.dart';
import 'package:flutter_patcher/src/cli/build/bootstrap.dart';
import 'package:flutter_patcher/src/cli/baseline/manifest.dart';
import 'package:flutter_patcher/src/cli/baseline/archive.dart';
import 'package:flutter_patcher/src/cli/sdk/abis.dart';
import 'package:flutter_patcher/src/cli/sdk/environment.dart';

import 'baseline_test.dart' as base;

class PomDownload extends Downloads {
  final String text;
  PomDownload(this.text);
  @override
  Future<void> fetch(
    Uri uri,
    String destination, {
    String missingCode = 'ENGINE_ARTIFACT_MISSING',
    int maxBytes = 512 * 1024 * 1024,
  }) async {
    requests++;
    expect(uri.host, 'storage.googleapis.com');
    await File(destination).writeAsString(text);
  }
}

void main() {
  test('embedding POM retains dependencies and detects damaged offline cache', () async {
    final root = (await Directory.systemTemp.createTemp('build-pom-')).path;
    final path = p.join(root, 'embedding.pom');
    const pom =
        '<project><groupId>io.flutter</groupId><artifactId>flutter_embedding_release</artifactId>'
        '<version>1.0.0-test</version><dependencies><dependency>upstream</dependency></dependencies></project>';
    final download = PomDownload(pom);
    await embeddingPom(path, '1.0.0-test', download);
    expect(await File(path).readAsString(), pom);
    await embeddingPom(path, '1.0.0-test', Downloads(offline: true));
    expect(download.requests, 1);
    await File(path).writeAsString('$pom ');
    await expectLater(
      embeddingPom(path, '1.0.0-test', Downloads(offline: true)),
      throwsA(isA<Failure>()),
    );
  });
  test('a pub workspace is copied as its root; the application keeps its '
      'place', () async {
    final root = (await Directory.systemTemp.createTemp('build-workspace-'))
        .path;
    Future<void> write(String path, String text) async {
      final file = File(p.join(root, path));
      await file.parent.create(recursive: true);
      await file.writeAsString(text);
    }

    await write(
      'ws/pubspec.yaml',
      'name: ws\nworkspace:\n  - apps/app\n  - packages/feature\n',
    );
    await write(
      'ws/apps/app/pubspec.yaml',
      'name: app\nresolution: workspace\ndependencies:\n  feature: any\n'
          '  inside:\n    path: ../../packages/feature\n'
          '  outside:\n    path: ../../../outside\n',
    );
    await write(
      'ws/packages/feature/pubspec.yaml',
      'name: feature\nresolution: workspace\n',
    );
    await write('ws/packages/feature/build/output', '');
    await write('outside/pubspec.yaml', 'name: outside\n');
    await write(
      'ws/pubspec.lock',
      jsonEncode({
        'packages': {
          'outside': {
            'source': 'path',
            'version': '1.0.0',
            'description': {'path': '../outside', 'relative': true},
          },
        },
      }),
    );
    final work = BuildWorkspace(p.join(root, 'copy'));
    final project = await work.copyPackage(
      p.join(root, 'ws/apps/app'),
      application: true,
    );
    expect(work.resolution, p.join(root, 'copy', 'project'));
    expect(project, p.join(work.resolution, 'apps', 'app'));
    expect(
      await File(p.join(work.resolution, 'packages/feature/pubspec.yaml'))
          .exists(),
      true,
    );
    expect(
      await Directory(p.join(work.resolution, 'packages/feature/build'))
          .exists(),
      false,
    );
    // A path inside the workspace stays; one outside it names its copy.
    final outside = work.copies[p.join(root, 'outside')]!;
    final dependencies =
        (jsonDecode(await File(p.join(project, 'pubspec.yaml')).readAsString())
                as Map)['dependencies']
            as Map;
    expect(dependencies['inside'], {'path': '../../packages/feature'});
    expect(dependencies['outside'], {'path': outside});
    final locked = jsonDecode(
      await File(p.join(work.resolution, 'pubspec.lock')).readAsString(),
    ) as Map;
    expect(locked['packages']['outside']['description'], {
      'path': outside,
      'relative': false,
    });
    // A package that is no member is its own resolution.
    final plain = BuildWorkspace(p.join(root, 'plain'));
    expect(
      await plain.copyPackage(p.join(root, 'outside'), application: true),
      plain.resolution,
    );
    await Directory(root).delete(recursive: true);
  });
  test(
    'path dependencies and overrides are copied; originals remain intact',
    () async {
      final root = (await Directory.systemTemp.createTemp('build-workspace-'))
          .path;
      for (final name in ['app', 'dep', 'override']) {
        await Directory(p.join(root, name)).create();
        await File(p.join(root, name, 'pubspec.yaml'))
            .writeAsString('name: $name\n');
      }
      await File(
        p.join(root, 'app/pubspec.yaml'),
      ).writeAsString('name: app\ndependencies:\n  dep:\n    path: ../dep\n');
      await Directory(p.join(root, 'dep/example/build'))
          .create(recursive: true);
      await File(p.join(root, 'dep/example/pubspec.yaml'))
          .writeAsString('name: example\n');
      await Directory(p.join(root, 'dep/cargokit/build_tool/lib'))
          .create(recursive: true);
      await File(p.join(root, 'dep/cargokit/build_tool/pubspec.yaml'))
          .writeAsString('name: build_tool\n');
      await File(
        p.join(root, 'app/pubspec_overrides.yaml'),
      ).writeAsString('dependency_overrides:\n  dep:\n    path: ../override\n');
      await File(p.join(root, 'app/pubspec.lock')).writeAsString(
        jsonEncode({
          'packages': {
            'dep': {
              'source': 'path',
              'version': '1.2.3',
              'description': {'path': '../override', 'relative': true},
            },
          },
          'sdks': {'dart': '>=3.0.0 <4.0.0'},
        }),
      );
      final work = BuildWorkspace(p.join(root, 'copy'));
      final copy = await work.copyPackage(
        p.join(root, 'app'),
        application: true,
      );
      for (final name in ['pubspec.yaml', 'pubspec_overrides.yaml']) {
        expect(
          await File(p.join(copy, name)).readAsString(),
          isNot(contains('../')),
        );
      }
      expect(work.copies.length, 3);
      // A dependency's nested packages are in its copy, without their own
      // build outputs.
      final dep = work.copies[p.join(root, 'dep')]!;
      expect(
        await Directory(p.join(dep, 'cargokit/build_tool/lib')).exists(),
        true,
      );
      expect(await File(p.join(dep, 'example/pubspec.yaml')).exists(), true);
      expect(await Directory(p.join(dep, 'example/build')).exists(), false);
      final locked = jsonDecode(
        await File(p.join(copy, 'pubspec.lock')).readAsString(),
      ) as Map;
      expect(locked['packages']['dep']['version'], '1.2.3');
      expect(locked['packages']['dep']['description'], {
        'path': work.copies[p.join(root, 'override')],
        'relative': false,
      });
      await work.verifyOriginals();
      await File(p.join(root, 'dep/pubspec.yaml'))
          .writeAsString('name: changed\n');
      await expectLater(work.verifyOriginals(), throwsA(isA<Failure>()));
    },
  );
  test('every Android build runs flutter_patcher\'s init script', () async {
    final home = (await Directory.systemTemp.createTemp('build-gradle-')).path;
    addTearDown(() => Directory(home).delete(recursive: true));
    final script = File(p.join(home, 'init.d', 'flutter_patcher.gradle'));
    await installInitScript(home);
    expect(await script.readAsString(), initScript);
    // The ABIs come from the build; without them, arm64-v8a as always.
    expect(
      initScript,
      contains("System.getenv('FLUTTER_PATCHER_ABIS') ?: 'arm64-v8a'"),
    );
    expect(initScript, contains('abiFilters.addAll(abis)'));
    expect(initScript, contains("getenv('FLUTTER_PATCHER_ENGINE_SYMBOLS')"));
    // One symbols file per ABI, from <symbols>/<abi>/libflutter.so.sym.
    expect(
      initScript,
      contains("'com.android.tools.build.debugsymbols/' + abi"),
    );
    expect(initScript, contains("abi + '/libflutter.so.sym'"));
    // flutter_tools writes per-ABI precompiler traces into the Flutter
    // Gradle plugin's code-size-directory, set before the plugin reads it.
    final codeSize = initScript.indexOf(
      "project.ext.set('code-size-directory', codeSize)",
    );
    expect(initScript, contains("getenv('FLUTTER_PATCHER_CODE_SIZE_DIR')"));
    expect(codeSize, greaterThan(0));
    expect(codeSize, lessThan(initScript.indexOf('pluginManager.withPlugin')));
    // An older flutter_patcher's script gives way to this one's.
    await script.writeAsString('// stale');
    await installInitScript(home);
    expect(await script.readAsString(), initScript);
    expect(await script.parent.list().length, 1);
  });
  test('a build that cannot subset icon fonts says where, and what to use', () {
    const output = '''
Running Gradle task 'assembleRelease'...
This application cannot tree shake icons fonts. It has non-constant instances of IconData at the following locations:
  - lib/main.dart:12:20
  - dependencies/2/lib/a.dart:203:19
  - lib/b.dart:1
  - lib/c.dart:2
Target aot_android_asset_bundle failed
BUILD FAILED in 1m 27s
''';
    final failure = dynamicIconFailure(output, evidence: 'work')!;
    expect(failure.code, 'BUILD_STEP_FAILED');
    expect(
      failure.message,
      allOf(
        contains(
          'lib/main.dart:12:20, dependencies/2/lib/a.dart:203:19, '
          'lib/b.dart:1 and 1 more',
        ),
        contains('--no-tree-shake-icons'),
        contains('Evidence: work'),
      ),
    );
    expect(dynamicIconFailure('BUILD FAILED', evidence: 'work'), isNull);
    // flutter_tools names the project copy's files by URI.
    final copy = p.join(Directory.systemTemp.path, 'copy');
    final uri = p.toUri(p.join(copy, 'lib', 'main.dart'));
    expect(
      dynamicIconFailure(
        'cannot tree shake icons fonts. At:\n - $uri:12:20\n',
        evidence: 'work',
        project: copy,
      )!.message,
      contains('(lib/main.dart:12:20)'),
    );
  });
  test(
    'an app bundle\'s engine symbols are the engine jar\'s library',
    () async {
      final root = (await Directory.systemTemp.createTemp('build-symbols-'))
          .path;
      addTearDown(() => Directory(root).delete(recursive: true));
      Future<(String, List<int>)> jar(AndroidAbi abi) async {
        final library = utf8.encode('stripped ${abi.name} libflutter.so');
        final jar = File(p.join(root, abi.engineJar));
        await jar.writeAsBytes(
          ZipEncoder().encodeBytes(
            Archive()..addFile(ArchiveFile.bytes(abi.libflutter, library)),
          ),
        );
        return (jar.path, library);
      }

      final (arm64, arm64Library) = await jar(AndroidAbi.arm64);
      final (v7a, v7aLibrary) = await jar(AndroidAbi.armeabiV7a);
      final out = p.join(root, 'out');
      expect(await writeEngineSymbols({AndroidAbi.arm64: arm64}, out), out);
      expect(
        await File(p.join(out, 'arm64-v8a', 'libflutter.so.sym')).readAsBytes(),
        arm64Library,
      );
      expect(await Directory(p.join(out, 'armeabi-v7a')).exists(), false);
      await writeEngineSymbols({
        AndroidAbi.arm64: arm64,
        AndroidAbi.armeabiV7a: v7a,
      }, out);
      expect(
        await File(p.join(out, 'armeabi-v7a', 'libflutter.so.sym'))
            .readAsBytes(),
        v7aLibrary,
      );
      // A jar without its ABI's library has no symbols to give.
      await expectLater(
        writeEngineSymbols({AndroidAbi.armeabiV7a: arm64}, out),
        throwsA(
          isA<Failure>().having(
            (e) => e.code,
            'code',
            'ENGINE_INJECTION_FAILED',
          ),
        ),
      );
    },
  );
  test(
    'only tool-owned Flutter Gradle entries are retired, preserving bytes',
    () async {
      final root = (await Directory.systemTemp.createTemp('build-gradle-'))
          .path;
      for (final group in ['io.flutter', 'org.example']) {
        final file = File(
          p.join(root, 'caches/modules-2/files-2.1', group, 'artifact'),
        );
        await file.parent.create(recursive: true);
        await file.writeAsString(group);
      }
      await retireFlutterGradleCache(root);
      expect(
        await Directory(p.join(root, 'caches/modules-2/files-2.1/io.flutter'))
            .exists(),
        false,
      );
      expect(
        await File(
          p.join(root, 'caches/modules-2/files-2.1/org.example/artifact'),
        ).readAsString(),
        'org.example',
      );
      final retired = await Directory(
        p.join(root, 'caches/modules-2/files-2.1'),
      ).list().where((f) => f.path.contains('.retired')).single;
      expect(
        await File(p.join(retired.path, 'artifact')).readAsString(),
        'io.flutter',
      );
    },
  );
  test('bootstrap binds fingerprint', () {
    final source = bootstrapSource(
      'app',
      'main.dart',
      'a' * 64,
      base64Encode(List.filled(32, 1)),
    );
    expect(source, contains('a' * 64));
    expect(source, contains('PatchBootstrap.run'));
  });
  test('bootstrap declares the entry hook for both strategies', () {
    final key = base64Encode(List.filled(32, 1));
    for (final modules in [true, false]) {
      final source = bootstrapSource(
        'app',
        'main.dart',
        'a' * 64,
        key,
        modules: modules,
      );
      expect(
        source,
        contains('const flutterPatcherAppLibrary = "package:app/main.dart";'),
      );
      expect(
        source,
        contains(
          'Function? flutterPatcherEntry(String key, '
          'Function? original, bool start) =>',
        ),
      );
      expect(source, contains('PatchBootstrap.entry(key, original'));
      // Both the main and the hook load modules only on a bytecode host.
      expect(
        'loadModule: loadModule'.allMatches(source).length,
        modules ? 2 : 0,
      );
    }
  });
  test(
    'schema 2 archive preserves compiler evidence and rejects receipt drift',
    () async {
      final root = (await Directory.systemTemp.createTemp('build-baseline-'))
          .path;
      await base.fixture(root);
      final meta = {
        ...base.metadata(),
        'schema': 2,
        'runtime_bootstrap': false,
      };
      await writeObject(p.join(root, 'compiler_interface.json'), {
        'callable': <Object>[],
      });
      final receipt = {
        'runtime_bootstrap': false,
        'app_only': true,
        'apk_sha256': 'd' * 64,
        'interface_sha256': await hashFile(
          p.join(root, 'dynamic_interface.yaml'),
        ),
        'libapp_sha256': await hashFile(p.join(root, 'libapp.so')),
        'fingerprint': (await readObject(
          p.join(root, 'baseline.manifest.json'),
        ))['fingerprint'],
      };
      await writeObject(p.join(root, 'build_receipt.json'), receipt);
      final manifest = await createManifest(root, meta);
      await writeObject(p.join(root, 'baseline.manifest.json'), manifest);
      expect((manifest['files'] as Map).length, 9);
      final archive = BaselineArchive();
      await archive.pack(root, p.join(root, 'packed.tar.gz'));
      await archive.unpack(
        p.join(root, 'packed.tar.gz'),
        p.join(root, 'restored'),
      );
      expect(
        (await verifyBaseline(p.join(root, 'restored')))['runtime_bootstrap'],
        false,
      );
      await writeObject(p.join(root, 'build_receipt.json'), {
        ...receipt,
        'fingerprint': 'e' * 64,
      });
      await expectLater(createManifest(root, meta), throwsA(isA<Failure>()));
    },
  );
}
