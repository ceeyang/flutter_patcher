import 'dart:io';
import 'dart:convert';

import 'package:test/test.dart';
import 'package:path/path.dart' as p;
import 'package:crypto/crypto.dart';
import 'package:flutter_patcher/src/cli/patch/resources.dart';
import 'package:flutter_patcher/src/cli/patch/package.dart';
import 'package:flutter_patcher/src/cli/core.dart';
import 'package:flutter_patcher/src/cli/sdk/host.dart';

/// Stands in for the SDK's font-subset: the output names the font it read
/// and the code points it was given, so equal inputs give equal bytes.
class FontSubsetFixture extends Commands {
  FontSubsetFixture(super.cache);
  @override
  Future<String> run(
    String executable,
    List<String> args, {
    String? cwd,
    List<int>? inputBytes,
    String code = 'TOOL_FAILED',
    Duration timeout = const Duration(minutes: 15),
    Map<String, String>? extraEnvironment,
  }) async {
    expect(p.basenameWithoutExtension(executable), 'font-subset');
    await File(args[0]).writeAsString(
      'subset of [${await File(args[1]).readAsString()}] to '
      '${utf8.decode(inputBytes!)}',
    );
    return '';
  }
}

Map<String, dynamic> _manifest(Iterable<String> keys) => {
  for (final key in keys)
    key: [
      {'asset': key},
    ],
};

void main() {
  test('resource manifest mismatch is rejected before signing', () async {
    final dir = await Directory.systemTemp.createTemp('resources-package-');
    addTearDown(() => dir.delete(recursive: true));
    final module = File(p.join(dir.path, 'module.bc'));
    await module.writeAsBytes([1]);
    await expectLater(
      packPatch(
        kind: 'bytecode',
        code: module.path,
        metadata: {},
        extraEntries: {
          'assets/a': [1],
        },
        assets: [
          {'key': '../a', 'path': 'assets/a', 'length': 1, 'sha256': 'bad'},
        ],
      ),
      throwsA(isA<Failure>()),
    );
    await expectLater(
      packPatch(
        kind: 'bytecode',
        code: module.path,
        metadata: {},
        extraEntries: {
          'assets/a': [1],
        },
        assets: [
          {'key': 'a', 'path': 'assets/a', 'length': 1, 'sha256': 'bad'},
        ],
      ),
      throwsA(isA<Failure>()),
    );
  });
  test(
    'manifest codec roundtrip with image variants and rejects bad input',
    () {
      final data = {
        'a': [
          {'asset': 'a'},
          {'asset': '2.0x/a', 'dpr': 2.0},
        ],
      };
      expect(AssetCodec.decode(AssetCodec.encode(data)), data);
      expect(() => AssetCodec.decode([13, 1, 7]), throwsA(isA<Failure>()));
      expect(
        () => AssetCodec.decode([...AssetCodec.encode(data), 0]),
        throwsA(isA<Failure>()),
      );
      for (final key in ['../a', '/a', 'a\\b', 'a//b', 'C:x', 'a/./b']) {
        expect(() => assetKey(key), throwsA(isA<Failure>()));
      }
    },
  );
  test(
    'changed image brings variants and merges only selected metadata',
    () async {
      final dir = await Directory.systemTemp.createTemp('resources-');
      addTearDown(() => dir.delete(recursive: true));
      final manifest = {
        'a': [
          {'asset': 'a'},
          {'asset': '2.0x/a', 'dpr': 2.0},
        ],
        'b': [
          {'asset': 'b'},
        ],
      };
      for (final key in ['a', '2.0x/a', 'b']) {
        final file = File(p.join(dir.path, key));
        await file.parent.create(recursive: true);
        await file.writeAsString(key);
      }
      await File(p.join(dir.path, 'AssetManifest.bin'))
          .writeAsBytes(AssetCodec.encode(manifest));
      final baseline = {
        'schema': 1,
        'manifest': manifest,
        'files': {
          for (final key in ['a', '2.0x/a', 'b'])
            key: {'sha256': sha256.convert(utf8.encode(key)).toString()},
        },
      };
      final unchanged = PatchResources(
        dir.path,
        dir.path,
        Commands(dir.path),
        dir.path,
      );
      await unchanged.collect(baseline, []);
      expect(unchanged.assets, isEmpty);
      await File(p.join(dir.path, 'a')).writeAsString('new');
      final patch = PatchResources(
        dir.path,
        dir.path,
        Commands(dir.path),
        dir.path,
      );
      await patch.collectFonts([
        {'fontFamily': null, 'codePoint': 128842},
      ]);
      expect(
        patch.fonts,
        isEmpty,
      ); // System fallback, not a missing bundled font.
      await patch.collect(baseline, []);
      expect(patch.assets.map((a) => a['key']).toSet(), {
        'a',
        '2.0x/a',
        'AssetManifest.bin',
      });
      expect(
        AssetCodec.decode(patch.entries['assets/AssetManifest.bin']!),
        manifest,
      );
      final bad = PatchResources(
        dir.path,
        dir.path,
        Commands(dir.path),
        dir.path,
      );
      await expectLater(
        bad.collect(baseline, ['a', 'a']),
        throwsA(isA<Failure>()),
      );
      await File(p.join(dir.path, 'AssetManifest.bin'))
          .writeAsBytes(AssetCodec.encode({'b': manifest['b']}));
      final gone = PatchResources(
        dir.path,
        dir.path,
        Commands(dir.path),
        dir.path,
      );
      await gone.collect(baseline, []);
      expect(gone.deleted, ['a']);
    },
  );
  test('an asset whose name has a space or non-ASCII characters is read from '
      'and carried under its URI-encoded bundle name', () async {
    final dir = await Directory.systemTemp.createTemp('resources-encoded-');
    addTearDown(() => dir.delete(recursive: true));
    // flutter build names bundle files by the encoded URI; AssetManifest.bin
    // keys are decoded.
    const names = {
      'assets/sp ace.txt': 'assets/sp%20ace.txt',
      'assets/中文.txt': 'assets/%E4%B8%AD%E6%96%87.txt',
      'assets/plain.txt': 'assets/plain.txt',
    };
    for (final e in names.entries) {
      expect(assetFileName(e.key), e.value);
    }
    final manifest = <String, dynamic>{
      for (final key in names.keys)
        key: [
          {'asset': key},
        ],
    };
    Future<void> put(String name, String text) =>
        File(p.join(dir.path, name))
            .create(recursive: true)
            .then((f) => f.writeAsString(text));
    Future<void> putManifest(Map<String, dynamic> value) =>
        File(p.join(dir.path, 'AssetManifest.bin'))
            .writeAsBytes(AssetCodec.encode(value));
    for (final name in names.values) {
      await put(name, name);
    }
    await putManifest(manifest);
    // The inventory of a host is keyed by APK entry names: the bundle's.
    final baseline = {
      'schema': 1,
      'manifest': manifest,
      'files': {
        for (final name in names.values)
          name: {'sha256': sha256.convert(utf8.encode(name)).toString()},
      },
    };
    PatchResources resources() =>
        PatchResources(dir.path, dir.path, Commands(dir.path), dir.path);

    final unchanged = resources();
    await unchanged.collect(baseline, []);
    expect(unchanged.assets, isEmpty);

    await put('assets/sp%20ace.txt', 'changed');
    await put('assets/%E6%96%B0%20%E5%A2%9E.txt', 'added');
    await putManifest({
      ...manifest,
      'assets/新 增.txt': [
        {'asset': 'assets/新 增.txt'},
      ],
    });
    final patch = resources();
    await patch.collect(baseline, []);
    // The report names manifest keys; the engine is asked for bundle names.
    expect(patch.keys.toSet(), {
      'assets/sp ace.txt',
      'assets/新 增.txt',
      'AssetManifest.bin',
    });
    expect(patch.assets.map((a) => a['key']).toSet(), {
      'assets/sp%20ace.txt',
      'assets/%E6%96%B0%20%E5%A2%9E.txt',
      'AssetManifest.bin',
    });
    expect(
      utf8.decode(patch.entries['assets/assets/sp%20ace.txt']!),
      'changed',
    );
    final module = File(p.join(dir.path, 'module.bc'));
    await module.writeAsBytes([1]);
    await packPatch(
      kind: 'bytecode',
      code: module.path,
      metadata: {},
      extraEntries: patch.entries,
      assets: patch.assets,
    );

    final chosen = resources();
    await chosen.collect(baseline, ['assets/中文.txt']);
    expect(chosen.keys, ['assets/中文.txt', 'AssetManifest.bin']);
    expect(
      chosen.entries.keys,
      contains('assets/assets/%E4%B8%AD%E6%96%87.txt'),
    );
  });
  test('assets that differ from the host only in line endings are told apart '
      'from real changes', () async {
    // As a Git for Windows clone (core.autocrlf=true) checks out text
    // assets the repository holds with LF.
    final dir = await Directory.systemTemp.createTemp('resources-eol-');
    addTearDown(() => dir.delete(recursive: true));
    const host = {
      'assets/sp%20ace.txt': 'space v1\n',
      'assets/%E4%B8%AD%E6%96%87.txt': 'zh\nv1\n',
      'assets/other.txt': 'other\n',
    };
    final manifest = _manifest([
      'assets/sp ace.txt',
      'assets/中文.txt',
      'assets/other.txt',
    ]);
    Future<void> put(String name, String text) =>
        File(p.join(dir.path, name))
            .create(recursive: true)
            .then((f) => f.writeAsBytes(utf8.encode(text)));
    for (final e in host.entries) {
      await put(e.key, e.value);
    }
    await File(p.join(dir.path, 'AssetManifest.bin'))
        .writeAsBytes(AssetCodec.encode(manifest));
    final baseline = {
      'schema': 1,
      'manifest': manifest,
      'files': {
        for (final e in host.entries)
          e.key: {'sha256': sha256.convert(utf8.encode(e.value)).toString()},
      },
    };
    PatchResources resources() =>
        PatchResources(dir.path, dir.path, Commands(dir.path), dir.path);

    final unchanged = resources();
    await unchanged.collect(baseline, []);
    expect(unchanged.lineEndings, isEmpty);
    expect(unchanged.onlyLineEndings, isFalse);

    await put('assets/sp%20ace.txt', 'space v1\r\n');
    await put('assets/%E4%B8%AD%E6%96%87.txt', 'zh\r\nv1\r\n');
    final crlf = resources();
    await crlf.collect(baseline, []);
    // Still carried: the bytes did change, and the app would read them.
    expect(crlf.keys.toSet(), {
      'assets/sp ace.txt',
      'assets/中文.txt',
      'AssetManifest.bin',
    });
    expect(crlf.lineEndings, ['assets/sp ace.txt', 'assets/中文.txt']);
    expect(crlf.onlyLineEndings, isTrue);

    // One real change beside them.
    await put('assets/other.txt', 'other v2\n');
    final mixed = resources();
    await mixed.collect(baseline, []);
    expect(mixed.lineEndings, ['assets/sp ace.txt', 'assets/中文.txt']);
    expect(mixed.onlyLineEndings, isFalse);

    // A real change that also turned LF into CRLF is a real change.
    await put('assets/other.txt', 'other\n');
    await put('assets/sp%20ace.txt', 'space v2\r\n');
    final edited = resources();
    await edited.collect(baseline, []);
    expect(edited.lineEndings, ['assets/中文.txt']);
    expect(edited.onlyLineEndings, isFalse);
  });
  test('fonts the host already has are not carried', () async {
    final dir = await Directory.systemTemp.createTemp('resources-host-fonts-');
    addTearDown(() => dir.delete(recursive: true));
    final files = {
      'fonts/NotoSansSC.otf': 'text font',
      'fonts/MaterialIcons-Regular.otf': 'icons',
    };
    for (final e in files.entries) {
      await File(p.join(dir.path, e.key)).create(recursive: true);
      await File(p.join(dir.path, e.key)).writeAsString(e.value);
    }
    await File(p.join(dir.path, 'FontManifest.json')).writeAsString(
      jsonEncode([
        {
          'family': 'NotoSansSC',
          'fonts': [
            {'asset': 'fonts/NotoSansSC.otf'},
          ],
        },
        {
          'family': 'MaterialIcons',
          'fonts': [
            {'asset': 'fonts/MaterialIcons-Regular.otf'},
          ],
        },
      ]),
    );
    final patch = PatchResources(
      dir.path,
      dir.path,
      Commands(dir.path),
      dir.path,
    );
    await patch.collectFonts(
      [
        {'fontFamily': 'MaterialIcons', 'codePoint': 0xe000},
      ],
      hostIcons: [
        {'fontFamily': 'MaterialIcons', 'codePoint': 0xe000},
        {'fontFamily': 'MaterialIcons', 'codePoint': 0xe001},
      ],
      hostFiles: {
        'fonts/NotoSansSC.otf': {
          'sha256': sha256.convert(utf8.encode('text font')).toString(),
        },
      },
    );
    expect(patch.fonts, isEmpty);
  });
  test('missing icon fonts cannot silently disappear', () async {
    final dir = await Directory.systemTemp.createTemp('resources-fonts-');
    addTearDown(() => dir.delete(recursive: true));
    final patch = PatchResources(
      dir.path,
      dir.path,
      Commands(dir.path),
      dir.path,
    );
    await expectLater(
      patch.collectFonts([
        {'fontFamily': 'Absent', 'codePoint': 65},
      ]),
      throwsA(isA<Failure>()),
    );
  });
  test('a missing icon font is named', () async {
    final dir = await Directory.systemTemp.createTemp('resources-fonts-');
    addTearDown(() => dir.delete(recursive: true));
    final patch = PatchResources(
      dir.path,
      dir.path,
      Commands(dir.path),
      dir.path,
    );
    await expectLater(
      patch.collectFonts([
        {'fontFamily': 'Absent', 'fontPackage': 'icons', 'codePoint': 65},
      ], hostIcons: const []),
      throwsA(
        isA<Failure>()
            .having((f) => f.code, 'code', 'FONT_SUBSET_FAILED')
            .having(
              (f) => f.message,
              'message',
              contains('packages/icons/Absent'),
            ),
      ),
    );
  });
  test('a font the host names and never bundled is not carried', () async {
    // As CupertinoIcons in an app without cupertino_icons: the host's own
    // code draws it without the font, and so does the patch.
    final dir = await Directory.systemTemp.createTemp('resources-fonts-');
    addTearDown(() => dir.delete(recursive: true));
    final patch = PatchResources(
      dir.path,
      dir.path,
      Commands(dir.path),
      dir.path,
    );
    final icon = {
      'fontFamily': 'CupertinoIcons',
      'fontPackage': 'cupertino_icons',
      'codePoint': 62530,
    };
    await patch.collectFonts([icon], hostIcons: [icon]);
    expect(patch.fonts, isEmpty);
  });
  group('a host that subsets its icon fonts', () {
    late Directory dir;
    late String sdk;
    const cupertino = 'packages/cupertino_icons/assets/CupertinoIcons.ttf',
        custom = 'assets/fonts/AppIcons.ttf',
        text = 'assets/fonts/Text.ttf';
    const families = {
      cupertino: 'packages/cupertino_icons/CupertinoIcons',
      custom: 'AppIcons',
      text: 'Text',
    };
    // The host's code has two AppIcons; of CupertinoIcons it has none, and
    // flutter build keeps the one glyph flutter_tools names.
    const hostIcons = [
      {'fontFamily': 'AppIcons', 'codePoint': 0xe900},
      {'fontFamily': 'AppIcons', 'codePoint': 0xe901},
    ];
    String subset(String font, Iterable<int> points) =>
        'subset of [$font] to ${(points.toList()..sort()).join(' ')}';
    String digest(String value) =>
        sha256.convert(utf8.encode(value)).toString();

    setUp(() async {
      dir = await Directory.systemTemp.createTemp('resources-host-subsets-');
      sdk = p.join(dir.path, 'sdk');
      final host = HostIdentity.current();
      await File(p.join(sdk, host.toolchain(host.exe('font-subset'))))
          .create(recursive: true);
      final shaker = File(
        p.join(
          sdk,
          'packages/flutter_tools/lib/src/build_system/targets/'
          'icon_tree_shaker.dart',
        ),
      );
      await shaker.create(recursive: true);
      // As Flutter 3.50 has it.
      await shaker.writeAsString('''
  static const Map<String, int> _kKnownIconFontFallbackCodePoints = <String, int>{
    'MaterialIcons': 57415, // 0xe047, Icons.add
    'packages/cupertino_icons/CupertinoIcons': 62418, // 0xf3d2, CupertinoIcons.chevron_left
  };
''');
    });
    tearDown(() => dir.delete(recursive: true));

    /// A bundle built without subsetting from [sources] (font file to its
    /// whole content), as a bytecode patch's is.
    Future<PatchResources> bundle(Map<String, String> sources) async {
      final root = (await dir.createTemp('bundle-')).path;
      for (final e in sources.entries) {
        await File(p.join(root, e.key)).create(recursive: true);
        await File(p.join(root, e.key)).writeAsString(e.value);
      }
      await File(p.join(root, 'FontManifest.json')).writeAsString(
        jsonEncode([
          for (final source in sources.keys)
            {
              'family': families[source],
              'fonts': [
                {'asset': source},
              ],
            },
        ]),
      );
      // flutter build lists font files among the assets.
      await File(p.join(root, 'AssetManifest.bin'))
          .writeAsBytes(AssetCodec.encode(_manifest(sources.keys)));
      return PatchResources(root, root, FontSubsetFixture(root), sdk);
    }

    Map<String, dynamic> inventory(Map<String, String> files) => {
      'schema': 1,
      'manifest': _manifest(files.keys),
      'files': {
        for (final e in files.entries) e.key: {'sha256': digest(e.value)},
      },
    };

    test(
      'reads from the SDK which unused icon fonts flutter build subsets',
      () async {
        expect(await iconFontFallbacks(sdk), {
          'MaterialIcons': 57415,
          'packages/cupertino_icons/CupertinoIcons': 62418,
        });
        // An SDK that subsets none.
        expect(await iconFontFallbacks(dir.path), isEmpty);
      },
    );

    test('has them as subsets of the unchanged font files: no change, no '
        'font carried', () async {
      const sources = {
        cupertino: 'cupertino',
        custom: 'app icons',
        text: 'text',
      };
      // What flutter build put into the host: each icon font subset, the
      // text font whole.
      final host = inventory({
        cupertino: subset('cupertino', [62418]),
        custom: subset('app icons', [0xe900, 0xe901]),
        text: 'text',
      });
      final patch = await bundle(sources);
      await patch.markHostSubsets(hostIcons, host['files'] as Map);
      expect(patch.hostSubsets.keys, unorderedEquals([cupertino, custom]));
      await patch.collect(host, []);
      expect(patch.keys, isEmpty);
      // The module uses an icon the host's subset has.
      await patch.collectFonts(
        [hostIcons.first],
        hostIcons: hostIcons,
        hostFiles: host['files'] as Map,
      );
      expect(patch.fonts, isEmpty);
      expect(patch.fontSources, isEmpty);
    });

    test('still gets a font file that did change, and one whose subset '
        'lacks an icon the patch uses', () async {
      final host = inventory({
        cupertino: subset('cupertino', [62418]),
        custom: subset('app icons', [0xe900, 0xe901]),
      });
      // The developer replaced AppIcons.ttf.
      final replaced = await bundle({
        cupertino: 'cupertino',
        custom: 'app icons, redrawn',
      });
      await replaced.markHostSubsets(hostIcons, host['files'] as Map);
      expect(replaced.hostSubsets.keys, [cupertino]);
      await replaced.collect(host, []);
      expect(replaced.keys, [custom, 'AssetManifest.bin']);
      await replaced.collectFonts(
        const [],
        hostIcons: hostIcons,
        hostFiles: host['files'] as Map,
      );
      expect(replaced.fontSources, [custom]);
      expect(replaced.fonts.single['subset'], isFalse);

      // The module draws a CupertinoIcons glyph the host's subset lacks.
      final more = await bundle({cupertino: 'cupertino', custom: 'app icons'});
      await more.markHostSubsets(hostIcons, host['files'] as Map);
      await more.collect(host, []);
      expect(more.keys, isEmpty);
      await more.collectFonts(
        [
          {
            'fontFamily': 'CupertinoIcons',
            'fontPackage': 'cupertino_icons',
            'codePoint': 0xf100,
          },
        ],
        hostIcons: hostIcons,
        hostFiles: host['files'] as Map,
      );
      expect(more.fontSources, [cupertino]);
      expect(
        utf8.decode(more.entries[more.fonts.single['path']]!),
        'cupertino',
      );
    });
  });
  test('an SO bundle ships every changed font file whole', () async {
    final dir = await Directory.systemTemp.createTemp('resources-so-fonts-');
    addTearDown(() => dir.delete(recursive: true));
    final files = {
      'fonts/Text.otf': 'text',
      'fonts/MaterialIcons-Regular.otf': 'icons subset by the rebuild',
    };
    for (final e in files.entries) {
      await File(p.join(dir.path, e.key)).create(recursive: true);
      await File(p.join(dir.path, e.key)).writeAsString(e.value);
    }
    await File(p.join(dir.path, 'FontManifest.json')).writeAsString(
      jsonEncode([
        for (final family in ['Text', 'MaterialIcons'])
          {
            'family': family,
            'fonts': [
              {'asset': files.keys.firstWhere((k) => k.contains(family))},
            ],
          },
      ]),
    );
    final patch = PatchResources(
      dir.path,
      dir.path,
      Commands(dir.path),
      dir.path,
    );
    await patch.collectFonts(
      const [],
      wholeFamilies: true,
      hostFiles: {
        'fonts/Text.otf': {
          'sha256': sha256.convert(utf8.encode('text')).toString(),
        },
      },
    );
    expect(patch.fonts.map((f) => [f['family'], f['subset']]), [
      ['MaterialIcons', false],
    ]);
  });
}
