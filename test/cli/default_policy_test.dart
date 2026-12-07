import 'dart:io';

import 'package:flutter_patcher/src/cli/build/command.dart';
import 'package:flutter_patcher/src/cli/build/pipeline.dart';
import 'package:flutter_patcher/src/cli/cli.dart';
import 'package:flutter_patcher/src/cli/core.dart';
import 'package:flutter_patcher/src/cli/project.dart';
import 'package:flutter_patcher/src/cli/sdk/abis.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  test('a build chooses the strategy; a patch follows its host', () {
    expect(
      parser().parse([
        'build',
        'android',
        '--strategy',
        'so',
      ]).command!['strategy'],
      'so',
    );
    expect(
      () => parser().parse(['build', 'android', '--strategy', 'jit']),
      throwsFormatException,
    );
    expect(
      () => parser().parse(['patch', 'android', '--strategy', 'so']),
      throwsFormatException,
    );
  });

  test('the removed framework reuse flag is rejected', () {
    for (final command in ['build', 'patch']) {
      expect(
        () => parser().parse([command, 'android', '--framework-reuse']),
        throwsFormatException,
      );
    }
  });

  group('--target-platform', () {
    late Directory project;
    late ProjectConfig config;
    setUp(() async {
      project = await Directory.systemTemp.createTemp('target-platform-');
      config = await ProjectConfig.load(project.path);
    });
    tearDown(() => project.delete(recursive: true));

    Future<BuildRequest> request(
      List<String> options, {
      String target = 'android',
    }) => buildRequestOf(
      parser().parse([
        'build',
        target,
        '--application-id',
        'com.example.app',
        '--version-code',
        '3',
        '--out',
        p.join(project.path, 'out'),
        ...options,
      ]).command!,
      project: project.path,
      config: config,
    );
    Matcher invalid = throwsA(
      isA<Failure>().having((f) => f.code, 'code', 'BUILD_CONFIG_INVALID'),
    );

    test('android-arm64 is the build without it', () async {
      final plain = await request([]);
      final arm64 = await request(['--target-platform', 'android-arm64']);
      expect(plain.abis, [AndroidAbi.arm64]);
      expect(arm64.abis, plain.abis);
      expect(arm64.hostPolicy.canonical, plain.hostPolicy.canonical);
      expect(arm64.policies.keys, [AndroidAbi.arm64]);
      expect(arm64.output, plain.output);
      expect(arm64.publicKey, plain.publicKey);
    });

    test('names the ABIs in canonical order, the first the request\'s '
        'policy', () async {
      final both = await request([
        '--target-platform',
        'android-arm,android-arm64',
      ]);
      expect(both.abis, [AndroidAbi.arm64, AndroidAbi.armeabiV7a]);
      expect(both.hostPolicy.fields['abi'], 'arm64-v8a');
      expect(both.policies[AndroidAbi.armeabiV7a]!.fields, {
        ...both.hostPolicy.fields,
        'abi': 'armeabi-v7a',
      });
      final v7a = await request(['--target-platform', 'android-arm']);
      expect(v7a.abis, [AndroidAbi.armeabiV7a]);
      expect(v7a.hostPolicy.fields['abi'], 'armeabi-v7a');
      final bundle = await request([
        '--target-platform',
        'android-arm64,android-arm',
      ], target: 'appbundle');
      expect(bundle.abis, [AndroidAbi.arm64, AndroidAbi.armeabiV7a]);
    });

    test('a bytecode build for armeabi-v7a warns; SO and arm64 alone do '
        'not', () async {
      final warned = startsWith(
        'WARNING: ARMEABI_V7A_BYTECODE: bytecode patches for armeabi-v7a '
        'hosts are not verified on 32-bit ARM devices',
      );
      expect(
        buildAbiWarning(await request(['--target-platform', 'android-arm'])),
        warned,
      );
      expect(
        buildAbiWarning(
          await request(['--target-platform', 'android-arm64,android-arm']),
        ),
        warned,
      );
      expect(buildAbiWarning(await request([])), isNull);
      expect(
        buildAbiWarning(await request(['--target-platform', 'android-arm64'])),
        isNull,
      );
      expect(
        buildAbiWarning(
          await request([
            '--target-platform',
            'android-arm64,android-arm',
            '--strategy',
            'so',
          ]),
        ),
        isNull,
      );
      expect(buildAbiWarning(await request([], target: 'ios')), isNull);
    });

    test('other platforms, and any for iOS, are refused', () async {
      await expectLater(request(['--target-platform', 'android-x86']), invalid);
      await expectLater(
        request(['--target-platform', 'android-arm64,android-x64']),
        invalid,
      );
      await expectLater(
        request(['--target-platform', 'android-arm64'], target: 'ios'),
        invalid,
      );
      expect((await request([], target: 'ios')).abis, isEmpty);
    });

    test('a host policy file is the policy of the first ABI', () async {
      final file = File(p.join(project.path, 'policy.json'));
      Future<BuildRequest> withPolicy(String abi, List<String> options) async {
        await file.writeAsString(
          '{"schema":"2","strategy":"bytecode","abi":"$abi",'
          '"application_id":"com.example.app","version_code":"3",'
          '"flavor":"default","channel":"production","fptc_key":"-"}',
        );
        return request(['--host-policy', file.path, ...options]);
      }

      expect((await withPolicy('armeabi-v7a', [])).abis, [
        AndroidAbi.armeabiV7a,
      ]);
      expect(
        (await withPolicy('arm64-v8a', [
          '--target-platform',
          'android-arm64,android-arm',
        ])).abis,
        [AndroidAbi.arm64, AndroidAbi.armeabiV7a],
      );
      await expectLater(
        withPolicy('armeabi-v7a', ['--target-platform', 'android-arm64']),
        invalid,
      );
    });
  });
}
