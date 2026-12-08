import 'dart:io';

/// The arguments a tool prints its version with, when not `--version`:
/// OpenSSL 3 has only the `version` command and exits 1 on the option, so a
/// probe with it skipped every OpenSSL test without a word.
const _versionArgs = {
  'openssl': ['version'],
};

/// True when [tool] starts from PATH. Tests that need an external codec or
/// signer skip by tool presence, not by operating system.
bool hasTool(String tool, [List<String>? args]) {
  try {
    return Process.runSync(
          tool,
          args ?? _versionArgs[tool] ?? const ['--version'],
        ).exitCode ==
        0;
  } on ProcessException {
    return false;
  }
}

/// Git for Windows' own copy of [tool] (`<Git>\usr\bin\<tool>.exe`), found
/// from [gitExecutable]: `<Git>\cmd\git.exe` is what its installer puts on
/// PATH, `<Git>\mingw64\bin\git.exe` what a Git Bash finds first.
String? gitBundledTool(String tool, String gitExecutable) {
  var dir = File(gitExecutable).parent;
  for (var up = 0; up < 3; up++) {
    dir = dir.parent;
    final candidate = File(
      [dir.path, 'usr', 'bin', '$tool.exe'].join(Platform.pathSeparator),
    );
    if (candidate.existsSync()) return candidate.path;
  }
  return null;
}

final _commands = <String, String?>{};

/// What starts [tool]: its name when it is on PATH; on Windows, else the
/// copy bundled with the Git on PATH ([gitBundledTool]); null when neither.
String? _command(String tool) => _commands.putIfAbsent(tool, () {
  if (hasTool(tool)) return tool;
  if (!Platform.isWindows) return null;
  final ProcessResult where;
  try {
    where = Process.runSync('where', ['git']);
  } on ProcessException {
    return null;
  }
  if (where.exitCode != 0) return null;
  for (final git in '${where.stdout}'.split(RegExp(r'\r?\n'))) {
    if (git.trim().isEmpty) continue;
    final bundled = gitBundledTool(tool, git.trim());
    if (bundled != null &&
        hasTool(bundled, _versionArgs[tool] ?? const ['--version'])) {
      return bundled;
    }
  }
  return null;
});

/// The command tests run [tool] with; see [skipUnless].
String toolCommand(String tool) => _command(tool) ?? tool;

String? skipUnless(String tool) => _command(tool) != null
    ? null
    : '$tool is not on PATH${Platform.isWindows ? ' nor bundled with Git' : ''}';

/// Why one of [makers] (by name) cannot link a directory on this computer,
/// or null when each can: each makes one link to a new directory in a new
/// temporary directory, and throws when it cannot.
String? directoryLinkProblem(
  Map<String, void Function(String link, String target)> makers,
) {
  final temp = Directory.systemTemp.createTempSync('link-probe-');
  try {
    final sep = Platform.pathSeparator;
    final target = Directory('${temp.path}${sep}target')..createSync();
    var n = 0;
    for (final maker in makers.entries) {
      final link = '${temp.path}${sep}link${n++}';
      try {
        maker.value(link, target.path);
        if (FileSystemEntity.typeSync(link, followLinks: false) !=
            FileSystemEntityType.link) {
          throw StateError('no link was made');
        }
      } catch (error) {
        return 'This computer does not let this test process link a '
            'directory (${maker.key}: ${'$error'.trim()}). That is a local '
            'restriction, such as security software that refuses junctions '
            'to an unelevated process, not a flutter_patcher failure; run the '
            'tests elevated to include these.';
      }
    }
    return null;
  } finally {
    try {
      temp.deleteSync(recursive: true);
    } on FileSystemException {
      // Left in the system temporary directory.
    }
  }
}

/// Why the tests that link directories skip here, or null when they run.
/// Windows links a directory as a junction, both `Link.create` and
/// `mklink /J`, which needs no privilege; yet some computers refuse it to
/// an unelevated process. Other systems make symbolic links and are not
/// probed.
final String? skipUnlessDirectoryLinks = Platform.isWindows
    ? directoryLinkProblem({
        'Link.create': (link, target) => Link(link).createSync(target),
        'mklink /J': (link, target) {
          final result = Process.runSync('cmd', [
            '/c',
            'mklink',
            '/J',
            link,
            target,
          ]);
          if (result.exitCode != 0) {
            throw 'exit ${result.exitCode}: ${result.stdout}${result.stderr}';
          }
        },
      })
    : null;

/// The Dart VM that runs bin/flutter_patcher.dart. Under `dart test` this is
/// the running executable; under `flutter test` it is flutter_tester in
/// `<flutter>/bin/cache/artifacts/engine/<platform>/`, beside the SDK's Dart in
/// `<flutter>/bin/cache/dart-sdk/bin/`.
final String dartVm = () {
  final self = Platform.resolvedExecutable;
  final name = self.split(RegExp(r'[\\/]')).last.toLowerCase();
  if (name == 'dart' || name == 'dart.exe') return self;
  final cache = File(self).parent.parent.parent.parent.path;
  return [
    cache,
    'dart-sdk',
    'bin',
    Platform.isWindows ? 'dart.exe' : 'dart',
  ].join(Platform.pathSeparator);
}();
