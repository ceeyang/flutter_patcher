import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:flutter_patcher/src/cli/build/command.dart';
import 'package:flutter_patcher/src/cli/build/host_policy.dart';

/// What `build` prints: the app to install and the host it is, in a line a
/// person can read; the whole report stays in build.json beside the app.
void main() {
  late Directory output;
  setUp(() async {
    output = await Directory.systemTemp.createTemp('build-summary-');
    File(p.join(output.path, 'app-release.apk')).writeAsStringSync('apk');
    File(p.join(output.path, 'build.json')).writeAsStringSync('{}');
  });
  tearDown(() => output.delete(recursive: true));

  HostPolicy policy(String key) => HostPolicy({
    'schema': '2',
    'strategy': 'bytecode',
    'abi': 'arm64-v8a',
    'application_id': 'com.example.app',
    'version_code': '3',
    'flavor': 'default',
    'channel': 'production',
    'fptc_key': key,
  });

  final report = {
    'status': 'build_archived',
    'fingerprint': 'ab' * 32,
    'package_inputs': {for (var i = 0; i < 200; i++) 'package$i': 'x' * 64},
    'resources': {'files': {}},
  };

  test('names the app, the host and the report, and nothing more', () async {
    final summary = await buildSummary(output.path, report, policy('-'));
    expect(summary, {
      'command': 'build',
      'status': 'build_archived',
      'app': p.join(output.path, 'app-release.apk'),
      'application_id': 'com.example.app',
      'version_code': '3',
      'strategy': 'bytecode',
      'signed': false,
      'fingerprint': 'ab' * 32,
      'report': p.join(output.path, 'build.json'),
    });
    expect(jsonEncode(summary).length, lessThan(600));
  });

  test('names an app bundle as it names an APK', () async {
    await File(p.join(output.path, 'app-release.apk')).delete();
    File(p.join(output.path, 'app-release.aab')).writeAsStringSync('aab');
    expect(
      (await buildSummary(output.path, report, policy('-')))['app'],
      p.join(output.path, 'app-release.aab'),
    );
  });

  test('names every host of a package of several', () async {
    final fingerprints = {'arm64-v8a': 'ab' * 32, 'armeabi-v7a': 'cd' * 32};
    final summary = await buildSummary(output.path, {
      'status': 'build_archived',
      'abis': ['arm64-v8a', 'armeabi-v7a'],
      'host_fingerprints': fingerprints,
      'hosts': {
        for (final e in fingerprints.entries)
          e.key: {...report, 'fingerprint': e.value},
      },
    }, policy('-'));
    expect(summary['abis'], ['arm64-v8a', 'armeabi-v7a']);
    expect(summary['fingerprints'], fingerprints);
    expect(summary.containsKey('fingerprint'), isFalse);
    expect(summary['app'], p.join(output.path, 'app-release.apk'));
    expect(jsonEncode(summary).length, lessThan(800));
  });

  test('a host alone names no ABIs', () async {
    final summary = await buildSummary(output.path, report, policy('-'));
    expect(summary.containsKey('abis'), isFalse);
    expect(summary.containsKey('fingerprints'), isFalse);
  });

  test('says whether the host accepts only signed files', () async {
    final key = base64Encode(List.filled(32, 1));
    expect(
      (await buildSummary(output.path, report, policy(key)))['signed'],
      isTrue,
    );
  });
}
