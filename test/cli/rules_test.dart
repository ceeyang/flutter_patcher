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
