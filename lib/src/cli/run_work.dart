import 'dart:io';

import 'package:path/path.dart' as p;

import 'core.dart';

/// Work directories of one kind of run (`<cache>/builds/run`,
/// `<cache>/patches/run`), one per run. A run that succeeds removes its own;
/// a failed run leaves its directory (with `failure.json`) as evidence, and
/// only the newest [keepFailed] of those stay, pruned when a run starts and
/// when one fails ([fail]). A directory without either is
/// a run that never finished (a killed process); after [abandoned] it goes,
/// or at once when the run pruning holds the cache lock (`doctor.lock`,
/// which every build and patch holds): no other run of that kind can be
/// alive then.
class RunWork {
  RunWork._();

  static const keepFailed = 3;
  static const abandoned = Duration(days: 1);

  /// Prunes [base]'s earlier runs, then creates this run's directory.
  /// [exclusive]: the caller holds the cache lock, so no other run under
  /// [base] is alive.
  static Future<String> create(String base, {bool exclusive = false}) async {
    // Named in messages as evidence: with the platform's separators only.
    base = p.normalize(base);
    await prune(base, exclusive: exclusive);
    final work = temporaryName(base);
    await rejectLinks(work);
    await Directory(work).create(recursive: true);
    return work;
  }

  /// Where every SO run under [cache] copies and builds the project.
  ///
  /// Flutter compiles two libraries of no package (the bootstrap entry and
  /// its own plugin registrant) under their file URIs, so libapp.so carries
  /// the directory it was built in. A host's build and the rebuilds its
  /// patches are must therefore happen in one directory, or no rebuild
  /// equals the host's libapp.so and an unchanged project still makes a
  /// patch. That holds for one user and cache only; a host that recorded
  /// its Dart sources (`dartSourcesDigest`) is compared by them wherever
  /// its patch is built. Runs hold the cache lock, so they never share it
  /// at once.
  static Future<String> soProject(String cache) async {
    final dir = Directory(p.join(cache, 'so', 'work'));
    await rejectLinks(dir.path);
    if (await dir.exists()) await dir.deleteRetry(recursive: true);
    await dir.create(recursive: true);
    return dir.path;
  }

  /// The run succeeded: its evidence is no longer needed. A file another
  /// process still holds leaves the rest to a later [prune].
  static Future<void> finish(String work) async {
    try {
      await Directory(work).deleteRetry(recursive: true);
    } on FileSystemException {
      // Abandoned without failure.json: pruned once it is old enough.
    }
  }

  /// The run failed: [record] goes in its `failure.json`, and its directory
  /// stays as evidence. Then only the newest [keepFailed] failed runs stay,
  /// this one among them, so no more than that are left between runs.
  static Future<void> fail(String work, Map<String, Object?> record) async {
    await writeObject(p.join(work, 'failure.json'), record);
    final pending = work.lastIndexOf('.pending-');
    if (pending < 0) return;
    try {
      await prune(work.substring(0, pending));
    } on FileSystemException {
      // Left to the next run's prune; the failure is what is reported.
    }
  }

  static Future<void> prune(
    String base, {
    DateTime? now,
    bool exclusive = false,
  }) async {
    final parent = Directory(p.dirname(base));
    if (!await parent.exists()) return;
    final prefix = '${p.basename(base)}.pending-';
    final at = now ?? DateTime.now();
    final failed = <(DateTime, Directory)>[];
    await for (final entry in parent.list(followLinks: false)) {
      if (entry is! Directory || !p.basename(entry.path).startsWith(prefix)) {
        continue;
      }
      final marker = File(p.join(entry.path, 'failure.json'));
      if (await marker.exists()) {
        failed.add(((await marker.stat()).modified, entry));
      } else if (exclusive ||
          at.difference((await entry.stat()).modified) > abandoned) {
        await finish(entry.path);
      }
    }
    failed.sort((a, b) => b.$1.compareTo(a.$1));
    for (final (_, entry) in failed.skip(keepFailed)) {
      await finish(entry.path);
    }
  }
}
