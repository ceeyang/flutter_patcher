import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:flutter_patcher/src/cli/core.dart';
import 'package:flutter_patcher/src/cli/baseline/archive.dart';
import 'package:flutter_patcher/src/cli/baseline/manifest.dart';
import 'package:flutter_patcher/src/cli/baseline/repository.dart';
import 'package:flutter_patcher/src/cli/baseline/split.dart';
import 'package:flutter_patcher/src/cli/build/defines.dart';
import 'package:flutter_patcher/src/cli/build/host_policy.dart';
import 'package:flutter_patcher/src/cli/build/outputs.dart';
import 'package:flutter_patcher/src/cli/patch/libapp.dart';
import 'package:flutter_patcher/src/cli/patch/pipeline.dart';
import 'package:flutter_patcher/src/cli/sdk/abis.dart';
import 'package:flutter_patcher/src/cli/sdk/package_inputs.dart'
    show pluginSourcesKey;

import 'baseline_test.dart' as base;
import 'release_fixture.dart';

const _inputs = {
  'schema': 1,
  'target': 'lib/main_paid.dart',
  'dart_defines': {'API': 'prod'},
  'builtin_defines': {'FLUTTER_BUILD_NUMBER': '42'},
  'flutter_args': ['-Pk=v'],
};

void main() {
  final f = ReleaseFixture();
  setUp(f.setUp);
  tearDown(f.tearDown);
  final key = base64Encode(List.filled(32, 1));
  HostPolicy policy({Map<String, String> change = const {}}) => HostPolicy({
    'schema': '2',
    'application_id': 'com.example.app',
    'version_code': '42',
    'channel': 'stable',
    'flavor': 'prod',
    'abi': 'arm64-v8a',
    'strategy': 'so',
    'fptc_key': base.testPublicKey,
    ...change,
  });
  Future<Map<String, dynamic>> saveSo({
    HostPolicy? host,
    Map<String, dynamic> receipt = const {},
  }) async {
    final selected = host ?? policy();
    await File(p.join(f.input, 'host_policy.json'))
        .writeAsString(selected.canonical);
    final m = base.metadata();
    return f.repository.saveSo(
      f.input,
      {
        'application_id': 'com.example.app',
        'public_key': base.testPublicKey,
        'libapp_sha256': await hashFile(p.join(f.input, 'libapp.so')),
        'resources': {'schema': 1, 'files': {}, 'manifest': {}},
        'package_inputs': {},
        'apk_sha256': 'e' * 64,
        'build_host': {'os': 'linux', 'arch': 'x64'},
        'crlf_dart_sources': [],
        ...receipt,
      },
      selected,
      flutterVersion: m['flutter_version'] as String,
      engineCommit: m['engine_commit'] as String,
      buildId: m['build_id'] as String,
    );
  }

  test('an SO host archives one release object and resolves without a compile object', () async {
    final result = await saveSo();
    final m = base.metadata();
    expect(result['strategy'], 'so');
    expect(
      result['fingerprint'],
      soFingerprint(
        m['flutter_version'] as String,
        m['engine_commit'] as String,
        m['build_id'] as String,
        policy().digest,
      ),
    );
    expect(
      (await f.stored()).keys,
      unorderedEquals([
        'release-prod-42-arm64-v8a.tar.gz',
        'apk-${'e' * 64}.json',
      ]),
    );
    final fresh = BaselineRepository(p.join(f.temp.path, 'fresh'), f.store);
    final resolved = await fresh.resolve('prod', '42');
    expect(resolved.strategy, 'so');
    expect(resolved.fingerprint, result['fingerprint']);
    expect(resolved.receipt['public_key'], base.testPublicKey);
    expect((await fresh.verifyRelease('prod', '42'))['strategy'], 'so');
  });

  test(
    'the same SO build is existing; other content needs a new versionCode',
    () async {
      await saveSo();
      expect((await saveSo())['release_status'], 'existing');
      await File(p.join(f.input, 'libapp.so')).writeAsString('other binary');
      await expectLater(saveSo(), fails('BASELINE_RELEASE_CONFLICT'));
    },
  );

  test('a patch reads the build inputs its SO host recorded', () async {
    await saveSo(receipt: {'build_inputs': _inputs});
    final fresh = BaselineRepository(p.join(f.temp.path, 'fresh'), f.store);
    final host = BuildInputs.read(
      (await fresh.resolve('prod', '42')).receipt,
      flavor: 'prod',
      target: 'lib/main.dart',
    );
    expect(host.recorded, isTrue);
    expect(host.toJson(), _inputs);
    await expectLater(
      saveSo(
        receipt: {
          'build_inputs': {
            ..._inputs,
            'dart_defines': {'API': 'staging'},
          },
        },
      ),
      fails('BASELINE_RELEASE_CONFLICT'),
    );
    await expectLater(saveSo(), fails('BASELINE_RELEASE_CONFLICT'));
  });

  test(
    'an SO host of a package of several hosts records the package',
    () async {
      final v7a = policy(change: {'abi': 'armeabi-v7a'});
      final m = base.metadata();
      String fp(HostPolicy host) => soFingerprint(
        m['flutter_version'] as String,
        m['engine_commit'] as String,
        m['build_id'] as String,
        host.digest,
      );
      final package = {
        'package_abis': ['arm64-v8a', 'armeabi-v7a'],
        'host_fingerprints': {
          'arm64-v8a': fp(policy()),
          'armeabi-v7a': fp(v7a),
        },
      };
      for (final host in [policy(), v7a]) {
        await saveSo(host: host, receipt: package);
      }
      expect(
        (await f.stored()).keys,
        containsAll([
          'release-prod-42-arm64-v8a.tar.gz',
          'release-prod-42-armeabi-v7a.tar.gz',
        ]),
      );
      final fresh = BaselineRepository(p.join(f.temp.path, 'fresh'), f.store);
      for (final abi in ['arm64-v8a', 'armeabi-v7a']) {
        final resolved = await fresh.resolve('prod', '42', abi: abi);
        expect(
          resolved.fingerprint,
          (package['host_fingerprints'] as Map)[abi],
        );
        expect(resolved.receipt['package_abis'], package['package_abis']);
        expect(
          resolved.receipt['host_fingerprints'],
          package['host_fingerprints'],
        );
      }
      // The same slot alone is another release.
      await expectLater(saveSo(), fails('BASELINE_RELEASE_CONFLICT'));
    },
  );

  test('the SO slots of one package rebuild it once per patch run', () async {
    final v7a = policy(change: {'abi': 'armeabi-v7a'});
    final m = base.metadata();
    String fp(HostPolicy host) => soFingerprint(
      m['flutter_version'] as String,
      m['engine_commit'] as String,
      m['build_id'] as String,
      host.digest,
    );
    final package = {
      'package_abis': ['arm64-v8a', 'armeabi-v7a'],
      'host_fingerprints': {'arm64-v8a': fp(policy()), 'armeabi-v7a': fp(v7a)},
    };
    for (final host in [policy(), v7a]) {
      await saveSo(host: host, receipt: package);
    }
    final fresh = BaselineRepository(p.join(f.temp.path, 'fresh'), f.store);
    final rebuilds = SoRebuilds(p.join(f.temp.path, 'rebuild'));
    final project = p.join(f.temp.path, 'so-work');
    var builds = 0;
    final apks = <String>[];
    for (final abi in ['arm64-v8a', 'armeabi-v7a']) {
      final resolved = await fresh.resolve('prod', '42', abi: abi);
      final hosts = HostPackage.of(resolved);
      expect(hosts.abis, [AndroidAbi.arm64, AndroidAbi.armeabiV7a]);
      // Each run copies the project anew where the last one built.
      if (await Directory(project).exists()) {
        await Directory(project).delete(recursive: true);
      }
      final apk = File(p.join(project, 'build/app-release.apk'));
      apks.add(
        await rebuilds.of(hosts).apk(() async {
          builds++;
          await apk.create(recursive: true);
          await apk.writeAsString('both ABIs');
          return apk.path;
        }),
      );
    }
    expect(builds, 1);
    expect(apks[0], apks[1]);
    expect(p.isWithin(project, apks[0]), isFalse);
    expect(await File(apks[1]).readAsString(), 'both ABIs');
    // A host built alone is another package, rebuilt on its own.
    final alone = HostPackage(
      [AndroidAbi.arm64],
      {AndroidAbi.arm64: fp(policy())},
    );
    final both = HostPackage.of(await fresh.resolve('prod', '42'));
    expect(rebuilds.of(alone), isNot(same(rebuilds.of(both))));
    expect(rebuilds.of(both), same(rebuilds.of(both)));
    await rebuilds.finish();
    expect(Directory(p.join(f.temp.path, 'rebuild')).existsSync(), isFalse);
  });

  test('every SO slot of a package compares the Dart sources of its one '
      'rebuild', () async {
    final v7a = policy(change: {'abi': 'armeabi-v7a'});
    final m = base.metadata();
    String fp(HostPolicy host) => soFingerprint(
      m['flutter_version'] as String,
      m['engine_commit'] as String,
      m['build_id'] as String,
      host.digest,
    );
    final digest = 'a' * 64;
    final plugins = {'my_plugin': 'b' * 64};
    for (final host in [policy(), v7a]) {
      await saveSo(
        host: host,
        receipt: {
          'package_abis': ['arm64-v8a', 'armeabi-v7a'],
          'host_fingerprints': {
            'arm64-v8a': fp(policy()),
            'armeabi-v7a': fp(v7a),
          },
          'build_inputs': {
            ..._inputs,
            dartSourcesKey: digest,
            pluginSourcesKey: plugins,
          },
        },
      );
    }
    final fresh = BaselineRepository(p.join(f.temp.path, 'fresh'), f.store);
    final rebuilds = SoRebuilds(p.join(f.temp.path, 'rebuild'));
    final project = p.join(f.temp.path, 'so-work');
    for (final abi in ['arm64-v8a', 'armeabi-v7a']) {
      final resolved = await fresh.resolve('prod', '42', abi: abi);
      final inputs = resolved.receipt['build_inputs'] as Map;
      expect(inputs[dartSourcesKey], digest, reason: abi);
      expect(inputs[pluginSourcesKey], plugins, reason: abi);
      // Each run copies the project anew: only the first, which builds,
      // has the depfile the digest is read from.
      if (await Directory(project).exists()) {
        await Directory(project).delete(recursive: true);
      }
      await Directory(project).create(recursive: true);
      final rebuild = rebuilds.of(HostPackage.of(resolved));
      await rebuild.apk(() async {
        rebuild.sources = digest;
        final apk = File(p.join(project, 'app-release.apk'));
        await apk.writeAsString('both ABIs');
        return apk.path;
      });
      // libapp.so names the directory of the build: the sources tell.
      expect(
        recordedDartSources(resolved.receipt, rebuild.sources),
        isTrue,
        reason: abi,
      );
      expect(
        recordedDartSources(resolved.receipt, 'c' * 64),
        isFalse,
        reason: abi,
      );
    }
    await rebuilds.finish();
  });

  test('a rebuild reproduces every sibling host of the package', () async {
    final v7a = policy(change: {'abi': 'armeabi-v7a'});
    final m = base.metadata();
    final flutter = m['flutter_version'] as String;
    final engine = m['engine_commit'] as String;
    final buildId = m['build_id'] as String;
    String fp(HostPolicy host, [String? id]) =>
        soFingerprint(flutter, engine, id ?? buildId, host.digest);
    final engines = {
      AndroidAbi.arm64: {'build_id': buildId},
      AndroidAbi.armeabiV7a: {'build_id': buildId},
    };
    HostPackage package(String v7aFingerprint) => HostPackage(
      [AndroidAbi.arm64, AndroidAbi.armeabiV7a],
      {AndroidAbi.arm64: fp(policy()), AndroidAbi.armeabiV7a: v7aFingerprint},
    );
    checkSoPackage(package(fp(v7a)), policy(), flutter, engine, engines);
    checkSoPackage(package(fp(v7a)), v7a, flutter, engine, engines);
    for (final other in [
      // Another policy than the slot's with its ABI.
      fp(policy(change: {'abi': 'armeabi-v7a', 'channel': 'beta'})),
      // Another engine release of armeabi-v7a.
      fp(v7a, '22222222-2222-4222-8222-222222222222'),
    ]) {
      expect(
        () =>
            checkSoPackage(package(other), policy(), flutter, engine, engines),
        throwsA(
          isA<Failure>().having(
            (f) => f.code,
            'code',
            'PATCH_BASELINE_INCOMPATIBLE',
          ),
        ),
      );
    }
    expect(
      () => checkSoPackage(package(fp(v7a)), policy(), flutter, engine, {
        ...engines,
        AndroidAbi.armeabiV7a: {
          'build_id': '22222222-2222-4222-8222-222222222222',
        },
      }),
      throwsA(isA<Failure>()),
    );
  });

  test('a failed rebuild is not reused', () async {
    final rebuilds = SoRebuild(p.join(f.temp.path, 'one'));
    await expectLater(
      rebuilds.apk(() async => throw Failure('BUILD_STEP_FAILED', 'no')),
      fails('BUILD_STEP_FAILED'),
    );
    final apk = File(p.join(f.temp.path, 'built.apk'))..writeAsStringSync('x');
    expect(
      await File(await rebuilds.apk(() async => apk.path)).readAsString(),
      'x',
    );
  });

  test('policy strategy, key and identity must match the SO release', () async {
    await expectLater(
      saveSo(host: policy(change: {'strategy': 'bytecode'})),
      fails('BUILD_CONFIG_INVALID'),
    );
    await expectLater(
      saveSo(receipt: {'public_key': key}),
      fails('BASELINE_INVALID'),
    );
    await saveSo();
    final dir = await f.temp.createTemp('tampered-');
    final object = p.join(f.storePath, 'release-prod-42-arm64-v8a.tar.gz');
    await BaselineArchive().unpack(
      object,
      p.join(dir.path, 'r'),
      kind: 'release',
    );
    final root = p.join(dir.path, 'r');
    final manifest = await baselineObject(
      p.join(root, 'release.manifest.json'),
    );
    (manifest['identity'] as Map)['fingerprint'] = 'f' * 64;
    await writeObject(p.join(root, 'release.manifest.json'), manifest);
    await expectLater(verifyReleaseObject(root), fails('BASELINE_INVALID'));
  });
}
