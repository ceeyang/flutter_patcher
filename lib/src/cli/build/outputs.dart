import 'dart:io';
import 'dart:convert';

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
