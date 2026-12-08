import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import 'package:flutter_patcher/src/cli/build/host_policy.dart';
import 'package:flutter_patcher/src/cli/core.dart';
import 'package:flutter_patcher/src/cli/project.dart';

Matcher fails(String code) =>
    throwsA(isA<Failure>().having((f) => f.code, 'code', code));

/// Host policy schema 2.
void main() {
  final key = base64Encode(List.filled(32, 3));
  final fields = {
    'schema': '2',
    'strategy': 'bytecode',
    'abi': 'arm64-v8a',
    'application_id': 'com.example.app',
    'version_code': '7',
    'flavor': 'default',
    'channel': 'production',
    'fptc_key': key,
  };

  test('names the build and the patch key, canonically', () {
    final policy = HostPolicy(fields);
    expect(policy.signed, isTrue);
    expect(policy.patchKey, key);
    final sorted = (fields.keys.toList()..sort());
    expect(
      policy.canonical,
      jsonEncode({for (final k in sorted) k: fields[k]}),
    );
    expect(
      policy.digest,
      sha256.convert(utf8.encode(policy.canonical)).toString(),
    );
    expect(HostPolicy.parse(policy.canonical).digest, policy.digest);
    expect(
      () => HostPolicy.parse('${policy.canonical}\n'),
      throwsFormatException,
    );
  });

  test('an armeabi-v7a host is an Android host', () {
    final policy = HostPolicy({...fields, 'abi': 'armeabi-v7a'});
    expect(policy.fields['abi'], 'armeabi-v7a');
    expect(platformOfAbi['armeabi-v7a'], 'android');
  });
  test('each ABI of a package is a host of its own policy', () async {
    final arm64 = HostPolicy(fields);
    final v7a = arm64.withAbi('armeabi-v7a');
    expect(v7a.fields, {...fields, 'abi': 'armeabi-v7a'});
    expect(v7a.digest, isNot(arm64.digest));
    expect(v7a.withAbi('arm64-v8a').canonical, arm64.canonical);
    expect(() => arm64.withAbi('x86_64'), throwsFormatException);
    final project = await Directory.systemTemp.createTemp('policy-of-');
    addTearDown(() => project.delete(recursive: true));
    final config = await ProjectConfig.load(project.path);
    Future<HostPolicy> of({String? abi}) => HostPolicy.of(
      project.path,
      config,
      platform: 'android',
      applicationId: 'com.example.app',
      versionCode: '7',
      abi: abi,
    );
    expect((await of()).fields['abi'], 'arm64-v8a');
    expect((await of(abi: 'armeabi-v7a')).fields['abi'], 'armeabi-v7a');
    await expectLater(of(abi: 'x86_64'), fails('BUILD_CONFIG_INVALID'));
  });

  test('`-` is a host that takes unsigned patch files', () {
    final policy = HostPolicy({...fields, 'fptc_key': '-'});
    expect(policy.signed, isFalse);
  });

  test('anything else is rejected', () {
    for (final change in <Map<String, String?>>[
      {'schema': '1'},
      {'schema': '3'},
      {'channel': null},
      {'extra': 'x'},
      {'fptc_key': 'AAAA'},
      {'fptc_key': ''},
      {'abi': 'x86_64'},
      {'strategy': 'jit'},
      {'abi': 'ios-arm64', 'strategy': 'so'},
      {'version_code': '07'},
      {'version_code': '2100000001'},
      {'flavor': 'a b'},
      {'flavor': 'a-b'},
      {'channel': 'b-c'},
      {'channel': 'c' * 65},
      {'application_id': 'example'},
    ]) {
      final values = {...fields};
      change.forEach((k, v) => v == null ? values.remove(k) : values[k] = v);
      expect(
        () => HostPolicy(values),
        throwsFormatException,
        reason: '$change',
      );
    }
    expect(
      HostPolicy({...fields, 'abi': 'ios-arm64'}).fields['abi'],
      'ios-arm64',
    );
  });

  test(
    'a project without the platform says so, not that an id is missing',
    () async {
      final project = await Directory.systemTemp.createTemp('policy-platform-');
      addTearDown(() => project.delete(recursive: true));
      await Directory('${project.path}/android/app').create(recursive: true);
      Matcher failure(String text) => throwsA(
        isA<Failure>()
            .having((f) => f.code, 'code', 'BUILD_CONFIG_INVALID')
            .having((f) => f.message, 'message', contains(text)),
      );
      await expectLater(
        projectApplicationId(project.path, 'ios'),
        failure('has no ios/ directory'),
      );
      await expectLater(
        projectApplicationId(project.path, 'ios'),
        failure('flutter create --platforms ios .'),
      );
      // The platform is there; its project names no id.
      await expectLater(
        projectApplicationId(project.path, 'android'),
        failure('Cannot find the application id'),
      );
    },
  );

  test('a flavor or channel with anything but letters, digits and _ is a '
      'usage error', () async {
    final project = await Directory.systemTemp.createTemp('policy-of-');
    addTearDown(() => project.delete(recursive: true));
    final config = await ProjectConfig.load(project.path);
    for (final (flavor, channel) in [('paid-pro', null), (null, 'beta-1')]) {
      await expectLater(
        HostPolicy.of(
          project.path,
          config,
          platform: 'android',
          applicationId: 'com.example.app',
          versionCode: '1',
          flavor: flavor,
          channel: channel,
        ),
        throwsA(
          isA<Failure>().having((f) => f.code, 'code', 'BUILD_CONFIG_INVALID'),
        ),
      );
    }
    final policy = await HostPolicy.of(
      project.path,
      config,
      platform: 'android',
      applicationId: 'com.example.app',
      versionCode: '1',
      flavor: 'paid_pro',
      channel: 'beta1',
    );
    expect(policy.fields['flavor'], 'paid_pro');
  });

  test('a version code or application id a host cannot have is a usage '
      'error that names it', () async {
    final project = await Directory.systemTemp.createTemp('policy-of-');
    addTearDown(() => project.delete(recursive: true));
    final config = await ProjectConfig.load(project.path);
    Future<HostPolicy> of(String applicationId, String versionCode) =>
        HostPolicy.of(
          project.path,
          config,
          platform: 'android',
          applicationId: applicationId,
          versionCode: versionCode,
        );
    for (final versionCode in ['0', '07', '-1', 'seven', '2100000001', '']) {
      await expectLater(
        of('com.example.app', versionCode),
        throwsA(
          isA<Failure>()
              .having((f) => f.code, 'code', 'BUILD_CONFIG_INVALID')
              .having(
                (f) => f.message,
                'message',
                allOf(contains('2100000000'), contains('"$versionCode"')),
              ),
        ),
        reason: versionCode,
      );
    }
    for (final applicationId in ['foo', 'com.1example', 'com..app', '']) {
      await expectLater(
        of(applicationId, '1'),
        throwsA(
          isA<Failure>()
              .having((f) => f.code, 'code', 'BUILD_CONFIG_INVALID')
              .having(
                (f) => f.message,
                'message',
                allOf(
                  contains('com.example.app'),
                  contains('"$applicationId"'),
                ),
              ),
        ),
        reason: applicationId,
      );
    }
    final policy = await of('com.example.app', '2100000000');
    expect(policy.fields['version_code'], '2100000000');
  });

  test('a baseline of a flutter_patcher 1.0 host is not patched here', () {
    final legacy = {
      ...fields,
      'schema': '1',
      'root_key': key,
      'keys': 'release:$key',
    };
    final text = jsonEncode({
      for (final k in legacy.keys.toList()..sort()) k: legacy[k],
    });
    expect(() => HostPolicy.parse(text), fails('PATCH_BASELINE_INCOMPATIBLE'));
  });

  test('a 1.0 policy file keeps its patch key for a new build', () {
    final policy = HostPolicy.read(
      jsonEncode({
        ...fields,
        'schema': '1',
        'root_key': base64Encode(List.filled(32, 1)),
        'keys': 'release:$key',
      }),
    );
    expect(policy.fields, fields);
    expect(HostPolicy.read(jsonEncode(fields)).fields, fields);
    expect(
      () => HostPolicy.read(jsonEncode({...fields, 'strategy': 'jit'})),
      fails('BUILD_CONFIG_INVALID'),
    );
    expect(() => HostPolicy.read('[1]'), fails('BUILD_CONFIG_INVALID'));
  });
}
