import 'dart:io';

import 'package:archive/archive.dart';
import 'package:path/path.dart' as p;

import '../core.dart';
import '../baseline/manifest.dart';
import '../build/bootstrap.dart';
import '../build/defines.dart';
import '../build/host_policy.dart';
import '../build/outputs.dart';
import '../build/pipeline.dart';
import '../build/runtime_package.dart';
import '../sdk/abis.dart';
import '../sdk/android.dart';
import 'pipeline.dart';
import 'resources.dart';

/// One rebuild of an SO host's package for a patch run. Every host of the
/// package is patched from it: the first patch builds it, the others take
/// the same package. It keeps the package (and an obfuscated build's
/// symbols) in [dir], out of the project copy the next patch replaces.
class SoRebuild {
  SoRebuild(this.dir);
  final String dir;
  Future<String>? _apk;

  /// Where the rebuild's build put the symbols of an obfuscated package.
  String get symbols => p.join(dir, 'symbols');

  /// The digest of the Dart sources the rebuild compiled
  /// ([dartSourcesDigest]), read from its project copy right after the
  /// build: the next patch replaces that copy, and with it the depfile.
  /// Null when the build left no depfile to read.
  String? sources;

  /// The rebuilt package: [build]'s on the first call, the same one after.
  /// A build that failed is tried again.
  Future<String> apk(Future<String> Function() build) {
    final pending = _apk;
    if (pending != null) return pending;
    final started = _apk = _keep(build);
    started.then<void>(
      (_) {},
      onError: (Object _) {
        if (identical(_apk, started)) _apk = null;
      },
    );
    return started;
  }

  Future<String> _keep(Future<String> Function() build) async {
    // What a killed run left here is no part of this rebuild.
    await rejectLinks(dir);
    if (await Directory(dir).exists()) {
      await Directory(dir).deleteRetry(recursive: true);
    }
    final built = await build();
    await Directory(dir).create(recursive: true);
    final kept = p.join(dir, p.basename(built));
    try {
      await File(built).rename(kept);
    } on FileSystemException {
      await File(built).copy(kept);
    }
    return kept;
  }
}

/// The rebuilds of one patch run, by package ([HostPackage.key]), under
/// [root]; [finish] removes them.
class SoRebuilds {
  SoRebuilds(this.root);
  final String root;
  final _rebuilds = <String, SoRebuild>{};

  SoRebuild of(HostPackage package) => _rebuilds.putIfAbsent(
    package.key,
    () => SoRebuild(p.join(root, '${_rebuilds.length}')),
  );

  Future<void> finish() async {
    _rebuilds.clear();
    await rejectLinks(root);
    if (await Directory(root).exists()) {
      await Directory(root).deleteRetry(recursive: true);
    }
  }
}

/// Each other SO host of [package] must be what a rebuild reproduces: the
/// host of [policy] with its own ABI, built by Flutter [flutter] (engine
/// commit [engine]) with that ABI's engine release of [engines].
void checkSoPackage(
  HostPackage package,
  HostPolicy policy,
  String flutter,
  String engine,
  Map<AndroidAbi, Map<String, dynamic>> engines,
) {
  for (final abi in package.abis) {
    if (abi.name == policy.fields['abi']) continue;
    final buildId = engines[abi]?['build_id'];
    require(
      buildId is String &&
          soFingerprint(
                flutter,
                engine,
                buildId,
                policy.withAbi(abi.name).digest,
              ) ==
              package.fingerprints[abi],
      'PATCH_BASELINE_INCOMPATIBLE',
      'The ${abi.name} host of this package is not the one its '
          '${abi.engineKind} release and host policy make; rebuild the host.',
    );
  }
}

/// An SO host's patch: the host's package rebuilt from the changed sources
/// with the same engines, flavor, versionCode, host policies and generated
/// entry, every ABI of it (so each libapp.so is reproduced as the host's).
/// It ships the slot's ABI's rebuilt libapp.so; the package's flutter assets
/// are the bundle the shared resource step compares with the release.
class LibappProducer implements CodeProducer {
  LibappProducer(this.run);
  final PatchRun run;
  late final HostPolicy policy;
  late final HostPackage package;
  late final BuildPipeline builder;

  PatchPipeline get _p => run.pipeline;

  @override
  Future<void> prepare() async {
    final resolved = run.resolved;
    // The engine of the slot's own ABI made its release (and fingerprint).
    final engine = _p.engines[AndroidAbi.of(resolved.abi)];
    require(
      resolved.compile['flutter_version'] == _p.sdk.version &&
          resolved.compile['engine_commit'] == _p.sdk.engine &&
          resolved.buildId == engine?['build_id'],
      'PATCH_BASELINE_INCOMPATIBLE',
      'SDK or engine build differs from the release',
    );
    policy = HostPolicy.parse(
      await File(p.join(resolved.releaseRoot, 'host_policy.json'))
          .readAsString(),
    );
    require(
      policy.fields['abi'] == resolved.abi,
      'PATCH_BASELINE_INCOMPATIBLE',
      'release-${resolved.slot} has the host policy of '
          '${policy.fields['abi']}.',
    );
    package = HostPackage.of(resolved);
    for (final abi in package.abis) {
      require(
        _p.engines.containsKey(abi),
        'ENGINE_ARTIFACT_MISSING',
        'Flutter ${_p.sdk.version} has no published ${abi.engineKind} '
            'release.',
      );
    }
    checkSoPackage(package, policy, _p.sdk.version, _p.sdk.engine, _p.engines);
    final android = await resolveAndroidSdk(
      _p.commands,
      _p.sdk.host,
      _p.sdk.flutter,
    );
    checkJavaHome(_p.sdk.host);
    builder = BuildPipeline(
      _p.commands,
      _p.sdk,
      _p.managed,
      _p.tool,
      _p.cache,
      await selectAapt(android, _p.sdk.host),
      _p.engines[package.abis.first]!,
      _p.baselines,
      {for (final release in builtWith(resolved)) release.kind: release},
      engines: {for (final abi in package.abis) abi: _p.engines[abi]!},
    );
  }

  /// A rebuilt libapp.so carries every Dart change, of any package.
  @override
  Future<void> inputs(bool dependencyChanged) async {}

  @override
  Future<PatchCode> produce() async {
    final req = run.req, work = run.work, receipt = run.receipt;
    final step = builder.runner(
      work,
      () => run.phase,
      compile: 'PATCH_COMPILE_FAILED',
      asset: 'PATCH_ASSET_INVALID',
    );
    run.phase = 'apk';
    final abi = AndroidAbi.of(policy.fields['abi']!);
    // Each host of the package has the slot's policy with its own ABI, as
    // the build gave them ([BuildRequest.policies]).
    final policies = {
      for (final each in package.abis)
        each: each == abi ? policy : policy.withAbi(each.name),
    };
    final request = BuildRequest(
      project: run.project,
      output: p.join(work, 'unused'),
      publicKey: receipt['public_key'] as String,
      target: run.target,
      flavor: req.flavor == 'default' ? null : req.flavor,
      versionCode: req.minBuild.toString(),
      hostPolicy: policies[package.abis.first]!,
      abis: package.abis,
    );
    final host = p.join(work, 'host');
    final dirs = package.abis.length == 1
        ? {abi: host}
        : {for (final each in package.abis) each: p.join(host, each.name)};
    for (final dir in dirs.values) {
      await Directory(dir).create(recursive: true);
    }
    final trust = await builder.writeHostTrust(
      run.project,
      dirs,
      policies,
      package.fingerprints,
    );
    final rebuild = _p.rebuilds.of(package);
    final apk = await rebuild.apk(() async {
      // Where the host's build wrote it: under the directory pub resolves
      // the project from, which is above a workspace member.
      final target = await writeBootstrapEntry(
        p.dirname(p.dirname(run.config)),
        bootstrapSource(
          run.app,
          run.target.substring(4),
          {
            for (final each in package.abis)
              each.name: package.fingerprints[each]!,
          },
          receipt['public_key'] as String,
          modules: false,
        ),
      );
      final built = await builder.assembleAndroid(
        step,
        run.project,
        request,
        target,
        const [],
        run.inputs,
      );
      rebuild.sources = await dartSourcesDigest(run.project, run.config);
      if (run.inputs.obfuscate) {
        await copySymbols(BuildInputs.symbolsDir(run.project), rebuild.symbols);
      }
      return built;
    });
    run.phase = 'verify-apk';
    final info = (await builder.verifyPackage(apk, dirs, request, trust))[abi]!;
    // Equal bytes are the host's code. Different bytes are too when the
    // rebuild compiled the host's own sources with the host's own defines:
    // libapp.so names the directory it was built in, so another user, cache
    // or computer never rebuilds the same bytes. Every host of the package
    // recorded the digest of the one compile that built them all.
    if (info['libapp_sha256'] != receipt['libapp_sha256'] &&
        !(run.patch.report == null &&
            recordedDartSources(receipt, rebuild.sources))) {
      run.facts.changed.add('libapp.so');
    }
    run.phase = 'bundle';
    final bundle = p.join(work, 'flutter_assets');
    const prefix = 'assets/flutter_assets/';
    for (final file in ZipDecoder().decodeBytes(
      await File(apk).readAsBytes(),
    )) {
      if (!file.isFile || !file.name.startsWith(prefix)) continue;
      final key = file.name.substring(prefix.length);
      assetKey(key);
      final out = File(p.join(bundle, key));
      await out.parent.create(recursive: true);
      await out.writeAsBytes(file.content as List<int>);
    }
    final hostFiles = (receipt['resources'] as Map?)?['files'] as Map?;
    return PatchCode(
      kind: 'libapp',
      file: p.join(dirs[abi]!, 'libapp.so'),
      bundle: bundle,

      fonts: (payload) => payload.collectFonts(
        const [],
        hostFiles: hostFiles ?? const {},
        wholeFamilies: true,
      ),
      symbols: run.inputs.obfuscate ? rebuild.symbols : null,
    );
  }
}
