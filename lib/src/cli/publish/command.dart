import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../core.dart';
import '../keys/keyring.dart';
import '../keys/signer.dart';
import '../patch/outputs.dart';
import '../patch/package.dart';
import '../project.dart';
import '../run_work.dart';
import '../sdk/host.dart';
import '../../patch_file.dart';
import 'seal.dart';
import 'store.dart';

ArgParser publishOptions() => ArgParser()
  ..addFlag('help', abbr: 'h', negatable: false)
  ..addFlag(
    'yes',
    abbr: 'y',
    negatable: false,
    help:
        'Publish without asking; otherwise preview, then ask when '
        'interactive.',
  )
  ..addOption(
    'project',
    help: 'Application directory; default the current one.',
  )
  ..addOption(
    'patch',
    help: 'A patch output directory; default the project\'s latest patch.',
  )
  ..addFlag(
    'withdraw',
    negatable: false,
    help:
        'Write a withdrawal for that patch\'s host instead: devices that '
        'apply it drop their patch and run the installed version.',
  )
  ..addOption(
    'key-file',
    help:
        'A key bundle to sign with before ${Keyring.environmentVariable}, '
        'signing.command and the key store.',
  )
  ..addOption(
    'seq',
    help:
        'File sequence; default the current Unix time in seconds, or the '
        'number after that of the store file when it is up to a minute '
        'ahead. '
        'It must be above the sequence of the file the store holds.',
  )
  ..addOption('receipt', help: 'New output JSON file for the result.');

Future<int> publishCommand(ArgResults args) async {
  stdout.writeln(
    jsonEncode({'command': 'publish', ...await publication(args)}),
  );
  return 0;
}

/// Seals a patch output's draft, or a withdrawal of its host, numbered now,
/// as the patch file devices take and writes it to the project's store as
/// `<fileName>`, replacing the file there only with a newer one. An output
/// of a package of several hosts ([hostOutputs]) publishes each host's, in
/// canonical ABI order, under one sequence ([nextSequence] over the newest
/// of their files in the store): every file is checked against the store
/// and sealed, and the publication confirmed once, before any is written.
/// [confirm] asks the question ([confirmed]).
Future<Map<String, dynamic>> publication(
  ArgResults args, {
  Future<bool> Function(ArgResults args, String question) confirm = confirmed,
}) async {
  requireSupportedHost();
  require(
    args.rest.isEmpty,
    'PUBLISH_CONFIG_INVALID',
    'Use publish [--patch DIR] [--withdraw] [--seq N] [--yes]',
  );
  final receipt = args['receipt'] as String?;
  if (receipt != null) await _requireNew(receipt);
  final project = p.absolute(
    args['project'] as String? ?? Directory.current.path,
  );
  final config = await ProjectConfig.load(project);
  final directory =
      args['patch'] as String? ?? await latestPatchOutput(project);
  require(
    directory != null,
    'PUBLISH_CONFIG_INVALID',
    'No patch to publish; run patch first or pass --patch.',
  );
  final hosts = await hostOutputs(directory!);
  require(
    hosts.isNotEmpty,
    'PUBLISH_CONFIG_INVALID',
    '$directory is not a patch output: it has no patch.json. Pass the '
        'directory patch wrote, or drop --patch for the latest one.',
  );
  final requested = args['seq'] == null
      ? null
      : int.tryParse(args['seq'] as String) ?? 0;
  if (requested != null) checkSeq(requested);
  final single = hosts.length == 1 && hosts.single == directory;
  String abiOf(_Host host) => p.basename(host.directory);

  /// [step] for [host]; a failure names its ABI when the output has
  /// several hosts.
  Future<T> each<T>(String host, Future<T> Function() step) async {
    try {
      return await step();
    } on Failure catch (e) {
      if (single) rethrow;
      throw Failure(e.code, '${p.basename(host)}: ${e.message}');
    }
  }

  // Every host's signer is ready before the store is read: a host whose key
  // is not here fails the output, as it fails a host alone.
  final prepared = <_Host>[];
  for (final host in hosts) {
    prepared.add(await each(host, () => _host(host, args, config)));
  }
  final cache = managedCache(null, buildTrees: false);
  await Directory(cache).create(recursive: true);
  final work = await RunWork.create(p.join(cache, 'publish'));
  final results = <_Host, Map<String, dynamic>>{};
  try {
    final store = openPublishStore(
      Uri.parse(config.store),
      Commands(cache),
      work,
    );
    // Every host is checked against the store before any file is written.
    final checked = <_Checked>[];
    for (final host in prepared) {
      final check = await each(
        host.directory,
        () => _check(host, store, config),
      );
      if (check.done != null) results[host] = check.done!;
      checked.add(check);
    }
    final pending = [
      for (final check in checked)
        if (check.done == null) check,
    ];
    if (pending.isNotEmpty) {
      // One sequence for every file: numbered now, or right after the
      // newest of these hosts' files in the store when that was numbered
      // within this second or a little ahead of this clock.
      final now = sequenceNow();
      final next = [
        for (final check in pending) nextSequence(now, check.current?.seq),
      ];
      final seq =
          requested ??
          (next.contains(null)
              ? now
              : next.fold<int>(now, (a, b) => b! > a ? b : a));
      for (final check in pending) {
        await each(check.host.directory, () async {
          final name = check.host.name, current = check.current;
          require(
            current == null || seq > current.seq,
            'PUBLISH_SEQUENCE_CONFLICT',
            'The store holds $name numbered ${current?.seq}, which devices '
                'may have taken already; this one would be $seq. Check '
                'this computer\'s clock, or publish with --seq '
                '${(current?.seq ?? 0) + 1}.',
          );
        });
      }
      checkSeq(seq);
      // Every host's file is sealed before any is written.
      final sealed = <_Checked, List<int>>{};
      for (final check in pending) {
        final host = check.host;
        sealed[check] = await each(
          host.directory,
          () => sealOutputFile(
            host.directory,
            host.host['fingerprint']!,
            withdrawal: host.withdraw,
            signer: host.signer,
            seq: seq,
          ),
        );
      }
      final question = single
          ? '${prepared.single.withdraw ? 'Withdraw the patch of' : 'Publish'} '
                '${prepared.single.name} as $seq to ${config.store}?'
          : 'Publish ${[for (final check in pending) check.host.withdraw ? 'the withdrawal ${check.host.name}' : check.host.name].join(', ')} as $seq to ${config.store}?';
      if (!await confirm(args, question)) {
        for (final check in pending) {
          results[check.host] = {
            ...check.summary,
            'status': 'preview',
            'seq': seq,
          };
        }
      } else {
        final written = <String>[];
        for (final check in pending) {
          final name = check.host.name;
          require(
            await store.write(name, sealed[check]!, check.existing?.token),
            'PUBLISH_CONFLICT',
            single
                ? '$name changed in the store while publishing; publish again.'
                : '${abiOf(check.host)}: $name changed in the store while '
                      'publishing; publish again.'
                      '${written.isEmpty ? ' Nothing was written.' : ' Already written: ${written.join(', ')}.'}',
          );
          written.add(abiOf(check.host));
          results[check.host] = {
            ...check.summary,
            'status': 'published',
            'seq': seq,
          };
        }
      }
    }
  } finally {
    await RunWork.finish(work);
  }
  final storeUri = Uri.parse(config.store);
  for (final host in prepared) {
    if (results[host]!['status'] == 'published' &&
        storeUri.scheme == 'file' &&
        !config.urlIsLocal) {
      stderr.writeln(
        'Devices see this file once it is at ${config.url}/${host.name}: '
        'upload ${p.join(storeUri.toFilePath(), host.name)} there.',
      );
    }
  }
  final Map<String, dynamic> result;
  if (single) {
    result = results[prepared.single]!;
  } else {
    final statuses = {for (final r in results.values) r['status']};
    result = {
      'status': statuses.length == 1 ? statuses.single : 'mixed',
      'patch': directory,
      'publications': {for (final host in prepared) abiOf(host): results[host]},
    };
  }
  if (receipt != null &&
      results.values.any((r) => r['status'] == 'published')) {
    await _requireNew(receipt);
    await writeObject(receipt, result);
  }
  return result;
}

/// One host's patch output, ready to seal as the file devices take.
class _Host {
  _Host(this.directory, this.host, this.withdraw, this.signer);
  final String directory;
  final Map<String, String> host;
  final bool withdraw;
  final Signer? signer;
  String get name => patchFileName(host);
}

/// The draft, or a withdrawal of the host, of one host's output
/// [directory], with the signer of the key its host trusts, if any.
Future<_Host> _host(
  String directory,
  ArgResults args,
  ProjectConfig config,
) async {
  final report = await readObject(p.join(directory, 'patch.json'));
  final scope = report['scope'], patchKey = report['patch_key'];
  require(
    outputStatuses.contains(report['status']) &&
        scope is Map &&
        patchKey is String,
    'PATCH_BASELINE_INCOMPATIBLE',
    '$directory is not a patch output of this flutter_patcher; patch again.',
  );
  final withdraw =
      args['withdraw'] == true || report['status'] == 'withdrawal_created';
  final host = Map<String, String>.from(scope as Map);
  final signer = patchKey == '-'
      ? null
      : await Keyring(
          patchKey as String,
          keyFile: args['key-file'] as String?,
          command: config.signingCommand,
        ).signer();
  return _Host(directory, host, withdraw, signer);
}

/// A host checked against the store: what it holds of the host's file
/// ([current], its header), and [done] when the store holds this one
/// already.
class _Checked {
  _Checked(this.host, this.existing, this.current, this.summary, this.done);
  final _Host host;
  final StoredObject? existing;
  final PatchHeader? current;
  final Map<String, dynamic> summary;
  final Map<String, dynamic>? done;
}

/// What the store holds of [host]'s file: this one already, none of its
/// host's, or another, which the sequence must be above.
Future<_Checked> _check(
  _Host host,
  PublishStore store,
  ProjectConfig config,
) async {
  final name = host.name, withdraw = host.withdraw;
  final existing = await store.read(name);
  PatchHeader? current;
  try {
    current = existing == null ? null : PatchHeader.parse(existing.bytes);
  } on FormatException {
    throw Failure(
      'PUBLISH_STORE_INVALID',
      'The store holds $name, which is not a patch file; remove it.',
    );
  }
  final summary = <String, dynamic>{
    'action': withdraw ? 'withdraw' : 'publish',
    'file': name,
    'store': config.store,
    'signed': host.signer != null,
  };
  if (current != null && current.fingerprint == host.host['fingerprint']) {
    // A sequence changes the payload too: compare the drafts it carries.
    final same = withdraw
        ? current.withdrawal
        : !current.withdrawal &&
              sha256
                      .convert(
                        (await sealPatch(
                          await PatchDraft.read(host.directory),
                          seq: current.seq,
                        )).sublist(patchHeaderSize),
                      )
                      .toString() ==
                  current.payloadSha256;
    if (same) {
      return _Checked(host, existing, current, summary, {
        ...summary,
        'status': 'already_published',
        'seq': current.seq,
      });
    }
  }
  return _Checked(host, existing, current, summary, null);
}

Future<void> _requireNew(String path) async {
  await rejectLinks(path, what: 'Receipt path');
  require(
    !await File(path).exists(),
    'PUBLISH_CONFIG_INVALID',
    'Receipt target already exists',
  );
}

/// Publishing changes what devices install: unless --yes says so, ask
/// before committing, and only preview when no one can answer.
Future<bool> confirmed(ArgResults args, String question) async {
  if (args['yes'] == true) return true;
  if (!_canAsk()) return false;
  stderr.write('$question [y/N] ');
  try {
    return (stdin.readLineSync() ?? '').trim().toLowerCase() == 'y';
  } on IOException {
    // Input that cannot be read is no answer.
    return false;
  }
}

/// Whether standard input is a terminal someone can answer in. Windows
/// reports its null device (`< NUL`, a detached CI step) as one, though it
/// has no console mode and reading it fails; Dart on Linux and macOS calls
/// every character device a terminal, `/dev/null` too, which has no
/// terminal modes either.
bool _canAsk() {
  try {
    if (!stdin.hasTerminal) return false;
    stdin.echoMode;
    return true;
  } on IOException {
    return false;
  }
}
