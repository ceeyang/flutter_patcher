import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:flutter_patcher/src/cli/core.dart';
import 'package:flutter_patcher/src/cli/sdk/abis.dart';
import 'package:flutter_patcher/src/cli/sdk/artifacts.dart';
import 'package:flutter_patcher/src/cli/sdk/environment.dart';
import 'package:flutter_patcher/src/cli/sdk/host.dart';

class GitIdentity extends Commands {
  GitIdentity(super.cache);
  @override
  Future<String> run(
    String executable,
    List<String> args, {
    String? cwd,
    List<int>? inputBytes,
    String code = 'TOOL_FAILED',
    Duration timeout = const Duration(minutes: 15),
    Map<String, String>? extraEnvironment,
  }) async => 'framework';
}

/// The frontend compiles; gen_snapshot writes [elf] where `--elf=` says.
class FakeSnapshot extends Commands {
  final List<int> elf;
  final calls = <(String, List<String>)>[];
  FakeSnapshot(super.cache, this.elf);
  @override
  Future<String> run(
    String executable,
    List<String> args, {
    String? cwd,
    List<int>? inputBytes,
    String code = 'TOOL_FAILED',
    Duration timeout = const Duration(minutes: 15),
    Map<String, String>? extraEnvironment,
  }) async {
    calls.add((executable, args));
    for (final arg in args) {
      if (arg.startsWith('--elf=')) {
        await File(arg.substring('--elf='.length)).writeAsBytes(elf);
      }
    }
    return '';
  }
}

void main() {
  late Directory root;
  Future<void> write(String name, String content) async {
    final file = File(p.join(root.path, name));
    await file.parent.create(recursive: true);
    await file.writeAsString(content);
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('sdk-readiness-');
    for (final item in {
      'bin/internal/engine.version': 'engine',
      'bin/cache/engine.stamp': 'engine',
      'bin/cache/engine-dart-sdk.stamp': 'engine',
      'bin/cache/flutter_tools.stamp': 'framework:',
      'bin/cache/engine.realm': '',
      'packages/flutter_tools/pubspec.yaml': 'name: flutter_tools',
      'packages/flutter_tools/pubspec.lock': '',
    }.entries) {
      await write(item.key, item.value);
    }
  });
  tearDown(() => root.delete(recursive: true));
  test('initialized SDK passes read-only preflight', () async {
    await checkSdkReady(root.path, GitIdentity(root.path));
  });
  test(
    'the stock Windows launcher stamp ":" is accepted only with its bug',
    () async {
      await write('bin/cache/flutter_tools.stamp', '":"');
      await expectLater(
        checkSdkReady(root.path, GitIdentity(root.path)),
        throwsA(isA<Failure>().having((e) => e.code, 'code', 'SDK_NOT_READY')),
      );
      await write(
        'bin/internal/shared.bat',
        "FOR /f %%r IN ('PUSHD %FLUTTER_ROOT% ^& \$git rev-parse HEAD') DO (",
      );
      await checkSdkReady(root.path, GitIdentity(root.path));
      await write('bin/cache/flutter_tools.stamp', '"other:"');
      await expectLater(
        checkSdkReady(root.path, GitIdentity(root.path)),
        throwsA(isA<Failure>().having((e) => e.code, 'code', 'SDK_NOT_READY')),
      );
    },
  );
  for (final path in [
    'bin/cache/engine.stamp',
    'bin/cache/flutter_tools.stamp',
    'bin/cache/engine-dart-sdk.stamp',
  ]) {
    test('stale $path is refused before Flutter starts', () async {
      await write(path, 'stale');
      await expectLater(
        checkSdkReady(root.path, GitIdentity(root.path)),
        throwsA(isA<Failure>().having((e) => e.code, 'code', 'SDK_NOT_READY')),
      );
    });
  }
  group('the engine pair smoke', () {
    final arm64Elf = List<int>.filled(32, 0)
      ..setRange(0, 6, [127, 69, 76, 70, 2, 1])
      ..[18] = 183;
    final v7aElf = List<int>.filled(32, 0)
      ..setRange(0, 6, [127, 69, 76, 70, 1, 1])
      ..[18] = 40;
    final sdk = SdkIdentity(
      '/selected',
      '3.47.2',
      'a' * 40,
      '3.13.2',
      'b' * 40,
      host: HostIdentity.linuxX64,
    );
    Future<FakeSnapshot> smoke(List<int> elf, {AndroidAbi? abi}) async {
      final commands = FakeSnapshot(root.path, elf);
      final builder = EnvironmentBuilder(p.join(root.path, 'cache'), commands);
      await (abi == null
          ? builder.pairSmoke(sdk, '/managed')
          : builder.pairSmoke(sdk, '/managed', abi: abi));
      return commands;
    }

    String snapshotOf(FakeSnapshot commands) => commands.calls
        .singleWhere((c) => c.$2.any((a) => a.startsWith('--elf=')))
        .$1;

    test('arm64 runs the arm64 gen_snapshot as before', () async {
      final commands = await smoke(arm64Elf);
      expect(
        snapshotOf(commands),
        p.join('/managed', sdk.host.genSnapshotInstall),
      );
      expect(
        commands.calls.expand((c) => c.$2),
        isNot(contains('--no-use-integer-division')),
      );
      await expectLater(
        smoke(v7aElf),
        throwsA(
          isA<Failure>()
              .having((e) => e.code, 'code', 'ENGINE_ARTIFACT_MISMATCH')
              .having(
                (e) => e.message,
                'message',
                'gen_snapshot did not produce arm64 AOT ELF.',
              ),
        ),
      );
    });

    test(
      'armeabi-v7a runs its own gen_snapshot and wants 32-bit ARM ELF',
      () async {
        final commands = await smoke(v7aElf, abi: AndroidAbi.armeabiV7a);
        expect(
          snapshotOf(commands),
          p.join(
            '/managed',
            sdk.host.genSnapshotInstallFor(AndroidAbi.armeabiV7a),
          ),
        );
        // As flutter_tools compiles for android-arm.
        expect(
          commands.calls.expand((c) => c.$2),
          contains('--no-use-integer-division'),
        );
        await expectLater(
          smoke(arm64Elf, abi: AndroidAbi.armeabiV7a),
          throwsA(
            isA<Failure>()
                .having((e) => e.code, 'code', 'ENGINE_ARTIFACT_MISMATCH')
                .having((e) => e.message, 'message', contains('armeabi-v7a')),
          ),
        );
      },
    );
  });
}
