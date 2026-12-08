// Runs Git in subprocesses: slow under load.
@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:flutter_patcher/src/cli/core.dart';
import 'package:flutter_patcher/src/cli/sdk/abis.dart';
import 'package:flutter_patcher/src/cli/sdk/artifacts.dart';
import 'package:flutter_patcher/src/cli/sdk/environment.dart';
import 'package:flutter_patcher/src/cli/sdk/host.dart';

import 'artifacts_test.dart' as fixtures;

/// A managed SDK that is already cloned: git names the selected framework
/// commit, and chmod succeeds.
class ReadySdk extends Commands {
  final String framework;
  ReadySdk(super.cache, this.framework);
  @override
  Future<String> run(
    String executable,
    List<String> args, {
    String? cwd,
    List<int>? inputBytes,
    String code = 'TOOL_FAILED',
    Duration timeout = const Duration(minutes: 15),
    Map<String, String>? extraEnvironment,
  }) async {
    if (args.contains('rev-parse')) return framework;
    if (executable == 'chmod') return '';
    throw Failure('UNEXPECTED', '$executable ${args.join(' ')}');
  }
}

/// Records git invocations and stops `prepare` at the first one.
class GitRecorder extends Commands {
  final calls = <List<String>>[];
  GitRecorder(super.cache);
  @override
  Future<String> run(
    String executable,
    List<String> args, {
    String? cwd,
    List<int>? inputBytes,
    String code = 'TOOL_FAILED',
    Duration timeout = const Duration(minutes: 15),
    Map<String, String>? extraEnvironment,
  }) async {
    calls.add(args);
    throw Failure('STOP', 'recorded');
  }

  @override
  Future<CommandResult> runResult(
    String executable,
    List<String> args, {
    String? cwd,
    List<int>? inputBytes,
    String code = 'TOOL_FAILED',
    Duration timeout = const Duration(minutes: 15),
    Map<String, String>? extraEnvironment,
    String? logPath,
  }) async {
    calls.add(args);
    throw Failure('STOP', 'recorded');
  }
}

void main() {
  const windows = HostIdentity('windows', 'x64');
  late Directory temp;
  setUp(
    () async =>
        temp = await Directory.systemTemp.createTemp('managed-sdk-eol-'),
  );
  tearDown(() => temp.delete(recursive: true));

  ArtifactStore store() => ArtifactStore(
    temp.path,
    Uri.parse('file:///unused/'),
    Uri.parse('file:///unused'),
    Downloads(offline: true),
  );

  SdkIdentity sdk(HostIdentity host) => SdkIdentity(
    temp.path,
    '3.47.2',
    'e' * 40,
    '3.13.2',
    'f' * 40,
    host: host,
  );

  Future<List<String>> clone(HostIdentity host) async {
    final commands = GitRecorder(temp.path);
    await expectLater(
      EnvironmentBuilder(
        p.join(temp.path, 'cache'),
        commands,
      ).prepare(sdk(host), store()),
      throwsA(isA<Failure>().having((f) => f.code, 'code', 'STOP')),
    );
    return commands.calls.single;
  }

  test(
    'the managed SDK is cloned from the selected SDK when it can be',
    () async {
      // The selected SDK is a git checkout holding the version's tag.
      Future<String> git(List<String> args) async {
        final result = await Process.run('git', [
          '-C',
          temp.path,
          '-c',
          'user.name=t',
          '-c',
          'user.email=t@t',
          ...args,
        ]);
        expect(result.exitCode, 0, reason: '${result.stderr}');
        return (result.stdout as String).trim();
      }

      await git(['init', '-q']);
      File(p.join(temp.path, 'README')).writeAsStringSync('sdk');
      await git(['add', 'README']);
      await git(['commit', '-q', '-m', 'sdk']);
      await git(['tag', '3.47.2']);
      final head = await git(['rev-parse', 'HEAD']);
      final commands = GitRecorder(temp.path);
      await expectLater(
        EnvironmentBuilder(p.join(temp.path, 'cache'), commands).prepare(
          SdkIdentity(
            temp.path,
            '3.47.2',
            'e' * 40,
            '3.13.2',
            head,
            host: HostIdentity.linuxX64,
          ),
          store(),
        ),
        throwsA(isA<Failure>().having((f) => f.code, 'code', 'STOP')),
      );
      expect(
        commands.calls.single,
        contains(Uri.directory(temp.path).toString()),
      );
      expect(commands.calls.single, isNot(contains(contains('github.com'))));
    },
  );

  test('Windows clones the managed SDK with LF line endings', () async {
    final args = await clone(windows);
    final at = args.indexOf('clone');
    expect(args.sublist(at + 1, at + 5), [
      '--config',
      'core.autocrlf=false',
      '--config',
      'core.eol=lf',
    ]);
  });

  test('Linux clone arguments are unchanged', () async {
    final args = await clone(HostIdentity.linuxX64);
    expect(args.where((a) => a.startsWith('core.')), isEmpty);
  });

  test('a Windows SDK cached before the LF pin is prepared again', () async {
    final marker = File(
      p.join(temp.path, 'cache/flutter/3.47.2/.flutter-patcher-sdk.json'),
    );
    await marker.parent.create(recursive: true);
    Future<String?> failure(Map<String, dynamic> state) async {
      await marker.writeAsString(jsonEncode(state));
      try {
        await EnvironmentBuilder(
          p.join(temp.path, 'cache'),
          GitRecorder(temp.path),
          offline: true,
        ).prepare(sdk(windows), store());
      } on Failure catch (f) {
        return f.code;
      }
      return null;
    }

    expect(await failure(sdk(windows).toJson()), 'SDK_NOT_READY');
    expect(
      await failure({...sdk(windows).toJson(), 'checkout_eol': 'lf'}),
      'STOP',
    );
  });

  group('every requested ABI', () {
    late fixtures.Fixture fixture;
    late Map<String, dynamic> arm64, v7a;
    late ArtifactStore releases;
    late String cache;
    const v7aBuildId = '1b2c3d4e-5f60-4718-9a2b-3c4d5e6f7081';
    final selected = fixtures.sdk;
    final engineVersion = '1.0.0-${selected.engine}';
    final v7aSnapshot = [127, 69, 76, 70, 2, 1, ...List.filled(26, 7)];

    setUp(() async {
      fixture = fixtures.Fixture();
      arm64 = fixture.engine;
      v7a = fixture.v7a()..['build_id'] = v7aBuildId;
      cache = p.join(temp.path, 'cache');
      releases =
          ArtifactStore(
            p.join(temp.path, 'store'),
            Uri.parse('file:///unused/'),
            Uri.parse('file:///unused'),
            Downloads(offline: true),
          )..select([
            ArtifactRelease('engine-3.47.2-930ce683', 'a' * 64),
            ArtifactRelease('engine-armeabi-v7a-3.47.2-1b2c3d4e', 'a' * 64),
          ]);
      for (final kind in ['engine', 'engine-armeabi-v7a']) {
        for (final entry in fixture.bytes.entries) {
          final file = File(releases.file(selected, kind, entry.key));
          await file.parent.create(recursive: true);
          await file.writeAsBytes(
            kind != 'engine' && entry.key == 'gen_snapshot-linux-x64'
                ? v7aSnapshot
                : entry.value,
          );
        }
      }
      // A managed SDK cloned and precached earlier.
      await writeObject(
        p.join(cache, 'flutter', selected.version, '.flutter-patcher-sdk.json'),
        {
          ...selected.toJson(),
          'precached': ['android'],
        },
      );
    });

    /// The embedding POM a mirror at [id] already holds (no download).
    Future<void> seedPom(String id) async {
      final pom = p.join(
        cache,
        'mirrors',
        selected.version,
        id,
        'download.flutter.io/io/flutter/flutter_embedding_release',
        engineVersion,
        'flutter_embedding_release-$engineVersion.pom',
      );
      await Directory(p.dirname(pom)).create(recursive: true);
      await File(pom).writeAsString(
        '<project><groupId>io.flutter</groupId>'
        '<artifactId>flutter_embedding_release</artifactId>'
        '<version>$engineVersion</version>'
        '<dependencies><dependency>x</dependency></dependencies></project>',
      );
      await File('$pom.sha256').writeAsString('${await hashFile(pom)}\n');
    }

    Future<List<String>> listed(String root) async =>
        (await Directory(root)
              .list(recursive: true)
              .where((e) => e is File)
              .map((e) => p.relative(e.path, from: root).replaceAll('\\', '/'))
              .toList())
          ..sort();

    EnvironmentBuilder builder() => EnvironmentBuilder(
      cache,
      ReadySdk(temp.path, selected.framework),
      offline: true,
    );

    test('the mirror id names each build in canonical order', () {
      expect(mirrorId({AndroidAbi.arm64: arm64}), arm64['build_id']);
      expect(
        mirrorId({AndroidAbi.armeabiV7a: v7a, AndroidAbi.arm64: arm64}),
        '${arm64['build_id']}+$v7aBuildId',
      );
    });

    test('an arm64 build prepares what it always did', () async {
      final id = arm64['build_id'] as String;
      await seedPom(id);
      final managed = await builder().prepare(
        selected,
        releases,
        android: {AndroidAbi.arm64: arm64},
      );
      expect(
        await File(p.join(managed, selected.host.genSnapshotInstall))
            .readAsBytes(),
        fixture.bytes['gen_snapshot-linux-x64'],
      );
      expect(
        await File(
          p.join(
            managed,
            selected.host.genSnapshotInstallFor(AndroidAbi.armeabiV7a),
          ),
        ).exists(),
        false,
      );
      final root = await builder().mirror(selected, releases, {
        AndroidAbi.arm64: arm64,
      });
      expect(root, p.join(cache, 'mirrors', selected.version, id));
      final maven = 'download.flutter.io/io/flutter';
      expect(await listed(root), [
        '$maven/arm64_v8a_release/$engineVersion/'
            'arm64_v8a_release-$engineVersion.jar',
        '$maven/arm64_v8a_release/$engineVersion/'
            'arm64_v8a_release-$engineVersion.pom',
        '$maven/flutter_embedding_release/$engineVersion/'
            'flutter_embedding_release-$engineVersion.jar',
        '$maven/flutter_embedding_release/$engineVersion/'
            'flutter_embedding_release-$engineVersion.pom',
        '$maven/flutter_embedding_release/$engineVersion/'
            'flutter_embedding_release-$engineVersion.pom.sha256',
      ]);
      expect(
        await File(
          p.join(
            root,
            '$maven/arm64_v8a_release/$engineVersion/'
            'arm64_v8a_release-$engineVersion.jar',
          ),
        ).readAsBytes(),
        fixture.bytes['libflutter-arm64_v8a-release.jar'],
      );
    });

    test('a fat build installs each ABI\'s gen_snapshot and mirrors both '
        'engines with one embedding', () async {
      final id = '${arm64['build_id']}+$v7aBuildId';
      await seedPom(id);
      final managed = await builder().prepare(
        selected,
        releases,
        android: {AndroidAbi.arm64: arm64, AndroidAbi.armeabiV7a: v7a},
      );
      final installed = selected.host.genSnapshotInstallFor(
        AndroidAbi.armeabiV7a,
      );
      expect(installed, contains('android-arm-release/'));
      expect(await File(p.join(managed, installed)).readAsBytes(), v7aSnapshot);
      expect(
        await File(p.join(managed, selected.host.genSnapshotInstall))
            .readAsBytes(),
        fixture.bytes['gen_snapshot-linux-x64'],
      );
      final root = p.join(cache, 'mirrors', selected.version, id);
      final maven = 'download.flutter.io/io/flutter';
      final files = await listed(root);
      expect(files.where((f) => f.endsWith('.jar')), [
        '$maven/arm64_v8a_release/$engineVersion/'
            'arm64_v8a_release-$engineVersion.jar',
        '$maven/armeabi_v7a_release/$engineVersion/'
            'armeabi_v7a_release-$engineVersion.jar',
        '$maven/flutter_embedding_release/$engineVersion/'
            'flutter_embedding_release-$engineVersion.jar',
      ]);
      expect(
        await File(
          p.join(
            root,
            '$maven/armeabi_v7a_release/$engineVersion/'
            'armeabi_v7a_release-$engineVersion.jar',
          ),
        ).readAsBytes(),
        fixture.bytes['libflutter-armeabi_v7a-release.jar'],
      );
      expect(
        files,
        contains(
          '$maven/armeabi_v7a_release/$engineVersion/'
          'armeabi_v7a_release-$engineVersion.pom',
        ),
      );
    });
  });
}
