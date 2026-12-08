import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

class Failure implements Exception {
  final String code;
  final String message;
  Failure(this.code, this.message);
  @override
  String toString() => '$code: $message';
}

/// A failure for an error no step anticipated. File system and process
/// errors name their path and the OS's reason (a full disk, a file another
/// process holds); other errors only their type, as their text may quote
/// inputs such as key material.
Failure unexpectedFailure(String code, String what, Object error) {
  if (error is FileSystemException) {
    final os = error.osError;
    if (os != null && _diskFull(os.errorCode)) return _noSpace(error.path);
    final path = error.path == null ? '' : ': ${error.path}';
    final reason = os == null
        ? ''
        : ' (${os.message.trim()}, error ${os.errorCode})';
    return Failure(code, '$what failed: ${error.message}$path$reason.');
  }
  if (error is ProcessException) {
    return Failure(
      code,
      '$what failed: cannot run ${error.executable}: ${error.message.trim()}.',
    );
  }
  return Failure(code, '$what failed (${error.runtimeType}).');
}

/// pub's refusal under `--enforce-lockfile`: pubspec.lock no longer matches
/// pubspec.yaml, or was resolved from another package host (a pub mirror set
/// in one shell and not in another).
Failure? lockfileMismatch(CommandResult result) {
  if (!'${result.stdout}\n${result.stderr}'.contains('using `pubspec.lock`')) {
    return null;
  }
  final host = Platform.environment['PUB_HOSTED_URL'] ?? 'https://pub.dev';
  return Failure(
    'PUB_LOCKFILE_MISMATCH',
    'pubspec.lock does not match pubspec.yaml or this shell\'s package host '
        '($host). Run `flutter pub get` in the project from this shell, then '
        'try again.',
  );
}

/// The Dart compile errors in [output], what a `flutter build` or a
/// compiler printed: the first few, each with its place (relative to
/// [project] when it is a path or file URI inside it) and its message, or
/// null when there is none. The source excerpts under each error and the
/// tool's own lines (a Gradle summary, a flutter_tools stack) are left out.
String? dartErrors(String output, {String? project}) {
  const shown = 5;
  final errors = <String>{};
  for (final match in RegExp(
    r'^\s*(\S.*?\.dart):(\d+):(\d+): Error: (.+?)\s*$',
    multiLine: true,
  ).allMatches(output)) {
    var place = match[1]!;
    if (project != null) {
      final path = place.startsWith('file:')
          ? p.fromUri(Uri.parse(place))
          : place;
      if (p.isAbsolute(path) && p.isWithin(project, path)) {
        place = p.posix.joinAll(p.split(p.relative(path, from: project)));
      }
    }
    final message = match[4]!;
    errors.add(
      '$place:${match[2]}:${match[3]}: '
      '${message.length > 300 ? '${message.substring(0, 300)}...' : message}',
    );
  }
  if (errors.isEmpty) return null;
  return '${errors.take(shown).join(' | ')}'
      '${errors.length > shown ? ' (and ${errors.length - shown} more)' : ''}';
}

/// What Gradle says went wrong in the [lines] of a failed build: the text
/// of its `* What went wrong:` section, or null.
String? _gradleFailure(List<String> lines) {
  final at = lines.indexOf('* What went wrong:');
  if (at < 0) return null;
  final reason = lines
      .skip(at + 1)
      .takeWhile((line) => !line.startsWith('* '))
      .take(6)
      .join(' ');
  if (reason.isEmpty) return null;
  return reason.length > 600 ? '${reason.substring(0, 600)}...' : reason;
}

/// The Android SDK packages Gradle could not install in [lines] of a failed
/// build because their licences were never accepted (`sdkmanager
/// --licenses`), or null when it refused none.
String? _unacceptedLicences(List<String> lines) {
  final at = lines.indexWhere(
    (line) => line.contains('licences have not been accepted'),
  );
  if (at >= 0) {
    // AGP 8 lists one package a line: `ndk;28.2.13676358 NDK (Side by side)`.
    final packages = [
      for (final line in lines.skip(at + 1).take(12))
        ?RegExp(r'^([a-z][\w-]*(?:;[\w.-]+)+)(\s|$)').firstMatch(line)?[1],
    ];
    return packages.isEmpty ? 'some packages' : packages.join(', ');
  }
  return RegExp(
    r'You have not accepted the license agreements of the following SDK '
    r'components:\s*\[(.+?)\]',
  ).firstMatch(lines.join('\n'))?[1];
}

/// The assets pubspec.yaml declares whose files flutter_tools did not find
/// in [output] (`No file or variants found for asset: <key>.`), each with
/// its decoded path when the key is percent-encoded, and what to do; null
/// when there is none. A patch cannot leave an asset out (deleting one
/// needs a new host); a host build ([host]) is that new host, whose
/// pubspec.yaml can drop the declaration.
String? missingAssets(String output, {bool host = false}) {
  final assets = <String>{
    for (final match in RegExp(
      r'^\s*No file or variants found for asset: (.+?)\.?\s*$',
      multiLine: true,
    ).allMatches(output))
      match[1]!,
  };
  if (assets.isEmpty) return null;
  final remedy = host
      ? ', or remove its declaration from pubspec.yaml'
      : ' (deleting an asset requires a new host)';
  String named(String key) {
    String? decoded;
    try {
      decoded = Uri.decodeFull(key);
    } on ArgumentError {
      decoded = null;
    }
    return 'No file or variants found for asset: $key'
        '${decoded == null || decoded == key ? '' : ' ($decoded)'}';
  }

  return '${assets.take(5).map(named).join(' | ')}'
      '${assets.length > 5 ? ' (and ${assets.length - 5} more)' : ''}. '
      'pubspec.yaml declares an asset whose file is missing: restore the '
      'file$remedy';
}

/// A frame of a Dart stack trace, as tools print them.
final _stackFrame = RegExp(r'^(#\d+\s+\S.*\(.*\)|<asynchronous suspension>)$');

/// A native frame of a Dart VM crash dump (`pc 0x… fp 0x… sp 0x… [Optimized]
/// …`, `[Unoptimized]`, `[Stub]`), or a line of the dump's header: the
/// error line before them is what says why.
final _vmFrame = RegExp(r'^pc 0x[0-9a-fA-F]+ fp 0x[0-9a-fA-F]+\b');
final _vmDump = RegExp(
  r'^(-- End of DumpStackTrace|version=.* on "\w+"|pid=\d+, thread=-?\d+|'
  r'os=\w+, arch=\w+|isolate_instructions=|fp=[0-9a-fA-F]+, sp=)',
);

/// The fatal error a Dart VM printed before its crash dump
/// (`../../runtime/vm/<file>.cc: <line>: error: …`).
final _vmError = RegExp(r'runtime/\S+\.(cc|h): \d+: error: ');

/// A line of a stack trace or crash dump, which a failure leaves in the log.
bool _traceLine(String line) {
  final trimmed = line.trim();
  return _stackFrame.hasMatch(trimmed) ||
      _vmFrame.hasMatch(trimmed) ||
      _vmDump.hasMatch(trimmed);
}

/// Signs that a tool ran out of memory: the Dart VM's, the JVM's (Gradle,
/// D8, R8), Linux's (`ENOMEM`) and Windows' (exhausted commit limit), in
/// English and in a Chinese Windows' own words.
final _outOfMemory = RegExp(
  r'error: Out of memory|\bout of memory\b|Exhausted heap space|'
  r'Could not start thread|OutOfMemoryError|GC overhead limit exceeded|'
  r'Cannot allocate memory|insufficient memory|paging file is too small|'
  r'memory exhausted|内存不足|页面文件太小',
  caseSensitive: false,
);

/// The JVM's own heap or metaspace was too small (`-Xmx`), not the machine.
final _jvmHeap = RegExp(
  r'OutOfMemoryError: (Java heap space|Metaspace|GC overhead)|'
  r'GC overhead limit exceeded',
);

/// Windows' NTSTATUS for no memory (STATUS_NO_MEMORY, STATUS_COMMITMENT_LIMIT)
/// as an exit code.
const _windowsNoMemory = {-1073741801, -1073741523};

/// Why the tool whose [lines] of output and [exitCode] these are failed for
/// lack of memory: [subject] ran out of memory, the line that says so, and
/// what to do; null when nothing says it did. A step killed by
/// SIGKILL (exit 137 or -9, or a nested process that exited 137: what
/// Linux's OOM killer sends) or a Gradle daemon that disappeared only most
/// likely did; a `Killed` line alone is no sign, as a user may have stopped
/// a process.
String? _memoryFailure(List<String> lines, int exitCode, String subject) {
  String quote(String line) {
    final text = line.trim().replaceFirst(RegExp(r'^>\s*'), '');
    return text.length > 200 ? '${text.substring(0, 200)}...' : text;
  }

  String? sure = _windowsNoMemory.contains(exitCode)
      ? 'exit 0x${(exitCode & 0xffffffff).toRadixString(16).toUpperCase()}'
      : null;
  String? likely;
  var heap = false;
  for (final line in lines) {
    if (_traceLine(line)) continue;
    if (sure == null && _outOfMemory.hasMatch(line)) {
      sure = quote(line);
      heap = _jvmHeap.hasMatch(line);
    }
    if (likely == null &&
        (line.contains('Gradle build daemon disappeared unexpectedly') ||
            RegExp(r'exit (value|code):? 137\b').hasMatch(line))) {
      likely = quote(line);
    }
  }
  if (sure == null && likely == null && (exitCode == 137 || exitCode == -9)) {
    final killed = lines.lastWhere(
      (line) => RegExp(r'(^|\s)Killed(\s|$)').hasMatch(line),
      orElse: () => '',
    );
    likely = killed.isEmpty ? 'exit $exitCode, SIGKILL' : quote(killed);
  }
  if (sure == null && likely == null) return null;
  final what = sure != null
      ? '$subject ran out of memory ($sure)'
      : '$subject was most likely killed for running out of memory ($likely)';
  const jvmargs = '`org.gradle.jvmargs` in `android/gradle.properties`';
  final remedy = heap
      ? "Gradle's JVM reached its own limit: raise -Xmx (or "
            '-XX:MaxMetaspaceSize) in $jvmargs if the machine has the memory, '
            'else close other programs or give the machine more memory'
      : 'Close other programs that use much memory, or give the machine '
            '(the VM or CI runner) more memory. The Gradle daemon may grow to '
            'the heap that $jvmargs allows (-Xmx8G in Flutter\'s template) '
            'and keep it, taking it from the Flutter tool on a small machine: '
            'lower -Xmx there (for example -Xmx4G)';
  return '$what. $remedy';
}

/// What a crashed tool left in [lines] of output said: the Dart VM's fatal
/// error, or, when the VM dumped its native frames or the output is nothing
/// but a stack trace, that the tool crashed (the trace is in the log, when
/// it is [logged]); null when it did not crash or its other lines may say
/// why.
String? _crash(List<String> lines, {required bool logged}) {
  final vm = lines.where(_vmError.hasMatch).firstOrNull?.trim();
  if (vm != null) {
    return 'the Dart VM crashed: '
        '${vm.length > 300 ? '${vm.substring(0, 300)}...' : vm}';
  }
  final dumped = lines.any((line) => _vmFrame.hasMatch(line.trim()));
  final traced = lines.any(_traceLine);
  final said = lines.any((line) => line.trim().isNotEmpty && !_traceLine(line));
  return dumped || traced && !said ? _crashed(logged: logged) : null;
}

String _crashed({required bool logged}) =>
    'the tool crashed and printed only a stack trace'
    '${logged ? ', see the log' : ''}';

/// The failure of a tool that exited with [result]: `TOOL_FAILED` (or
/// [code]) with the end of its output, or `PUB_LOCKFILE_MISMATCH`. With
/// [compile], a tool that failed on Dart errors is that code instead, with
/// the errors ([dartErrors], places relative to [project]) and not the
/// tool's output; with [asset], one that found a declared asset missing is
/// that code, naming the asset ([missingAssets]). A tool that ran out of
/// memory says that first, with what to do ([_memoryFailure]), and keeps
/// [code]. A Dart stack trace or Dart VM crash dump in the output is left
/// out: it is in [log], the file that holds the whole output, which is
/// named; output that was nothing else says the tool crashed. [evidence] is
/// where it is kept.
Failure toolFailure(
  String executable,
  CommandResult result, {
  String code = 'TOOL_FAILED',
  String? compile,
  String? asset,
  String? project,
  String? evidence,
  String? log,
}) {
  final lockfile = lockfileMismatch(result);
  if (lockfile != null) return lockfile;
  final where =
      '${log == null ? '' : '; log: $log'}'
      '${evidence == null ? '' : '; evidence: $evidence'}';
  final output = '${result.stdout}\n${result.stderr}';
  final dart = compile == null ? null : dartErrors(output, project: project);
  if (dart != null) {
    return Failure(compile!, 'Dart compilation failed: $dart$where');
  }
  final missing = asset == null ? null : missingAssets(output);
  if (missing != null) return Failure(asset!, '$missing$where');
  final exited = '${p.basename(executable)} exited ${result.exitCode}';
  final memory = _memoryFailure(
    output.split('\n'),
    result.exitCode,
    'the tool',
  );
  if (memory != null) return Failure(code, '$exited: $memory$where');
  var stack = false;
  final kept = <String>[];
  final text = [
    result.stderr.trim(),
    result.stdout.trim(),
  ].where((part) => part.isNotEmpty).join('\n');
  for (final line in text.split('\n')) {
    if (_traceLine(line)) {
      stack = true;
    } else {
      kept.add(line);
    }
  }
  final detail = kept.join('\n').trim();
  if (detail.isEmpty && stack) {
    return Failure(code, '$exited: ${_crashed(logged: log != null)}$where');
  }
  final tail = detail.length > 6000
      ? detail.substring(detail.length - 6000)
      : detail;
  return Failure(
    code,
    '$exited: $tail'
    '${stack && log == null ? ' (Dart stack trace left out)' : ''}$where',
  );
}

/// The failure of a step that exited with [result]: [code], with the Dart
/// errors the step printed, else that it ran out of memory and what to do
/// ([_memoryFailure]), else the Android SDK licences it needed accepted,
/// else what Gradle says went wrong, else the Dart VM error it crashed on
/// or that it crashed ([_crash]), else its last lines without stack frames;
/// `DISK_FULL` when it ran out of space, or `PUB_LOCKFILE_MISMATCH`.
/// With [compile] (a patch's `PATCH_COMPILE_FAILED`), a step that failed on
/// Dart errors has that code and names only them; [project] is the
/// directory their places are relative to. A step that found a declared
/// asset missing names it ([missingAssets]) before what Gradle says, and
/// with [asset] (a patch's `PATCH_ASSET_INVALID`) has that code; without
/// it the step is a host build's, told to restore the file or drop its
/// declaration. [log], the
/// file in [evidence] that holds the step's whole output, is named too.
Failure stepFailure(
  String code,
  String what,
  CommandResult result,
  String evidence, {
  String? compile,
  String? asset,
  String? project,
  String? log,
}) {
  final lockfile = lockfileMismatch(result);
  if (lockfile != null) return lockfile;
  final lines = '${result.stdout}\n${result.stderr}'
      .split('\n')
      .map((line) => line.trim())
      .where((line) => line.isNotEmpty)
      .toList();
  final space = RegExp(r'errno = (\d+)|error (\d+)\)');
  for (final line in lines) {
    final match = space.firstMatch(line);
    final errno = int.tryParse(match?.group(1) ?? match?.group(2) ?? '');
    if (errno != null && _diskFull(errno) || line.contains('No space left')) {
      final path = RegExp(r"path = '([^']+)'").firstMatch(line)?.group(1);
      return _noSpace(path, evidence: evidence);
    }
  }
  final dart = dartErrors(
    '${result.stdout}\n${result.stderr}',
    project: project,
  );
  final where = '${log == null ? '' : '; log: $log'}; evidence: $evidence';
  if (dart != null && compile != null) {
    return Failure(compile, 'Dart compilation failed: $dart$where');
  }
  final memory = dart == null
      ? _memoryFailure(lines, result.exitCode, 'the build')
      : null;
  if (memory != null) {
    return Failure(
      code,
      '$what failed (exit ${result.exitCode}): $memory$where',
    );
  }
  final missing = dart == null
      ? missingAssets('${result.stdout}\n${result.stderr}', host: asset == null)
      : null;
  if (missing != null && asset != null) return Failure(asset, '$missing$where');
  final licences = _unacceptedLicences(lines);
  final said = [
    for (final line in lines)
      if (!_traceLine(line)) line,
  ];
  final tail = dart != null
      ? 'Dart compilation failed: $dart'
      : missing is String
      ? missing
      : licences != null
      ? 'the Android SDK licences of $licences are not accepted: run '
            '`sdkmanager --licenses` (or `flutter doctor --android-licenses`) '
            'and accept them, then build again'
      : _gradleFailure(lines) ??
            _crash(lines, logged: log != null) ??
            [
              for (final line in said.skip(
                said.length > 2 ? said.length - 2 : 0,
              ))
                line.length > 300 ? '${line.substring(0, 300)}...' : line,
            ].join(' | ');
  return Failure(
    code,
    '$what failed (exit ${result.exitCode})${tail.isEmpty ? '' : ': $tail'}$where',
  );
}

bool _diskFull(int errno) =>
    Platform.isWindows ? errno == 112 || errno == 39 : errno == 28;

Failure _noSpace(String? path, {String? evidence}) => Failure(
  'DISK_FULL',
  'No space left on the device${path == null ? '' : ' writing $path'}; '
      'free space and retry.'
      '${evidence == null ? '' : ' Evidence: $evidence'}',
);
void require(bool condition, String code, String message) {
  if (!condition) throw Failure(code, message);
}

/// The YAML document [text] of the file the user wrote as [file]. A syntax
/// error is theirs to correct: it names the file, the line and the reason.
Object? parseYaml(String text, String file) {
  try {
    return loadYaml(text);
  } on YamlException catch (error) {
    final line = error.span?.start.line;
    throw Failure(
      'CONFIG_INVALID',
      '$file is not valid YAML'
          '${line == null ? '' : ' at line ${line + 1}'}: ${error.message}',
    );
  }
}

/// Rejects a directory whose name matches an excluded one only up to case.
/// On a case-insensitive file system tools would write generated output into
/// it, so its contents would differ between hosts; every host rejects it.
void rejectCaseVariant(String name, Iterable<String> excluded, String code) {
  final lower = name.toLowerCase();
  for (final reserved in excluded) {
    require(
      name == reserved || lower != reserved.toLowerCase(),
      code,
      'Directory "$name" differs from the excluded "$reserved" only by case.',
    );
  }
}

/// `~/.flutter_patcher` ([home] by default HOME, else USERPROFILE): the
/// managed cache and the key store, as the real directory it is.
///
/// It may itself be a symbolic link (a junction on Windows) to a directory
/// elsewhere, such as a larger disk. Its target is then the directory used,
/// so every path the commands derive from it is real, and [rejectLinks]
/// still refuses a link anywhere under it. The
/// target is held to the same rule: written as a path with no link in it,
/// to a directory that exists. Only the user who owns the home can make or
/// change this link, just as they could the directory itself.
///
/// The home is taken as the real directory it is ([realHome]): it may be
/// reached through a link above it, such as `/home` linked to a data disk.
String patcherHome({String? home}) {
  home ??= Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
  require(home != null, 'CONFIG_INVALID', 'HOME (or USERPROFILE) is not set.');
  final path = p.join(realHome(home!), '.flutter_patcher');
  if (FileSystemEntity.typeSync(path, followLinks: false) !=
      FileSystemEntityType.link) {
    return path;
  }
  _rejectLinksSync(p.dirname(path), 'Cache path');
  final target = p.normalize(
    p.absolute(p.dirname(path), Link(path).targetSync()),
  );
  _rejectLinksSync(target, 'The target of $path');
  require(
    FileSystemEntity.typeSync(target, followLinks: false) ==
        FileSystemEntityType.directory,
    'CACHE_INVALID',
    '$path is a symbolic link to $target, which is not a directory; create '
        'it, or link to a directory that exists.',
  );
  return target;
}

/// [home] as the real directory it is, resolved once: a home reached
/// through symbolic links (a junction on Windows), at it or above it, is
/// the directory they lead to. Every path derived from it is then real, so
/// [rejectLinks] still refuses a link under it and only there.
///
/// This admits no one new. A link above the home can be made or changed
/// only by whoever can write the directory that holds it, and they can as
/// well replace what is under it, the home included, with a directory of
/// their own; the user, who chooses HOME, could name the target directly.
/// Resolving once also means a link changed afterwards is not followed.
/// The deepest part of [home] that exists is resolved, the rest kept as
/// written; [home] is kept as written when it cannot be resolved.
String realHome(String home) {
  final path = p.normalize(p.absolute(home));
  var existing = path;
  while (FileSystemEntity.typeSync(existing) == FileSystemEntityType.notFound) {
    final parent = p.dirname(existing);
    if (parent == existing) return path;
    existing = parent;
  }
  final String resolved;
  try {
    resolved = Directory(existing).resolveSymbolicLinksSync();
  } on FileSystemException {
    return path;
  }
  // No link on the way (Windows may still spell the drive in another case):
  // the home as written.
  if (p.equals(resolved, existing)) return path;
  return p.normalize(p.join(resolved, p.relative(path, from: existing)));
}

void _rejectLinksSync(String path, String what) {
  for (var current = path; ; current = p.dirname(current)) {
    require(
      FileSystemEntity.typeSync(current, followLinks: false) !=
          FileSystemEntityType.link,
      'CACHE_INVALID',
      '$what contains a symbolic link: $current',
    );
    if (p.dirname(current) == current) break;
  }
}

/// Resolve the shared CLI cache policy; callers still reject symlinks before I/O.
/// [project] is the application the command works on (`--project`), the
/// current directory when null. A relative [requested] is taken from the
/// current directory, as every path option is, `--project` included. With [buildTrees] the cache will hold SDK
/// copies and Gradle builds, and its path must suit them; [windows] is the
/// host's, given by tests. A cache under `~/.flutter_patcher` is the same
/// place in the directory that path links to, if it is a link
/// ([patcherHome]).
String managedCache(
  String? requested, {
  String? home,
  String? project,
  bool buildTrees = true,
  bool? windows,
}) {
  home ??= Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'];
  require(home != null, 'CONFIG_INVALID', 'HOME (or USERPROFILE) is not set.');
  // `~/.flutter_patcher` as written and in the real home ([realHome]):
  // a --cache-dir under either is the same place under [base].
  final names = {
    p.normalize(p.absolute(p.join(home!, '.flutter_patcher'))),
    p.join(realHome(home), '.flutter_patcher'),
  };
  final base = patcherHome(home: home);
  final local = p.normalize(
    p.join(
      p.absolute(project ?? Directory.current.path),
      '.dart_tool',
      'flutter_patcher',
    ),
  );
  var cache = p.normalize(p.absolute(requested ?? base));
  for (final named in names) {
    if (p.equals(cache, named) || p.isWithin(named, cache)) {
      cache = p.normalize(p.join(base, p.relative(cache, from: named)));
      break;
    }
  }
  require(
    p.equals(cache, base) ||
        p.isWithin(base, cache) ||
        p.equals(cache, local) ||
        p.isWithin(local, cache),
    'CONFIG_INVALID',
    'Cache must be under ~/.flutter_patcher ($base) or the project\'s '
        '.dart_tool/flutter_patcher ($local), not $cache; a relative '
        '--cache-dir is taken from the current directory.',
  );
  if (buildTrees) {
    // Build passes cache paths inside comma-separated compiler options, and
    // deep Gradle trees under a long cache root overrun MAX_PATH on Windows.
    require(
      !cache.contains(',') && !cache.contains('\n'),
      'CONFIG_INVALID',
      'Cache path cannot contain commas or newlines; select --cache-dir.',
    );
    require(
      !(windows ?? Platform.isWindows) || cache.length <= 80,
      'CONFIG_INVALID',
      'Cache path is ${cache.length} characters, above the 80 Windows path limits allow; select a shorter --cache-dir under the project\'s .dart_tool/flutter_patcher.',
    );
  }
  return cache;
}

Future<String> hashFile(String path) async =>
    (await sha256.bind(File(path).openRead()).first).toString();

Future<Map<String, dynamic>> readObject(String path) async {
  try {
    final text = await File(path).readAsString();
    // Reject duplicate keys before JSON decoding loses them.
    rejectDuplicateJsonKeys(text);
    final value = jsonDecode(text);
    if (value is! Map<String, dynamic>) throw const FormatException();
    return value;
  } catch (_) {
    throw Failure('ENGINE_MANIFEST_INVALID', 'Invalid JSON object: $path');
  }
}

/// Throws [FormatException] if an object in the JSON [text] repeats a key.
/// Only keys are examined; the caller still decodes (and so validates) the
/// text. A linear scan: the YAML parser this replaces took seconds on the
/// multi-megabyte interface files of a real application.
void rejectDuplicateJsonKeys(String text) {
  final objects = <Set<String>?>[]; // null for an array
  var expectKey = false;
  for (var i = 0; i < text.length; i++) {
    final c = text.codeUnitAt(i);
    if (c == 0x22) {
      final start = i;
      var escaped = false;
      for (i++; i < text.length && text.codeUnitAt(i) != 0x22; i++) {
        if (text.codeUnitAt(i) == 0x5C) {
          escaped = true;
          i++;
        }
      }
      if (expectKey) {
        final raw = text.substring(start, i + 1);
        final key = escaped
            ? jsonDecode(raw) as String
            : raw.substring(1, raw.length - 1);
        if (!objects.last!.add(key)) {
          throw FormatException('Duplicate JSON key: $key');
        }
        expectKey = false;
      }
    } else if (c == 0x7B) {
      objects.add(<String>{});
      expectKey = true;
    } else if (c == 0x5B) {
      objects.add(null);
      expectKey = false;
    } else if (c == 0x7D || c == 0x5D) {
      if (objects.isNotEmpty) objects.removeLast();
      expectKey = false;
    } else if (c == 0x2C) {
      expectKey = objects.isNotEmpty && objects.last != null;
    }
  }
}

/// Decodes an interface document: JSON (what the tools write, checked as
/// [rejectDuplicateJsonKeys] does) or, for hand-written files, YAML.
Object? decodeInterface(String text) {
  if (!text.trimLeft().startsWith('{')) return loadYaml(text);
  rejectDuplicateJsonKeys(text);
  return jsonDecode(text);
}

String temporaryName(String path) =>
    '$path.pending-$pid-${DateTime.now().microsecondsSinceEpoch}';

Future<void> writeObject(String path, Map<String, dynamic> value) async {
  await Directory(p.dirname(path)).create(recursive: true);
  final staging = File(temporaryName(path));
  await staging.writeAsString(
    '${const JsonEncoder.withIndent('  ').convert(value)}\n',
    flush: true,
  );
  await staging.renameRetry(path);
}

/// Windows refuses to rename or delete an entry another process still holds
/// open (a Gradle daemon, an indexer, antivirus). Those holds are usually
/// released within a second, so retry briefly before surfacing the error.
/// POSIX never reports these codes, so the operation runs once there.
Future<T> retryOnSharingViolation<T>(Future<T> Function() operation) async {
  const retriable = {
    5,
    32,
    145,
  }; // ACCESS_DENIED, SHARING_VIOLATION, DIR_NOT_EMPTY
  for (var attempt = 0; ; attempt++) {
    try {
      return await operation();
    } on FileSystemException catch (error) {
      if (!Platform.isWindows ||
          attempt >= 10 ||
          !retriable.contains(error.osError?.errorCode)) {
        rethrow;
      }
      await Future<void>.delayed(Duration(milliseconds: 100 * (attempt + 1)));
    }
  }
}

extension SharingViolationRetry on FileSystemEntity {
  Future<void> renameRetry(String target) =>
      retryOnSharingViolation(() => rename(target));
  Future<void> deleteRetry({bool recursive = false}) =>
      retryOnSharingViolation(() => delete(recursive: recursive));
}

/// How many entries [quarantine] keeps aside for one path: enough to
/// diagnose what keeps going wrong, without growing for ever.
const keepQuarantined = 3;

/// Existing invalid data is retained for diagnosis instead of silently reused:
/// the newest [keepQuarantined] of them for each path.
Future<void> quarantine(String path) async {
  final type = await FileSystemEntity.type(path, followLinks: false);
  final target = '$path.invalid-${DateTime.now().microsecondsSinceEpoch}';
  if (type == FileSystemEntityType.directory) {
    await Directory(path).renameRetry(target);
  } else if (type == FileSystemEntityType.file) {
    await File(path).renameRetry(target);
  } else if (type == FileSystemEntityType.link) {
    throw Failure('CACHE_INVALID', 'Symbolic link is not permitted: $path');
  }
  await pruneQuarantined(path);
}

/// Removes what [quarantine] kept aside for [path], but for the newest
/// [keepQuarantined]. One that cannot be removed now (a file another
/// process holds) is left to the next time.
Future<void> pruneQuarantined(String path) async {
  final parent = Directory(p.dirname(path));
  if (!await parent.exists()) return;
  final prefix = '${p.basename(path)}.invalid-';
  final aside = <(int, FileSystemEntity)>[];
  await for (final entry in parent.list(followLinks: false)) {
    final name = p.basename(entry.path);
    if (!name.startsWith(prefix)) continue;
    final at = int.tryParse(name.substring(prefix.length));
    if (at != null) aside.add((at, entry));
  }
  aside.sort((a, b) => b.$1.compareTo(a.$1));
  for (final (_, entry) in aside.skip(keepQuarantined)) {
    try {
      await entry.deleteRetry(recursive: true);
    } on FileSystemException {
      // Still held: the next quarantine of this path tries again.
    }
  }
}

/// Refuses [path] when it, or a directory above it, is a symbolic link:
/// what is read or written there would be somewhere else. [what] names the
/// kind of path in the message, as the cache is not the only one checked.
Future<void> rejectLinks(String path, {String what = 'Cache path'}) async {
  var current = p.absolute(path);
  while (true) {
    require(
      await FileSystemEntity.type(current, followLinks: false) !=
          FileSystemEntityType.link,
      'CACHE_INVALID',
      '$what contains a symbolic link: $current',
    );
    final parent = p.dirname(current);
    if (parent == current) break;
    current = parent;
  }
}

/// Refuses a symbolic link among what the directory [root] holds, [depth]
/// levels down: the cache's own directories (`index`, `artifacts/<tag>`,
/// `flutter/<version>`), which the commands would refuse only when they
/// reach them. Deeper entries are left to the [rejectLinks] of the step
/// that uses them, as a whole SDK copy is too large to walk each time.
Future<void> rejectLinksWithin(
  String root, {
  int depth = 2,
  String what = 'Cache path',
}) async {
  if (depth <= 0 || !await Directory(root).exists()) return;
  await for (final entry in Directory(root).list(followLinks: false)) {
    require(
      entry is! Link,
      'CACHE_INVALID',
      '$what contains a symbolic link: ${entry.path}',
    );
    if (entry is Directory) {
      await rejectLinksWithin(entry.path, depth: depth - 1, what: what);
    }
  }
}

class Commands {
  final Map<String, String> environment;
  Commands(String cache)
    : environment = {
        ...Platform.environment,
        'PUB_CACHE': p.join(cache, 'pub-cache'),
        'CI': 'true',
        'FLUTTER_SUPPRESS_ANALYTICS': 'true',
      } {
    environment.remove('FLUTTER_STORAGE_BASE_URL');
    for (final key in [
      'FLUTTER_TOOL_ARGS',
      'FLUTTER_PREBUILT_ENGINE_VERSION',
      'FLUTTER_REALM',
      'GIT_DIR',
      'GIT_INDEX_FILE',
      'GIT_WORK_TREE',
    ]) {
      environment.remove(key);
    }
  }

  Future<String> run(
    String executable,
    List<String> args, {
    String? cwd,
    List<int>? inputBytes,
    String code = 'TOOL_FAILED',
    Duration timeout = const Duration(minutes: 15),
    Map<String, String>? extraEnvironment,
  }) async {
    final result = await runResult(
      executable,
      args,
      inputBytes: inputBytes,
      cwd: cwd,
      code: code,
      timeout: timeout,
      extraEnvironment: extraEnvironment,
    );
    if (result.exitCode != 0) throw toolFailure(executable, result, code: code);
    return result.stdout;
  }

  Future<CommandResult> runResult(
    String executable,
    List<String> args, {
    String? cwd,
    List<int>? inputBytes,
    String code = 'TOOL_FAILED',
    Duration timeout = const Duration(minutes: 15),
    Map<String, String>? extraEnvironment,
    String? logPath,
  }) async {
    final started = DateTime.now();
    Process process;
    try {
      // Windows batch launchers (flutter.bat, aws.cmd) only start through the
      // command interpreter; native executables never go through a shell.
      // `cmd /c` strips the outer quotes of a line that starts with a quoted
      // launcher path, so a launcher under a path with spaces breaks once an
      // argument is quoted too; a leading `call` keeps every quote intact.
      final extension = p.extension(executable).toLowerCase();
      final batch =
          Platform.isWindows && (extension == '.bat' || extension == '.cmd');
      process = await Process.start(
        batch ? 'cmd.exe' : executable,
        batch ? ['/c', 'call', executable, ...args] : args,
        workingDirectory: cwd,
        environment: {...environment, ...?extraEnvironment},
        includeParentEnvironment: false,
      );
    } on ProcessException catch (error) {
      throw Failure(code, 'Cannot start $executable: ${error.message}');
    }
    if (inputBytes != null) process.stdin.add(inputBytes);
    final inputClosed = process.stdin.close();
    // A step log is written as output arrives, so a hung or timed-out step
    // still leaves evidence.
    final log = logPath == null ? null : File(logPath).openWrite();
    Stream<List<int>> tee(Stream<List<int>> stream) => log == null
        ? stream
        : stream.map((chunk) {
            log.add(chunk);
            return chunk;
          });
    final output = collectOutput(tee(process.stdout));
    final diagnostic = collectOutput(tee(process.stderr));
    int result;
    try {
      result = await process.exitCode.timeout(timeout);
      await inputClosed;
      trace('${p.basename(executable)} ${_traceArgs(args)}', started);
    } on TimeoutException {
      if (Platform.isWindows) {
        // A .bat runs under cmd.exe; killing only cmd.exe would leave dart.exe
        // and Gradle running, holding the SDK lock and the work directory.
        await Process.run('taskkill', ['/PID', '${process.pid}', '/T', '/F']);
      } else {
        process.kill(ProcessSignal.sigkill);
      }
      await Future.wait([output, diagnostic])
          .timeout(const Duration(seconds: 30), onTimeout: () => const []);
      await log?.close();
      throw Failure(
        code,
        'Timed out after ${timeout.inMinutes} min running ${p.basename(executable)} ${args.take(2).join(' ')}${logPath == null ? '' : '; log: $logPath'}',
      );
    }
    final out = await output;
    final err = await diagnostic;
    await log?.close();
    return CommandResult(result, out, err);
  }
}

/// Tools print UTF-8, but Windows reports its own errors in the ANSI code page
/// (GBK on a Chinese system); undecodable output must never abort a command.
Future<String> collectOutput(Stream<List<int>> stream) async {
  final bytes = await stream.fold<BytesBuilder>(
    BytesBuilder(copy: false),
    (all, chunk) => all..add(chunk),
  );
  final data = bytes.takeBytes();
  try {
    return utf8.decode(data);
  } on FormatException {
    return Platform.isWindows
        ? systemEncoding.decode(data)
        : utf8.decode(data, allowMalformed: true);
  }
}

class CommandResult {
  final int exitCode;
  final String stdout, stderr;
  CommandResult(this.exitCode, this.stdout, this.stderr);
}

class Downloads {
  final bool offline;
  int requests = 0;
  Downloads({this.offline = false});

  static void validateUri(Uri uri) {
    require(
      uri.scheme == 'https' ||
          (uri.scheme == 'http' &&
              ['127.0.0.1', 'localhost', '::1'].contains(uri.host)),
      'CONFIG_INVALID',
      'Use HTTPS (HTTP is allowed only for loopback test servers).',
    );
    require(
      uri.userInfo.isEmpty && uri.fragment.isEmpty,
      'CONFIG_INVALID',
      'Artifact URLs must not contain credentials or fragments.',
    );
  }

  Future<void> fetch(
    Uri uri,
    String destination, {
    String missingCode = 'ENGINE_ARTIFACT_MISSING',
    int maxBytes = 512 * 1024 * 1024,
  }) async {
    validateUri(uri);
    require(!offline, missingCode, 'Not available in offline cache: $uri');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 30);
    IOSink? sink;
    try {
      var next = uri;
      HttpClientResponse? response;
      for (var redirect = 0; redirect <= 5; redirect++) {
        validateUri(next);
        requests++;
        final request = await client
            .getUrl(next)
            .timeout(const Duration(seconds: 30));
        request.followRedirects = false;
        request.headers.set('User-Agent', 'flutter-patcher-cli');
        if (next.host == 'api.github.com') {
          request.headers.set('Accept', 'application/vnd.github.raw+json');
        }
        response = await request.close().timeout(const Duration(seconds: 60));
        if ([301, 302, 303, 307, 308].contains(response.statusCode)) {
          final location = response.headers.value('location');
          require(
            location != null,
            missingCode,
            'Download redirect has no location.',
          );
          next = next.resolve(location!);
          continue;
        }
        break;
      }
      require(
        response?.statusCode == 200,
        missingCode,
        'Download failed (HTTP ${response?.statusCode}): $uri',
      );
      require(
        response!.contentLength <= maxBytes,
        'ARTIFACT_INVALID',
        'Download exceeds size limit.',
      );
      await rejectLinks(destination);
      await Directory(p.dirname(destination)).create(recursive: true);
      sink = File(destination).openWrite();
      var bytes = 0;
      await for (final chunk in response.timeout(const Duration(seconds: 60))) {
        bytes += chunk.length;
        require(
          bytes <= maxBytes,
          'ARTIFACT_INVALID',
          'Download exceeds size limit.',
        );
        sink.add(chunk);
      }
      await sink.flush();
    } on Failure {
      rethrow;
    } catch (error) {
      throw Failure(missingCode, 'Download failed for $uri: $error');
    } finally {
      await sink?.close();
      client.close(force: true);
    }
  }
}

String? _progressStep;

/// The zone value tests capture [progress] with.
const progressZoneKey = #flutterPatcherProgress;

/// Tells whoever watches a terminal the [step] a long command has reached,
/// as `flutter_patcher: <step>...` on stderr, once for each step. A build
/// runs for minutes without other output. Nothing is printed when stderr is
/// no terminal (CI, a pipe): what a script reads there stays the warnings
/// and, for a failure, its line of JSON. [sink] and [terminal] are for
/// tests, as is a [StringSink] under [progressZoneKey] in the zone: it
/// stands for a terminal a whole command runs in.
void progress(String step, {StringSink? sink, bool? terminal}) {
  if (Zone.current[progressZoneKey] case final StringSink zoned) {
    sink ??= zoned;
    terminal ??= true;
  }
  if (!(terminal ?? stderr.hasTerminal) || step == _progressStep) return;
  _progressStep = step;
  (sink ?? stderr).writeln('flutter_patcher: $step...');
}

/// Development timing: with FLUTTER_PATCHER_TRACE=1 every external command
/// and marked phase prints its duration to stderr.
final bool _tracing = Platform.environment['FLUTTER_PATCHER_TRACE'] == '1';
final DateTime _traceStart = DateTime.now();

void trace(String label, [DateTime? since]) {
  if (!_tracing) return;
  final now = DateTime.now();
  final total = now.difference(_traceStart).inMilliseconds / 1000;
  final took = since == null
      ? ''
      : ' ${(now.difference(since).inMilliseconds / 1000).toStringAsFixed(1)}s';
  stderr.writeln('[trace ${total.toStringAsFixed(1)}s]$took $label');
}

String _traceArgs(List<String> args) {
  final shown = args
      .take(3)
      .map((a) => a.length > 40 ? '…${a.substring(a.length - 30)}' : a);
  return shown.join(' ');
}
