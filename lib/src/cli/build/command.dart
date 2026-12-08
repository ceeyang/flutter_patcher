import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:path/path.dart' as p;

import '../core.dart';
import '../crypto/ed25519.dart';
import '../sdk/abis.dart';
import '../sdk/android.dart';
import '../sdk/artifacts.dart';
import '../sdk/host.dart';
import '../sdk/environment.dart';
import '../baseline/repository.dart';
import '../baseline/store.dart';
import 'defines.dart';
import 'pipeline.dart';
import 'host_policy.dart';
import '../project.dart';

/// The platform and, for Android, the package `build` [args] names; an APK
/// and an app bundle are the same host.
(String, AndroidPackage) buildTarget(ArgResults args) =>
    switch (args.rest.firstOrNull) {
      'android' => ('android', AndroidPackage.apk),
      'appbundle' => ('android', AndroidPackage.appbundle),
      'ios' => ('ios', AndroidPackage.apk),
      _ => throw Failure(
        'USAGE_ERROR',
        'Use build android, build appbundle or build ios.',
      ),
    };

/// The Android ABIs `--target-platform` names, in canonical order; null
/// without it. iOS takes no target platform.
List<AndroidAbi>? targetAbis(ArgResults args) {
  final value = args['target-platform'] as String?;
  if (value == null) return null;
  require(
    buildTarget(args).$1 == 'android',
    'BUILD_CONFIG_INVALID',
    '--target-platform is for Android builds; an iOS host is ios-arm64.',
  );
  return AndroidAbi.parseTargetPlatforms(value);
}

/// What `build` [args] asks for in [project]: the host policy of its first
/// ABI (built from the project and options, or `--host-policy`), its other
/// ABIs ([BuildRequest.policies]) and inputs. Nothing slow runs.
Future<BuildRequest> buildRequestOf(
  ArgResults args, {
  required String project,
  required ProjectConfig config,
  List<String> flutterArgs = const [],
  Map<String, String> defines = const {},
}) async {
  final (platform, package) = buildTarget(args);
  final abis = targetAbis(args);
  final policy = args['host-policy'] == null
      ? await HostPolicy.of(
          project,
          config,
          platform: platform,
          applicationId: args['application-id'] as String?,
          versionCode: args['version-code'] as String?,
          flavor: args['flavor'] as String?,
          channel: args['channel'] as String?,
          strategy: args['strategy'] as String?,
          abi: abis?.first.name,
        )
      : HostPolicy.read(
          await File(args['host-policy'] as String).readAsString(),
        );
  require(
    abis == null || policy.fields['abi'] == abis.first.name,
    'BUILD_CONFIG_INVALID',
    'The host policy is for ${policy.fields['abi']}; --target-platform '
        'names ${abis?.first.targetPlatform} first.',
  );
  // The patch public key: what the host verifies envelopes with.
  final key = args['public-key'] == null
      ? policy.fields['fptc_key']!
      : (await File(args['public-key'] as String).readAsString()).trim();
  require(
    key == '-' || rawEd25519Key(key) != null,
    'BUILD_CONFIG_INVALID',
    '--public-key must hold a raw Ed25519 public key in base64, or -.',
  );
  return BuildRequest(
    project: project,
    output: p.absolute(
      args['out'] as String? ??
          p.join(
            project,
            '.dart_tool/flutter_patcher/releases',
            DateTime.now().microsecondsSinceEpoch.toString(),
          ),
    ),
    publicKey: key,
    hostPolicy: policy,
    abis: abis,
    target: args['target'] as String,
    flavor: args['flavor'] as String?,
    versionCode: args['version-code'] as String?,
    exportMethod: args['export-method'] as String?,
    url: config.url,
    defines: defines,
    flutterArgs: flutterArgs,
    treeShakeIcons: args.flag('tree-shake-icons'),
    obfuscate: args.flag('obfuscate'),
    package: package,
  );
}

Future<int> buildCommand(ArgResults args) async {
  RandomAccessFile? lock;
  try {
    final (platform, package) = buildTarget(args);
    // What the build was given is checked before anything slow starts.
    require(
      args.rest.length == 1,
      'BUILD_CONFIG_INVALID',
      'Unexpected argument: ${args.rest.skip(1).firstOrNull}.',
    );
    targetAbis(args);
    final flutterArgs = forwardedArgs(
      args,
      'BUILD_CONFIG_INVALID',
      platform: platform,
    );
    final defines = await readDefines(
      args.multiOption('dart-define-from-file'),
      args.multiOption('dart-define'),
      'BUILD_CONFIG_INVALID',
    );

    final host = requireSupportedHost(target: platform);
    // Apple ships the iOS toolchain (Xcode, codesign) for macOS only: no
    // other host builds one, whatever the project has.
    require(
      platform == 'android' || host.os == 'macos',
      'HOST_UNSUPPORTED',
      'build ios requires macOS with Xcode; patch ios runs on every host.',
    );

    // A --flutter-sdk that holds no SDK fails before anything is written.
    if (args['flutter-sdk'] case final String requested) findFlutter(requested);
    final project = p.absolute(
      args['project'] as String? ?? Directory.current.path,
    );
    final cache = managedCache(args['cache-dir'] as String?, project: project);
    await rejectLinks(cache);
    await Directory(cache).create(recursive: true);
    final commands = Commands(cache);
    final config = await ProjectConfig.load(project);
    final request = await buildRequestOf(
      args,
      project: project,
      config: config,
      flutterArgs: flutterArgs,
      defines: defines,
    );
    final policy = request.hostPolicy;
    // A bytecode patch calls the host's code by name; an SO patch replaces
    // libapp.so whole, so its names are its own.
    require(
      !args.flag('obfuscate') || policy.fields['strategy'] == 'so',
      'BUILD_CONFIG_INVALID',
      '--obfuscate is for SO hosts (--strategy so): a bytecode patch finds '
          'the code of the host by its names.',
    );
    require(
      request.platform == platform,
      'BUILD_CONFIG_INVALID',
      'The host policy ABI is for ${request.platform}; use build '
          '${request.platform == 'ios' ? 'ios' : 'android or build appbundle'}.',
    );
    await request.validate();
    final offline = args['offline'] == true;
    final baselineUri = Uri.parse(
      args['baseline-store'] as String? ?? config.baselineStore,
    );
    final baselineStore = BaselineStore.open(
      baselineUri,
      commands,
      offline: offline,
    );
    // build archives a host's first baseline, so a new file store starts here.
    if (baselineUri.scheme == 'file') {
      await FileBaselineStore.create(
        baselineUri.toFilePath(),
        inProject: args['baseline-store'] == null && config.baselinesInProject,
      );
    }
    await baselineStore.probe();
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
      'Select the stock Flutter SDK.',
    );
    var aapt = '';
    if (platform == 'android') {
      final android = await resolveAndroidSdk(commands, host, sdk.flutter);
      checkJavaHome(host);
      aapt = await selectAapt(android, host);
    }
    // Advice on the host being built, once the toolchain can build it: a
    // build that cannot start says only why.
    if (args['baseline-store'] == null && config.baselinesInProject) {
      stderr.writeln(
        'WARNING: BASELINE_STORE_LOCAL: this host\'s baseline is '
        'kept only in ${config.baselineStore}; every patch of the host needs '
        'it, so set baseline_store in ${ProjectConfig.file} to a durable store.',
      );
    }
    if (!policy.signed) {
      stderr.writeln(
        'WARNING: UNSIGNED: this host accepts patch files that are not '
        'signed, so whoever can hand the app a file can run code in it. To '
        'sign, set trust.enabled to true in ${ProjectConfig.file} (run '
        '`flutter_patcher init` first if it names no key) and build again.',
      );
    }
    final artifacts = ArtifactStore(
      cache,
      Uri.parse(args['artifacts-url'] as String),
      Uri.parse(args['index-url'] as String),
      Downloads(offline: offline),
    );
    // A new host uses the current releases; its baseline records them.
    await artifacts.selectCurrent(sdk.version);
    // Each ABI's engine, from one engine build, before any Gradle work.
    final engines = {
      for (final abi in request.abis)
        abi: await artifacts.obtain(abi.engineKind, sdk),
    };
    checkEnginesCompatible(engines);
    final engine = platform == 'ios'
        ? await artifacts.obtain('engine-ios', sdk)
        : engines.values.first;
    await artifacts.obtain('tools', sdk);
    final engineJars = {
      if (package == AndroidPackage.appbundle)
        for (final abi in request.abis)
          abi: artifacts.file(sdk, abi.engineKind, abi.engineJar),
    };
    final environment = EnvironmentBuilder(cache, commands, offline: offline);
    progress('toolchain');
    final managed = await (platform == 'ios'
        ? environment.prepare(sdk, artifacts, ios: engine)
        : environment.prepare(sdk, artifacts, android: engines));
    final pipeline = BuildPipeline(
      commands,
      sdk,
      managed,
      artifacts.file(sdk, 'tools', 'flutter_patcher_tools-${sdk.version}.dill'),
      cache,
      aapt,
      engine,
      BaselineRepository(
        p.join(cache, 'baselines'),
        baselineStore,
        origin: baselineUri.toString(),
      ),
      artifacts.selected,
      engines: engines,
      engineJars: engineJars,
    );
    final result = request.hostPolicy.fields['strategy'] == 'so'
        ? await pipeline.buildSo(request)
        : await pipeline.build(request);
    stdout.writeln(
      jsonEncode(
        await buildSummary(
          p.normalize(p.absolute(request.output)),
          result,
          policy,
        ),
      ),
    );
    return 0;
  } catch (error) {
    final failure = error is Failure
        ? error
        : unexpectedFailure('BUILD_FAILED', 'Build', error);
    stderr.writeln(
      jsonEncode({
        'command': 'build',
        'status': 'failed',
        'code': failure.code,
        'message': failure.message,
      }),
    );
    return 2;
  } finally {
    if (lock != null) {
      await lock.unlock();
      await lock.close();
    }
  }
}

/// What build tells the terminal: the app to install and the host it is,
/// or, for a package of several hosts, its ABIs and each host's
/// fingerprint. The whole report is build.json beside the app in [output].
Future<Map<String, Object?>> buildSummary(
  String output,
  Map<String, dynamic> result,
  HostPolicy policy,
) async {
  final app = await Directory(output)
      .list()
      .map((e) => e.path)
      .firstWhere(
        (path) => ['.apk', '.aab', '.ipa'].any(path.endsWith),
        orElse: () => '',
      );
  return {
    'command': 'build',
    'status': result['status'],
    'app': app,
    'application_id': policy.fields['application_id'],
    'version_code': policy.fields['version_code'],
    'strategy': policy.fields['strategy'],
    'signed': policy.signed,
    if (result['abis'] case final abis?) ...{
      'abis': abis,
      'fingerprints': result['host_fingerprints'],
    } else
      'fingerprint': result['fingerprint'],
    'report': p.join(output, 'build.json'),
  };
}
