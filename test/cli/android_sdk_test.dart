import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:flutter_patcher/src/cli/core.dart';
import 'package:flutter_patcher/src/cli/sdk/android.dart';
import 'package:flutter_patcher/src/cli/sdk/host.dart';

void main() {
  test('build-tools versions sort numerically with rc before release', () {
    final versions = ['9.0.0', '34.0.0', '35.0.0-rc1', '35.0.0', '33.0.2'];
    versions.sort(compareBuildToolsVersions);
    expect(versions, ['9.0.0', '33.0.2', '34.0.0', '35.0.0-rc1', '35.0.0']);
  });

  test(
    'SDK lookup prefers ANDROID_HOME, then the host default location',
    () async {
      final temp = await Directory.systemTemp.createTemp('android-sdk-');
      addTearDown(() => temp.delete(recursive: true));
      final explicit = p.join(temp.path, 'explicit');
      final local = p.join(temp.path, 'local');
      for (final root in [explicit, local]) {
        await Directory(p.join(root, 'build-tools')).create(recursive: true);
      }
      const windows = HostIdentity('windows', 'x64');
      expect(
        locateAndroidSdk(
          windows,
          environment: {'ANDROID_HOME': explicit, 'LOCALAPPDATA': local},
        ),
        explicit,
      );
      expect(
        locateAndroidSdk(windows, environment: {'LOCALAPPDATA': temp.path}),
        isNull,
      );
      await Directory(p.join(temp.path, 'Android', 'Sdk', 'build-tools'))
          .create(recursive: true);
      expect(
        locateAndroidSdk(windows, environment: {'LOCALAPPDATA': temp.path}),
        p.join(temp.path, 'Android', 'Sdk'),
      );
      // Linux looks under ~/Android/Sdk; a HOME without one yields nothing.
      expect(
        locateAndroidSdk(
          const HostIdentity('linux', 'x64'),
          environment: {'HOME': explicit},
        ),
        isNull,
      );
      expect(
        locateAndroidSdk(
          const HostIdentity('linux', 'x64'),
          environment: {'HOME': temp.path},
        ),
        p.join(temp.path, 'Android', 'Sdk'),
      );
      expect(
        locateAndroidSdk(
          windows,
          environment: {'ANDROID_HOME': p.join(temp.path, 'missing')},
        ),
        isNull,
      );
    },
  );

  test('a missing SDK is told by what each place holds and what to '
      'install', () async {
    final temp = await Directory.systemTemp.createTemp('android-missing-');
    addTearDown(() => temp.delete(recursive: true));
    const linux = HostIdentity('linux', 'x64');
    // ANDROID_HOME set to an SDK with only its command-line tools, as on a
    // new computer.
    final sdk = p.join(temp.path, 'sdk');
    await Directory(p.join(sdk, 'cmdline-tools')).create(recursive: true);
    final env = {'ANDROID_HOME': sdk, 'HOME': temp.path};
    expect(locateAndroidSdk(linux, environment: env), isNull);
    expect(
      missingAndroidSdk(linux, environment: env),
      allOf(
        contains('ANDROID_HOME ($sdk) has no build-tools'),
        contains('sdkmanager "build-tools;'),
        contains('sdkmanager --licenses'),
      ),
    );
    final gone = p.join(temp.path, 'gone');
    expect(
      missingAndroidSdk(
        linux,
        configured: gone,
        environment: {'HOME': temp.path},
      ),
      contains('flutter config --android-sdk ($gone) does not exist'),
    );
    // `flutter config --machine` reports the SDK Flutter found when none is
    // configured: here the one ANDROID_HOME and ANDROID_SDK_ROOT both name.
    // It is told once, by the variables that set it.
    final both = {
      'ANDROID_HOME': sdk,
      'ANDROID_SDK_ROOT': sdk,
      'HOME': temp.path,
    };
    final once = missingAndroidSdk(linux, configured: sdk, environment: both);
    expect(once, isNot(contains('flutter config')));
    expect(
      once,
      contains('ANDROID_HOME and ANDROID_SDK_ROOT ($sdk) have no build-tools'),
    );
    expect(sdk.allMatches(once), hasLength(1), reason: once);
    // Nothing anywhere: where to get one.
    expect(
      missingAndroidSdk(linux, environment: {'HOME': temp.path}),
      allOf(
        startsWith('No Android SDK: install one'),
        contains('ANDROID_HOME'),
      ),
    );
  });

  test('doctor reports the SDK a build would use and its licences, '
      'without installing anything', () async {
    final temp = await Directory.systemTemp.createTemp('android-ready-');
    addTearDown(() => temp.delete(recursive: true));
    const linux = HostIdentity('linux', 'x64');
    final sdk = p.join(temp.path, 'sdk');
    final env = {'ANDROID_HOME': sdk, 'HOME': temp.path};
    var ready = androidReadiness(linux, environment: env);
    expect(ready.ready, isFalse);
    expect(ready.message, contains('does not exist'));
    await Directory(p.join(sdk, 'build-tools', '36.0.0'))
        .create(recursive: true);
    ready = androidReadiness(linux, environment: env);
    expect(ready.ready, isFalse);
    expect(
      ready.message,
      allOf(contains(sdk), contains('sdkmanager --licenses')),
    );
    await File(p.join(sdk, 'licenses', 'android-sdk-license'))
        .create(recursive: true)
        .then(
          (f) => f.writeAsString('\n24333f8a63b6825ea9c5514f83c2829b004d1fee'),
        );
    ready = androidReadiness(linux, environment: env);
    expect(ready.ready, isTrue);
    expect(ready.message, contains(sdk));
    // Flutter's own setting comes first, as for a build.
    final configured = p.join(temp.path, 'configured');
    await Directory(p.join(configured, 'build-tools')).create(recursive: true);
    ready = androidReadiness(linux, configured: configured, environment: env);
    expect(ready.ready, isFalse);
    expect(ready.message, contains(configured));
    // Only looked at: nothing was installed or accepted there.
    expect(Directory(configured).listSync().length, 1);
  });

  test('aapt comes from the newest build-tools that ships it', () async {
    final temp = await Directory.systemTemp.createTemp('android-aapt-');
    addTearDown(() => temp.delete(recursive: true));
    const host = HostIdentity('linux', 'x64');
    for (final version in ['9.0.0', '34.0.0', '35.0.0']) {
      final dir = Directory(p.join(temp.path, 'build-tools', version));
      await dir.create(recursive: true);
      if (version != '35.0.0') {
        await File(p.join(dir.path, 'aapt')).writeAsString('');
      }
    }
    expect(
      await selectAapt(temp.path, host),
      p.join(temp.path, 'build-tools', '34.0.0', 'aapt'),
    );
    await Directory(p.join(temp.path, 'build-tools')).delete(recursive: true);
    await Directory(p.join(temp.path, 'build-tools', 'x'))
        .create(recursive: true);
    await expectLater(
      selectAapt(temp.path, host),
      throwsA(
        isA<Failure>().having((e) => e.code, 'code', 'ANDROID_SDK_MISSING'),
      ),
    );
  });

  test('JAVA_HOME is only validated when set', () async {
    final temp = await Directory.systemTemp.createTemp('java-home-');
    addTearDown(() => temp.delete(recursive: true));
    const host = HostIdentity('windows', 'x64');
    checkJavaHome(host, environment: const {});
    expect(
      () => checkJavaHome(host, environment: {'JAVA_HOME': temp.path}),
      throwsA(
        isA<Failure>().having((e) => e.code, 'code', 'JAVA_HOME_INVALID'),
      ),
    );
    await File(p.join(temp.path, 'bin', 'java.exe')).create(recursive: true);
    checkJavaHome(host, environment: {'JAVA_HOME': temp.path});
  });

  group('AndroidPackage', () {
    late String project;
    setUp(() async {
      project = (await Directory.systemTemp.createTemp('android-out-')).path;
    });
    tearDown(() => Directory(project).delete(recursive: true));
    String outputs(String rest) =>
        p.join(project, 'build', 'app', 'outputs', rest);
    Future<void> touch(String rest) async {
      await File(outputs(rest)).create(recursive: true);
    }

    test('is chosen by the file extension', () {
      expect(
        AndroidPackage.of('out/app-release.aab'),
        AndroidPackage.appbundle,
      );
      expect(AndroidPackage.of('out/app-release.apk'), AndroidPackage.apk);
    });

    test(
      'an APK is where flutter_tools names it, its flavor lower-cased',
      () async {
        expect(
          await AndroidPackage.apk.output(project, null),
          outputs(p.join('flutter-apk', 'app-release.apk')),
        );
        expect(
          await AndroidPackage.apk.output(project, 'Paid_Store'),
          outputs(p.join('flutter-apk', 'app-paid_store-release.apk')),
        );
      },
    );

    test('an app bundle is the one in its variant directory', () async {
      await touch('bundle/release/app-release.aab');
      await touch('bundle/paid_StoreRelease/app-paid_Store-release.aab');
      expect(
        await AndroidPackage.appbundle.output(project, null),
        outputs(p.join('bundle', 'release', 'app-release.aab')),
      );
      expect(
        await AndroidPackage.appbundle.output(project, 'paid_Store'),
        outputs(
          p.join('bundle', 'paid_StoreRelease', 'app-paid_Store-release.aab'),
        ),
      );
      await expectLater(
        AndroidPackage.appbundle.output(project, 'free'),
        throwsA(
          isA<Failure>().having((e) => e.code, 'code', 'BUILD_APK_INVALID'),
        ),
      );
    });
  });
}
