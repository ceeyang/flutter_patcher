import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../core.dart';
import '../baseline/manifest.dart';
import '../sdk/host.dart';

/// The engine capability that installs patch assets in front of the app
/// bundle.
const assetOverlay = 'asset_overlay';

/// The engine capability that boots every engine's isolate with the patch:
/// it asks the generated `flutterPatcherEntry` for each entry point but main.
const isolateEntry = 'isolate_entry';

void assetKey(String key) {
  require(
    key.isNotEmpty &&
        !key.contains('\\') &&
        !key.contains(':') &&
        !key.contains('\u0000') &&
        !key.startsWith('/') &&
        key.split('/').every((s) => s.isNotEmpty && s != '.' && s != '..'),
    'PATCH_ASSET_INVALID',
    'Unsafe asset key: $key',
  );
}

/// The name the framework asks the engine for the asset [key] by
/// (`rootBundle.load`, `ImmutableBuffer.fromAsset`): the manifest key as an
/// encoded URI path, `assets/a b.txt` as `assets/a%20b.txt`. `flutter build`
/// names the asset's file in the bundle so, and the engine looks a patch's
/// assets up by the name it is asked for, so a patch carries them under it.
String assetFileName(String key) => Uri(path: Uri.encodeFull(key)).path;

/// The icon font families flutter_tools subsets even when the app uses no
/// icon of them, and the one code point it keeps of each, read from the
/// icon tree shaker of the Flutter SDK at [sdk] (its
/// `_kKnownIconFontFallbackCodePoints`); empty for an SDK without them.
Future<Map<String, int>> iconFontFallbacks(String sdk) async {
  final shaker = File(
    p.join(
      sdk,
      'packages/flutter_tools/lib/src/build_system/targets/icon_tree_shaker.dart',
    ),
  );
  if (!await shaker.exists()) return const {};
  final table = RegExp(
    r'_kKnownIconFontFallbackCodePoints\s*=\s*<String,\s*int>\{([^}]*)\}',
  ).firstMatch(await shaker.readAsString());
  if (table == null) return const {};
  return {
    for (final row in RegExp(
      r'''['"]([^'"]+)['"]\s*:\s*(0x[0-9a-fA-F]+|\d+)''',
    ).allMatches(table[1]!))
      row[1]!: int.parse(row[2]!),
  };
}

/// Whether [bytes] are the file whose SHA-256 is [digest] but for line
/// endings: with every CRLF made LF, or every LF made CRLF, as Git's
/// `core.autocrlf` checks text out.
bool differsOnlyInLineEndings(List<int> bytes, String digest) {
  // Without a line feed there is no line ending to differ in.
  if (!bytes.contains(0x0a)) return false;
  final lf = BytesBuilder(copy: false), crlf = BytesBuilder(copy: false);
  for (var i = 0; i < bytes.length; i++) {
    final b = bytes[i];
    if (b == 0x0d && i + 1 < bytes.length && bytes[i + 1] == 0x0a) continue;
    lf.addByte(b);
    if (b == 0x0a) crlf.addByte(0x0d);
    crlf.addByte(b);
  }
  return sha256.convert(lf.takeBytes()).toString() == digest ||
      sha256.convert(crlf.takeBytes()).toString() == digest;
}

/// Flutter AssetManifest.bin uses StandardMessageCodec. Only its data types
/// are accepted, with bounded lengths, nesting, exact EOF and duplicate checks.
class AssetCodec {
  AssetCodec(this.bytes);
  final Uint8List bytes;
  int offset = 0;
  late final ByteData data = ByteData.sublistView(bytes);
  void need(int count) {
    require(
      count >= 0 && offset + count <= bytes.length,
      'PATCH_ASSET_INVALID',
      'Truncated asset manifest',
    );
  }

  int byte() {
    need(1);
    return bytes[offset++];
  }

  int size() {
    final n = byte();
    if (n < 254) return n;
    need(n == 254 ? 2 : 4);
    final value = n == 254
        ? data.getUint16(offset, Endian.host)
        : data.getUint32(offset, Endian.host);
    offset += n == 254 ? 2 : 4;
    require(
      value <= 65536,
      'PATCH_ASSET_INVALID',
      'Asset manifest collection too large',
    );
    return value;
  }

  Object? read([int depth = 0]) {
    require(
      depth < 16,
      'PATCH_ASSET_INVALID',
      'Asset manifest nesting too deep',
    );
    switch (byte()) {
      case 0:
        return null;
      case 3:
        need(4);
        final n = data.getInt32(offset, Endian.host);
        offset += 4;
        return n;
      case 6:
        offset = (offset + 7) & ~7;
        need(8);
        final n = data.getFloat64(offset, Endian.host);
        offset += 8;
        return n;
      case 7:
        final n = size();
        need(n);
        final s = utf8.decode(bytes.sublist(offset, offset + n));
        offset += n;
        return s;
      case 12:
        return List.generate(size(), (_) => read(depth + 1));
      case 13:
        final result = <String, Object?>{}, n = size();
        for (var i = 0; i < n; i++) {
          final key = read(depth + 1);
          require(
            key is String && !result.containsKey(key),
            'PATCH_ASSET_INVALID',
            'Duplicate/invalid manifest key',
          );
          result[key as String] = read(depth + 1);
        }
        return result;
      default:
        throw Failure(
          'PATCH_ASSET_INVALID',
          'Unsupported asset manifest value',
        );
    }
  }

  static Map<String, dynamic> decode(List<int> bytes) {
    final reader = AssetCodec(Uint8List.fromList(bytes)),
        result = reader.read();
    require(
      result is Map && reader.offset == bytes.length,
      'PATCH_ASSET_INVALID',
      'Invalid asset manifest',
    );
    return Map<String, dynamic>.from(result as Map);
  }

  static List<int> encode(Object? value) {
    final out = <int>[];
    void size(int n) {
      require(
        n <= 65536,
        'PATCH_ASSET_INVALID',
        'Asset manifest collection too large',
      );
      if (n < 254) {
        out.add(n);
      } else {
        final b = ByteData(n <= 65535 ? 2 : 4);
        if (n <= 65535) {
          b.setUint16(0, n, Endian.host);
          out.add(254);
        } else {
          b.setUint32(0, n, Endian.host);
          out.add(255);
        }
        out.addAll(b.buffer.asUint8List());
      }
    }

    void write(Object? v) {
      if (v == null) {
        out.add(0);
      } else if (v is String) {
        final s = utf8.encode(v);
        out.add(7);
        size(s.length);
        out.addAll(s);
      } else if (v is int) {
        out.add(3);
        final b = ByteData(4)..setInt32(0, v, Endian.host);
        out.addAll(b.buffer.asUint8List());
      } else if (v is double) {
        out.add(6);
        while (out.length % 8 != 0) {
          out.add(0);
        }
        final b = ByteData(8)..setFloat64(0, v, Endian.host);
        out.addAll(b.buffer.asUint8List());
      } else if (v is List) {
        out.add(12);
        size(v.length);
        for (final x in v) {
          write(x);
        }
      } else if (v is Map) {
        out.add(13);
        size(v.length);
        for (final k in v.keys.toList()..sort()) {
          write(k);
          write(v[k]);
        }
      } else {
        throw Failure('PATCH_ASSET_INVALID', 'Unsupported manifest value');
      }
    }

    write(value);
    return out;
  }
}

Map<String, dynamic> resourceReceipt(Archive archive) {
  final files = <String, dynamic>{};
  Map<String, dynamic> manifest = {};
  for (final f in archive) {
    if (!f.isFile || !f.name.startsWith('assets/flutter_assets/')) continue;
    final key = f.name.substring('assets/flutter_assets/'.length);
    assetKey(key);
    final raw = f.content as List<int>;
    require(
      !files.containsKey(key),
      'PATCH_ASSET_INVALID',
      'Duplicate APK asset',
    );
    // NOTICES.Z is gzip, whose header records the building OS (zlib OS_CODE):
    // identify it by the license text, so hosts agree.
    final bytes = key == 'NOTICES.Z' ? gzip.decode(raw) : raw;
    files[key] = {
      'sha256': sha256.convert(bytes).toString(),
      'length': bytes.length,
    };
    if (key == 'AssetManifest.bin') manifest = AssetCodec.decode(bytes);
  }
  return {'schema': 1, 'files': files, 'manifest': manifest};
}

class PatchResources {
  PatchResources(this.bundle, this.work, this.commands, this.sdk);
  final String bundle, work, sdk;
  final Commands commands;
  final Map<String, List<int>> entries = {};
  final List<Map<String, dynamic>> assets = [], fonts = [];

  /// The asset manifest keys of [assets], as the developer wrote them. A row
  /// of [assets] names its asset as the engine is asked for it
  /// ([assetFileName]).
  final List<String> keys = [];

  /// Release asset keys (or image variants) the current bundle lacks.
  final List<String> deleted = [];

  /// Asset keys carried whose bytes differ from the host's only in line
  /// endings (CRLF against LF), as a checkout with another `core.autocrlf`
  /// leaves text files. They are carried all the same: the app reads them.
  final List<String> lineEndings = [];

  /// Whether those are all the assets carried differ in: every other one
  /// is the host's own, and so is every manifest entry.
  bool onlyLineEndings = false;

  /// The bundle's font file of each of [fonts], in their order.
  final List<String> fontSources = [];

  /// Font files of the bundle the host carries as a subset
  /// ([markHostSubsets]), and the code points each subset keeps.
  final Map<String, Set<int>> hostSubsets = {};

  int _subsets = 0;

  /// The font [source] of the bundle, subset to [points] by the SDK's
  /// font-subset, as Flutter's icon tree shaker does it.
  Future<List<int>> _subset(String source, Set<int> points) async {
    final output = p.join(work, 'font-${_subsets++}.otf');
    final host = HostIdentity.current();
    final binary = p.join(sdk, host.toolchain(host.exe('font-subset')));
    require(
      await File(binary).exists(),
      'FONT_SUBSET_FAILED',
      'SDK font-subset is missing',
    );
    await commands.run(
      binary,
      [output, p.join(bundle, source)],
      inputBytes: utf8.encode((points.toList()..sort()).join(' ')),
      code: 'FONT_SUBSET_FAILED',
    );
    require(
      await File(output).exists() && await File(output).length() > 0,
      'FONT_SUBSET_FAILED',
      'font-subset produced no font',
    );
    return File(output).readAsBytes();
  }

  /// Finds the font files a host that subsets its icon fonts carries as
  /// Flutter's subset of the very file in the bundle. [hostIcons] are the
  /// host's constant IconData, [hostFiles] its resource inventory.
  ///
  /// `flutter build` of the host subset every single-font family its code
  /// has constant IconData of, and the families flutter_tools subsets even
  /// when no icon of them is used ([iconFontFallbacks]: MaterialIcons and
  /// CupertinoIcons today). The bundle a bytecode patch compares is built
  /// without subsetting, so such a file never equals the host's, and an
  /// unchanged project would carry it in every patch. Here the bundle's
  /// file is subset the same way; when that gives the host's bytes, the
  /// font file itself has not changed, and [collect] and [collectFonts]
  /// take it for the host's. Anything else stays a difference: a font file
  /// that did change is still carried.
  Future<void> markHostSubsets(
    List<dynamic>? hostIcons,
    Map<dynamic, dynamic> hostFiles,
  ) async {
    final fontFile = File(p.join(bundle, 'FontManifest.json'));
    if (!await fontFile.exists()) return;
    final used = <String, Set<int>>{};
    for (final raw in hostIcons ?? const []) {
      final family = raw['fontFamily'], package = raw['fontPackage'];
      if (family is! String || raw['codePoint'] is! int) continue;
      used
          .putIfAbsent(
            package == null ? family : 'packages/$package/$family',
            () => {},
          )
          .add(raw['codePoint'] as int);
    }
    Map<String, int>? fallbacks;
    for (final definition
        in jsonDecode(await fontFile.readAsString()) as List) {
      final family = definition['family'] as String,
          sources = definition['fonts'] as List;
      // Flutter subsets a family of one font file only.
      if (sources.length != 1) continue;
      final source = sources.single['asset'] as String;
      final host = hostFiles[source]?['sha256'];
      if (host == null || !await File(p.join(bundle, source)).exists()) {
        continue;
      }
      if (sha256.convert(await read(source)).toString() == host) continue;
      fallbacks ??= await iconFontFallbacks(sdk);
      final fallback = fallbacks[family];
      for (final points in [
        used[family],
        if (fallback != null) {fallback},
      ]) {
        if (points == null || points.isEmpty) continue;
        if (sha256.convert(await _subset(source, points)).toString() == host) {
          hostSubsets[source] = points;
          break;
        }
      }
    }
  }

  /// The file [name] of the bundle: a font or a manifest by its name, an
  /// asset by the name [bundleFile] gives.
  Future<List<int>> read(String name) async {
    assetKey(name);
    final file = File(p.join(bundle, name));
    await rejectLinks(file.path);
    require(
      await file.exists() && await file.length() <= 64 * 1024 * 1024,
      'PATCH_ASSET_INVALID',
      'Missing or oversized resource: $name',
    );
    return file.readAsBytes();
  }

  /// The bundle file of the asset [key], which is also its entry in a host's
  /// resource inventory. `flutter build` writes it under the key's encoded
  /// URI path; a key whose characters it encodes otherwise than the
  /// framework does is still found.
  Future<String> bundleFile(String key) async {
    assetKey(key);
    final asked = assetFileName(key);
    for (final name in {asked, Uri(pathSegments: key.split('/')).path, key}) {
      if (await File(p.join(bundle, name)).exists()) return name;
    }
    return asked;
  }

  /// Carries the asset [key] with [bytes], under the name the engine is
  /// asked for it by.
  void addAsset(String key, List<int> bytes) {
    assetKey(key);
    final name = assetFileName(key);
    assetKey(name);
    final path = 'assets/$name';
    require(
      !entries.containsKey(path),
      'PATCH_ASSET_INVALID',
      'Duplicate resource: $key',
    );
    entries[path] = bytes;
    keys.add(key);
    assets.add({
      'key': name,
      'path': path,
      'length': bytes.length,
      'sha256': sha256.convert(bytes).toString(),
    });
  }

  Future<void> collect(
    Map<String, dynamic> baseline,
    List<String> requested,
  ) async {
    require(
      baseline['schema'] == 1 &&
          baseline['files'] is Map &&
          baseline['manifest'] is Map,
      'PATCH_BASELINE_INCOMPATIBLE',
      'Baseline lacks resource inventory; rebuild host',
    );
    final old = Map<String, dynamic>.from(baseline['manifest'] as Map);
    final current = AssetCodec.decode(await read('AssetManifest.bin'));
    Set<String> variants(Map<String, dynamic> manifest, String key) {
      final rows = manifest[key];
      require(
        rows is List,
        'PATCH_ASSET_INVALID',
        'Asset is not declared: $key',
      );
      return {key, for (final row in rows as List) row['asset'] as String};
    }

    // Overlays cannot delete a resource or an image variant from the host;
    // the rules reject such a patch.
    for (final key in old.keys) {
      if (!current.containsKey(key) ||
          !variants(current, key).containsAll(variants(old, key))) {
        deleted.add(key);
      }
    }
    final selected = <String>{};
    require(
      requested.toSet().length == requested.length,
      'PATCH_ASSET_INVALID',
      'Duplicate --assets key',
    );
    for (final key in requested) {
      assetKey(key);
      variants(current, key);
      selected.add(key);
    }
    if (requested.isEmpty) {
      for (final key in current.keys) {
        for (final variant in variants(current, key)) {
          final file = await bundleFile(variant);
          // The host's subset of this very font file: no change.
          if (hostSubsets.containsKey(file)) continue;
          final bytes = await read(file);
          if ((baseline['files'] as Map)[file]?['sha256'] !=
              sha256.convert(bytes).toString()) {
            selected.add(key);
          }
        }
        if (canonical(old[key]) != canonical(current[key])) selected.add(key);
      }
    }
    final keys = {for (final k in selected) ...variants(current, k)}.toList()
      ..sort();
    final hostFiles = baseline['files'] as Map;
    // Whether anything carried differs from the host beyond line endings.
    var real = selected.any((k) => canonical(old[k]) != canonical(current[k]));
    for (final key in keys) {
      final file = await bundleFile(key);
      final bytes = await read(file);
      addAsset(key, bytes);
      final host = hostFiles[file]?['sha256'];
      if (hostSubsets.containsKey(file) ||
          host == sha256.convert(bytes).toString()) {
        continue;
      }
      if (host is String && differsOnlyInLineEndings(bytes, host)) {
        lineEndings.add(key);
      } else {
        real = true;
      }
    }
    onlyLineEndings = lineEndings.isNotEmpty && !real;
    if (selected.isNotEmpty) {
      final merged = {...old, for (final key in selected) key: current[key]};
      addAsset('AssetManifest.bin', AssetCodec.encode(merged));
    }
  }

  /// Fonts the patch must carry. [hostIcons] (lean tier) are the icons the
  /// host program references: the host ships its icon font tree-shaken to
  /// them, and a patch font replaces the whole family, so a subset keeps them
  /// too, and none ships when the host's already covers the module. A font
  /// whose bytes equal the host's ([hostFiles], the resource inventory) is
  /// already loaded by the host and is not carried.
  ///
  /// With [wholeFamilies] (an SO patch, whose bundle was built with its own
  /// code and already subsets the icon font to it, or a patch of a host whose
  /// icon fonts are whole) every font file whose bytes differ from the
  /// host's ships as built.
  Future<void> collectFonts(
    List<dynamic> icons, {
    List<dynamic>? hostIcons,
    Map<dynamic, dynamic> hostFiles = const {},
    bool wholeFamilies = false,
  }) async {
    final fontFile = File(p.join(bundle, 'FontManifest.json'));
    final definitions = await fontFile.exists()
        ? jsonDecode(await fontFile.readAsString()) as List
        : <dynamic>[];
    final groups = <String, Set<int>>{};
    final fallbackFamilies = <String>{};
    for (final raw in icons) {
      final family = raw['fontFamily'],
          package = raw['fontPackage'],
          point = raw['codePoint'];
      require(
        (family == null || family is String) &&
            point is int &&
            point >= 0 &&
            point <= 0x10ffff,
        'FONT_SUBSET_FAILED',
        'IconData must identify a valid code point',
      );
      for (final fallback in raw['fontFamilyFallback'] as List? ?? []) {
        fallbackFamilies.add(
          package == null ? fallback as String : 'packages/$package/$fallback',
        );
      }
      // Icon builds a non-inheriting TextStyle. A null family uses system
      // fallback (e.g. Flutter's U+1F74A debug icon), not a bundled icon font.
      if (family == null) continue;
      final name = package == null
          ? family as String
          : 'packages/$package/$family';
      groups.putIfAbsent(name, () => {}).add(point as int);
    }
    final hostGroups = <String, Set<int>>{};
    for (final raw in hostIcons ?? const []) {
      final family = raw['fontFamily'], package = raw['fontPackage'];
      if (family is! String || raw['codePoint'] is! int) continue;
      hostGroups
          .putIfAbsent(
            package == null ? family : 'packages/$package/$family',
            () => {},
          )
          .add(raw['codePoint'] as int);
    }
    final found = <String>{};
    for (final definition in definitions) {
      final family = definition['family'] as String,
          sources = definition['fonts'] as List;
      // Only the SDK's dedicated Material icon face is known to be icon-only.
      // Custom/package families may also be used by Text and must remain whole.
      final points =
          wholeFamilies ||
              fallbackFamilies.contains(family) ||
              family != 'MaterialIcons' ||
              sources.length != 1 ||
              sources.single['asset'] != 'fonts/MaterialIcons-Regular.otf'
          ? null
          : groups[family];
      // Framework material font is needed only when referenced. Text fonts are
      // carried whole because IconData does not describe their glyph usage.
      if (!wholeFamilies &&
          family == 'MaterialIcons' &&
          !groups.containsKey(family) &&
          !fallbackFamilies.contains(family)) {
        continue;
      }
      found.add(family);
      require(
        points == null || sources.length == 1,
        'FONT_SUBSET_FAILED',
        'Ambiguous icon font family: $family',
      );
      final shipped = hostGroups[family];
      if (points != null && hostIcons != null) {
        if (shipped != null && shipped.containsAll(points)) continue;
        points.addAll(shipped ?? const <int>{});
      }
      for (var i = 0; i < sources.length; i++) {
        final source = sources[i]['asset'] as String;
        var bytes = await read(source);
        if (points == null &&
            sha256.convert(bytes).toString() == hostFiles[source]?['sha256']) {
          continue;
        }
        // The host has this very file, subset: nothing to carry while its
        // glyphs cover the patch's icons. Otherwise the whole file ships.
        if (points == null &&
            (hostSubsets[source]?.containsAll(groups[family] ?? const {}) ??
                false)) {
          continue;
        }
        if (points != null) bytes = await _subset(source, points);
        final path =
            'fonts/${sha256.convert(utf8.encode('$family/$i')).toString()}.otf';
        entries[path] = bytes;
        fontSources.add(source);
        fonts.add({
          'family': family,
          'path': path,
          'length': bytes.length,
          'sha256': sha256.convert(bytes).toString(),
          if (points != null) 'codepoints': points.length,
          'subset': points != null,
        });
      }
    }
    // A family the host's own code names and its bundle never had draws on
    // the device as it does without the patch: nothing to carry. Any other
    // family the patch names must be in the bundle.
    final missing = groups.keys.where((f) => !found.contains(f)).toSet()
      ..removeWhere(hostGroups.containsKey);
    require(
      missing.isEmpty,
      'FONT_SUBSET_FAILED',
      'Icon font is not in the Flutter bundle: '
          '${(missing.toList()..sort()).join(', ')}. Declare it under '
          'flutter: fonts in pubspec.yaml, or depend on the package that '
          'has it',
    );
  }
}
