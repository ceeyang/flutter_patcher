import 'package:test/test.dart';
import 'package:flutter_patcher/src/cli/core.dart';
import 'package:flutter_patcher/src/cli/patch/pipeline.dart';
import 'package:flutter_patcher/src/cli/patch/resources.dart';
import 'package:flutter_patcher/src/cli/patch/rules.dart';

Matcher rejects(String code) =>
    throwsA(isA<Failure>().having((f) => f.code, 'code', code));

PatchFacts facts([String strategy = 'bytecode']) =>
    PatchFacts(strategy, 'android', 'work');

void main() {
  group('compareInputs', () {
    final previous = {
      'app': {'native_files': {}},
      'dart_only': {'version': '1'},
      'plugin': {
        'native': true,
        'version': '1',
        'native_files': {'android/src/main/A.kt': 'a'},
      },
    };
    test('records pure Dart dependency changes, native ones as facts', () {
      // Test sources, docs and other platforms never reach the Android build.
      final quiet = facts();
      expect(
        compareInputs(
          {
            ...previous,
            'plugin': {
              'native': true,
              'version': '1',
              'native_files': {
                'android/src/main/A.kt': 'a',
                'android/src/test/T.kt': 't',
                'android/README.md': 'd',
                'ios/Classes/P.swift': 's',
              },
            },
          },
          previous,
          'app',
          quiet,
        ),
        isFalse,
      );
      expect(quiet.changed, isEmpty);
      final dart = facts();
      expect(
        compareInputs(
          {
            ...previous,
            'dart_only': {'version': '2'},
          },
          previous,
          'app',
          dart,
        ),
        isTrue,
      );
      expect(dart.changed, ['dependency:dart_only']);
      final native = facts('so');
      compareInputs(
        {
          ...previous,
          'plugin': {'native': true, 'version': '2'},
        },
        previous,
        'app',
        native,
      );
      expect(native.nativeDependencies, ['plugin']);
      expect(
        () => PatchRules().check(PatchStage.inputs, native),
        rejects('PATCH_NATIVE_CHANGE'),
      );
    });
    test('an SO patch carries a plugin whose native side is unchanged', () {
      Map<String, Object?> plugin(
        String version, {
        String kt = 'a',
        String decl = 'd',
        String tree = 't',
      }) => {
        'native': true,
        'version': version,
        'plugin_sha256': decl,
        'outside_lib_sha256': tree,
        'native_files': {'android/src/main/A.kt': kt},
      };
      const app = {
        'app': {'native_files': {}},
      };
      final before = {...app, 'plugin': plugin('1')};
      PatchFacts compare(Map now, [String strategy = 'so', Map? old]) {
        final f = facts(strategy);
        compareInputs({...app, ...now}, old ?? before, 'app', f);
        return f;
      }

      // Only its Dart code changed: libapp.so is rebuilt with it.
      final upgraded = compare({'plugin': plugin('2')});
      expect(upgraded.nativeDependencies, isEmpty);
      expect(upgraded.changed, ['dependency:plugin']);
      // Its Android code changed.
      expect(compare({'plugin': plugin('2', kt: 'b')}).nativeDependencies, [
        'plugin',
      ]);
      // What the generated registrant is made from changed.
      expect(compare({'plugin': plugin('2', decl: 'e')}).nativeDependencies, [
        'plugin',
      ]);
      // A file outside lib/ and android/ changed: an FFI plugin's src/, a
      // Rust crate, a pigeon definition.
      expect(compare({'plugin': plugin('2', tree: 'u')}).nativeDependencies, [
        'plugin',
      ]);
      // A bytecode host keeps a plugin's Dart code in the host: still native.
      expect(compare({'plugin': plugin('2')}, 'bytecode').nativeDependencies, [
        'plugin',
      ]);
      // A host that did not record one of the digests cannot tell.
      for (final key in ['plugin_sha256', 'outside_lib_sha256']) {
        final unrecorded = {
          ...app,
          'plugin': {...plugin('1')}..remove(key),
        };
        expect(
          compare({'plugin': plugin('2')}, 'so', unrecorded).nativeDependencies,
          ['plugin'],
          reason: key,
        );
      }
      // A new plugin with nothing for Android (a desktop one) is Dart alone.
      final desktop = {
        'native': true,
        'version': '1',
        'plugin_sha256': 'w',
        'outside_lib_sha256': 'x',
        'native_files': {'windows/p.cpp': 'c'},
      };
      final added = compare({'plugin': plugin('1'), 'desktop': desktop});
      expect(added.nativeDependencies, isEmpty);
      expect(added.changed, ['dependency:desktop']);
      // A new plugin with Android code needs a host that has it.
      expect(
        compare({'plugin': plugin('1'), 'other': plugin('1')})
            .nativeDependencies,
        ['other'],
      );
    });
    test('digests recorded on one side alone are no change', () {
      // A host built before they were recorded, patched after.
      final f = facts();
      final plugin = {
        'native': true,
        'version': '1',
        'native_files': {'android/A.kt': 'a'},
      };
      expect(
        compareInputs(
          {
            'app': {'native_files': {}},
            'plugin': {
              ...plugin,
              'plugin_sha256': 'd',
              'outside_lib_sha256': 't',
            },
          },
          {
            'app': {'native_files': {}},
            'plugin': plugin,
          },
          'app',
          f,
        ),
        isFalse,
      );
      expect(f.nativeDependencies, isEmpty);
    });
    test('iOS patches compare only what reaches the iOS build', () {
      Map<String, dynamic> app(Map<String, String> files) => {
        'app': {'native': false, 'version': '1', 'native_files': files},
      };
      final before = app({
        'ios/Runner/AppDelegate.swift': 'a',
        'ios/Flutter/Generated.xcconfig': 'path-1',
        'android/app/build.gradle': 'g',
      });
      // Paths Flutter regenerates, per-user Xcode state and Android files.
      final same = facts();
      compareInputs(
        app({
          'ios/Runner/AppDelegate.swift': 'a',
          'ios/Flutter/Generated.xcconfig': 'path-2',
          'ios/Runner.xcworkspace/xcuserdata/u.xcuserdatad/UI.xcuserstate': 'x',
          'android/app/build.gradle': 'changed',
        }),
        before,
        'app',
        same,
        platform: 'ios',
      );
      expect(same.appNativeChanged, isFalse);
      final changed = facts();
      compareInputs(
        app({
          'ios/Runner/AppDelegate.swift': 'b',
          'ios/Flutter/Generated.xcconfig': 'path-1',
          'android/app/build.gradle': 'g',
        }),
        before,
        'app',
        changed,
        platform: 'ios',
      );
      expect(changed.appNativeChanged, isTrue);
    });
    test('files Flutter, Gradle and IDEs write into android/ are no native '
        'change, in a host that recorded them too', () {
      Map<String, dynamic> app(Map<String, String> files) => {
        'app': {'native': false, 'version': '1', 'native_files': files},
      };
      const sources = {
        'android/app/build.gradle.kts': 'g',
        'android/gradle/wrapper/gradle-wrapper.properties': 'p',
        'android/app/src/main/AndroidManifest.xml': 'm',
      };
      // Git-ignored by Flutter's template; `flutter build` injects the
      // wrapper and an IDE writes the module file.
      const injected = {
        'android/gradlew': 'w',
        'android/gradlew.bat': 'b',
        'android/gradle/wrapper/gradle-wrapper.jar': 'j',
        'android/app_android.iml': 'i',
        'android/.kotlin/sessions/kotlin-compiler-1.salive': 's',
        'android/.idea/workspace.xml': 'x',
        'android/key.properties': 'k',
        'android/app/upload.jks': 'u',
        // Git's own files steer checkouts, not builds; a clone with
        // core.autocrlf rewrites the template's android/.gitignore.
        'android/.gitignore': 'g',
        'android/app/.gitattributes': 'a',
      };
      for (final (now, before) in [
        // A fresh clone patching a host built where they existed.
        (sources, {...sources, ...injected}),
        // `flutter build apk --debug` ran after the host was built.
        ({...sources, ...injected}, sources),
        ({...sources, 'android/gradlew': 'other'}, {...sources, ...injected}),
      ]) {
        final f = facts();
        compareInputs(app(now), app(before), 'app', f);
        expect(f.appNativeChanged, isFalse, reason: '${now.keys}');
        expect(f.appNativeFiles, isEmpty);
        PatchRules().check(PatchStage.inputs, f);
      }
      // The Gradle version is in gradle-wrapper.properties: a build input.
      final gradle = facts();
      compareInputs(
        app({
          ...sources,
          'android/gradle/wrapper/gradle-wrapper.properties': 'p2',
        }),
        app({...sources, ...injected}),
        'app',
        gradle,
      );
      expect(gradle.appNativeChanged, isTrue);
      expect(gradle.appNativeFiles, [
        'android/gradle/wrapper/gradle-wrapper.properties',
      ]);
    });
    test('a native change names the files, a long list cut short', () {
      Map<String, dynamic> app(Map<String, String> files) => {
        'app': {'native': false, 'version': '1', 'native_files': files},
      };
      final f = facts();
      compareInputs(
        app({
          'android/app/build.gradle.kts': 'g2',
          'android/app/src/main/kotlin/New.kt': 'n',
          'android/settings.gradle.kts': 's',
        }),
        app({
          'android/app/build.gradle.kts': 'g',
          'android/app/src/main/kotlin/Old.kt': 'o',
          'android/settings.gradle.kts': 's',
        }),
        'app',
        f,
      );
      expect(f.appNativeFiles, [
        'android/app/build.gradle.kts',
        'android/app/src/main/kotlin/New.kt (added)',
        'android/app/src/main/kotlin/Old.kt (removed)',
      ]);
      expect(
        () => PatchRules().check(PatchStage.inputs, f),
        throwsA(
          isA<Failure>()
              .having((e) => e.code, 'code', 'PATCH_NATIVE_CHANGE')
              .having(
                (e) => e.message,
                'message',
                allOf(
                  startsWith('Application native sources changed'),
                  contains('android/app/build.gradle.kts'),
                  contains('android/app/src/main/kotlin/New.kt (added)'),
                  contains('android/app/src/main/kotlin/Old.kt (removed)'),
                  contains('rebuild host'),
                ),
              ),
        ),
      );
      final many = facts();
      compareInputs(
        app({for (var i = 10; i < 40; i++) 'android/app/src/main/F$i.kt': 'x'}),
        app(const {}),
        'app',
        many,
      );
      expect(many.appNativeFiles, hasLength(30));
      expect(
        () => PatchRules().check(PatchStage.inputs, many),
        throwsA(
          isA<Failure>().having(
            (e) => e.message,
            'message',
            allOf(
              contains('android/app/src/main/F10.kt (added)'),
              isNot(contains('F39.kt')),
              contains('more)'),
            ),
          ),
        ),
      );
    });
    test('a native plugin new since the release is called added', () {
      final f = facts('so');
      compareInputs(
        {
          ...previous,
          'camera': {
            'native': true,
            'version': '1',
            'native_files': {'android/src/main/C.kt': 'c'},
          },
        }..remove('plugin'),
        previous,
        'app',
        f,
      );
      expect(f.nativeDependencies, unorderedEquals(['camera', 'plugin']));
      final messages = patchRules
          .firstWhere((r) => r.code == 'PATCH_NATIVE_CHANGE')
          .findings(f);
      expect(messages, [
        'Native plugin/build hook added: camera; removed: plugin',
      ]);
    });
    test('every native package a change involves is named, not the first', () {
      // Adding shared_preferences brings its platform packages and jni.
      final f = facts('bytecode');
      Map<String, Object> native(String file) => {
        'native': true,
        'version': '1',
        'native_files': {file: 'h'},
      };
      compareInputs(
        {
          ...previous,
          'plugin': native('android/src/main/Changed.kt'),
          for (final name in [
            'shared_preferences_android',
            'jni',
            'jni_flutter',
            for (var i = 0; i < 8; i++) 'extra_0$i',
          ])
            name: native('android/src/main/P.kt'),
        },
        previous,
        'app',
        f,
      );
      expect(
        () => PatchRules().check(PatchStage.inputs, f),
        throwsA(
          isA<Failure>()
              .having((e) => e.code, 'code', 'PATCH_NATIVE_CHANGE')
              .having(
                (e) => e.message,
                'message',
                allOf(
                  startsWith('Native plugin/build hook added: extra_00, '),
                  contains('jni, jni_flutter'),
                  // Eleven were added: the first ten, and how many more.
                  contains('(+1 more)'),
                  isNot(contains('shared_preferences_android')),
                  endsWith('; changed: plugin'),
                ),
              ),
        ),
      );
      // One package reads as it always did.
      final one = facts('so');
      compareInputs(
        {...previous, 'plugin': native('android/src/main/Changed.kt')},
        previous,
        'app',
        one,
      );
      expect(
        patchRules
            .firstWhere((r) => r.code == 'PATCH_NATIVE_CHANGE')
            .findings(one),
        ['Native plugin/build hook changed: plugin'],
      );
    });
  });

  group('rules', () {
    test('a patch that would run FFI in the interpreter is rejected', () {
      final f = facts()
        ..report = {
          'checks': {'ffi': []},
        };
      PatchRules().check(PatchStage.compile, f);
      f.report = {'checks': <String, dynamic>{}}; // tools without the check
      PatchRules().check(PatchStage.compile, f);
      f.report = {
        'checks': {
          'ffi': [
            {'message': 'FFI call asFunction', 'file': 'main.dart', 'line': 3},
          ],
        },
      };
      expect(
        () => PatchRules().check(PatchStage.compile, f),
        rejects('PATCH_FFI_UNSUPPORTED'),
      );
      // A rebuilt libapp.so runs FFI natively.
      final so = facts('so')..report = f.report;
      PatchRules().check(PatchStage.compile, so);
    });
    test(
      'a define no source reads is rejected by name, for both strategies',
      () {
        for (final strategy in ['bytecode', 'so']) {
          final f = facts(strategy)
            ..defineReaders = {
              'API': ['package:app/main.dart'],
              'APl': [],
            };
          expect(
            () => PatchRules().check(PatchStage.inputs, f),
            throwsA(
              isA<Failure>()
                  .having((e) => e.code, 'code', 'PATCH_DEFINE_UNREAD')
                  .having((e) => e.message, 'message', contains('define APl ')),
            ),
          );
          f.defineReaders = {
            'API': ['package:app/main.dart'],
          };
          PatchRules().check(PatchStage.inputs, f);
        }
      },
    );
    test('native changes reject before pinned packages', () {
      final f = facts()
        ..changedPlugins.add('camera')
        ..changedPinned['http'] = (
          why: 'reached via a -> http',
          version: '1.0.0',
        );
      expect(
        () => PatchRules().check(PatchStage.inputs, f),
        rejects('PATCH_NATIVE_CHANGE'),
      );
      f.changedPlugins.clear();
      expect(
        () => PatchRules().check(PatchStage.inputs, f),
        throwsA(
          isA<Failure>().having(
            (e) => e.message,
            'message',
            contains('  http: 1.0.0'),
          ),
        ),
      );
      expect(
        () => PatchRules().check(
          PatchStage.inputs,
          facts('so')..changedPinned.addAll(f.changedPinned),
        ),
        returnsNormally,
      );
    });
    test('both strategies need the engine asset channel for assets', () {
      for (final strategy in ['bytecode', 'so']) {
        final f = facts(strategy)..assets = ['a'];
        expect(
          () => PatchRules().check(PatchStage.resources, f),
          rejects('PATCH_ENGINE_UNSUPPORTED'),
        );
        f.engineCapabilities = [assetOverlay];
        PatchRules().check(PatchStage.resources, f);
        f.deletedAssets = ['b'];
        expect(
          () => PatchRules().check(PatchStage.resources, f),
          rejects('PATCH_ASSET_DELETE_UNSUPPORTED'),
        );
      }
    });
    test('the final verdicts of a bytecode module', () {
      final f = facts()
        ..tier = 'whole'
        ..report = {'status': 'rejected'};
      expect(
        () => PatchRules().check(PatchStage.code, f),
        rejects('PATCH_UNSAFE'),
      );
      f.report = {
        'status': 'compiled',
        'dynamic_fonts': [{}],
      };
      expect(
        () => PatchRules().check(PatchStage.code, f),
        rejects('PATCH_DYNAMIC_ICON'),
      );
      // A host with whole icon fonts lets its code build IconData at run time.
      PatchRules().check(PatchStage.code, f..hostIconsWhole = true);
      expect(
        () => PatchRules().check(PatchStage.result, facts('so')),
        rejects('PATCH_NO_CHANGES'),
      );
    });
    test('assets that differ only in line endings are no change of their '
        'own, and are named beside a real one', () {
      for (final strategy in ['bytecode', 'so']) {
        PatchFacts lineEndings() => facts(strategy)
          ..engineCapabilities = [assetOverlay]
          ..assets = ['assets/a.txt', 'assets/b.txt', 'AssetManifest.bin']
          ..assetLineEndings = ['assets/a.txt', 'assets/b.txt']
          ..assetsOnlyLineEndings = true
          ..changed.addAll(['asset:assets/a.txt', 'asset:assets/b.txt']);
        // Nothing else changed: refused as no change, the assets named with
        // how to check them out as built.
        expect(
          () => PatchRules().check(PatchStage.resources, lineEndings()),
          throwsA(
            isA<Failure>()
                .having((e) => e.code, 'code', 'PATCH_NO_CHANGES')
                .having(
                  (e) => e.message,
                  'message',
                  allOf(
                    contains(
                      'only in line endings (CRLF/LF): assets/a.txt, '
                      'assets/b.txt',
                    ),
                    contains('git core.autocrlf'),
                    contains('--assets'),
                  ),
                ),
          ),
        );
        // A real change beside them: the patch ships, with a warning.
        final real = lineEndings()..changed.add('libapp.so');
        final rules = PatchRules()..check(PatchStage.resources, real);
        final warning = rules.warnings.singleWhere(
          (w) => w['code'] == 'PATCH_ASSET_LINE_ENDINGS',
        );
        expect(warning['message'], contains('assets/a.txt, assets/b.txt'));
        expect(warning['message'], contains('git core.autocrlf'));
        // Assets named with --assets are wanted as they are.
        final named = lineEndings()..assetsRequested = true;
        final asked = PatchRules()..check(PatchStage.resources, named);
        expect(
          asked.warnings.map((w) => w['code']),
          contains('PATCH_ASSET_LINE_ENDINGS'),
        );
        // No line ending difference: no warning.
        final plain = facts(strategy)
          ..engineCapabilities = [assetOverlay]
          ..assets = ['assets/a.txt', 'AssetManifest.bin']
          ..changed.add('asset:assets/a.txt');
        expect(
          (PatchRules()..check(PatchStage.resources, plain)).warnings,
          isEmpty,
        );
      }
    });
    group('Dart sources that differ only in line endings', () {
      const main = 'package:app/main.dart', pure = 'package:pure/pure.dart';
      PatchFacts dart() => facts()
        ..engineCapabilities = [assetOverlay]
        ..dartLineEndings = [main, pure]
        ..changed.addAll([main, pure]);
      Matcher noChanges(List<Matcher> message) => throwsA(
        isA<Failure>()
            .having((e) => e.code, 'code', 'PATCH_NO_CHANGES')
            .having((e) => e.message, 'message', allOf(message)),
      );

      test('alone are no change: refused, named, with the fix', () {
        expect(
          () => PatchRules().check(PatchStage.resources, dart()),
          noChanges([
            contains(
              'Dart sources differ from the release only in line endings '
              '(CRLF/LF): $main, $pure',
            ),
            contains('git core.autocrlf'),
            isNot(contains('--assets')),
          ]),
        );
      });

      test('beside assets that differ only in line endings are named in '
          'one message', () {
        final f = dart()
          ..assets = ['assets/a.txt', 'AssetManifest.bin']
          ..assetLineEndings = ['assets/a.txt']
          ..assetsOnlyLineEndings = true
          ..changed.add('asset:assets/a.txt');
        expect(
          () => PatchRules().check(PatchStage.resources, f),
          noChanges([
            contains(
              'Dart sources ($main, $pure) and assets (assets/a.txt) differ '
              'from the release only in line endings (CRLF/LF)',
            ),
            contains('git core.autocrlf'),
            contains('--assets'),
          ]),
        );
        // Assets named with --assets are wanted as they are: the patch
        // ships, and says what else only line endings changed.
        final rules = PatchRules()
          ..check(PatchStage.resources, f..assetsRequested = true);
        expect(
          rules.warnings.map((w) => w['code']),
          containsAll(['PATCH_ASSET_LINE_ENDINGS', 'PATCH_DART_LINE_ENDINGS']),
        );
      });

      test('beside a real change ship, with a warning naming them', () {
        final f = dart()..changed.add('package:app/real.dart');
        final rules = PatchRules()..check(PatchStage.resources, f);
        final warning = rules.warnings.singleWhere(
          (w) => w['code'] == 'PATCH_DART_LINE_ENDINGS',
        );
        expect(
          warning['message'],
          allOf(
            contains('only in line endings (CRLF/LF): $main, $pure'),
            contains('git core.autocrlf'),
            isNot(contains('package:app/real.dart')),
          ),
        );
        // So does a real asset change.
        final asset = dart()
          ..assets = ['assets/a.txt', 'AssetManifest.bin']
          ..changed.add('asset:assets/a.txt');
        expect(
          (PatchRules()..check(PatchStage.resources, asset)).warnings.map(
            (w) => w['code'],
          ),
          ['PATCH_DART_LINE_ENDINGS'],
        );
      });

      test('real changes alone draw no warning', () {
        final f = facts()..changed.add('package:app/real.dart');
        expect(
          (PatchRules()..check(PatchStage.resources, f)).warnings,
          isEmpty,
        );
      });

      test('of a plugin or a pinned package say so where they refuse', () {
        final plugin = facts()
          ..dartLineEndings = ['package:xplug/xplug.dart']
          ..changed.add('package:xplug/xplug.dart')
          ..changedPlugins.add('xplug');
        expect(
          () => PatchRules().check(PatchStage.inputs, plugin),
          throwsA(
            isA<Failure>()
                .having((e) => e.code, 'code', 'PATCH_NATIVE_CHANGE')
                .having(
                  (e) => e.message,
                  'message',
                  allOf(
                    contains(
                      'Native plugin Dart sources differ from the release '
                      'only in line endings (CRLF/LF): package:xplug/xplug.dart',
                    ),
                    contains('git core.autocrlf'),
                  ),
                ),
          ),
        );
        // One really changed beside it is named as before.
        plugin
          ..changed.add('package:yplug/yplug.dart')
          ..changedPlugins.add('yplug');
        expect(
          () => PatchRules().check(PatchStage.inputs, plugin),
          throwsA(
            isA<Failure>().having(
              (e) => e.message,
              'message',
              allOf(
                startsWith(
                  'Native plugin changes require a new host release: yplug',
                ),
                contains(
                  'only in line endings (CRLF/LF): '
                  'package:xplug/xplug.dart',
                ),
              ),
            ),
          ),
        );
        final pinned = facts()
          ..dartLineEndings = ['package:util/util.dart']
          ..changed.add('package:util/util.dart')
          ..changedPinned['util'] = (
            why: 'reached via xplug -> util',
            version: '1.0.0',
          );
        expect(
          () => PatchRules().check(PatchStage.inputs, pinned),
          throwsA(
            isA<Failure>()
                .having((e) => e.code, 'code', 'PATCH_PINNED_PACKAGE_CHANGED')
                .having(
                  (e) => e.message,
                  'message',
                  allOf(
                    contains(
                      'only in line endings (CRLF/LF): package:util/util.dart',
                    ),
                    contains('git core.autocrlf'),
                  ),
                ),
          ),
        );
      });
    });
    test('warnings accumulate instead of rejecting', () {
      final rules = PatchRules([
        PatchRule('W', PatchStage.result, (f) => ['one', 'two'], reject: false),
      ]);
      rules.check(PatchStage.result, facts());
      expect(rules.warnings.map((w) => w['message']), ['one', 'two']);
      expect(
        PatchRules.describe().map((r) => r['code']),
        containsAll(['PATCH_NATIVE_CHANGE', 'PATCH_NO_CHANGES']),
      );
    });
  });
}
