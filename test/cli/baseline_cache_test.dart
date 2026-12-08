import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';
import 'package:flutter_patcher/src/cli/core.dart';
import 'package:flutter_patcher/src/cli/baseline/archive.dart';
import 'package:flutter_patcher/src/cli/baseline/repository.dart';
import 'package:flutter_patcher/src/cli/baseline/store.dart';
import 'package:flutter_patcher/src/cli/patch_command.dart';

import 'baseline_test.dart' as base;
import 'release_fixture.dart';

/// Answers a missing object with an access error, as an S3 role without
/// s3:ListBucket does.
class DenyingStore implements BaselineStore {
  final FileBaselineStore inner;
  DenyingStore(this.inner);
  @override
  Future<void> probe() => inner.probe();
  @override
  Future<bool> get(String name, String destination) async {
    if (!await File(p.join(inner.root, name)).exists()) {
      throw Failure('BASELINE_STORE_UNREACHABLE', 'S3 GET failed.');
    }
    return inner.get(name, destination);
  }

  @override
  Future<bool> put(String name, String source) => inner.put(name, source);
}

void main() {
  final f = ReleaseFixture();
  setUp(f.setUp);
  tearDown(f.tearDown);
  Future<bool> quarantined(String dir) async => (await Directory(
    dir,
  ).list().toList()).any((e) => e.path.contains('.invalid-'));

  group('shared cache and store behaviour', () {
    test('a shared cache never serves another store\'s release', () async {
      final a = await f.save('42');
      final otherStore = p.join(f.temp.path, 'store-b');
      await Directory(otherStore).create();
      final b = BaselineRepository(
        f.repository.cache,
        FileBaselineStore(otherStore),
      );
      await f.nativeChange('42');
      final saved = await b.save(
        f.input,
        base.buildMetadata(),
        flavor: 'prod',
        versionCode: '42',
      );
      expect(
        (await b.resolve('prod', '42')).releaseSha,
        saved['release']['manifest_sha256'],
      );
      final again = await f.repository.resolve('prod', '42');
      expect(again.releaseSha, a['release']['manifest_sha256']);
      expect(again.releaseRoot, a['release']['cache']);
      // Offline, the slot entry is trusted as last verified.
      expect(
        (await BaselineRepository(
          f.repository.cache,
          null,
        ).resolve('prod', '42')).releaseSha,
        a['release']['manifest_sha256'],
      );
    });

    test('offline, a slot cached from another app\'s store is not this '
        'project\'s baseline', () async {
      // Two apps, each with a default-1 host, in their own stores.
      const storeA = 's3://bucket/app-a/baselines/',
          storeB = 's3://bucket/app-b/baselines';
      final cache = f.repository.cache;
      final a = BaselineRepository(cache, f.store, origin: storeA);
      final saved = await a.save(
        f.input,
        base.buildMetadata(),
        flavor: 'prod',
        versionCode: '42',
      );
      // App B, offline: the cached slot is A's host, and stays A's.
      await expectLater(
        BaselineRepository(cache, null, origin: storeB).resolve('prod', '42'),
        throwsA(
          isA<Failure>()
              .having((e) => e.code, 'code', 'BASELINE_NOT_FOUND')
              .having(
                (e) => e.message,
                'message',
                allOf(
                  contains('another baseline store'),
                  contains('app-a'),
                  contains('--offline'),
                ),
              ),
        ),
      );
      expect(await quarantined(p.dirname(saved['release']['cache'])), false);
      // App A, offline, written with or without the final slash.
      for (final origin in [storeA, 's3://bucket/app-a/baselines']) {
        expect(
          (await BaselineRepository(
            cache,
            null,
            origin: origin,
          ).resolve('prod', '42')).releaseSha,
          saved['release']['manifest_sha256'],
        );
      }
      // A fetch records the store as a save does.
      final fresh = p.join(f.temp.path, 'fresh');
      await BaselineRepository(
        fresh,
        f.store,
        origin: storeA,
      ).resolve('prod', '42');
      await expectLater(
        BaselineRepository(fresh, null, origin: storeB).resolve('prod', '42'),
        fails('BASELINE_NOT_FOUND'),
      );
      // An entry cached before stores were recorded is used as it was.
      final old = p.join(f.temp.path, 'old');
      await BaselineRepository(old, f.store).resolve('prod', '42');
      expect(
        (await BaselineRepository(
          old,
          null,
          origin: storeB,
        ).resolve('prod', '42')).releaseSha,
        saved['release']['manifest_sha256'],
      );
    });

    test('two apps that take turns in one slot leave nothing behind: the '
        'other app\'s cached host is no invalid data', () async {
      // Each app has a prod-42 host in its own store, as two new projects
      // each have a default-1.
      final cache = f.repository.cache;
      final storeB = p.join(f.temp.path, 'store-b');
      await Directory(storeB).create();
      final a = BaselineRepository(cache, f.store, origin: 'file:///a/');
      final b = BaselineRepository(
        cache,
        FileBaselineStore(storeB),
        origin: 'file:///b/',
      );
      final savedA = await a.save(
        f.input,
        base.buildMetadata(),
        flavor: 'prod',
        versionCode: '42',
      );
      await f.nativeChange('42');
      // A build of B replaces A's entry, and each patch the other's.
      final savedB = await b.save(
        f.input,
        base.buildMetadata(),
        flavor: 'prod',
        versionCode: '42',
      );
      final release = p.dirname(savedA['release']['cache'] as String);
      expect(await quarantined(release), false);
      for (var turn = 0; turn < 3; turn++) {
        expect(
          (await a.resolve('prod', '42')).releaseSha,
          savedA['release']['manifest_sha256'],
        );
        expect(
          (await b.resolve('prod', '42')).releaseSha,
          savedB['release']['manifest_sha256'],
        );
      }
      expect(await quarantined(release), false);
      // One store whose object is no longer what was cached from it is not
      // two apps: that entry is kept aside.
      await File(p.join(f.input, 'libapp.so')).writeAsString('replaced');
      await base.writeReceipt(
        f.input,
        versionCode: '42',
        overrides: {'apk_sha256': 'c' * 64},
      );
      final other = p.join(f.temp.path, 'store-c');
      await Directory(other).create();
      await BaselineRepository(
        p.join(f.temp.path, 'cache-c'),
        FileBaselineStore(other),
      ).save(f.input, base.buildMetadata(), flavor: 'prod', versionCode: '42');
      for (final file in Directory(other).listSync().whereType<File>()) {
        await file.copy(p.join(storeB, p.basename(file.path)));
      }
      await b.resolve('prod', '42');
      expect(await quarantined(release), true);
    });

    test('entries kept aside are bounded: only the newest stay', () async {
      final saved = await f.save('42');
      final cached = saved['release']['cache'] as String;
      Future<List<String>> aside() async => [
        for (final e in await Directory(p.dirname(cached)).list().toList())
          if (e.path.contains('.invalid-')) p.basename(e.path),
      ]..sort();
      // What an older flutter_patcher left: one for every switch of app.
      for (var i = 0; i < 12; i++) {
        await Directory('$cached.invalid-${1000 + i}').create();
      }
      // Another slot's are not this slot's to count or remove.
      await Directory(p.join(p.dirname(cached), 'prod-7-arm64-v8a.invalid-5'))
          .create();
      await File(p.join(cached, 'libapp.so')).writeAsString('tampered');
      await f.repository.resolve('prod', '42');
      final kept = await aside();
      expect(kept, hasLength(keepQuarantined + 1));
      expect(kept, contains('prod-7-arm64-v8a.invalid-5'));
      // The newest: the one just made, and the latest of the old ones.
      expect(kept, contains('prod-42-arm64-v8a.invalid-1011'));
      expect(kept, isNot(contains('prod-42-arm64-v8a.invalid-1000')));
      expect(
        kept
            .where((name) => name.startsWith('prod-42-'))
            .map((name) => int.parse(name.split('.invalid-').last)),
        contains(greaterThan(1011)),
      );
    });

    test('patch --offline still reads a file store, which decides whose host '
        'a cached slot is', () async {
      final saved = await f.save('42');
      final commands = Commands(f.temp.path);
      final cache = p.join(f.temp.path, 'shared');
      await Directory(cache).create();
      // App A patched: the shared cache holds its prod-42.
      final a = patchBaselines(
        cache,
        Uri.directory(f.storePath).toString(),
        commands,
        offline: true,
      );
      expect(
        (await a.resolve('prod', '42')).releaseSha,
        saved['release']['manifest_sha256'],
      );
      // App B has no host of that slot in its own store.
      final storeB = p.join(f.temp.path, 'store-b');
      await Directory(storeB).create();
      final b = patchBaselines(
        cache,
        Uri.directory(storeB).toString(),
        commands,
        offline: true,
      );
      expect(b.store, isA<FileBaselineStore>());
      await expectLater(
        b.resolve('prod', '42'),
        throwsA(
          isA<Failure>()
              .having((e) => e.code, 'code', 'BASELINE_NOT_FOUND')
              .having((e) => e.message, 'message', contains('prod-42')),
        ),
      );
      // A remote store cannot be read offline: the cache alone serves.
      expect(
        patchBaselines(
          cache,
          's3://bucket/baselines',
          commands,
          offline: true,
        ).store,
        isNull,
      );
    });

    test('patch of a project never built finds no host, online or offline; '
        'a named file store that does not exist is a wrong path', () async {
      final commands = Commands(f.temp.path);
      final cache = p.join(f.temp.path, 'shared');
      await Directory(cache).create();
      // Another app's prod-42 sits in the shared cache.
      await f.save('42');
      await patchBaselines(
        cache,
        Uri.directory(f.storePath).toString(),
        commands,
        offline: true,
      ).resolve('prod', '42');
      // This project has never run build: its own store was never made.
      final own = p.join(f.temp.path, 'app', '.flutter_patcher', 'baselines');
      for (final offline in [true, false]) {
        await expectLater(
          patchBaselines(
            cache,
            Uri.directory(own).toString(),
            commands,
            offline: offline,
            inProject: true,
          ).resolve('prod', '42'),
          throwsA(
            isA<Failure>()
                .having((e) => e.code, 'code', 'BASELINE_NOT_FOUND')
                .having(
                  (e) => e.message,
                  'message',
                  allOf(contains('not been built'), contains('build')),
                ),
          ),
        );
      }
      expect(await Directory(own).exists(), false);
      // Named with --baseline-store or baseline_store, a missing directory
      // is a store that cannot be read, not one that is empty.
      await expectLater(
        patchBaselines(
          cache,
          Uri.directory(own).toString(),
          commands,
          offline: true,
        ).resolve('prod', '42'),
        throwsA(
          isA<Failure>()
              .having((e) => e.code, 'code', 'BASELINE_STORE_UNREACHABLE')
              .having(
                (e) => e.message,
                'message',
                allOf(contains('does not exist'), isNot(contains('S3'))),
              ),
        ),
      );
    });

    test('a cached release with a foreign identity is quarantined', () async {
      final saved = await f.save('42');
      final cached = saved['release']['cache'] as String;
      final variant = p.join(p.dirname(cached), 'Other-42-arm64-v8a');
      await Directory(variant).create();
      for (final file in Directory(cached).listSync().whereType<File>()) {
        await file.copy(p.join(variant, p.basename(file.path)));
      }
      final offline = BaselineRepository(f.repository.cache, null);
      await expectLater(
        offline.resolve('Other', '42'),
        fails('BASELINE_NOT_FOUND'),
      );
      expect(await Directory(variant).exists(), false);
      expect(await quarantined(p.dirname(cached)), true);
    });

    test(
      'a tampered cached release is quarantined and fetched again',
      () async {
        final saved = await f.save('42');
        final cached = saved['release']['cache'] as String;
        await File(p.join(cached, 'libapp.so')).writeAsString('tampered');
        final resolved = await f.repository.resolve('prod', '42');
        expect(resolved.releaseSha, saved['release']['manifest_sha256']);
        expect(await quarantined(p.dirname(cached)), true);
      },
    );

    test(
      'a store that hides missing objects gets an actionable error',
      () async {
        final denying = BaselineRepository(
          p.join(f.temp.path, 'denying'),
          DenyingStore(f.store),
        );
        await expectLater(
          denying.save(
            f.input,
            base.buildMetadata(),
            flavor: 'prod',
            versionCode: '42',
          ),
          throwsA(
            isA<Failure>()
                .having((e) => e.code, 'code', 'BASELINE_STORE_UNREACHABLE')
                .having(
                  (e) => e.message,
                  'message',
                  contains('release-prod-42-arm64-v8a'),
                )
                .having((e) => e.message, 'message', contains('NoSuchKey')),
          ),
        );
      },
    );

    test(
      'an unreadable legacy sidecar does not block a valid release',
      () async {
        final saved = await f.save('42');
        await writeObject(
          p.join(f.storePath, 'release-prod-42-arm64-v8a.json'),
          {'schema': 1, 'fingerprint': 'a' * 64},
        );
        final resolved = await BaselineRepository(
          p.join(f.temp.path, 'fresh'),
          f.store,
        ).resolve('prod', '42');
        expect(resolved.format, 'release');
        expect(resolved.releaseSha, saved['release']['manifest_sha256']);
        expect(resolved.report['warnings'], hasLength(1));
      },
    );

    test(
      '--fingerprint with a schema 5 slot resolves to that release',
      () async {
        final fp = (await f.save('42'))['fingerprint'] as String;
        final resolved = await f.repository.resolve(
          'prod',
          '42',
          expectedFingerprint: fp,
        );
        expect(resolved.format, 'release');
        expect(resolved.target, isNotNull);
      },
    );

    test('volatile evidence never fails a build', () async {
      await f.save('42');
      await base.writeReceipt(
        f.input,
        overrides: {
          'build_host': {'os': 'linux', 'arch': 'x64'},
        },
      );
      final again = await f.save('42');
      expect(again['release_status'], 'existing');
      expect(again['attestation']['status'], 'existing_differs');
    });

    test('archives of one kind cannot be read as another', () async {
      final saved = await f.save('42');
      final compile = p.join(f.storePath, saved['compile']['object'] as String);
      final release = p.join(f.storePath, saved['release']['object'] as String);
      final archive = BaselineArchive();
      for (final (object, kind) in [
        (release, 'compile'), // carries libapp.so
        (compile, 'release'), // carries app.dill
        (compile, 'legacy'),
      ]) {
        await expectLater(
          archive.unpack(object, p.join(f.temp.path, 'as-$kind'), kind: kind),
          fails('BASELINE_INVALID'),
        );
      }
    });
  });
}
