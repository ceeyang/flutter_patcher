// Runs the CLI in subprocesses, each compiling it first: slow under load.
@Timeout(Duration(minutes: 3))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'host_tools.dart';

import 'package:flutter_patcher/src/cli/cli.dart' show runCli;
import 'package:flutter_patcher/src/cli/core.dart';
import 'package:flutter_patcher/src/cli/sdk/host.dart';

void main() {
  Future<ProcessResult> cli(List<String> args) =>
      Process.run(dartVm, ['bin/flutter_patcher.dart', ...args]);

  test('help and version are usable without Flutter or a network', () async {
    final help = await cli(['--help']);
    expect(help.exitCode, 0);
    expect(help.stdout, contains('flutter_patcher doctor'));
    final version = await cli(['--version']);
    expect(version.exitCode, 0);
    expect(version.stdout, startsWith('flutter_patcher '));
  });
  test('keys requires an explicit initialization subcommand', () async {
    for (final command in ['keys']) {
      final result = await cli([command]);
      expect(result.exitCode, 2);
      expect(result.stderr, contains('USAGE_ERROR'));
    }
  });
  test('invalid options and positional arguments fail', () async {
    for (final arguments in [
      ['doctor', '--unknown'],
      ['doctor', 'unexpected'],
      ['nonsense'],
      ['build'],
      ['build', 'web'],
    ]) {
      final result = await cli(arguments);
      expect(result.exitCode, 2);
      expect(result.stderr, contains('USAGE_ERROR'));
    }
  });
  test(
    'build derives its policy from the project and needs no keys',
    () async {
      final temp = await Directory.systemTemp.createTemp('cli-policy-');
      addTearDown(() => temp.delete(recursive: true));
      final pubspec = File('${temp.path}/pubspec.yaml')
        ..writeAsStringSync('name: app\nversion: 1.0.0+3\n');
      File('${temp.path}/android/app/build.gradle.kts')
        ..createSync(recursive: true)
        ..writeAsStringSync(
          'android { defaultConfig { applicationId = "com.example.app" } }',
        );
      Future<ProcessResult> build([List<String> extra = const []]) => cli([
        'build',
        'android',
        '--project',
        temp.path,
        ...extra,
        '--out',
        '${temp.path}/out',
      ]);
      final derived = await build();
      final named = await build(['--application-id', 'com.example.app']);
      pubspec.writeAsStringSync('name: app\nversion: 1.0.0\n');
      final unnumbered = await build();
      for (final result in [derived, named]) {
        expect(result.exitCode, 2);
        // The policy came from the project and needs no key; the next
        // check is the entry point this empty project lacks.
        expect(result.stderr, contains('Target must be a Dart entry'));
      }
      expect(unnumbered.stderr, contains('build number'));
    },
    skip: HostIdentity.verified.contains(HostIdentity.current().key)
        ? false
        : 'Needs a supported host',
  );
  test(
    'what the user wrote wrong fails with its documented code',
    () async {
      final temp = await Directory.systemTemp.createTemp('cli-invalid-');
      addTearDown(() => temp.delete(recursive: true));
      File('${temp.path}/pubspec.yaml')
          .writeAsStringSync('name: app\nversion: 1.0.0+3\n');
      Future<ProcessResult> build(List<String> extra) => cli([
        'build',
        'android',
        '--project',
        temp.path,
        '--application-id',
        'com.example.app',
        ...extra,
      ]);
      for (final extra in [
        ['--version-code', '0'],
        ['--application-id', 'foo'],
      ]) {
        final result = await build(extra);
        expect(result.exitCode, 2, reason: '$extra');
        final report = jsonDecode(result.stderr as String) as Map;
        expect(report['code'], 'BUILD_CONFIG_INVALID', reason: '$extra');
        expect(report['message'], contains('"${extra[1]}"'));
      }
      File('${temp.path}/flutter_patcher.yaml').writeAsStringSync('trust: [\n');
      final built = await build([]);
      expect(built.exitCode, 2);
      expect(
        (jsonDecode(built.stderr as String) as Map)['code'],
        'CONFIG_INVALID',
      );
      for (final command in ['init', 'publish']) {
        final result = await cli([command, '--project', temp.path]);
        expect(result.exitCode, 2, reason: command);
        expect(
          result.stderr,
          allOf(
            startsWith('CONFIG_INVALID: '),
            contains('flutter_patcher.yaml'),
            contains('line '),
          ),
          reason: command,
        );
      }
    },
    skip: HostIdentity.verified.contains(HostIdentity.current().key)
        ? false
        : 'Needs a supported host',
  );
  test(
    'build, patch and doctor take a cache under --project and check its '
    'path alike',
    () async {
      // A short name: on Windows the cache path below must fit 80 characters.
      final temp = await Directory.systemTemp.createTemp('c-');
      addTearDown(() => temp.delete(recursive: true));
      // No build number and no Gradle project: build and patch stop at the
      // first thing they read of the project, after their cache.
      File('${temp.path}/pubspec.yaml').writeAsStringSync('name: app\n');
      final local = '${temp.path}/.dart_tool/flutter_patcher';
      Future<Map> failure(String command, String cache) async {
        final result = await cli([
          command,
          'android',
          '--project',
          temp.path,
          '--cache-dir',
          cache,
        ]);
        expect(result.exitCode, 2, reason: command);
        return jsonDecode(result.stderr as String) as Map;
      }

      Future<Map> doctorCheck(String cache) async {
        final result = await cli([
          'doctor',
          '--json',
          '--offline',
          '--project',
          temp.path,
          '--cache-dir',
          cache,
          '--flutter-sdk',
          '${temp.path}/no-sdk',
        ]);
        final report = jsonDecode(result.stdout as String) as Map;
        return (report['checks'] as List).cast<Map>().firstWhere(
          (c) => c['id'] == 'cache_path',
        );
      }

      // The current directory is this package, not the project.
      for (final command in ['build', 'patch']) {
        final report = await failure(command, '$local/c');
        expect(report['message'], isNot(contains('Cache must be under')));
        if ('$local/c'.length <= 80) {
          expect(report['code'], 'BUILD_CONFIG_INVALID', reason: command);
        }
        expect(
          (await failure(command, '${temp.path}/elsewhere'))['message'],
          contains('Cache must be under'),
        );
      }
      if ('$local/c'.length <= 80) {
        expect((await doctorCheck('$local/c'))['status'], 'passed');
      }

      if (!Platform.isWindows) return;
      final long = '$local/${'x' * 80}';
      final doctor = await doctorCheck(long);
      expect(doctor['status'], 'failed');
      expect(doctor['code'], 'CONFIG_INVALID');
      for (final command in ['build', 'patch']) {
        final report = await failure(command, long);
        expect(report['code'], 'CONFIG_INVALID', reason: command);
        expect(report['message'], doctor['message'], reason: command);
        expect(report['message'], contains('80'));
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
    skip: HostIdentity.verified.contains(HostIdentity.current().key)
        ? false
        : 'Needs a supported host',
  );
  test(
    'a cache that cannot be made is one failed check, and one publish '
    'failure, each naming the path and the reason',
    () async {
      final temp = await Directory.systemTemp.createTemp('cli-no-cache-');
      addTearDown(() => temp.delete(recursive: true));
      // A home under a file: nothing can be created in it, whoever runs.
      File('${temp.path}/file').writeAsStringSync('');
      final home = '${temp.path}/file/home';
      final env = {'HOME': home, 'USERPROFILE': home};
      Future<ProcessResult> at(List<String> args) => Process.run(dartVm, [
        'bin/flutter_patcher.dart',
        ...args,
      ], environment: env);

      final doctor = await at(['doctor', '--offline']);
      expect(doctor.exitCode, 1);
      final lines = (doctor.stdout as String)
          .split('\n')
          .where((line) => line.contains('cache_path'))
          .toList();
      expect(lines, hasLength(1), reason: doctor.stdout as String);
      expect(lines.single, startsWith('[failed] cache_path: '));
      // The path that stopped it: the cache, or what is in its way.
      expect(lines.single, contains('cli-no-cache-'));
      expect(lines.single, isNot(contains('Exception')));
      final errors = (doctor.stderr as String).trim().split('\n');
      expect(errors, hasLength(1), reason: doctor.stderr as String);
      expect(errors.single, contains('cli-no-cache-'));

      // A patch output to publish, in a project of its own.
      final project = '${temp.path}/app';
      final patch = '$project/patch';
      Directory(patch).createSync(recursive: true);
      File('$project/pubspec.yaml').writeAsStringSync('name: app\n');
      File('$patch/patch.json').writeAsStringSync(
        jsonEncode({
          'status': 'withdrawal_created',
          'patch_key': '-',
          'scope': {
            'application_id': 'com.example.app',
            'channel': 'production',
            'flavor': 'default',
            'version_code': '7',
            'abi': 'arm64-v8a',
            'fingerprint': 'ab' * 32,
            'strategy': 'so',
          },
        }),
      );
      final publish = await at([
        'publish',
        '--project',
        project,
        '--patch',
        patch,
        '--yes',
      ]);
      expect(publish.exitCode, 2);
      expect(publish.stdout, isEmpty);
      final message = (publish.stderr as String).trim();
      expect(message.split('\n'), hasLength(1), reason: message);
      expect(message, startsWith('PUBLISH_FAILED: '));
      expect(message, contains('cli-no-cache-'));
      expect(message, isNot(contains('check the configuration and the store')));
    },
    timeout: const Timeout(Duration(minutes: 3)),
    skip: HostIdentity.verified.contains(HostIdentity.current().key)
        ? false
        : 'Needs a supported host',
  );
  test(
    'a symbolic link in the cache fails doctor\'s cache_path check',
    () async {
      // A short name: on Windows the cache path must fit 80 characters.
      final temp = await Directory.systemTemp.createTemp('c-');
      addTearDown(() => temp.delete(recursive: true));
      File('${temp.path}/pubspec.yaml').writeAsStringSync('name: app\n');
      final cache = '${temp.path}/.dart_tool/flutter_patcher/c';
      final elsewhere = Directory('${temp.path}/elsewhere')..createSync();
      Directory(cache).createSync(recursive: true);
      // Where the artifact index is kept, linked elsewhere.
      final link = Link('$cache/index')..createSync(elsewhere.path);
      final result = await cli([
        'doctor',
        '--json',
        '--offline',
        '--project',
        temp.path,
        '--cache-dir',
        cache,
        '--flutter-sdk',
        '${temp.path}/no-sdk',
      ]);
      expect(result.exitCode, 1);
      final checks =
          ((jsonDecode(result.stdout as String) as Map)['checks'] as List)
              .cast<Map>();
      final failed = checks.singleWhere((c) => c['status'] == 'failed');
      expect(failed['id'], 'cache_path', reason: '$checks');
      expect(failed['code'], 'CACHE_INVALID');
      expect(
        failed['message'],
        allOf(contains('symbolic link'), contains('index')),
      );
      expect(checks.where((c) => c['id'] == 'cache_path'), hasLength(1));
      expect(link.existsSync(), true);
    },
    timeout: const Timeout(Duration(minutes: 3)),
    skip: HostIdentity.verified.contains(HostIdentity.current().key)
        ? skipUnlessDirectoryLinks ?? false
        : 'Needs a supported host',
  );
  group('doctor with a --flutter-sdk that is no SDK', () {
    late Directory temp;
    late List<String> args;
    setUp(() {
      // A short name: on Windows the cache path must fit 80 characters.
      temp = Directory.systemTemp.createTempSync('c-');
      File('${temp.path}/pubspec.yaml').writeAsStringSync('name: app\n');
      args = [
        'doctor',
        '--json',
        '--offline',
        '--project',
        temp.path,
        '--cache-dir',
        '${temp.path}/.dart_tool/flutter_patcher/c',
      ];
    });
    tearDown(() => temp.deleteSync(recursive: true));

    Future<Map> failedCheck(String sdk) async {
      final result = await cli([...args, '--flutter-sdk', sdk]);
      expect(result.exitCode, 1);
      final checks =
          ((jsonDecode(result.stdout as String) as Map)['checks'] as List)
              .cast<Map>();
      final failed = checks.singleWhere((c) => c['status'] == 'failed');
      expect(
        (result.stderr as String).trim(),
        '${failed['code']}: ${failed['message']}',
      );
      return failed;
    }

    test(
      'fails its flutter_sdk check with a documented code naming the path',
      () async {
        final missing = '${temp.path}/no-sdk';
        final failed = await failedCheck(missing);
        expect(failed['id'], 'flutter_sdk');
        expect(failed['code'], 'FLUTTER_NOT_FOUND');
        expect(
          failed['message'],
          allOf(
            contains(p.normalize(missing)),
            contains('does not exist'),
            isNot(contains('Exception')),
          ),
        );
        // A directory that is there but holds no Flutter.
        final empty = Directory('${temp.path}/empty')..createSync();
        final notSdk = await failedCheck(empty.path);
        expect(notSdk['code'], 'FLUTTER_NOT_FOUND');
        expect(notSdk['message'], contains('bin'));
      },
      timeout: const Timeout(Duration(minutes: 3)),
      skip: HostIdentity.verified.contains(HostIdentity.current().key)
          ? false
          : 'Needs a supported host',
    );
    test(
      'tells a terminal each step it is at',
      () async {
        final terminal = StringBuffer();
        final code = await runZoned(
          () => runCli([...args, '--flutter-sdk', '${temp.path}/no-sdk']),
          zoneValues: {progressZoneKey: terminal},
        );
        expect(code, 1);
        expect(
          terminal.toString(),
          allOf(
            startsWith('flutter_patcher: '),
            contains('cache'),
            contains('Flutter SDK'),
          ),
        );
      },
      timeout: const Timeout(Duration(minutes: 3)),
      skip: HostIdentity.verified.contains(HostIdentity.current().key)
          ? false
          : 'Needs a supported host',
    );
  });
  test(
    'build with a --flutter-sdk that is no SDK fails with that first, before '
    'any advice on the project and before it writes anything',
    () async {
      // A short name: on Windows the cache path must fit 80 characters.
      final temp = await Directory.systemTemp.createTemp('c-');
      addTearDown(() => temp.delete(recursive: true));
      File('${temp.path}/pubspec.yaml')
          .writeAsStringSync('name: app\nversion: 1.0.0+3\n');
      File('${temp.path}/lib/main.dart')
        ..createSync(recursive: true)
        ..writeAsStringSync('void main() {}\n');
      File('${temp.path}/android/app/build.gradle.kts')
        ..createSync(recursive: true)
        ..writeAsStringSync(
          'android { defaultConfig { applicationId = "com.example.app" } }',
        );
      final result = await cli([
        'build',
        'android',
        '--project',
        temp.path,
        '--cache-dir',
        '${temp.path}/.dart_tool/flutter_patcher/c',
        '--flutter-sdk',
        '${temp.path}/no-sdk',
      ]);
      expect(result.exitCode, 2);
      // One line of JSON: no WARNING (an unsigned host, a baseline kept in
      // the project) about a build that never starts.
      final lines = (result.stderr as String).trim().split('\n');
      expect(lines, hasLength(1), reason: '${result.stderr}');
      expect((jsonDecode(lines.single) as Map)['code'], 'FLUTTER_NOT_FOUND');
      expect(Directory('${temp.path}/.flutter_patcher').existsSync(), false);
    },
    timeout: const Timeout(Duration(minutes: 3)),
    skip: HostIdentity.verified.contains(HostIdentity.current().key)
        ? false
        : 'Needs a supported host',
  );
  test('an option build does not take fails as every build failure does: one '
      'line of JSON', () async {
    final result = await cli(['build', 'android', '--split-per-abi']);
    expect(result.exitCode, 2);
    expect(result.stdout, isEmpty);
    final report = jsonDecode(result.stderr as String) as Map;
    expect(
      [report['command'], report['status'], report['code']],
      ['build', 'failed', 'BUILD_CONFIG_INVALID'],
    );
    expect(report['message'], contains('--split-per-abi'));
  });
  test(
    'build ios away from a Mac is an unsupported host, whatever the project '
    'has',
    () async {
      final temp = await Directory.systemTemp.createTemp('cli-ios-');
      addTearDown(() => temp.delete(recursive: true));
      // No ios/ directory: that is not what stops this build here.
      File('${temp.path}/pubspec.yaml')
          .writeAsStringSync('name: app\nversion: 1.0.0+3\n');
      final result = await cli(['build', 'ios', '--project', temp.path]);
      expect(result.exitCode, 2);
      final report = jsonDecode(result.stderr as String) as Map;
      expect(report['code'], 'HOST_UNSUPPORTED', reason: '$report');
    },
    skip:
        Platform.isMacOS ||
            !HostIdentity.verified.contains(HostIdentity.current().key)
        ? 'Runs on the supported hosts that are no Mac'
        : false,
  );
  test(
    'unsupported host emits a structured failure',
    () async {
      final result = await cli(['doctor', '--json', '--offline']);
      expect(result.exitCode, 1);
      final report = jsonDecode(result.stdout as String) as Map;
      expect(jsonEncode(report), contains('HOST_UNSUPPORTED'));
    },
    skip: HostIdentity.verified.contains(HostIdentity.current().key)
        ? 'Runs only on hosts outside the supported matrix'
        : false,
  );
  test('verified hosts pass the gate; others are refused with the matrix', () {
    expect(HostIdentity.verified, containsAll(['linux-x64', 'windows-x64']));
    expect(HostIdentity.implemented, containsAll(HostIdentity.verified));
    if (HostIdentity.verified.contains(HostIdentity.current().key)) {
      expect(requireSupportedHost().key, HostIdentity.current().key);
    } else {
      expect(
        requireSupportedHost,
        throwsA(
          isA<Failure>().having((e) => e.code, 'code', 'HOST_UNSUPPORTED'),
        ),
      );
    }
  });
  test('each host is verified for its own platforms', () {
    Matcher refused(String text) => throwsA(
      isA<Failure>()
          .having((e) => e.code, 'code', 'HOST_UNSUPPORTED')
          .having((e) => e.message, 'message', contains(text)),
    );
    for (final host in const [
      HostIdentity('linux', 'x64'),
      HostIdentity('windows', 'x64'),
      HostIdentity('macos', 'arm64'),
    ]) {
      expect(requireSupportedHost(host: host, environment: {}), host);
      for (final target in ['android', 'ios']) {
        expect(
          requireSupportedHost(target: target, host: host, environment: {}),
          host,
        );
      }
    }
    expect(
      () => requireSupportedHost(
        host: const HostIdentity('linux', 'arm64'),
        environment: {},
      ),
      refused('Supported build hosts'),
    );
    // The maintainer switch brings up implemented hosts only.
    expect(
      () => requireSupportedHost(
        target: 'android',
        host: const HostIdentity('linux', 'arm64'),
        environment: {'FLUTTER_PATCHER_UNVERIFIED_HOST': '1'},
      ),
      refused('Supported build hosts'),
    );
  });
}
