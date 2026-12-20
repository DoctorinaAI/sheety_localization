import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;

import 'package:test/test.dart';

import 'sheety.dart';

/// Local stand-in for the OpenAI Responses API.
class FakeOpenAI {
  FakeOpenAI(this._server, this.handler) {
    unawaited(_serve());
  }

  static Future<FakeOpenAI> start(
    FutureOr<void> Function(io.HttpRequest request, int attempt) handler,
  ) async =>
      FakeOpenAI(
        await io.HttpServer.bind(io.InternetAddress.loopbackIPv4, 0),
        handler,
      );

  final io.HttpServer _server;
  final FutureOr<void> Function(io.HttpRequest request, int attempt) handler;

  int attempts = 0;
  final List<Map<String, Object?>> bodies = <Map<String, Object?>>[];

  Uri get endpoint =>
      Uri.parse('http://${_server.address.host}:${_server.port}/v1/responses');

  Future<void> _serve() async {
    await for (final request in _server) {
      // Each request is served concurrently: awaiting the handler here would
      // serialize the server, and a serialized server cannot observe a client
      // that ignores its own concurrency limit.
      unawaited(_handle(request));
    }
  }

  Future<void> _handle(io.HttpRequest request) async {
    final attempt = ++attempts;
    bodies.add(
      jsonDecode(await utf8.decodeStream(request)) as Map<String, Object?>,
    );
    await handler(request, attempt);
    await request.response.close();
  }

  Future<void> close() => _server.close(force: true);
}

String okBody(Map<String, String> texts) => jsonEncode({
      'status': 'completed',
      'output': [
        // A reasoning model puts its thinking in front of the answer — and it
        // may carry that thinking in a `content` list of its very own, which
        // must not be mistaken for the payload.
        {
          'type': 'reasoning',
          'summary': <Object?>[],
          'content': [
            {'type': 'reasoning_text', 'text': 'Thinking about the target...'}
          ],
        },
        {
          'type': 'message',
          'content': [
            {
              'type': 'output_text',
              'text': jsonEncode({
                'label': 'greeting',
                'localization': {
                  for (final MapEntry(:key, :value) in texts.entries)
                    key: {'text': value},
                },
              }),
            }
          ]
        }
      ],
    });

void main() {
  final errOut = $err;
  setUp(() => $err = (_) {});
  tearDown(() => $err = errOut);

  ({String prompt, Map<String, Object?> schema}) request(
          List<String> languages) =>
      buildLocalizationPrompt(
        label: 'greeting',
        source: 'Hello',
        languages: languages,
      );

  test('performs a request and parses the payload', () async {
    final server = await FakeOpenAI.start((request, _) async {
      request.response
        ..statusCode = 200
        ..headers.contentType = io.ContentType.json
        ..write(okBody({'uk': 'Привіт'}));
    });
    addTearDown(server.close);

    final client = OpenAIClient(apiKey: 'sk-test', endpoint: server.endpoint);
    final (:prompt, :schema) = request(['uk']);
    final response = await client(prompt: prompt, schema: schema);

    expect(response.localization['uk'], {'text': 'Привіт'});

    final body = server.bodies.single;
    expect(body['model'], 'gpt-5-mini');
    expect(body['max_output_tokens'], isA<int>());
    expect(body, isNot(contains('prompt_cache_key')));
    // The prompt that goes over the wire must name the language.
    expect(jsonEncode(body), contains('Ukrainian'));
  });

  test('routes different rows with the same system prompt to one cache',
      () async {
    final server = await FakeOpenAI.start((request, _) {
      request.response.write(okBody({'de': 'Hallo'}));
    });
    addTearDown(server.close);

    final first = request(['de']);
    final second = buildLocalizationPrompt(
      label: 'farewell',
      source: 'Goodbye',
      languages: const ['fr'],
    );
    OpenAIClient client(String systemPrompt) => OpenAIClient(
          apiKey: 'test-key',
          endpoint: server.endpoint,
          systemPrompt: systemPrompt,
        );
    await client('Shared project instructions')(
      prompt: first.prompt,
      schema: first.schema,
    );
    await client('Shared project instructions')(
      prompt: second.prompt,
      schema: second.schema,
    );
    await client('Revised project instructions')(
      prompt: first.prompt,
      schema: first.schema,
    );

    final [original, nextRow, revised] = server.bodies;
    final cacheKey = original['prompt_cache_key'];
    expect(cacheKey, matches(r'^sheety-[0-9a-f]{32}$'));
    expect(nextRow['prompt_cache_key'], cacheKey);
    expect(revised['prompt_cache_key'], isNot(cacheKey));
    expect(original['input'], isNot(nextRow['input']));
  });

  test('omits the sampling parameters a gpt-5 model rejects', () async {
    final server = await FakeOpenAI.start((request, _) async {
      request.response
        ..statusCode = 200
        ..write(okBody({'uk': 'Привіт'}));
    });
    addTearDown(server.close);

    final (:prompt, :schema) = request(['uk']);
    await OpenAIClient(
      apiKey: 'sk-test',
      endpoint: server.endpoint,
      model: 'gpt-5-mini',
    )(prompt: prompt, schema: schema);
    await OpenAIClient(
      apiKey: 'sk-test',
      endpoint: server.endpoint,
      model: 'gpt-4o-mini',
    )(prompt: prompt, schema: schema);

    // gpt-5 answers `400 Unsupported parameter` to `temperature`.
    final reasoning = server.bodies.first;
    expect(reasoning, isNot(contains('temperature')));
    expect(reasoning, isNot(contains('top_p')));
    expect(reasoning['reasoning'], {'effort': 'low'});

    // Classic models keep the deterministic sampling.
    final classic = server.bodies.last;
    expect(classic['temperature'], 0);
    expect(classic['top_p'], 1);
    expect(classic, isNot(contains('reasoning')));
  });

  test('a retry counts toward the request rate', () async {
    final clock = Stopwatch()..start();
    final arrival = <int>[];
    final server = await FakeOpenAI.start((request, attempt) async {
      arrival.add(clock.elapsedMilliseconds);
      if (attempt == 1) {
        request.response.statusCode = 500;
        return;
      }
      request.response
        ..statusCode = 200
        ..write(okBody({'uk': 'Привіт'}));
    });
    addTearDown(server.close);

    final client = OpenAIClient(
      apiKey: 'sk-test',
      endpoint: server.endpoint,
      requestsPerMinute: 60,
    );
    final (:prompt, :schema) = request(['uk']);
    final response = await client(prompt: prompt, schema: schema);

    expect(response.label, 'greeting');
    expect(server.attempts, 2);
    expect(arrival.last - arrival.first, greaterThanOrEqualTo(900));
  });

  test('honors Retry-After on HTTP 503', () async {
    final clock = Stopwatch()..start();
    final arrival = <int>[];
    final server = await FakeOpenAI.start((request, attempt) {
      arrival.add(clock.elapsedMilliseconds);
      if (attempt == 1) {
        request.response
          ..statusCode = io.HttpStatus.serviceUnavailable
          ..headers.set('retry-after', '1');
        return;
      }
      request.response.write(okBody({'uk': 'Привіт'}));
    });
    addTearDown(server.close);
    final client = OpenAIClient(apiKey: 'sk-test', endpoint: server.endpoint);
    final (:prompt, :schema) = request(['uk']);

    final response = await client(prompt: prompt, schema: schema);

    expect(response.localization['uk'], {'text': 'Привіт'});
    expect(arrival, hasLength(2));
    expect(arrival.last - arrival.first, greaterThanOrEqualTo(900));
  });

  test('paces concurrent requests with the configured rate', () async {
    final clock = Stopwatch()..start();
    final arrival = <int>[];
    final server = await FakeOpenAI.start((request, _) {
      arrival.add(clock.elapsedMilliseconds);
      request.response.write(okBody({'uk': 'Привіт'}));
    });
    addTearDown(server.close);

    final client = OpenAIClient(
      apiKey: 'sk-test',
      endpoint: server.endpoint,
      requestsPerMinute: 600,
    );
    final (:prompt, :schema) = request(['uk']);
    await Future.wait([
      for (var i = 0; i < 3; i++) client(prompt: prompt, schema: schema),
    ]);

    expect(arrival, hasLength(3));
    expect(arrival.last - arrival.first, greaterThanOrEqualTo(170));
  });

  test('a 429 reset in the body pauses retries and new requests', () async {
    final clock = Stopwatch()..start();
    final arrival = <int>[];
    final retryLogged = Completer<void>();
    $err = (_) {
      if (!retryLogged.isCompleted) retryLogged.complete();
    };
    final server = await FakeOpenAI.start((request, attempt) {
      arrival.add(clock.elapsedMilliseconds);
      if (attempt == 1) {
        final reset = DateTime.now().millisecondsSinceEpoch + 1100;
        request.response
          ..statusCode = 429
          ..headers.set('retry-after', 'invalid date')
          ..write(jsonEncode({
            'error': {
              'metadata': {
                'headers': {'X-RateLimit-Reset': '$reset'},
              },
            },
          }));
        return;
      }
      request.response.write(okBody({'uk': 'Привіт'}));
    });
    addTearDown(server.close);

    final client = OpenAIClient(apiKey: 'sk-test', endpoint: server.endpoint);
    final (:prompt, :schema) = request(['uk']);
    final first = client(prompt: prompt, schema: schema);
    await retryLogged.future.timeout(const Duration(seconds: 5));
    final second = client(prompt: prompt, schema: schema);
    await Future.wait([first, second]);

    expect(arrival, hasLength(3));
    expect(arrival[1] - arrival.first, greaterThanOrEqualTo(1000));
    expect(arrival[2] - arrival.first, greaterThanOrEqualTo(1000));
  });

  test('does not retry a 401', () async {
    final server = await FakeOpenAI.start((request, _) async {
      request.response
        ..statusCode = 401
        ..write('{"error": "bad key"}');
    });
    addTearDown(server.close);

    final client = OpenAIClient(apiKey: 'sk-test', endpoint: server.endpoint);
    final (:prompt, :schema) = request(['uk']);

    await expectLater(
      client(prompt: prompt, schema: schema),
      throwsA(isA<OpenAIApiException>()
          .having((e) => e.statusCode, 'statusCode', 401)),
    );
    expect(server.attempts, 1);
  });

  for (final status in [301, 308]) {
    test('reports a permanent redirect ($status) as an endpoint error',
        () async {
      final server = await FakeOpenAI.start((request, _) {
        request.response
          ..statusCode = status
          ..headers.set('location', '/new-endpoint');
      });
      addTearDown(server.close);
      final client = OpenAIClient(apiKey: 'sk-test', endpoint: server.endpoint);
      final (:prompt, :schema) = request(['uk']);

      await expectLater(
        client(prompt: prompt, schema: schema),
        throwsA(isA<OpenAIApiException>()
            .having((e) => e.statusCode, 'statusCode', status)
            .having((e) => e.isFatal, 'isFatal', isTrue)
            .having((e) => e.message, 'message', contains('configured URL'))),
      );
      expect(server.attempts, 1);
    });
  }

  for (final (parameter, isFatal) in [
    ('reasoning.effort', true),
    ('input', false)
  ]) {
    test('classifies an HTTP 400 unsupported value for $parameter', () async {
      final server = await FakeOpenAI.start((request, _) {
        request.response
          ..statusCode = io.HttpStatus.badRequest
          ..write(jsonEncode({
            'error': {
              'type': 'invalid_request_error',
              'code': 'unsupported_value',
              'param': parameter,
            },
          }));
      });
      addTearDown(server.close);
      final client = OpenAIClient(apiKey: 'sk-test', endpoint: server.endpoint);
      final (:prompt, :schema) = request(['uk']);

      await expectLater(
        client(prompt: prompt, schema: schema),
        throwsA(isA<OpenAIApiException>()
            .having((e) => e.isFatal, 'isFatal', isFatal)
            .having((e) => e.isRetryable, 'isRetryable', isFalse)),
      );
      expect(server.attempts, 1);
    });
  }

  test('exhausted billing aborts the run despite HTTP 429', () async {
    final server = await FakeOpenAI.start((request, attempt) {
      if (attempt > 1) {
        request.response.write(okBody({'de': 'Hallo'}));
        return;
      }
      request.response
        ..statusCode = 429
        ..headers.set('retry-after', '60')
        ..write(jsonEncode({
          'error': {
            'code': 'insufficient_quota',
            'type': 'insufficient_quota',
            'message': 'Check billing for key sk-test',
          },
        }));
    });
    addTearDown(server.close);
    final client = OpenAIClient(
      apiKey: 'sk-test',
      endpoint: server.endpoint,
      workers: 2,
      requestsPerMinute: 60,
    );
    final rows = extractEmptyCells(title: 'app', values: [
      ['label', 'description', 'meta', 'en', 'de'],
      ['greeting', '', '', 'Hello'],
      ['farewell', '', '', 'Goodbye'],
      ['thanks', '', '', 'Thank you'],
    ]);
    expect(rows, hasLength(3));

    await expectLater(
      localizeRows(rows: rows, client: client),
      emitsInOrder([
        emitsError(isA<OpenAIApiException>()
            .having((e) => e.statusCode, 'statusCode', 429)
            .having((e) => e.isFatal, 'isFatal', isTrue)
            .having((e) => e.message, 'message', contains('[redacted]'))
            .having((e) => e.message, 'message', isNot(contains('sk-test')))),
        emitsDone,
      ]),
    ).timeout(const Duration(seconds: 5));
    final (:prompt, :schema) = request(['de']);
    final response = await client(prompt: prompt, schema: schema)
        .timeout(const Duration(seconds: 5));
    expect(response.localization['de'], {'text': 'Hallo'});
    expect(server.attempts, 2);
  });

  test('retries a rate limit delivered inside an HTTP 200 response', () async {
    final server = await FakeOpenAI.start((request, attempt) {
      request.response.write(attempt == 1
          ? jsonEncode({
              'error': {'code': 429, 'message': 'Rate limit'}
            })
          : okBody({'uk': 'Привіт'}));
    });
    addTearDown(server.close);
    final client = OpenAIClient(apiKey: 'sk-test', endpoint: server.endpoint);
    final (:prompt, :schema) = request(['uk']);

    final response = await client(prompt: prompt, schema: schema);

    expect(response.localization['uk'], {'text': 'Привіт'});
    expect(server.attempts, 2);
  });

  test('a fatal response disconnects another in-flight provider request',
      () async {
    final server = await io.HttpServer.bind(io.InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final connected = Completer<void>();
    final disconnected = Completer<void>();
    var requests = 0;
    server.listen((request) async {
      await request.drain<void>();
      if (++requests == 1) {
        final socket = await request.response.detachSocket(writeHeaders: false);
        addTearDown(socket.destroy);
        socket.listen((_) {}, onDone: () => disconnected.complete());
        connected.complete();
        return;
      }
      await connected.future;
      request.response.statusCode = io.HttpStatus.forbidden;
      await request.response.close();
    });
    final client = OpenAIClient(
      apiKey: 'sk-test',
      endpoint: Uri.http('${server.address.host}:${server.port}', '/responses'),
      workers: 2,
    );
    final rows = extractEmptyCells(title: 'app', values: [
      ['label', 'description', 'meta', 'en', 'de'],
      ['greeting', '', '', 'Hello'],
      ['farewell', '', '', 'Goodbye'],
    ]);

    await expectLater(
      localizeRows(rows: rows, client: client),
      emitsInOrder([emitsError(isA<OpenAIApiException>()), emitsDone]),
    ).timeout(const Duration(seconds: 5));
    await disconnected.future.timeout(const Duration(seconds: 5));
    expect(requests, 2);
  });

  test('does not retry unparseable output — the caller splits instead',
      () async {
    final server = await FakeOpenAI.start((request, _) async {
      request.response
        ..statusCode = 200
        ..write(
          jsonEncode({
            'status': 'completed',
            'output': [
              {
                'type': 'message',
                'content': [
                  {'type': 'output_text', 'text': '{"label": "greet'}
                ]
              }
            ],
          }),
        );
    });
    addTearDown(server.close);

    final client = OpenAIClient(apiKey: 'sk-test', endpoint: server.endpoint);
    final (:prompt, :schema) = request(['uk']);

    await expectLater(
      client(prompt: prompt, schema: schema),
      throwsA(isA<LocalizationResponseException>()),
    );
    expect(server.attempts, 1, reason: 'a bad payload must not be re-sent');
  });

  test('times out a request the model never finishes', () async {
    final stuck = Completer<void>();
    final server = await FakeOpenAI.start((request, _) => stuck.future);
    addTearDown(() {
      stuck.complete();
      return server.close();
    });

    final client = OpenAIClient(
      apiKey: 'sk-test',
      endpoint: server.endpoint,
      retries: 1,
      timeout: const Duration(milliseconds: 200),
    );
    final (:prompt, :schema) = request(['uk']);

    await expectLater(
      client(prompt: prompt, schema: schema),
      throwsA(isA<OpenAIApiException>()
          .having((e) => e.message, 'message', contains('timed out'))),
    );
  });

  test('runs exactly `workers` requests at once, no more and no fewer',
      () async {
    var inFlight = 0, peak = 0;
    final server = await FakeOpenAI.start((request, _) async {
      inFlight++;
      peak = peak > inFlight ? peak : inFlight;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      inFlight--;
      request.response
        ..statusCode = 200
        ..write(okBody({'uk': 'Привіт'}));
    });
    addTearDown(server.close);

    final client = OpenAIClient(
      apiKey: 'sk-test',
      endpoint: server.endpoint,
      workers: 2,
    );
    final (:prompt, :schema) = request(['uk']);
    await Future.wait<void>([
      for (var i = 0; i < 6; i++)
        client(prompt: prompt, schema: schema).then((_) {}),
    ]);

    expect(server.attempts, 6);
    // Upper bound: the semaphore holds the line at `workers`.
    expect(peak, lessThanOrEqualTo(2));
    // Lower bound: requests really do overlap. Without it, a client that ran
    // everything sequentially — or one whose semaphore leaked slots until it
    // deadlocked at one worker — would still satisfy the bound above.
    expect(peak, 2);
  });

  test('releases its slot after a failed request', () async {
    // A leaked slot starves the pool: `workers` failures and the run hangs
    // forever with no output. Fail the first `workers` requests, then succeed —
    // the later calls can only get through if the slots came back.
    final server = await FakeOpenAI.start((request, attempt) async {
      if (attempt <= 2) {
        request.response.statusCode =
            401; // non-retryable, throws out of call()
        return;
      }
      request.response
        ..statusCode = 200
        ..write(okBody({'uk': 'Привіт'}));
    });
    addTearDown(server.close);

    final client = OpenAIClient(
      apiKey: 'sk-test',
      endpoint: server.endpoint,
      workers: 2,
    );
    final (:prompt, :schema) = request(['uk']);

    for (var i = 0; i < 2; i++)
      await expectLater(
        client(prompt: prompt, schema: schema),
        throwsA(isA<OpenAIApiException>()),
      );

    final response = await client(prompt: prompt, schema: schema)
        .timeout(const Duration(seconds: 5));
    expect(response.label, 'greeting');
  });

  test('sends the system prompt as `instructions`', () async {
    final server = await FakeOpenAI.start((request, _) async {
      request.response
        ..statusCode = 200
        ..write(okBody({'uk': 'Привіт'}));
    });
    addTearDown(server.close);

    final (:prompt, :schema) = request(['uk']);
    await OpenAIClient(
      apiKey: 'sk-test',
      endpoint: server.endpoint,
      systemPrompt: 'You are a medical localization engine.',
    )(prompt: prompt, schema: schema);

    expect(
      server.bodies.single['instructions'],
      'You are a medical localization engine.',
    );
  });

  test('does not retry an error delivered inside a 200 body', () async {
    final server = await FakeOpenAI.start((request, _) async {
      request.response
        ..statusCode = 200
        ..write(jsonEncode({
          'error': {'message': 'content filter', 'type': 'invalid_request'}
        }));
    });
    addTearDown(server.close);

    final client = OpenAIClient(apiKey: 'sk-test', endpoint: server.endpoint);
    final (:prompt, :schema) = request(['uk']);

    await expectLater(
      client(prompt: prompt, schema: schema),
      throwsA(isA<OpenAIApiException>()),
    );
    // The API already judged this exact prompt; re-sending it only repeats it.
    expect(server.attempts, 1);
  });
}
