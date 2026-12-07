import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:flutter_patcher/src/cli/baseline/resolve.dart';
import 'package:flutter_patcher/src/cli/build/host_policy.dart';
import 'package:flutter_patcher/src/cli/core.dart';
import 'package:flutter_patcher/src/cli/keys/bundle.dart';
import 'package:flutter_patcher/src/cli/patch/package.dart';
import 'package:flutter_patcher/src/cli/patch/pipeline.dart';
import 'package:flutter_patcher/src/cli/patch_command.dart';
import 'package:flutter_patcher/src/cli/project.dart';
import 'package:flutter_patcher/src/cli/publish/seal.dart';
import 'package:flutter_patcher/src/cli/sdk/abis.dart';
import 'package:flutter_patcher/src/cli/sdk/artifacts.dart';
import 'package:flutter_patcher/src/patch_file.dart';

import 'host_tools.dart';

Matcher fails(String code) =>
    throwsA(isA<Failure>().having((f) => f.code, 'code', code));

/// What `patch` adds to its draft, the file devices take, and what
/// `patch --withdraw` writes instead.
void main() {
  late Directory root;
  late String output;
  late ProjectConfig config;
  const name = '12-paid-beta-arm64-v8a.fptc';
  final scope = {
    'application_id': 'com.example.app',
    'channel': 'beta',
    'flavor': 'paid',
    'version_code': '12',
    'abi': 'arm64-v8a',
    'fingerprint': 'cd' * 32,
    'strategy': 'bytecode',
  };
  late PatchDraft draft;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('patch-command-');
    output = p.join(root.path, 'out');
    final module = File(p.join(root.path, 'module.bc'))..writeAsStringSync('x');
    draft = await packPatch(
      kind: 'bytecode',
      code: module.path,
      metadata: {'fingerprint': 'cd' * 32, 'module_id': 3, 'tier': 'lean'},
    );
    await Directory(output).create();
    await draft.write(output);
    config = await ProjectConfig.load(root.path);
  });
  tearDown(() => root.delete(recursive: true));

  Map<String, Object?> report(
    String patchKey, {
    String status = 'patch_created',
  }) => {'status': status, 'scope': scope, 'patch_key': patchKey};

  group('a patch', () {
    test('of an unsigned host is sealed as <output>/<fileName>, numbered '
        'now', () async {
      final before = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final sealed = await sealOutput(output, report('-'), config);
      expect(sealed['file'], name);
      final bytes = File(p.join(output, name)).readAsBytesSync();
      final header = PatchHeader.parse(bytes);
      expect(header.seq, sealed['seq']);
      expect(header.seq, greaterThanOrEqualTo(before));
      expect(header.fingerprint, 'cd' * 32);
      expect(header.withdrawal, isFalse);
      expect(bytes, await sealPatch(draft, seq: header.seq));
      expect(sealed['signed'], isFalse);
      expect(
        DateTime.parse(sealed['sealed_at'] as String).millisecondsSinceEpoch,
        header.seq * 1000,
      );
    });

    test(
      'of a signed host whose key is not here keeps only the draft',
      () async {
        final sealed = await sealOutput(
          output,
          report(KeyBundle.generate().publicKey),
          config,
        );
        expect(sealed['file'], isNull);
        expect(sealed['notice'], contains('keys import'));
        expect(
          Directory(output).listSync().where((e) => e.path.endsWith('.fptc')),
          isEmpty,
        );
        expect(await PatchDraft.read(output), isA<PatchDraft>());
      },
    );

    test('names its file by its full path in the report', () {
      expect(
        located({'output': output, 'file': name})['file'],
        p.join(output, name),
      );
      expect(located({'output': output, 'file': null})['file'], isNull);
    });
  });

  group('a withdrawal', () {
    test(
      'of an unsigned host is a new output holding the withdrawal file',
      () async {
        final dir = p.join(root.path, 'withdrawal');
        final before = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        final result = await writeWithdrawal(
          dir,
          report('-', status: 'withdrawal_created'),
          config,
        );
        expect(result['output'], dir);
        expect(result['file'], p.join(dir, name));
        final bytes = File(p.join(dir, name)).readAsBytesSync();
        final header = PatchHeader.parse(bytes);
        expect(bytes.length, patchHeaderSize);
        expect(header.withdrawal, isTrue);
        expect(header.fingerprint, 'cd' * 32);
        expect(header.seq, result['seq']);
        expect(header.seq, greaterThanOrEqualTo(before));
        expect(
          jsonDecode(
            File(p.join(dir, 'patch.json')).readAsStringSync(),
          )['status'],
          'withdrawal_created',
        );
        expect(
          root.listSync().where((e) => e.path.contains('.pending-')),
          isEmpty,
        );
      },
    );

    test('of a signed host whose key is not here has no file', () async {
      final dir = p.join(root.path, 'withdrawal');
      final result = await writeWithdrawal(
        dir,
        report(KeyBundle.generate().publicKey, status: 'withdrawal_created'),
        config,
      );
      expect(result['file'], isNull);
      expect(File(p.join(dir, 'patch.json')).existsSync(), isTrue);
      expect(File(p.join(dir, name)).existsSync(), isFalse);
    });

    test('compiles nothing, so takes no code options', () async {
      for (final extra in [
        ['--target', 'lib/other.dart'],
        ['--assets', 'assets/a.png'],
      ]) {
        final result = await Process.run(dartVm, [
          p.absolute('bin/flutter_patcher.dart'),
          'patch',
          'android',
          '--withdraw',
          '--project',
          root.path,
          ...extra,
        ]);
        expect(result.exitCode, 2, reason: '$extra');
        expect(result.stderr, contains('USAGE_ERROR'), reason: '$extra');
      }
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('never replaces an output', () async {
      await expectLater(
        writeWithdrawal(
          output,
          report('-', status: 'withdrawal_created'),
          config,
        ),
        fails('PATCH_CONFIG_INVALID'),
      );
    });
  });

  group('the hosts of a package', () {
    ResolvedRelease slot(
      String abi, {
      Map<String, dynamic> receipt = const {},
      String? fingerprint,
      String strategy = 'bytecode',
    }) => ResolvedRelease(
      format: 'release',
      flavor: 'paid',
      versionCode: '12',
      abi: abi,
      fingerprint: fingerprint ?? (abi == 'arm64-v8a' ? 'a' : 'b') * 64,
      compileRoot: '',
      releaseRoot: '',
      compile: const {},
      receipt: receipt,
      release: {'strategy': strategy},
    );
    Future<ResolvedRelease> Function(String) found(List<String> abis) =>
        (abi) async => abis.contains(abi)
        ? slot(abi)
        : throw Failure('BASELINE_NOT_FOUND', 'No archived release-$abi');

    test('a host alone is the one slot, as always', () async {
      final slots = await resolveSlots('android', found(['arm64-v8a']));
      expect(slots.keys, ['arm64-v8a']);
      expect(
        (await resolveSlots('ios', (abi) async => slot(abi))).keys,
        ['ios-arm64'],
      );
    });

    test('every ABI slot found is patched, in canonical order', () async {
      final slots = await resolveSlots(
        'android',
        found(['armeabi-v7a', 'arm64-v8a']),
      );
      expect(slots.keys, ['arm64-v8a', 'armeabi-v7a']);
      expect(
        (await resolveSlots('android', found(['armeabi-v7a']))).keys,
        ['armeabi-v7a'],
      );
    });

    test(
      '--target-platform narrows them; a requested ABI needs its slot',
      () async {
        expect(
          (await resolveSlots(
            'android',
            found(['arm64-v8a', 'armeabi-v7a']),
            requested: [AndroidAbi.armeabiV7a],
          )).keys,
          ['armeabi-v7a'],
        );
        await expectLater(
          resolveSlots(
            'android',
            found(['arm64-v8a']),
            requested: [AndroidAbi.armeabiV7a],
          ),
          fails('BASELINE_NOT_FOUND'),
        );
      },
    );

    test('no slot at all fails as a host alone always did', () async {
      await expectLater(
        resolveSlots('android', found(const [])),
        throwsA(
          isA<Failure>()
              .having((f) => f.code, 'code', 'BASELINE_NOT_FOUND')
              .having((f) => f.message, 'message', contains('arm64-v8a')),
        ),
      );
    });

    test('a fingerprint names one host: the first slot it matches', () async {
      final calls = <String>[];
      final slots = await resolveSlots('android', (abi) async {
        calls.add(abi);
        return abi == 'armeabi-v7a'
            ? slot(abi)
            : throw Failure('BASELINE_FINGERPRINT_MISMATCH', 'other host');
      }, byFingerprint: true);
      expect(slots.keys, ['armeabi-v7a']);
      expect(calls, ['arm64-v8a', 'armeabi-v7a']);
      calls.clear();
      await resolveSlots('android', (abi) async {
        calls.add(abi);
        return slot(abi);
      }, byFingerprint: true);
      expect(calls, ['arm64-v8a']);
    });

    test('each slot is the host of its own ABI', () async {
      HostPolicy of(String abi) => HostPolicy({
        'schema': '2',
        'application_id': 'com.example.app',
        'version_code': '12',
        'channel': 'beta',
        'flavor': 'paid',
        'abi': abi,
        'strategy': 'bytecode',
        'fptc_key': '-',
      });
      Future<HostPolicy> own(ResolvedRelease r) async => of(r.abi);
      await checkSlotHosts({
        'arm64-v8a': slot('arm64-v8a'),
        'armeabi-v7a': slot('armeabi-v7a'),
      }, policyOf: own);
      // A legacy baseline found by fingerprint under the v7a slot is an
      // arm64 host.
      ResolvedRelease legacy(String abi) => ResolvedRelease(
        format: 'legacy_fingerprint',
        flavor: 'paid',
        versionCode: '12',
        abi: abi,
        fingerprint: 'a' * 64,
        compileRoot: '',
        releaseRoot: '',
        compile: const {'build_id': 'x'},
        receipt: const {},
      );
      await checkSlotHosts({'arm64-v8a': legacy('arm64-v8a')}, policyOf: own);
      await expectLater(
        checkSlotHosts({'armeabi-v7a': legacy('armeabi-v7a')}, policyOf: own),
        fails('PATCH_BASELINE_INCOMPATIBLE'),
      );
      await expectLater(
        checkSlotHosts({
          'armeabi-v7a': slot('armeabi-v7a'),
        }, policyOf: (_) async => of('arm64-v8a')),
        fails('PATCH_BASELINE_INCOMPATIBLE'),
      );
    });

    test('a package records its ABIs and fingerprints; a host alone is its '
        'own package', () {
      final alone = HostPackage.of(slot('arm64-v8a'));
      expect(alone.abis, [AndroidAbi.arm64]);
      expect(alone.fingerprints, {AndroidAbi.arm64: 'a' * 64});
      final package = {
        'package_abis': ['arm64-v8a', 'armeabi-v7a'],
        'host_fingerprints': {'arm64-v8a': 'a' * 64, 'armeabi-v7a': 'b' * 64},
      };
      final v7a = HostPackage.of(slot('armeabi-v7a', receipt: package));
      expect(v7a.abis, [AndroidAbi.arm64, AndroidAbi.armeabiV7a]);
      expect(v7a.fingerprints[AndroidAbi.arm64], 'a' * 64);
      expect(v7a.key, HostPackage.of(slot('arm64-v8a', receipt: package)).key);
      expect(v7a.key, isNot(alone.key));
      for (final bad in [
        {
          ...package,
          'package_abis': ['armeabi-v7a', 'arm64-v8a'],
        },
        {
          ...package,
          'package_abis': ['arm64-v8a', 'x86'],
        },
        {
          ...package,
          'host_fingerprints': {'arm64-v8a': 'a' * 64},
        },
        {
          ...package,
          'host_fingerprints': {'arm64-v8a': 'a' * 64, 'armeabi-v7a': 'c' * 64},
        },
      ]) {
        expect(
          () => HostPackage.of(slot('armeabi-v7a', receipt: bad)),
          throwsA(isA<Failure>()),
          reason: '$bad',
        );
      }
    });

    test('a patch obtains only the engines of its packages\' ABIs', () {
      final sha = 'f' * 64;
      Map<String, dynamic> built(List<String> kinds) => {
        'artifacts': {
          for (final kind in kinds)
            kind: {'tag': '$kind-3.50.1-0123abcd', 'manifest_sha256': sha},
        },
      };
      // A host of armeabi-v7a alone records arm64's engine too.
      final v7aAlone = slot(
        'armeabi-v7a',
        receipt: built(['engine', 'engine-armeabi-v7a', 'tools']),
      );
      expect(
        [for (final r in releasesToSelect({'armeabi-v7a': v7aAlone})) r.kind],
        unorderedEquals(['engine-armeabi-v7a', 'tools']),
      );
      expect(engineAbis({'armeabi-v7a': v7aAlone}), [AndroidAbi.armeabiV7a]);
      final arm64 = slot('arm64-v8a', receipt: built(['engine', 'tools']));
      expect(
        [for (final r in releasesToSelect({'arm64-v8a': arm64})) r.kind],
        unorderedEquals(['engine', 'tools']),
      );
      expect(engineAbis({'arm64-v8a': arm64}), [AndroidAbi.arm64]);
      expect(engineAbis({'arm64-v8a': arm64, 'armeabi-v7a': v7aAlone}), [
        AndroidAbi.arm64,
        AndroidAbi.armeabiV7a,
      ]);
      // A narrowed SO patch of a package still rebuilds all of it.
      final fat = {
        ...built(['engine', 'engine-armeabi-v7a', 'tools']),
        'package_abis': ['arm64-v8a', 'armeabi-v7a'],
        'host_fingerprints': {'arm64-v8a': 'a' * 64, 'armeabi-v7a': 'b' * 64},
      };
      final narrowed = slot('armeabi-v7a', receipt: fat, strategy: 'so');
      expect(engineAbis({'armeabi-v7a': narrowed}), [
        AndroidAbi.arm64,
        AndroidAbi.armeabiV7a,
      ]);
      expect(
        engineAbis({
          'arm64-v8a': slot('arm64-v8a', receipt: fat, strategy: 'so'),
        }),
        [AndroidAbi.arm64, AndroidAbi.armeabiV7a],
      );
      // A bytecode patch compiles for its own hosts only: patching the
      // arm64 host of a fat package needs no armeabi-v7a gen_snapshot.
      expect(engineAbis({'arm64-v8a': slot('arm64-v8a', receipt: fat)}), [
        AndroidAbi.arm64,
      ]);
      expect(engineAbis({'armeabi-v7a': slot('armeabi-v7a', receipt: fat)}), [
        AndroidAbi.armeabiV7a,
      ]);
      expect(
        engineAbis({
          'arm64-v8a': slot('arm64-v8a', receipt: fat),
          'armeabi-v7a': slot('armeabi-v7a', receipt: fat),
        }),
        [AndroidAbi.arm64, AndroidAbi.armeabiV7a],
      );
      expect(
        [for (final r in releasesToSelect({'armeabi-v7a': narrowed})) r.kind],
        unorderedEquals(['engine', 'engine-armeabi-v7a', 'tools']),
      );
      final otherTools = slot(
        'armeabi-v7a',
        receipt: {
          'artifacts': {
            ...built(['engine-armeabi-v7a'])['artifacts'] as Map,
            'tools': {'tag': 'tools-3.50.1-99999999', 'manifest_sha256': sha},
          },
        },
      );
      expect(
        () => releasesToSelect({'arm64-v8a': arm64, 'armeabi-v7a': otherTools}),
        fails('PATCH_BASELINE_INCOMPATIBLE'),
      );
      expect(
        releasesToSelect({'arm64-v8a': arm64}),
        everyElement(isA<ArtifactRelease>()),
      );
    });

    group('warn', () {
      final fat = {
        'package_abis': ['arm64-v8a', 'armeabi-v7a'],
        'host_fingerprints': {'arm64-v8a': 'a' * 64, 'armeabi-v7a': 'b' * 64},
      };
      test('of a package whose other hosts have no slot', () {
        final arm64 = slot('arm64-v8a', receipt: fat, strategy: 'so');
        expect(slotWarnings({'arm64-v8a': arm64}, whole: true), [
          'WARNING: PATCH_PACKAGE_INCOMPLETE: the package of the arm64-v8a '
              'host also carries armeabi-v7a, which has no archived release '
              'slot here; patching arm64-v8a only.',
        ]);
        expect(
          slotWarnings(
            {'arm64-v8a': arm64},
            whole: true,
            withdraw: true,
          ).single,
          startsWith('WARNING: PATCH_PACKAGE_INCOMPLETE: '),
        );
        // Narrowed, or by fingerprint, other hosts are left out on purpose.
        expect(slotWarnings({'arm64-v8a': arm64}, whole: false), isEmpty);
        // Every host present, or a host alone.
        expect(
          slotWarnings({
            'arm64-v8a': arm64,
            'armeabi-v7a': slot('armeabi-v7a', receipt: fat, strategy: 'so'),
          }, whole: true),
          isEmpty,
        );
        expect(
          slotWarnings({
            'arm64-v8a': slot('arm64-v8a', strategy: 'so'),
          }, whole: true),
          isEmpty,
        );
      });
      test('of a bytecode patch of an armeabi-v7a host', () {
        final v7a = armeabiV7aBytecodeWarning('bytecode', ['armeabi-v7a'])!;
        expect(
          v7a,
          'WARNING: ARMEABI_V7A_BYTECODE: bytecode patches for armeabi-v7a '
          'hosts are not verified on 32-bit ARM devices and crashed after '
          'loading in emulator tests; SO hosts (--strategy so) are verified '
          'there.',
        );
        expect(
          slotWarnings({'armeabi-v7a': slot('armeabi-v7a')}, whole: true),
          [v7a],
        );
        expect(
          slotWarnings({
            'arm64-v8a': slot('arm64-v8a', receipt: fat),
            'armeabi-v7a': slot('armeabi-v7a', receipt: fat),
          }, whole: true),
          [v7a],
        );
        // A withdrawal loads no code.
        expect(
          slotWarnings(
            {'armeabi-v7a': slot('armeabi-v7a')},
            whole: true,
            withdraw: true,
          ),
          isEmpty,
        );
        // arm64-v8a alone, and SO hosts, get none.
        expect(
          slotWarnings({'arm64-v8a': slot('arm64-v8a')}, whole: true),
          isEmpty,
        );
        expect(
          slotWarnings({
            'armeabi-v7a': slot('armeabi-v7a', strategy: 'so'),
          }, whole: true),
          isEmpty,
        );
      });
      test('of a bytecode build for armeabi-v7a', () {
        expect(
          armeabiV7aBytecodeWarning('bytecode', ['arm64-v8a', 'armeabi-v7a']),
          startsWith('WARNING: ARMEABI_V7A_BYTECODE: '),
        );
        expect(armeabiV7aBytecodeWarning('bytecode', ['arm64-v8a']), isNull);
        expect(
          armeabiV7aBytecodeWarning('so', ['arm64-v8a', 'armeabi-v7a']),
          isNull,
        );
        expect(armeabiV7aBytecodeWarning('bytecode', const []), isNull);
      });
    });
  });

  group('each ABI\'s output', () {
    Future<Map<String, Object?>> one(String abi, String out) async {
      await Directory(out).create(recursive: true);
      await writeObject(p.join(out, 'patch.json'), {'abi': abi});
      File(p.join(out, '12-$abi.fptc')).writeAsStringSync(abi);
      return {
        'status': 'patch_created',
        'abi': abi,
        'output': out,
        'file': p.join(out, '12-$abi.fptc'),
      };
    }

    test('of a host alone is the output itself, as always', () async {
      final out = p.join(root.path, 'single');
      final result = await patchEach(out, ['arm64-v8a'], one);
      expect(result, {
        'status': 'patch_created',
        'abi': 'arm64-v8a',
        'output': out,
        'file': p.join(out, '12-arm64-v8a.fptc'),
      });
      expect(File(p.join(out, 'patch.json')).existsSync(), isTrue);
    });

    test('of several hosts is <out>/<abi>/ each', () async {
      final out = p.join(root.path, 'multi');
      final result = await patchEach(out, ['arm64-v8a', 'armeabi-v7a'], one);
      expect(result['status'], 'patches_created');
      expect(result['output'], out);
      final patches = result['patches'] as Map;
      expect(patches.keys, ['arm64-v8a', 'armeabi-v7a']);
      for (final abi in ['arm64-v8a', 'armeabi-v7a']) {
        expect(File(p.join(out, abi, 'patch.json')).existsSync(), isTrue);
        expect((patches[abi] as Map)['output'], p.join(out, abi));
        expect(
          (patches[abi] as Map)['file'],
          p.join(out, abi, '12-$abi.fptc'),
        );
      }
      expect(
        root.listSync().where((e) => e.path.contains('.pending-')),
        isEmpty,
      );
    });

    test('of several hosts appears only when every ABI succeeds', () async {
      final out = p.join(root.path, 'failed');
      await expectLater(
        patchEach(out, ['arm64-v8a', 'armeabi-v7a'], (abi, dir) async {
          if (abi == 'armeabi-v7a') {
            throw PatchFailure('PATCH_COMPILE_FAILED', 'no', {'phase': 'x'});
          }
          return one(abi, dir);
        }),
        throwsA(
          isA<PatchFailure>()
              .having((f) => f.code, 'code', 'PATCH_COMPILE_FAILED')
              .having((f) => f.message, 'message', contains('armeabi-v7a'))
              .having((f) => f.details['abi'], 'abi', 'armeabi-v7a'),
        ),
      );
      expect(Directory(out).existsSync(), isFalse);
      expect(
        root.listSync().where((e) => e.path.contains('.pending-')),
        isEmpty,
      );
      await expectLater(
        patchEach(output, ['arm64-v8a', 'armeabi-v7a'], one),
        fails('PATCH_CONFIG_INVALID'),
      );
    });

    test('of a withdrawal of several hosts holds a withdrawal each', () async {
      final out = p.join(root.path, 'withdrawn');
      final result = await patchEach(
        out,
        ['arm64-v8a', 'armeabi-v7a'],
        (abi, dir) => writeWithdrawal(dir, {
          ...report('-', status: 'withdrawal_created'),
          'scope': {...scope, 'abi': abi},
          'abi': abi,
        }, config),
        withdraw: true,
      );
      expect(result['status'], 'withdrawals_created');
      for (final abi in ['arm64-v8a', 'armeabi-v7a']) {
        final file = '12-paid-beta-$abi.fptc';
        final bytes = File(p.join(out, abi, file)).readAsBytesSync();
        expect(PatchHeader.parse(bytes).withdrawal, isTrue);
        expect(
          ((result['patches'] as Map)[abi] as Map)['file'],
          p.join(out, abi, file),
        );
      }
    });
  });

  test('--target-platform is for Android patches', () async {
    final result = await Process.run(dartVm, [
      p.absolute('bin/flutter_patcher.dart'),
      'patch',
      'ios',
      '--target-platform',
      'android-arm',
      '--project',
      root.path,
    ]);
    expect(result.exitCode, 2);
    expect(result.stderr, contains('PATCH_CONFIG_INVALID'));
    expect(result.stderr, contains('--target-platform'));
  }, timeout: const Timeout(Duration(minutes: 2)));
}
