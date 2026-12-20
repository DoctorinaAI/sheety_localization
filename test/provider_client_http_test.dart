import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'sheety.dart';

const _systemPrompt = 'Translate the source text.';
const _payload = '{"label":"greeting","localization":{"de":{"text":"Hallo"}}}';

final _translation = buildLocalizationPrompt(
  label: 'greeting',
  source: 'Hello',
  languages: const ['de'],
);

typedef _Request = ({
  String method,
  Uri uri,
  Map<String, String> headers,
  Map<String, Object?> body,
});

Future<({LocalizationResponse response, _Request request})> _exchange(
  LocalizationClient Function(Uri endpoint) createClient,
  Map<String, Object?> answer, {
  int statusCode = HttpStatus.ok,
}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final received = Completer<_Request>();
  server.listen((incoming) async {
    final body = jsonDecode(await utf8.decodeStream(incoming));
    final headers = <String, String>{};
    incoming.headers
        .forEach((name, values) => headers[name] = values.join(','));
    received.complete((
      method: incoming.method,
      uri: incoming.uri,
      headers: headers,
      body: body as Map<String, Object?>,
    ));
    incoming.response
      ..statusCode = statusCode
      ..write(jsonEncode(answer));
    await incoming.response.close();
  });
  try {
    final endpoint = Uri.http(
      '${server.address.host}:${server.port}',
      '/gateway/chat/completions',
      {'version': '1'},
    );
    final response = await createClient(endpoint)(
      prompt: _translation.prompt,
      schema: _translation.schema,
    );
    return (response: response, request: await received.future);
  } finally {
    await server.close(force: true);
  }
}

const _chatAnswer = {
  'choices': [
    {
      'finish_reason': 'stop',
      'message': {'content': _payload},
    },
  ],
};

const _claudeAnswer = {
  'stop_reason': 'end_turn',
  'content': [
    {'type': 'thinking', 'thinking': 'Thinking...'},
    {'type': 'text', 'text': _payload},
  ],
};

const _cachedSystemBlock = [
  {
    'type': 'text',
    'text': _systemPrompt,
    'cache_control': {'type': 'ephemeral'},
  },
];

void main() {
  test('Gemini posts a structured request and ignores thinking parts',
      () async {
    final (:response, :request) = await _exchange(
      (endpoint) => GeminiClient(
        apiKey: 'gemini-key',
        systemPrompt: _systemPrompt,
        endpoint: endpoint,
      ),
      {
        'candidates': [
          {
            'finishReason': 'STOP',
            'content': {
              'parts': [
                {'thought': true, 'text': 'Thinking...'},
                {'text': _payload},
              ],
            },
          },
        ],
      },
    );

    expect(response.localization['de'], {'text': 'Hallo'});
    expect(request.headers['x-goog-api-key'], 'gemini-key');
    expect(request.headers['authorization'], isNull);
    expect(request.body['systemInstruction'], {
      'parts': [
        {'text': _systemPrompt},
      ],
    });
    expect(request.body['contents'], [
      {
        'role': 'user',
        'parts': [
          {'text': _translation.prompt},
        ],
      },
    ]);
    expect(request.body, isNot(contains('cachedContent')));
    final config = request.body['generationConfig'] as Map<String, Object?>;
    expect(config['responseMimeType'], 'application/json');
    final schema = config['responseJsonSchema'] as Map<String, Object?>;
    expect(schema['additionalProperties'], isFalse);
    expect(jsonEncode(schema), contains('"required":["de"]'));
    expect(
      GeminiClient(apiKey: 'unused', model: 'models/gemini-custom').endpoint,
      Uri.parse('https://generativelanguage.googleapis.com'
          '/v1beta/models/gemini-custom:generateContent'),
    );
  });

  test('Claude sends a schema without unsupported string constraints',
      () async {
    final (:response, :request) = await _exchange(
      (endpoint) => ClaudeClient(
        apiKey: 'claude-key',
        systemPrompt: _systemPrompt,
        endpoint: endpoint,
      ),
      _claudeAnswer,
    );

    expect(response.localization['de'], {'text': 'Hallo'});
    expect(request.headers['x-api-key'], 'claude-key');
    expect(request.headers['anthropic-version'], '2023-06-01');
    expect(request.body['model'], ClaudeClient.defaultModel);
    expect(request.body['system'], _systemPrompt);
    expect(request.body['max_tokens'], isA<int>());
    final config = jsonEncode(request.body['output_config']);
    expect(config, contains('"type":"json_schema"'));
    expect(config, contains('"required":["de"]'));
    expect(config, isNot(contains('minLength')));
    expect(jsonEncode(_translation.schema), contains('minLength'));
  });

  test('Claude caches just the system prompt when enabled', () async {
    final (:response, :request) = await _exchange(
      (endpoint) => ClaudeClient(
        apiKey: 'claude-key',
        systemPrompt: _systemPrompt,
        cacheSystemPrompt: true,
        endpoint: endpoint,
      ),
      _claudeAnswer,
    );

    expect(response.label, 'greeting');
    expect(request.body['system'], _cachedSystemBlock);
    expect(request.body['messages'], [
      {'role': 'user', 'content': _translation.prompt},
    ]);
  });

  test('OpenRouter requests a route with JSON Schema support', () async {
    final (:response, :request) = await _exchange(
      (endpoint) => ChatCompletionsClient.openRouter(
        apiKey: 'router-key',
        model: 'google/gemini-3.8-flash',
        systemPrompt: _systemPrompt,
        endpoint: endpoint,
      ),
      _chatAnswer,
    );

    expect(response.localization['de'], {'text': 'Hallo'});
    expect(request.headers['authorization'], 'Bearer router-key');
    expect(request.body['model'], 'google/gemini-3.8-flash');
    expect(request.body['provider'], {'require_parameters': true});
    expect(request.body['max_tokens'], 9984);
    expect(request.body, isNot(contains('session_id')));
    expect(request.body['messages'], [
      {'role': 'system', 'content': _systemPrompt},
      {'role': 'user', 'content': _translation.prompt},
    ]);
    final format = request.body['response_format'] as Map<String, Object?>;
    expect(format['type'], 'json_schema');
    expect(format['json_schema'], containsPair('strict', true));
  });

  for (final model in [
    'anthropic/claude-sonnet-4.6',
    'google/gemini-3.8-flash',
    'google/gemini-4-neon',
    'openai/gpt-5-mini',
  ]) {
    test('OpenRouter enables supported caching for $model on opt-in', () async {
      final (:response, :request) = await _exchange(
        (endpoint) => ChatCompletionsClient.openRouter(
          apiKey: 'router-key',
          model: model,
          systemPrompt: _systemPrompt,
          cacheSystemPrompt: true,
          endpoint: endpoint,
        ),
        _chatAnswer,
      );

      expect(response.label, 'greeting');
      expect(request.body['session_id'], matches(r'^sheety-[0-9a-f]{32}$'));
      final systemContent = switch (model) {
        'anthropic/claude-sonnet-4.6' ||
        'google/gemini-3.8-flash' =>
          _cachedSystemBlock,
        _ => _systemPrompt,
      };
      expect(request.body['messages'], [
        {'role': 'system', 'content': systemContent},
        {'role': 'user', 'content': _translation.prompt},
      ]);
    });
  }

  test('custom Chat Completions uses the supplied URL without a key', () async {
    final (:response, :request) = await _exchange(
      (endpoint) => ChatCompletionsClient(
        model: 'local-model',
        endpoint: endpoint,
      ),
      _chatAnswer,
    );

    expect(response.label, 'greeting');
    expect(request.method, 'POST');
    expect(request.uri.toString(), '/gateway/chat/completions?version=1');
    expect(request.headers['authorization'], isNull);
    expect(request.body, isNot(contains('provider')));
    expect(request.body, isNot(contains('max_tokens')));
    expect(request.body['model'], 'local-model');
  });

  test('rejects truncated chat output despite a parseable payload', () async {
    await expectLater(
      _exchange(
        (endpoint) => ChatCompletionsClient(
          model: 'local-model',
          endpoint: endpoint,
        ),
        {
          'choices': [
            {
              'finish_reason': 'length',
              'message': {'content': _payload},
            },
          ],
        },
      ),
      throwsA(isA<LocalizationResponseException>()
          .having((e) => e.message, 'message', contains('length'))),
    );
  });

  test('Gemini identifies an invalid API key in an HTTP 400 response',
      () async {
    await expectLater(
      _exchange(
        (endpoint) => GeminiClient(apiKey: 'gemini-key', endpoint: endpoint),
        {
          'error': {
            'code': 400,
            'status': 'INVALID_ARGUMENT',
            'details': [
              {'reason': 'API_KEY_INVALID'}
            ],
          },
        },
        statusCode: HttpStatus.badRequest,
      ),
      throwsA(isA<LocalizationApiException>()
          .having((error) => error.isFatal, 'isFatal', isTrue)
          .having((error) => error.isRetryable, 'isRetryable', isFalse)),
    );
  });

  test('OpenRouter treats an HTTP 403 content refusal as request-specific',
      () async {
    await expectLater(
      _exchange(
        (endpoint) => ChatCompletionsClient.openRouter(
          apiKey: 'router-key',
          model: 'test-model',
          endpoint: endpoint,
        ),
        {
          'error': {
            'code': 403,
            'metadata': {'error_type': 'content_policy_violation'},
          },
        },
        statusCode: HttpStatus.forbidden,
      ),
      throwsA(isA<LocalizationApiException>()
          .having((error) => error.isFatal, 'isFatal', isFalse)
          .having((error) => error.isRetryable, 'isRetryable', isFalse)),
    );
  });
}
