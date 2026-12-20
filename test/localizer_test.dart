import 'dart:async';

import 'package:test/test.dart';

import 'sheety.dart';

/// Scripted [LocalizationClient] that records which languages were requested.
class FakeClient implements LocalizationClient {
  FakeClient(this.handler);

  /// Answers a request for [languages]; throw to simulate a failed batch.
  final FutureOr<Map<String, String>> Function(List<String> languages) handler;

  /// Languages of every request, in call order.
  final List<List<String>> calls = <List<String>>[];

  @override
  Future<LocalizationResponse> call({
    required String prompt,
    required Map<String, Object?> schema,
  }) async {
    final localization = (schema['properties']!
        as Map<String, Object?>)['localization']! as Map<String, Object?>;
    final languages = (localization['required']! as List<Object?>)
        .cast<String>()
        .toList(growable: false);
    calls.add(languages);
    final texts = await handler(languages);
    return (
      label: 'greeting',
      localization: <String, Object?>{
        for (final MapEntry(:key, :value) in texts.entries)
          key: <String, Object?>{'text': value},
      },
    );
  }
}

LocalizeRow rowWith(List<String> codes) => LocalizeRow(
      row: 1,
      label: 'greeting',
      description: null,
      meta: null,
      source: 'Hello',
      cells: <LocalizeCell>[
        for (var i = 0; i < codes.length; i++)
          LocalizeCell(column: 4 + i, code: codes[i], text: ''),
      ],
    );

Map<String, String> translateAll(List<String> languages) =>
    <String, String>{for (final code in languages) code: 'text-$code'};

class RecordingSheets implements SheetsGateway {
  RecordingSheets(this.onWrite);

  final Future<void> Function(List<SheetUpdate>) onWrite;

  @override
  Stream<SheetData> fetch({List<RegExp> ignore = const []}) =>
      const Stream.empty();

  @override
  Future<void> write(List<SheetUpdate> updates) => onWrite(updates);
}

void main() {
  // Keep the test output clean: the pipeline logs every rejection to stderr.
  final logOut = $log, errOut = $err;
  setUp(() {
    $log = (_) {};
    $err = (_) {};
  });
  tearDown(() {
    $log = logOut;
    $err = errOut;
  });

  group('localizeSheet', () {
    test('saves validated cells from active rows before a fatal error',
        () async {
      const error = LocalizationApiException('test', 'Credits exhausted',
          statusCode: 402);
      final pending = Completer<Map<String, String>>();
      final pendingStarted = Completer<void>();
      final writeStarted = Completer<void>();
      final allowWrite = Completer<void>();
      final client = FakeClient((languages) async {
        switch (languages.single) {
          case 'it':
            await pendingStarted.future;
            throw error;
          case 'ru':
            pendingStarted.complete();
            return pending.future;
          default:
            return translateAll(languages);
        }
      });
      final updates = <(String, String)>[];
      final sheets = RecordingSheets((batch) async {
        if (!writeStarted.isCompleted) writeStarted.complete();
        await allowWrite.future;
        updates.addAll(batch.map((update) => (update.range, update.value)));
      });
      var finished = false;
      final result = localizeSheet(
        sheets: sheets,
        title: 'landing',
        rows: [
          rowWith(['fr', 'it', 'ja']),
          rowWith(['de', 'ru'])..row = 2,
          rowWith(['es'])..row = 3,
        ],
        client: client,
        cellsPerBatch: 1,
        workers: 2,
      ).whenComplete(() => finished = true);
      final done = expectLater(result, throwsA(same(error)));
      try {
        await writeStarted.future.timeout(const Duration(seconds: 5));
        expect(finished, isFalse);
      } finally {
        allowWrite.complete();
        await done.timeout(const Duration(seconds: 5));
        pending.complete({'ru': 'Привет'});
      }
      expect(
          updates, [("'landing'!E2", 'text-fr'), ("'landing'!E3", 'text-de')]);
      expect(client.calls.map((languages) => languages.single),
          unorderedEquals(['fr', 'it', 'de', 'ru']));
    });

    test('reports failed writes after saving other rows', () async {
      final saved = <String>[];
      final sheets = RecordingSheets((batch) async {
        final range = batch.single.range;
        if (range.endsWith('2')) {
          throw const SheetsException('Bad range', statusCode: 400);
        }
        saved.add(range);
      });
      final failures = await localizeSheet(
        sheets: sheets,
        title: 'landing',
        rows: [
          rowWith(['fr']),
          rowWith(['de'])..row = 2
        ],
        client: FakeClient(translateAll),
        cellsPerBatch: 1,
        workers: 1,
      );
      expect(failures, 1);
      expect(saved, ["'landing'!E3"]);
    });
  });

  group('localizeRows', () {
    test('emits completed rows while later translations are still pending',
        () async {
      final blocker = Completer<Map<String, String>>();
      final client = FakeClient((languages) =>
          languages.single == 'de' ? blocker.future : translateAll(languages));
      final first = rowWith(['uk', 'fr']);
      final second = rowWith(['de']);
      final receivedFirst = Completer<void>();
      final emitted = <LocalizeRow>[];
      final subscription = localizeRows(
        rows: [first, second],
        client: client,
        cellsPerBatch: 1,
        concurrentRows: 1,
      ).listen((row) {
        emitted.add(row);
        if (row == first) receivedFirst.complete();
      });
      final done = subscription.asFuture<void>();
      try {
        await receivedFirst.future.timeout(const Duration(seconds: 5));
        expect(emitted, [same(first)]);
        expect(client.calls.take(2), [
          ['uk'],
          ['fr'],
        ]);
      } finally {
        blocker.complete({'de': 'Hallo'});
        await done;
      }
      expect(emitted, [same(first), same(second)]);
    });

    test('emits the row and fills every cell on success', () async {
      final client = FakeClient(translateAll);
      final row = rowWith(['uk', 'ru', 'de']);

      final emitted = await localizeRows(
        rows: [row],
        client: client,
        cellsPerBatch: 3,
      ).toList();

      expect(emitted, [same(row)]);
      expect(client.calls, [
        ['uk', 'ru', 'de']
      ]);
      expect(row.cells.map((c) => c.text), ['text-uk', 'text-ru', 'text-de']);
    });

    test('splits a failed batch into single-language retries', () async {
      final client = FakeClient((languages) {
        if (languages.length > 1)
          throw const LocalizationResponseException(
            'Model returned invalid JSON payload',
          );
        return translateAll(languages);
      });
      final row = rowWith(['uk', 'ru', 'de']);

      final emitted = await localizeRows(
        rows: [row],
        client: client,
        cellsPerBatch: 3,
      ).toList();

      expect(emitted, [same(row)]);
      expect(client.calls, [
        ['uk', 'ru', 'de'], // failed batch
        ['uk'], // fallback, one language at a time
        ['ru'],
        ['de'],
      ]);
      expect(row.cells.every((c) => !c.isEmpty), isTrue);
    });

    test('a hopeless language does not poison its neighbours', () async {
      final client = FakeClient((languages) {
        // "xx" is the rare language the model chokes on: it breaks the whole
        // batch, and keeps breaking when asked on its own.
        if (languages.contains('xx')) throw TimeoutException('stuck');
        return translateAll(languages);
      });
      final row = rowWith(['uk', 'xx', 'de']);

      final emitted = await localizeRows(
        rows: [row],
        client: client,
        cellsPerBatch: 3,
      ).toList();

      expect(emitted, [same(row)], reason: 'partial rows must still be saved');
      expect(client.calls, [
        ['uk', 'xx', 'de'],
        ['uk'],
        ['xx'],
        ['de'],
      ]);
      expect(row.cellFor('uk')!.text, 'text-uk');
      expect(row.cellFor('de')!.text, 'text-de');
      expect(row.cellFor('xx')!.isEmpty, isTrue);
    });

    test('retries only the language whose translation is invalid', () async {
      final row = rowWith(['uk', 'ru', 'de']);
      row.source = 'Hello, {name}!';
      var attempt = 0;
      final client = FakeClient((languages) {
        attempt++;
        if (attempt == 1)
          return <String, String>{
            'uk': 'Привіт, {name}!',
            'ru': 'Привет!', // dropped the placeholder
            'de': 'Hallo, {name}!',
          };
        return <String, String>{
          for (final code in languages) code: 'Привет, {name}!',
        };
      });

      final emitted = await localizeRows(
        rows: [row],
        client: client,
        cellsPerBatch: 3,
      ).toList();

      expect(emitted, [same(row)]);
      expect(client.calls, [
        ['uk', 'ru', 'de'],
        ['ru'], // only the rejected language is retried
      ]);
      expect(row.cellFor('uk')!.text, 'Привіт, {name}!');
      expect(row.cellFor('ru')!.text, 'Привет, {name}!');
      expect(row.cellFor('de')!.text, 'Hallo, {name}!');
    });

    test('does not retry a request that was already single-language', () async {
      final client = FakeClient((languages) {
        if (languages.single == 'xx') throw StateError('boom');
        return translateAll(languages);
      });
      final row = rowWith(['uk', 'xx']);

      await localizeRows(rows: [row], client: client, cellsPerBatch: 1)
          .toList();

      expect(client.calls, [
        ['uk'],
        ['xx'], // failed once, not retried with the same prompt
      ]);
      expect(row.cellFor('xx')!.isEmpty, isTrue);
    });

    test('does not emit a row where nothing could be localized', () async {
      final client = FakeClient((languages) => throw StateError('boom'));
      final row = rowWith(['uk', 'ru']);

      final emitted = await localizeRows(
        rows: [row],
        client: client,
        cellsPerBatch: 2,
      ).toList();

      expect(emitted, isEmpty);
    });

    test('keeps the batch size when there are more languages than fit',
        () async {
      final client = FakeClient(translateAll);
      final row = rowWith(['uk', 'ru', 'de', 'fr', 'es']);

      await localizeRows(rows: [row], client: client, cellsPerBatch: 2)
          .toList();

      expect(client.calls, [
        ['uk', 'ru'],
        ['de', 'fr'],
        ['es'],
      ]);
    });

    test('tolerates a label the model rewrote', () async {
      final client = FakeClient(translateAll);
      final row = rowWith(['uk'])..label = 'other_label';

      final emitted = await localizeRows(
        rows: [row],
        client: client,
        cellsPerBatch: 3,
      ).toList();

      expect(emitted, [same(row)]);
      expect(row.cellFor('uk')!.text, 'text-uk');
    });

    test('processes rows independently', () async {
      final client = FakeClient((languages) {
        if (languages.contains('xx')) throw StateError('boom');
        return translateAll(languages);
      });
      final good = rowWith(['uk'])..label = 'good';
      final bad = rowWith(['xx'])..label = 'bad';

      final emitted = await localizeRows(
        rows: [good, bad],
        client: client,
        cellsPerBatch: 3,
      ).toList();

      expect(emitted.map((r) => r.label), ['good']);
    });

    test('reports a fatal provider error and closes while a row is pending',
        () async {
      const error =
          LocalizationApiException('test', 'Forbidden', statusCode: 403);
      final pending = Completer<Map<String, String>>();
      final started = Completer<void>();
      final client = FakeClient((languages) async {
        if (languages.first == 'fr') {
          await started.future;
          throw error;
        }
        started.complete();
        return pending.future;
      });
      final rows = [
        rowWith(['fr', 'it', 'uk']),
        rowWith(['de', 'ru']),
        rowWith(['es'])
      ];

      try {
        await expectLater(
          localizeRows(
              rows: rows, client: client, cellsPerBatch: 2, concurrentRows: 2),
          emitsInOrder([emitsError(same(error)), emitsDone]),
        ).timeout(const Duration(seconds: 5));
      } finally {
        pending.complete({'de': 'Hallo', 'ru': 'Привет'});
      }
      await Future<void>.delayed(Duration.zero);
      expect(client.calls, [
        ['fr', 'it'],
        ['de', 'ru']
      ]);
      expect(rows.every((row) => !row.hasLocalizedCells), isTrue);
    });

    test('continues to later rows after a rate-limited request fails',
        () async {
      final client = FakeClient((languages) {
        if (languages.single == 'fr') {
          throw const LocalizationApiException('test', 'Rate limit',
              statusCode: 429);
        }
        return translateAll(languages);
      });
      final good = rowWith(['de']);

      final result = await localizeRows(
        rows: [
          rowWith(['fr']),
          good
        ],
        client: client,
        concurrentRows: 1,
      ).toList();

      expect(result, [same(good)]);
    });

    test('is empty for no rows', () async {
      final client = FakeClient(translateAll);
      expect(
        await localizeRows(rows: const [], client: client).toList(),
        isEmpty,
      );
      expect(client.calls, isEmpty);
    });
  });
}
