import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;

import 'core.dart';
import 'sdk/abis.dart';
import 'sdk/artifacts.dart';
import 'sdk/host.dart';
import 'sdk/environment.dart';
import 'baseline/repository.dart';
import 'baseline/store.dart';
import 'build/defines.dart';
import 'build/host_policy.dart';
import 'keys/keyring.dart';
import 'project.dart';
import 'publish/seal.dart';
import '../patch_file.dart';
import 'patch/outputs.dart';
import 'patch/package.dart' show newModuleId;
import 'patch/pipeline.dart';

/// `patch`: the patch layer makes a draft from the source and the host's
/// baseline, never touching a key; this command then seals it as the file
/// devices take, signing it when the host trusts a key this machine has.
/// With `--withdraw` it seals a withdrawal of the host instead. An Android
/// build of several ABIs is a host per ABI: each gets its own patch.
Future<int> patchCommand(ArgResults args) async {
  RandomAccessFile? lock;
  PatchPipeline? pipeline;
  try {
    require(
      args.rest.length == 1 &&
          const ['android', 'ios'].contains(args.rest.single),
      'USAGE_ERROR',
      'Use patch android or patch ios',
    );
    // iOS patches compile Dart only, so every supported host makes them.
    final platform = args.rest.single;
    final requested = _requestedAbis(args, platform);

    requireSupportedHost(target: platform);
    final withdraw = args['withdraw'] == true;
    require(
      !withdraw ||
          !(args.wasParsed('target') ||
              args.wasParsed('assets') ||
              args.wasParsed('dart-define') ||
              args.wasParsed('dart-define-from-file')),
      'USAGE_ERROR',
      'patch --withdraw compiles nothing; drop --target, --assets and '
          'the defines.',
    );
    final defines = await readDefines(
      args.multiOption('dart-define-from-file'),
      args.multiOption('dart-define'),
      'PATCH_CONFIG_INVALID',
    );

    final project = p.absolute(
      args['project'] as String? ?? Directory.current.path,
    );
    final cache = managedCache(args['cache-dir'] as String?, project: project);
    await rejectLinks(cache);
    await Directory(cache).create(recursive: true);
    final commands = Commands(cache);
    final offline = args['offline'] == true;
    final config = await ProjectConfig.load(project);
    final flavor = args['flavor'] as String? ?? 'default';
    // The host this patch is for: by default the build this project builds.
    final versionCode =
        args['version-code'] as String? ?? await buildNumber(project);
    await rejectLinks(p.join(cache, 'doctor.lock'));
    lock = await File(p.join(cache, 'doctor.lock')).open(mode: FileMode.append);
    await lock.lock(FileLock.blockingExclusive);
    final sdk = await identify(
      await Directory(findFlutter(args['flutter-sdk'] as String?))
          .resolveSymbolicLinks(),
      commands,
    );
    require(
      sdk.root != p.join(cache, 'flutter', sdk.version),
      'CONFIG_INVALID',
      'Select the stock SDK',
    );
    trace('identify sdk');
    final baselines = patchBaselines(
      cache,
      args['baseline-store'] as String? ?? config.baselineStore,
      commands,
      offline: offline,
      inProject: args['baseline-store'] == null && config.baselinesInProject,
    );
    final fingerprint = args['fingerprint'] as String?;
    Future<ResolvedRelease> resolve(String abi) async {
      try {
        return await baselines.resolve(
          flavor,
          versionCode,
          abi: abi,
          expectedFingerprint: fingerprint,
          // A withdrawal compiles nothing: any Flutter version writes it.
          sdkRoot: withdraw ? null : sdk.root,
        );
      } on Failure catch (e) {
        // The baseline is sound; it is the SDK that is another one.
        if (e.code == 'BASELINE_INVALID' &&
            e.message.startsWith('Selected SDK')) {
          throw Failure(
            'PATCH_BASELINE_INCOMPATIBLE',
            'SDK differs from baseline: Flutter ${sdk.version} did not build '
                'this host',
          );
        }
        rethrow;
      }
    }

    final slots = await resolveSlots(
      platform,
      resolve,
      requested: requested,
      byFingerprint: fingerprint != null,
    );
    if (platform == 'android') {
      await checkSlotHosts(slots);
      slotWarnings(
        slots,
        whole: requested == null && fingerprint == null,
      ).forEach(stderr.writeln);
    }
    final abis = slots.keys.toList();
    final output = p.absolute(
      args['out'] as String? ??
          p.join(
            patchOutputsRoot(project),
            DateTime.now().microsecondsSinceEpoch.toString(),
          ),
    );
    if (withdraw) {
      final result = await patchEach(output, abis, (abi, out) async {
        final resolved = slots[abi]!;
        final policy = await hostPolicyOf(resolved);
        return writeWithdrawal(out, {
          'status': 'withdrawal_created',
          'scope': hostScope(policy, resolved.fingerprint),
          'patch_key': policy.patchKey,
          'platform': platform,
          'abi': abi,
          'strategy': resolved.strategy,
          'fingerprint': resolved.fingerprint,
        }, config);
      }, withdraw: true);
      stdout.writeln(jsonEncode({'command': 'patch', ...result}));
      return 0;
    }
    PatchRequest request(String abi, String output) => PatchRequest(
      project: project,
      fingerprint: fingerprint,
      flavor: flavor,

      output: output,

      // The compiler needs a module identity, not a publication sequence.
      moduleId: newModuleId(),
      minBuild: int.tryParse(versionCode) ?? -1,

      target: args.wasParsed('target') ? args['target'] as String : null,
      defines: defines,
      assets: (args['assets'] as List).cast<String>(),
      platform: platform,
      abi: abi,
      offline: offline,
    );
    String outputOf(String abi) =>
        abis.length == 1 ? output : p.join(output, abi);
    if (abis.length > 1) {
      await rejectLinks(output, what: 'Output path');
      require(
        await FileSystemEntity.type(output, followLinks: false) ==
            FileSystemEntityType.notFound,
        'PATCH_CONFIG_INVALID',
        'Use a new output directory',
      );
    }
    for (final abi in abis) {
      await request(abi, outputOf(abi)).validate();
    }
    // A patch uses the releases its host was built with, never newer ones,
    // but for a tools release the index replaces.
    final store = ArtifactStore(
      cache,
      Uri.parse(args['artifacts-url'] as String),
      Uri.parse(args['index-url'] as String),
      Downloads(offline: offline),
    );
    await store.selectBuilt(
      platform == 'android'
          ? releasesToSelect(slots)
          : builtWith(slots.values.single),
      sdk.version,
    );
    // An SO patch rebuilds with the engines of its hosts' packages, a
    // bytecode patch compiles with those of its hosts; an iOS patch needs
    // none.
    final engines = <AndroidAbi, Map<String, dynamic>>{
      if (platform == 'android')
        for (final abi in engineAbis(slots))
          abi: await store.obtain(abi.engineKind, sdk),
    };
    checkEnginesCompatible(engines);
    await store.obtain('tools', sdk);
    trace('artifacts');
    progress('toolchain');
    final managed = await EnvironmentBuilder(
      cache,
      commands,
      offline: offline,
    ).prepare(sdk, store, android: engines.isEmpty ? null : engines);
    trace('managed sdk');
    final patcher = pipeline = PatchPipeline(
      commands,
      sdk,
      managed,
      store.file(sdk, 'tools', 'flutter_patcher_tools-${sdk.version}.dill'),
      cache,
      baselines,
      engines: engines,
    );
    final result = await patchEach(
      output,
      abis,
      (abi, out) async => located(
        await patcher.patch(
          request(abi, out),
          slots[abi]!,
          seal: (dir, report) => sealOutput(dir, report, config),
        ),
      ),
    );
    final each = abis.length == 1
        ? {'': result}
        : {
            for (final e in (result['patches'] as Map).entries)
              '${e.key}: ': e.value as Map,
          };
    for (final patch in each.entries) {
      for (final warning in patch.value['warnings'] as List? ?? const []) {
        stderr.writeln(
          'WARNING: ${patch.key}${warning['code']}: ${warning['message']}',
        );
      }
    }
    stdout.writeln(jsonEncode({'command': 'patch', ...result}));
    return 0;
  } catch (error) {
    final failure = error is Failure
        ? error
        : unexpectedFailure('PATCH_FAILED', 'Patch', error);
    stderr.writeln(
      jsonEncode({
        'command': 'patch',
        'status': 'failed',
        'code': failure.code,
        'message': failure.message,
        if (failure is PatchFailure) 'details': failure.details,
      }),
    );
    return 2;
  } finally {
    // Leftovers go with a later run: never in place of this one's result.
    try {
      await pipeline?.rebuilds.finish();
    } on Object {
      // Ignored.
    }
    if (lock != null) {
      await lock.unlock();
      await lock.close();
    }
  }
}

/// The Android ABIs `--target-platform` narrows a patch to; null without
/// it. An iOS host takes none.
List<AndroidAbi>? _requestedAbis(ArgResults args, String platform) {
  final value = args['target-platform'] as String?;
  if (value == null) return null;
  require(
    platform == 'android',
    'PATCH_CONFIG_INVALID',
    '--target-platform is for Android patches; an iOS host is ios-arm64.',
  );
  try {
    return AndroidAbi.parseTargetPlatforms(value);
  } on Failure catch (e) {
    throw Failure('PATCH_CONFIG_INVALID', e.message);
  }
}

/// The release slots a patch is for, by ABI in canonical order, through
/// [resolve]. iOS has one. An Android patch is for every ABI slot archived
/// ([requested] narrows it, and each of those must be), or with a
/// fingerprint ([byFingerprint]) for the first slot of that host. No slot
/// fails as arm64-v8a's alone always did.
Future<Map<String, ResolvedRelease>> resolveSlots(
  String platform,
  Future<ResolvedRelease> Function(String abi) resolve, {
  List<AndroidAbi>? requested,
  bool byFingerprint = false,
}) async {
  if (platform == 'ios') return {'ios-arm64': await resolve('ios-arm64')};
  final slots = <String, ResolvedRelease>{};
  Failure? missing;
  for (final abi in requested ?? AndroidAbi.all) {
    try {
      slots[abi.name] = await resolve(abi.name);
    } on Failure catch (e) {
      final absent =
          e.code == 'BASELINE_NOT_FOUND' ||
          (byFingerprint && e.code == 'BASELINE_FINGERPRINT_MISMATCH');
      if (requested != null || !absent) rethrow;
      missing ??= e;
      continue;
    }
    // A fingerprint is one host's.
    if (byFingerprint && requested == null) break;
  }
  if (slots.isEmpty) throw missing!;
  return slots;
}

/// Each Android slot of [slots] must be the host of its own ABI: its host
/// policy says so ([policyOf]). A legacy baseline addressed by fingerprint
/// alone predates every ABI but arm64-v8a, so only that slot takes one.
Future<void> checkSlotHosts(
  Map<String, ResolvedRelease> slots, {
  Future<HostPolicy> Function(ResolvedRelease) policyOf = hostPolicyOf,
}) async {
  for (final MapEntry(key: abi, value: resolved) in slots.entries) {
    require(
      abi == AndroidAbi.arm64.name || resolved.format != 'legacy_fingerprint',
      'PATCH_BASELINE_INCOMPATIBLE',
      'No archived release-${resolved.slot}: a legacy baseline addressed by '
          'fingerprint is an arm64-v8a host.',
    );
    final policy = (await policyOf(resolved)).fields['abi'];
    require(
      policy == abi,
      'PATCH_BASELINE_INCOMPATIBLE',
      'The $abi release slot holds the host of $policy; rebuild the host.',
    );
  }
}

/// What an Android patch of [slots] warns of, as `WARNING: <code>: ...`
/// lines: a slot's package carrying an ABI that has no slot when the patch
/// is for every slot found ([whole]).
List<String> slotWarnings(
  Map<String, ResolvedRelease> slots, {
  required bool whole,
}) {
  final missing = {
    if (whole)
      for (final resolved in slots.values)
        for (final abi in HostPackage.of(resolved).abis)
          if (!slots.containsKey(abi.name)) abi.name,
  };
  return [
    if (missing.isNotEmpty)
      'WARNING: PATCH_PACKAGE_INCOMPLETE: the package of the '
          '${slots.keys.join(', ')} host${slots.length == 1 ? '' : 's'} also '
          'carries ${missing.join(', ')}, which has no archived release slot '
          'here; patching ${slots.keys.join(', ')} only.',
  ];
}

/// The Android ABIs whose engines a patch of [slots] uses, in canonical
/// order. An SO patch rebuilds its host's package whole, even when it is
/// for some of its hosts only, so it needs the engine of every ABI of the
/// package; a bytecode patch needs only its own ABI's, so this computer
/// need not have the gen_snapshot of a host it does not patch.
List<AndroidAbi> engineAbis(Map<String, ResolvedRelease> slots) {
  final used = {
    for (final MapEntry(key: abi, value: resolved) in slots.entries)
      ...resolved.strategy == 'so'
          ? HostPackage.of(resolved).abis
          : [AndroidAbi.of(abi)],
  };
  return [
    for (final abi in AndroidAbi.all)
      if (used.contains(abi)) abi,
  ];
}

/// The artifact releases [slots]' Android hosts were built with that their
/// patches use: tools, and the engine of each ABI of their packages. A
/// release a receipt records for an ABI its package lacks is left out. The
/// hosts must agree on every release they share.
Iterable<ArtifactRelease> releasesToSelect(Map<String, ResolvedRelease> slots) {
  final selected = <String, ArtifactRelease>{};
  for (final resolved in slots.values) {
    final kinds = {
      'tools',
      for (final abi in HostPackage.of(resolved).abis) abi.engineKind,
    };
    for (final release in builtWith(resolved)) {
      if (!kinds.contains(release.kind)) continue;
      final other = selected[release.kind];
      require(
        other == null ||
            (other.tag == release.tag &&
                other.manifestSha256 == release.manifestSha256),
        'PATCH_BASELINE_INCOMPATIBLE',
        'The hosts of ${slots.keys.join(' and ')} were built with different '
            '${release.kind} releases; patch each alone with '
            '--target-platform.',
      );
      selected[release.kind] = release;
    }
  }
  return selected.values;
}

/// Writes each ABI's patch (or withdrawal) with [one] into its output and
/// returns what to report. A host alone's output is [output] itself, as
/// always; several hosts' are `<output>/<abi>/` each, and [output] appears
/// only once every one of them succeeded.
Future<Map<String, Object?>> patchEach(
  String output,
  List<String> abis,
  Future<Map<String, Object?>> Function(String abi, String output) one, {
  bool withdraw = false,
}) async {
  if (abis.length == 1) return one(abis.single, output);
  await rejectLinks(output, what: 'Output path');
  require(
    await FileSystemEntity.type(output, followLinks: false) ==
        FileSystemEntityType.notFound,
    'PATCH_CONFIG_INVALID',
    'Use a new output directory',
  );
  final pending = temporaryName(output);
  final results = <String, Map<String, Object?>>{};
  try {
    await Directory(pending).create(recursive: true);
    for (final abi in abis) {
      try {
        results[abi] = await one(abi, p.join(pending, abi));
      } on PatchFailure catch (e) {
        throw PatchFailure(e.code, '$abi: ${e.message}', {
          ...e.details,
          'abi': abi,
        });
      } on Failure catch (e) {
        throw Failure(e.code, '$abi: ${e.message}');
      }
    }
    await rejectLinks(output, what: 'Output path');
    require(
      await FileSystemEntity.type(output, followLinks: false) ==
          FileSystemEntityType.notFound,
      'PATCH_CONFIG_INVALID',
      'Output appeared during compilation',
    );
    await Directory(pending).renameRetry(output);
  } catch (_) {
    if (await Directory(pending).exists()) {
      await Directory(pending).deleteRetry(recursive: true);
    }
    rethrow;
  }
  String moved(String path) => p.join(output, p.relative(path, from: pending));
  return {
    'status': withdraw ? 'withdrawals_created' : 'patches_created',
    'output': output,
    'patches': {
      for (final entry in results.entries)
        entry.key: {
          ...entry.value,
          for (final key in const ['output', 'file'])
            if (entry.value[key] case final String path) key: moved(path),
        },
    },
  };
}

/// The baselines `patch` reads: the cache under [cache] in front of the
/// project's store at [storeUri]. The cache is shared by every application
/// and a release slot names none, so the store decides whose host a slot is.
/// [offline] still reads a `file://` store, which needs no network; a remote
/// one is left out, and the cache then serves only what was last verified
/// against that store. [inProject] is the project's own store, named by no
/// setting: until a build creates it, the project has archived no host.
BaselineRepository patchBaselines(
  String cache,
  String storeUri,
  Commands commands, {
  required bool offline,
  bool inProject = false,
}) {
  final uri = Uri.parse(storeUri);
  final store = offline && uri.scheme != 'file'
      ? null
      : BaselineStore.open(uri, commands);
  return BaselineRepository(
    p.join(cache, 'baselines'),
    inProject && store is FileBaselineStore
        ? FileBaselineStore(store.root, inProject: true)
        : store,
    origin: storeUri,
  );
}

/// Seals the draft in [dir], or the withdrawal [report] is, numbered now, as
/// `<dir>/<fileName>`, signing it when the host trusts a key. A host that
/// trusts a key this machine lacks gets no file here: publish makes it on a
/// machine that has the key.
Future<Map<String, Object?>> sealOutput(
  String dir,
  Map<String, Object?> report,
  ProjectConfig config,
) async {
  final key = report['patch_key'] as String;
  final scope = Map<String, String>.from(report['scope'] as Map);
  final ring = key == '-' ? null : Keyring(key, command: config.signingCommand);
  if (ring != null && await ring.describe() == 'none') {
    return {
      'file': null,
      'notice':
          'This host accepts only files signed by its patch key, which this '
          'machine does not have: `flutter_patcher keys import` it here and '
          'patch again, or run `flutter_patcher publish --patch` with this '
          'output where it is.',
    };
  }
  final seq = sequenceNow();
  final bytes = await sealOutputFile(
    dir,
    scope['fingerprint']!,
    withdrawal: report['status'] == 'withdrawal_created',
    signer: await ring?.signer(),
    seq: seq,
  );
  final name = patchFileName(scope);
  await File(p.join(dir, name)).writeAsBytes(bytes, flush: true);
  return {
    'file': name,
    'seq': seq,
    'sealed_at': DateTime.fromMillisecondsSinceEpoch(
      seq * 1000,
      isUtc: true,
    ).toIso8601String(),
    'signed': ring != null,
  };
}

/// Writes the withdrawal [report] describes as the new output [output].
Future<Map<String, Object?>> writeWithdrawal(
  String output,
  Map<String, Object?> report,
  ProjectConfig config,
) async {
  await rejectLinks(output, what: 'Output path');
  require(
    await FileSystemEntity.type(output, followLinks: false) ==
        FileSystemEntityType.notFound,
    'PATCH_CONFIG_INVALID',
    '$output already exists',
  );
  final pending = temporaryName(output);
  await Directory(pending).create(recursive: true);
  await writeObject(p.join(pending, 'patch.json'), report);
  final sealed = await sealOutput(pending, report, config);
  await Directory(pending).renameRetry(output);
  return located({...report, 'output': output, ...sealed});
}

/// [result] with its file named by its full path.
Map<String, Object?> located(Map<String, Object?> result) => {
  ...result,
  if (result['file'] case final String name)
    'file': p.join(result['output'] as String, name),
};
