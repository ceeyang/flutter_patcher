import '../core.dart';
import 'resources.dart';
import 'scan.dart';

/// Resources above this many bytes draw a warning: the engine holds a
/// patch's assets in memory for the life of the process.
const resourceWarnBytes = 16 * 1024 * 1024;

/// When a rule's facts are known. The pipeline checks each stage as soon as it
/// reaches it, so a rejection never waits for a later, slower step.
enum PatchStage {
  /// Sources and dependencies compared with the release.
  inputs,

  /// One compiled module (a bytecode patch may compile twice).
  compile,

  /// The code the patch ships.
  code,

  /// The resources the patch ships.
  resources,

  /// The whole patch.
  result,
}

/// How a native plugin differs from the release, file by file.
class PluginChange {
  /// The files that differ, by POSIX path from the plugin's root, sorted;
  /// one new or gone since the release marked `(added)` or `(removed)`.
  final List<String> files = [];

  /// For each of them both sides have: the SHA-256 the release recorded,
  /// what a file differing only in line endings is told by.
  final Map<String, String> recorded = {};

  /// Something no file names differs too: the plugin's declaration or
  /// version, or the one digest a plugin from the pub cache is recorded by.
  bool other = false;

  /// Of [files], those that differ from the release only in line endings.
  List<String> lineEndings = const [];

  /// [files] that really changed.
  List<String> get real => [
    for (final file in files)
      if (!lineEndings.contains(file)) file,
  ];

  /// Whether line endings are all that differs.
  bool get onlyLineEndings => !other && files.isNotEmpty && real.isEmpty;
}

/// What the pipeline has learned about a patch; rules read it.
class PatchFacts {
  PatchFacts(this.strategy, this.platform, this.evidence);
  final String strategy, platform;

  /// Work directory, quoted in messages as evidence.
  final String evidence;

  /// The application's own native files changed since the release.
  bool appNativeChanged = false;

  /// Those files, one new or gone since the release marked `(added)` or
  /// `(removed)`.
  List<String> appNativeFiles = const [];

  /// When every change to them is only CRLF against LF: those files.
  List<String> lineEndingChanges = const [];

  /// Dependencies whose native capability or native files changed.
  final List<String> nativeDependencies = [];

  /// Of those, the ones new since the release (`added`) or gone (`removed`).
  final Map<String, String> nativeDependencyChange = {};

  /// Of the changed plugins of a release that recorded their sources file
  /// by file: how each differs.
  final Map<String, PluginChange> pluginChanges = {};

  /// Plugins whose Dart sources changed (bytecode).
  final List<String> changedPlugins = [];

  /// Packages pinned since the release that it did not pin (bytecode).
  final List<String> newlyPinned = [];

  /// Changed pinned packages: name -> why pinned, and the release's version.
  final Map<String, ({String why, Object? version})> changedPinned = {};

  /// The tools report of the module just compiled, or of the final one.
  Map<String, dynamic>? report;

  /// `lean` or `whole` (bytecode).
  String? tier;

  /// The host carries its icon fonts whole (`--no-tree-shake-icons`).
  bool hostIconsWhole = false;

  /// What the host's engine offers (its release's capabilities).
  List<String> engineCapabilities = const [];

  /// Asset keys the patch carries, and those the release has but it lacks.
  List<String> assets = const [], deletedAssets = const [];

  /// Of [assets], those whose bytes differ from the host's only in line
  /// endings (CRLF/LF); and whether no carried asset differs otherwise.
  List<String> assetLineEndings = const [];
  bool assetsOnlyLineEndings = false;

  /// Of [changed], the Dart libraries whose files differ from the release
  /// only in line endings (CRLF/LF), as a checkout with another
  /// `core.autocrlf` leaves them (bytecode).
  List<String> dartLineEndings = const [];

  /// The patch was given the assets to carry (`--assets`).
  bool assetsRequested = false;

  /// The defines the patch changes or adds, and the libraries reading each.
  Map<String, List<String>> defineReaders = const {};

  /// Everything the patch changes; empty means there is nothing to ship.
  final List<String> changed = [];

  /// Changed asset keys, without the merged manifest.
  List<String> get changedAssets => [
    for (final key in assets)
      if (key != 'AssetManifest.bin') key,
  ];

  /// Whether the patch changes Dart code, its own or a dependency's.
  bool get codeChanged => changed.any(
    (c) =>
        c.startsWith('package:') ||
        c.startsWith('dependency:') ||
        c == 'libapp.so',
  );

  /// Packages whose native code opens Flutter assets itself.
  Map<String, SourceSite> nativeAssetReaders = const {};

  /// Changed assets own code names next to an import of such a package.
  Map<String, List<SourceSite>> assetsPassed = const {};

  /// Own entry points native code may start in a separate engine, and the
  /// calls that register them.
  List<(String, SourceSite)> backgroundEntries = const [];
  List<SourceSite> backgroundRegistrations = const [];

  /// Bytes of resources the patch carries, and its largest few.
  int resourceBytes = 0;
  List<(String, int)> largestResources = const [];
}

String _list(Iterable<String> items, {int limit = 5}) {
  final all = items.toList();
  final more = all.length > limit ? ' (+${all.length - limit} more)' : '';
  return '${all.take(limit).join(', ')}$more';
}

/// The native dependencies of [f] by how each differs from the release:
/// `added: a, b; changed: c (android/x.kt)`, with the files that really
/// changed where the release recorded them; [skip] are left out.
String _nativeDependencies(PatchFacts f, {Set<String> skip = const {}}) {
  List<String> of(String kind) =>
      f.nativeDependencies
          .where(
            (name) =>
                !skip.contains(name) &&
                (f.nativeDependencyChange[name] ?? 'changed') == kind,
          )
          .toList()
        ..sort();
  String named(String name) {
    final real = f.pluginChanges[name]?.real ?? const [];
    return real.isEmpty ? name : '$name (${_list(real)})';
  }

  return [
    for (final kind in const ['added', 'removed', 'changed'])
      if (of(kind) case final names when names.isNotEmpty)
        '$kind: ${_list(names.map(named), limit: 10)}',
  ].join('; ');
}

/// Why native plugins refuse a patch, as [_appNative] says it of the
/// application's own native files: the plugins that really changed, with
/// their files, and apart from them the files that differ only in line
/// endings, as `<plugin>/<path>`.
String _pluginNative(PatchFacts f) {
  final names = f.nativeDependencies.toSet();
  final crlf = [
    for (final e in f.pluginChanges.entries)
      if (names.contains(e.key))
        for (final file in e.value.lineEndings) '${e.key}/$file',
  ]..sort();
  final changed = _nativeDependencies(
    f,
    skip: {
      for (final e in f.pluginChanges.entries)
        if (e.value.onlyLineEndings) e.key,
    },
  );
  if (crlf.isEmpty) return 'Native plugin/build hook $changed';
  final lineEndings =
      'differ from the release only in line endings (CRLF/LF): '
      '${_list(crlf)}';
  if (changed.isEmpty) {
    return 'Native plugin files $lineEndings. Check out the sources with the '
        'line endings the host was built from (git core.autocrlf), then '
        'patch again.';
  }
  return 'Native plugin/build hook $changed; rebuild host. Others '
      '$lineEndings; check them out with the line endings the host was built '
      'from (git core.autocrlf).';
}

/// Why the application's own native files refuse a patch: the files really
/// changed (added, removed or edited), and apart from them those that
/// differ only in line endings, with how to check them out as built.
String _appNative(PatchFacts f) {
  final crlf = f.lineEndingChanges.toSet();
  final real = [
    for (final file in f.appNativeFiles)
      if (!crlf.contains(file)) file,
  ];
  if (crlf.isEmpty) {
    return 'Application native sources changed'
        '${real.isEmpty ? '' : ': ${_list(real, limit: 10)}'}; rebuild host';
  }
  final lineEndings =
      'differ from the release only in line endings (CRLF/LF): '
      '${_list(f.lineEndingChanges)}';
  if (real.isEmpty) {
    return 'Application native files $lineEndings. Check out the sources '
        'with the line endings the host was built from (git core.autocrlf), '
        'then patch again.';
  }
  return 'Application native sources changed: ${_list(real, limit: 10)}; '
      'rebuild host. Others $lineEndings; check them out with the line '
      'endings the host was built from (git core.autocrlf).';
}

/// `differ from the release only in line endings (CRLF/LF): <assets>`.
String _assetLineEndings(PatchFacts f) =>
    'differ from the release only in line endings (CRLF/LF): '
    '${_list(f.assetLineEndings, limit: 10)}';

/// The changed libraries of package [name] in [f], when each of them
/// differs from the release only in line endings; otherwise none.
List<String> _onlyLineEndingsOf(PatchFacts f, String name) {
  final files = [
    for (final c in f.changed)
      if (c.startsWith('package:$name/')) c,
  ];
  return files.isNotEmpty && files.every(f.dartLineEndings.contains)
      ? files
      : const [];
}

/// Why plugins whose Dart sources changed refuse a bytecode patch: those
/// really changed, and apart from them the files of those whose Dart
/// sources differ only in line endings.
String _changedPlugins(PatchFacts f) {
  final names = f.changedPlugins.toList()..sort();
  final crlf = [for (final name in names) ..._onlyLineEndingsOf(f, name)];
  final real = [
    for (final name in names)
      if (_onlyLineEndingsOf(f, name).isEmpty) name,
  ];
  final changed =
      'Native plugin changes require a new host release: '
      '${_list(real, limit: 10)}';
  if (crlf.isEmpty) return changed;
  final lineEndings =
      'differ from the release only in line endings (CRLF/LF): '
      '${_list(crlf)}';
  if (real.isEmpty) {
    return 'Native plugin Dart sources $lineEndings. Check out the sources '
        'with the line endings the host was built from (git core.autocrlf), '
        'then patch again.';
  }
  return '$changed. Others $lineEndings; check them out with the line '
      'endings the host was built from (git core.autocrlf).';
}

/// A checkout with other line endings than the host's is all that differs:
/// why that is no change, naming the Dart sources and assets it changed.
String _onlyLineEndings(PatchFacts f, {required bool assets}) {
  const fix =
      'Check out the sources with the line endings the host was built from '
      '(git core.autocrlf), then patch again';
  const named = 'name them with --assets.';
  const none = 'No Dart, dependency or resource changes detected, but';
  if (f.dartLineEndings.isEmpty) {
    return '$none assets ${_assetLineEndings(f)}. $fix; to ship them with '
        'these line endings, $named';
  }
  final dart = _list(f.dartLineEndings);
  if (!assets) {
    return '$none Dart sources differ from the release only in line endings '
        '(CRLF/LF): $dart. $fix.';
  }
  return '$none Dart sources ($dart) and assets '
      '(${_list(f.assetLineEndings, limit: 10)}) differ from the release '
      'only in line endings (CRLF/LF). $fix; to ship the assets with these '
      'line endings, $named';
}

/// The library URI of the file at [site].
String _library(SourceSite site) =>
    'package:${site.package}/${site.file.replaceFirst(RegExp('^lib/'), '')}';

class PatchRule {
  const PatchRule(
    this.code,
    this.stage,
    this.findings, {
    this.strategies = const {'bytecode', 'so'},
    this.reject = true,
  });

  /// The failure code a rejection carries, or the code of a warning.
  final String code;
  final PatchStage stage;
  final Set<String> strategies;

  /// False for a warning: the patch ships, and the report says why to look.
  final bool reject;

  /// One message per finding.
  final List<String> Function(PatchFacts facts) findings;
}

/// Every boundary a patch is held to. A rule here is the only place its
/// condition is decided; producers only gather facts.
final patchRules = <PatchRule>[
  PatchRule(
    'PATCH_DEFINE_UNREAD',
    PatchStage.inputs,
    (f) => [
      for (final e in f.defineReaders.entries)
        if (e.value.isEmpty)
          'No Dart source reads the define ${e.key} with fromEnvironment or '
              'hasEnvironment, so it would change nothing; check its name.',
    ],
  ),
  PatchRule(
    'PATCH_NATIVE_CHANGE',
    PatchStage.inputs,
    (f) => [
      if (f.appNativeChanged) _appNative(f),
      // One message names them all: only the first finding is reported,
      // and one dependency added brings several native packages.
      if (f.nativeDependencies.isNotEmpty) _pluginNative(f),
      if (f.changedPlugins.isNotEmpty) _changedPlugins(f),
      if (f.newlyPinned.isNotEmpty)
        'Packages with native capability, or reached from one, are new '
            'since the release and need a new host release: '
            '${f.newlyPinned.join(', ')}',
    ],
  ),
  PatchRule(
    'PATCH_PINNED_PACKAGE_CHANGED',
    PatchStage.inputs,
    (f) => [
      for (final e in f.changedPinned.entries)
        if (_onlyLineEndingsOf(f, e.key) case final crlf when crlf.isNotEmpty)
          '${e.key} stays in the host (${e.value.why}), and its Dart sources '
              'differ from the release only in line endings (CRLF/LF): '
              '${_list(crlf)}. Check out the sources with the line endings '
              'the host was built from (git core.autocrlf), then patch again.'
        else
          '${e.key} stays in the host (${e.value.why}), so a patch cannot '
              'change it; a new host release can. To keep the release\'s copy'
              '${e.value.version == null ? '' : ', add to pubspec.yaml:\n'
                        'dependency_overrides:\n  ${e.key}: ${e.value.version}'}',
    ],
    strategies: const {'bytecode'},
  ),
  // The interpreter cannot make FFI calls in an AOT runtime: a module with
  // one would abort the app, whichever tier carried it.
  PatchRule('PATCH_FFI_UNSUPPORTED', PatchStage.compile, (f) {
    final sites = (f.report?['checks'] as Map?)?['ffi'];
    if (sites is! List || sites.isEmpty) return const [];
    final first = sites.first as Map;
    return [
      'Patched code would run FFI in the interpreter (${first['message']} at '
          '${first['file']}:${first['line']}). Move FFI calls into a package the '
          'host keeps, such as a plugin, which a patch may call, or ship a '
          'new host release.',
    ];
  }, strategies: const {'bytecode'}),
  PatchRule(
    'PATCH_UNSAFE',
    PatchStage.code,
    (f) => [
      if (f.report?['status'] != 'compiled')
        '${f.tier == 'lean' ? 'Lean' : 'Whole'}-tier checks failed: '
            '${checkSummary(f.report ?? const {})}; evidence: ${f.evidence}',
    ],
    strategies: const {'bytecode'},
  ),
  // A patch's icon font is subset to the constant IconData it uses, unless
  // the host carries its icon fonts whole.
  PatchRule(
    'PATCH_DYNAMIC_ICON',
    PatchStage.code,
    (f) => [
      if (!f.hostIconsWhole &&
          (f.report?['dynamic_fonts'] as List? ?? const []).isNotEmpty)
        'Non-constant IconData cannot be subset safely; for IconData built '
            'at run time, release a new host built with --no-tree-shake-icons',
    ],
    strategies: const {'bytecode'},
  ),
  // Patch assets lie in front of the host's; they cannot remove one.
  PatchRule(
    'PATCH_ASSET_DELETE_UNSUPPORTED',
    PatchStage.resources,
    (f) => [
      for (final key in f.deletedAssets)
        'Resource deletion requires a new host: $key',
    ],
  ),
  // A checkout with other line endings than the host's (git core.autocrlf)
  // changes the bytes of its text assets and Dart sources. Carried, assets
  // change what the app reads, and a Dart line break escaped in a string
  // keeps its CR, so they are not ignored; alone they are no change anyone
  // made, unless the patch was asked for the assets (--assets).
  PatchRule('PATCH_NO_CHANGES', PatchStage.resources, (f) {
    final dart = f.dartLineEndings.toSet();
    final assets = f.assetsOnlyLineEndings && !f.assetsRequested;
    if (f.changed.isEmpty ||
        !f.changed.every(
          (c) => dart.contains(c) || (assets && c.startsWith('asset:')),
        )) {
      return const [];
    }
    return [
      _onlyLineEndings(
        f,
        assets: assets && f.changed.any((c) => c.startsWith('asset:')),
      ),
    ];
  }),
  // The engine installs patch assets in front of the app bundle; under an
  // engine without that capability every boot of this patch would fail.
  PatchRule(
    'PATCH_ENGINE_UNSUPPORTED',
    PatchStage.resources,
    (f) => [
      if (f.assets.isNotEmpty && !f.engineCapabilities.contains(assetOverlay))
        'Asset changes need a host whose engine installs patch assets '
            '($assetOverlay); rebuild the host with the current '
            'engine, or ship the assets in a host release',
    ],
  ),
  // Warnings: the patch ships, but part of it may not take effect.
  // A native reader asks the platform's asset manager, which knows only the
  // installed app's assets; patch assets live in the engine.
  PatchRule('PATCH_NATIVE_ASSET_READER', PatchStage.resources, (f) {
    final keys = f.changedAssets;
    if (keys.isEmpty || f.nativeAssetReaders.isEmpty) return const [];
    return [
      'Native code of ${_list(f.nativeAssetReaders.entries.map((e) => '${e.key} (${siteText(e.value)})'))} '
          'reads Flutter assets through the platform, which sees the release\'s '
          'copies, not this patch\'s. Changed assets: ${_list(keys)}',
      for (final e in f.assetsPassed.entries)
        '${e.key} is named in ${_list(e.value.map(siteText))} beside an import '
            'of a native asset reader; that use keeps the release\'s copy',
    ];
  }, reject: false),
  // Without the engine's entry hook only main runs the generated entry that
  // installs a patch. With it every engine boots with the patch, and a
  // bytecode patch runs its version of each entry point it carries.
  PatchRule('PATCH_BACKGROUND_ENTRY', PatchStage.resources, (f) {
    if (f.engineCapabilities.contains(isolateEntry)) {
      if (f.strategy == 'so' || !f.codeChanged) return const [];
      final carried = (f.report?['entries'] as List? ?? const [])
          .cast<String>();
      final missed = [
        for (final (name, site) in f.backgroundEntries)
          if (!carried.any(
            (key) =>
                key.startsWith('${_library(site)}#') &&
                (key.endsWith('#$name') || key.endsWith('.$name')),
          ))
            '$name (${siteText(site)})',
      ];
      if (missed.isEmpty) return const [];
      return [
        'Entry points this patch does not carry run the release\'s code in a '
            'separate engine: ${_list(missed)}',
      ];
    }
    final sites = [
      for (final (name, site) in f.backgroundEntries)
        '$name (${siteText(site)})',
      for (final site in f.backgroundRegistrations) siteText(site),
    ];
    if (sites.isEmpty) return const [];
    if (f.strategy == 'so') {
      if (f.changedAssets.isEmpty) return const [];
      return [
        'Entry points started in a separate engine run this patch\'s code but '
            'the release\'s assets: ${_list(sites)}',
      ];
    }
    if (!f.codeChanged && f.changedAssets.isEmpty) return const [];
    return [
      'Entry points started in a separate engine run the release\'s code and '
          'assets, not this patch: ${_list(sites)}',
    ];
  }, reject: false),
  PatchRule(
    'PATCH_ASSET_LINE_ENDINGS',
    PatchStage.resources,
    (f) => [
      if (f.assetLineEndings.isNotEmpty)
        'These assets ship as they are, and the app reads them so; they '
            '${_assetLineEndings(f)}. Unless that is meant, check them out '
            'with the line endings the host was built from (git '
            'core.autocrlf).',
    ],
    reject: false,
  ),
  PatchRule(
    'PATCH_DART_LINE_ENDINGS',
    PatchStage.resources,
    (f) => [
      if (f.dartLineEndings.isNotEmpty)
        'These Dart sources ship as they are; they differ from the release '
            'only in line endings (CRLF/LF): ${_list(f.dartLineEndings)}. '
            'Dart reads a line break in a multi-line string as LF either '
            'way, but one escaped with a backslash keeps its CR, and a file '
            'of a dependency puts the patch in the whole tier. Unless that is '
            'meant, check them out with the line endings the host was built '
            'from (git core.autocrlf).',
    ],
    strategies: const {'bytecode'},
    reject: false,
  ),
  PatchRule(
    'PATCH_RESOURCE_SIZE',
    PatchStage.resources,
    (f) => [
      if (f.resourceBytes > resourceWarnBytes)
        'This patch carries ${(f.resourceBytes / 1048576).toStringAsFixed(1)} MB '
            'of resources, held in memory for the life of the process; largest: '
            '${_list(f.largestResources.map((r) => '${r.$1} (${(r.$2 / 1048576).toStringAsFixed(1)} MB)'), limit: 3)}',
    ],
    reject: false,
  ),
  PatchRule(
    'PATCH_NO_CHANGES',
    PatchStage.result,
    (f) => [
      if (f.changed.isEmpty) 'No Dart, dependency or resource changes detected',
    ],
  ),
];

/// Applies [rules] stage by stage: the first rejection throws, warnings
/// accumulate for the report.
class PatchRules {
  PatchRules([List<PatchRule>? rules]) : rules = rules ?? patchRules;
  final List<PatchRule> rules;
  final List<Map<String, String>> warnings = [];

  void check(PatchStage stage, PatchFacts facts) {
    for (final rule in rules) {
      if (rule.stage != stage || !rule.strategies.contains(facts.strategy)) {
        continue;
      }
      for (final message in rule.findings(facts)) {
        if (rule.reject) throw Failure(rule.code, message);
        warnings.add({'code': rule.code, 'message': message});
      }
    }
  }

  /// The rule table, for documentation and the report.
  static List<Map<String, Object>> describe() => [
    for (final r in patchRules)
      {
        'code': r.code,
        'stage': r.stage.name,
        'strategies': r.strategies.toList()..sort(),
        'severity': r.reject ? 'reject' : 'warn',
      },
  ];
}

/// The first few rejection reasons of a tools report, one line each.
String checkSummary(Map<String, dynamic> report, {int limit = 3}) {
  final lines = <String>[];
  final checks = report['checks'];
  if (checks is Map) {
    for (final entry in checks.entries) {
      if (entry.value is! List) continue;
      for (final row in entry.value as List) {
        if (row is! Map) continue;
        final message = '${row['message'] ?? row['code']}'.split('\n').first;
        lines.add(
          '${entry.key}: ${message.replaceFirst(RegExp(r'^org-dartlang-root:///'), '')}',
        );
      }
    }
  }
  if (lines.isEmpty) return 'see the report';
  final more = lines.length > limit ? ' (+${lines.length - limit} more)' : '';
  return '${lines.take(limit).join('; ')}$more';
}
