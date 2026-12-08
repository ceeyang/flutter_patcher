import 'dart:io';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../core.dart';
import '../patch/resources.dart';
import '../sdk/abis.dart';
import '../sdk/android.dart';
import '../sdk/android_manifest.dart';
import '../sdk/environment.dart';

/// Checks the Android package at [path] (an APK or an app bundle) that a
/// build or an SO patch made: each ABI's engine ([engines]), the packaged
/// host trust of each ABI, native code of those ABIs only, and the app
/// identity. Extracts each ABI's libapp.so into its directory of
/// [libappDirs] and returns its receipt: application_id, version_code,
/// apk_sha256 and resources are the package's, libapp_sha256 the ABI's.
///
/// [expectedHostTrust] has each ABI's host trust text; null, the package
/// carries none.
Future<Map<AndroidAbi, Map<String, dynamic>>> verifyBuildPackage(
  String path,
  Map<AndroidAbi, String> libappDirs,
  String aapt,
  Commands commands,
  Map<AndroidAbi, Map<String, dynamic>> engines, {
  Map<AndroidAbi, String>? expectedHostTrust,
}) async {
  const code = 'BUILD_APK_INVALID';
  final package = AndroidPackage.of(path);
  final abis = [
    for (final abi in AndroidAbi.all)
      if (libappDirs.containsKey(abi)) abi,
  ];
  require(
    abis.isNotEmpty && abis.length == libappDirs.length,
    code,
    'No Android ABI to verify the ${package.noun} for.',
  );
  // Reuse the verified archive for libapp and resources instead of decoding three times.
  final archive = await verifyAndroidEngine(path, {
    for (final abi in abis)
      abi:
          engines[abi] ??
          (throw Failure(
            'ENGINE_ARTIFACT_MISSING',
            'No ${abi.name} engine release selected.',
          )),
  });
  // Every ABI's asset name is checked: one of an ABI the package was not
  // built for would be read by a device of that ABI.
  for (final abi in AndroidAbi.all) {
    final expected = expectedHostTrust?[abi];
    final trustAssets = archive
        .where((file) => file.name == abi.hostTrustAsset)
        .toList();
    require(
      expected == null
          ? trustAssets.isEmpty
          : trustAssets.length == 1 &&
                utf8.decode(trustAssets.single.content) == expected,
      code,
      'Packaged host trust differs from explicit build policy.',
    );
  }
  // A device installs native code for its ABI only when the package has
  // the engine for that ABI too; a host has it for its own ABI only.
  final foreign = [
    for (final file in archive)
      if (file.isFile &&
          file.name.startsWith('lib/') &&
          !abis.any((abi) => file.name.startsWith('lib/${abi.name}/')))
        file.name,
  ]..sort();
  require(
    foreign.isEmpty,
    code,
    'The ${package.noun} has native code for other ABIs than '
    '${abis.map((abi) => abi.name).join(', ')}, '
    '${abis.length == 1 ? 'the only one a host runs on' : 'the only ones its hosts run on'}: '
    '${foreign.take(5).join(', ')}'
    '${foreign.length > 5 ? ' and ${foreign.length - 5} more' : ''}.',
  );
  final (id, versionCode) = await _identity(path, archive, aapt, commands);
  final libraries = archive
      .where((f) => f.name.startsWith('lib/') && f.name.endsWith('/libapp.so'))
      .toList();
  final apkSha256 = await hashFile(path);
  // Read once libapp.so is known to be there.
  late final resources = resourceReceipt(archive);
  final receipts = <AndroidAbi, Map<String, dynamic>>{};
  for (final abi in abis) {
    final library = libraries.where((f) => f.name == abi.libapp).toList();
    require(
      libraries.length == abis.length && library.length == 1,
      code,
      'Expected exactly one Android ${abi.elfLabel} libapp.so.',
    );
    final out = p.join(libappDirs[abi]!, 'libapp.so');
    await File(out).writeAsBytes(library.single.content);
    receipts[abi] = {
      'application_id': id,
      'version_code': versionCode,
      'apk_sha256': apkSha256,
      'libapp_sha256': await hashFile(out),
      'resources': resources,
    };
  }
  return receipts;
}

/// The application id and versionCode the package at [path] declares.
/// `aapt dump badging` reads an APK's binary XML manifest; an app bundle's
/// is a protocol buffer it cannot read.
Future<(String, String)> _identity(
  String path,
  Iterable<dynamic> archive,
  String aapt,
  Commands commands,
) async {
  const code = 'BUILD_APK_INVALID';
  final package = AndroidPackage.of(path);
  final String? id, versionCode;
  if (package == AndroidPackage.apk) {
    final info = await commands.run(aapt, [
      'dump',
      'badging',
      path,
    ], code: code);
    final match = RegExp(
      "^package: name='([^']+)' versionCode='([0-9]+)'",
      multiLine: true,
    ).firstMatch(info);
    id = match?.group(1);
    versionCode = match?.group(2);
  } else {
    final manifests = [
      for (final file in archive)
        if (file.name == 'manifest/AndroidManifest.xml') file,
    ];
    final attributes = manifests.length == 1
        ? manifestAttributes(manifests.single.content as List<int>)
        : const <String, String>{};
    id = attributes['package'];
    versionCode = attributes['versionCode'];
  }
  require(
    id != null &&
        id.isNotEmpty &&
        versionCode != null &&
        RegExp(r'^[0-9]+$').hasMatch(versionCode),
    code,
    'Cannot read the ${package.noun}\'s package and versionCode.',
  );
  return (id!, versionCode!);
}

/// The receipt field, inside `build_inputs`, that holds an SO host's
/// [dartSourcesDigest].
const dartSourcesKey = 'dart_sources_sha256';

/// A digest of every Dart source `flutter build` compiled into the libapp.so
/// of the build copy [project], whose package config is [packages]: null
/// when the build does not tell them all.
///
/// The sources are those the compiler read (the depfile of Flutter's kernel
/// step): the application, every package, the generated entry and Flutter's
/// plugin registrant. Each is named by its package and its path in it, and
/// each package by the language version it compiles as, so the digest is
/// the same wherever, and as whichever user, the same sources are built.
///
/// libapp.so itself is not: Flutter compiles the entry and the registrant
/// under their file URIs, so it holds the directory of its build, and the
/// Flutter Gradle plugin passes no `--filesystem-root` on. An SO host
/// records this digest, and a rebuild with the same digest and the host's
/// own build inputs is the host's code, whatever its bytes.
///
/// [caseInsensitive] is whether paths are compared without regard to case,
/// as on Windows; the names in the digest keep the case they have.
Future<String?> dartSourcesDigest(
  String project,
  String packages, {
  bool? caseInsensitive,
}) async {
  final fold = caseInsensitive ?? Platform.isWindows;
  final builds = Directory(p.join(project, '.dart_tool', 'flutter_build'));
  if (!await builds.exists()) return null;
  final depfiles = [
    await for (final entry in builds.list(followLinks: false))
      if (entry is Directory)
        File(p.join(entry.path, 'kernel_snapshot_program.d')),
  ].where((file) => file.existsSync()).toList();
  if (depfiles.length != 1) return null;
  final sources = _depfileInputs(await depfiles.single.readAsString());
  if (sources.isEmpty) return null;

  String normal(String path) => p.normalize(p.absolute(path));
  String key(String path) => fold ? path.toLowerCase() : path;

  final config = File(packages).absolute;
  // Longest root first: a package inside another's directory owns its files.
  final roots = <(String, String, String)>[
    for (final row in (await readObject(config.path))['packages'] as List)
      (
        '${normal(config.uri.resolve('${(row['rootUri'] as String).replaceFirst(RegExp(r'/+$'), '')}/').toFilePath())}${p.separator}',
        row['name'] as String,
        '${row['languageVersion']}',
      ),
  ]..sort((a, b) => b.$1.length.compareTo(a.$1.length));
  final lines = <String>{};
  for (final source in sources) {
    final path = normal(source);
    final root = roots
        .where((r) => key(path).startsWith(key(r.$1)))
        .firstOrNull;
    if (root == null || !await File(source).exists()) return null;
    lines
      ..add('language ${root.$2} ${root.$3}')
      ..add(
        '${root.$2}/${p.split(path.substring(root.$1.length)).join('/')} '
        '${await hashFile(source)}',
      );
  }
  return sha256
      .convert(utf8.encode((lines.toList()..sort()).join('\n')))
      .toString();
}

/// The inputs a depfile names: paths separated by spaces, after the output
/// and its colon, with a backslash before each space and backslash of a
/// path.
List<String> _depfileInputs(String text) {
  final tokens = <String>[];
  final token = StringBuffer();
  for (var i = 0; i < text.length; i++) {
    final c = text[i];
    if (c == r'\' && i + 1 < text.length && !'\r\n'.contains(text[i + 1])) {
      token.write(text[++i]);
    } else if (' \r\n'.contains(c) || c == r'\') {
      if (token.isNotEmpty) tokens.add(token.toString());
      token.clear();
    } else {
      token.write(c);
    }
  }
  if (token.isNotEmpty) tokens.add(token.toString());
  final colon = tokens.indexWhere((t) => t.endsWith(':'));
  return colon < 0 ? const [] : tokens.sublist(colon + 1);
}

/// Whether the build copy [project] compiled exactly the Dart sources the
/// host of [receipt] was built from. False for a host built before the
/// digest was recorded: only its libapp.so tells, and that names the
/// directory it was built in.
Future<bool> compiledHostSources(
  Map<String, dynamic> receipt,
  String project,
  String packages,
) async =>
    recordedDartSources(receipt, await dartSourcesDigest(project, packages));

/// Whether [digest] (a [dartSourcesDigest]) is the one the host of
/// [receipt] recorded. False for a host built before the digest was
/// recorded, or a null [digest].
bool recordedDartSources(Map<String, dynamic> receipt, String? digest) {
  final inputs = receipt['build_inputs'];
  final recorded = inputs is Map ? inputs[dartSourcesKey] : null;
  return recorded is String && digest == recorded;
}
