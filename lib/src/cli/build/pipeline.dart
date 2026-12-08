import 'dart:io';

import 'package:path/path.dart' as p;

import 'pins.dart';

import 'package:yaml/yaml.dart';

import '../core.dart';
import '../run_work.dart';
import '../sdk/abis.dart';
import '../sdk/android.dart';
import '../sdk/artifacts.dart';
import '../sdk/environment.dart';
import '../sdk/package_inputs.dart';
import '../baseline/manifest.dart';
import '../baseline/repository.dart';
import 'workspace.dart';
import 'line_endings.dart';
import 'bootstrap.dart';
import 'defines.dart';
import 'runtime_package.dart';
import 'outputs.dart';
import 'host_policy.dart';
import 'ios.dart';
import 'virtual_paths.dart';

import 'dart:convert';

/// The failure of a `flutter build` whose [output] says it cannot subset
/// icon fonts, naming the first places that build IconData at run time,
/// relative to the [project] it ran in; null for any other output.
Failure? dynamicIconFailure(
  String output, {
  required String evidence,
  String? project,
}) {
  String site(String line) {
    final match = RegExp(r'^(file:\S+?)((?::\d+)*)$').firstMatch(line);
    if (project == null || match == null) return line;
    final path = p.fromUri(Uri.parse(match[1]!));
    return p.isWithin(project, path)
        ? '${p.posix.joinAll(p.split(p.relative(path, from: project)))}'
              '${match[2]}'
        : line;
  }

  final lines = output.split('\n').map((line) => line.trim()).toList();
  final at = lines.indexWhere(
    (line) => line.contains('cannot tree shake icons fonts'),
  );
  if (at < 0) return null;
  final sites = [
    for (final line in lines.skip(at + 1).takeWhile((l) => l.startsWith('- ')))
      site(line.substring(2)),
  ];
  return Failure(
    'BUILD_STEP_FAILED',
    'flutter build cannot subset the icon fonts: code builds IconData at run '
        'time${sites.isEmpty ? '' : ' (${sites.take(3).join(', ')}'
                  '${sites.length > 3 ? ' and ${sites.length - 3} more' : ''})'}. '
        'Use constant IconData, or build the host with --no-tree-shake-icons; '
        'its patches follow it. Evidence: $evidence',
  );
}

/// The `flutter build` options a bytecode host compiles with: its dynamic
/// interface, the front end's dump of it ([hostDump]) and, given [trace],
/// gen_snapshot's precompiler trace. A package of several ABIs has
/// flutter_tools write one trace per ABI instead (`code-size-directory`).
List<String> hostCompileOptions(
  String iface,
  String hostDump, {
  String? trace,
}) => [
  '--extra-front-end-options=--dynamic-interface=$iface,'
      '--dump-detailed-dynamic-interface=$hostDump',
  // Kept whole, the pinned packages' calls are no longer known to have
  // one target; gen_snapshot compiles each as a check for that target
  // and a direct call.
  '--extra-gen-snapshot-options='
      '${trace == null ? '' : '--trace-precompiler-to=$trace,'}'
      '--guard_single_target_calls,--lazy_dyn_module_tearoffs',
];

/// The receipt's record of the artifact [releases] a package of [abis] was
/// built with, by kind. The engine of an ABI the package does not carry,
/// never obtained, is no part of it; an iOS host (no [abis]) lists arm64's,
/// as it always did.
Map<String, Map<String, String>> builtArtifacts(
  Iterable<ArtifactRelease> releases,
  List<AndroidAbi> abis,
) => {
  for (final release in releases)
    if (AndroidAbi.ofEngineKind(release.kind) case final abi
        when abi == null ||
            abis.contains(abi) ||
            (abi == AndroidAbi.arm64 && abis.isEmpty))
      release.kind: release.toJson(),
};

/// The receipt keys of each host of a package of several (by ABI, with
/// their [fingerprints]): the package's ABIs in canonical order and each
/// host's fingerprint. A host alone has none, as hosts always had.
Map<String, Object?> packageReceipt(Map<AndroidAbi, String> fingerprints) {
  if (fingerprints.length < 2) return const {};
  final abis = [
    for (final abi in AndroidAbi.all)
      if (fingerprints.containsKey(abi)) abi,
  ];
  return {
    'package_abis': [for (final abi in abis) abi.name],
    'host_fingerprints': {for (final abi in abis) abi.name: fingerprints[abi]},
  };
}

/// The report of a build of [hosts], each host's by ABI in canonical
/// order: a host alone has its own, as always; a package of several has
/// what they share, their fingerprints and each one's report.
Map<String, dynamic> packageReport(Map<String, Map<String, dynamic>> hosts) {
  if (hosts.length == 1) return hosts.values.single;
  final first = hosts.values.first;
  return {
    'status': first['status'],
    if (first.containsKey('strategy')) 'strategy': first['strategy'],
    'abis': hosts.keys.toList(),
    for (final key in ['application_id', 'version_code', 'apk_sha256'])
      key: first[key],
    'host_fingerprints': {
      for (final host in hosts.entries) host.key: host.value['fingerprint'],
    },
    'hosts': hosts,
    'device_verified': false,
  };
}

class BuildRequest {
  final String project, output, publicKey;
  final String target;
  final String? flavor, versionCode, exportMethod;

  /// The policy of the first host: of [abis]' first, or the iOS host.
  final HostPolicy hostPolicy;

  /// The Android ABIs the package carries, in canonical order, each its own
  /// host ([policies]); by default the host policy's. None for iOS.
  final List<AndroidAbi> abis;

  /// Each Android host's policy: [hostPolicy] for the first ABI, the same
  /// with its own ABI for each other.
  Map<AndroidAbi, HostPolicy> get policies => {
    for (final abi in abis)
      abi: abi == abis.first ? hostPolicy : hostPolicy.withAbi(abi.name),
  };

  /// Where the host downloads patches; recorded in its host trust.
  final String? url;

  /// The user's defines, and `flutter build` options passed on to it.
  final Map<String, String> defines;
  final List<String> flutterArgs;

  /// False with `--no-tree-shake-icons` ([BuildInputs.treeShakeIcons]).
  final bool treeShakeIcons;

  /// True with `--obfuscate` ([BuildInputs.obfuscate]).
  final bool obfuscate;

  /// What an Android host is packaged as; the host is the same either way.
  final AndroidPackage package;

  /// `android` or `ios`, from the host policy's ABI.
  String get platform => platformOfAbi[hostPolicy.fields['abi']]!;

  BuildRequest({
    required this.project,
    required this.output,
    required this.publicKey,
    required this.hostPolicy,
    this.target = 'lib/main.dart',
    this.flavor,
    this.versionCode,
    this.exportMethod,
    this.url,
    this.defines = const {},
    this.flutterArgs = const [],
    this.treeShakeIcons = true,
    this.obfuscate = false,
    this.package = AndroidPackage.apk,
    List<AndroidAbi>? abis,
  }) : abis =
           abis ??
           (platformOfAbi[hostPolicy.fields['abi']] == 'android'
               ? [AndroidAbi.of(hostPolicy.fields['abi']!)]
               : const []);
  Future<void> validate() async {
    require(
      target.startsWith('lib/') &&
          !target.split('/').contains('..') &&
          !target.contains('\\') &&
          await File(p.join(project, target)).exists(),
      'BUILD_CONFIG_INVALID',
      'Target must be a Dart entry under lib/.',
    );
    require(
      flavor == null || RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(flavor!),
      'BUILD_CONFIG_INVALID',
      'Invalid flavor.',
    );
    require(
      versionCode == null || RegExp(r'^[0-9]+$').hasMatch(versionCode!),
      'BUILD_CONFIG_INVALID',
      'Invalid versionCode.',
    );
    require(
      exportMethod == null ||
          (platform == 'ios' && iosExportMethods.contains(exportMethod)),
      'BUILD_CONFIG_INVALID',
      '--export-method applies to iOS builds: ${iosExportMethods.join(', ')}.',
    );
    require(
      hostPolicy.fields['fptc_key'] == publicKey &&
          hostPolicy.fields['flavor'] == (flavor ?? 'default') &&
          (versionCode == null ||
              hostPolicy.fields['version_code'] == versionCode),
      'BUILD_CONFIG_INVALID',
      'Host policy differs from build inputs.',
    );
    final canonical = [
      for (final abi in AndroidAbi.all)
        if (abis.contains(abi)) abi,
    ];
    require(
      platform == 'android'
          ? abis.isNotEmpty &&
                abis.first.name == hostPolicy.fields['abi'] &&
                canonical.length == abis.length &&
                [for (var i = 0; i < abis.length; i++) canonical[i] == abis[i]]
                    .every((same) => same)
          : abis.isEmpty,
      'BUILD_CONFIG_INVALID',
      platform == 'android'
          ? 'The ABIs of an Android build are distinct, in the order '
                '${AndroidAbi.all.map((abi) => abi.name).join(', ')}, the '
                'first that of its host policy.'
          : 'An iOS build has no Android ABIs.',
    );
    await rejectLinks(output, what: 'Output path');
    require(
      !await FileSystemEntity.isDirectory(output) &&
          !await File(output).exists(),
      'BUILD_CONFIG_INVALID',
      'Use a new output directory.',
    );
  }
}

class BuildPipeline {
  final Commands commands;
  final SdkIdentity sdk;
  final String managed, tool, cache, aapt;

  /// The engine of the first host (iOS, or a request's first ABI); every
  /// engine of one build has its capabilities ([checkEnginesCompatible]).
  final Map<String, dynamic> engine;
  final BaselineRepository baselines;
  final EnvironmentBuilder environment;

  /// The artifact releases this host is built with; its release records
  /// them, so every patch of it uses the same ones.
  final Map<String, ArtifactRelease> releases;

  /// Each Android ABI's engine release manifest, and its jar, for the
  /// engine symbols an app bundle carries ([writeEngineSymbols]).
  final Map<AndroidAbi, Map<String, dynamic>> engines;
  final Map<AndroidAbi, String> engineJars;
  BuildPipeline(
    this.commands,
    this.sdk,
    this.managed,
    this.tool,
    this.cache,
    this.aapt,
    this.engine,
    this.baselines,
    this.releases, {
    this.engines = const {},
    this.engineJars = const {},
  }) : environment = EnvironmentBuilder(cache, commands);

  /// Release receipt fields naming what [request]'s hosts were built with
  /// ([builtArtifacts]).
  Map<String, Object?> _built(BuildRequest request) => {
    'artifacts': builtArtifacts(releases.values, request.abis),
    // What a patch may rely on at boot.
    'engine_capabilities': engine['capabilities'],
  };

  /// The engine release of each of [request]'s ABIs.
  Map<AndroidAbi, Map<String, dynamic>> _enginesOf(BuildRequest request) => {
    for (final abi in request.abis)
      abi:
          engines[abi] ??
          (throw Failure(
            'ENGINE_ARTIFACT_MISSING',
            'Flutter ${sdk.version} has no published ${abi.engineKind} '
                'release.',
          )),
  };

  /// What [request]'s host, built in the copy [project], compiles with.
  Future<BuildInputs> inputsOf(BuildRequest request, String project) async =>
      BuildInputs.of(
        target: request.target,
        defines: request.defines,
        flutterArgs: request.flutterArgs,
        treeShakeIcons: request.treeShakeIcons,
        obfuscate: request.obfuscate,
        sdk: await sdkDefines(managed),
        flavor: request.flavor,
        buildName: await buildName(project),
        buildNumber: request.hostPolicy.fields['version_code']!,
      );

  Future<Map<String, dynamic>> build(BuildRequest request) async {
    await request.validate();
    _requireOutsideSdk(request.output);
    // The build command holds the cache lock: no other build is alive.
    final work = await RunWork.create(
      p.join(cache, 'builds', 'run'),
      exclusive: true,
    );
    require(
      !work.contains(',') && !work.contains('\n'),
      'BUILD_CONFIG_INVALID',
      'Build paths cannot contain commas/newlines.',
    );
    final workspace = BuildWorkspace(work);
    var phase = 'prepare';
    final run = runner(work, () => phase);

    Future<void> call(List<String> args) async {
      await run(sdk.dart, [tool, ...args]);
    }

    try {
      final usage = await run(sdk.dart, [tool, '--help']);
      require(
        [
          'inspect-build',
          'compile-baseline',
          'extract-surface',
          'merge-interface',
          '--out-details',
        ].every(usage.contains),
        'TOOLS_VERSION_UNSUPPORTED',
        'CI tools with build inspection are required.',
      );
      // Older tools cannot read back virtual source URIs; they keep the
      // path-dependent baseline kernel.
      final virtualTool = usage.contains('--filesystem-root');
      VirtualPackages? virtual;
      final project = await workspace.copyPackage(
        request.project,
        application: true,
      );
      final crlf = await crlfDartSources(project);
      final inputs = await inputsOf(request, project);
      final pubspec = loadYaml(
        await File(p.join(project, 'pubspec.yaml')).readAsString(),
      ) as Map;
      final package = pubspec['name'] as String;
      phase = 'pub-get';
      await run(sdk.host.flutterLauncher(managed), [
        '--suppress-analytics',
        'pub',
        'get',
        '--enforce-lockfile',
      ], cwd: project);
      final packages = p.join(
        workspace.resolution,
        '.dart_tool/package_config.json',
      );
      final config = await readObject(packages);
      // A whole-tier patch carries every free package, so the host interface
      // covers what they use, not only what the application itself does.
      final pins = await computePackagePins(
        packages,
        package,
        platform: request.platform,
      );
      // The patch runtime itself is no patch API.
      final whole = pins.pinned.keys.toSet().difference({
        ...pins.offPlatform,
        'flutter_patcher',
        'dynamic_modules',
      });
      final plugins = (config['packages'] as List).where(
        (r) => r['name'] == 'flutter_patcher',
      );
      require(
        plugins.length == 1,
        'BUILD_BOOTSTRAP_UNAVAILABLE',
        'The application must depend on flutter_patcher to build a bytecode release.',
      );
      final pluginRoot = File(packages).uri
          .resolve(plugins.single['rootUri'] as String)
          .toFilePath();
      require(
        await File(p.join(pluginRoot, 'lib/src/patch_bootstrap.dart')).exists(),
        'BUILD_BOOTSTRAP_UNAVAILABLE',
        'The flutter_patcher dependency has no PatchBootstrap; use a version with bytecode support.',
      );
      await installRuntimePackage(
        packages,
        package,
        request.target.substring(4),
      );
      final platform = environment.sdkInput(
        sdk,
        managed,
        'bin/cache/artifacts/engine/common/flutter_patched_sdk_product/platform_strong.dill',
      );
      final frontend = environment.sdkInput(
        sdk,
        managed,
        sdk.host.toolchain('frontend_server_aot.dart.snapshot'),
      );
      final baseline = p.join(work, 'baseline');
      await Directory(baseline).create();
      final analysis = p.join(work, 'analysis.dill');
      const entry = 'package:dynamic_modules/host.dart';
      Future<void> compile(
        String output, {
        String? iface,
        String? dump,
        bool linked = false,
      }) async {
        if (!linked) {
          await run(sdk.dart, [
            tool,
            'compile-baseline',
            '--platform',
            platform,
            '--target',
            'flutter',
            '--no-aot',
            '--no-tfa',
            '--no-link-platform',
            ...defineArgs(inputs.compileDefines),
            if (virtual != null) ...virtual.compilerArgs,
            '--packages',
            virtual?.packagesUri ?? packages,
            if (iface != null) ...['--dynamic-interface', iface],
            if (dump != null) ...['--dump-detailed-dynamic-interface', dump],
            '--output',
            output,
            entry,
          ], cwd: project);
          return;
        }
        await run(sdk.dartAotRuntime, [
          frontend,
          '--sdk-root',
          '${p.dirname(platform)}/',
          '--target',
          'flutter',
          '--no-aot',
          '--no-tfa',
          linked ? '--link-platform' : '--no-link-platform',
          ...defineArgs(inputs.compileDefines),
          '--packages',
          packages,
          if (iface != null) ...['--dynamic-interface', iface],
          if (dump != null) ...['--dump-detailed-dynamic-interface', dump],
          '--output-dill',
          output,
          entry,
        ], cwd: project);
      }

      phase = 'analysis';
      await compile(analysis, linked: true);
      final refs = p.join(work, 'referenced.yaml'),
          trimRefs = p.join(work, 'referenced-trim.yaml'),
          protocol = p.join(work, 'protocol.yaml');
      await call([
        'extract-surface',
        '--dill',
        analysis,
        '--own',
        package,
        if (pins.free.isNotEmpty && usage.contains('--scan')) ...[
          '--scan',
          (pins.free.toList()..sort()).join(','),
        ],
        '--pinned',
        (whole.toList()..sort()).join(','),
        '--out-iface',
        refs,
        '--out-trim-iface',
        trimRefs,
      ]);
      await call([
        'gen-protocol-interface',
        '--dill',
        analysis,
        '--out',
        protocol,
      ]);
      final iface = p.join(baseline, 'dynamic_interface.yaml');
      phase = 'interface';
      final privates = p.join(work, 'platform-privates.yaml');
      await call([
        'gen-platform-privates',
        '--platform',
        platform,
        '--out',
        privates,
      ]);
      await call([
        'merge-interface',
        '--dill',
        analysis,
        '--iface',
        refs,
        '--trim-iface',
        trimRefs,
        '--protocol',
        protocol,
        '--mode',
        'whole',
        '--platform-privates',
        privates,
        '--out-iface',
        iface,
        '--out-trim-iface',
        p.join(work, 'trim_interface.yaml'),
        '--out-details',
        p.join(baseline, 'interface_detailed.json'),
      ]);
      await validateDetails(baseline, await hashFile(iface));
      phase = 'baseline-kernel';
      if (virtualTool) {
        virtual = await VirtualPackages.write(packages, [
          p.absolute(work),
          p.absolute(cache),
        ]);
      }
      await compile(
        p.join(baseline, 'app.dill'),
        iface: iface,
        dump: p.join(baseline, 'compiler_interface.json'),
      );
      await call([
        'inspect-build',
        if (virtual != null) ...virtual.compilerArgs,
        '--dill',
        p.join(baseline, 'app.dill'),
        '--packages',
        packages,
        '--out',
        baseline,
        '--compiler-interface',
        p.join(baseline, 'compiler_interface.json'),
      ]);
      final dillHash = await hashFile(p.join(baseline, 'app.dill')),
          ifaceHash = await hashFile(iface);
      final ios = request.platform == 'ios';
      // Each host the package carries, by ABI. A host alone keeps the
      // baseline directory, as always; several each have a copy of it.
      final engines = _enginesOf(request), policies = request.policies;
      _Host hostOf(AndroidAbi? abi, HostPolicy policy) => _Host(
        policy,
        fingerprint(
          dillHash,
          sdk.engine,
          ifaceHash,
          sdk.version,
          hostPolicyHash: policy.digest,
        ),
        abi != null && request.abis.length > 1
            ? p.join(work, 'baseline-${abi.name}')
            : baseline,
        abi == null ? engine : engines[abi]!,
        android: abi,
      );
      final hosts = ios
          ? [hostOf(null, request.hostPolicy)]
          : [for (final abi in request.abis) hostOf(abi, policies[abi]!)];
      for (final host in hosts) {
        await Directory(host.dir).create(recursive: true);
      }
      // Capture user/plugin sources before injecting generated native policy.
      // The latter has its own fingerprint/APK binding, not a source-file input
      // that the unchanged application must reproduce when preparing a patch.
      final sourceInputs = await packageInputs(packages, application: package);
      final pluginDigests = await pluginSources(packages);
      final hostTrust = ios
          ? {
              hosts.single.abi: await writeIosHostTrust(
                project,
                baseline,
                request.hostPolicy,
                hosts.single.identity,
                url: request.url,
              ),
            }
          : {
              for (final trust in (await writeHostTrust(
                project,
                {for (final host in hosts) host.android!: host.dir},
                policies,
                {for (final host in hosts) host.android!: host.identity},
                url: request.url,
              )).entries)
                trust.key.name: trust.value,
            };
      final target = await writeBootstrapEntry(
        workspace.resolution,
        bootstrapSource(package, request.target.substring(4), {
          for (final host in hosts) host.abi: host.identity,
        }, request.publicKey),
      );
      phase = 'runtime-dependency';
      await addRuntimeDependency(
        project,
        workspace.resolution,
        (arguments) => run(sdk.host.flutterLauncher(managed), [
          '--suppress-analytics',
          'pub',
          ...arguments,
        ], cwd: project),
      );
      phase = ios ? 'ipa' : request.package.command;
      final hostDump = p.join(work, 'host_compiler_interface.json');
      // One gen_snapshot run is traced here; flutter_tools traces each of
      // several into its code-size directory, as trace.<abi>.json.
      final codeSize = hosts.length > 1 ? p.join(work, 'code-size') : null;
      if (codeSize != null) await Directory(codeSize).create();
      String traceOf(_Host host) => codeSize == null
          ? p.join(work, 'precompiler-trace.json')
          : p.join(codeSize, 'trace.${host.abi}.json');
      final extra = hostCompileOptions(
        iface,
        hostDump,
        trace: codeSize == null ? traceOf(hosts.single) : null,
      );
      final apk = ios
          ? await assembleIpa(
              run,
              sdk.host.flutterLauncher(managed),
              project,
              request,
              target,
              extra,
              inputs,
            )
          : await assembleAndroid(
              run,
              project,
              request,
              target,
              extra,
              inputs,
              codeSizeDirectory: codeSize,
            );
      phase = ios ? 'verify-ipa' : 'verify-${request.package.command}';
      final Map<String, Map<String, dynamic>> apkInfo = ios
          ? {
              hosts.single.abi: _bind(
                await verifyBuildIpa(
                  commands,
                  apk,
                  project,
                  baseline,
                  managed,
                  expectedHostTrust: hostTrust[hosts.single.abi]!,
                ),
                request,
              ),
            }
          : {
              for (final info in (await verifyPackage(
                apk,
                {for (final host in hosts) host.android!: host.dir},
                request,
                {for (final host in hosts) host.android!: hostTrust[host.abi]!},
              )).entries)
                info.key.name: info.value,
            };
      final packageKeys = packageReceipt({
        for (final host in hosts) ?host.android: host.identity,
      });
      final buildInputs = hostBuildInputs(
        hosts.map((host) => host.abi),
        inputs,
        pluginDigests,
      );
      final receipts = <String, Map<String, dynamic>>{};
      for (final host in hosts) {
        final dir = host.dir;
        if (dir != baseline) await _copyFiles(baseline, dir);
        await call([
          'inspect-build',
          if (virtual != null) ...virtual.compilerArgs,
          '--dill',
          p.join(dir, 'app.dill'),
          '--packages',
          packages,
          '--out',
          dir,
          '--trace',
          traceOf(host),
          '--compiler-interface',
          hostDump,
        ]);
        final kernel = await readObject(p.join(dir, 'kernel_receipt.json'));
        // Preserve the actual host compiler's authoritative expanded interface.
        await File(hostDump).copy(p.join(dir, 'compiler_interface.json'));
        // Patches read only package names from it; the virtual copy keeps
        // per-run work paths out of the archived baseline.
        await File(virtual?.path ?? packages)
            .copy(p.join(dir, 'package_config.json'));
        final receipt = receipts[host.abi] = <String, dynamic>{
          ...apkInfo[host.abi]!,
          ...kernel,
          'schema': 1,
          'host_policy_sha256': host.policy.digest,
          'runtime_bootstrap': true,
          'module_identity': 1,
          'interface_sha256': await hashFile(iface),
          'fingerprint': host.identity,
          'public_key': request.publicKey,
          'package_inputs': sourceInputs,
          'pinned_packages': pins.pinned,
          'off_platform_packages': pins.offPlatform.toList()..sort(),
          'build_inputs': buildInputs[host.abi],
          ..._built(request),
          'build_host': {'os': sdk.host.os, 'arch': sdk.host.arch},
          'crlf_dart_sources': crlf,
          ...packageKeys,
        };
        await writeObject(p.join(dir, 'build_receipt.json'), receipt);
      }
      await workspace.verifyOriginals();
      final platformSha256 = await hashFile(platform);
      phase = 'archive';
      final reports = <String, Map<String, dynamic>>{};
      for (final host in hosts) {
        final metadata = <String, dynamic>{
          'schema': 3,
          'host_policy_sha256': host.policy.digest,
          'flutter_version': sdk.version,
          'engine_commit': sdk.engine,
          'build_id': host.engine['build_id'],
          'runtime_bootstrap': true,
          'platform': {
            'path': 'bin/cache/artifacts/engine/common/flutter_patched_sdk_product/platform_strong.dill',
            'sha256': platformSha256,
          },
        };
        final archived = await baselines.save(
          host.dir,
          metadata,
          flavor: request.flavor ?? 'default',
          versionCode: apkInfo[host.abi]!['version_code'] as String,
          abi: host.abi,
        );
        require(
          archived['fingerprint'] == host.identity,
          'BASELINE_FINGERPRINT_MISMATCH',
          'Archived fingerprint changed.',
        );
        reports[host.abi] = {
          'status': 'build_archived',
          ...receipts[host.abi]!,
          'baseline': archived,
          'device_verified': false,
        };
      }
      phase = 'publish-output';
      final report = packageReport(reports);
      await _writeOutput(
        request,
        apk,
        report,
        ios ? 'app-release.ipa' : 'app-release.${request.package.extension}',
      );
      await RunWork.finish(work);
      return {...report, 'output': p.absolute(request.output)};
    } catch (error) {
      await _recordFailure(work, phase, error);
      rethrow;
    }
  }

  /// SO host: the app built with the managed engine behind the generated
  /// entry that hands a patch's resources to the engine, its host policy
  /// packaged, archived as one release object. No kernel or interface.
  Future<Map<String, dynamic>> buildSo(BuildRequest request) async {
    await request.validate();
    final policy = request.hostPolicy;
    require(
      policy.fields['strategy'] == 'so',
      'BUILD_CONFIG_INVALID',
      'Host policy strategy is not so.',
    );
    _requireOutsideSdk(request.output);
    // The build command holds the cache lock: no other build is alive.
    final work = await RunWork.create(
      p.join(cache, 'builds', 'run'),
      exclusive: true,
    );
    final workspace = BuildWorkspace(await RunWork.soProject(cache));
    var phase = 'prepare';
    final run = runner(work, () => phase);
    try {
      final project = await workspace.copyPackage(
        request.project,
        application: true,
      );
      final crlf = await crlfDartSources(project);
      final inputs = await inputsOf(request, project);
      final package =
          (loadYaml(await File(p.join(project, 'pubspec.yaml')).readAsString())
                  as Map)['name']
              as String;
      phase = 'pub-get';
      await run(sdk.host.flutterLauncher(managed), [
        '--suppress-analytics',
        'pub',
        'get',
        '--enforce-lockfile',
      ], cwd: project);
      final packages = p.join(
        workspace.resolution,
        '.dart_tool/package_config.json',
      );
      require(
        ((await readObject(packages))['packages'] as List).any(
          (r) => r['name'] == 'flutter_patcher',
        ),
        'BUILD_BOOTSTRAP_UNAVAILABLE',
        'The application must depend on flutter_patcher to build an SO release.',
      );
      // Each host the package carries, by ABI, with its own engine build:
      // a host alone keeps the release directory, as always.
      final engines = _enginesOf(request), policies = request.policies;
      final hosts = [
        for (final abi in request.abis)
          _Host(
            policies[abi]!,
            soFingerprint(
              sdk.version,
              sdk.engine,
              engines[abi]!['build_id'] as String,
              policies[abi]!.digest,
            ),
            p.join(
              work,
              request.abis.length > 1 ? 'release-${abi.name}' : 'release',
            ),
            engines[abi]!,
            android: abi,
          ),
      ];
      for (final host in hosts) {
        await Directory(host.dir).create();
      }
      // As for a bytecode host: package inputs include the runtime package,
      // read before the generated entry is written into it.
      await installRuntimePackage(
        packages,
        package,
        request.target.substring(4),
      );
      final sourceInputs = await packageInputs(packages, application: package);
      final pluginDigests = await pluginSources(packages);
      final hostTrust = await writeHostTrust(
        project,
        {for (final host in hosts) host.android!: host.dir},
        policies,
        {for (final host in hosts) host.android!: host.identity},
        url: request.url,
      );
      final target = await writeBootstrapEntry(
        workspace.resolution,
        bootstrapSource(
          package,
          request.target.substring(4),
          {for (final host in hosts) host.abi: host.identity},
          request.publicKey,
          modules: false,
        ),
      );
      phase = request.package.command;
      final apk = await assembleAndroid(
        run,
        project,
        request,
        target,
        const [],
        inputs,
      );
      phase = 'verify-${request.package.command}';
      final apkInfo = await verifyPackage(
        apk,
        {for (final host in hosts) host.android!: host.dir},
        request,
        hostTrust,
      );
      // What tells a patch's rebuild of the same sources from a change:
      // libapp.so cannot, as it names the directory of its build. One
      // Flutter assemble compiles one kernel for every ABI of the package,
      // so each ABI's receipt records the same digest.
      final sources = await dartSourcesDigest(project, packages);
      final virtual = await VirtualPackages.write(packages, [
        p.absolute(work),
        p.absolute(cache),
      ]);
      final packageKeys = packageReceipt({
        for (final host in hosts) host.android!: host.identity,
      });
      final buildInputs = hostBuildInputs(
        hosts.map((host) => host.abi),
        inputs,
        pluginDigests,
        dartSources: sources,
      );
      final receipts = <AndroidAbi, Map<String, dynamic>>{};
      for (final host in hosts) {
        await File(virtual.path).copy(p.join(host.dir, 'package_config.json'));
        receipts[host.android!] = <String, dynamic>{
          ...apkInfo[host.android!]!,
          'public_key': request.publicKey,
          'package_inputs': sourceInputs,
          'build_inputs': buildInputs[host.abi],
          ..._built(request),
          'build_host': {'os': sdk.host.os, 'arch': sdk.host.arch},
          'crlf_dart_sources': crlf,
          ...packageKeys,
        };
      }
      await workspace.verifyOriginals();
      phase = 'archive';
      final reports = <String, Map<String, dynamic>>{};
      for (final host in hosts) {
        final receipt = receipts[host.android!]!;
        final archived = await baselines.saveSo(
          host.dir,
          receipt,
          host.policy,
          flutterVersion: sdk.version,
          engineCommit: sdk.engine,
          buildId: host.engine['build_id'] as String,
        );
        require(
          archived['fingerprint'] == host.identity,
          'BASELINE_FINGERPRINT_MISMATCH',
          'Archived fingerprint changed.',
        );
        reports[host.abi] = {
          'status': 'build_archived',
          'strategy': 'so',
          ...receipt,
          'fingerprint': host.identity,
          'baseline': archived,
          'device_verified': false,
        };
      }
      phase = 'publish-output';
      final report = packageReport(reports);
      await _writeOutput(
        request,
        apk,
        report,
        'app-release.${request.package.extension}',
        symbols: inputs.obfuscate ? BuildInputs.symbolsDir(project) : null,
      );
      await RunWork.finish(work);
      return {...report, 'output': p.absolute(request.output)};
    } catch (error) {
      await _recordFailure(work, phase, error);
      rethrow;
    }
  }

  void _requireOutsideSdk(String output) => require(
    !p.equals(p.absolute(output), p.absolute(sdk.root)) &&
        !p.isWithin(p.absolute(sdk.root), p.absolute(output)),
    'BUILD_CONFIG_INVALID',
    'Output cannot be inside the selected SDK.',
  );

  /// Runs one build step, logged under [work] as `<n>-<phase>.log`. With
  /// [compile], a step that fails on Dart errors fails with that code
  /// ([stepFailure]): a patch's `PATCH_COMPILE_FAILED`; with [asset], one
  /// that finds a declared asset missing: a patch's `PATCH_ASSET_INVALID`.
  StepRunner runner(
    String work,
    String Function() phase, {
    String? compile,
    String? asset,
  }) {
    var index = 0;
    return (executable, args, {cwd, env}) async {
      progress(phase());
      // A real app's first Gradle or Xcode build (dependency downloads) can
      // take far longer than a cached one.
      final log = p.join(work, '${index++}-${phase()}.log');
      final result = await commands.runResult(
        executable,
        args,
        cwd: cwd,
        extraEnvironment: env,
        timeout: const Duration(hours: 2),
        logPath: log,
      );
      if (result.exitCode != 0) {
        final icons = dynamicIconFailure(
          '${result.stdout}\n${result.stderr}',
          evidence: work,
          project: cwd,
        );
        throw icons ??
            stepFailure(
              'BUILD_STEP_FAILED',
              phase(),
              result,
              work,
              compile: compile,
              asset: asset,
              project: cwd,
              log: log,
            );
      }
      return result.stdout;
    };
  }

  /// Writes each Android host's host_policy.json into its directory of
  /// [policyDirs] and its packaged host trust into the build copy
  /// [project], an APK asset named by its ABI ([AndroidAbi.hostTrustAsset]);
  /// returns each trust text. [url], where the hosts download patches, sits
  /// beside each policy: it is not part of the policy or its fingerprint.
  Future<Map<AndroidAbi, String>> writeHostTrust(
    String project,
    Map<AndroidAbi, String> policyDirs,
    Map<AndroidAbi, HostPolicy> policies,
    Map<AndroidAbi, String> fingerprints, {
    String? url,
  }) async {
    final assets = p.join(project, 'android/app/src/main');
    // Every ABI's name: a project's own asset would reach that ABI's
    // devices, whether or not this build packages a host for it.
    for (final abi in AndroidAbi.all) {
      require(
        !await File(p.join(assets, abi.hostTrustAsset)).exists(),
        'BUILD_CONFIG_INVALID',
        'Host trust asset is reserved for generated build inputs.',
      );
    }
    final trusts = <AndroidAbi, String>{};
    for (final abi in AndroidAbi.all) {
      final policy = policies[abi];
      if (policy == null) continue;
      require(
        policy.fields['abi'] == abi.name,
        'BUILD_CONFIG_INVALID',
        'The ${abi.name} host has the policy of ${policy.fields['abi']}.',
      );
      final trust = await _writePolicy(
        policyDirs[abi]!,
        policy,
        fingerprints[abi]!,
        url,
      );
      final asset = File(p.join(assets, abi.hostTrustAsset));
      await asset.parent.create(recursive: true);
      await asset.writeAsString(trust);
      trusts[abi] = trust;
    }
    return trusts;
  }

  /// As [writeHostTrust], for the one host of an iOS app: its trust is a
  /// key of the build copy's Info.plist.
  Future<String> writeIosHostTrust(
    String project,
    String policyDir,
    HostPolicy policy,
    String identity, {
    String? url,
  }) async {
    final trust = await _writePolicy(policyDir, policy, identity, url);
    await embedIosHostTrust(commands, project, trust);
    return trust;
  }

  /// Writes host_policy.json into [dir]; returns the host trust text.
  Future<String> _writePolicy(
    String dir,
    HostPolicy policy,
    String identity,
    String? url,
  ) async {
    await File(p.join(dir, 'host_policy.json')).writeAsString(policy.canonical);
    return jsonEncode({
      'policy': policy.canonical,
      'fingerprint': identity,
      'policy_sha256': policy.digest,
      'url': ?url,
    });
  }

  /// `flutter build apk` or `flutter build appbundle` of [request]'s ABIs,
  /// as it is packaged, with the managed engine mirror of their engines;
  /// returns the package path. With [codeSizeDirectory], flutter_tools
  /// writes each ABI's precompiler trace there (`trace.<abi>.json`).
  Future<String> assembleAndroid(
    StepRunner run,
    String project,
    BuildRequest request,
    String target,
    List<String> extra,
    BuildInputs inputs, {
    String? codeSizeDirectory,
  }) async {
    final gradle = p.join(cache, 'gradle');
    await Directory(gradle).create(recursive: true);
    await retireFlutterGradleCache(gradle);
    await installInitScript(gradle);
    final abis = request.abis, engines = _enginesOf(request);
    final symbols = request.package == AndroidPackage.appbundle
        ? await writeEngineSymbols({
            for (final abi in abis)
              abi:
                  engineJars[abi] ??
                  (throw Failure(
                    'ENGINE_ARTIFACT_MISSING',
                    'No ${abi.name} engine jar for the app bundle\'s engine '
                        'symbols.',
                  )),
          }, p.join(gradle, 'flutter_patcher'))
        : null;
    final mirror = p.join(cache, 'mirrors', sdk.version, mirrorId(engines));
    await run(
      sdk.host.flutterLauncher(managed),
      [
        '--suppress-analytics',
        'build',
        request.package.command,
        '--release',
        // Not --no-pub: only the pub step regenerates the native plugin
        // registrants for release, which leaves out dev_dependency plugins
        // (e.g. integration_test); a stale debug registrant references them
        // and the release compile fails. pub get --enforce-lockfile already
        // ran (and a bytecode host's addRuntimeDependency), so this check
        // resolves nothing.
        '--target-platform',
        abis.map((abi) => abi.targetPlatform).join(','),
        // Deferred components would split libapp.so; a host has one, as an
        // APK does.
        if (request.package == AndroidPackage.appbundle)
          '--no-deferred-components',
        '--target',
        target,
        if (request.flavor != null) ...['--flavor', request.flavor!],
        if (!inputs.recorded && request.versionCode != null) ...[
          '--build-number',
          request.versionCode!,
        ],
        ...await inputs.flutterOptions(project),
        ...extra,
      ],
      cwd: project,
      env: {
        ...inputs.flutterEnvironment,
        'FLUTTER_STORAGE_BASE_URL': Uri.directory(mirror).toString(),
        'GRADLE_USER_HOME': gradle,
        'FLUTTER_PATCHER_ABIS': abis.map((abi) => abi.name).join(','),
        'FLUTTER_PATCHER_ENGINE_SYMBOLS': ?symbols,
        'FLUTTER_PATCHER_CODE_SIZE_DIR': ?codeSizeDirectory,
      },
    );
    return request.package.output(project, request.flavor);
  }

  /// Verifies the package, extracts each ABI's libapp.so into its directory
  /// of [dirs] and binds each receipt to the request. [hostTrust] has each
  /// ABI's packaged host trust; null, the package has none.
  Future<Map<AndroidAbi, Map<String, dynamic>>> verifyPackage(
    String apk,
    Map<AndroidAbi, String> dirs,
    BuildRequest request,
    Map<AndroidAbi, String>? hostTrust,
  ) async {
    final receipts = await verifyBuildPackage(
      apk,
      dirs,
      aapt,
      commands,
      _enginesOf(request),
      expectedHostTrust: hostTrust,
    );
    return {
      for (final receipt in receipts.entries)
        receipt.key: _bind(receipt.value, request),
    };
  }

  /// Copies the files of the directory [from] into [to].
  static Future<void> _copyFiles(String from, String to) async {
    await for (final entry in Directory(from).list(followLinks: false)) {
      if (entry is File) await entry.copy(p.join(to, p.basename(entry.path)));
    }
  }

  /// The built package must be exactly what the immutable host policy names.
  Map<String, dynamic> _bind(
    Map<String, dynamic> apkInfo,
    BuildRequest request,
  ) {
    final ios = request.platform == 'ios';
    final code = ios ? 'BUILD_IPA_INVALID' : 'BUILD_APK_INVALID';
    require(
      apkInfo['application_id'] ==
              request.hostPolicy.fields['application_id'] &&
          apkInfo['version_code'] == request.hostPolicy.fields['version_code'],
      code,
      'Actual ${ios ? 'app' : request.package.noun} differs from immutable '
      'host policy.',
    );
    if (request.versionCode != null) {
      require(
        apkInfo['version_code'] == request.versionCode,
        code,
        'Actual ${ios ? 'CFBundleVersion' : 'versionCode'} differs.',
      );
    }
    return apkInfo;
  }

  Future<void> _writeOutput(
    BuildRequest request,
    String apk,
    Map<String, dynamic> report,
    String name, {
    String? symbols,
  }) async {
    final staging = temporaryName(p.absolute(request.output));
    await Directory(staging).create(recursive: true);
    await File(apk).copy(p.join(staging, name));
    if (symbols != null) {
      await copySymbols(symbols, p.join(staging, 'symbols'));
    }
    await writeObject(p.join(staging, 'build.json'), report);
    require(
      !await Directory(request.output).exists(),
      'BUILD_CONFIG_INVALID',
      'Output appeared during build.',
    );
    await Directory(staging).renameRetry(p.absolute(request.output));
  }

  Future<void> _recordFailure(String work, String phase, Object error) =>
      RunWork.fail(work, {
        'phase': phase,
        'error': error is Failure ? error.code : error.runtimeType.toString(),
        if (error is Failure) 'message': error.message,
      });
}

typedef StepRunner = Future<String> Function(
  String executable,
  List<String> args, {
  String? cwd,
  Map<String, String>? env,
});

/// One host of a build's package: its policy, fingerprint, the directory
/// its baseline or release is put together in, and its engine release.
/// The `build_inputs` each host's receipt records, by release ABI
/// ([abis]): the build's [inputs], the files of its local plugins
/// ([plugins], from `pluginSources`) and, for an SO build, the digest of the
/// Dart sources it compiled ([dartSources], from [dartSourcesDigest]). One
/// build makes every host of a package from one compile, so every ABI
/// records the same, and a patch of any of them compares them.
Map<String, Map<String, dynamic>> hostBuildInputs(
  Iterable<String> abis,
  BuildInputs inputs,
  Map<String, Object> plugins, {
  String? dartSources,
}) => {
  for (final abi in abis)
    abi: {
      ...inputs.toJson(),
      dartSourcesKey: ?dartSources,
      pluginSourcesKey: plugins,
    },
};

class _Host {
  final HostPolicy policy;
  final String identity, dir;
  final Map<String, dynamic> engine;

  /// Its Android ABI; null for the iOS host.
  final AndroidAbi? android;
  _Host(this.policy, this.identity, this.dir, this.engine, {this.android});

  /// Its release ABI (`arm64-v8a`, `armeabi-v7a`, `ios-arm64`).
  String get abi => policy.fields['abi']!;
}
