import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:flutter_patcher/src/cli/core.dart';
import 'package:flutter_patcher/src/cli/run_work.dart';

void main() {
  late Directory temp;
  late String base;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('run-work-');
    base = p.join(temp.path, 'builds', 'run');
  });
  tearDown(() => temp.delete(recursive: true));

  List<String> runs() =>
      Directory(p.dirname(base))
          .listSync()
          .map((e) => p.basename(e.path))
          .toList()
        ..sort();

  Future<String> failed(int minutesAgo) async {
    final work = await RunWork.create(base);
    final marker = File(p.join(work, 'failure.json'))..writeAsStringSync('{}');
    await marker.setLastModified(
      DateTime.now().subtract(Duration(minutes: minutesAgo)),
    );
    return p.basename(work);
  }

  group('RunWork', () {
    test('a finished run removes its directory', () async {
      final work = await RunWork.create(base);
      File(p.join(work, '0-prepare.log')).writeAsStringSync('log');
      await RunWork.finish(work);
      expect(Directory(work).existsSync(), isFalse);
    });
    test('only the newest failed runs stay as evidence', () async {
      final names = [
        for (final age in [50, 40, 30, 20, 10]) await failed(age),
      ];
      await RunWork.create(base);
      final kept = runs();
      expect(kept, containsAll(names.skip(2)));
      expect(kept, isNot(contains(names[0])));
      expect(kept, isNot(contains(names[1])));
    });
    test('a failed run leaves at most the newest failed runs once it has '
        'recorded its failure', () async {
      final names = [
        for (final age in [30, 20, 10]) await failed(age),
      ];
      final work = await RunWork.create(base);
      await RunWork.fail(work, {'phase': 'apk', 'code': 'BUILD_STEP_FAILED'});
      expect(
        jsonDecode(File(p.join(work, 'failure.json')).readAsStringSync()),
        {'phase': 'apk', 'code': 'BUILD_STEP_FAILED'},
      );
      // At rest, as many as are kept: the oldest went.
      expect(runs(), [...names.skip(1), p.basename(work)]..sort());
    });
    test('a run directory is named with the platform\'s separators', () async {
      // As the pipelines name it: `<cache>/builds/run`.
      final work = await RunWork.create('${p.dirname(base)}/run');
      expect(work, p.normalize(work));
      expect(p.dirname(work), p.dirname(base));
    });
    test('an unfinished run is kept until it is abandoned', () async {
      final running = p.basename(await RunWork.create(base));
      await RunWork.prune(base);
      expect(runs(), [running]);
      await RunWork.prune(
        base,
        now: DateTime.now().add(RunWork.abandoned + const Duration(hours: 1)),
      );
      expect(runs(), isEmpty);
    });
    test('a run under the cache lock removes runs killed before it, and '
        'keeps failed ones as evidence', () async {
      // A build killed mid-way: no failure.json, minutes old.
      final killed = p.basename(await RunWork.create(base));
      final failure = await failed(5);
      final work = await RunWork.create(base, exclusive: true);
      expect(runs(), [failure, p.basename(work)]..sort());
      expect(runs(), isNot(contains(killed)));
    });
    test('other kinds of runs are left alone', () async {
      final other = Directory(p.join(p.dirname(base), 'other.pending-1-2'))
        ..createSync(recursive: true);
      await RunWork.prune(
        base,
        now: DateTime.now().add(const Duration(days: 30)),
      );
      expect(other.existsSync(), isTrue);
    });
  });

  group('failures', () {
    final full = Platform.isWindows ? 112 : 28;
    test('a full disk is reported as such, with its path', () {
      final error = FileSystemException(
        'writeFrom failed',
        r'C:\cache\run\analysis.dill',
        OSError('full', full),
      );
      final failure = unexpectedFailure('BUILD_FAILED', 'Build', error);
      expect(failure.code, 'DISK_FULL');
      expect(failure.message, contains('analysis.dill'));
    });
    test('file system errors name the path and the OS reason', () {
      final failure = unexpectedFailure(
        'BUILD_FAILED',
        'Build',
        FileSystemException('Cannot open file', '/x/y', OSError('Denied', 5)),
      );
      expect(failure.code, 'BUILD_FAILED');
      expect(failure.message, allOf(contains('/x/y'), contains('Denied')));
    });
    test('other errors never quote their text', () {
      final failure = unexpectedFailure(
        'PATCH_FAILED',
        'Patch',
        const FormatException('secret-key-bytes'),
      );
      expect(failure.message, 'Patch failed (FormatException).');
    });
    test('a failed step quotes its last lines', () {
      final failure = stepFailure(
        'BUILD_STEP_FAILED',
        'analysis',
        CommandResult(255, 'one\ntwo', 'three\nfour\n'),
        '/work',
      );
      expect(failure.code, 'BUILD_STEP_FAILED');
      expect(
        failure.message,
        'analysis failed (exit 255): three | four; evidence: /work',
      );
    });
    // What `flutter build apk` printed for a Dart error, as a patch of an
    // SO host got it on Linux.
    const gradleDartError = '''
Running Gradle task 'assembleRelease'...
lib/main.dart:12:27: Error: Expected ';' after this.
const greeting = 'greeting v1'
                 ^^^^^^^^^^^^^
lib/main.dart:40:5: Error: Undefined name 'missing'.
    missing;
    ^^^^^^^
Target kernel_snapshot_program failed: Exception


FAILURE: Build failed with an exception.

* What went wrong:
Execution failed for task ':app:compileFlutterBuildRelease'.
> Process 'command '/work/flutter/bin/flutter'' finished with non-zero exit value 1

* Try:
> Run with --stacktrace option to get the stack trace.

BUILD FAILED in 19s
Gradle task assembleRelease failed with exit code 1
''';
    test('Dart errors are found in a build\'s output, with their place in '
        'the project and without the tool\'s own lines', () {
      expect(
        dartErrors(gradleDartError),
        "lib/main.dart:12:27: Expected ';' after this. | "
        "lib/main.dart:40:5: Undefined name 'missing'.",
      );
      expect(dartErrors('BUILD FAILED in 19s\nError: no location'), isNull);
      // What flutter_tools adds for `build bundle`: its own stack is left.
      final project = p.join(Directory.systemTemp.path, 'work', 'project');
      final uri = p.toUri(p.join(project, 'lib', 'a b.dart'));
      expect(
        dartErrors(
          '$uri:3:1: Error: Type \'Foo\' not found.\n'
          'Foo x;\n^^^\n'
          '#0      KernelSnapshot.build (package:flutter_tools/src/'
          'build_system/targets/common.dart:314:7)\n'
          '${[for (var i = 0; i < 9; i++) 'lib/e$i.dart:1:1: Error: e$i.'].join('\n')}\n',
          project: project,
        ),
        "lib/a b.dart:3:1: Type 'Foo' not found. | lib/e0.dart:1:1: e0. | "
        'lib/e1.dart:1:1: e1. | lib/e2.dart:1:1: e2. | '
        'lib/e3.dart:1:1: e3. (and 5 more)',
      );
    });
    test('a step that failed on Dart errors quotes them, not the last '
        'lines; a patch\'s step is a compile failure', () {
      final build = stepFailure(
        'BUILD_STEP_FAILED',
        'apk',
        CommandResult(1, gradleDartError, ''),
        '/work',
      );
      expect(build.code, 'BUILD_STEP_FAILED');
      expect(
        build.message,
        "apk failed (exit 1): Dart compilation failed: lib/main.dart:12:27: "
        "Expected ';' after this. | lib/main.dart:40:5: Undefined name "
        "'missing'.; evidence: /work",
      );
      final patch = stepFailure(
        'BUILD_STEP_FAILED',
        'apk',
        CommandResult(1, gradleDartError, ''),
        '/work',
        compile: 'PATCH_COMPILE_FAILED',
      );
      expect(patch.code, 'PATCH_COMPILE_FAILED');
      expect(
        patch.message,
        allOf(
          startsWith("Dart compilation failed: lib/main.dart:12:27: "),
          endsWith('; evidence: /work'),
          isNot(contains('Gradle')),
        ),
      );
      // No Dart error: the step's own code, also for a patch.
      expect(
        stepFailure(
          'BUILD_STEP_FAILED',
          'apk',
          CommandResult(1, 'BUILD FAILED in 2s', ''),
          '/work',
          compile: 'PATCH_COMPILE_FAILED',
        ).code,
        'BUILD_STEP_FAILED',
      );
    });
    test('a Gradle failure quotes what Gradle says went wrong', () {
      final failure = stepFailure(
        'BUILD_STEP_FAILED',
        'apk',
        CommandResult(1, '''
FAILURE: Build failed with an exception.

* What went wrong:
Could not determine the dependencies of task ':app:compileReleaseJavaWithJavac'.
> Failed to install the following SDK components:
      platforms;android-34 Android SDK Platform 34
  The SDK directory is not writable (/work/android-sdk)

* Try:
> Run with --stacktrace option to get the stack trace.

BUILD FAILED in 4s
''', 'Gradle task assembleRelease failed with exit code 1'),
        '/work',
      );
      expect(
        failure.message,
        allOf(
          contains('Could not determine the dependencies of task'),
          contains('The SDK directory is not writable (/work/android-sdk)'),
          isNot(contains('Run with --stacktrace')),
          endsWith('; evidence: /work'),
        ),
      );
    });
    test('an Android SDK whose licences were never accepted is named, with '
        'the command that accepts them and the step\'s log', () {
      // What `flutter build apk` printed on a new computer (AGP 8, Gradle
      // run with -q): the NDK was the first package it had to install.
      const output = '''
Running Gradle task 'assembleRelease'...
Checking the license for package NDK (Side by side) 28.2.13676358 in /sdk/licenses
Warning: License for package NDK (Side by side) 28.2.13676358 not accepted.

FAILURE: Build failed with an exception.

* Where:
Build file '/work/app/android/build.gradle.kts' line: 19

* What went wrong:
A problem occurred configuring project ':app'.
> com.android.builder.sdk.LicenceNotAcceptedException: Failed to install the following Android SDK packages as some licences have not been accepted.
     ndk;28.2.13676358 NDK (Side by side) 28.2.13676358
     cmake;3.22.1 CMake 3.22.1
  To build this project, accept the SDK license agreements and install the missing components using the Android Studio SDK Manager.
  All licenses can be accepted using the sdkmanager command line tool:
  sdkmanager --licenses
  Or, to transfer the license agreements from one workstation to another, see https://developer.android.com/studio/intro/update.html#download-with-gradle

  Using Android SDK: /sdk

* Try:
> Run with --stacktrace option to get the stack trace.

BUILD FAILED in 8s
Gradle task assembleRelease failed with exit code 1
''';
      final failure = stepFailure(
        'BUILD_STEP_FAILED',
        'apk',
        CommandResult(1, output, ''),
        '/work',
        log: '/work/10-apk.log',
      );
      expect(failure.code, 'BUILD_STEP_FAILED');
      expect(
        failure.message,
        'apk failed (exit 1): the Android SDK licences of ndk;28.2.13676358, '
        'cmake;3.22.1 are not accepted: run `sdkmanager --licenses` (or '
        '`flutter doctor --android-licenses`) and accept them, then build '
        'again; log: /work/10-apk.log; evidence: /work',
      );
      // Older Android Gradle plugins said it as a list.
      expect(
        stepFailure(
          'BUILD_STEP_FAILED',
          'apk',
          CommandResult(
            1,
            'You have not accepted the license agreements of the following '
                'SDK components:\n[Android SDK Platform 34].\nBUILD FAILED',
            '',
          ),
          '/work',
        ).message,
        contains('licences of Android SDK Platform 34 are not accepted'),
      );
    });
    test('a tool that failed on Dart errors is a compile failure without '
        'the tool\'s stack', () {
      final result = CommandResult(
        1,
        '',
        'lib/main.dart:9:3: Error: Expected an identifier, but got \'}\'.\n'
            '  }\n  ^\n'
            'Target kernel_snapshot_program failed: Exception\n'
            '#0      KernelSnapshot.build (package:flutter_tools/src/'
            'build_system/targets/common.dart:314:7)\n'
            '<asynchronous suspension>\n',
      );
      final failure = toolFailure(
        'flutter',
        result,
        compile: 'PATCH_COMPILE_FAILED',
        evidence: '/work',
      );
      expect(failure.code, 'PATCH_COMPILE_FAILED');
      expect(
        failure.message,
        "Dart compilation failed: lib/main.dart:9:3: Expected an identifier, "
        "but got '}'.; evidence: /work",
      );
      // Anything else stays the tool's failure, with its output.
      final other = toolFailure(
        'flutter',
        CommandResult(1, 'out', 'err'),
        compile: 'PATCH_COMPILE_FAILED',
        evidence: '/work',
      );
      expect(other.code, 'TOOL_FAILED');
      expect(other.message, 'flutter exited 1: err\nout; evidence: /work');
    });
    // An asset pubspec.yaml declares, its file deleted: what `flutter build
    // apk` (an SO patch) and `flutter build bundle` (a bytecode patch)
    // printed on Linux.
    const missingAsset =
        'No file or variants found for asset: assets/%E4%B8%AD%E6%96%87.txt.\n'
        '\n'
        'Error detected in pubspec.yaml:\n';
    const gradleMissingAsset =
        '''
Running Gradle task 'assembleRelease'...
$missingAsset
Target aot_android_asset_bundle failed: Exception: Failed to bundle asset files.

FAILURE: Build failed with an exception.

* What went wrong:
Execution failed for task ':app:compileFlutterBuildRelease' (registered by plugin 'com.android.internal.application').
> Process 'command '/work/flutter/bin/flutter'' finished with non-zero exit value 1

* Try:
> Run with --stacktrace option to get the stack trace.

BUILD FAILED in 9s
''';
    const bundleMissingAsset =
        '${missingAsset}Target release_flutter_bundle failed: Exception: '
        'Failed to bundle asset files.\n'
        '#0      copyAssets (package:flutter_tools/src/build_system/targets/'
        'assets.dart:62:5)\n'
        '<asynchronous suspension>\n'
        '#1      ReleaseCopyFlutterBundle.build (package:flutter_tools/src/'
        'build_system/targets/android.dart:166:5)\n'
        '<asynchronous suspension>\n';
    test('a declared asset whose file is gone fails a patch of either kind '
        'with one code, naming the asset and not the tool\'s stack', () {
      final so = stepFailure(
        'BUILD_STEP_FAILED',
        'apk',
        CommandResult(1, gradleMissingAsset, ''),
        '/work',
        compile: 'PATCH_COMPILE_FAILED',
        asset: 'PATCH_ASSET_INVALID',
        log: '/work/0-apk.log',
      );
      final bytecode = toolFailure(
        'flutter',
        CommandResult(1, '', bundleMissingAsset),
        compile: 'PATCH_COMPILE_FAILED',
        asset: 'PATCH_ASSET_INVALID',
        evidence: '/work',
        log: '/work/bundle.log',
      );
      for (final failure in [so, bytecode]) {
        expect(failure.code, 'PATCH_ASSET_INVALID');
        expect(
          failure.message,
          allOf(
            startsWith(
              'No file or variants found for asset: '
              'assets/%E4%B8%AD%E6%96%87.txt (assets/中文.txt)',
            ),
            contains('pubspec.yaml'),
            isNot(contains('compileFlutterBuildRelease')),
            isNot(contains('#0')),
            isNot(contains('asynchronous suspension')),
            endsWith('; evidence: /work'),
          ),
        );
      }
      expect(so.message, contains('; log: /work/0-apk.log'));
      expect(bytecode.message, contains('; log: /work/bundle.log'));
      expect(
        so.message.split('; log:').first,
        bytecode.message.split('; log:').first,
      );
      // A host build that meets it keeps its step's code, with the reason.
      final build = stepFailure(
        'BUILD_STEP_FAILED',
        'apk',
        CommandResult(1, gradleMissingAsset, ''),
        '/work',
      );
      expect(build.code, 'BUILD_STEP_FAILED');
      expect(
        build.message,
        startsWith(
          'apk failed (exit 1): No file or variants found for asset: '
          'assets/%E4%B8%AD%E6%96%87.txt (assets/中文.txt)',
        ),
      );
    });
    test('a declared asset whose file is gone: a patch says deleting it '
        'needs a new host, a host build to restore it or drop it', () {
      final patch = toolFailure(
        'flutter',
        CommandResult(1, '', bundleMissingAsset),
        asset: 'PATCH_ASSET_INVALID',
        evidence: '/work',
      );
      final so = stepFailure(
        'BUILD_STEP_FAILED',
        'apk',
        CommandResult(1, gradleMissingAsset, ''),
        '/work',
        asset: 'PATCH_ASSET_INVALID',
      );
      for (final failure in [patch, so]) {
        expect(
          failure.message,
          contains(
            'pubspec.yaml declares an asset whose file is missing: restore '
            'the file (deleting an asset requires a new host)',
          ),
        );
      }
      // A host build is that new host.
      final build = stepFailure(
        'BUILD_STEP_FAILED',
        'apk',
        CommandResult(1, gradleMissingAsset, ''),
        '/work',
      );
      expect(
        build.message,
        allOf(
          contains(
            'pubspec.yaml declares an asset whose file is missing: restore '
            'the file, or remove its declaration from pubspec.yaml',
          ),
          isNot(contains('new host')),
          endsWith('; evidence: /work'),
        ),
      );
    });
    test(
      'a tool\'s Dart stack stays in its log; the failure names the log',
      () {
        const crash =
            'Oops: the bundle could not be written.\n'
            '#0      writeBundle (package:flutter_tools/src/bundle.dart:9:5)\n'
            '<asynchronous suspension>\n'
            '#1      BuildBundleCommand.runCommand (package:flutter_tools/src/'
            'commands/build_bundle.dart:120:3)\n';
        final logged = toolFailure(
          'flutter',
          CommandResult(1, 'Building...', crash),
          evidence: '/work',
          log: '/work/bundle.log',
        );
        expect(logged.code, 'TOOL_FAILED');
        expect(
          logged.message,
          'flutter exited 1: Oops: the bundle could not be written.\n'
          'Building...; log: /work/bundle.log; evidence: /work',
        );
        // No log to keep it: the failure says it was left out.
        final unlogged = toolFailure('flutter', CommandResult(1, '', crash));
        expect(
          unlogged.message,
          allOf(
            startsWith(
              'flutter exited 1: Oops: the bundle could not be written.',
            ),
            isNot(contains('#0')),
            isNot(contains('asynchronous suspension')),
            contains('Dart stack trace left out'),
          ),
        );
      },
    );
    // Two SO patches on a Windows VM short of memory (commit 15.1G of
    // 15.8G): what `flutter build apk` printed, from the step logs and the
    // Gradle daemon's log. The first time the flutter tool itself crashed
    // (0xC0000409) printing it; the CLI's message quoted only its last two
    // native frames.
    const vmOutOfMemory = '''
Running Gradle task 'assembleRelease'...
Flutter assets will be downloaded from file:///C:/Users/cee/.flutter_patcher/mirrors/3.50.1/2d434e13-cd14-4e60-9a62-34f2f6fdb318/. Make sure you trust this source!
../../runtime/platform/allocation.cc: 22: error: Out of memory.
version=3.14.0 (stable) (Wed Nov 4 16:28:39 2026 -0800) on "windows_x64"
pid=9536, thread=15596, isolate_group=main(0000024B38E80E40), isolate=(nil)(0000000000000000)
os=windows, arch=x64, comp=no, sim=no
isolate_instructions=24b39448000, vm_instructions=0
fp=daf14fd2d0, sp=daf14fd290, pc=7ff6750c35e8

  pc 0x00007ff6750c35e8 fp 0x000000daf14fd2d0 Unknown symbol

-- End of DumpStackTrace
  pc 0x0000000000000000 fp 0x000000daf14fe0b8 sp 0x0000000000000000 [Stub] Exit frame
  pc 0x0000024b39b6aab4 fp 0x000000daf14fe0e0 sp 0x000000daf14fe0c8 [Stub] AllocateObjectSlow+0x38

  pc 0x0000024b394b9b56 fp 0x000000daf14fe128 sp 0x000000daf14fe0f0 [Optimized] FragmentFactoryImpl.beginFactoryMethod+0x116
  pc 0x0000024b394ce0bd fp 0x000000daf14fe190 sp 0x000000daf14fe138 [Optimized] OutlineBuilder.beginMethod+0x241
  pc 0x0000023a9ff55a20 fp 0x000000be490ff3a0 sp 0x000000be490ff370 [Unoptimized] StdoutLogger.printError+0x8ea
  pc 0x0000023a9ff55b43 fp 0x000000be490ff3f8 sp 0x000000be490ff3c8 [Unoptimized] _RawReceivePort@1026248._handleMessage@1026248+0x1c3
  pc 0x0000023a9ff5c5d0 fp 0x000000be490ff520 sp 0x000000be490ff408 [Stub] Entry frame
''';
    // The second time a Dart worker thread could not start (the reason is
    // Windows' text in GBK, shown as UTF-8), and Gradle said its task failed.
    const threadOutOfMemory = '''
Flutter assets will be downloaded from file:///C:/Users/cee/.flutter_patcher/mirrors/3.50.1/2d434e13-cd14-4e60-9a62-34f2f6fdb318/. Make sure you trust this source!
../../runtime/vm/os_thread.cc: 345: error: Could not start thread DartWorker: 22 (锟借备锟斤拷识锟斤拷锟斤拷锟斤拷睢�
)

version=3.14.0 (stable) (Wed Nov 4 16:28:39 2026 -0800) on "windows_x64"
pid=6412, thread=8760, isolate_group=main(0000029ABB8FFE30), isolate=(nil)(0000000000000000)
os=windows, arch=x64, comp=no, sim=no
isolate_instructions=29aba9b8000, vm_instructions=0
fp=aff4afdb30, sp=aff4afdaf0, pc=7ff6750c35e8

  pc 0x00007ff6750c35e8 fp 0x000000aff4afdb30 Dart_IsolateRunnableLatencyMetric+0x3c578

-- End of DumpStackTrace
  pc 0x0000000000000000 fp 0x000000aff4afec40 sp 0x0000000000000000 [Stub] Exit frame
  pc 0x0000029abb0daab4 fp 0x000000aff4afec68 sp 0x000000aff4afec50 [Stub] AllocateObjectSlow+0x38

  pc 0x0000029abaf76147 fp 0x000000aff4afec88 sp 0x000000aff4afec78 [Optimized] AbstractScanner.appendKeywordToken+0xe3
  pc 0x0000029abb0d49a0 fp 0x000000aff4aff428 sp 0x000000aff4aff410 [Optimized] _RawReceivePort@1026248._handleMessage@1026248+0xc8
  pc 0x0000029abb0da0ab fp 0x000000aff4aff550 sp 0x000000aff4aff438 [Stub] Entry frame

Target kernel_snapshot_program failed: Exception


FAILURE: Build failed with an exception.

* What went wrong:
Execution failed for task ':app:compileFlutterBuildRelease' (registered by plugin 'com.android.internal.application').
> Process 'command 'C:\\Users\\cee\\.flutter_patcher\\flutter\\3.50.1\\bin\\flutter.bat'' finished with non-zero exit value 1

* Try:
> Run with --stacktrace option to get the stack trace.
> Run with --info or --debug option to get more log output.
> Run with --scan to get full insights from a Build Scan (powered by Develocity).
> Get more help at https://help.gradle.org.

BUILD FAILED in 22s
''';
    test('a build that ran out of memory says so first, with what to do, '
        'and keeps its step\'s code', () {
      final crashed = stepFailure(
        'BUILD_STEP_FAILED',
        'apk',
        CommandResult(-1073740791, vmOutOfMemory, ''),
        '/work',
        compile: 'PATCH_COMPILE_FAILED',
        asset: 'PATCH_ASSET_INVALID',
        log: '/work/0-apk.log',
      );
      expect(crashed.code, 'BUILD_STEP_FAILED');
      expect(
        crashed.message,
        startsWith(
          'apk failed (exit -1073740791): the build ran out of memory '
          '(../../runtime/platform/allocation.cc: 22: error: Out of memory.)',
        ),
      );
      final thread = stepFailure(
        'BUILD_STEP_FAILED',
        'apk',
        CommandResult(1, threadOutOfMemory, ''),
        '/work',
        compile: 'PATCH_COMPILE_FAILED',
        log: '/work/0-apk.log',
      );
      expect(thread.code, 'BUILD_STEP_FAILED');
      expect(
        thread.message,
        startsWith(
          'apk failed (exit 1): the build ran out of memory '
          '(../../runtime/vm/os_thread.cc: 345: error: Could not start '
          'thread DartWorker: 22',
        ),
      );
      for (final failure in [crashed, thread]) {
        expect(
          failure.message,
          allOf([
            contains('Close other programs'),
            contains('more memory'),
            contains('org.gradle.jvmargs'),
            contains('android/gradle.properties'),
            contains('-Xmx8G'),
            isNot(contains('pc 0x')),
            isNot(contains('[Unoptimized]')),
            isNot(contains('compileFlutterBuildRelease')),
            endsWith('; log: /work/0-apk.log; evidence: /work'),
          ]),
        );
      }
      // A tool's failure says it the same way.
      final tool = toolFailure(
        'flutter',
        CommandResult(-1073740791, '', vmOutOfMemory),
        compile: 'PATCH_COMPILE_FAILED',
        evidence: '/work',
        log: '/work/bundle.log',
      );
      expect(tool.code, 'TOOL_FAILED');
      expect(
        tool.message,
        allOf(
          startsWith(
            'flutter exited -1073740791: the tool ran out of memory '
            '(../../runtime/platform/allocation.cc: 22: error: Out of '
            'memory.)',
          ),
          contains('-Xmx'),
          isNot(contains('pc 0x')),
          endsWith('; log: /work/bundle.log; evidence: /work'),
        ),
      );
    });
    test('a JVM out of its heap is told to raise -Xmx; other signs of '
        'exhausted memory are recognised', () {
      final heap = stepFailure(
        'BUILD_STEP_FAILED',
        'apk',
        CommandResult(1, '''
> Task :app:mergeReleaseResources FAILED

FAILURE: Build failed with an exception.

* What went wrong:
Execution failed for task ':app:mergeReleaseResources'.
> A failure occurred while executing com.android.build.gradle.internal.res.ResourceCompilerRunnable
   > java.lang.OutOfMemoryError: Java heap space

* Try:
> Run with --stacktrace option to get the stack trace.

BUILD FAILED in 1m 2s
''', 'Gradle task assembleRelease failed with exit code 1'),
        '/work',
        log: '/work/0-apk.log',
      );
      expect(heap.code, 'BUILD_STEP_FAILED');
      expect(
        heap.message,
        allOf(
          startsWith(
            'apk failed (exit 1): the build ran out of memory '
            '(java.lang.OutOfMemoryError: Java heap space)',
          ),
          contains('raise -Xmx'),
          contains('org.gradle.jvmargs'),
          endsWith('; log: /work/0-apk.log; evidence: /work'),
        ),
      );
      for (final (exit, line) in [
        (255, 'Exhausted heap space, trying to allocate 1048592 bytes.'),
        (1, 'Unhandled exception:\nOut of Memory'),
        (1, 'java.lang.OutOfMemoryError: Metaspace'),
        (
          1,
          'java.lang.OutOfMemoryError: unable to create native thread: '
              'possibly out of memory or process/resource limits reached',
        ),
        (
          1,
          'Expiring Daemon because JVM heap space is exhausted\n'
              'GC overhead limit exceeded',
        ),
        (1, 'error=12, Cannot allocate memory'),
        (
          1,
          'There is insufficient memory for the Java Runtime Environment '
              'to continue.',
        ),
        (1, 'The paging file is too small for this operation to complete.'),
      ]) {
        final failure = stepFailure(
          'BUILD_STEP_FAILED',
          'apk',
          CommandResult(
            exit,
            'Running Gradle task...\n$line\nBUILD FAILED',
            '',
          ),
          '/work',
        );
        expect(
          failure.message,
          startsWith('apk failed (exit $exit): the build ran out of memory ('),
          reason: line,
        );
      }
      // A Gradle daemon that vanished, or a step killed outright (SIGKILL,
      // what Linux's OOM killer sends), most likely ran out.
      for (final (exit, output) in [
        (
          1,
          'FAILURE: Build failed with an exception.\n\n* What went wrong:\n'
              'Gradle build daemon disappeared unexpectedly (it may have been '
              'killed or may have crashed)\n',
        ),
        (137, 'Running Gradle task...\nKilled\n'),
        (-9, 'Running Gradle task...'),
        (
          1,
          "> Process 'command '/work/flutter/bin/flutter'' finished with "
              'non-zero exit value 137',
        ),
      ]) {
        final failure = stepFailure(
          'BUILD_STEP_FAILED',
          'apk',
          CommandResult(exit, output, ''),
          '/work',
        );
        expect(failure.code, 'BUILD_STEP_FAILED');
        expect(
          failure.message,
          allOf(
            startsWith(
              'apk failed (exit $exit): the build was most likely killed for '
              'running out of memory (',
            ),
            contains('-Xmx'),
          ),
          reason: output,
        );
      }
    });
    test('a failure without a sign of exhausted memory is told as before', () {
      for (final (exit, output) in [
        // "Killed" by itself, as a process some user stopped printed it.
        (1, 'Killed\nBUILD FAILED in 3s'),
        (1, gradleMissingAsset),
        (
          1,
          '* What went wrong:\nExecution failed for task '
              "':app:compileReleaseKotlin'.\n> Compilation error\n",
        ),
      ]) {
        expect(
          stepFailure(
            'BUILD_STEP_FAILED',
            'apk',
            CommandResult(exit, output, ''),
            '/work',
          ).message,
          isNot(contains('memory')),
        );
      }
      // A Dart error is the patch's compile failure even when the source it
      // quotes speaks of memory.
      final dart = stepFailure(
        'BUILD_STEP_FAILED',
        'apk',
        CommandResult(
          1,
          "lib/main.dart:3:30: Error: Expected ';' after this.\n"
              "  final s = 'out of memory'\n"
              '                             ^\n',
          '',
        ),
        '/work',
        compile: 'PATCH_COMPILE_FAILED',
      );
      expect(dart.code, 'PATCH_COMPILE_FAILED');
      expect(dart.message, isNot(contains('ran out of memory')));
    });
    test('a tool that crashed with only native Dart VM frames is told to '
        'have crashed, its output in the log', () {
      const frames =
          '  pc 0x0000023a9ff55b43 fp 0x000000be490ff3f8 sp 0x000000be490ff3c8 '
          '[Unoptimized] _RawReceivePort@1026248._handleMessage@1026248+0x1c3\n'
          '  pc 0x0000023a9ff5c5d0 fp 0x000000be490ff520 sp 0x000000be490ff408 '
          '[Stub] Entry frame\n';
      final step = stepFailure(
        'BUILD_STEP_FAILED',
        'apk',
        CommandResult(
          -1073740791,
          "Running Gradle task 'assembleRelease'...\n"
              '$frames',
          '',
        ),
        '/work',
        log: '/work/0-apk.log',
      );
      expect(step.code, 'BUILD_STEP_FAILED');
      expect(
        step.message,
        'apk failed (exit -1073740791): the tool crashed and printed only a '
        'stack trace, see the log; log: /work/0-apk.log; evidence: /work',
      );
      final tool = toolFailure(
        'flutter',
        CommandResult(-1073740791, '', frames),
        evidence: '/work',
        log: '/work/bundle.log',
      );
      expect(tool.code, 'TOOL_FAILED');
      expect(
        tool.message,
        'flutter exited -1073740791: the tool crashed and printed only a '
        'stack trace, see the log; log: /work/bundle.log; evidence: /work',
      );
      // A Dart VM error before the frames is the reason.
      final vm = stepFailure(
        'BUILD_STEP_FAILED',
        'apk',
        CommandResult(
          -1073740791,
          '../../runtime/vm/object.cc: 2871: error: unreachable code\n'
              'version=3.14.0 (stable) on "windows_x64"\n'
              '-- End of DumpStackTrace\n$frames',
          '',
        ),
        '/work',
      );
      expect(
        vm.message,
        'apk failed (exit -1073740791): the Dart VM crashed: '
        '../../runtime/vm/object.cc: 2871: error: unreachable code; '
        'evidence: /work',
      );
    });
    test('the step a long command is at is told to a terminal only', () {
      final terminal = StringBuffer(), piped = StringBuffer();
      progress('apk', sink: terminal, terminal: true);
      // The same step again says nothing new.
      progress('apk', sink: terminal, terminal: true);
      progress('verify-apk', sink: terminal, terminal: true);
      expect(
        terminal.toString(),
        'flutter_patcher: apk...\nflutter_patcher: verify-apk...\n',
      );
      // A script reads warnings and the failure's JSON on stderr.
      progress('archive', sink: piped, terminal: false);
      expect(piped.toString(), isEmpty);
    });
    test('a lockfile pub refuses names the package host', () {
      final failure = stepFailure(
        'BUILD_STEP_FAILED',
        'pub-get',
        CommandResult(
          65,
          '* path 1.9.1 (was 1.9.1)\nUnable to satisfy `pubspec.yaml` using '
              '`pubspec.lock`.',
          '',
        ),
        '/work',
      );
      expect(failure.code, 'PUB_LOCKFILE_MISMATCH');
      expect(failure.message, contains('flutter pub get'));
    });
    test('a step that ran out of space is a full disk', () {
      final failure = stepFailure(
        'BUILD_STEP_FAILED',
        'analysis',
        CommandResult(
          255,
          '',
          "Unhandled exception:\nFileSystemException: writeFrom failed, "
              "path = 'C:\\w\\analysis.dill' (OS Error: x, errno = $full)",
        ),
        '/work',
      );
      expect(failure.code, 'DISK_FULL');
      expect(
        failure.message,
        allOf(contains(r'C:\w\analysis.dill'), contains('/work')),
      );
    });
  });

  test(
    'every SO run copies and builds in one directory of the cache',
    () async {
      // libapp.so carries the directory it was built in: a patch's rebuild
      // equals its host's only when both happen in the same one.
      final cache = await Directory.systemTemp.createTemp('so-work-');
      addTearDown(() => cache.delete(recursive: true));
      final first = await RunWork.soProject(cache.path);
      expect(first, p.join(cache.path, 'so', 'work'));
      await File(p.join(first, 'project', 'left.txt')).create(recursive: true);
      final second = await RunWork.soProject(cache.path);
      expect(second, first);
      expect(await Directory(second).list().toList(), isEmpty);
    },
  );
}
