import 'dart:convert';

import '../core.dart';

/// The Dart `Abi` of each Android ABI a package of several hosts carries.
const _dartAbis = {'arm64-v8a': 'androidArm64', 'armeabi-v7a': 'androidArm'};

/// The generated main of a host, trusting patch key [key] (`-` for none, and
/// unsigned patch files): it runs [PatchBootstrap] before the app's own
/// main. A bytecode host also retains the runtime that loads modules; an SO
/// host ([modules] false) runs a patch as its whole libapp.so and only
/// receives the patch's resources.
///
/// [fingerprints] has the fingerprint of each host (by ABI) the package
/// carries. One host has it as a constant, as every host always had; a
/// package of several Android hosts picks that of the ABI it runs as.
///
/// It also declares what an engine with the patcher entry hook asks for
/// every other entry point: `flutterPatcherEntry`, which boots a background
/// isolate the same way, and the app's entry library, where entry points
/// named without a library are found.
String bootstrapSource(
  String package,
  String entry,
  Map<String, String> fingerprints,
  String key, {
  bool modules = true,
}) {
  final hash = RegExp(r'^[0-9a-f]{64}$');
  require(
    RegExp(r'^[a-zA-Z_][a-zA-Z_0-9]*$').hasMatch(package) &&
        fingerprints.isNotEmpty &&
        fingerprints.values.every(hash.hasMatch) &&
        (fingerprints.length == 1 ||
            fingerprints.keys.every(_dartAbis.containsKey)),
    'BUILD_CONFIG_INVALID',
    'Invalid bootstrap identity.',
  );
  final library = jsonEncode('package:$package/$entry').replaceAll(r'$', r'\$');
  final loader = modules ? ', loadModule: loadModule' : '';
  final single = fingerprints.length == 1;
  final cases = [
    for (final abi in _dartAbis.keys)
      if (fingerprints[abi] case final fingerprint?)
        "Abi.${_dartAbis[abi]} => '$fingerprint'",
  ];
  final identity = single
      ? 'const _fingerprint = ${jsonEncode(fingerprints.values.single)};\n'
      : 'final _fingerprint = switch (Abi.current()) { '
            "${cases.join(', ')}, _ => '' };\n";
  return '${single ? '' : "import 'dart:ffi' show Abi;\n"}'
      "import 'package:flutter_patcher/src/patch_bootstrap.dart';\n"
      '${modules ? "import 'package:dynamic_modules/dynamic_modules.dart';\n"
                "import 'package:dynamic_modules/host.dart' as host;\n" : ''}'
      'import $library as app;\n'
      '$identity'
      'const _publicKey = ${jsonEncode(key)};\n'
      'Future<void> main() { ${modules ? 'host.retainRuntime(); ' : ''}'
      'return PatchBootstrap.run(original: app.main,\n'
      '  fingerprint: _fingerprint, publicKeyBase64: _publicKey$loader); }\n'
      "@pragma('vm:entry-point')\n"
      'const flutterPatcherAppLibrary = $library;\n'
      "@pragma('vm:entry-point')\n"
      'Function? flutterPatcherEntry(String key, Function? original, bool start) =>\n'
      '    PatchBootstrap.entry(key, original, start: start,\n'
      '        fingerprint: _fingerprint, publicKeyBase64: _publicKey$loader);\n';
}
