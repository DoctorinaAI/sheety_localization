import 'dart:io' as io;

import 'package:path/path.dart' as path;
import 'package:sheety_localization/sheety_localization.dart';
import 'package:sheety_localization/src/localize/local_harness_client.dart';
import 'package:sheety_localization/src/localize/localization_run.dart';
import 'package:test/test.dart';

void main() {
  const prompt = 'Translate Hello {name}\n' r'$(exit 99)';
  final schema = buildLocalizationPrompt(
    label: 'greeting',
    source: 'Hello {name}',
    languages: const ['de'],
  ).schema;
  late io.Directory temp;

  group('local translation harness', skip: io.Platform.isWindows, () {
    setUp(() async {
      temp = await io.Directory.systemTemp.createTemp('sheety-harness-test-');
    });

    tearDown(() => temp.delete(recursive: true));

    Future<String> executable(String script) async {
      final file = io.File(path.join(temp.path, 'test-cli'));
      await file.writeAsString('#!/bin/sh\nset -eu\n$script\n');
      final chmod = await io.Process.run('chmod', ['700', file.path]);
      expect(chmod.exitCode, 0);
      return file.path;
    }

    test('Codex reads stdin and returns the declared final message', () async {
      final command = await executable(r'''
test "$1" = --ask-for-approval
test "$2" = never
test "$3" = exec
test "$PWD" != "$(dirname "$0")"
test "$(cat)" = 'Translate Hello {name}
$(exit 99)'
test -f schema.json
grep -q 'Preserve ICU' prompt.txt
printf '%s' '{"label":"wrong","localization":{}}'
printf '%s' '{"label":"greeting","localization":{"de":{"text":"Hallo {name}"}}}' > answer.json
''');
      final client = LocalHarnessClient(
        harness: LocalHarness.codex,
        executable: command,
        systemPrompt: 'Preserve ICU placeholders.',
      );
      final answer = await client(prompt: prompt, schema: schema);
      expect(answer.label, 'greeting');
      expect(answer.localization['de'], {'text': 'Hallo {name}'});
    });

    test('Claude Code reads the structured output envelope', () async {
      final command = await executable(r'''
test "$1" = --print
test "$(cat)" = 'Translate Hello {name}
$(exit 99)'
printf '%s' '{"is_error":false,"structured_output":{"label":"greeting","localization":{"de":{"text":"Hallo {name}"}}}}'
''');
      final client = LocalHarnessClient(
        harness: LocalHarness.claudeCode,
        executable: command,
      );
      final answer = await client(prompt: prompt, schema: schema);
      expect(answer.label, 'greeting');
      expect(answer.localization['de'], {'text': 'Hallo {name}'});
    });

    test('rejects an unstructured answer', () async {
      final command = await executable(r'''
cat > /dev/null
printf '%s' '{"is_error":false,"result":"Not JSON"}'
''');
      final client = LocalHarnessClient(
        harness: LocalHarness.claudeCode,
        executable: command,
      );
      await expectLater(
        client(prompt: prompt, schema: schema),
        throwsA(isA<LocalizationResponseException>()),
      );
    });

    test('reports an authentication failure without raw CLI output', () async {
      final command = await executable(r'''
printf '%s' '{"is_error":true,"result":"Not logged in. Please run /login. private-output"}'
exit 1
''');
      final client = LocalHarnessClient(
        harness: LocalHarness.claudeCode,
        executable: command,
      );
      await expectLater(
        client(prompt: prompt, schema: schema),
        throwsA(isA<LocalizationApiException>()
            .having((error) => error.isFatal, 'fatal', isTrue)
            .having((error) => error.message, 'message',
                allOf(contains('Sign in'), isNot(contains('private-output'))))),
      );
    });

    test('reports a missing executable as fatal', () async {
      final client = LocalHarnessClient(
        harness: LocalHarness.codex,
        executable: path.join(temp.path, 'missing'),
      );
      await expectLater(
        client(prompt: prompt, schema: schema),
        throwsA(isA<LocalizationApiException>()
            .having((error) => error.isFatal, 'fatal', isTrue)
            .having((error) => error.message, 'message', contains('PATH'))),
      );
    });

    test('terminates the child on request timeout', () async {
      final command = await executable('exec sleep 20');
      final client = LocalHarnessClient(
        harness: LocalHarness.codex,
        executable: command,
        timeout: const Duration(milliseconds: 150),
      );
      await expectLater(
        client(prompt: prompt, schema: schema).timeout(
          const Duration(seconds: 5),
        ),
        throwsA(isA<LocalizationApiException>().having(
            (error) => error.message, 'message', contains('timed out'))),
      );
    });

    test('terminates the child when the run stops', () async {
      final command = await executable(r'''
touch "$(dirname "$0")/started"
exec sleep 20
''');
      final client = LocalHarnessClient(
        harness: LocalHarness.codex,
        executable: command,
      );
      final run = LocalizationRun((error, trace) => fail('$error'));
      final outcome = expectLater(
        run.run(() => client(prompt: prompt, schema: schema)),
        throwsA(isA<Exception>()),
      );
      final started = io.File(path.join(temp.path, 'started'));
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (!await started.exists() && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(await started.exists(), isTrue);
      run.stop();
      await outcome.timeout(const Duration(seconds: 5));
    });
  });
}
