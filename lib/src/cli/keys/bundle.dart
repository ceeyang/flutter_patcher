import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../core.dart';
import '../crypto/ed25519.dart';

/// A project's patch key, the one private key flutter_patcher uses: hosts
/// built with its public half accept only patch files it signed. One file
/// moves it between machines. flutter_patcher 1.0 bundles also hold root
/// and publisher keys; they are read past and never used.
final class KeyBundle {
  KeyBundle(this.seed) {
    require(
      seed.length == 32,
      'KEYS_BUNDLE_INVALID',
      'A key bundle holds a 32-byte Ed25519 seed.',
    );
  }

  static const format = 'flutter_patcher.keys.v1';

  final Uint8List seed;

  static KeyBundle generate() => KeyBundle(ed25519GenerateSeed());

  /// A bundle as [encode] writes it, or that JSON in base64 (as CI secrets
  /// usually hold it).
  static KeyBundle decode(String text) {
    final seed = _patchSeed(text);
    require(
      seed != null,
      'KEYS_BUNDLE_INVALID',
      'This key bundle holds no patch key.',
    );
    return KeyBundle(seed!);
  }

  /// The patch seed of a bundle, or null when it holds none (a 1.0 bundle
  /// of other keys).
  static Uint8List? _patchSeed(String text) {
    try {
      var source = text.trim();
      if (!source.startsWith('{')) source = utf8.decode(base64Decode(source));
      rejectDuplicateJsonKeys(source);
      final value = jsonDecode(source);
      if (value is! Map ||
          value.length != 2 ||
          value['format'] != format ||
          value['keys'] is! Map) {
        throw const FormatException();
      }
      final keys = value['keys'] as Map;
      if (!keys.keys.every(const {'root', 'publisher', 'patch'}.contains)) {
        throw const FormatException();
      }
      keys.values.forEach(_seed);
      return keys['patch'] == null ? null : _seed(keys['patch']);
    } on Failure {
      rethrow;
    } catch (_) {
      throw Failure(
        'KEYS_BUNDLE_INVALID',
        'Not a flutter_patcher key bundle ($format).',
      );
    }
  }

  static Uint8List _seed(Object? value) =>
      rawEd25519Key(value) ?? (throw const FormatException());

  /// The pre-1.0 layout `keys init` wrote: `<dir>/patch/private-key.base64`.
  static Future<KeyBundle> readDirectory(String directory) async {
    final file = File(p.join(directory, 'patch', 'private-key.base64'));
    await rejectLinks(file.path);
    require(
      await file.exists(),
      'KEYS_BUNDLE_INVALID',
      'No patch private key in $directory.',
    );
    try {
      return KeyBundle(_seed((await file.readAsString()).trim()));
    } catch (_) {
      throw Failure('KEYS_BUNDLE_INVALID', 'Invalid key file: ${file.path}');
    }
  }

  String encode() => jsonEncode({
    'format': format,
    'keys': {'patch': base64Encode(seed)},
  });

  /// The base64 Ed25519 public key hosts trust.
  String get publicKey => base64Encode(ed25519PublicKey(seed));
}

/// Where a user's key bundles live: `~/.flutter_patcher/keys`, in the
/// directory `~/.flutter_patcher` links to if it is a link ([patcherHome]).
String keyStoreRoot({Map<String, String>? environment}) {
  final env = environment ?? Platform.environment;
  final home = env['HOME'] ?? env['USERPROFILE'];
  require(home != null, 'CONFIG_INVALID', 'HOME (or USERPROFILE) is not set.');
  return p.join(patcherHome(home: home), 'keys');
}

/// The stored bundle of [patchKey], or null. Bundles are found by their
/// patch key, so flutter_patcher 1.0 directories (named by the root key)
/// are found too.
Future<KeyBundle?> loadKeyStore(String patchKey, {String? root}) async =>
    (await _stored(patchKey, root ?? keyStoreRoot()))?.bundle;

Future<({String path, KeyBundle bundle})?> _stored(
  String patchKey,
  String root,
) async {
  await rejectLinks(root, what: 'Key store path');
  if (!await Directory(root).exists()) return null;
  await for (final entry in Directory(root).list(followLinks: false)) {
    if (entry is! Directory) continue;
    final path = p.join(entry.path, 'keys.json');
    await rejectLinks(path, what: 'Key store path');
    if (!await File(path).exists()) continue;
    final Uint8List? seed;
    try {
      seed = KeyBundle._patchSeed(await File(path).readAsString());
    } on Failure catch (error) {
      throw Failure(error.code, '${error.message}: $path');
    }
    if (seed == null) continue;
    final bundle = KeyBundle(seed);
    if (bundle.publicKey == patchKey) return (path: path, bundle: bundle);
  }
  return null;
}

/// Stores [bundle] in the user's key store and returns its file; a bundle
/// already stored stays where it is. [imported] when `keys import` stores
/// it, whose failures say what to do for an import.
Future<String> saveKeyStore(
  KeyBundle bundle, {
  String? root,
  bool imported = false,
}) async {
  root ??= keyStoreRoot();
  final stored = await _stored(bundle.publicKey, root);
  if (stored != null) return stored.path;
  final id = sha256
      .convert(base64Decode(bundle.publicKey))
      .toString()
      .substring(0, 16);
  final directory = p.join(root, id);
  final path = p.join(directory, 'keys.json');
  // Windows refuses Directory.create of an existing directory the user may
  // not write in, and Directory.exists says it is not there: asked its
  // type, it is not created again, and the claim below says why its key
  // cannot go there.
  if (!await FileSystemEntity.isDirectory(root)) {
    await Directory(root).create(recursive: true);
  }
  await claimPrivateDirectory(directory, imported: imported);
  await _writePrivate(path, bundle.encode());
  return path;
}

/// The system's reason a mkdir that exited with [claim] gave, such as
/// "Permission denied": POSIX mkdir ends its line with it, after the path
/// and a colon; cmd's mkdir prints the reason alone.
String _mkdirReason(ProcessResult claim) {
  final printed = '${claim.stderr}\n${claim.stdout}'
      .split('\n')
      .map((line) => line.trim())
      .firstWhere((line) => line.isNotEmpty, orElse: () => '');
  final reason = Platform.isWindows
      ? printed
      : RegExp(r":\s*([^:']+)$").firstMatch(printed)?[1] ?? printed;
  final text = reason.trim().replaceFirst(RegExp(r'[.。]+$'), '');
  return text.isEmpty ? 'mkdir exited ${claim.exitCode}' : text;
}

/// Creates [path] exclusively and readable by its owner only: mode 700 on
/// POSIX, an ACL for the current user alone on Windows. Fails if it exists,
/// saying what to do for init, or for `keys import` when [imported].
Future<void> claimPrivateDirectory(String path, {bool imported = false}) async {
  await rejectLinks(path, what: 'Key store path');
  // mkdir is exclusive, unlike Directory.create: competing initializers cannot
  // both succeed. POSIX tools run by absolute path, so neither PATH nor a
  // planted binary decides how the directory is created.
  final claim = Platform.isWindows
      ? await Process.run('cmd', ['/c', 'mkdir', path])
      : await Process.run('/bin/mkdir', ['-m', '700', '--', path]);
  if (claim.exitCode != 0) {
    final type = FileSystemEntity.typeSync(path, followLinks: false);
    if (type != FileSystemEntityType.notFound && imported) {
      // A key's directory is named by the key: importing it again meets
      // the same one, and init would make another key.
      final empty =
          type == FileSystemEntityType.directory &&
          Directory(path).listSync(followLinks: false).isEmpty;
      throw Failure(
        'KEYS_OUTPUT_UNAVAILABLE',
        empty
            ? 'Key directory already exists and is empty: $path. An import '
                  'that stopped left it; delete that directory, then import '
                  'the key again.'
            : 'Key directory already exists and is not empty: $path. It is '
                  'not replaced; move it away if it holds nothing you need, '
                  'then import the key again.',
      );
    }
    require(
      type == FileSystemEntityType.notFound,
      'KEYS_OUTPUT_UNAVAILABLE',
      'Key directory already exists: $path. Another init made it, or one '
          'that stopped left it; run init again.',
    );
    throw Failure(
      'KEYS_OUTPUT_UNAVAILABLE',
      'Cannot create key directory $path: ${_mkdirReason(claim)}. Check the '
          'permissions of the directories it is in.',
    );
  }
  if (Platform.isWindows) {
    final user = Platform.environment['USERNAME'];
    final acl = user == null
        ? null
        : await Process.run('icacls', [
            path,
            '/inheritance:r',
            '/grant:r',
            '$user:(OI)(CI)F',
          ]);
    require(
      acl != null && acl.exitCode == 0,
      'KEYS_PERMISSIONS_FAILED',
      'Cannot restrict key directory permissions: $path',
    );
  }
}

/// Writes a key bundle to the new file [path], mode 600 on POSIX before any
/// byte of it is written. Refuses to replace an existing file.
Future<void> writeNewKeyFile(String path, String text) async {
  await rejectLinks(path);
  final file = File(path);
  await file.parent.create(recursive: true);
  try {
    await file.create(exclusive: true);
  } on FileSystemException {
    throw Failure('KEYS_OUTPUT_EXISTS', 'Use a new file: $path');
  }
  await _protect(file);
  await file.writeAsString('$text\n', flush: true);
}

Future<void> _protect(File file) async {
  if (Platform.isWindows) return;
  // macOS chmod has no `--`; an absolute path cannot read as an option.
  final mode = await Process.run('/bin/chmod', ['600', p.absolute(file.path)]);
  require(
    mode.exitCode == 0,
    'KEYS_PERMISSIONS_FAILED',
    'Cannot protect private-key permissions.',
  );
}

/// Writes a secret file atomically, mode 600 on POSIX before any byte of it
/// is written.
Future<void> _writePrivate(String path, String text) async {
  final staging = File(temporaryName(path));
  await staging.create(exclusive: true);
  await _protect(staging);
  await staging.writeAsString('$text\n', flush: true);
  await staging.renameRetry(path);
}
