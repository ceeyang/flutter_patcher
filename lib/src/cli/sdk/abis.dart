import '../core.dart';

/// An Android ABI a host can ship: its engine release kind, Maven artifact,
/// SDK layout and native ELF identity.
class AndroidAbi {
  final String name, targetPlatform, engineKind, mavenId, sdkDir;
  final String hostTrustAsset;

  /// How an ELF mismatch names the ABI (arm64's message predates the table).
  final String elfLabel;

  /// ELF `EI_CLASS` (1 = 32-bit, 2 = 64-bit) and `e_machine`.
  final int elfClass, elfMachine;

  const AndroidAbi._(
    this.name,
    this.targetPlatform,
    this.engineKind,
    this.mavenId,
    this.sdkDir,
    this.elfClass,
    this.elfMachine,
    this.hostTrustAsset,
    this.elfLabel,
  );

  static const arm64 = AndroidAbi._(
    'arm64-v8a',
    'android-arm64',
    'engine',
    'arm64_v8a_release',
    'android-arm64-release',
    2,
    183,
    'assets/flutter_patcher/host-trust.json',
    'arm64',
  );
  static const armeabiV7a = AndroidAbi._(
    'armeabi-v7a',
    'android-arm',
    'engine-armeabi-v7a',
    'armeabi_v7a_release',
    'android-arm-release',
    1,
    40,
    'assets/flutter_patcher/host-trust-armeabi-v7a.json',
    'armeabi-v7a',
  );

  /// Canonical order.
  static const all = [arm64, armeabiV7a];

  String get engineJar =>
      'libflutter-${mavenId.replaceFirst(RegExp(r'_release$'), '')}-release.jar';
  String get libflutter => 'lib/$name/libflutter.so';
  String get libapp => 'lib/$name/libapp.so';

  static AndroidAbi of(String name) {
    for (final abi in all) {
      if (abi.name == name) return abi;
    }
    throw Failure('BUILD_CONFIG_INVALID', 'Unsupported Android ABI: $name');
  }

  /// The ABIs of a `--target-platform` list, once each in canonical order.
  static List<AndroidAbi> parseTargetPlatforms(String csv) {
    final wanted = <String>{};
    for (final part in csv.split(',')) {
      final platform = part.trim();
      require(
        all.any((abi) => abi.targetPlatform == platform),
        'BUILD_CONFIG_INVALID',
        'Unsupported target platform "$platform"; use android-arm64 '
            'and/or android-arm.',
      );
      wanted.add(platform);
    }
    return [
      for (final abi in all)
        if (wanted.contains(abi.targetPlatform)) abi,
    ];
  }

  static AndroidAbi? ofEngineKind(String kind) {
    for (final abi in all) {
      if (abi.engineKind == kind) return abi;
    }
    return null;
  }
}

/// Whether [bytes] begin a little-endian ELF shared object of [abi].
bool isElf(List<int> bytes, AndroidAbi abi) =>
    bytes.length > 20 &&
    bytes[0] == 0x7f &&
    bytes[1] == 0x45 &&
    bytes[2] == 0x4c &&
    bytes[3] == 0x46 &&
    bytes[4] == abi.elfClass &&
    bytes[5] == 1 &&
    bytes[18] == abi.elfMachine &&
    bytes[19] == 0;

/// Engine releases of one host's ABIs must come from the same engine and
/// patch set, or the host would mix Flutter runtimes. The manifests must
/// already have passed `checkManifest`: their fields are read unguarded.
void checkEnginesCompatible(Map<AndroidAbi, Map<String, dynamic>> manifests) {
  if (manifests.length < 2) return;
  String patches(Map<String, dynamic> m) => (m['patches'] as List)
      .map((p) => '${(p as Map)['file']}:${p['sha256']}')
      .join(',');
  final first = manifests.entries.first;
  for (final entry in manifests.entries.skip(1)) {
    require(
      entry.value['flutter_version'] == first.value['flutter_version'] &&
          entry.value['engine_commit'] == first.value['engine_commit'] &&
          entry.value['engine_stamp'] == first.value['engine_stamp'] &&
          entry.value['engine_api'] == first.value['engine_api'] &&
          '${entry.value['capabilities']}' == '${first.value['capabilities']}',
      'ENGINE_MANIFEST_INVALID',
      '${entry.key.name} and ${first.key.name} engines are from different '
          'engine builds.',
    );
    require(
      patches(entry.value) == patches(first.value),
      'ENGINE_MANIFEST_INVALID',
      '${entry.key.name} and ${first.key.name} engines carry different '
          'patch sets.',
    );
  }
}

/// The warning (`WARNING: <code>: <message>`) a bytecode host or patch of
/// armeabi-v7a gets, or null: only SO hosts are verified on 32-bit ARM.
String? armeabiV7aBytecodeWarning(String? strategy, Iterable<String> abis) =>
    strategy == 'bytecode' && abis.contains(AndroidAbi.armeabiV7a.name)
    ? 'WARNING: ARMEABI_V7A_BYTECODE: bytecode patches for armeabi-v7a hosts '
          'are not verified on 32-bit ARM devices and crashed after loading '
          'in emulator tests; SO hosts (--strategy so) are verified there.'
    : null;
