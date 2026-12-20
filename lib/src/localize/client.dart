/// HTTP clients for the localization pipeline.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;

import 'package:crypto/crypto.dart';

import 'localization_run.dart';
import 'request_limiter.dart';
import 'utils.dart';

/// Structured payload returned by the model for a single localization request.
typedef LocalizationResponse = ({
  String label,
  Map<String, Object?> localization,
});

/// Anything able to turn a prompt + JSON schema into a localization payload.
///
/// Exists so the pipeline can be exercised in tests without network access.
abstract interface class LocalizationClient {
  /// Perform a single localization request.
  Future<LocalizationResponse> call({
    required String prompt,
    required Map<String, Object?> schema,
  });
}

/// Error raised when the model answers with something we cannot use: truncated
/// output, invalid JSON, a payload that does not match the schema.
///
/// Such an error is *not* retried with the same prompt — the caller splits the
/// batch into single languages instead, which both shortens the output and
/// isolates the language the model is choking on.
class LocalizationResponseException implements Exception {
  /// Creates an exception describing an unusable model response.
  const LocalizationResponseException(this.message);

  /// Human-readable reason.
  final String message;

  @override
  String toString() => 'LocalizationResponseException: $message';
}

/// Error raised when a model provider's API fails.
class LocalizationApiException implements Exception {
  /// Model provider that reported the error.
  final String provider;

  /// Creates an API-level failure with an optional HTTP [statusCode].
  ///
  /// [retryable] and [fatal] override the decisions derived from [statusCode]
  /// when the provider supplies a more specific error in the response body.
  const LocalizationApiException(
    this.provider,
    this.message, {
    this.statusCode,
    bool? retryable,
    bool? fatal,
  })  : _retryable = retryable,
        _fatal = fatal;

  /// Human-readable reason.
  final String message;

  /// HTTP status code, including an equivalent code in a successful response.
  final int? statusCode;

  final bool? _retryable;
  final bool? _fatal;

  /// Whether this failure applies to the whole run with the current provider
  /// configuration. Some failures affect only the text in one request.
  bool get isFatal =>
      _fatal ??
      (_retryable != true &&
          switch (statusCode) {
            301 || 308 || 401 || 402 || 403 || 404 || 405 || 410 || 415 => true,
            _ => false,
          });

  /// Whether retrying the very same request can plausibly succeed.
  bool get isRetryable {
    if (isFatal) return false;
    final override = _retryable;
    if (override != null) return override;
    final code = statusCode;
    if (code == null) return true; // network / timeout
    if (code == 408 || code == 409 || code == 429) return true;
    return code >= 500;
  }

  @override
  String toString() => 'LocalizationApiException for $provider'
      '${statusCode == null ? '' : ' ($statusCode)'}: $message';
}

/// Error raised when the OpenAI API itself fails.
class OpenAIApiException extends LocalizationApiException {
  /// Creates an OpenAI API failure with an optional HTTP status.
  const OpenAIApiException(
    String message, {
    super.statusCode,
    super.retryable,
    super.fatal,
  }) : super('OpenAI', message);

  @override
  String toString() => 'OpenAIApiException'
      '${statusCode == null ? '' : ' ($statusCode)'}: $message';
}

abstract class _HttpLocalizationClient implements LocalizationClient {
  _HttpLocalizationClient({
    required this.apiKey,
    required this.model,
    required this.endpoint,
    this.workers = 6,
    this.retries = 3,
    int requestsPerMinute = 0,
    this.systemPrompt,
    this.timeout = const Duration(seconds: 120),
  }) : _limiter = RequestLimiter(
          workers: workers,
          requestsPerMinute: requestsPerMinute,
        );

  /// API key for the provider. An empty key can be used for a local server.
  final String apiKey;

  /// Model identifier.
  final String model;

  /// Maximum number of concurrent requests.
  final int workers;

  /// Attempts per request for transient failures.
  final int retries;

  /// Optional instructions sent as a system prompt.
  final String? systemPrompt;

  String? get _cacheableSystemPrompt => switch (systemPrompt) {
        final String text when text.trim().isNotEmpty => text,
        _ => null,
      };

  // A cache routing hint identifies only the shared prompt. Neither row data
  // nor credentials belong in it, and the provider scopes its own cache.
  late final String? _systemPromptCacheKey = switch (_cacheableSystemPrompt) {
    final String text =>
      'sheety-${sha256.convert(utf8.encode(text)).toString().substring(0, 32)}',
    _ => null,
  };

  /// Hard wall-clock limit for one request attempt.
  final Duration timeout;

  /// Full API endpoint.
  final Uri endpoint;

  String get _provider;

  Map<String, String> get _headers => {
        if (apiKey.isNotEmpty) 'Authorization': 'Bearer $apiKey',
      };

  Map<String, Object?> _requestBody(String prompt, Map<String, Object?> schema);

  LocalizationResponse _parseResponse(Object? json);

  LocalizationApiException _apiError(
    String message, {
    int? statusCode,
    bool? retryable,
    bool? fatal,
  }) =>
      LocalizationApiException(
        _provider,
        message,
        statusCode: statusCode,
        retryable: retryable,
        fatal: fatal,
      );

  final RequestLimiter _limiter;

  String _redactKey(String message) =>
      apiKey.isEmpty ? message : message.replaceAll(apiKey, '[redacted]');

  void _pauseBeforeRetry(
    io.HttpHeaders headers,
    Object? error, {
    required bool rateLimited,
  }) {
    _limiter.pause(_retryDelay(headers, error, rateLimited: rateLimited));
  }

  Future<LocalizationResponse> _post(
    io.HttpClient client,
    Map<String, Object?> body,
  ) async {
    final request = await client.postUrl(endpoint)
      ..followRedirects = false
      ..headers.contentType = io.ContentType.json;
    _headers.forEach(request.headers.set);
    request.add(utf8.encode(jsonEncode(body)));
    final response = await request.close();
    if (response.statusCode
        case io.HttpStatus.movedPermanently ||
            io.HttpStatus.permanentRedirect) {
      throw _apiError(
        'Provider endpoint has moved. Check the configured URL.',
        statusCode: response.statusCode,
      );
    }
    final ok = response.statusCode == io.HttpStatus.ok;
    final decoder = ok ? utf8.decoder : const Utf8Decoder(allowMalformed: true);
    final responseBody = await decoder.bind(response).join();
    final json = ok
        ? _decodeJson(responseBody, _provider)
        : _tryDecodeJson(responseBody);
    final error = _responseError(json);
    if (!ok || error != null) {
      final failure = _ProviderFailure(error, ok ? null : response.statusCode);
      final exception = _apiError(
        _redactKey(ok ? error.toString() : responseBody),
        statusCode: failure.statusCode,
        retryable: failure.retryable,
        fatal: failure.kind?.fatal,
      );
      if (exception.isRetryable) {
        _pauseBeforeRetry(
          response.headers,
          error,
          rateLimited: failure.isRateLimited,
        );
      }
      throw exception;
    }
    return _parseResponse(json);
  }

  Future<LocalizationResponse> _attempt(
    Map<String, Object?> body,
    LocalizationRun? run,
  ) async {
    final client = io.HttpClient()..connectionTimeout = timeout;
    final unregister = run?.whenStopped(() => client.close(force: true));
    try {
      return await _post(client, body).timeout(
        timeout,
        onTimeout: () =>
            throw _apiError('Request timed out after ${timeout.inSeconds}s'),
      );
    } finally {
      unregister?.call();
      client.close(force: true);
    }
  }

  @override
  Future<LocalizationResponse> call({
    required String prompt,
    required Map<String, Object?> schema,
  }) async {
    final run = LocalizationRun.current;
    run?.throwIfStopped();
    await _limiter.acquire();
    try {
      run?.throwIfStopped();
      final body = _requestBody(prompt, schema);
      for (var attempt = 1;; attempt++) {
        try {
          await _limiter.waitForRequestSlot(run);
          run?.throwIfStopped();
          return await _attempt(body, run);
        } on LocalizationResponseException {
          // The caller splits an unusable response into shorter requests.
          rethrow;
        } on Object catch (e, stackTrace) {
          if (e case LocalizationApiException(isFatal: true)) {
            // Stop the other workers before releasing this request's slot.
            run?.fail(e, stackTrace);
            rethrow;
          }
          run?.throwIfStopped();
          final retryable = e is! LocalizationApiException || e.isRetryable;
          if (!retryable || attempt >= retries) rethrow;
          $err('$_provider API call failed (attempt $attempt/$retries): $e');
          final delay = Duration(milliseconds: 500 * (1 << (attempt - 1)));
          await (run?.delay(delay) ?? Future<void>.delayed(delay));
        }
      }
    } finally {
      _limiter.release();
    }
  }
}

/// OpenAI Responses API client.
class OpenAIClient extends _HttpLocalizationClient {
  /// Creates a client bound to an OpenAI API key.
  ///
  /// Set [requestsPerMinute] to pace all requests, including retries.
  OpenAIClient({
    required super.apiKey,
    super.model = defaultModel,
    super.workers,
    super.retries,
    super.requestsPerMinute,
    super.systemPrompt,
    super.timeout,
    Uri? endpoint,
  }) : super(
          endpoint: endpoint ?? Uri.https('api.openai.com', '/v1/responses'),
        );

  /// OpenAI model used by default.
  static const defaultModel = 'gpt-5-mini';

  @override
  String get _provider => 'OpenAI';

  @override
  OpenAIApiException _apiError(
    String message, {
    int? statusCode,
    bool? retryable,
    bool? fatal,
  }) =>
      OpenAIApiException(
        message,
        statusCode: statusCode,
        retryable: retryable,
        fatal: fatal,
      );

  /// Whether [model] is a reasoning model (the `gpt-5` and `o*` families).
  ///
  /// Those models reject the sampling parameters, and their reasoning tokens
  /// are charged against the same `max_output_tokens` budget as the answer.
  ///
  /// The chat variants (`gpt-5-chat-latest`) are the mirror image: they are
  /// *not* reasoning models, they accept `temperature` and reject
  /// `reasoning.effort`, so they must not be swept up by the `gpt-5` prefix.
  /// The first o-series models predate the `reasoning` parameter entirely.
  static bool isReasoningModel(String model) {
    final name = model.toLowerCase();
    if (name.contains('chat')) return false;
    if (name.startsWith('o1-mini') || name.startsWith('o1-preview'))
      return false;
    return name.startsWith('gpt-5') ||
        name.startsWith('o1') ||
        name.startsWith('o3') ||
        name.startsWith('o4');
  }

  /// Number of languages the [schema] asks for.
  static int languagesOf(Map<String, Object?> schema) {
    if (schema
        case {
          'properties': {'localization': {'required': List<Object?> required}},
        }) return required.length.clamp(1, 32);
    return 1;
  }

  /// Token budget for the request: the payload grows with the number of
  /// requested languages, and a truncated answer is unparseable JSON.
  ///
  /// On a reasoning model the budget also has to cover the reasoning tokens,
  /// which are invisible but billed against the very same ceiling — without
  /// the extra headroom the answer itself gets cut off mid-JSON.
  ///
  /// The reserve is deliberately generous: `max_output_tokens` is a ceiling,
  /// not a charge, so an unused reserve costs nothing, while an exhausted one
  /// truncates the answer into unparseable JSON. It dwarfs the per-language
  /// term on purpose — the reasoning burn is driven by the prompt, so the
  /// single-language fallback must not end up with a *smaller* budget than the
  /// batch that just failed.
  static const int _reasoningReserve = 16384;

  /// Ceiling for `max_output_tokens` of a request carrying [schema].
  static int maxOutputTokensFor(
    Map<String, Object?> schema, {
    String model = 'gpt-5-mini',
  }) =>
      _outputTokenBudget(
        schema,
        reserve: isReasoningModel(model) ? _reasoningReserve : 0,
      );

  @override
  Map<String, Object?> _requestBody(
    String prompt,
    Map<String, Object?> schema,
  ) =>
      {
        'model': model, // e.g. "gpt-5-mini"
        // System prompt goes into `instructions` for Responses API
        if (systemPrompt != null) 'instructions': systemPrompt,
        if (_systemPromptCacheKey case final String key)
          'prompt_cache_key': key,

        // User prompt goes into `input` with explicit content typing
        'input': [
          {
            'role': 'user',
            'content': [
              {'type': 'input_text', 'text': prompt},
            ],
          },
        ],

        // Specify structured output at the TOP-LEVEL under "text.format"
        'text': {
          'format': {
            'name': 'i18n_payload',
            'strict': true,
            'type': 'json_schema',
            'schema': schema,
          },
        },

        // Deterministic outputs for pipeline stability.
        // Reasoning models (gpt-5, o*) reject the sampling parameters outright
        // with `400 Unsupported parameter`, so they get an effort hint instead.
        if (isReasoningModel(model))
          'reasoning': {'effort': 'low'}
        else ...{
          'temperature': 0,
          'top_p': 1,
        },

        // Token budget scaled by the number of requested languages
        'max_output_tokens': maxOutputTokensFor(schema, model: model),
      };

  /// Parses the raw body of an OpenAI Responses API answer.
  static LocalizationResponse parseResponseBody(String responseBody) {
    final json = _decodeJson(responseBody, 'OpenAI');
    if (_responseError(json) case final Object error) {
      final failure = _ProviderFailure(error, null);
      throw OpenAIApiException(
        error.toString(),
        statusCode: failure.statusCode,
        retryable: failure.retryable,
        fatal: failure.kind?.fatal,
      );
    }
    return _parseOpenAIResponse(json);
  }

  @override
  LocalizationResponse _parseResponse(Object? json) =>
      _parseOpenAIResponse(json);

  static LocalizationResponse _parseOpenAIResponse(Object? json) {
    // The model hit the token ceiling / was cut off: the payload is truncated
    // garbage, retrying the same prompt would truncate again.
    if (json case {'status': 'incomplete'}) {
      final reason = switch (json) {
        {'incomplete_details': {'reason': String reason}} => reason,
        _ => 'unknown',
      };
      throw LocalizationResponseException(
        'Incomplete response from OpenAI (reason: $reason)',
      );
    }

    if (json case {'output': List<Object?> output} when output.isNotEmpty) {
      for (final item in output.whereType<Map<String, Object?>>()) {
        // Reasoning items also carry `content` — with the model's thinking in
        // it, not the answer. Only a message item holds the payload, and only
        // its `output_text` part. Everything else is skipped, not parsed.
        if (item['type'] != 'message') continue;
        if (item case {'content': List<Object?> content}) {
          for (final part in content.whereType<Map<String, Object?>>()) {
            // The model declined to answer: report it as such, so the operator
            // is not sent chasing a phantom transport problem.
            if (part case {'type': 'refusal', 'refusal': String refusal})
              throw LocalizationResponseException(
                'Model refused to answer: $refusal',
              );
            if (part case {'type': 'output_text', 'text': String text}) {
              return _decodePayload(text, 'OpenAI');
            }
          }
        }
      }
    }
    throw const LocalizationResponseException(
      'Invalid response format from OpenAI API',
    );
  }
}

/// OpenAI-compatible Chat Completions client.
class ChatCompletionsClient extends _HttpLocalizationClient {
  /// Creates a client for a custom endpoint. A local server may omit [apiKey].
  ///
  /// Set [requestsPerMinute] to pace all requests, including retries.
  ChatCompletionsClient({
    super.apiKey = '',
    required super.model,
    required super.endpoint,
    super.workers,
    super.retries,
    super.requestsPerMinute,
    super.systemPrompt,
    super.timeout,
  })  : _openRouter = false,
        _cacheSystemPrompt = false;

  /// Creates a client using OpenRouter's Chat Completions API.
  ///
  /// Set [requestsPerMinute] to pace all requests, including retries.
  /// Set [cacheSystemPrompt] to request sticky routing for the shared system
  /// prompt and explicit ephemeral caching on supported models.
  ChatCompletionsClient.openRouter({
    required super.apiKey,
    required super.model,
    super.workers,
    super.retries,
    super.requestsPerMinute,
    super.systemPrompt,
    super.timeout,
    bool cacheSystemPrompt = false,
    Uri? endpoint,
  })  : _openRouter = true,
        _cacheSystemPrompt = cacheSystemPrompt,
        super(
          endpoint: endpoint ??
              Uri.https('openrouter.ai', '/api/v1/chat/completions'),
        );

  final bool _openRouter;
  final bool _cacheSystemPrompt;

  bool get _supportsCacheBreakpoint {
    final id = model.startsWith('~') ? model.substring(1) : model;
    return id.startsWith('anthropic/claude-') ||
        id.startsWith('google/gemini-2.5-') ||
        id.startsWith('google/gemini-3-') ||
        id.startsWith('google/gemini-3.');
  }

  @override
  String get _provider => _openRouter ? 'OpenRouter' : 'Chat Completions';

  @override
  Map<String, Object?> _requestBody(
    String prompt,
    Map<String, Object?> schema,
  ) =>
      {
        'model': model,
        if (_cacheSystemPrompt && _systemPromptCacheKey != null)
          'session_id': _systemPromptCacheKey,
        'messages': [
          if (systemPrompt != null)
            {
              'role': 'system',
              'content': _cacheSystemPrompt && _supportsCacheBreakpoint
                  ? _cachedSystemContent(_cacheableSystemPrompt) ?? systemPrompt
                  : systemPrompt,
            },
          {'role': 'user', 'content': prompt},
        ],
        'response_format': {
          'type': 'json_schema',
          'json_schema': {
            'name': 'i18n_payload',
            'strict': true,
            'schema': _withoutMinLength(schema),
          },
        },
        if (_openRouter) ...{
          'provider': {'require_parameters': true},
          // Without a ceiling OpenRouter can reserve the model's full output
          // allowance against the key's budget for even a one-language request.
          'max_tokens': _outputTokenBudget(schema, reserve: 8192),
        },
      };

  @override
  LocalizationResponse _parseResponse(Object? json) {
    if (json case {'choices': [final Map<String, Object?> choice, ...]}) {
      if (choice case {'message': {'refusal': String refusal}}
          when refusal.isNotEmpty) {
        throw LocalizationResponseException(
          'Model refused to answer: $refusal',
        );
      }
      _checkFinishReason(choice['finish_reason'], const {'stop'}, _provider);
      if (choice case {'message': {'content': String text}}) {
        return _decodePayload(text, _provider);
      }
    }
    throw LocalizationResponseException(
      'Invalid response format from $_provider',
    );
  }
}

/// Google Gemini API client.
class GeminiClient extends _HttpLocalizationClient {
  /// Creates a client for the Gemini Developer API.
  ///
  /// Set [requestsPerMinute] to pace all requests, including retries.
  GeminiClient({
    required super.apiKey,
    super.model = defaultModel,
    super.workers,
    super.retries,
    super.requestsPerMinute,
    super.systemPrompt,
    super.timeout,
    Uri? endpoint,
  }) : super(
          endpoint: endpoint ??
              Uri(
                scheme: 'https',
                host: 'generativelanguage.googleapis.com',
                pathSegments: [
                  'v1beta',
                  'models',
                  '${model.replaceFirst(RegExp(r'^models/'), '')}'
                      ':generateContent',
                ],
              ),
        );

  /// Gemini model used by default.
  static const defaultModel = 'gemini-3.8-flash';

  @override
  String get _provider => 'Gemini';

  @override
  Map<String, String> get _headers => {'x-goog-api-key': apiKey};

  @override
  Map<String, Object?> _requestBody(
    String prompt,
    Map<String, Object?> schema,
  ) =>
      {
        if (systemPrompt != null)
          // The stable prefix is eligible for Gemini's implicit context cache.
          'systemInstruction': {
            'parts': [
              {'text': systemPrompt},
            ],
          },
        'contents': [
          {
            'role': 'user',
            'parts': [
              {'text': prompt},
            ],
          },
        ],
        'generationConfig': {
          'responseMimeType': 'application/json',
          'responseJsonSchema': _withoutMinLength(schema),
          // Gemini's limit includes thinking tokens on reasoning models.
          'maxOutputTokens': _outputTokenBudget(schema, reserve: 8192),
        },
      };

  @override
  LocalizationResponse _parseResponse(Object? json) {
    if (json case {'promptFeedback': {'blockReason': String reason}}) {
      throw LocalizationResponseException(
        'Gemini blocked the prompt ($reason)',
      );
    }
    if (json case {'candidates': [final Map<String, Object?> candidate, ...]}) {
      _checkFinishReason(candidate['finishReason'], const {'STOP'}, _provider);
      if (candidate case {'content': {'parts': List<Object?> parts}}) {
        final text = StringBuffer();
        for (final part in parts) {
          if (part case {'text': String value}
              when part is Map<String, Object?> && part['thought'] != true) {
            text.write(value);
          }
        }
        return _decodePayload(text.toString(), _provider);
      }
    }
    throw const LocalizationResponseException(
      'Invalid response format from Gemini',
    );
  }
}

/// Anthropic Messages API client for Claude.
class ClaudeClient extends _HttpLocalizationClient {
  /// Creates a client for the Claude API.
  ///
  /// Set [requestsPerMinute] to pace all requests, including retries.
  /// Set [cacheSystemPrompt] to request ephemeral caching of the system prompt.
  ClaudeClient({
    required super.apiKey,
    super.model = defaultModel,
    super.workers,
    super.retries,
    super.requestsPerMinute,
    super.systemPrompt,
    super.timeout,
    bool cacheSystemPrompt = false,
    Uri? endpoint,
  })  : _cacheSystemPrompt = cacheSystemPrompt,
        super(
          endpoint: endpoint ?? Uri.https('api.anthropic.com', '/v1/messages'),
        );

  /// Claude model used by default.
  static const defaultModel = 'claude-sonnet-4-6';

  final bool _cacheSystemPrompt;

  @override
  String get _provider => 'Claude';

  @override
  Map<String, String> get _headers => {
        'x-api-key': apiKey,
        'anthropic-version': '2023-06-01',
      };

  @override
  Map<String, Object?> _requestBody(
    String prompt,
    Map<String, Object?> schema,
  ) =>
      {
        'model': model,
        if (systemPrompt != null)
          'system': _cacheSystemPrompt
              ? _cachedSystemContent(_cacheableSystemPrompt) ?? systemPrompt
              : systemPrompt,
        'messages': [
          {'role': 'user', 'content': prompt},
        ],
        'max_tokens': _outputTokenBudget(schema),
        'output_config': {
          'format': {
            'type': 'json_schema',
            'schema': _withoutMinLength(schema)
          },
        },
      };

  @override
  LocalizationResponse _parseResponse(Object? json) {
    if (json case final Map<String, Object?> message) {
      _checkFinishReason(
          message['stop_reason'],
          const {
            'end_turn',
            'stop_sequence',
          },
          _provider);
      if (message case {'content': List<Object?> content}) {
        final text = StringBuffer();
        for (final block in content) {
          if (block case {'type': 'text', 'text': String value}) {
            text.write(value);
          }
        }
        return _decodePayload(text.toString(), _provider);
      }
    }
    throw const LocalizationResponseException(
      'Invalid response format from Claude',
    );
  }
}

List<Map<String, Object?>>? _cachedSystemContent(String? systemPrompt) =>
    systemPrompt == null
        ? null
        : [
            {
              'type': 'text',
              'text': systemPrompt,
              'cache_control': {'type': 'ephemeral'},
            },
          ];

int _outputTokenBudget(Map<String, Object?> schema, {int reserve = 0}) {
  final languages = OpenAIClient.languagesOf(schema);
  return (1024 + reserve + 768 * languages).clamp(1, 32768);
}

// Gemini and Claude don't enforce minLength (Claude rejects it outright).
// The prompt still asks for non-empty texts, and the pipeline checks them.
Map<String, Object?> _withoutMinLength(Map<String, Object?> schema) {
  final result = Map.of(schema)..remove('minLength');
  if (schema['properties'] case final Map<String, Object?> properties) {
    result['properties'] = properties.map(
      (key, value) => MapEntry(
        key,
        value is Map<String, Object?> ? _withoutMinLength(value) : value,
      ),
    );
  }
  return result;
}

void _checkFinishReason(
  Object? reason,
  Set<String> successful,
  String provider,
) {
  if (reason is String && !successful.contains(reason)) {
    throw LocalizationResponseException(
      'Incomplete response from $provider (reason: $reason)',
    );
  }
}

Object? _responseError(Object? json) => switch (json) {
      {'error': final Object error} => error,
      {'choices': [{'error': final Object error}, ...]} => error,
      _ => null,
    };

class _ProviderFailure {
  _ProviderFailure(Object? error, int? httpStatus)
      : statusCode = httpStatus ??
            switch (error) {
              {'code': int code} when code >= 400 && code < 600 => code,
              _ => null,
            },
        kind = _classifyProviderError(error);

  final int? statusCode;
  final _ProviderErrorKind? kind;

  bool? get retryable => kind?.retryable ?? (statusCode == null ? false : null);

  bool get isRateLimited =>
      kind == _ProviderErrorKind.rateLimit ||
      statusCode == io.HttpStatus.tooManyRequests;
}

enum _ProviderErrorKind {
  fatalError(retryable: false, fatal: true),
  requestError(retryable: false, fatal: false),
  rateLimit(retryable: true, fatal: false),
  temporary(retryable: true, fatal: false);

  const _ProviderErrorKind({required this.retryable, required this.fatal});

  final bool retryable;
  final bool fatal;
}

_ProviderErrorKind? _classifyProviderError(Object? error) {
  if (error is! Map<String, Object?>) return null;
  final metadata = error['metadata'];
  // OpenRouter uses 402 for both billing failures and concurrency throttling.
  if (metadata
      case {'reason': 'in_flight_budget_exhausted'} ||
          {'limit_source': 'openrouter_in_flight_budget'}) {
    return _ProviderErrorKind.rateLimit;
  }
  if (metadata
      case {'flagged_input': String _} || {'patterns': List<Object?> _}) {
    return _ProviderErrorKind.requestError;
  }
  final details = error['details'];
  if (details case {'error_code': 'enforced_spend_limit_reached'}) {
    return _ProviderErrorKind.fatalError;
  }
  // Gemini can return an invalid API key as HTTP 400.
  if (details case final List<Object?> entries
      when entries.any(
        (detail) => switch (detail) {
          {
            'reason': 'API_KEY_INVALID' ||
                'API_KEY_EXPIRED' ||
                'API_KEY_SERVICE_BLOCKED' ||
                'SERVICE_DISABLED' ||
                'BILLING_DISABLED',
          } =>
            true,
          _ => false,
        },
      )) {
    return _ProviderErrorKind.fatalError;
  }
  // These options are fixed for the whole run. Prompt and schema validation
  // errors can depend on the row or the number of languages in the batch.
  if (error
      case {'type': 'invalid_request_error', 'param': 'service_tier'} ||
          {
            'code': 'unsupported_parameter' || 'unsupported_value',
            'param': 'model' ||
                'temperature' ||
                'top_p' ||
                'reasoning.effort' ||
                'text.format.type' ||
                'response_format.type',
          }) {
    return _ProviderErrorKind.fatalError;
  }
  return _providerErrorKind(error['code']) ??
      _providerErrorKind(switch (metadata) {
        {'error_type': final Object type} => type,
        _ => null,
      }) ??
      _providerErrorKind(error['type']) ??
      _providerErrorKind(error['status']);
}

_ProviderErrorKind? _providerErrorKind(Object? code) => switch (code) {
      'invalid_api_key' ||
      'authentication' ||
      'authentication_error' ||
      'UNAUTHENTICATED' ||
      'permission_error' ||
      'permission_denied' ||
      'PERMISSION_DENIED' ||
      'model_not_found' ||
      'billing_error' ||
      'billing_not_active' ||
      'payment_required' ||
      'insufficient_quota' ||
      'credit_balance_exhausted' ||
      'api_key_spend_limit_exceeded' ||
      'project_spend_limit_exceeded' ||
      'organization_spend_limit_exceeded' ||
      'organization_usage_limit_exceeded' =>
        _ProviderErrorKind.fatalError,
      'content_filter' ||
      'content_policy_violation' ||
      'refusal' ||
      'context_length_exceeded' =>
        _ProviderErrorKind.requestError,
      'rate_limit_exceeded' ||
      'rate_limit_error' ||
      'slow_down' ||
      'RESOURCE_EXHAUSTED' =>
        _ProviderErrorKind.rateLimit,
      'overloaded_error' ||
      'provider_overloaded' ||
      'provider_unavailable' ||
      'server_error' ||
      'server_is_overloaded' ||
      'internal_error' ||
      'api_error' ||
      'timeout_error' =>
        _ProviderErrorKind.temporary,
      _ => null,
    };

Duration _retryDelay(
  io.HttpHeaders headers,
  Object? error, {
  required bool rateLimited,
}) {
  final metadata = <String, String>{};
  // OpenRouter sometimes supplies upstream headers only in the JSON body.
  if (error case {'metadata': {'headers': Map<String, Object?> values}}) {
    for (final MapEntry(:key, :value) in values.entries) {
      if (value is String || value is num) {
        metadata[key.toLowerCase()] = value.toString();
      }
    }
  }

  final now = DateTime.now();
  final retryAfter = headers.value('retry-after') ?? metadata['retry-after'];
  if (retryAfter != null) {
    final seconds = int.tryParse(retryAfter);
    if (seconds != null && seconds > 0) return Duration(seconds: seconds);
    if (seconds == null) {
      try {
        final delay = io.HttpDate.parse(retryAfter).difference(now);
        if (delay > Duration.zero) return delay;
      } on io.HttpException {
        // Fall back to the rate-limit reset timestamp.
      }
    }
  }

  if (!rateLimited) return Duration.zero;
  const resetHeader = 'x-ratelimit-reset';
  final reset =
      int.tryParse(headers.value(resetHeader) ?? metadata[resetHeader] ?? '');
  if (reset == null || reset <= 0) return Duration.zero;
  // OpenRouter uses Unix milliseconds. Some gateways use Unix seconds.
  final resetMs = reset < 100000000000 ? reset * 1000 : reset;
  return Duration(milliseconds: resetMs - now.millisecondsSinceEpoch);
}

Object? _decodeJson(String body, String provider) {
  try {
    return jsonDecode(body);
  } on FormatException catch (e) {
    throw LocalizationResponseException('Malformed JSON from $provider: $e');
  }
}

Object? _tryDecodeJson(String body) {
  try {
    return jsonDecode(body);
  } on FormatException {
    // Some gateways return a plain-text error body.
    return null;
  }
}

LocalizationResponse _decodePayload(String text, String provider) {
  final Object? payload;
  try {
    payload = jsonDecode(text);
  } on FormatException catch (e) {
    throw LocalizationResponseException(
      'Model returned invalid JSON payload: $e',
    );
  }
  if (payload
      case {
        'label': String label,
        'localization': Map<String, Object?> localization,
      }) {
    return (label: label, localization: localization);
  }
  throw LocalizationResponseException(
    'Invalid JSON structure in $provider response',
  );
}
