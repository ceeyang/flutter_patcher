// Runs the CLI in subprocesses, each compiling it first: slow under load.
@Timeout(Duration(minutes: 3))
library;

import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' show sha256;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'host_tools.dart';

import 'package:flutter_patcher/src/cli/core.dart' show Failure;
import 'package:flutter_patcher/src/cli/crypto/ed25519.dart';
import 'package:flutter_patcher/src/cli/keys/bundle.dart';
import 'package:flutter_patcher/src/cli/sdk/host.dart';

void main() {
  late Directory root;
  setUp(() => root = Directory.systemTemp.createTempSync('keys-'));
  tearDown(() => root.deleteSync(recursive: true));

  /// A machine: its own home, so its own key store.
  Map<String, String> machine(String name) {
    final home = p.join(root.path, name);
    Directory(home).createSync(recursive: true);
    return {'HOME': home, 'USERPROFILE': home};
  }

  Future<ProcessResult> run(
    List<String> args, {
    required Map<String, String> environment,
    String? project,
  }) => Process.run(dartVm, [
    p.absolute('bin/flutter_patcher.dart'),
    ...args,
    if (project != null) ...['--project', project],
  ], environment: environment);

  Future<ProcessResult> cli(
    List<String> args, {
    required Map<String, String> environment,
    String? project,
  }) => run(['keys', ...args], environment: environment, project: project);

  Future<ProcessResult> init({
    required Map<String, String> environment,
    required String project,
  }) => run(['init'], environment: environment, project: project);

  Map report(ProcessResult result) {
    expect(result.exitCode, 0, reason: '${result.stdout}${result.stderr}');
    return jsonDecode(result.stdout as String) as Map;
  }

  /// A Flutter app's root: init runs only where a pubspec.yaml is.
  String project(String name) {
    final dir = Directory(p.join(root.path, name))..createSync();
    File(p.join(dir.path, 'pubspec.yaml'))
        .writeAsStringSync('name: $name\nversion: 1.0.0+1\n');
    return dir.path;
  }

  String yaml(String project) =>
      File(p.join(project, 'flutter_patcher.yaml')).readAsStringSync();

  test('help and invalid usage', () async {
    final env = machine('a');
    expect((await cli(['--help'], environment: env)).exitCode, 0);
    expect((await run(['init', '--help'], environment: env)).exitCode, 0);
    for (final args in [
      <String>[],
      ['rotate'],
      ['init'],
      ['init', '--out', 'x'],
      ['import', 'x', '--rotate'],
      ['import'],
      ['export'],
      ['export', '--base64', '--out', 'x'],
      ['export', '--base64', '--without-root'],
    ]) {
      final result = await cli(args, environment: env);
      expect(result.exitCode, 2, reason: '$args');
      expect(result.stderr, contains('USAGE_ERROR'), reason: '$args');
    }
    expect(
      (await cli(['init'], environment: env)).stderr,
      contains('flutter_patcher init'),
    );
  });

  if (!HostIdentity.verified.contains(HostIdentity.current().key)) {
    test('unsupported host fails without creating keys', () async {
      final app = project('app');
      final result = await init(environment: machine('a'), project: app);
      expect(result.exitCode, 2);
      expect(result.stderr, contains('HOST_UNSUPPORTED'));
      expect(File(p.join(app, 'flutter_patcher.yaml')).existsSync(), false);
    });
    return;
  }

  test('init reports the settings file by its plain path', () async {
    final app = project('app');
    final created = report(
      await init(environment: machine('a'), project: p.join(app, '.')),
    );
    expect(created['config'], p.join(app, 'flutter_patcher.yaml'));
  });

  test('init creates the settings and the key, with signing off', () async {
    final env = machine('a');
    final app = project('app');
    final created = report(await init(environment: env, project: app));
    expect(created['status'], 'initialized');
    expect(created['config_created'], true);
    expect(created['signing'], false);
    expect(created['private_key'], 'key store');
    expect(created['notice'], contains('trust.enabled'));
    final stored = File(created['key_store'] as String);
    expect(
      p.isWithin(p.join(env['HOME']!, '.flutter_patcher', 'keys'), stored.path),
      true,
    );
    final bundle = KeyBundle.decode(stored.readAsStringSync());
    expect(created['public_key'], bundle.publicKey);
    expect(yaml(app), contains('trust:\n  patch: ${bundle.publicKey}\n'));
    expect(yaml(app), contains('  enabled: false\n'));
    expect(yaml(app), contains('# store:'));
    expect(yaml(app), contains('# baseline_store:'));
    expect(yaml(app), isNot(contains('root:')));
    final secret = base64Encode(bundle.seed);
    expect(created.toString(), isNot(contains(secret)));
    expect(yaml(app), isNot(contains(secret)));
    if (Platform.isWindows) {
      final acl =
          Process.runSync('icacls', [stored.parent.path]).stdout as String;
      expect(acl, contains(Platform.environment['USERNAME']!));
      expect(acl, isNot(contains('BUILTIN\\Users')));
      expect(acl, isNot(contains('Everyone')));
    } else {
      expect(stored.statSync().mode & 0x1ff, 0x180); // 0600
      expect(stored.parent.statSync().mode & 0x1ff, 0x1c0); // 0700
    }

    // Run again, init keeps the key: a new one would split the hosts.
    final before = yaml(app);
    final again = report(await init(environment: env, project: app));
    expect(again['config_created'], false);
    expect(again.containsKey('key_store'), false);
    expect(again['public_key'], bundle.publicKey);
    expect(yaml(app), before);
    expect(
      KeyBundle.decode(stored.readAsStringSync()).encode(),
      bundle.encode(),
    );

    final status = report(
      await cli(['status'], environment: env, project: app),
    );
    expect(status['public_key'], bundle.publicKey);
    expect(status['private_key'], 'key store');
  });

  test(
    'init in a clone keeps the project key and names the missing one',
    () async {
      final app = project('app');
      report(await init(environment: machine('first'), project: app));
      final clone = project('clone');
      File(p.join(clone, 'flutter_patcher.yaml')).writeAsStringSync(yaml(app));
      final cloned = report(
        await init(environment: machine('second'), project: clone),
      );
      expect(cloned['public_key'], isNotNull);
      expect(cloned['private_key'], 'none');
      expect(cloned['notice'], contains('keys import'));
      expect(yaml(clone), yaml(app));
    },
  );

  test('init outside a Flutter app changes nothing', () async {
    final empty = (Directory(p.join(root.path, 'empty'))..createSync()).path;
    final result = await init(environment: machine('a'), project: empty);
    expect(result.exitCode, 2);
    expect(result.stderr, contains('CONFIG_INVALID'));
    expect(Directory(empty).listSync(), isEmpty);
  });

  test('init keeps the key where ~/.flutter_patcher links to', () async {
    // As when the cache is moved to a larger disk and linked back.
    final env = machine('a');
    final data = Directory(p.join(root.path, 'data', 'fp'))
      ..createSync(recursive: true);
    Link(p.join(env['HOME']!, '.flutter_patcher')).createSync(data.path);
    final app = project('app');
    final created = report(await init(environment: env, project: app));
    final stored = File(created['key_store'] as String);
    expect(p.isWithin(p.join(data.path, 'keys'), stored.path), true);
    expect(
      KeyBundle.decode(stored.readAsStringSync()).publicKey,
      created['public_key'],
    );
    final status = report(
      await cli(['status'], environment: env, project: app),
    );
    expect(status['private_key'], 'key store');
  }, skip: skipUnlessDirectoryLinks);

  test('init keeps the key in the home a symbolic link leads to', () async {
    // As when /home is a link to a data disk: HOME itself goes through it.
    final real = Directory(p.join(root.path, 'disk', 'home'))
      ..createSync(recursive: true);
    final linked = p.join(root.path, 'home');
    Link(linked).createSync(real.path);
    final env = {'HOME': linked, 'USERPROFILE': linked};
    final app = project('app');
    final created = report(await init(environment: env, project: app));
    final stored = File(created['key_store'] as String);
    expect(
      p.isWithin(
        p.join(real.resolveSymbolicLinksSync(), '.flutter_patcher', 'keys'),
        stored.path,
      ),
      true,
      reason: stored.path,
    );
    expect(
      report(
        await cli(['status'], environment: env, project: app),
      )['private_key'],
      'key store',
    );
  }, skip: skipUnlessDirectoryLinks);

  test('init that cannot write ~/.flutter_patcher names the path and the '
      'reason', () async {
    final env = machine('a');
    // A file where the directory should be: no one can create in it.
    final named = p.join(env['HOME']!, '.flutter_patcher');
    File(named).writeAsStringSync('');
    final app = project('app');
    final result = await init(environment: env, project: app);
    expect(result.exitCode, 2);
    final message = (result.stderr as String).trim();
    expect(message.split('\n'), hasLength(1), reason: message);
    expect(message, startsWith('KEYS_IO_ERROR: '));
    expect(message, contains(named));
    // The OS's reason and its error number. (Its text is in the system's
    // language and code page, which this pipe may decode imperfectly.)
    expect(message, matches(RegExp(r'\(.+error \d+\)')));
    expect(File(p.join(app, 'flutter_patcher.yaml')).existsSync(), false);
  });

  group('a key directory that cannot be claimed', () {
    Matcher refused(List<Matcher> message) => throwsA(
      isA<Failure>()
          .having((e) => e.code, 'code', 'KEYS_OUTPUT_UNAVAILABLE')
          .having((e) => e.message, 'message', allOf(message)),
    );

    test('says it already exists', () async {
      final taken = Directory(p.join(root.path, 'keys', 'ab'))
        ..createSync(recursive: true);
      await expectLater(
        claimPrivateDirectory(taken.path),
        refused([
          contains('already exists'),
          contains(taken.path),
          isNot(contains('not writable')),
        ]),
      );
    });

    test('left empty, tells an import to delete it, not to run init', () async {
      final taken = Directory(p.join(root.path, 'keys', 'ab'))
        ..createSync(recursive: true);
      await expectLater(
        claimPrivateDirectory(taken.path, imported: true),
        refused([
          contains('already exists and is empty: ${taken.path}'),
          contains('delete that directory, then import the key again'),
          isNot(contains('init')),
        ]),
      );
      // init makes a new key in a directory of its own: run it again.
      await expectLater(
        claimPrivateDirectory(taken.path),
        refused([contains('run init again')]),
      );
    });

    test('holding files, tells an import it is not replaced', () async {
      final taken = Directory(p.join(root.path, 'keys', 'ab'))
        ..createSync(recursive: true);
      File(p.join(taken.path, 'notes.txt')).writeAsStringSync('mine');
      await expectLater(
        claimPrivateDirectory(taken.path, imported: true),
        refused([
          contains('already exists and is not empty: ${taken.path}'),
          contains('not replaced'),
          isNot(contains('delete that directory')),
          isNot(contains('init')),
        ]),
      );
      expect(File(p.join(taken.path, 'notes.txt')).readAsStringSync(), 'mine');
    });

    test('says why it cannot be created, in the system\'s words', () async {
      // A file where its parent should be.
      final file = File(p.join(root.path, 'keys'))..writeAsStringSync('');
      final path = p.join(file.path, 'ab');
      await expectLater(
        claimPrivateDirectory(path),
        refused([
          startsWith('Cannot create key directory $path: '),
          isNot(contains('already exists')),
          // The reason mkdir gave, not only that it failed.
          matches(RegExp('${RegExp.escape(path)}: \\S.*\\.\$')),
        ]),
      );
      expect(FileSystemEntity.typeSync(path), FileSystemEntityType.notFound);
    });

    test(
      'in a directory it may not write in',
      () async {
        final keys = Directory(p.join(root.path, 'keys'))..createSync();
        await Process.run('chmod', ['555', keys.path]);
        addTearDown(() => Process.run('chmod', ['755', keys.path]));
        final path = p.join(keys.path, 'ab');
        await expectLater(
          claimPrivateDirectory(path),
          refused([
            startsWith('Cannot create key directory $path: '),
            contains('Permission denied'),
          ]),
        );
      },
      skip: Platform.isWindows || Platform.environment['USER'] == 'root'
          ? 'needs POSIX permissions that bind the user'
          : false,
    );

    test('in a key store it may not write in, on Windows', () async {
      // Windows refuses even Directory.create of an existing directory
      // with a deny-write entry: the key store's own directory is not
      // created again, so the claim says why.
      final keys = Directory(p.join(root.path, 'keys'))..createSync();
      final user = Platform.environment['USERNAME']!;
      final deny = await Process.run('icacls', [
        keys.path,
        '/deny',
        '$user:(W)',
      ]);
      expect(deny.exitCode, 0, reason: '${deny.stdout}${deny.stderr}');
      addTearDown(() => Process.run('icacls', [keys.path, '/remove:d', user]));
      await expectLater(
        saveKeyStore(KeyBundle.generate(), root: keys.path),
        refused([
          startsWith('Cannot create key directory ${keys.path}\\'),
          contains('Check the permissions'),
        ]),
      );
    }, skip: Platform.isWindows ? false : 'Windows ACLs');
  });

  test('init that cannot store the key leaves the project as it was', () async {
    // A link below ~/.flutter_patcher is still refused.
    final env = machine('a');
    final elsewhere = Directory(p.join(root.path, 'elsewhere'))..createSync();
    Directory(p.join(env['HOME']!, '.flutter_patcher')).createSync();
    Link(p.join(env['HOME']!, '.flutter_patcher', 'keys'))
        .createSync(elsewhere.path);
    final app = project('app');
    final result = await init(environment: env, project: app);
    expect(result.exitCode, 2);
    expect(
      result.stderr,
      contains('CACHE_INVALID: Key store path contains a symbolic link'),
    );
    expect(File(p.join(app, 'flutter_patcher.yaml')).existsSync(), false);
    expect(elsewhere.listSync(), isEmpty);
  }, skip: skipUnlessDirectoryLinks);

  test('init warns about what build would refuse', () async {
    final app = project('app');
    File(p.join(app, 'pubspec.yaml'))
        .writeAsStringSync('name: app\nversion: 1.0.0\n');
    final result = await init(environment: machine('a'), project: app);
    report(result);
    expect(result.stderr, contains('WARNING: BUILD_CONFIG_INVALID'));
  });

  test('a project without a key signs nothing', () async {
    final status = report(
      await cli(['status'], environment: machine('a'), project: project('app')),
    );
    expect(status['public_key'], isNull);
    expect(status['private_key'], 'none');
  });

  test(
    'the key moves to another machine by file, and to CI by one line',
    () async {
      final first = machine('first'), second = machine('second');
      final app = project('app');
      report(await init(environment: first, project: app));
      final backup = p.join(root.path, 'backup.json');
      report(
        await cli(
          ['export', '--out', backup],
          environment: first,
          project: app,
        ),
      );
      if (!Platform.isWindows) {
        expect(File(backup).statSync().mode & 0x1ff, 0x180);
      }
      final refused = await cli(
        ['export', '--out', backup],
        environment: first,
        project: app,
      );
      expect(refused.stderr, contains('KEYS_OUTPUT_EXISTS'));

      // A clone on another machine has the public key but not the private one.
      final clone = project('clone');
      File(p.join(clone, 'flutter_patcher.yaml')).writeAsStringSync(yaml(app));
      expect(
        report(
          await cli(['status'], environment: second, project: clone),
        )['private_key'],
        'none',
      );
      final imported = report(
        await cli(['import', backup], environment: second, project: clone),
      );
      expect(imported['status'], 'keys_imported');
      expect(
        report(
          await cli(['status'], environment: second, project: clone),
        )['private_key'],
        'key store',
      );

      final line = await cli(
        ['export', '--base64'],
        environment: first,
        project: app,
      );
      expect(line.exitCode, 0);
      final ci = {
        ...machine('ci'),
        'FLUTTER_PATCHER_KEYS': (line.stdout as String).trim(),
      };
      expect(
        report(
          await cli(['status'], environment: ci, project: clone),
        )['private_key'],
        'FLUTTER_PATCHER_KEYS',
      );
    },
  );

  test(
    'import refuses another project\'s key and configures a new one',
    () async {
      final env = machine('a');
      final app = project('app');
      report(await init(environment: env, project: app));
      final other = machine('b'), otherApp = project('other');
      report(await init(environment: other, project: otherApp));
      final stranger = p.join(root.path, 'stranger.json');
      report(
        await cli(
          ['export', '--out', stranger],
          environment: other,
          project: otherApp,
        ),
      );
      final refused = await cli(
        ['import', stranger],
        environment: env,
        project: app,
      );
      expect(refused.exitCode, 2);
      expect(refused.stderr, contains('KEYS_MISMATCH'));

      final fresh = project('fresh');
      final imported = report(
        await cli(['import', stranger], environment: env, project: fresh),
      );
      expect(imported['config'], isNotNull);
      final bundle = KeyBundle.decode(File(stranger).readAsStringSync());
      expect(yaml(fresh), contains('patch: ${bundle.publicKey}'));
      expect(yaml(fresh), contains('enabled: false'));
    },
  );

  test('a flutter_patcher 1.0 project keeps its patch key', () async {
    final env = machine('a');
    final app = project('app');
    final seeds = {
      for (final role in ['root', 'publisher', 'patch'])
        role: ed25519GenerateSeed(),
    };
    final patch = KeyBundle(seeds['patch']!).publicKey;
    File(p.join(app, 'flutter_patcher.yaml')).writeAsStringSync(
      'trust:\n'
      '  root: ${base64Encode(ed25519PublicKey(seeds['root']!))}\n'
      '  publisher: ${base64Encode(ed25519PublicKey(seeds['publisher']!))}\n'
      '  patch: $patch\n',
    );
    final bundle = p.join(root.path, 'v1.json');
    File(bundle).writeAsStringSync(
      jsonEncode({
        'format': 'flutter_patcher.keys.v1',
        'keys': {for (final e in seeds.entries) e.key: base64Encode(e.value)},
      }),
    );
    report(await cli(['import', bundle], environment: env, project: app));
    final status = report(
      await cli(['status'], environment: env, project: app),
    );
    expect(status['public_key'], patch);
    expect(status['private_key'], 'key store');
    // Its hosts were always signed, so they stay signed.
    final initialized = report(await init(environment: env, project: app));
    expect(initialized['public_key'], patch);
    expect(initialized['signing'], true);
  });

  test('a pre-1.0 key directory is imported, not replaced', () async {
    final env = machine('a');
    final app = project('app');
    final bundle = KeyBundle.generate();
    File(p.join(app, 'flutter_patcher_keys', 'patch', 'private-key.base64'))
      ..createSync(recursive: true)
      ..writeAsStringSync('${base64Encode(bundle.seed)}\n');
    final first = await init(environment: env, project: app);
    expect(first.exitCode, 2);
    expect(first.stderr, contains('keys import flutter_patcher_keys'));
    report(
      await cli(
        ['import', p.join(app, 'flutter_patcher_keys')],
        environment: env,
        project: app,
      ),
    );
    expect(yaml(app), contains('patch: ${bundle.publicKey}'));
  });

  test('an import that stopped leaves an empty directory: the next one '
      'says to delete it', () async {
    final env = machine('a');
    final app = project('app');
    final bundle = KeyBundle.generate();
    final source = File(p.join(root.path, 'keys.json'))
      ..writeAsStringSync(bundle.encode());
    // Where the store keeps this key: always the same directory.
    final id = sha256
        .convert(base64Decode(bundle.publicKey))
        .toString()
        .substring(0, 16);
    final left = Directory(p.join(env['HOME']!, '.flutter_patcher', 'keys', id))
      ..createSync(recursive: true);
    final result = await cli(
      ['import', source.path],
      environment: env,
      project: app,
    );
    expect(result.exitCode, isNot(0));
    final message = (result.stderr as String).trim();
    expect(message, startsWith('KEYS_OUTPUT_UNAVAILABLE: '));
    expect(message, contains('already exists and is empty: ${left.path}'));
    expect(message, contains('delete that directory'));
    expect(message, isNot(contains('init')));
    // Deleted, the import succeeds.
    left.deleteSync();
    report(await cli(['import', source.path], environment: env, project: app));
    expect(yaml(app), contains('patch: ${bundle.publicKey}'));
  });

  test('key generation needs no external tool', () async {
    final app = project('app');
    final result = await init(
      environment: {...machine('a'), 'PATH': ''},
      project: app,
    );
    expect(result.exitCode, 0, reason: '${result.stderr}');
  });
}
