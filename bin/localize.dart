// ignore_for_file: depend_on_referenced_packages

import 'dart:async';
import 'dart:io' as io;

import 'package:args/args.dart';
import 'package:googleapis/sheets/v4.dart';
import 'package:googleapis_auth/auth_io.dart';
import 'package:sheety_localization/sheety_localization.dart';
import 'package:sheety_localization/src/generate/source.dart'
    show SheetSourceException, readServiceAccountCredentials, redactCredentials;
import 'package:sheety_localization/src/localize/local_harness_client.dart';

/// Translate missing cells in a Google Sheet.
void main(List<String>? $arguments) => runZonedGuarded<void>(
      () async {
        // Get command line arguments
        // If no arguments are provided, use the default values
        final parser = buildArgumentsParser();
        final args = parser.parse($arguments ?? []);
        if (args['help'] == true) {
          io.stdout
            ..writeln($help)
            ..writeln()
            ..writeln(parser.usage);
          io.exit(0);
        }

        String? excludeQuotes(String? input) {
          if (input == null || input.length < 2) return input;
          final Runes(:first, :last) = input.runes;
          if (first == 34 && last == 34) {
            return input.substring(1, input.length - 1);
          } else if (first == 39 && last == 39) {
            return input.substring(1, input.length - 1);
          } else {
            return input;
          }
        }

        $log('Reading command line arguments...');
        final credentialsPath = excludeQuotes(args.option('credentials'));
        final sheetId = excludeQuotes(args.option('sheet'));
        var apiKey = excludeQuotes(args.option('token'));
        final apiKeyFile = excludeQuotes(args.option('token-file'));
        final endpointOption = excludeQuotes(args.option('endpoint'));
        final provider = args.option('provider') ??
            (endpointOption == null ? 'openai' : 'chat-completions');
        final harness = switch (provider) {
          'codex' => LocalHarness.codex,
          'claude-code' => LocalHarness.claudeCode,
          _ => null,
        };
        final model = excludeQuotes(args.option('model')) ??
            switch (provider) {
              'openai' => OpenAIClient.defaultModel,
              'gemini' => GeminiClient.defaultModel,
              'claude' => ClaudeClient.defaultModel,
              _ => null,
            };
        final cacheSystemPrompt = args.flag('cache-system-prompt');
        final promptPath = excludeQuotes(args.option('prompt'));
        final ignore = excludeQuotes(args.option('ignore'))
                ?.split(',')
                .map((e) => e.trim())
                .where((e) => e.isNotEmpty)
                .map(RegExp.new)
                .toList(growable: false) ??
            const <RegExp>[];
        // Parse a numeric option, telling the user when their value was not a
        // number or had to be clamped — a silent fallback to the default makes
        // a typo indistinguishable from an intentional omission.
        int number(String name, int fallback, int min, int max) {
          final raw = excludeQuotes(args.option(name));
          final value = raw == null ? fallback : int.tryParse(raw);
          if (value == null) {
            $err('Warning: --$name="$raw" is not a number, using $fallback');
            return fallback;
          }
          final clamped = value.clamp(min, max);
          if (clamped != value)
            $err(
              'Warning: --$name=$value is out of range '
              '[$min..$max], using $clamped',
            );
          return clamped;
        }

        final workers = number('workers', 6, 1, 14);
        final batch = number('batch', 3, 1, 20);
        final requestsPerMinute = int.tryParse(
            excludeQuotes(args.option('requests-per-minute')) ?? '0');
        if (requestsPerMinute == null || requestsPerMinute < 0) {
          throw const FormatException(
            '--requests-per-minute must be a non-negative integer',
          );
        }
        final timeout = Duration(seconds: number('timeout', 120, 10, 900));
        String? systemPrompt;
        final Uri? endpoint;

        // Validate required arguments
        {
          if (sheetId == null || sheetId.isEmpty) {
            $err('Error: Missing required argument --sheet');
            io.exit(1);
          }
          if ((model == null && harness == null) ||
              model?.trim().isEmpty == true) {
            $err('Error: --model is required for --provider=$provider');
            io.exit(1);
          }
          if (cacheSystemPrompt &&
              provider != 'claude' &&
              provider != 'openrouter') {
            $err('Error: --cache-system-prompt requires Claude or OpenRouter');
            io.exit(1);
          }
          if (endpointOption != null && provider != 'chat-completions') {
            $err('Error: --endpoint is only supported with Chat Completions');
            io.exit(1);
          }
          endpoint = provider == 'chat-completions'
              ? _parseChatCompletionsEndpoint(endpointOption)
              : null;
          if (harness != null && (apiKey != null || apiKeyFile != null)) {
            $err('Error: $provider uses the local CLI login');
            io.exit(1);
          }
          if (apiKeyFile != null && apiKeyFile.isNotEmpty) {
            try {
              final file = io.File(apiKeyFile);
              if (!file.existsSync()) {
                $err('Error: API key file not found at $apiKeyFile');
                io.exit(1);
              }
              apiKey = (await file.readAsString()).trim();
            } on Object catch (e) {
              $err('Error: Could not read API key file: $e');
              io.exit(1);
            }
          }
          if (harness == null &&
              provider != 'chat-completions' &&
              (apiKey?.isEmpty ?? true)) {
            $err('Error: --token or --token-file is required for $provider');
            io.exit(1);
          }
          if (credentialsPath == null || credentialsPath.isEmpty) {
            $err('Error: Missing required argument --credentials');
            io.exit(1);
          }
          if (!io.File(credentialsPath).existsSync()) {
            $err('Error: Credentials file not found at $credentialsPath');
            io.exit(1);
          }
          if (promptPath != null && promptPath.isNotEmpty) {
            if (!io.File(promptPath).existsSync()) {
              $err('Error: Prompt file not found at $promptPath');
              io.exit(1);
            }
            systemPrompt = await io.File(promptPath).readAsString();
          }
        }

        final token = apiKey ?? '';
        final apiModel = model ?? '';
        final client = switch ((harness, provider)) {
          (final LocalHarness harness, _) => LocalHarnessClient(
              harness: harness,
              model: model,
              workers: workers,
              requestsPerMinute: requestsPerMinute,
              systemPrompt: systemPrompt,
              timeout: timeout,
            ),
          (null, 'openai') => OpenAIClient(
              apiKey: token,
              model: apiModel,
              workers: workers,
              requestsPerMinute: requestsPerMinute,
              systemPrompt: systemPrompt,
              timeout: timeout,
            ),
          (null, 'gemini') => GeminiClient(
              apiKey: token,
              model: apiModel,
              workers: workers,
              requestsPerMinute: requestsPerMinute,
              systemPrompt: systemPrompt,
              timeout: timeout,
            ),
          (null, 'claude') => ClaudeClient(
              apiKey: token,
              model: apiModel,
              workers: workers,
              requestsPerMinute: requestsPerMinute,
              systemPrompt: systemPrompt,
              cacheSystemPrompt: cacheSystemPrompt,
              timeout: timeout,
            ),
          (null, 'openrouter') => ChatCompletionsClient.openRouter(
              apiKey: token,
              model: apiModel,
              workers: workers,
              requestsPerMinute: requestsPerMinute,
              systemPrompt: systemPrompt,
              cacheSystemPrompt: cacheSystemPrompt,
              timeout: timeout,
            ),
          _ => ChatCompletionsClient(
              apiKey: token,
              endpoint: endpoint!,
              model: apiModel,
              workers: workers,
              requestsPerMinute: requestsPerMinute,
              systemPrompt: systemPrompt,
              timeout: timeout,
            ),
        };

        // Create Google Sheets API client
        $log('Creating Google Sheets API client...');
        final (api: sheetsApi, client: sheetsClient) =
            await createSheetsApiClient(
          credentialsPath,
        );

        // Fetch spreadsheets from Google Sheets API
        $log('Generating localization table...');
        final gateway = GoogleSheetsGateway(api: sheetsApi, id: sheetId);
        final List<SheetData> sheets;
        try {
          sheets = await gateway.fetch(ignore: ignore).toList();
        } on Object catch (e) {
          sheetsClient.close();
          $err('$e');
          io.exit(1);
        }

        if (sheets.isEmpty) {
          sheetsClient.close();
          $err('No valid sheets found to process.');
          io.exit(1);
        }

        // Stay under the Google Sheets write quota (60 requests/min).
        final limiter = RateLimiter(maxRequestsPerMinute: 60);

        // Process each sheet
        $log('Processing ${sheets.length} sheets...');
        try {
          var failedWrites = 0;
          for (final (:title, :values) in sheets) {
            $log('Processing sheet: $title');
            final rows = extractEmptyCells(title: title, values: values);
            if (rows.isEmpty) continue;

            $log('Found ${rows.length} rows to localize in sheet: $title');
            failedWrites += await localizeSheet(
              sheets: gateway,
              title: title,
              rows: rows,
              client: client,
              workers: workers,
              cellsPerBatch: batch,
              writeLimiter: limiter,
            );
          }
          if (failedWrites > 0) {
            throw SheetsException(
              'Could not save $failedWrites row(s). '
              'Rerun to fill the cells that are still empty.',
            );
          }
          $log(
            'Localization completed successfully '
            'for ${sheets.length} sheets.',
          );
        } finally {
          // Close the auth client so its token-refresh timer and keep-alive
          // sockets are released and the process can exit.
          sheetsClient.close();
        }
      },
      (error, stackTrace) {
        $err(error);
        io.exit(1);
      },
    );

Uri _parseChatCompletionsEndpoint(String? value) {
  final uri = value == null ? null : Uri.tryParse(value);
  if (uri == null ||
      (uri.scheme != 'http' && uri.scheme != 'https') ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment) {
    throw const FormatException(
      '--endpoint must be a full HTTP(S) URL for Chat Completions '
      'without embedded credentials or a fragment',
    );
  }
  return uri;
}

/// Parse arguments
ArgParser buildArgumentsParser() => ArgParser()
  ..addFlag(
    'help',
    abbr: 'h',
    aliases: const <String>['readme', 'usage', 'info', 'howto'],
    negatable: false,
    help: 'Print this usage information',
  )
  ..addOption(
    'credentials',
    abbr: 'c',
    aliases: const <String>['key', 'keyfile', 'cred', 'creds', 'secret'],
    mandatory: false,
    defaultsTo: 'credentials.json',
    valueHelp: 'path/to/credentials.json',
    help: 'Path to service account credentials JSON file',
  )
  ..addOption(
    'sheet',
    abbr: 's',
    aliases: const <String>[
      'sheet',
      'spreadsheet',
      'spreadsheet-id',
      'table',
      'source',
      'id',
    ],
    mandatory: false,
    valueHelp: 'spreadsheet-id',
    help: 'Google Spreadsheet ID',
  )
  ..addOption(
    'provider',
    allowed: [
      'openai',
      'gemini',
      'claude',
      'openrouter',
      'chat-completions',
      'codex',
      'claude-code',
    ],
    help: 'Translation provider. Defaults to OpenAI, or Chat Completions '
        'when --endpoint is set.',
  )
  ..addOption(
    'endpoint',
    valueHelp: 'url',
    help: 'Full URL for a custom OpenAI-compatible Chat Completions API.',
  )
  ..addOption(
    'token',
    abbr: 't',
    aliases: const <String>['chatgpt', 'openai', 'api', 'apikey', 'api-key'],
    mandatory: false,
    valueHelp: 'api-key',
    help: 'API key for the selected provider. Optional for a custom endpoint. '
        'Codex and Claude Code use the local CLI login.',
  )
  ..addOption(
    'token-file',
    abbr: 'f',
    aliases: const <String>[
      'token-path',
      'chatgpt-file',
      'openai-file',
      'api-file',
      'apikey-file',
      'api-key-file',
    ],
    mandatory: false,
    valueHelp: 'path/to/api.key',
    help: 'File containing the API key for the selected provider.',
  )
  ..addOption(
    'model',
    abbr: 'm',
    aliases: const <String>[
      'gpt',
      'gpt-model',
      'openai-model',
      'chatgpt-model',
      'localize-model',
      'llm',
    ],
    mandatory: false,
    valueHelp: 'model',
    help: 'Model ID. Required for OpenRouter and custom Chat Completions. '
        'Codex and Claude Code use their default model if omitted.',
  )
  ..addOption(
    'ignore',
    abbr: 'i',
    aliases: const <String>[
      'ignore-table',
      'exclude',
      'skip',
      'ignore-patterns',
      'ignore-sheets',
      'exclude-sheets',
      'skip-sheets',
      'exclude-patterns',
      'skip-patterns',
    ],
    mandatory: false,
    defaultsTo: '',
    valueHelp: 'help, backend-.*, temp-.*',
    help: 'Comma-separated list of RegExp patterns to ignore sheets '
        'whose titles match any of the patterns',
  )
  ..addOption(
    'prompt',
    abbr: 'p',
    aliases: const <String>[
      'system',
      'instruction',
      'instructions',
      'localize-prompt',
      'chatgpt-prompt',
      'openai-prompt',
    ],
    mandatory: false,
    valueHelp: 'path/to/prompt.txt',
    help: 'Path to the system prompt file',
  )
  ..addFlag(
    'cache-system-prompt',
    negatable: false,
    help:
        'Enable provider-side system prompt caching with Claude or OpenRouter.',
  )
  ..addOption(
    'batch',
    abbr: 'b',
    aliases: const <String>[
      'batch-size',
      'languages-per-batch',
      'langs-per-batch',
    ],
    mandatory: false,
    defaultsTo: '3',
    valueHelp: 'number',
    help: 'Number of languages to translate per single API call',
  )
  ..addOption(
    'timeout',
    aliases: const <String>['request-timeout', 'openai-timeout', 'deadline'],
    mandatory: false,
    defaultsTo: '120',
    valueHelp: 'seconds',
    help: 'Hard timeout of a single model request, in seconds',
  )
  ..addOption(
    'requests-per-minute',
    defaultsTo: '0',
    valueHelp: 'number',
    help: 'Maximum model requests per minute, including retries. '
        'Use 0 for no fixed limit.',
  )
  ..addOption(
    'workers',
    abbr: 'w',
    aliases: const <String>[
      'isolates',
      'isolate',
      'threads',
      'thread',
      'concurrency',
      'parallel',
      'parallelism',
    ],
    mandatory: false,
    defaultsTo: '6',
    valueHelp: 'number',
    help: 'Number of concurrent model requests',
  );

/// Help message for the command line arguments
const String $help = '''
Localization Generator

Translate missing cells with OpenAI, Gemini, Claude, OpenRouter or a custom
OpenAI-compatible Chat Completions API.
You need to provide the Google Spreadsheet ID and the path to the service account credentials JSON file.

Usage: dart run bin/localize.dart [options]
''';

/// Create Google Sheets API client
Future<({SheetsApi api, AutoRefreshingAuthClient client})>
    createSheetsApiClient(String credentialsPath) async {
  $log('Credentials path: $credentialsPath');
  final credentialsFile = io.File(credentialsPath);
  if (!credentialsFile.existsSync()) {
    $err('Credentials file not found: $credentialsPath');
    io.exit(1);
  }

  $log('Extracting credentials from file...');
  ServiceAccountCredentials credentials;
  try {
    // Its errors never quote the file (no piece of the private key).
    credentials = await readServiceAccountCredentials(credentialsPath);
  } on SheetSourceException catch (e) {
    $err('Error reading credentials file: ${e.message}');
    io.exit(1);
  }

  $log('Creating Google Sheets API client...');
  try {
    final client = await clientViaServiceAccount(credentials, [
      // SheetsApi.spreadsheetsReadonlyScope,
      SheetsApi.spreadsheetsScope,
    ]);
    return (api: SheetsApi(client), client: client);
  } on Object catch (e) {
    $err(
      'Error creating Google Sheets API client: '
      '${redactCredentials('$e', credentials.privateKey)}',
    );
    io.exit(1);
  }
}
