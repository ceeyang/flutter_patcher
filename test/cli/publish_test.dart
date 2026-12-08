// Some cases run the CLI in subprocesses, each compiling it first.
@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:flutter_patcher/src/cli/core.dart';
import 'package:flutter_patcher/src/cli/crypto/ed25519.dart';
import 'package:flutter_patcher/src/cli/keys/bundle.dart';
import 'package:flutter_patcher/src/cli/patch/package.dart';
import 'package:flutter_patcher/src/cli/publish/command.dart';
import 'package:flutter_patcher/src/cli/publish/store.dart';
import 'package:flutter_patcher/src/cli/publish/seal.dart';
import 'package:flutter_patcher/src/patch_file.dart';

import 'host_tools.dart';

Matcher fails(String code) =>
    throwsA(isA<Failure>().having((f) => f.code, 'code', code));

/// `publish` and the patch files it writes.
void main() {
  late Directory root;
  late String project, store;
  final fingerprint = 'ab' * 32;
  final scope = {
    'application_id': 'com.example.app',
    'channel': 'production',
    'flavor': 'default',
    'version_code': '7',
    'abi': 'arm64-v8a',
    'fingerprint': fingerprint,
    'strategy': 'bytecode',
  };
  const name = '7-arm64-v8a.fptc';
  var outputs = 0;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('publish-');
    project = p.join(root.path, 'app');
    store = p.join(root.path, 'store');
    await Directory(project).create();
    await File(p.join(project, 'flutter_patcher.yaml'))
        .writeAsString("store: '${Uri.directory(store)}'\n");
  });
  tearDown(() => root.delete(recursive: true));

  /// A finished patch output of the host [scope] trusting [patchKey].
  Future<String> output({String patchKey = '-', String code = 'one'}) async {
    final dir = p.join(
      project,
      '.dart_tool/flutter_patcher/patches',
      '${1000 + outputs++}',
    );
    final work = await Directory(p.join(root.path, 'work-$outputs')).create();
    final module = File(p.join(work.path, 'module.bc'))
      ..writeAsStringSync(code);
    final draft = await packPatch(
      kind: 'bytecode',
      code: module.path,
      metadata: {'fingerprint': fingerprint, 'module_id': 9, 'tier': 'lean'},
    );
    await Directory(dir).create(recursive: true);
    await draft.write(dir);
    await writeObject(p.join(dir, 'patch.json'), {
      'status': 'patch_created',
      'scope': scope,
      'patch_key': patchKey,
    });
    return dir;
  }

  Future<Map<String, dynamic>> publish(List<String> args) =>
      publication(publishOptions().parse(['--project', project, ...args]));

  Uint8List stored() => File(p.join(store, name)).readAsBytesSync();

  test('publication names accept the armeabi-v7a ABI', () {
    publicationName('7-armeabi-v7a.fptc');
    publicationName('7-production-default-armeabi-v7a.fptc');
    expect(() => publicationName('7-x86.fptc'), throwsA(isA<Failure>()));
  });
  test('writes the patch file of an unsigned host, numbered now', () async {
    final dir = await output();
    final before = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final result = await publish(['--patch', dir, '--yes']);
    expect(result['status'], 'published');
    expect(result['action'], 'publish');
    expect(result['file'], name);
    expect(result['signed'], isFalse);
    final bytes = stored();
    final header = PatchHeader.parse(bytes);
    expect(header.seq, result['seq']);
    expect(header.seq, greaterThanOrEqualTo(before));
    expect(header.fingerprint, fingerprint);
    expect(header.withdrawal, isFalse);
    expect(bytes.sublist(82, 146), List.filled(64, 0));
    expect(header.payloadSha256, sha256.convert(bytes.sublist(146)).toString());
  });

  test('previews without --yes when no one can answer', () async {
    final result = await publish(['--patch', await output(), '--seq', '5']);
    expect(result['status'], 'preview');
    expect(result['seq'], 5);
    expect(File(p.join(store, name)).existsSync(), isFalse);
  });

  test('defaults to the latest patch output', () async {
    await output(code: 'old');
    final latest = await output(code: 'new');
    await publish(['--yes', '--seq', '5']);
    expect(stored().sublist(146), (await sealPatchOf(latest, 5)).sublist(146));
  });

  test('the same draft again is already published', () async {
    final dir = await output();
    await publish(['--patch', dir, '--yes', '--seq', '5']);
    final result = await publish(['--patch', dir, '--yes', '--seq', '9']);
    expect(result['status'], 'already_published');
    expect(result['seq'], 5);
    expect(PatchHeader.parse(stored()).seq, 5);
  });

  test('replaces the file only with a newer one', () async {
    await publish(['--patch', await output(code: 'a'), '--yes', '--seq', '5']);
    final newer = await output(code: 'b');
    await expectLater(
      publish(['--patch', newer, '--yes', '--seq', '5']),
      fails('PUBLISH_SEQUENCE_CONFLICT'),
    );
    await expectLater(
      publish(['--patch', newer, '--yes', '--seq', '4']),
      fails('PUBLISH_SEQUENCE_CONFLICT'),
    );
    expect(
      (await publish(['--patch', newer, '--yes', '--seq', '6']))['seq'],
      6,
    );
    expect(PatchHeader.parse(stored()).seq, 6);
  });

  test(
    'files published within one second are numbered one after another',
    () async {
      final seqs = <int>[];
      for (final code in ['a', 'b', 'a2', 'b2']) {
        final result = await publish([
          '--patch',
          await output(code: code),
          '--yes',
        ]);
        expect(result['status'], 'published');
        seqs.add(result['seq'] as int);
        expect(PatchHeader.parse(stored()).seq, seqs.last);
      }
      // Only ever up: it is what a device refuses older files by.
      for (var i = 1; i < seqs.length; i++) {
        expect(seqs[i], greaterThan(seqs[i - 1]));
      }
    },
  );

  test('a store a little ahead of the clock is followed; one far ahead is a '
      'clock to check', () async {
    int now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;
    // As after a burst of publications, or from a computer whose clock is
    // some seconds fast.
    final near = now() + sequenceSlack - 20;
    await publish([
      '--patch',
      await output(code: 'a'),
      '--yes',
      '--seq',
      '$near',
    ]);
    final next = await publish(['--patch', await output(code: 'b'), '--yes']);
    expect(next['status'], 'published');
    expect(next['seq'], near + 1);
    // The preview names the number the file would get.
    expect(
      (await publish(['--patch', await output(code: 'c')]))['seq'],
      near + 2,
    );
    // Hours ahead is no burst: this clock, or the one that published, is
    // wrong, and following it would number files from the future for good.
    final far = now() + 3 * 3600;
    await publish([
      '--patch',
      await output(code: 'd'),
      '--yes',
      '--seq',
      '$far',
    ]);
    await expectLater(
      publish(['--patch', await output(code: 'e'), '--yes']),
      throwsA(
        isA<Failure>()
            .having((f) => f.code, 'code', 'PUBLISH_SEQUENCE_CONFLICT')
            .having(
              (f) => f.message,
              'message',
              allOf(contains('clock'), contains('--seq ${far + 1}')),
            ),
      ),
    );
    expect(PatchHeader.parse(stored()).seq, far);
    // A sequence that was asked for is never moved.
    await expectLater(
      publish(['--patch', await output(code: 'f'), '--yes', '--seq', '$far']),
      fails('PUBLISH_SEQUENCE_CONFLICT'),
    );
  });

  test('refuses a sequence outside 1 to 4294967295', () async {
    for (final seq in ['0', '4294967296', 'x']) {
      await expectLater(
        publish(['--patch', await output(), '--yes', '--seq', seq]),
        fails('PUBLISH_SEQUENCE_CONFLICT'),
      );
    }
  });

  test('withdraws, then rolls back by publishing an old draft again', () async {
    final a = await output(code: 'a');
    await publish(['--patch', a, '--yes', '--seq', '10']);
    final b = await output(code: 'b');
    await publish(['--patch', b, '--yes', '--seq', '20']);
    final withdrawn = await publish([
      '--patch',
      b,
      '--withdraw',
      '--yes',
      '--seq',
      '30',
    ]);
    expect(withdrawn['action'], 'withdraw');
    final header = PatchHeader.parse(stored());
    expect([header.withdrawal, header.seq, stored().length], [true, 30, 146]);
    expect(
      (await publish([
        '--patch',
        b,
        '--withdraw',
        '--yes',
        '--seq',
        '31',
      ]))['status'],
      'already_published',
    );
    // Rolling back to A: its draft again, under a new sequence.
    final back = await publish(['--patch', a, '--yes', '--seq', '40']);
    expect(back['status'], 'published');
    expect(PatchHeader.parse(stored()).seq, 40);
    expect(stored().sublist(146), (await sealPatchOf(a, 40)).sublist(146));
  });

  test('a withdrawal output publishes a withdrawal of its host', () async {
    await publish(['--patch', await output(), '--yes', '--seq', '10']);
    final withdrawal = p.join(
      project,
      '.dart_tool/flutter_patcher/patches',
      '${1000 + outputs++}',
    );
    await writeObject(p.join(withdrawal, 'patch.json'), {
      'status': 'withdrawal_created',
      'scope': scope,
      'patch_key': '-',
    });
    final result = await publish(['--yes', '--seq', '20']);
    expect([result['status'], result['action']], ['published', 'withdraw']);
    final header = PatchHeader.parse(stored());
    expect([header.withdrawal, header.seq], [true, 20]);
  });

  group('a signed host', () {
    late KeyBundle bundle;
    late String keyFile;
    setUp(() {
      bundle = KeyBundle.generate();
      keyFile = p.join(root.path, 'key.json');
      File(keyFile).writeAsStringSync(bundle.encode());
    });

    test('gets files signed by its patch key', () async {
      final dir = await output(patchKey: bundle.publicKey);
      final result = await publish([
        '--patch',
        dir,
        '--yes',
        '--key-file',
        keyFile,
      ]);
      expect(result['signed'], isTrue);
      final bytes = stored();
      expect(
        ed25519Verify(base64Decode(bundle.publicKey), bytes.sublist(82, 146), [
          ...bytes.sublist(0, 82),
          ...bytes.sublist(146),
        ]),
        isTrue,
      );
    });

    test('needs its key', () async {
      final dir = await output(patchKey: bundle.publicKey);
      final other = p.join(root.path, 'other.json');
      File(other).writeAsStringSync(KeyBundle.generate().encode());
      await expectLater(
        publish(['--patch', dir, '--yes', '--key-file', other]),
        fails('KEYS_MISMATCH'),
      );
      expect(File(p.join(store, name)).existsSync(), isFalse);
    });
  });

  group('an output of several hosts', () {
    /// A finished output of `patch` for both ABIs of a package; each host
    /// trusts its key of [keys], unsigned by default.
    Future<String> fatOutput({Map<String, String> keys = const {}}) async {
      final dir = p.join(
        project,
        '.dart_tool/flutter_patcher/patches',
        '${1000 + outputs++}',
      );
      for (final abi in ['arm64-v8a', 'armeabi-v7a']) {
        final work = await Directory(p.join(root.path, 'work-$outputs-$abi'))
            .create();
        final module = File(p.join(work.path, 'module.bc'))
          ..writeAsStringSync('code $abi');
        final draft = await packPatch(
          kind: 'bytecode',
          code: module.path,
          metadata: {
            'fingerprint': fingerprint,
            'module_id': 9,
            'tier': 'lean',
          },
        );
        await Directory(p.join(dir, abi)).create(recursive: true);
        await draft.write(p.join(dir, abi));
        await writeObject(p.join(dir, abi, 'patch.json'), {
          'status': 'patch_created',
          'scope': {...scope, 'abi': abi},
          'patch_key': keys[abi] ?? '-',
        });
      }
      return dir;
    }

    test('publishes each ABI\'s file, in canonical order', () async {
      final dir = await fatOutput();
      final result = await publish(['--patch', dir, '--yes', '--seq', '5']);
      expect(result['status'], 'published');
      final each = result['publications'] as Map;
      expect(each.keys, ['arm64-v8a', 'armeabi-v7a']);
      for (final abi in ['arm64-v8a', 'armeabi-v7a']) {
        final file = '7-$abi.fptc';
        expect((each[abi] as Map)['file'], file);
        expect((each[abi] as Map)['status'], 'published');
        final bytes = File(p.join(store, file)).readAsBytesSync();
        expect(PatchHeader.parse(bytes).seq, 5);
        expect(
          bytes.sublist(146),
          (await sealPatchOf(p.join(dir, abi), 5)).sublist(146),
        );
      }
      // The latest output is that one too.
      final again = await publish(['--yes', '--seq', '6']);
      expect(again['status'], 'already_published');
      final withdrawn = await publish(['--withdraw', '--yes', '--seq', '7']);
      expect(withdrawn['status'], 'published');
      for (final abi in ['arm64-v8a', 'armeabi-v7a']) {
        final header = PatchHeader.parse(
          File(p.join(store, '7-$abi.fptc')).readAsBytesSync(),
        );
        expect([header.withdrawal, header.seq], [true, 7]);
      }
    });

    test('a store conflict of one host writes no other host\'s file', () async {
      final dir = await fatOutput();
      final v7a = File(p.join(store, '7-armeabi-v7a.fptc'));
      final module = File(p.join(root.path, 'older.bc'))
        ..writeAsStringSync('older');
      final older = await packPatch(
        kind: 'bytecode',
        code: module.path,
        metadata: {'fingerprint': fingerprint, 'module_id': 9, 'tier': 'lean'},
      );
      v7a
        ..createSync(recursive: true)
        ..writeAsBytesSync(await sealPatch(older, seq: 10));
      await expectLater(
        publish(['--patch', dir, '--yes', '--seq', '5']),
        throwsA(
          isA<Failure>()
              .having((f) => f.code, 'code', 'PUBLISH_SEQUENCE_CONFLICT')
              .having((f) => f.message, 'message', startsWith('armeabi-v7a: ')),
        ),
      );
      expect(File(p.join(store, '7-arm64-v8a.fptc')).existsSync(), isFalse);
      expect(PatchHeader.parse(v7a.readAsBytesSync()).seq, 10);
    });

    test('numbers every ABI\'s file the same, after the newest of them in '
        'the store', () async {
      int now() => DateTime.now().millisecondsSinceEpoch ~/ 1000;
      Future<void> put(String abi, int seq) async {
        final module = File(p.join(root.path, 'stored-$abi-$seq.bc'))
          ..writeAsStringSync('stored $seq');
        final draft = await packPatch(
          kind: 'bytecode',
          code: module.path,
          metadata: {
            'fingerprint': fingerprint,
            'module_id': 9,
            'tier': 'lean',
          },
        );
        File(p.join(store, '7-$abi.fptc'))
          ..createSync(recursive: true)
          ..writeAsBytesSync(await sealPatch(draft, seq: seq));
      }

      List<int> seqs() => [
        for (final abi in ['arm64-v8a', 'armeabi-v7a'])
          PatchHeader.parse(
            File(p.join(store, '7-$abi.fptc')).readAsBytesSync(),
          ).seq,
      ];
      // One ABI's file numbered a little ahead: both follow it.
      final near = now() + sequenceSlack - 20;
      await put('armeabi-v7a', near);
      final result = await publish(['--patch', await fatOutput(), '--yes']);
      expect(result['status'], 'published');
      for (final each in (result['publications'] as Map).values) {
        expect((each as Map)['seq'], near + 1);
      }
      expect(seqs(), [near + 1, near + 1]);
      // One far ahead is a clock to check, and nothing is written.
      final far = now() + 3 * 3600;
      await put('arm64-v8a', far);
      await expectLater(
        publish(['--patch', await fatOutput(), '--yes']),
        throwsA(
          isA<Failure>()
              .having((f) => f.code, 'code', 'PUBLISH_SEQUENCE_CONFLICT')
              .having((f) => f.message, 'message', startsWith('arm64-v8a: ')),
        ),
      );
      expect(seqs(), [far, near + 1]);
    });

    test('asks once for every file, and writes none on no', () async {
      final dir = await fatOutput();
      final questions = <String>[];
      Future<Map<String, dynamic>> ask(bool answer) => publication(
        publishOptions().parse([
          '--project',
          project,
          '--patch',
          dir,
          '--seq',
          '5',
        ]),
        confirm: (args, question) async {
          questions.add(question);
          return answer;
        },
      );
      final previewed = await ask(false);
      expect(questions, hasLength(1));
      expect(questions.single, contains('7-arm64-v8a.fptc'));
      expect(questions.single, contains('7-armeabi-v7a.fptc'));
      expect(previewed['status'], 'preview');
      expect(
        Directory(store).existsSync() && Directory(store).listSync().isNotEmpty,
        isFalse,
      );
      questions.clear();
      final published = await ask(true);
      expect(questions, hasLength(1));
      expect(published['status'], 'published');
      expect(File(p.join(store, '7-arm64-v8a.fptc')).existsSync(), isTrue);
      expect(File(p.join(store, '7-armeabi-v7a.fptc')).existsSync(), isTrue);
    });

    test('a host alone is asked as always', () async {
      final questions = <String>[];
      await publication(
        publishOptions().parse([
          '--project',
          project,
          '--patch',
          await output(),
          '--seq',
          '5',
        ]),
        confirm: (args, question) async {
          questions.add(question);
          return false;
        },
      );
      expect(questions, ['Publish $name as 5 to ${Uri.directory(store)}?']);
    });

    test('one host without its key here fails as a host alone does, and '
        'publishes nothing', () async {
      final bundle = KeyBundle.generate();
      final dir = await fatOutput(keys: {'armeabi-v7a': bundle.publicKey});
      // Alone, that host fails with this code.
      final alone = await output(patchKey: bundle.publicKey);
      Object? single;
      try {
        await publish(['--patch', alone, '--yes']);
      } on Failure catch (e) {
        single = e.code;
      }
      expect(single, isNotNull);
      await expectLater(
        publish(['--patch', dir, '--yes']),
        throwsA(
          isA<Failure>()
              .having((f) => f.code, 'code', single)
              .having((f) => f.message, 'message', contains('armeabi-v7a')),
        ),
      );
      expect(File(p.join(store, '7-arm64-v8a.fptc')).existsSync(), isFalse);
      expect(File(p.join(store, '7-armeabi-v7a.fptc')).existsSync(), isFalse);
      final keyFile = p.join(root.path, 'key.json');
      File(keyFile).writeAsStringSync(bundle.encode());
      final result = await publish([
        '--patch',
        dir,
        '--yes',
        '--key-file',
        keyFile,
      ]);
      final each = result['publications'] as Map;
      expect((each['arm64-v8a'] as Map)['signed'], isFalse);
      expect((each['armeabi-v7a'] as Map)['signed'], isTrue);
    });
  });

  test('a store file of that name that is not a patch file is named', () async {
    File(p.join(store, name))
      ..createSync(recursive: true)
      ..writeAsStringSync('not a patch file');
    await expectLater(
      publish(['--patch', await output(), '--yes']),
      throwsA(
        isA<Failure>()
            .having((f) => f.code, 'code', 'PUBLISH_STORE_INVALID')
            .having((f) => f.message, 'message', contains(name)),
      ),
    );
  });

  test('a receipt records the result in a new file', () async {
    final receipt = p.join(root.path, 'receipt.json');
    final result = await publish([
      '--patch',
      await output(),
      '--yes',
      '--seq',
      '5',
      '--receipt',
      receipt,
    ]);
    expect(await readObject(receipt), result);
    await expectLater(
      publish(['--patch', await output(), '--yes', '--receipt', receipt]),
      fails('PUBLISH_CONFIG_INVALID'),
    );
  });

  test('a directory without patch.json is not a patch output', () async {
    final empty = await Directory(p.join(root.path, 'empty')).create();
    for (final dir in [empty.path, p.join(root.path, 'nope')]) {
      await expectLater(
        publish(['--patch', dir, '--yes']),
        throwsA(
          isA<Failure>()
              .having((f) => f.code, 'code', 'PUBLISH_CONFIG_INVALID')
              .having(
                (f) => f.message,
                'message',
                allOf(contains(dir), contains('patch.json')),
              ),
        ),
      );
    }
  });

  test('a patch output of flutter_patcher 1.0 is not published here', () async {
    final dir = await output();
    await writeObject(p.join(dir, 'patch.json'), {
      'status': 'patch_created',
      'scope': scope,
      'draft_sha256': 'f' * 64,
    });
    await expectLater(
      publish(['--patch', dir, '--yes']),
      fails('PATCH_BASELINE_INCOMPATIBLE'),
    );
  });

  group('the command line', () {
    Future<ProcessResult> cli(List<String> args, {Map<String, String>? env}) =>
        Process.run(dartVm, [
          p.absolute('bin/flutter_patcher.dart'),
          ...args,
        ], environment: env);

    test('signs with the key in FLUTTER_PATCHER_KEYS', () async {
      final bundle = KeyBundle.generate();
      final dir = await output(patchKey: bundle.publicKey);
      final result = await cli(
        ['publish', '--project', project, '--patch', dir, '--yes'],
        env: {'FLUTTER_PATCHER_KEYS': bundle.encode()},
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
      final report = jsonDecode(result.stdout as String) as Map;
      expect(
        [report['command'], report['status'], report['signed']],
        ['publish', 'published', true],
      );
    });

    test('previews when standard input is the null device', () async {
      // Windows calls NUL a terminal; reading it fails.
      final dir = await output();
      final command = [
        dartVm,
        p.absolute('bin/flutter_patcher.dart'),
        'publish',
        '--project',
        project,
        '--patch',
        dir,
        '--seq',
        '5',
      ];
      final ProcessResult result;
      if (Platform.isWindows) {
        final script = File(p.join(root.path, 'publish.cmd'))
          ..writeAsStringSync('@"${command.join('" "')}" < NUL\r\n');
        result = await Process.run('cmd.exe', ['/c', 'call', script.path]);
      } else {
        result = await Process.run('sh', [
          '-c',
          r'"$0" "$@" < /dev/null',
          ...command,
        ]);
      }
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(result.stderr, isNot(contains('PUBLISH_FAILED')));
      // Linux calls /dev/null, a character device, a terminal too: no one
      // can answer there, so nothing is asked.
      expect(result.stderr, isNot(contains('[y/N]')));
      final report = jsonDecode(result.stdout as String) as Map;
      expect([report['status'], report['seq']], ['preview', 5]);
      expect(File(p.join(store, name)).existsSync(), isFalse);
    });

    test('removed commands and options are unknown', () async {
      for (final args in [
        ['trust', 'sign'],
        ['publish', '--production', '--request', 'r.json'],
      ]) {
        final result = await cli(args);
        expect(result.exitCode, 2, reason: '$args');
        expect(result.stderr, contains('USAGE_ERROR'), reason: '$args');
      }
    });
  });
}

/// What publish writes for the draft in [dir] at [seq], unsigned.
Future<Uint8List> sealPatchOf(String dir, int seq) async =>
    sealPatch(await PatchDraft.read(dir), seq: seq);
