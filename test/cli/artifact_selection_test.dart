import 'package:test/test.dart';
import 'package:flutter_patcher/src/cli/core.dart';
import 'package:flutter_patcher/src/cli/baseline/resolve.dart';
import 'package:flutter_patcher/src/cli/build/pipeline.dart';
import 'package:flutter_patcher/src/cli/patch/pipeline.dart';
import 'package:flutter_patcher/src/cli/sdk/abis.dart';
import 'package:flutter_patcher/src/cli/sdk/artifacts.dart';

ResolvedRelease release(Map<String, dynamic> receipt) => ResolvedRelease(
  format: 'release',
  flavor: 'default',
  versionCode: '1',
  abi: 'arm64-v8a',
  fingerprint: '0' * 64,
  compileRoot: '',
  releaseRoot: '',
  compile: const {},
  receipt: receipt,
);

void main() {
  test('a patch uses the releases its host recorded', () {
    final releases = builtWith(
      release({
        'artifacts': {
          'engine': {
            'tag': 'engine-3.47.2-930ce683',
            'manifest_sha256': 'a' * 64,
          },
          'tools': {
            'tag': 'tools-3.47.2-6427c8dd',
            'manifest_sha256': 'b' * 64,
          },
        },
      }),
    );
    expect(
      {for (final r in releases) r.kind: r.tag},
      {'engine': 'engine-3.47.2-930ce683', 'tools': 'tools-3.47.2-6427c8dd'},
    );
  });
  test('a build records the engines of the ABIs it carries', () {
    final releases = [
      ArtifactRelease('engine-3.50.1-930ce683', 'a' * 64),
      ArtifactRelease('engine-armeabi-v7a-3.50.1-930ce683', 'b' * 64),
      ArtifactRelease('engine-ios-3.50.1-12345678', 'c' * 64),
      ArtifactRelease('tools-3.50.1-6427c8dd', 'd' * 64),
    ];
    List<String> kinds(List<AndroidAbi> abis) =>
        builtArtifacts(releases, abis).keys.toList();
    // arm64-v8a alone, and fat packages, as before.
    expect(kinds([AndroidAbi.arm64]), ['engine', 'engine-ios', 'tools']);
    expect(kinds([AndroidAbi.arm64, AndroidAbi.armeabiV7a]), [
      'engine',
      'engine-armeabi-v7a',
      'engine-ios',
      'tools',
    ]);
    // armeabi-v7a alone never obtained arm64's engine.
    expect(kinds([AndroidAbi.armeabiV7a]), [
      'engine-armeabi-v7a',
      'engine-ios',
      'tools',
    ]);
    // iOS lists arm64's, as it always did.
    expect(kinds(const []), ['engine', 'engine-ios', 'tools']);
    expect(builtArtifacts(releases, [AndroidAbi.armeabiV7a])['tools'], {
      'tag': 'tools-3.50.1-6427c8dd',
      'manifest_sha256': 'd' * 64,
    });
  });
  test('a host built before releases were recorded must be rebuilt', () {
    for (final receipt in [
      <String, dynamic>{},
      {'artifacts': null},
      {'artifacts': {}},
    ]) {
      expect(
        () => builtWith(release(receipt)),
        throwsA(
          isA<Failure>().having(
            (e) => e.code,
            'code',
            'BASELINE_ARTIFACTS_MISSING',
          ),
        ),
      );
    }
  });
}
