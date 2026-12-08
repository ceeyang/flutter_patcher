import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:archive/archive.dart';

import '../core.dart';
import '../keys/signer.dart';
import '../patch/package.dart';

/// Seals [draft] as the FPTC v1 file devices install, numbered [seq] and
/// signed by [signer], or unsigned for a host that trusts no key.
/// Ed25519 is deterministic: the same draft, sequence and key give the same bytes.
Future<Uint8List> sealPatch(
  PatchDraft draft, {
  Signer? signer,
  required int seq,
}) async {
  checkSeq(seq);
  final manifest = {...draft.manifest}..remove('draft_version');
  manifest['patch_seq'] = seq;
  final archive = ZipDecoder().decodeBytes(draft.payload);
  final payload = plainZip(
    {
      for (final file in archive)
        file.name: file.name == 'patch_manifest.json'
            ? utf8.encode(jsonEncode(manifest))
            : file.content as List<int>,
    },
    deflated: (manifest['code'] as Map)['kind'] == 'libapp'
        ? 'libapp.so'
        : null,
  );
  return _seal(draft.fingerprint, seq, payload, signer);
}

/// A withdrawal of the host [fingerprint]: a file with no payload. Devices
/// drop their patch and accept only files numbered above [seq].
Future<Uint8List> sealWithdrawal(
  String fingerprint, {
  Signer? signer,
  required int seq,
}) {
  checkSeq(seq);
  return _seal(fingerprint, seq, const [], signer);
}

/// Seals the file of the patch output [dir]: its draft, or when [withdrawal]
/// a withdrawal of its host [fingerprint].
Future<Uint8List> sealOutputFile(
  String dir,
  String fingerprint, {
  required bool withdrawal,
  Signer? signer,
  required int seq,
}) async => withdrawal
    ? sealWithdrawal(fingerprint, signer: signer, seq: seq)
    : sealPatch(await PatchDraft.read(dir), signer: signer, seq: seq);

/// The sequence of a file sealed now, unless one is given: the current Unix
/// time in seconds.
int sequenceNow() => DateTime.now().millisecondsSinceEpoch ~/ 1000;

/// How many seconds ahead of this computer's clock the store's file may be
/// numbered for [nextSequence] to follow it. Files published within one
/// second, one after another, each take the next number, and two computers
/// that publish are rarely more than seconds apart; a minute covers both.
/// Further ahead it is a clock that is wrong, and following it would number
/// every later file from the future.
const sequenceSlack = 60;

/// The sequence of a file published at [now] ([sequenceNow]) over the
/// store's file numbered [stored] (null when it holds none): the time, or
/// the number after [stored] when that is the time or up to [sequenceSlack]
/// seconds ahead of it. Null when [stored] is further ahead: a clock to
/// check. Never at or below [stored]: a device takes only a file numbered
/// above the last one it took.
int? nextSequence(int now, int? stored) {
  if (stored == null || stored < now) return now;
  return stored - now <= sequenceSlack ? stored + 1 : null;
}

void checkSeq(int seq) => require(
  seq > 0 && seq <= 0xffffffff,
  'PUBLISH_SEQUENCE_CONFLICT',
  'Sequence must be between 1 and 4294967295.',
);

Future<Uint8List> _seal(
  String fingerprint,
  int seq,
  List<int> payload,
  Signer? signer,
) async {
  final header = ByteData(82)
    ..setUint32(0, 0x46505443)
    ..setUint16(4, 1);
  header.buffer.asUint8List().setRange(6, 38, hexBytes(fingerprint));
  header.setUint32(38, seq);
  header.setUint64(42, payload.length);
  header.buffer.asUint8List().setRange(50, 82, sha256.convert(payload).bytes);
  final head = header.buffer.asUint8List();
  var signature = Uint8List(64);
  if (signer != null) signature = await signer.sign([...head, ...payload]);
  return Uint8List.fromList([...head, ...signature, ...payload]);
}
