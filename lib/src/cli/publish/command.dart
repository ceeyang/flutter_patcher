import 'dart:convert';
import 'dart:io';

import 'package:args/args.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../core.dart';
import '../keys/keyring.dart';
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
        'File sequence; default the current Unix time in seconds. It must be '
        'above the sequence of the file the store holds.',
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
/// canonical ABI order, under one sequence.
Future<Map<String, dynamic>> publication(ArgResults args) async {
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
  final seq = args['seq'] == null
      ? sequenceNow()
      : int.tryParse(args['seq'] as String) ?? 0;
  final single = hosts.length == 1 && hosts.single == directory;

  /// [step] for the host of [dir]; a failure names its ABI when the output
  /// has several hosts.
  Future<T> each<T>(String dir, Future<T> Function() step) async {
    try {
      return await step();
    } on Failure catch (e) {
      if (single) rethrow;
      throw Failure(e.code, '${p.basename(dir)}: ${e.message}');
    }
  }

  // Every host's file is sealed before any is written: a host whose key is
  // not here fails the output, as it fails a host alone.
  final sealed = <_Sealed>[];
  for (final host in hosts) {
    sealed.add(await each(host, () => _seal(host, args, config, seq)));
  }
  final Map<String, dynamic> result;
  if (single) {
    result = await _publish(sealed.single, args, config);
  } else {
    final results = <String, Map<String, dynamic>>{};
    for (final host in sealed) {
      results[p.basename(host.directory)] = await each(
        host.directory,
        () => _publish(host, args, config),
      );
    }
    final statuses = {for (final r in results.values) r['status']};
    result = {
      'status': statuses.length == 1 ? statuses.single : 'mixed',
      'patch': directory,
      'publications': results,
    };
  }
  final published = single
      ? result['status'] == 'published'
      : (result['publications'] as Map).values.any(
          (r) => (r as Map)['status'] == 'published',
        );
  if (receipt != null && published) {
    await _requireNew(receipt);
    await writeObject(receipt, result);
  }
  return result;
}

/// One host's patch output, sealed as the file devices take.
class _Sealed {
  _Sealed(
    this.directory,
    this.host,
    this.withdraw,
    this.signed,
    this.bytes,
    this.seq,
  );
  final String directory;
  final Map<String, String> host;
  final bool withdraw, signed;
  final List<int> bytes;
  final int seq;
  String get name => patchFileName(host);
}

/// Seals the draft, or a withdrawal of the host, of one host's output
/// [directory] as [seq], signed when its host trusts a key.
Future<_Sealed> _seal(
  String directory,
  ArgResults args,
  ProjectConfig config,
  int seq,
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
  checkSeq(seq);
  final signer = patchKey == '-'
      ? null
      : await Keyring(
          patchKey as String,
          keyFile: args['key-file'] as String?,
          command: config.signingCommand,
        ).signer();
  final bytes = await sealOutputFile(
    directory,
    host['fingerprint']!,
    withdrawal: withdraw,
    signer: signer,
    seq: seq,
  );
  return _Sealed(directory, host, withdraw, signer != null, bytes, seq);
}

/// Writes [sealed] to the project's store unless the store holds it already
/// or a newer file of its host; asks first unless --yes.
Future<Map<String, dynamic>> _publish(
  _Sealed sealed,
  ArgResults args,
  ProjectConfig config,
) async {
  final name = sealed.name, host = sealed.host, seq = sealed.seq;
  final withdraw = sealed.withdraw, directory = sealed.directory;
  final cache = managedCache(null);
  await Directory(cache).create(recursive: true);
  final work = await RunWork.create(p.join(cache, 'publish'));
  final Map<String, dynamic> result;
  try {
    final store = openPublishStore(
      Uri.parse(config.store),
      Commands(cache),
      work,
    );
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
    final summary = {
      'action': withdraw ? 'withdraw' : 'publish',
      'file': name,
      'store': config.store,
      'signed': sealed.signed,
    };
    if (current != null && current.fingerprint == host['fingerprint']) {
      // A sequence changes the payload too: compare the drafts it carries.
      final same = withdraw
          ? current.withdrawal
          : !current.withdrawal &&
                sha256
                        .convert(
                          (await sealPatch(
                            await PatchDraft.read(directory),
                            seq: current.seq,
                          )).sublist(patchHeaderSize),
                        )
                        .toString() ==
                    current.payloadSha256;
      if (same) {
        return {...summary, 'status': 'already_published', 'seq': current.seq};
      }
    }
    require(
      current == null || seq > current.seq,
      'PUBLISH_SEQUENCE_CONFLICT',
      'The store holds $name numbered ${current?.seq}, which devices may '
          'have taken already; this one would be $seq. Check this '
          'computer\'s clock, or publish with --seq ${(current?.seq ?? 0) + 1}.',
    );
    if (!await confirmed(
      args,
      '${withdraw ? 'Withdraw the patch of' : 'Publish'} $name as $seq '
      'to ${config.store}?',
    )) {
      return {...summary, 'status': 'preview', 'seq': seq};
    }
    require(
      await store.write(name, sealed.bytes, existing?.token),
      'PUBLISH_CONFLICT',
      '$name changed in the store while publishing; publish again.',
    );
    result = {...summary, 'status': 'published', 'seq': seq};
  } finally {
    await RunWork.finish(work);
  }
  final store = Uri.parse(config.store);
  if (store.scheme == 'file' && !config.urlIsLocal) {
    stderr.writeln(
      'Devices see this file once it is at ${config.url}/$name: upload '
      '${p.join(store.toFilePath(), name)} there.',
    );
  }
  return result;
}

Future<void> _requireNew(String path) async {
  await rejectLinks(path);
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
  if (!stdin.hasTerminal) return false;
  stderr.write('$question [y/N] ');
  return (stdin.readLineSync() ?? '').trim().toLowerCase() == 'y';
}
