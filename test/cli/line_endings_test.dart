import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'package:flutter_patcher/src/cli/core.dart';
import 'package:flutter_patcher/src/cli/patch/bytecode.dart';
import 'package:flutter_patcher/src/cli/patch/pipeline.dart';
import 'package:flutter_patcher/src/cli/patch/rules.dart';

/// A checkout with other line endings than the release's: patch is refused
/// as before, but says that line endings are all that differ, and how to fix
/// it. Nothing warns about line endings before it matters.
void main() {
  late Directory root;
  setUp(() async => root = await Directory.systemTemp.createTemp('crlf-'));
  tearDown(() => root.delete(recursive: true));

  const gradle = 'android/app/build.gradle.kts',
      kotlin = 'android/app/src/main/kotlin/MainActivity.kt';
  String digest(String text) => sha256.convert(utf8.encode(text)).toString();
  void write(String name, String text) => File(p.join(root.path, name))
    ..createSync(recursive: true)
    ..writeAsStringSync(text);
  Map state(Map<String, String> files) => {
    'app': {
      'native_files': {for (final e in files.entries) e.key: digest(e.value)},
    },
  };

  Failure refusal(List<String> lineEndings, {List<String>? files}) {
    final facts = PatchFacts('bytecode', 'android', 'work')
      ..appNativeChanged = true
      ..appNativeFiles = files ?? lineEndings
      ..lineEndingChanges = lineEndings;
    try {
      PatchRules().check(PatchStage.inputs, facts);
    } on Failure catch (failure) {
      return failure;
    }
    fail('patch was not refused');
  }

  test('files built with CRLF and now LF are named, with the fix', () async {
    write(gradle, 'a\nb\n');
    write(kotlin, 'k\n');
    final found = await lineEndingChanges(
      root.path,
      state({gradle: 'a\nb\n', kotlin: 'k\n'}),
      state({gradle: 'a\r\nb\r\n', kotlin: 'k\r\n'}),
      'app',
    );
    expect(found, [gradle, kotlin]..sort());
    final failure = refusal(found);
    expect(failure.code, 'PATCH_NATIVE_CHANGE');
    expect(failure.message, contains('only in line endings'));
    expect(failure.message, contains(gradle));
    expect(failure.message, contains('core.autocrlf'));
  });

  test('files built with LF and now CRLF are named too', () async {
    write(gradle, 'a\r\nb\r\n');
    expect(
      await lineEndingChanges(
        root.path,
        state({gradle: 'a\r\nb\r\n'}),
        state({gradle: 'a\nb\n'}),
        'app',
      ),
      [gradle],
    );
  });

  test('only real changes keep the plain refusal', () async {
    write(kotlin, 'changed\n');
    final found = await lineEndingChanges(
      root.path,
      state({kotlin: 'changed\n'}),
      state({kotlin: 'k\r\n'}),
      'app',
    );
    expect(found, isEmpty);
    expect(refusal(found).message, contains('rebuild host'));
    expect(refusal(found).message, isNot(contains('line endings')));
  });

  test(
    'a real change elsewhere still names the line-ending ones apart',
    () async {
      write(gradle, 'a\nb\n');
      write(kotlin, 'changed\n');
      final found = await lineEndingChanges(
        root.path,
        state({gradle: 'a\nb\n', kotlin: 'changed\n'}),
        state({gradle: 'a\r\nb\r\n', kotlin: 'k\r\n'}),
        'app',
      );
      expect(found, [gradle]);
      final message = refusal(found, files: [gradle, kotlin]).message;
      expect(message, contains('rebuild host'));
      // The real change is listed as such, the line-ending one separately.
      final real = message.substring(0, message.indexOf('line endings'));
      expect(real, contains(kotlin));
      expect(real, isNot(contains(gradle)));
      expect(
        message.substring(message.indexOf('line endings')),
        allOf(contains(gradle), contains('core.autocrlf')),
      );
    },
  );

  test('a new or removed native file does not hide line endings', () async {
    write(gradle, 'a\n');
    final found = await lineEndingChanges(
      root.path,
      state({gradle: 'a\n', kotlin: 'k\n'}),
      state({gradle: 'a\r\n', 'android/gone.kt': 'g\r\n'}),
      'app',
    );
    expect(found, [gradle]);
    final message = refusal(
      found,
      files: [gradle, '$kotlin (added)', 'android/gone.kt (removed)'],
    ).message;
    expect(message, contains('$kotlin (added)'));
    expect(message, contains('android/gone.kt (removed)'));
    expect(message, contains('only in line endings'));
  });

  group('Dart sources of a bytecode host', () {
    Map<String, Uri> roots() => {
      for (final name in ['app', 'pure', 'other'])
        name: Directory(p.join(root.path, name, 'lib')).uri,
    };

    test('those that differ only in line endings are told apart from real '
        'changes', () async {
      write('app/lib/main.dart', 'void main() {\r\n  print(1);\r\n}\r\n');
      write('app/lib/same.dart', 'int same = 1;\n');
      write('pure/lib/pure.dart', 'int pure = 2;\n');
      write('other/lib/other.dart', 'int other = 4;\n');
      final found = await compiledSourceChanges({
        'package:app/main.dart': digest('void main() {\n  print(1);\n}\n'),
        'package:app/same.dart': digest('int same = 1;\n'),
        // Built with CRLF, now LF.
        'package:pure/pure.dart': digest('int pure = 2;\r\n'),
        'package:other/other.dart': digest('int other = 3;\n'),
        'package:app/gone.dart': digest('int gone = 5;\n'),
        'package:missing/missing.dart': digest('int m = 6;\n'),
      }, roots());
      expect(found.changed, [
        'package:app/main.dart',
        'package:pure/pure.dart',
        'package:other/other.dart',
        'package:app/gone.dart',
        'package:missing/missing.dart',
      ]);
      expect(found.lineEndings, [
        'package:app/main.dart',
        'package:pure/pure.dart',
      ]);
    });

    test('a file without line breaks never differs only in them', () async {
      write('app/lib/main.dart', 'int a = 1;');
      final found = await compiledSourceChanges({
        'package:app/main.dart': digest('int a = 2;'),
      }, roots());
      expect(found.changed, ['package:app/main.dart']);
      expect(found.lineEndings, isEmpty);
    });
  });
}
