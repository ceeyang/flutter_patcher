// Starts attrib, chmod and the build copy's tools in subprocesses: slow
// under load.
@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:flutter_patcher/src/cli/core.dart';
import 'package:flutter_patcher/src/cli/build/pipeline.dart';
import 'package:flutter_patcher/src/cli/build/outputs.dart';
import 'package:flutter_patcher/src/cli/build/workspace.dart';
import 'package:flutter_patcher/src/cli/build/bootstrap.dart';
import 'package:flutter_patcher/src/cli/build/defines.dart';
import 'package:flutter_patcher/src/cli/build/host_policy.dart';
import 'package:flutter_patcher/src/cli/baseline/repository.dart';
import 'package:flutter_patcher/src/cli/baseline/store.dart';
import 'package:flutter_patcher/src/cli/baseline/manifest.dart';
import 'package:flutter_patcher/src/cli/baseline/archive.dart';
import 'package:flutter_patcher/src/cli/patch/resources.dart';
import 'package:flutter_patcher/src/cli/sdk/abis.dart';
import 'package:flutter_patcher/src/cli/sdk/android.dart';
import 'package:flutter_patcher/src/cli/sdk/artifacts.dart';
import 'package:flutter_patcher/src/cli/sdk/environment.dart';
import 'package:flutter_patcher/src/cli/sdk/package_inputs.dart'
    show pluginSourcesKey;

import 'baseline_test.dart' as base;
import 'cleanup_test.dart' show AaptFixture;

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
    addTearDown(() => Directory(root).delete(recursive: true));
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
    addTearDown(() => Directory(root).delete(recursive: true));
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
  });
  test('read-only project files are writable in the build copy, which the '
      'build rewrites; the originals stay as they are', () async {
    final root = (await Directory.systemTemp.createTemp('build-read-only-'))
        .path;
    Future<void> write(String path, String text) async {
      final file = File(p.join(root, path));
      await file.parent.create(recursive: true);
      await file.writeAsString(text);
    }

    // What `chmod 444`, or a checkout that marks files read-only, leaves.
    Future<void> readOnly(String path, bool on) async {
      final file = p.join(root, path);
      final result = Platform.isWindows
          ? await Process.run('attrib', [on ? '+R' : '-R', file])
          : await Process.run('chmod', [on ? '444' : '644', file]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
    }

    bool writable(String path) => File(path).statSync().mode & 0x80 != 0;

    const locked = [
      'app/pubspec.yaml',
      'app/pubspec.lock',
      'app/android/local.properties',
      'dep/pubspec.yaml',
    ];
    // Registered at once: a test that times out still runs its tear-downs.
    addTearDown(() async {
      for (final path in locked) {
        if (File(p.join(root, path)).existsSync()) await readOnly(path, false);
      }
      await Directory(root).delete(recursive: true);
    });

    await write(
      'app/pubspec.yaml',
      'name: app\ndependencies:\n  dep:\n    path: ../dep\n',
    );
    await write(
      'app/pubspec.lock',
      jsonEncode({
        'packages': {
          'dep': {
            'source': 'path',
            'version': '1.0.0',
            'description': {'path': '../dep', 'relative': true},
          },
        },
      }),
    );
    await write('app/android/local.properties', 'sdk.dir=/sdk\n');
    await write('app/android/gradlew', '#!/bin/sh\n');
    await write('dep/pubspec.yaml', 'name: dep\n');
    for (final path in locked) {
      await readOnly(path, true);
    }
    if (!Platform.isWindows) {
      await Process.run('chmod', ['555', p.join(root, 'app/android/gradlew')]);
    }

    final work = BuildWorkspace(p.join(root, 'copy'));
    // Rewrites the copy's pubspec.yaml and pubspec.lock for the copied dep.
    final project = await work.copyPackage(
      p.join(root, 'app'),
      application: true,
    );
    final dep = work.copies[p.join(root, 'dep')]!;
    expect(
      (jsonDecode(await File(p.join(project, 'pubspec.yaml')).readAsString())
          as Map)['dependencies']['dep'],
      {'path': dep},
    );
    // Whatever the build writes later (flutter pub, Gradle) can be written.
    for (final copy in [
      p.join(project, 'pubspec.yaml'),
      p.join(project, 'pubspec.lock'),
      p.join(project, 'android', 'local.properties'),
      p.join(project, 'android', 'gradlew'),
      p.join(dep, 'pubspec.yaml'),
    ]) {
      expect(writable(copy), isTrue, reason: copy);
    }
    if (!Platform.isWindows) {
      // Flutter runs the copy's Gradle wrapper: it stays executable.
      expect(
        File(p.join(project, 'android', 'gradlew')).statSync().mode & 0x40,
        isNot(0),
      );
    }
    for (final path in locked) {
      expect(writable(p.join(root, path)), isFalse, reason: path);
    }
    await work.verifyOriginals();
  });
  test(
    'path dependencies and overrides are copied; originals remain intact',
    () async {
      final root = (await Directory.systemTemp.createTemp('build-workspace-'))
          .path;
      addTearDown(() => Directory(root).delete(recursive: true));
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
  group('the Dart sources flutter build compiled', () {
    late Directory temp;
    setUp(() async {
      temp = await Directory.systemTemp.createTemp('build-sources-');
    });
    tearDown(() => temp.delete(recursive: true));

    // The frontend server's depfile: backslashes doubled, spaces escaped.
    String escaped(String path) =>
        path.replaceAll(r'\', r'\\').replaceAll(' ', r'\ ');

    /// A build copy under [home]'s cache as `flutter build` leaves it, the
    /// hosted package fetched from [mirror]; returns its digest.
    Future<String?> built(
      String home, {
      String mirror = 'pub.dev',
      String main = 'void main() {}\n',
      String language = '3.8',
      List<String> extra = const [],
      bool depfile = true,
      bool? fold,
    }) async {
      final cache = p.join(temp.path, home, '.flutter_patcher');
      final project = p.join(cache, 'so', 'work', 'project');
      final hosted = p.join(cache, 'pub-cache', 'hosted', mirror, 'dep-1.0.0');
      final sources = {
        p.join(project, 'lib', 'main.dart'): main,
        p.join(
          project,
          '.dart_tool',
          'flutter_patcher',
          'runtime',
          'lib',
          'main.dart',
        ): 'entry',
        p.join(
          project,
          '.dart_tool',
          'flutter_build',
          'dart_plugin_registrant.dart',
        ): 'registrant',
        p.join(hosted, 'lib', 'src', 'JsonThing.dart'): 'dep',
      };
      for (final e in sources.entries) {
        await File(e.key).create(recursive: true);
        await File(e.key).writeAsString(e.value);
      }
      final packages = p.join(project, '.dart_tool', 'package_config.json');
      await File(packages).writeAsString(
        jsonEncode({
          'configVersion': 2,
          'packages': [
            {
              'name': 'app',
              'rootUri': '../',
              'packageUri': 'lib/',
              'languageVersion': language,
            },
            {
              'name': 'dep',
              'rootUri': p.toUri(hosted).toString(),
              'packageUri': 'lib/',
              'languageVersion': '3.0',
            },
            // Never compiled: no part of what was built.
            {
              'name': 'unused',
              'rootUri': p.toUri(p.join(cache, 'unused')).toString(),
              'packageUri': 'lib/',
              'languageVersion': home.length.toString(),
            },
          ],
        }),
      );
      final build = Directory(
        p.join(project, '.dart_tool', 'flutter_build', 'a' * 32),
      );
      await build.create(recursive: true);
      if (depfile) {
        await File(p.join(build.path, 'kernel_snapshot_program.d'))
            .writeAsString(
              '${escaped(p.join(build.path, 'app.dill'))}: '
              '${[...sources.keys, ...extra].map(escaped).join(' ')}\n',
            );
      }
      return dartSourcesDigest(project, packages, caseInsensitive: fold);
    }

    test('have one digest wherever, and as whoever, they are built', () async {
      final root = await built('root');
      expect(root, matches(RegExp(r'^[0-9a-f]{64}$')));
      // Another user, a directory with a space, another package mirror.
      expect(await built('home of tester', mirror: 'pub.flutter-io.cn'), root);
      // Another operating system: Windows compares paths without regard to
      // case, and names the sources as they are spelled all the same.
      expect(await built('Windows Home', fold: true), root);
      expect(await built('linux', fold: false), root);
    });

    test('have another digest once any of them changes', () async {
      final host = await built('host');
      expect(
        await built('edit', main: 'void main() { print(1); }\n'),
        isNot(host),
      );
      // The same text compiled as another language version.
      expect(await built('language', language: '3.10'), isNot(host));
    });

    test('tell a rebuild of the sources of a host from a change, for a host '
        'that recorded them', () async {
      final digest = await built('host');
      String at(String home, String file) => p.join(
        temp.path,
        home,
        '.flutter_patcher',
        'so',
        'work',
        'project',
        file,
      );
      Future<bool> same(String home, Map<String, dynamic> receipt) =>
          compiledHostSources(
            receipt,
            at(home, ''),
            at(home, p.join('.dart_tool', 'package_config.json')),
          );
      final receipt = {
        'build_inputs': {'schema': 1, dartSourcesKey: digest},
      };
      await built('tester');
      expect(await same('tester', receipt), isTrue);
      await built('edited', main: 'void main() { print(1); }\n');
      expect(await same('edited', receipt), isFalse);
      // A host built before the digest was recorded: its bytes alone tell.
      expect(
        await same('tester', {
          'build_inputs': {'schema': 1},
        }),
        isFalse,
      );
      expect(await same('tester', {}), isFalse);
    });

    test('have one digest for every ABI of a package', () async {
      // `flutter build apk --target-platform android-arm64,android-arm` runs
      // one assemble: one kernel, with each ABI's AOT output beside it.
      final alone = await built('alone');
      final project = p.join(
        temp.path,
        'fat',
        '.flutter_patcher',
        'so',
        'work',
        'project',
      );
      final build = p.join(project, '.dart_tool', 'flutter_build', 'a' * 32);
      for (final abi in AndroidAbi.all) {
        await File(p.join(build, abi.name, 'app.so')).create(recursive: true);
      }
      expect(await built('fat'), alone);
      // Two kernels (builds of two configurations) tell no one digest.
      final other = Directory(
        p.join(project, '.dart_tool', 'flutter_build', 'b' * 32),
      );
      await other.create();
      await File(p.join(build, 'kernel_snapshot_program.d'))
          .copy(p.join(other.path, 'kernel_snapshot_program.d'));
      expect(
        await dartSourcesDigest(
          project,
          p.join(project, '.dart_tool', 'package_config.json'),
        ),
        isNull,
      );
    });

    test('have none when the build does not tell them all', () async {
      expect(await built('none', depfile: false), isNull);
      // A source of no package has no name that is the same elsewhere.
      final stray = File(p.join(temp.path, 'stray.dart'));
      await stray.writeAsString('stray');
      expect(await built('stray', extra: [stray.path]), isNull);
      // A source that is gone cannot be compared.
      expect(
        await built('gone', extra: [p.join(temp.path, 'gone.dart')]),
        isNull,
      );
    });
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
      addTearDown(() => Directory(root).delete(recursive: true));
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
    final source = bootstrapSource('app', 'main.dart', {
      'arm64-v8a': 'a' * 64,
    }, base64Encode(List.filled(32, 1)));
    expect(source, contains('a' * 64));
    expect(source, contains('PatchBootstrap.run'));
  });
  test('a one-ABI bootstrap is the source every host had', () {
    final fp = 'a' * 64;
    expect(
      bootstrapSource('app', 'main.dart', {'arm64-v8a': fp}, 'KEY'),
      "import 'package:flutter_patcher/src/patch_bootstrap.dart';\n"
      "import 'package:dynamic_modules/dynamic_modules.dart';\n"
      "import 'package:dynamic_modules/host.dart' as host;\n"
      'import "package:app/main.dart" as app;\n'
      'const _fingerprint = "$fp";\n'
      'const _publicKey = "KEY";\n'
      'Future<void> main() { host.retainRuntime(); '
      'return PatchBootstrap.run(original: app.main,\n'
      '  fingerprint: _fingerprint, publicKeyBase64: _publicKey, '
      'loadModule: loadModule); }\n'
      "@pragma('vm:entry-point')\n"
      'const flutterPatcherAppLibrary = "package:app/main.dart";\n'
      "@pragma('vm:entry-point')\n"
      'Function? flutterPatcherEntry(String key, Function? original, '
      'bool start) =>\n'
      '    PatchBootstrap.entry(key, original, start: start,\n'
      '        fingerprint: _fingerprint, publicKeyBase64: _publicKey, '
      'loadModule: loadModule);\n',
    );
    expect(
      bootstrapSource(
        'app',
        'main.dart',
        {'arm64-v8a': fp},
        'KEY',
        modules: false,
      ),
      "import 'package:flutter_patcher/src/patch_bootstrap.dart';\n"
      'import "package:app/main.dart" as app;\n'
      'const _fingerprint = "$fp";\n'
      'const _publicKey = "KEY";\n'
      'Future<void> main() { return PatchBootstrap.run(original: app.main,\n'
      '  fingerprint: _fingerprint, publicKeyBase64: _publicKey); }\n'
      "@pragma('vm:entry-point')\n"
      'const flutterPatcherAppLibrary = "package:app/main.dart";\n'
      "@pragma('vm:entry-point')\n"
      'Function? flutterPatcherEntry(String key, Function? original, '
      'bool start) =>\n'
      '    PatchBootstrap.entry(key, original, start: start,\n'
      '        fingerprint: _fingerprint, publicKeyBase64: _publicKey);\n',
    );
  });
  test('bootstrap declares the entry hook for both strategies', () {
    final key = base64Encode(List.filled(32, 1));
    for (final modules in [true, false]) {
      final source = bootstrapSource(
        'app',
        'main.dart',
        {'arm64-v8a': 'a' * 64},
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
  test('a package of several hosts picks the fingerprint of its ABI', () {
    final one = 'a' * 64, two = 'b' * 64;
    final source = bootstrapSource(
      'app',
      'main.dart',
      // Canonical order whatever the map's.
      {'armeabi-v7a': two, 'arm64-v8a': one},
      'KEY',
    );
    expect(source, startsWith("import 'dart:ffi' show Abi;\n"));
    expect(
      source,
      contains(
        'final _fingerprint = switch (Abi.current()) { '
        "Abi.androidArm64 => '$one', Abi.androidArm => '$two', _ => '' };\n",
      ),
    );
    expect(source, isNot(contains('const _fingerprint')));
    // Everything else is the one-ABI source.
    expect(
      source
          .replaceFirst("import 'dart:ffi' show Abi;\n", '')
          .replaceFirst(
            RegExp(r'final _fingerprint = .*\n'),
            'const _fingerprint = "$one";\n',
          ),
      bootstrapSource('app', 'main.dart', {'arm64-v8a': one}, 'KEY'),
    );
    for (final bad in [
      <String, String>{},
      {'arm64-v8a': one, 'x86_64': two},
      {'arm64-v8a': one, 'armeabi-v7a': 'c' * 63},
    ]) {
      expect(
        () => bootstrapSource('app', 'main.dart', bad, 'KEY'),
        throwsA(isA<Failure>()),
        reason: '$bad',
      );
    }
  });
  test('an empty FLUTTER_PATCHER_ABIS still filters to arm64-v8a', () {
    // Without filters the Flutter Gradle plugin would ship every ABI.
    final abis = initScript.indexOf('def abis = ');
    final fallback = initScript.indexOf(
      "if (abis.isEmpty()) {\n        abis = ['arm64-v8a']\n    }",
    );
    expect(fallback, greaterThan(abis));
    expect(fallback, lessThan(initScript.indexOf('pluginManager.withPlugin')));
  });
  test('one ABI traces gen_snapshot itself; several leave it to '
      'flutter_tools', () {
    expect(hostCompileOptions('i.yaml', 'd.json', trace: 't.json'), [
      '--extra-front-end-options=--dynamic-interface=i.yaml,'
          '--dump-detailed-dynamic-interface=d.json',
      '--extra-gen-snapshot-options=--trace-precompiler-to=t.json,'
          '--guard_single_target_calls,--lazy_dyn_module_tearoffs',
    ]);
    expect(hostCompileOptions('i.yaml', 'd.json'), [
      '--extra-front-end-options=--dynamic-interface=i.yaml,'
          '--dump-detailed-dynamic-interface=d.json',
      '--extra-gen-snapshot-options=--guard_single_target_calls,'
          '--lazy_dyn_module_tearoffs',
    ]);
  });
  test('every ABI\'s receipt records the build inputs and the digests a '
      'patch compares', () {
    final inputs = BuildInputs.of(
      target: 'lib/main.dart',
      defines: const {'API': 'prod'},
      flutterArgs: const [],
      sdk: const {'FLUTTER_VERSION': '3.50.1'},
      flavor: null,
      buildName: '1.0.0',
      buildNumber: '3',
    );
    final plugins = <String, Object>{'my_plugin': 'b' * 64};
    final abis = [for (final abi in AndroidAbi.all) abi.name];
    final so = hostBuildInputs(abis, inputs, plugins, dartSources: 'a' * 64);
    final bytecode = hostBuildInputs(abis, inputs, plugins);
    expect(so.keys, abis);
    expect(bytecode.keys, abis);
    for (final abi in abis) {
      expect(so[abi], {
        ...inputs.toJson(),
        dartSourcesKey: 'a' * 64,
        pluginSourcesKey: plugins,
      }, reason: abi);
      // A bytecode host compares its Dart sources one by one, not by digest.
      expect(bytecode[abi], {
        ...inputs.toJson(),
        pluginSourcesKey: plugins,
      }, reason: abi);
    }
    // Each receipt has its own map.
    expect(so[abis.first], isNot(same(so[abis.last])));
  });
  group('multi-ABI Android build', () {
    late String root, project;
    final arm64Engine = {'build_id': 'engine-arm64-1'},
        v7aEngine = {'build_id': 'engine-v7a-1'};
    setUp(() async {
      root = (await Directory.systemTemp.createTemp('build-abis-')).path;
      project = p.join(root, 'project');
      await Directory(p.join(project, 'android/app/src/main'))
          .create(recursive: true);
    });
    tearDown(() => Directory(root).delete(recursive: true));

    HostPolicy policy([String abi = 'arm64-v8a']) => HostPolicy({
      'schema': '2',
      'strategy': 'bytecode',
      'abi': abi,
      'application_id': 'com.example.app',
      'version_code': '3',
      'flavor': 'default',
      'channel': 'production',
      'fptc_key': '-',
    });
    BuildPipeline pipeline({Map<AndroidAbi, String> jars = const {}}) {
      final cache = p.join(root, 'cache');
      return BuildPipeline(
        Commands(cache),
        SdkIdentity(
          p.join(root, 'sdk'),
          '3.50.1',
          'e' * 40,
          '3.14.0',
          'f' * 40,
        ),
        p.join(cache, 'flutter', '3.50.1'),
        'tools.dill',
        cache,
        'aapt',
        arm64Engine,
        BaselineRepository(
          p.join(cache, 'baselines'),
          FileBaselineStore(p.join(root, 'store')),
        ),
        const {},
        engines: {
          AndroidAbi.arm64: arm64Engine,
          AndroidAbi.armeabiV7a: v7aEngine,
        },
        engineJars: jars,
      );
    }

    BuildRequest request(List<AndroidAbi> abis, {bool bundle = false}) =>
        BuildRequest(
          project: project,
          output: p.join(root, 'out'),
          publicKey: '-',
          hostPolicy: policy(abis.first.name),
          abis: abis,
          package: bundle ? AndroidPackage.appbundle : AndroidPackage.apk,
        );

    test('each host has its policy, its trust asset and its own '
        'host_policy.json', () async {
      final both = request([AndroidAbi.arm64, AndroidAbi.armeabiV7a]);
      expect(both.policies.keys, [AndroidAbi.arm64, AndroidAbi.armeabiV7a]);
      expect(both.policies[AndroidAbi.arm64], same(both.hostPolicy));
      expect(
        both.policies[AndroidAbi.armeabiV7a]!.canonical,
        policy('armeabi-v7a').canonical,
      );
      final dirs = {
        for (final abi in both.abis) abi: p.join(root, 'baseline-${abi.name}'),
      };
      for (final dir in dirs.values) {
        await Directory(dir).create();
      }
      final fingerprints = {
        AndroidAbi.arm64: 'a' * 64,
        AndroidAbi.armeabiV7a: 'b' * 64,
      };
      final trust = await pipeline().writeHostTrust(
        project,
        dirs,
        both.policies,
        fingerprints,
        url: 'https://example.com/patches',
      );
      for (final abi in both.abis) {
        final policy = both.policies[abi]!;
        expect(
          await File(p.join(dirs[abi]!, 'host_policy.json')).readAsString(),
          policy.canonical,
        );
        expect(
          trust[abi],
          jsonEncode({
            'policy': policy.canonical,
            'fingerprint': fingerprints[abi],
            'policy_sha256': policy.digest,
            'url': 'https://example.com/patches',
          }),
        );
        expect(
          await File(
            p.join(project, 'android/app/src/main', abi.hostTrustAsset),
          ).readAsString(),
          trust[abi],
        );
      }
    });
    test('one arm64 host writes the one asset it always had', () async {
      final dir = p.join(root, 'baseline');
      await Directory(dir).create();
      final one = request([AndroidAbi.arm64]);
      final trust = await pipeline().writeHostTrust(
        project,
        {AndroidAbi.arm64: dir},
        one.policies,
        {AndroidAbi.arm64: 'a' * 64},
      );
      expect(trust.keys, [AndroidAbi.arm64]);
      expect(
        trust[AndroidAbi.arm64],
        jsonEncode({
          'policy': one.hostPolicy.canonical,
          'fingerprint': 'a' * 64,
          'policy_sha256': one.hostPolicy.digest,
        }),
      );
      expect(
        await Directory(
          p.join(project, 'android/app/src/main/assets/flutter_patcher'),
        ).list().map((e) => p.basename(e.path)).toList(),
        ['host-trust.json'],
      );
    });
    test(
      'a project of its own host trust asset of any ABI is refused',
      () async {
        final asset = File(
          p.join(
            project,
            'android/app/src/main',
            AndroidAbi.armeabiV7a.hostTrustAsset,
          ),
        );
        await asset.parent.create(recursive: true);
        await asset.writeAsString('{}');
        final dir = p.join(root, 'baseline');
        await Directory(dir).create();
        await expectLater(
          pipeline().writeHostTrust(
            project,
            {AndroidAbi.arm64: dir},
            request([AndroidAbi.arm64]).policies,
            {AndroidAbi.arm64: 'a' * 64},
          ),
          throwsA(
            isA<Failure>().having(
              (e) => e.code,
              'code',
              'BUILD_CONFIG_INVALID',
            ),
          ),
        );
      },
    );
    test('the request ABIs must start with the policy\'s, in canonical '
        'order', () async {
      final target = File(p.join(project, 'lib/main.dart'));
      await target.parent.create(recursive: true);
      await target.writeAsString('void main() {}');
      for (final abis in [
        [AndroidAbi.armeabiV7a, AndroidAbi.arm64],
        [AndroidAbi.arm64, AndroidAbi.arm64],
        <AndroidAbi>[],
      ]) {
        await expectLater(
          BuildRequest(
            project: project,
            output: p.join(root, 'out'),
            publicKey: '-',
            hostPolicy: policy(),
            abis: abis,
          ).validate(),
          throwsA(
            isA<Failure>().having(
              (e) => e.code,
              'code',
              'BUILD_CONFIG_INVALID',
            ),
          ),
          reason: '$abis',
        );
      }
      // Without ABIs, the policy's.
      expect(
        BuildRequest(
          project: project,
          output: p.join(root, 'out'),
          publicKey: '-',
          hostPolicy: policy('armeabi-v7a'),
        ).abis,
        [AndroidAbi.armeabiV7a],
      );
    });

    Future<(List<String>, Map<String, String>)> assemble(
      BuildRequest request, {
      String? codeSize,
      BuildPipeline? using,
    }) async {
      List<String>? args;
      Map<String, String>? captured;
      final apk = await (using ?? pipeline()).assembleAndroid(
        (executable, arguments, {cwd, env}) async {
          args = arguments;
          captured = env;
          // Where flutter build leaves an app bundle.
          final aab = File(
            p.join(project, 'build/app/outputs/bundle/release/app-release.aab'),
          );
          await aab.parent.create(recursive: true);
          await aab.writeAsString('aab');
          return '';
        },
        project,
        request,
        'lib/main.dart',
        const ['--extra'],
        BuildInputs(
          target: 'lib/main.dart',
          defines: const {},
          builtins: const {'FLUTTER_BUILD_NUMBER': '3'},
        ),
        codeSizeDirectory: codeSize,
      );
      expect(apk, await request.package.output(project, null));
      return (args!, captured!);
    }

    String platforms(List<String> args) =>
        args[args.indexOf('--target-platform') + 1];

    test('one arm64 host builds as it always did', () async {
      final (args, env) = await assemble(request([AndroidAbi.arm64]));
      expect(platforms(args), 'android-arm64');
      expect(env['FLUTTER_PATCHER_ABIS'], 'arm64-v8a');
      expect(env.containsKey('FLUTTER_PATCHER_CODE_SIZE_DIR'), isFalse);
      expect(
        env['FLUTTER_STORAGE_BASE_URL'],
        endsWith('/mirrors/3.50.1/engine-arm64-1/'),
      );
      expect(args.last, '--extra');
    });
    test('several hosts are one flutter build of every ABI', () async {
      final codeSize = p.join(root, 'code-size');
      final (args, env) = await assemble(
        request([AndroidAbi.arm64, AndroidAbi.armeabiV7a]),
        codeSize: codeSize,
      );
      expect(platforms(args), 'android-arm64,android-arm');
      expect('--target-platform'.allMatches(args.join(' ')).length, 1);
      expect(env['FLUTTER_PATCHER_ABIS'], 'arm64-v8a,armeabi-v7a');
      expect(env['FLUTTER_PATCHER_CODE_SIZE_DIR'], codeSize);
      expect(
        env['FLUTTER_STORAGE_BASE_URL'],
        endsWith('/mirrors/3.50.1/engine-arm64-1+engine-v7a-1/'),
      );
    });
    test('an armeabi-v7a host alone uses its engine only', () async {
      final (args, env) = await assemble(request([AndroidAbi.armeabiV7a]));
      expect(platforms(args), 'android-arm');
      expect(env['FLUTTER_PATCHER_ABIS'], 'armeabi-v7a');
      expect(
        env['FLUTTER_STORAGE_BASE_URL'],
        endsWith('/mirrors/3.50.1/engine-v7a-1/'),
      );
    });
    test('an app bundle of several hosts has each engine\'s symbols', () async {
      final jars = <AndroidAbi, String>{};
      for (final abi in AndroidAbi.all) {
        final jar = p.join(root, abi.engineJar);
        await File(jar).writeAsBytes(
          ZipEncoder().encodeBytes(
            Archive()..addFile(
              ArchiveFile.bytes(abi.libflutter, utf8.encode(abi.name)),
            ),
          ),
        );
        jars[abi] = jar;
      }
      final (_, env) = await assemble(
        request([AndroidAbi.arm64, AndroidAbi.armeabiV7a], bundle: true),
        using: pipeline(jars: jars),
      );
      final symbols = env['FLUTTER_PATCHER_ENGINE_SYMBOLS']!;
      for (final abi in AndroidAbi.all) {
        expect(
          await File(p.join(symbols, abi.name, 'libflutter.so.sym'))
              .readAsString(),
          abi.name,
        );
      }
    });
    test('an ABI without its engine is refused', () async {
      final only = BuildPipeline(
        Commands(p.join(root, 'cache')),
        SdkIdentity(
          p.join(root, 'sdk'),
          '3.50.1',
          'e' * 40,
          '3.14.0',
          'f' * 40,
        ),
        p.join(root, 'managed'),
        'tools.dill',
        p.join(root, 'cache'),
        'aapt',
        arm64Engine,
        BaselineRepository(
          p.join(root, 'cache', 'baselines'),
          FileBaselineStore(p.join(root, 'store')),
        ),
        const {},
        engines: {AndroidAbi.arm64: arm64Engine},
      );
      await expectLater(
        assemble(
          request([AndroidAbi.arm64, AndroidAbi.armeabiV7a]),
          using: only,
        ),
        throwsA(
          isA<Failure>().having(
            (e) => e.code,
            'code',
            'ENGINE_ARTIFACT_MISSING',
          ),
        ),
      );
    });
  });
  group('a fat package', () {
    late Directory temp;
    late File apk;
    final engines = <AndroidAbi, Map<String, dynamic>>{};
    final engineBytes = {
      AndroidAbi.arm64: [1, 2, 3],
      AndroidAbi.armeabiV7a: [1, 2, 4],
    };
    final appBytes = {
      AndroidAbi.arm64: [4, 5, 6],
      AndroidAbi.armeabiV7a: [4, 5, 7],
    };
    for (final abi in AndroidAbi.all) {
      engines[abi] = {
        'files': [
          {
            'role': 'engine',
            'contents': [
              {
                'size': engineBytes[abi]!.length,
                'sha256': sha256.convert(engineBytes[abi]!).toString(),
              },
            ],
          },
        ],
      };
    }
    setUp(() async {
      temp = await Directory.systemTemp.createTemp('fat-package-');
      apk = File(p.join(temp.path, 'app.apk'));
    });
    tearDown(() => temp.delete(recursive: true));

    Future<void> write({
      List<AndroidAbi> abis = AndroidAbi.all,
      Map<String, String> trust = const {},
    }) async {
      final archive = Archive();
      void add(String name, List<int> bytes) =>
          archive.addFile(ArchiveFile(name, bytes.length, bytes));
      for (final abi in abis) {
        add(abi.libflutter, engineBytes[abi]!);
        add(abi.libapp, appBytes[abi]!);
      }
      trust.forEach((name, text) => add(name, utf8.encode(text)));
      add('assets/flutter_assets/message.txt', [7, 8]);
      add(
        'assets/flutter_assets/AssetManifest.bin',
        AssetCodec.encode({
          'message.txt': [
            {'asset': 'message.txt'},
          ],
        }),
      );
      await apk.writeAsBytes(ZipEncoder().encode(archive));
    }

    Future<Map<AndroidAbi, Map<String, dynamic>>> verify(
      List<AndroidAbi> abis, {
      Map<AndroidAbi, String>? trust,
    }) async {
      final dirs = <AndroidAbi, String>{};
      for (final abi in abis) {
        dirs[abi] = (await temp.createTemp(abi.name)).path;
      }
      return verifyBuildPackage(
        apk.path,
        dirs,
        'fixture-aapt',
        AaptFixture(temp.path),
        {for (final abi in abis) abi: engines[abi]!},
        expectedHostTrust: trust,
      );
    }

    test('gives each ABI its receipt', () async {
      await write(
        trust: {
          AndroidAbi.arm64.hostTrustAsset: 'arm64 trust',
          AndroidAbi.armeabiV7a.hostTrustAsset: 'v7a trust',
        },
      );
      final receipts = await verify(
        AndroidAbi.all,
        trust: {
          AndroidAbi.arm64: 'arm64 trust',
          AndroidAbi.armeabiV7a: 'v7a trust',
        },
      );
      expect(receipts.keys, AndroidAbi.all);
      for (final abi in AndroidAbi.all) {
        expect(
          receipts[abi]!['libapp_sha256'],
          sha256.convert(appBytes[abi]!).toString(),
        );
        for (final shared in [
          'application_id',
          'version_code',
          'apk_sha256',
          'resources',
        ]) {
          expect(
            receipts[abi]![shared],
            receipts[AndroidAbi.arm64]![shared],
            reason: shared,
          );
        }
      }
      expect(
        receipts[AndroidAbi.arm64]!['libapp_sha256'],
        isNot(receipts[AndroidAbi.armeabiV7a]!['libapp_sha256']),
      );
    });
    test('is no arm64 host', () async {
      await write();
      await expectLater(
        verify([AndroidAbi.arm64]),
        throwsA(
          isA<Failure>()
              .having((e) => e.code, 'code', 'BUILD_APK_INVALID')
              .having(
                (e) => e.message,
                'message',
                contains(
                  'The APK has native code for other ABIs than arm64-v8a, ',
                ),
              ),
        ),
      );
    });
    test('carries no trust of an ABI it was not built for', () async {
      await write(
        abis: [AndroidAbi.arm64],
        trust: {
          AndroidAbi.arm64.hostTrustAsset: 'arm64 trust',
          AndroidAbi.armeabiV7a.hostTrustAsset: 'stale',
        },
      );
      await expectLater(
        verify([AndroidAbi.arm64], trust: {AndroidAbi.arm64: 'arm64 trust'}),
        throwsA(
          isA<Failure>().having((e) => e.code, 'code', 'BUILD_APK_INVALID'),
        ),
      );
    });
    test('needs the libapp.so of every ABI', () async {
      await write();
      final archive = ZipDecoder().decodeBytes(await apk.readAsBytes());
      final kept = Archive();
      for (final file in archive) {
        if (file.name != AndroidAbi.armeabiV7a.libapp) kept.addFile(file);
      }
      await apk.writeAsBytes(ZipEncoder().encode(kept));
      await expectLater(
        verify(AndroidAbi.all),
        throwsA(
          isA<Failure>().having((e) => e.code, 'code', 'BUILD_APK_INVALID'),
        ),
      );
    });
  });
  test('a package of one host reports as it always did; of several, each '
      'host', () {
    final arm64 = {
      'status': 'build_archived',
      'application_id': 'com.example.app',
      'version_code': '3',
      'apk_sha256': 'c' * 64,
      'fingerprint': 'a' * 64,
    };
    final v7a = {...arm64, 'fingerprint': 'b' * 64};
    expect(packageReport({'arm64-v8a': arm64}), same(arm64));
    expect(packageReceipt({AndroidAbi.arm64: 'a' * 64}), isEmpty);
    expect(
      packageReceipt({
        AndroidAbi.armeabiV7a: 'b' * 64,
        AndroidAbi.arm64: 'a' * 64,
      }),
      {
        'package_abis': ['arm64-v8a', 'armeabi-v7a'],
        'host_fingerprints': {'arm64-v8a': 'a' * 64, 'armeabi-v7a': 'b' * 64},
      },
    );
    final report = packageReport({'arm64-v8a': arm64, 'armeabi-v7a': v7a});
    expect(report['status'], 'build_archived');
    expect(report['abis'], ['arm64-v8a', 'armeabi-v7a']);
    expect(report['hosts'], {'arm64-v8a': arm64, 'armeabi-v7a': v7a});
    expect(report['host_fingerprints'], {
      'arm64-v8a': 'a' * 64,
      'armeabi-v7a': 'b' * 64,
    });
    expect(report['application_id'], 'com.example.app');
    expect(report['device_verified'], false);
    expect(report.containsKey('fingerprint'), isFalse);
  });
  test(
    'schema 2 archive preserves compiler evidence and rejects receipt drift',
    () async {
      final root = (await Directory.systemTemp.createTemp('build-baseline-'))
          .path;
      addTearDown(() => Directory(root).delete(recursive: true));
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
