import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import '../core.dart';
import '../run_work.dart';
import '../baseline/manifest.dart';
import '../baseline/repository.dart';
import '../build/defines.dart';
import '../build/host_policy.dart';
import '../build/runtime_package.dart';
import '../build/workspace.dart';
import '../sdk/abis.dart';
import '../sdk/artifacts.dart';
import '../sdk/package_inputs.dart';
import 'bytecode.dart';
import 'libapp.dart';
import 'package.dart';
import 'resources.dart';
import 'rules.dart';
import 'scan.dart';
import 'sources.dart';

class PatchFailure extends Failure {
  final Map<String, Object?> details;
  PatchFailure(super.code, super.message, this.details);
}

class PatchRequest {
  final String project, output, flavor;

  /// The entry the patch was asked for; the host's when null.
  final String? target;

  /// The defines the patch changes or adds.
  final Map<String, String> defines;

  /// `android` or `ios`; must match the release's host policy.
  final String platform;

  /// The ABI of the host this patch is for: its release slot's.
  final String abi;

  /// Optional; when given it must match the resolved release, and it selects
  /// a legacy baseline that has no release binding.
  final String? fingerprint;
  final int moduleId, minBuild;

  final bool offline;
  final List<String> assets;
  PatchRequest({
    required this.project,
    this.fingerprint,
    this.flavor = 'default',
    required this.output,
    required this.moduleId,
    required this.minBuild,
    this.assets = const [],
    this.target,
    this.defines = const {},
    this.platform = 'android',
    required this.abi,
    this.offline = false,
  });
  Future<void> validate() async {
    require(
      (fingerprint == null || baselineHash.hasMatch(fingerprint!)) &&
          RegExp('^$scopeNamePattern\$').hasMatch(flavor) &&
          moduleId > 0 &&
          moduleId <= (1 << 52) &&
          minBuild > 0,
      'PATCH_CONFIG_INVALID',
      'Invalid fingerprint, flavor, build number or module identity',
    );
    await rejectLinks(output, what: 'Output path');
    require(
      !await FileSystemEntity.isDirectory(output) &&
          !await File(output).exists(),
      'PATCH_CONFIG_INVALID',
      'Use a new output directory',
    );
  }
}

/// Native files that reach each platform's build, besides hook/:
/// - Android: android/ without test sources or Markdown.
/// - iOS: ios/ and darwin/ without tests, Markdown, per-user Xcode state and
///   the files `flutter pub get` regenerates with machine paths.
/// Neither has what a checkout may or may not hold ([generatedNativeFile]).
/// Both sides are filtered at comparison time, so baselines recorded with
/// every native file stay valid.
final _nativeBuildFiles = {
  'android': RegExp(
    r'^(android/(?!(.*/)?src/(test|androidTest)/).*(?<!\.md)$|hook/)',
  ),
  'ios': RegExp(
    r'^((ios|darwin)/(?!(.*/)?(RunnerTests|xcuserdata)/)'
    r'(?!Flutter/(Generated\.xcconfig|flutter_export_environment\.sh|ephemeral/))'
    r'.*(?<!\.md)(?<!GeneratedPluginRegistrant\.[hm])$|hook/)',
  ),
};

Object? _nativeBuildInputs(Object? entry, String platform) => entry is! Map
    ? entry
    : {
        ...entry,
        'native_files': {
          for (final e in ((entry['native_files'] as Map?) ?? const {}).entries)
            if (_nativeBuildFiles[platform]!.hasMatch(e.key as String) &&
                !generatedNativeFile(e.key as String))
              e.key: e.value,
        },
      };

/// The platform directories of a plugin no build for each platform
/// compiles: the other platforms'. darwin/ (iOS and macOS sources shared)
/// reaches an iOS build; macos/ is kept for it too, as a podspec may name
/// sources there.
const _otherPlatformDirectories = {
  'android': {'ios', 'macos', 'darwin', 'linux', 'windows', 'web'},
  'ios': {'android', 'linux', 'windows', 'web'},
};

/// C, C++ and assembly sources and headers, and CMake files: a CMakeLists.txt
/// may name them in any directory of the plugin (android/CMakeLists.txt
/// compiled ../ios/Classes/*.cpp in Flutter's first FFI plugin template),
/// so they count wherever they are.
final _sharedNativeSource = RegExp(
  r'(\.(c|cc|cpp|cxx|c\+\+|h|hh|hpp|hxx|inc|ipp|inl|s|asm)|/CMakeLists\.txt'
  r'|\.cmake)$',
  caseSensitive: false,
);

/// What only serves a plugin's repository and development: CI workflows,
/// editor settings, Pigeon's definitions (its generator reads them and
/// writes what builds compile into lib/ and the platform directories), the
/// test runner's, the analyzer's and dartdoc's options, pub's publishing
/// filter. No build of an app reads them.
const _developmentDirectories = {
  '.github',
  '.gitlab',
  '.circleci',
  '.vscode',
  'pigeon',
  'pigeons',
};
const _developmentFiles = {
  'dart_test.yaml',
  'analysis_options.yaml',
  'dartdoc_options.yaml',
  '.pubignore',
  '.gitlab-ci.yml',
  '.travis.yml',
  '.cirrus.yml',
  'codecov.yml',
  '.codecov.yml',
  '.editorconfig',
};

/// Whether the file [path] (POSIX, from a plugin's root) of a local plugin's
/// [pluginSources] may reach a build for [platform]. Left out is only what
/// cannot: what [_developmentDirectories] and [_developmentFiles] cover at
/// the root, and the other platforms' directories but for what
/// [_sharedNativeSource] covers. Everything else counts: shared native
/// sources (src/), build hooks (hook/) and what they may import (tool/,
/// bin/), files at the root, and directories this does not know.
bool _reachesBuild(String path, String platform) {
  final slash = path.indexOf('/');
  if (slash < 0) return !_developmentFiles.contains(path);
  final top = path.substring(0, slash);
  if (_developmentDirectories.contains(top)) return false;
  if (_otherPlatformDirectories[platform]?.contains(top) ?? false) {
    return _sharedNativeSource.hasMatch(path);
  }
  return true;
}

/// A local plugin's [pluginSources] (file by file), without what cannot
/// reach a build for [platform] ([_reachesBuild]).
Map<String, Object?> _platformSources(Map files, String platform) => {
  for (final e in files.entries)
    if (_reachesBuild('${e.key}', platform)) '${e.key}': e.value,
};

/// What a host records of a plugin besides its platform directories; a host
/// built before they were recorded has neither.
const _pluginDigests = ['plugin_sha256', 'outside_lib_sha256'];

/// Whether a native package's change from [before] to [now] is in its Dart
/// code alone: for a plugin, the same declaration (what the generated
/// registrant is made from) and the same bytes in every file outside lib/,
/// wherever it keeps native sources. Both must be recorded: what a host
/// did not record cannot be shown unchanged. An SO patch rebuilds libapp.so
/// with that Dart code, and the native side it talks to is the host's own.
/// A package new or gone qualifies when it has no native file for the
/// platform, as a desktop plugin has none for Android.
bool _dartAlone(Map? now, Map? before) {
  Object files(Map? m) => canonical(m?['native_files'] ?? const {});
  if (files(now) != files(before)) return false;
  if (now == null || before == null) {
    return ((now ?? before)!['native_files'] as Map? ?? const {}).isEmpty;
  }
  if (now['native'] != before['native']) return false;
  if (now['native'] != true) return true;
  return _pluginDigests.every((k) => now[k] != null && now[k] == before[k]);
}

/// Compares package inputs with the release's [previous] ones. Native
/// changes become facts for the rules; each changed pure-Dart dependency is
/// recorded as changed. True if any pure-Dart dependency changed.
///
/// [recordedSources] are the release's [pluginSources], [sources] those of
/// now. When the release recorded them, they stand for each plugin's
/// `outside_lib_sha256`, which counts the files its tools generate: another
/// checkout of a local plugin has other ones. A release that did not record
/// them is compared by `outside_lib_sha256`, as it always was.
bool compareInputs(
  Map current,
  Map previous,
  String app,
  PatchFacts facts, {
  String platform = 'android',
  Map? sources,
  Map? recordedSources,
}) {
  // A plugin both sides recorded file by file is compared by the files
  // that may reach this platform's build. One recorded as one digest (from
  // pub's cache) is compared whole, with the digest of every file.
  if (sources != null && recordedSources != null) {
    final now = {...sources}, before = {...recordedSources};
    for (final name in now.keys) {
      final a = now[name], b = before[name];
      if (a is Map && b is Map) {
        now[name] = _platformSources(a, platform);
        before[name] = _platformSources(b, platform);
      }
    }
    sources = now;
    recordedSources = before;
  }
  Map? inputs(Map state, String name, Map? digests) {
    final entry = _nativeBuildInputs(state[name], platform) as Map?;
    if (recordedSources == null ||
        entry == null ||
        !entry.containsKey('outside_lib_sha256')) {
      return entry;
    }
    return {...entry, 'outside_lib_sha256': pluginSourceDigest(digests?[name])};
  }

  final appNow =
          inputs(current, app, sources)?['native_files'] as Map? ?? const {},
      appBefore =
          inputs(previous, app, recordedSources)?['native_files'] as Map? ??
          const {};
  facts.appNativeFiles = [
    for (final key in {
      ...appNow.keys,
      ...appBefore.keys,
    }.cast<String>().toList()..sort())
      if (appNow[key] != appBefore[key])
        appBefore[key] == null
            ? '$key (added)'
            : appNow[key] == null
            ? '$key (removed)'
            : key,
  ];
  facts.appNativeChanged = facts.appNativeFiles.isNotEmpty;
  var any = false;
  for (final name in {
    ...current.keys.cast<String>(),
    ...previous.keys.cast<String>(),
  }) {
    if (name == app) continue;
    var now = inputs(current, name, sources),
        before = inputs(previous, name, recordedSources);
    // Hosts built before plugin declarations were recorded have none.
    if (now != null && before != null) {
      for (final key in _pluginDigests) {
        if (now!.containsKey(key) != before!.containsKey(key)) {
          now = {...now}..remove(key);
          before = {...before}..remove(key);
        }
      }
    }
    if (canonical(now) == canonical(before)) continue;
    if ((now?['native'] == true ||
            before?['native'] == true ||
            (now?['native_files'] as Map? ?? {}).isNotEmpty ||
            (before?['native_files'] as Map? ?? {}).isNotEmpty) &&
        !(facts.strategy == 'so' && _dartAlone(now, before))) {
      facts.nativeDependencies.add(name);
      if (now == null || before == null) {
        facts.nativeDependencyChange[name] = before == null
            ? 'added'
            : 'removed';
      } else if (recordedSources != null) {
        facts.pluginChanges[name] = _pluginChange(
          now,
          before,
          sources?[name],
          recordedSources[name],
        );
      }
      continue;
    }
    any = true;
    facts.changed.add('dependency:$name');
  }
  return any;
}

/// How the plugin whose inputs are [now] and [before] differs, file by
/// file: in its platform directories (`native_files`, recorded for every
/// package) and, where both sides recorded its [pluginSources] file by file
/// ([source] and [recorded]), in every file outside lib/ that they cover.
PluginChange _pluginChange(
  Map now,
  Map before,
  Object? source,
  Object? recorded,
) {
  final change = PluginChange();
  final filesNow = <String, Object?>{...?now['native_files'] as Map?},
      filesBefore = <String, Object?>{...?before['native_files'] as Map?};
  if (source is Map && recorded is Map) {
    filesNow.addAll({for (final e in source.entries) '${e.key}': e.value});
    filesBefore.addAll({for (final e in recorded.entries) '${e.key}': e.value});
  } else if (pluginSourceDigest(source) != pluginSourceDigest(recorded)) {
    change.other = true;
  }
  for (final key in {...filesNow.keys, ...filesBefore.keys}.toList()..sort()) {
    final a = filesNow[key], b = filesBefore[key];
    if (a == b) continue;
    if (b == null) {
      change.files.add('$key (added)');
    } else if (a == null) {
      change.files.add('$key (removed)');
    } else {
      change.files.add(key);
      if (b is String) change.recorded[key] = b;
    }
  }
  Map rest(Map m) => {...m}
    ..remove('native_files')
    ..remove('outside_lib_sha256');
  if (canonical(rest(now)) != canonical(rest(before))) change.other = true;
  return change;
}

/// Judges the files of [facts]' changed plugins for line endings: each one
/// both sides have that differs from the digest the release recorded only
/// in line endings, from the bytes it has now in its package of the
/// package config [config]. Nothing but the release's record is needed of
/// the computer that built it.
Future<void> pluginLineEndingChanges(String config, PatchFacts facts) async {
  if (facts.pluginChanges.isEmpty) return;
  final roots = await packageRootDirectories(config);
  for (final MapEntry(key: name, value: change)
      in facts.pluginChanges.entries) {
    final root = roots[name];
    if (root == null) continue;
    final found = <String>[];
    for (final MapEntry(key: path, value: digest) in change.recorded.entries) {
      final file = File.fromUri(root.resolve(path));
      if (await file.exists() &&
          differsOnlyInLineEndings(await file.readAsBytes(), digest)) {
        found.add(path);
      }
    }
    change.lineEndings = found..sort();
  }
}

/// The application's native files under [root] that differ from the
/// release only in line endings. A checkout with other `core.autocrlf`
/// settings changes them all; each file both sides have is judged alone,
/// so one added, removed or really changed does not hide the others.
Future<List<String>> lineEndingChanges(
  String root,
  Map current,
  Map previous,
  String app, {
  String platform = 'android',
}) async {
  Map files(Map state) =>
      ((_nativeBuildInputs(state[app], platform) as Map?)?['native_files']
          as Map?) ??
      const {};
  final now = files(current), before = files(previous);
  final keys = {...now.keys, ...before.keys};
  final found = <String>[];
  for (final key in keys) {
    if (now[key] == before[key]) continue;
    final file = File(p.join(root, key as String));
    if (before[key] == null || now[key] == null || !await file.exists()) {
      continue;
    }
    final digest = before[key];
    if (digest is! String ||
        !differsOnlyInLineEndings(await file.readAsBytes(), digest)) {
      continue;
    }
    found.add(key);
  }
  return found..sort();
}

/// One patch run: the request, its release and what the run has learned.
class PatchRun {
  PatchRun(this.pipeline, this.req, this.resolved, this.work)
    : facts = PatchFacts(resolved.strategy, req.platform, work);
  final PatchPipeline pipeline;
  final PatchRequest req;
  final ResolvedRelease resolved;
  final String work;
  final PatchFacts facts;
  final PatchRules rules = PatchRules();

  /// Tools reports of every module compiled.
  final List<Map<String, dynamic>> reports = [];

  /// The step the run is at, for its failure and for [progress].
  String get phase => _phase;
  String _phase = 'baseline';
  set phase(String value) {
    _phase = value;
    progress(value);
  }

  /// The build copy of the project, its package config and package name.
  late final String project, config, app;

  /// What the patch compiles with: its host's build inputs, with the
  /// defines the patch changes or adds.
  late final PatchInputs patch;
  BuildInputs get inputs => patch.inputs;
  String get target => inputs.target;
  Map<String, dynamic> get receipt => resolved.receipt;
}

/// What a strategy's code step hands to the shared rest of the pipeline.
class PatchCode {
  PatchCode({
    required this.kind,
    required this.file,
    required this.bundle,

    required this.fonts,
    this.hostFonts,
    this.metadata = const {},
    this.report = const {},
    this.symbols,
  });

  /// Where the build of an obfuscated patch wrote its symbols.
  final String? symbols;

  /// A key of [codePaths], and the file holding that code.
  final String kind, file;

  /// A flutter_assets directory built from the patch's sources.
  final String bundle;

  /// Collects the fonts the patch ships.
  final Future<void> Function(PatchResources) fonts;

  /// Run before resources are compared, when the bundle's font files are
  /// not built as the host's were ([PatchResources.markHostSubsets]).
  final Future<void> Function(PatchResources)? hostFonts;

  /// Extra signed manifest fields, and extra report fields.
  final Map<String, Object?> metadata, report;
}

/// A strategy's steps. Everything else a patch goes through is shared.
abstract class CodeProducer {
  /// Release checks before any work is done.
  Future<void> prepare();

  /// Input facts beyond the shared dependency comparison.
  Future<void> inputs(bool dependencyChanged);

  /// Builds the patch's code and a bundle of its resources.
  Future<PatchCode> produce();
}

/// The artifact releases [resolved]'s host was built with.
Iterable<ArtifactRelease> builtWith(ResolvedRelease resolved) {
  final recorded = resolved.receipt['artifacts'];
  require(
    recorded is Map && recorded.isNotEmpty,
    'BASELINE_ARTIFACTS_MISSING',
    'The host was built before its engine and tools releases were '
        'recorded; rebuild it with this flutter_patcher.',
  );
  return [
    for (final row in (recorded as Map).values) ArtifactRelease.fromJson(row),
  ];
}

/// The Android package a release slot's host was built in: its ABIs in
/// canonical order, each a host of its own with its fingerprint. A slot
/// without the package's receipt keys was built alone.
class HostPackage {
  HostPackage(this.abis, this.fingerprints);
  final List<AndroidAbi> abis;
  final Map<AndroidAbi, String> fingerprints;

  factory HostPackage.of(ResolvedRelease resolved) {
    final receipt = resolved.receipt;
    final own = AndroidAbi.of(resolved.abi);
    final listed = receipt['package_abis'];
    if (listed == null) return HostPackage([own], {own: resolved.fingerprint});
    final names = listed is List ? listed : const [];
    final abis = [
      for (final abi in AndroidAbi.all)
        if (names.contains(abi.name)) abi,
    ];
    final recorded = receipt['host_fingerprints'];
    require(
      names.length == abis.length &&
          [for (var i = 0; i < abis.length; i++) names[i] == abis[i].name]
              .every((same) => same) &&
          abis.contains(own) &&
          recorded is Map &&
          recorded.length == abis.length &&
          abis.every(
            (abi) =>
                recorded[abi.name] is String &&
                hex64.hasMatch(recorded[abi.name] as String),
          ) &&
          recorded[own.name] == resolved.fingerprint,
      'PATCH_BASELINE_INCOMPATIBLE',
      'release-${resolved.slot} records an invalid package of hosts; '
          'rebuild the host.',
    );
    return HostPackage(abis, {
      for (final abi in abis) abi: (recorded as Map)[abi.name] as String,
    });
  }

  /// The same for every slot of the package, and only for them.
  String get key =>
      jsonEncode({for (final abi in abis) abi.name: fingerprints[abi]});
}

class PatchPipeline {
  final Commands commands;
  final SdkIdentity sdk;
  final String managed, tool, cache;
  final BaselineRepository baselines;

  /// The engine release of each Android ABI the patched packages carry; an
  /// SO patch rebuilds its host's package with them.
  final Map<AndroidAbi, Map<String, dynamic>> engines;

  /// The packages an SO patch rebuilds, each once however many of its
  /// hosts this run patches.
  final SoRebuilds rebuilds;
  PatchPipeline(
    this.commands,
    this.sdk,
    this.managed,
    this.tool,
    this.cache,
    this.baselines, {
    this.engines = const {},
    SoRebuilds? rebuilds,
  }) : rebuilds = rebuilds ?? SoRebuilds(p.join(cache, 'patches', 'rebuild'));

  /// Builds [req]'s patch of the [resolved] release.
  Future<Map<String, Object?>> patch(
    PatchRequest req,
    ResolvedRelease resolved, {
    required Sealer seal,
  }) async {
    await req.validate();
    for (final protected in [sdk.root, managed]) {
      require(
        !p.equals(p.absolute(protected), p.absolute(req.output)) &&
            !p.isWithin(p.absolute(protected), p.absolute(req.output)),
        'PATCH_CONFIG_INVALID',
        'Output cannot be inside a Flutter SDK',
      );
    }
    // The patch command holds the cache lock: no other patch is alive.
    final work = await RunWork.create(
      p.join(cache, 'patches', 'run'),
      exclusive: true,
    );
    PatchRun? run;
    try {
      final receipt = resolved.receipt;
      require(
        req.minBuild.toString() == receipt['version_code'],
        'PATCH_BASELINE_INCOMPATIBLE',
        'Minimum build must match the target release',
      );

      final current = run = PatchRun(this, req, resolved, work);
      final host = BuildInputs.read(
        receipt,
        flavor: req.flavor,
        target: req.target ?? 'lib/main.dart',
      );
      current.facts.hostIconsWhole = !host.treeShakeIcons;
      current.patch = await host.patched(
        project: req.project,
        sdk: host.recorded ? await sdkDefines(managed) : const {},
        overrides: req.defines,
        target: req.target,
      );
      final target = current.target;
      require(
        target.startsWith('lib/') &&
            !target.split('/').contains('..') &&
            !target.contains('\\') &&
            await File(p.join(req.project, target)).exists(),
        'PATCH_CONFIG_INVALID',
        'Select an existing lib/ entry',
      );
      final producer = resolved.strategy == 'so'
          ? LibappProducer(current)
          : BytecodeProducer(current);
      await producer.prepare();
      trace('baseline');

      current.phase = 'sources';
      // An SO patch rebuilds where its host was built: see RunWork.soProject.
      final workspace = BuildWorkspace(
        resolved.strategy == 'so' ? await RunWork.soProject(cache) : work,
      );
      current.project = await workspace.copyPackage(
        req.project,
        application: true,
      );
      trace('copied project');
      await commands.run(sdk.host.flutterLauncher(managed), [
        '--suppress-analytics',
        'pub',
        'get',
        '--enforce-lockfile',
        if (req.offline) '--offline',
      ], cwd: current.project);
      current.config = p.join(
        workspace.resolution,
        '.dart_tool/package_config.json',
      );
      current.app =
          (loadYaml(
                await File(p.join(current.project, 'pubspec.yaml'))
                    .readAsString(),
              ) as Map)['name']
              as String;
      // The generated entry's package, read into package inputs as at build.
      await installRuntimePackage(
        current.config,
        current.app,
        target.substring(4),
      );
      final oldState = receipt['package_inputs'];
      require(
        oldState is Map,
        'PATCH_BASELINE_INCOMPATIBLE',
        'Baseline lacks dependency/native provenance; rebuild host',
      );
      final newState = await packageInputs(
        current.config,
        application: current.app,
      );
      final recordedSources = recordedPluginSources(receipt);
      final dependencyChanged = compareInputs(
        newState,
        oldState as Map,
        current.app,
        current.facts,
        platform: req.platform,
        sources: recordedSources == null
            ? null
            : await pluginSources(current.config),
        recordedSources: recordedSources,
      );
      await pluginLineEndingChanges(current.config, current.facts);
      if (current.facts.appNativeChanged) {
        current.facts.lineEndingChanges = await lineEndingChanges(
          current.project,
          newState,
          oldState,
          current.app,
          platform: req.platform,
        );
      }
      current.facts.defineReaders = await defineReaders(current.config, [
        ...current.patch.changed,
        ...current.patch.added,
      ]);
      trace('package inputs');
      await producer.inputs(dependencyChanged);
      current.rules.check(PatchStage.inputs, current.facts);

      final code = await producer.produce();
      current.rules.check(PatchStage.code, current.facts);

      current.phase = 'resources';
      final payload = PatchResources(code.bundle, work, commands, managed);
      await code.hostFonts?.call(payload);
      final oldResources = receipt['resources'];
      require(
        oldResources is Map,
        'PATCH_BASELINE_INCOMPATIBLE',
        'Baseline lacks resource inventory; rebuild host',
      );
      await payload.collect(
        Map<String, dynamic>.from(oldResources as Map),
        req.assets,
      );
      final facts = current.facts
        ..assets = payload.keys
        ..deletedAssets = payload.deleted
        ..assetLineEndings = payload.lineEndings
        ..assetsOnlyLineEndings = payload.onlyLineEndings
        ..assetsRequested = req.assets.isNotEmpty
        ..engineCapabilities = [
          for (final name
              in receipt['engine_capabilities'] as List? ?? const [])
            name as String,
        ];
      for (final key in facts.assets) {
        if (key != 'AssetManifest.bin') facts.changed.add('asset:$key');
      }
      await code.fonts(payload);
      // Font-only changes are meaningful even when all Dart hashes match.
      if (payload.fonts.isNotEmpty) {
        final oldFiles = oldResources['files'] as Map;
        final manifest = File(p.join(code.bundle, 'FontManifest.json'));
        if (await manifest.exists() &&
            await hashFile(manifest.path) !=
                oldFiles['FontManifest.json']?['sha256']) {
          facts.changed.add('fonts');
        }
        // Every font file the patch carries, icon fonts included.
        for (final key in payload.fontSources.toSet()) {
          facts.changed.add('font:$key');
        }
      }
      await _scan(current, payload);
      current.rules.check(PatchStage.resources, facts);
      current.rules.check(PatchStage.result, facts);

      current.phase = 'package';
      final draft = await packPatch(
        kind: code.kind,
        code: code.file,
        extraEntries: payload.entries,
        fonts: payload.fonts,
        assets: payload.assets,
        metadata: {
          'module_id': req.moduleId,
          'fingerprint': resolved.fingerprint,
          ...code.metadata,
          'flutter_version': sdk.version,
          'engine_commit': sdk.engine,
          'build_id': resolved.buildId,
          // Signed: publication accepts the patch for this release only.
          if (resolved.target != null) 'target': resolved.target,
        },
      );
      await workspace.verifyOriginals();
      await baselines.recheck(resolved, sdkRoot: sdk.root);
      final so = resolved.strategy == 'so';
      final policy = await hostPolicyOf(resolved);
      final output = await writeOutput(
        req,
        draft,
        seal,
        symbols: code.symbols,
        {
          'status': 'patch_created',
          // The host this patch is for, which names its file.
          'scope': hostScope(policy, resolved.fingerprint),
          // The host's patch key, or `-`: whether this patch must be signed.
          'patch_key': policy.patchKey,
          'platform': req.platform,
          'abi': req.abi,
          'strategy': resolved.strategy,
          'fingerprint': resolved.fingerprint,
          'module_id': req.moduleId,
          'min_build': req.minBuild,
          ...code.report,
          'defines': ?current.patch.report,
          'changed': facts.changed,
          if (current.rules.warnings.isNotEmpty)
            'warnings': current.rules.warnings,
          'draft_sha256': draft.digest,
          'bytes': draft.payload.length,
          if (!so) 'checks': current.reports,
          'device_verified': false,
          'release_baseline_verified': true,
          'release': resolved.report,
          'baseline_cache': {
            if (!so) 'compile': resolved.compileRoot,
            'release': resolved.releaseRoot,
          },
        },
      );
      await RunWork.finish(work);
      return output;
    } catch (error) {
      final phase = run?.phase ?? 'baseline';
      await RunWork.fail(work, {
        'phase': phase,
        'code': error is Failure ? error.code : error.runtimeType.toString(),
      });
      if (error is Failure) {
        throw PatchFailure(error.code, error.message, {
          'phase': phase,
          'work': work,
          if (run != null) 'checks': run.reports,
          if (run != null && run.rules.warnings.isNotEmpty)
            'warnings': run.rules.warnings,
        });
      }
      rethrow;
    }
  }

  /// Facts of the boundary warnings: read only when the patch changes code
  /// or assets, which is when they apply.
  Future<void> _scan(PatchRun run, PatchResources payload) async {
    final facts = run.facts;
    final sizes = [
      for (final e in payload.entries.entries) (e.key, e.value.length),
    ]..sort((a, b) => b.$2.compareTo(a.$2));
    facts
      ..resourceBytes = sizes.fold(0, (n, r) => n + r.$2)
      ..largestResources = sizes.take(3).toList();
    final assets = facts.changedAssets;
    if (assets.isEmpty && !facts.codeChanged) return;
    final scan = SourceScan(
      await packageRoots(run.config),
      run.app,
      sdkRoots: [sdk.root, managed],
    );
    if (assets.isNotEmpty) {
      facts.nativeAssetReaders = await scan.nativeAssetReaders(
        run.req.platform,
      );
      facts.assetsPassed = await scan.assetsPassedTo(
        facts.nativeAssetReaders.keys,
        assets,
      );
    }
    final background = await scan.backgroundEntries();
    facts
      ..backgroundEntries = background.entries
      ..backgroundRegistrations = background.registrations;
    trace('source scan');
  }

  /// Writes the draft and report into the request's new output directory,
  /// with what [seal] adds.
  Future<Map<String, Object?>> writeOutput(
    PatchRequest req,
    PatchDraft draft,
    Sealer seal,
    Map<String, Object?> report, {
    String? symbols,
  }) async {
    final pending = temporaryName(p.absolute(req.output));
    await Directory(pending).create(recursive: true);
    await draft.write(pending);
    if (symbols != null) {
      await copySymbols(symbols, p.join(pending, 'symbols'));
    }
    await writeObject(p.join(pending, 'patch.json'), report);
    final sealed = await seal(pending, report);
    await rejectLinks(req.output, what: 'Output path');
    require(
      await FileSystemEntity.type(req.output, followLinks: false) ==
          FileSystemEntityType.notFound,
      'PATCH_CONFIG_INVALID',
      'Output appeared during compilation',
    );
    await Directory(pending).renameRetry(p.absolute(req.output));
    return {...report, 'output': p.absolute(req.output), ...sealed};
  }
}

/// Adds the file devices take to a finished output in [dir] before it
/// appears, returning what to report. The patch layer never signs; its
/// caller may.
typedef Sealer = Future<Map<String, Object?>> Function(
  String dir,
  Map<String, Object?> report,
);

/// The policy [resolved]'s host was built with.
Future<HostPolicy> hostPolicyOf(ResolvedRelease resolved) async =>
    HostPolicy.parse(
      await File(
        p.join(
          resolved.strategy == 'so'
              ? resolved.releaseRoot
              : resolved.compileRoot,
          'host_policy.json',
        ),
      ).readAsString(),
    );

/// The host of [policy] built as [fingerprint], which names its files.
Map<String, String> hostScope(HostPolicy policy, String fingerprint) => {
  for (final key in scopeKeys)
    key: key == 'fingerprint' ? fingerprint : policy.fields[key]!,
};
