// Copies projects (attrib on Windows) and makes junctions with cmd in
// subprocesses: slow under load.
@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:flutter_patcher/src/cli/core.dart';
import 'package:flutter_patcher/src/cli/build/line_endings.dart';
import 'package:flutter_patcher/src/cli/build/workspace.dart';
import 'package:flutter_patcher/src/cli/patch/pipeline.dart';
import 'package:flutter_patcher/src/cli/patch/rules.dart';
import 'package:flutter_patcher/src/cli/sdk/package_inputs.dart';

import 'host_tools.dart';

Future<String> app(String name) async {
  final root = (await Directory.systemTemp.createTemp(name)).path;
  addTearDown(() => Directory(root).delete(recursive: true));
  await File(p.join(root, 'app/pubspec.yaml'))
      .create(recursive: true)
      .then((f) => f.writeAsString('name: app\n'));
  return root;
}

Matcher failsWith(String code) =>
    throwsA(isA<Failure>().having((f) => f.code, 'code', code));

/// Windows junctions need no privilege, unlike symbolic links. On a
/// computer with security software watching, `mklink /J` was refused now
/// and then ("Access is denied") in a whole-file run and never alone: it is
/// tried once more after a pause, and a failure says what was run, on which
/// paths, and what each try printed.
Future<void> junction(String link, String target) async {
  final args = ['/c', 'mklink', '/J', p.normalize(link), p.normalize(target)];
  final tries = <String>[];
  for (var attempt = 1; attempt <= 2; attempt++) {
    final result = await Process.run('cmd', args);
    if (result.exitCode == 0) return;
    tries.add(
      'try $attempt: exit ${result.exitCode}: '
      '${'${result.stdout}${result.stderr}'.trim()}',
    );
    if (attempt == 1) await Future<void>.delayed(const Duration(seconds: 1));
  }
  fail(
    'cmd ${args.join(' ')} failed; link exists: '
    '${FileSystemEntity.typeSync(link, followLinks: false)}, target exists: '
    '${Directory(target).existsSync()}\n${tries.join('\n')}',
  );
}

void main() {
  test(
    'a directory differing from an excluded name only by case is rejected',
    () async {
      final root = await app('case-variant-');
      await Directory(p.join(root, 'app/build/outputs'))
          .create(recursive: true);
      final work = BuildWorkspace(p.join(root, 'copy'));
      await work.copyPackage(p.join(root, 'app'), application: true);
      expect(
        await Directory(p.join(root, 'copy/project/build')).exists(),
        false,
      );

      await Directory(p.join(root, 'app/lib/.Dart_Tool'))
          .create(recursive: true);
      await expectLater(
        BuildWorkspace(p.join(root, 'copy2'))
            .copyPackage(p.join(root, 'app'), application: true),
        failsWith('BUILD_PROJECT_INVALID'),
      );
    },
  );

  test(
    'native package inputs reject a case variant of a generated directory',
    () async {
      final root = (await Directory.systemTemp.createTemp('native-case-')).path;
      addTearDown(() => Directory(root).delete(recursive: true));
      await File(
        p.join(root, 'pubspec.yaml'),
      ).writeAsString('name: plugin\nversion: 1.0.0\nflutter:\n  plugin: {}\n');
      await Directory(p.join(root, 'android/Build')).create(recursive: true);
      final config = p.join(root, 'config.json');
      await writeObject(config, {
        'configVersion': 2,
        'packages': [
          {
            'name': 'plugin',
            'rootUri': Directory(root).uri.toString(),
            'packageUri': 'lib/',
          },
        ],
      });
      await expectLater(
        packageInputs(config),
        failsWith('PACKAGE_INPUT_INVALID'),
      );
    },
  );

  test(
    'CRLF Dart sources are listed; excluded directories are ignored',
    () async {
      final root = await app('crlf-');
      final project = p.join(root, 'app');
      await File(p.join(project, 'lib/main.dart'))
          .create(recursive: true)
          .then((f) => f.writeAsString('void main() {}\n'));
      expect(await crlfDartSources(project), isEmpty);
      await File(p.join(project, 'lib/src/b.dart'))
          .create(recursive: true)
          .then((f) => f.writeAsBytes(utf8.encode('void b() {}\r\n')));
      await File(p.join(project, 'build/generated.dart'))
          .create(recursive: true)
          .then((f) => f.writeAsBytes(utf8.encode('void g() {}\r\n')));
      expect(await crlfDartSources(project), ['lib/src/b.dart']);
    },
  );

  test(
    'a junction inside the project or the cache path is rejected',
    () async {
      final root = await app('junction-');
      final outside = p.join(root, 'outside');
      await Directory(outside).create();
      await junction(p.join(root, 'app/lib'), outside);
      await expectLater(
        BuildWorkspace(p.join(root, 'copy'))
            .copyPackage(p.join(root, 'app'), application: true),
        failsWith('BUILD_PROJECT_INVALID'),
      );

      final cache = p.join(root, 'cache');
      await junction(cache, outside);
      await expectLater(
        rejectLinks(p.join(cache, 'doctor.lock')),
        failsWith('CACHE_INVALID'),
      );
    },
    skip: Platform.isWindows
        ? skipUnlessDirectoryLinks
        : 'Junctions exist only on Windows',
  );

  test('a computer that refuses directory links skips the tests that make '
      'them, saying why', () {
    expect(
      directoryLinkProblem({
        'Link.create': (link, target) => throw FileSystemException(
          'Cannot create link',
          link,
          const OSError('Access is denied.', 5),
        ),
      }),
      allOf(
        contains('Link.create'),
        contains('Access is denied.'),
        contains('not a flutter_patcher failure'),
      ),
    );
    expect(
      directoryLinkProblem({'nothing': (link, target) {}}),
      contains('no link was made'),
    );
  });

  test('a path through a link is refused as the kind of path it is', () async {
    final root = await app('link-kinds-');
    final link = p.join(root, 'link');
    if (Platform.isWindows) {
      await junction(link, root);
    } else {
      await Link(link).create(root);
    }
    Matcher refused(String kind) => throwsA(
      isA<Failure>()
          .having((f) => f.code, 'code', 'CACHE_INVALID')
          .having(
            (f) => f.message,
            'message',
            allOf(
              startsWith('$kind contains a symbolic link: '),
              contains(link),
            ),
          ),
    );
    // --project through the link.
    await expectLater(
      BuildWorkspace(p.join(root, 'copy'))
          .copyPackage(p.join(link, 'app'), application: true),
      refused('Project path'),
    );
    // --out through the link, for a patch and for a build.
    await expectLater(
      PatchRequest(
        project: p.join(root, 'app'),
        output: p.join(link, 'out'),
        moduleId: 1,
        minBuild: 1,
        abi: 'arm64-v8a',
      ).validate(),
      refused('Output path'),
    );
    // The cache itself.
    await expectLater(
      rejectLinks(p.join(link, 'cache', 'doctor.lock')),
      refused('Cache path'),
    );
  }, skip: skipUnlessDirectoryLinks);

  test('the Gradle wrapper Flutter injects and IDE files are not native '
      'inputs; the wrapper properties are', () async {
    final root = (await Directory.systemTemp.createTemp('wrapper-')).path;
    addTearDown(() => Directory(root).delete(recursive: true));
    Future<void> put(String path) =>
        File(p.join(root, 'app', path))
            .create(recursive: true)
            .then((f) => f.writeAsString(path));
    await put('pubspec.yaml');
    await File(p.join(root, 'app/pubspec.yaml'))
        .writeAsString('name: app\nversion: 1.0.0+1\n');
    for (final path in [
      'android/app/build.gradle.kts',
      'android/gradle/wrapper/gradle-wrapper.properties',
      'android/gradlew',
      'android/gradlew.bat',
      'android/gradle/wrapper/gradle-wrapper.jar',
      'android/app_android.iml',
      'android/.kotlin/sessions/kotlin-compiler-1.salive',
      'android/.idea/workspace.xml',
      'ios/Runner/AppDelegate.swift',
      'ios/Runner.xcodeproj/xcuserdata/me.xcuserdatad/a.xcscheme',
    ]) {
      await put(path);
    }
    final config = p.join(root, 'package_config.json');
    await File(config).writeAsString(
      jsonEncode({
        'packages': [
          {'name': 'app', 'rootUri': 'app'},
        ],
      }),
    );
    final inputs = await packageInputs(config, application: 'app');
    expect(((inputs['app'] as Map)['native_files'] as Map).keys, [
      'android/app/build.gradle.kts',
      'android/gradle/wrapper/gradle-wrapper.properties',
      'ios/Runner/AppDelegate.swift',
    ]);
  });

  test('a plugin digest covers every file outside lib/ that reaches a build', () async {
    final root = (await Directory.systemTemp.createTemp('outside-lib-')).path;
    addTearDown(() => Directory(root).delete(recursive: true));
    Future<void> put(String path, String text) =>
        File(p.join(root, 'plugin', path))
            .create(recursive: true)
            .then((f) => f.writeAsString(text));
    await put(
      'pubspec.yaml',
      'name: plugin\nversion: 1.0.0\nflutter:\n  plugin:\n    ffiPlugin: true\n',
    );
    await put('lib/plugin.dart', 'int one() => 1;');
    await put('src/plugin.c', 'int one(void) { return 1; }');
    await put('android/build.gradle', 'android {}');
    await put('README.md', 'one');
    await put('test/plugin_test.dart', 'void main() {}');
    await put('example/lib/main.dart', 'void main() {}');
    final config = p.join(root, 'package_config.json');
    await File(config).writeAsString(
      jsonEncode({
        'packages': [
          {'name': 'plugin', 'rootUri': 'plugin'},
        ],
      }),
    );
    Future<Object?> digest() async =>
        ((await packageInputs(config))['plugin'] as Map)['outside_lib_sha256'];
    final first = await digest();
    expect(first, isA<String>());
    // Dart code, the version, documentation, tests and the example are not it.
    await put('lib/plugin.dart', 'int one() => 2;');
    await put(
      'pubspec.yaml',
      'name: plugin\nversion: 1.0.1\nflutter:\n  plugin:\n    ffiPlugin: true\n',
    );
    await put('README.md', 'two');
    await put('test/plugin_test.dart', 'void main() { }');
    await put('example/lib/main.dart', 'void main() { }');
    expect(await digest(), first);
    // Native sources are, wherever the package keeps them.
    await put('src/plugin.c', 'int one(void) { return 2; }');
    final changed = await digest();
    expect(changed, isNot(first));
    await put('tool/gen.dart', 'void main() {}');
    expect(await digest(), isNot(changed));
  });

  group('a local plugin in another checkout', () {
    // `flutter create --template=plugin`, used through a path dependency.
    late String root, config;
    Future<void> put(String path, String text) =>
        File(p.join(root, 'packages', 'my_plugin', path))
            .create(recursive: true)
            .then((f) => f.writeAsString(text));
    Future<void> delete(String path) =>
        File(p.join(root, 'packages', 'my_plugin', path)).delete();
    // Git-ignored, written by Flutter, Gradle and IDEs where the plugin was
    // opened or built: the computer that built the host had them.
    const generated = {
      'android/local.properties': 'flutter.sdk=/home/fox/flutter',
      'android/my_plugin_android.iml': '<module/>',
      'my_plugin.iml': '<module/>',
      'android/.idea/workspace.xml': '<project/>',
      'android/gradlew': '#!/bin/sh',
      'android/gradle/wrapper/gradle-wrapper.jar': 'jar',
      'android/.kotlin/sessions/a.salive': '',
      '.flutter-plugins-dependencies': '{"date_created":"now"}',
      '.DS_Store': 'finder',
    };
    // A path plugin's sources, before and after a change.
    Future<({Map<String, dynamic> inputs, Map<String, Object> sources})>
    read() async => (
      inputs: await packageInputs(config, application: 'app'),
      sources: await pluginSources(config),
    );
    PatchFacts compare(
      ({Map<String, dynamic> inputs, Map<String, Object> sources}) now,
      ({Map<String, dynamic> inputs, Map<String, Object> sources}) built, {
      String strategy = 'so',
      bool recorded = true,
      String platform = 'android',
    }) {
      final f = PatchFacts(strategy, platform, 'work');
      compareInputs(
        now.inputs,
        built.inputs,
        'app',
        f,
        platform: platform,
        sources: recorded ? now.sources : null,
        recordedSources: recorded ? built.sources : null,
      );
      return f;
    }

    setUp(() async {
      root = await app('plugin-checkout-');
      await File(p.join(root, 'app', 'pubspec.yaml')).writeAsString(
        'name: app\nversion: 1.0.0+1\n'
        'dependencies:\n  my_plugin:\n    path: ../packages/my_plugin\n',
      );
      await put(
        'pubspec.yaml',
        'name: my_plugin\nversion: 0.0.1\nflutter:\n  plugin:\n    platforms:\n'
            '      android:\n        package: com.example.my_plugin\n'
            '        pluginClass: MyPlugin\n',
      );
      await put('lib/my_plugin.dart', 'String hello() => "v1";');
      await put('android/build.gradle', 'android {}');
      await put('android/settings.gradle', 'rootProject.name = "my_plugin"');
      await put(
        'android/src/main/kotlin/com/example/my_plugin/MyPlugin.kt',
        'class MyPlugin',
      );
      await put(
        'android/src/test/kotlin/com/example/my_plugin/MyPluginTest.kt',
        'class MyPluginTest',
      );
      await put(
        'android/src/androidTest/kotlin/com/example/my_plugin/E2E.kt',
        'class E2E',
      );
      await put('test/my_plugin_test.dart', 'void main() {}');
      await put('example/android/local.properties', 'sdk.dir=/sdk');
      config = p.join(root, 'package_config.json');
      await File(config).writeAsString(
        jsonEncode({
          'packages': [
            {'name': 'app', 'rootUri': 'app'},
            {'name': 'my_plugin', 'rootUri': 'packages/my_plugin'},
          ],
        }),
      );
    });

    test('is the same plugin without the files its tools generated', () async {
      for (final entry in generated.entries) {
        await put(entry.key, entry.value);
      }
      final built = await read();
      for (final path in generated.keys) {
        await delete(path);
      }
      final clone = await read();
      expect(clone.sources, built.sources);
      for (final strategy in ['so', 'bytecode']) {
        final f = compare(clone, built, strategy: strategy);
        expect(f.nativeDependencies, isEmpty, reason: strategy);
        expect(f.changed, isEmpty, reason: strategy);
        PatchRules().check(PatchStage.inputs, f);
      }
      // An IDE writing them anew where the host was built.
      for (final entry in generated.entries) {
        await put(entry.key, '${entry.value} edited');
      }
      expect(compare(await read(), built).nativeDependencies, isEmpty);
    });

    test('changes with its Android sources, not its Android tests', () async {
      final built = await read();
      await put(
        'android/src/test/kotlin/com/example/my_plugin/MyPluginTest.kt',
        'class MyPluginTest { fun more() {} }',
      );
      await put(
        'android/src/androidTest/kotlin/com/example/my_plugin/E2E.kt',
        'class E2E { fun more() {} }',
      );
      for (final strategy in ['so', 'bytecode']) {
        expect(
          compare(await read(), built, strategy: strategy).nativeDependencies,
          isEmpty,
          reason: strategy,
        );
      }
      await put(
        'android/src/main/kotlin/com/example/my_plugin/MyPlugin.kt',
        'class MyPlugin { fun more() {} }',
      );
      for (final strategy in ['so', 'bytecode']) {
        final f = compare(await read(), built, strategy: strategy);
        expect(f.nativeDependencies, ['my_plugin'], reason: strategy);
        expect(
          () => PatchRules().check(PatchStage.inputs, f),
          throwsA(
            isA<Failure>()
                .having((e) => e.code, 'code', 'PATCH_NATIVE_CHANGE')
                .having((e) => e.message, 'message', contains('my_plugin')),
          ),
        );
      }
      // A build script outside android/ is a source too.
      final again = await read();
      await put('android/build.gradle', 'android { namespace "x" }');
      expect(compare(await read(), again).nativeDependencies, ['my_plugin']);
    });

    test(
      'of a host that did not record its sources is compared as before',
      () async {
        for (final entry in generated.entries) {
          await put(entry.key, entry.value);
        }
        final built = await read();
        // What such a host recorded: package inputs alone, which this
        // flutter_patcher still writes as it did.
        expect(
          (built.inputs['my_plugin'] as Map)['outside_lib_sha256'],
          isA<String>(),
        );
        // Unchanged: no change.
        expect(
          compare(await read(), built, recorded: false).nativeDependencies,
          isEmpty,
        );
        // Its generated files gone, as when it was before.
        await delete('my_plugin.iml');
        expect(
          compare(await read(), built, recorded: false).nativeDependencies,
          ['my_plugin'],
        );
      },
    );

    test('from the pub cache is compared as before', () async {
      // A hosted plugin has no generated files: both digests see the same.
      final built = await read();
      expect(compare(await read(), built).nativeDependencies, isEmpty);
      expect(
        compare(await read(), built, recorded: false).nativeDependencies,
        isEmpty,
      );
      await put(
        'android/src/main/kotlin/com/example/my_plugin/MyPlugin.kt',
        'class MyPlugin2',
      );
      for (final recorded in [true, false]) {
        expect(
          compare(await read(), built, recorded: recorded).nativeDependencies,
          ['my_plugin'],
          reason: '$recorded',
        );
      }
      // Its Dart code alone, in an SO host: carried in libapp.so.
      final dart = await read();
      await put('lib/my_plugin.dart', 'String hello() => "v2";');
      await put(
        'pubspec.yaml',
        'name: my_plugin\nversion: 0.0.2\nflutter:\n  plugin:\n    platforms:\n'
            '      android:\n        package: com.example.my_plugin\n'
            '        pluginClass: MyPlugin\n',
      );
      for (final recorded in [true, false]) {
        final f = compare(await read(), dart, recorded: recorded);
        expect(f.nativeDependencies, isEmpty, reason: '$recorded');
        expect(f.changed, ['dependency:my_plugin'], reason: '$recorded');
      }
    });

    test('records its sources in the build inputs, where an older '
        'flutter_patcher does not look', () async {
      final sources = await pluginSources(config);
      expect(sources.keys, ['my_plugin']);
      final receipt = {
        'build_inputs': {'schema': 1, pluginSourcesKey: sources},
      };
      expect(recordedPluginSources(receipt), sources);
      expect(
        recordedPluginSources({
          'build_inputs': {'schema': 1},
        }),
        isNull,
      );
      expect(recordedPluginSources(const {}), isNull);
    });

    // What `git clone` with core.autocrlf=true makes of an LF file.
    String crlf(String text) => text.replaceAll('\n', '\r\n');
    const kotlin = 'android/src/main/kotlin/com/example/my_plugin/MyPlugin.kt';
    const kotlinText = 'package com.example.my_plugin\n\nclass MyPlugin\n';
    // The PATCH_NATIVE_CHANGE message of comparing [now] with [built], as a
    // patch reports it: after the files are judged for line endings.
    Future<String> refusal(
      ({Map<String, dynamic> inputs, Map<String, Object> sources}) now,
      ({Map<String, dynamic> inputs, Map<String, Object> sources}) built, {
      String strategy = 'so',
      bool recorded = true,
    }) async {
      final f = compare(now, built, strategy: strategy, recorded: recorded);
      await pluginLineEndingChanges(config, f);
      try {
        PatchRules().check(PatchStage.inputs, f);
      } on Failure catch (e) {
        expect(e.code, 'PATCH_NATIVE_CHANGE');
        return e.message;
      }
      fail('not refused');
    }

    test('is the same plugin when Git checks its documentation and Flutter '
        'metadata out with CRLF', () async {
      // Tracked by Git, so a clone has them, but no build reads them: the
      // Flutter tool's migration state, documentation, Git's own files.
      const docs = {
        '.metadata':
            '# This file tracks properties of this Flutter project.\n'
            'version:\n  revision: "abc"\n  channel: "stable"\n',
        'README.md': '# my_plugin\n',
        'README': 'my_plugin\n',
        'CHANGELOG.md': '## 0.0.1\n',
        'CHANGELOG': '0.0.1\n',
        'LICENSE': 'TODO: Put a short description of the license here.\n',
        'AUTHORS': 'fox\n',
        '.gitignore': 'build/\n.dart_tool/\n',
        '.gitattributes': '* text=auto\n',
        '.pubignore': 'example/\n',
      };
      for (final entry in docs.entries) {
        await put(entry.key, entry.value);
      }
      final built = await read();
      final files = built.sources['my_plugin'] as Map;
      for (final name in docs.keys) {
        expect(files.containsKey(name), isFalse, reason: name);
      }
      for (final entry in docs.entries) {
        await put(entry.key, crlf(entry.value));
      }
      final clone = await read();
      expect(clone.sources, built.sources);
      for (final strategy in ['so', 'bytecode']) {
        final f = compare(clone, built, strategy: strategy);
        expect(f.nativeDependencies, isEmpty, reason: strategy);
        expect(f.changed, isEmpty, reason: strategy);
      }
      // A new version of its Dart code in the clone: carried in an SO patch.
      await put('lib/my_plugin.dart', 'String hello() => "v2";');
      await put(
        'pubspec.yaml',
        'name: my_plugin\nversion: 0.0.2\nflutter:\n  plugin:\n    platforms:\n'
            '      android:\n        package: com.example.my_plugin\n'
            '        pluginClass: MyPlugin\n',
      );
      final f = compare(await read(), built);
      expect(f.nativeDependencies, isEmpty);
      expect(f.changed, ['dependency:my_plugin']);
      // Only the new digest leaves them out: a host that did not record it
      // is compared by outside_lib_sha256, as it always was.
      expect(
        (clone.inputs['my_plugin'] as Map)['outside_lib_sha256'],
        isNot((built.inputs['my_plugin'] as Map)['outside_lib_sha256']),
      );
      expect(compare(clone, built, recorded: false).nativeDependencies, [
        'my_plugin',
      ]);
    });

    test('with native files that differ only in line endings is refused '
        'with how to check them out', () async {
      const c = 'int one(void) {\n  return 1;\n}\n';
      await put(kotlin, kotlinText);
      await put('src/my_plugin.c', c);
      final built = await read();
      await put(kotlin, crlf(kotlinText));
      await put('src/my_plugin.c', crlf(c));
      for (final strategy in ['so', 'bytecode']) {
        expect(
          await refusal(await read(), built, strategy: strategy),
          'Native plugin files differ from the release only in line endings '
          '(CRLF/LF): my_plugin/$kotlin, my_plugin/src/my_plugin.c. Check '
          'out the sources with the line endings the host was built from '
          '(git core.autocrlf), then patch again.',
          reason: strategy,
        );
      }
      // Built from CRLF, patched from LF: the same.
      final windows = await read();
      await put(kotlin, kotlinText);
      expect(
        await refusal(await read(), windows),
        contains('only in line endings (CRLF/LF): my_plugin/$kotlin.'),
      );
    });

    test('with native files really changed names them', () async {
      await put(kotlin, kotlinText);
      final built = await read();
      await put(kotlin, '$kotlinText\nfun more() {}\n');
      for (final strategy in ['so', 'bytecode']) {
        expect(
          await refusal(await read(), built, strategy: strategy),
          'Native plugin/build hook changed: my_plugin ($kotlin)',
          reason: strategy,
        );
      }
      await put('android/src/main/kotlin/com/example/my_plugin/A.kt', 'A');
      await delete('android/settings.gradle');
      await put('src/my_plugin.c', 'int one(void);');
      expect(
        await refusal(await read(), built),
        'Native plugin/build hook changed: my_plugin ('
        'android/settings.gradle (removed), '
        'android/src/main/kotlin/com/example/my_plugin/A.kt (added), '
        '$kotlin, src/my_plugin.c (added))',
      );
      // A long list is cut short.
      for (var i = 0; i < 4; i++) {
        await put('src/extra_$i.c', '');
      }
      expect(
        await refusal(await read(), built),
        endsWith('src/extra_1.c (added) (+3 more))'),
      );
    });

    test('with some files changed and others only in line endings lists '
        'the changes first', () async {
      await put(kotlin, kotlinText);
      await put('android/build.gradle', 'android {\n}\n');
      final built = await read();
      await put('android/build.gradle', 'android {\n  namespace "x"\n}\n');
      await put(kotlin, crlf(kotlinText));
      expect(
        await refusal(await read(), built),
        'Native plugin/build hook changed: my_plugin (android/build.gradle); '
        'rebuild host. Others differ from the release only in line endings '
        '(CRLF/LF): my_plugin/$kotlin; check them out with the line endings '
        'the host was built from (git core.autocrlf).',
      );
    });

    test('in an Android patch leaves out its other platforms and its '
        'repository configuration, not what a build may use', () async {
      // What no Android build of an app reads: the other platforms' code,
      // CI workflows, the test runner's and dartdoc's settings.
      const notAndroid = {
        'ios/Classes/MyPlugin.swift': 'class MyPlugin {}\n',
        'ios/my_plugin.podspec': "Pod::Spec.new do |s|\nend\n",
        'macos/Classes/MyPlugin.swift': 'class MyPlugin {}\n',
        'darwin/my_plugin/Sources/my_plugin/MyPlugin.swift': 'class P {}\n',
        'linux/my_plugin.desktop': '[Desktop Entry]\n',
        'windows/my_plugin.rc': '1 VERSIONINFO\n',
        'web/my_plugin_web.js': 'export {};\n',
        '.github/workflows/ci.yml': 'on: push\njobs: {}\n',
        'dart_test.yaml': 'tags:\n  slow:\n',
        'dartdoc_options.yaml': 'dartdoc:\n',
        '.gitlab-ci.yml': 'test:\n',
        // Pigeon's definitions: its generator reads them, and writes what
        // builds compile into lib/ and the platform directories.
        'pigeon/messages.dart': "import 'package:pigeon/pigeon.dart';\n",
        'pigeons/messages.dart': "import 'package:pigeon/pigeon.dart';\n",
      };
      // What a build may read: an FFI plugin's shared sources, a build
      // hook and the tools it imports, CMake at the root, and C and CMake
      // files under any platform's directory, which a CMakeLists.txt may
      // name (android/CMakeLists.txt compiled ../ios/Classes/*.cpp in the
      // first FFI plugin template).
      const maybeBuilt = {
        'src/my_plugin.c': 'int one(void) { return 1; }\n',
        'src/CMakeLists.txt': 'add_library(my_plugin SHARED my_plugin.c)\n',
        'hook/build.dart': 'void main() {}\n',
        'tool/gen.dart': 'void main() {}\n',
        'bin/setup.dart': 'void main() {}\n',
        'CMakeLists.txt': 'project(my_plugin)\n',
        'ios/Classes/native_add.cpp': 'int add(int a, int b) { return a+b; }\n',
        'linux/include/my_plugin/my_plugin_plugin.h': '#pragma once\n',
        'windows/CMakeLists.txt': 'project(my_plugin)\n',
        'android/src/main/cpp/CMakeLists.txt': 'add_library(n SHARED x.c)\n',
      };
      for (final entry in {...notAndroid, ...maybeBuilt}.entries) {
        await put(entry.key, entry.value);
      }
      await put(kotlin, kotlinText);
      final built = await read();
      // The host recorded every file, as before.
      final recorded = built.sources['my_plugin'] as Map;
      for (final path in [...notAndroid.keys, ...maybeBuilt.keys]) {
        expect(recorded.containsKey(path), isTrue, reason: path);
      }
      // Changed, and checked out with CRLF.
      for (final entry in notAndroid.entries) {
        await put(entry.key, crlf('${entry.value}// edited\n'));
      }
      for (final strategy in ['so', 'bytecode']) {
        final f = compare(await read(), built, strategy: strategy);
        expect(f.nativeDependencies, isEmpty, reason: strategy);
        expect(f.changed, isEmpty, reason: strategy);
        PatchRules().check(PatchStage.inputs, f);
      }
      // Added and removed alike.
      await put('ios/Classes/Extra.swift', 'class Extra {}\n');
      await delete('web/my_plugin_web.js');
      await put('.github/dependabot.yml', 'version: 2\n');
      expect(compare(await read(), built).nativeDependencies, isEmpty);
      // Each file a build may read is still a native change.
      for (final entry in maybeBuilt.entries) {
        final before = await read();
        await put(entry.key, '${entry.value}// edited\n');
        expect(
          await refusal(await read(), before),
          'Native plugin/build hook changed: my_plugin (${entry.key})',
          reason: entry.key,
        );
      }
      final before = await read();
      await put(kotlin, '$kotlinText\nfun more() {}\n');
      expect(compare(await read(), before).nativeDependencies, ['my_plugin']);
    });

    test('in an iOS patch leaves out its Android code, not darwin/ or '
        'macos/', () async {
      await put('ios/Classes/MyPlugin.swift', 'class MyPlugin {}\n');
      await put('darwin/my_plugin/Sources/P.swift', 'class P {}\n');
      await put('macos/Classes/Shared.swift', 'class Shared {}\n');
      await put('.github/workflows/ci.yml', 'on: push\n');
      final built = await read();
      await put(kotlin, '$kotlinText\nfun more() {}\n');
      await put('android/build.gradle', 'android { namespace "x" }');
      await put('android/src/main/res/values/strings.xml', '<resources/>');
      await put('.github/workflows/ci.yml', 'on: pull_request\n');
      await put('dart_test.yaml', 'tags:\n');
      await put('pigeon/messages.dart', 'class Edited {}\n');
      final f = compare(await read(), built, platform: 'ios');
      expect(f.nativeDependencies, isEmpty);
      expect(f.changed, isEmpty);
      // The same change refuses an Android patch.
      expect(compare(await read(), built).nativeDependencies, ['my_plugin']);
      for (final path in [
        'darwin/my_plugin/Sources/P.swift',
        'macos/Classes/Shared.swift',
        'ios/Classes/MyPlugin.swift',
      ]) {
        final before = await read();
        await put(path, 'class Changed {}\n');
        final f = compare(await read(), before, platform: 'ios');
        expect(f.nativeDependencies, ['my_plugin'], reason: path);
        expect(f.pluginChanges['my_plugin']!.files, [path], reason: path);
      }
    });

    test('from the pub cache, or from a host that did not record its '
        'sources, still counts every file', () async {
      await put('ios/Classes/MyPlugin.swift', 'class MyPlugin {}\n');
      final built = await read();
      await put('ios/Classes/MyPlugin.swift', 'class MyPlugin { }\n');
      // A host that recorded no sources compares outside_lib_sha256.
      expect(compare(await read(), built, recorded: false).nativeDependencies, [
        'my_plugin',
      ]);
      // One side recorded as one digest (pub's copy) compares the digest
      // of every file.
      final now = await read();
      final f = PatchFacts('so', 'android', 'work');
      compareInputs(
        now.inputs,
        built.inputs,
        'app',
        f,
        sources: now.sources,
        recordedSources: {
          'my_plugin': pluginSourceDigest(built.sources['my_plugin'])!,
        },
      );
      expect(f.nativeDependencies, ['my_plugin']);
    });

    test('of a host that did not record its sources is refused as '
        'before', () async {
      await put(kotlin, kotlinText);
      final built = await read();
      await put(kotlin, crlf(kotlinText));
      expect(
        await refusal(await read(), built, recorded: false),
        'Native plugin/build hook changed: my_plugin',
      );
    });

    test('from the pub cache keeps one digest; a local one is recorded '
        'file by file', () async {
      // A hosted package is what pub downloaded, the same bytes anywhere.
      final hosted = p.join(
        root,
        'pub-cache',
        'hosted',
        'pub.dev',
        'hosted_plugin-1.0.0',
      );
      Future<void> both(String path, String text) async {
        for (final dir in [hosted, p.join(root, 'packages', 'twin')]) {
          await File(p.join(dir, path))
              .create(recursive: true)
              .then((f) => f.writeAsString(text));
        }
      }

      await both(
        'pubspec.yaml',
        'name: hosted_plugin\nversion: 1.0.0\nflutter:\n  plugin:\n'
            '    platforms:\n      android:\n        package: com.example.h\n'
            '        pluginClass: H\n',
      );
      await both('lib/hosted_plugin.dart', 'int one() => 1;');
      await both('android/build.gradle', 'android {}\n');
      await both('android/src/main/kotlin/H.kt', 'class H\n');
      await File(config).writeAsString(
        jsonEncode({
          'packages': [
            {'name': 'app', 'rootUri': 'app'},
            {'name': 'my_plugin', 'rootUri': 'packages/my_plugin'},
            {
              'name': 'hosted_plugin',
              'rootUri': Uri.directory(hosted).toString(),
            },
            {'name': 'twin', 'rootUri': 'packages/twin'},
          ],
        }),
      );
      final built = await read();
      expect(built.sources['hosted_plugin'], isA<String>());
      expect(built.sources['my_plugin'], isA<Map>());
      expect(built.sources['twin'], isA<Map>());
      // The same files, recorded either way, are the same plugin: a host
      // built with the package from pub, patched with a local copy of it.
      expect(
        pluginSourceDigest(built.sources['twin']),
        built.sources['hosted_plugin'],
      );
      expect(
        pluginSourceDigest(built.sources['hosted_plugin']),
        built.sources['hosted_plugin'],
      );
      final f = PatchFacts('so', 'android', 'work');
      compareInputs(
        built.inputs,
        built.inputs,
        'app',
        f,
        sources: {...built.sources, 'twin': built.sources['twin']!},
        recordedSources: {
          ...built.sources,
          'twin': built.sources['hosted_plugin']!,
        },
      );
      expect(f.nativeDependencies, isEmpty);
      // Unchanged, then changed, as before.
      expect(compare(await read(), built).nativeDependencies, isEmpty);
      await File(p.join(hosted, 'android/src/main/kotlin/H.kt'))
          .writeAsString('class H2\n');
      expect(compare(await read(), built).nativeDependencies, [
        'hosted_plugin',
      ]);
      expect(
        await refusal(await read(), built),
        'Native plugin/build hook changed: hosted_plugin '
        '(android/src/main/kotlin/H.kt)',
      );
    });

    test('records a local plugin in a few bytes a file', () async {
      final sources = await pluginSources(config);
      final files = sources['my_plugin'] as Map<String, String>;
      // The plugin of setUp: its build scripts and its plugin class; its
      // tests, the example and what tools generate are not recorded.
      expect(files.keys, [
        'android/build.gradle',
        'android/settings.gradle',
        kotlin,
      ]);
      expect(files.values, everyElement(matches(RegExp(r'^[0-9a-f]{64}$'))));
      // Each file is "path":"sha256", and a comma: path + 70 bytes. Here
      // 325 bytes, where one digest is 80; `flutter create --template=plugin`
      // for Android and iOS records 13 files, 1337 bytes.
      expect(
        jsonEncode(sources).length,
        '{"my_plugin":{}}'.length +
            files.keys.fold<int>(0, (n, k) => n + k.length + 70) -
            1,
      );
      expect(jsonEncode(sources).length, 325);
    });
  });
}
