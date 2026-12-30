import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:wealth_orbit/core/sse_parser.dart';
import 'package:wealth_orbit/data/services/llm_settings.dart';
import 'package:wealth_orbit/data/services/openai_compat_client.dart';
import 'package:wealth_orbit/data/services/secure_vault.dart';
import 'package:wealth_orbit/features/ai/chat_controller.dart';
import 'package:wealth_orbit/features/ai/chat_image.dart';

// A made-up credential. If it ever shows up in an error message, a test fails.
const _key = 'test-key-NOT-REAL-0123456789';

const _config = LlmConfig(
  baseUrl: LlmSettings.defaultBaseUrl,
  model: LlmSettings.defaultModel,
  reasoningEffort: 'low',
  apiKey: _key,
);

String _delta(String text, {String? finish}) => 'data: ${jsonEncode({
      'choices': [
        {
          'index': 0,
          'delta': {'content': text},
          'finish_reason': finish,
        }
      ]
    })}\n\n';

/// Cut [text] into chunks of [size] bytes, ignoring every event boundary.
Stream<List<int>> _chunks(String text, int size) async* {
  final bytes = utf8.encode(text);
  for (var i = 0; i < bytes.length; i += size) {
    yield bytes.sublist(i, i + size > bytes.length ? bytes.length : i + size);
  }
}

http.StreamedResponse _sse(String body, {int chunk = 7}) => http.StreamedResponse(
      _chunks(body, chunk),
      200,
      headers: {'content-type': 'text/event-stream'},
    );

OpenAiCompatClient _client(
  Future<http.StreamedResponse> Function(http.BaseRequest request) handler, {
  List<Duration>? sleeps,
}) =>
    OpenAiCompatClient(
      _config,
      clientFactory: () => MockClient.streaming((request, _) => handler(request)),
      sleep: (d) async => sleeps?.add(d),
    );

Future<({String text, String? finish, List<LlmPhase> phases})> _collect(
    Stream<LlmStreamEvent> stream) async {
  final text = StringBuffer();
  String? finish;
  final phases = <LlmPhase>[];
  await for (final e in stream) {
    switch (e) {
      case LlmDelta(text: final t):
        text.write(t);
      case LlmDone(:final finishReason):
        finish = finishReason;
      case LlmPhaseChanged(:final phase):
        phases.add(phase);
    }
  }
  return (text: text.toString(), finish: finish, phases: phases);
}

/// A client whose response only ends when the test says so, and whose
/// `close()` cuts the connection the way a real one does.
class _HangingClient extends http.BaseClient {
  final controller = StreamController<List<int>>();
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      http.StreamedResponse(controller.stream, 200,
          headers: {'content-type': 'text/event-stream'});

  @override
  void close() {
    if (closed) return;
    closed = true;
    controller.addError(const FormatException('Connection closed'));
    controller.close();
  }
}

void main() {
  group('SseParser', () {
    List<SseEvent> feed(SseParser p, List<List<int>> chunks) =>
        [for (final c in chunks) ...p.add(c), ...p.close()];

    test('assembles an event that arrives one byte at a time', () {
      final p = SseParser();
      final bytes = utf8.encode('data: {"a":1}\n\ndata: [DONE]\n\n');
      final events = feed(p, [for (final b in bytes) [b]]);
      expect(events.map((e) => e.data), ['{"a":1}', '[DONE]']);
    });

    test('several events in one chunk', () {
      final p = SseParser();
      final events = p.add(utf8.encode('data: one\n\ndata: two\n\ndata: three\n\n'));
      expect(events.map((e) => e.data), ['one', 'two', 'three']);
    });

    test('a multi-byte character split across chunks is decoded once', () {
      final p = SseParser();
      final bytes = utf8.encode('data: ₹5,000 — नमस्ते\n\n');
      final events = feed(p, [for (final b in bytes) [b]]);
      expect(events.single.data, '₹5,000 — नमस्ते');
    });

    test('comment lines are counted and never become events', () {
      final p = SseParser();
      final events = p.add(utf8.encode(': connected\n\n: keepalive\n\ndata: x\n\n'));
      expect(events.single.data, 'x');
      expect(p.comments, 2);
    });

    test('CRLF line endings, including a CRLF split between chunks', () {
      final p = SseParser();
      final events = [
        ...p.add(utf8.encode('data: one\r')),
        ...p.add(utf8.encode('\n\r\ndata: two\r\n\r\n')),
      ];
      expect(events.map((e) => e.data), ['one', 'two']);
    });

    test('multiple data lines join with a newline; blank events are dropped', () {
      final p = SseParser();
      final events = p.add(utf8.encode('\n\ndata: a\ndata: b\n\n\n\n'));
      expect(events.single.data, 'a\nb');
    });

    test('an event with no closing blank line is delivered at close', () {
      final p = SseParser();
      expect(p.add(utf8.encode('data: tail')), isEmpty);
      expect(p.close().single.data, 'tail');
    });
  });

  group('streaming chat', () {
    test('ignores comments, role-only deltas, empty choices and reasoning', () async {
      final body = ': connected\n\n'
          'data: {"choices":[{"index":0,"delta":{"role":"assistant"}}]}\n\n'
          'data: {"choices":[]}\n\n'
          'data: {"id":"x"}\n\n'
          'data: {"choices":[{"delta":{"reasoning_content":"SECRET THOUGHTS"}}]}\n\n'
          ': keepalive\n\n'
          '${_delta('Hello')}'
          '${_delta(', world')}'
          '${_delta('', finish: 'stop')}'
          'data: [DONE]\n\n';
      final r = await _collect(_client((_) async => _sse(body, chunk: 5))
          .stream(messages: [OpenAiCompatClient.user('hi')]));
      expect(r.text, 'Hello, world');
      expect(r.finish, 'stop');
      expect(r.phases, [LlmPhase.connecting, LlmPhase.waiting, LlmPhase.receiving]);
    });

    test('asks for a stream with the right headers and body', () async {
      late http.Request seen;
      await _collect(_client((request) async {
        seen = request as http.Request;
        return _sse('${_delta('ok', finish: 'stop')}data: [DONE]\n\n');
      }).stream(
        messages: [OpenAiCompatClient.system('s'), OpenAiCompatClient.user('u')],
        reasoningEffort: 'high',
      ));
      expect(seen.method, 'POST');
      expect(seen.url.toString(), 'https://api.sachinsirohi.com/v1/chat/completions');
      expect(seen.headers['Authorization'], 'Bearer $_key');
      expect(seen.headers['Accept'], 'text/event-stream');
      expect(seen.url.query, isEmpty, reason: 'the key never goes in the URL');
      final body = jsonDecode(seen.body) as Map;
      expect(body['model'], 'muse-glimmer-1.5-30b');
      expect(body['stream'], true);
      expect(body['reasoning_effort'], 'high');
      expect(body['max_tokens'], 2048);
      expect(body['temperature'], 1.0);
      expect(body['top_p'], 0.95);
      expect((body['messages'] as List).length, 2);
    });

    test('finish_reason "length" is reported as hitting the token limit', () async {
      final events = await _client((_) async =>
              _sse('${_delta('partial')}${_delta('', finish: 'length')}data: [DONE]\n\n'))
          .stream(messages: [OpenAiCompatClient.user('hi')]).toList();
      expect((events.last as LlmDone).hitTokenLimit, isTrue);
    });

    test('an error event inside an HTTP 200 stream becomes an error', () async {
      const body = ': connected\n\n'
          'data: {"error":{"message":"Model gateway unavailable","type":"server_error"}}\n\n';
      final calls = <int>[];
      final future = _collect(_client((_) async {
        calls.add(1);
        return _sse(body);
      }).stream(messages: [OpenAiCompatClient.user('hi')], maxRetries: 0));
      await expectLater(
        future,
        throwsA(isA<LlmException>()
            .having((e) => e.kind, 'kind', LlmErrorKind.unavailable)
            .having((e) => e.userMessage, 'message', 'Desktop AI is unavailable.')),
      );
      expect(calls.length, 1);
    });

    test('a transient failure before any text is retried, then succeeds', () async {
      var n = 0;
      final sleeps = <Duration>[];
      final r = await _collect(_client((_) async {
        n++;
        if (n == 1) {
          return http.StreamedResponse(
              Stream.value(utf8.encode('{"error":{"message":"queue full"}}')), 429,
              headers: {'retry-after': '3', 'content-type': 'application/json'});
        }
        return _sse('${_delta('done', finish: 'stop')}data: [DONE]\n\n');
      }, sleeps: sleeps)
          .stream(messages: [OpenAiCompatClient.user('hi')]));
      expect(r.text, 'done');
      expect(n, 2);
      expect(sleeps, [const Duration(seconds: 3)], reason: 'Retry-After is honoured');
    });

    test('nothing is restarted once part of an answer has arrived', () async {
      var n = 0;
      final seen = StringBuffer();
      Object? error;
      try {
        await for (final e in _client((_) async {
          n++;
          // The connection drops: no finish_reason, no [DONE].
          return _sse(_delta('Half an ans'));
        }).stream(messages: [OpenAiCompatClient.user('hi')])) {
          if (e is LlmDelta) seen.write(e.text);
        }
      } catch (e) {
        error = e;
      }
      expect(seen.toString(), 'Half an ans');
      expect((error as LlmException).kind, LlmErrorKind.interrupted);
      expect(n, 1);
    });

    test('Stop cancels the request and keeps what arrived', () async {
      final hanging = _HangingClient();
      final cancel = LlmCancelToken();
      final client = OpenAiCompatClient(_config, clientFactory: () => hanging);
      final seen = StringBuffer();
      Object? error;
      final done = () async {
        try {
          await for (final e in client.stream(
              messages: [OpenAiCompatClient.user('hi')], cancel: cancel)) {
            if (e is LlmDelta) {
              seen.write(e.text);
              cancel.cancel();
            }
          }
        } catch (e) {
          error = e;
        }
      }();
      hanging.controller.add(utf8.encode(_delta('Partial answer')));
      await done;
      expect(seen.toString(), 'Partial answer');
      expect(hanging.closed, isTrue);
      expect((error as LlmException).kind, LlmErrorKind.cancelled);
    });
  });

  group('non-streaming chat', () {
    http.StreamedResponse json(int status, Object body, {Map<String, String>? headers}) =>
        http.StreamedResponse(
          Stream.value(utf8.encode(body is String ? body : jsonEncode(body))),
          status,
          headers: {'content-type': 'application/json', ...?headers},
        );

    test('reads choices[0].message.content and ignores other fields', () async {
      late http.Request seen;
      final r = await _client((request) async {
        seen = request as http.Request;
        return json(200, {
          'id': 'x',
          'usage': {'total_tokens': 5},
          'choices': [
            {
              'message': {'role': 'assistant', 'content': 'PONG', 'reasoning_content': 'hmm'},
              'finish_reason': 'stop',
            }
          ],
        });
      }).complete(messages: [OpenAiCompatClient.user('ping')]);
      expect(r.content, 'PONG');
      expect((jsonDecode(seen.body) as Map)['stream'], false);
    });

    test('empty content is an empty answer, never the reasoning text', () async {
      final future = _client((_) async => json(200, {
            'choices': [
              {
                'message': {'content': '', 'reasoning_content': 'PRIVATE REASONING'},
                'finish_reason': 'length',
              }
            ],
          })).complete(messages: [OpenAiCompatClient.user('ping')]);
      await expectLater(
        future,
        throwsA(isA<LlmException>()
            .having((e) => e.kind, 'kind', LlmErrorKind.emptyAnswer)
            .having((e) => e.toString(), 'text', isNot(contains('PRIVATE')))),
      );
    });

    final cases = <int, LlmErrorKind>{
      400: LlmErrorKind.invalidRequest,
      401: LlmErrorKind.auth,
      403: LlmErrorKind.denied,
      404: LlmErrorKind.notFound,
      413: LlmErrorKind.tooLarge,
      429: LlmErrorKind.busy,
      502: LlmErrorKind.unavailable,
      503: LlmErrorKind.unavailable,
      504: LlmErrorKind.unavailable,
    };
    for (final entry in cases.entries) {
      test('HTTP ${entry.key} maps to ${entry.value.name}', () async {
        final future = _client((_) async =>
                json(entry.key, {'error': {'message': 'nope', 'type': 'x'}}))
            .complete(messages: [OpenAiCompatClient.user('hi')], maxRetries: 0);
        await expectLater(
          future,
          throwsA(isA<LlmException>()
              .having((e) => e.kind, 'kind', entry.value)
              .having((e) => e.statusCode, 'status', entry.key)),
        );
      });
    }

    test('an invalid key is reported once and never retried', () async {
      var n = 0;
      final future = _client((_) async {
        n++;
        return json(401, {'error': {'message': 'Invalid API key', 'type': 'authentication_error'}});
      }).complete(messages: [OpenAiCompatClient.user('hi')]);
      await expectLater(
          future,
          throwsA(isA<LlmException>().having((e) => e.kind, 'kind', LlmErrorKind.auth)));
      expect(n, 1);
    });

    test('a busy server is retried a bounded number of times', () async {
      var n = 0;
      final sleeps = <Duration>[];
      final future = _client((_) async {
        n++;
        return json(429, 'busy', headers: {'retry-after': '120'});
      }, sleeps: sleeps)
          .complete(messages: [OpenAiCompatClient.user('hi')]);
      await expectLater(
        future,
        throwsA(isA<LlmException>()
            .having((e) => e.userMessage, 'message', 'AI is busy — please retry.')),
      );
      expect(n, 3);
      expect(sleeps, everyElement(OpenAiCompatClient.maxRetryWait),
          reason: 'a long Retry-After is capped');
    });

    test('a Cloudflare HTML page becomes a plain message, not page source', () async {
      final future = _client((_) async => http.StreamedResponse(
              Stream.value(utf8.encode(
                  '<!DOCTYPE html><html><head><title>Attention Required! | Cloudflare</title></head>'
                  '<body>Ray ID: 8f00</body></html>')),
              403,
              headers: {'content-type': 'text/html'}))
          .complete(messages: [OpenAiCompatClient.user('hi')]);
      await expectLater(
        future,
        throwsA(isA<LlmException>()
            .having((e) => e.kind, 'kind', LlmErrorKind.denied)
            .having((e) => e.toString(), 'text', 'Access to the AI was denied.')),
      );
    });

    test('a server that echoes the key cannot leak it through an error', () async {
      final future = _client((_) async => json(400, {
            'error': {'message': 'bad header Authorization: Bearer $_key'}
          })).complete(messages: [OpenAiCompatClient.user('hi')]);
      await expectLater(
        future,
        throwsA(isA<LlmException>()
            .having((e) => e.toString(), 'text', isNot(contains(_key)))),
      );
    });

    test('no key means no request at all', () async {
      var n = 0;
      final client = OpenAiCompatClient(
        const LlmConfig(
            baseUrl: LlmSettings.defaultBaseUrl,
            model: LlmSettings.defaultModel,
            reasoningEffort: 'low'),
        clientFactory: () => MockClient((_) async {
          n++;
          return http.Response('{}', 200);
        }),
      );
      await expectLater(
        client.complete(messages: [OpenAiCompatClient.user('hi')]),
        throwsA(isA<LlmException>()
            .having((e) => e.kind, 'kind', LlmErrorKind.notConfigured)),
      );
      expect(n, 0);
    });

    test('model discovery reads the ids from /models', () async {
      late Uri url;
      final models = await _client((request) async {
        url = request.url;
        return json(200, {
          'object': 'list',
          'data': [
            {'id': 'muse-glimmer-1.5-30b'},
            {'id': 'other-model'},
          ],
        });
      }).listModels();
      expect(url.toString(), 'https://api.sachinsirohi.com/v1/models');
      expect(models, ['muse-glimmer-1.5-30b', 'other-model']);
    });

    test('an image is sent as a base64 data URL in a content array', () {
      final message = OpenAiCompatClient.userWithImage(
          'What is this?', Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]), 'image/jpeg');
      final parts = message['content'] as List;
      expect(parts[0], {'type': 'text', 'text': 'What is this?'});
      expect((parts[1] as Map)['image_url']['url'], 'data:image/jpeg;base64,/9j/4A==');
    });
  });

  group('helpers', () {
    test('Retry-After as seconds or as a date', () {
      expect(OpenAiCompatClient.parseRetryAfter('7'), const Duration(seconds: 7));
      expect(OpenAiCompatClient.parseRetryAfter(null), isNull);
      expect(OpenAiCompatClient.parseRetryAfter('soon'), isNull);
      final now = DateTime.utc(2026, 12, 30, 10, 0, 0);
      expect(
        OpenAiCompatClient.parseRetryAfter('Wed, 30 Dec 2026 10:00:20 GMT', now: now),
        const Duration(seconds: 20),
      );
    });

    test('redact strips anything key-shaped', () {
      final out = OpenAiCompatClient.redact(
          'Authorization: Bearer abc.def and sk-live12345 and $_key',
          key: _key);
      expect(out, isNot(contains('abc.def')));
      expect(out, isNot(contains('sk-live12345')));
      expect(out, isNot(contains(_key)));
    });

    test('base URL is normalised and must be public https', () {
      expect(LlmSettings.normalizeBaseUrl(' https://api.sachinsirohi.com/v1/ '),
          'https://api.sachinsirohi.com/v1');
      expect(
          LlmSettings.normalizeBaseUrl('https://api.sachinsirohi.com/v1/chat/completions'),
          'https://api.sachinsirohi.com/v1');
      expect(LlmSettings.validateBaseUrl('https://api.sachinsirohi.com/v1'), isNull);
      expect(LlmSettings.validateBaseUrl('http://api.sachinsirohi.com/v1'), isNotNull);
      expect(LlmSettings.validateBaseUrl('https://localhost:8080/v1'), isNotNull);
      expect(LlmSettings.validateBaseUrl('https://host/v1?key=abc'), isNotNull);
      expect(LlmSettings.validateBaseUrl('api.sachinsirohi.com'), isNotNull);
    });

    test('image type is read from the bytes', () {
      expect(ChatImagePicker.sniffMimeType([0xFF, 0xD8, 0xFF, 0xE1]), 'image/jpeg');
      expect(ChatImagePicker.sniffMimeType([0x89, 0x50, 0x4E, 0x47, 13, 10, 26, 10]),
          'image/png');
      expect(ChatImagePicker.sniffMimeType(utf8.encode('<html>not an image</html>')), isNull);
      expect(
        () => ChatImagePicker.prepare(Uint8List.fromList(utf8.encode('plain text'))),
        throwsA(isA<ChatImageException>()),
      );
      final huge = Uint8List(ChatImagePicker.maxBytes + 1)
        ..setAll(0, [0xFF, 0xD8, 0xFF]);
      expect(() => ChatImagePicker.prepare(huge), throwsA(isA<ChatImageException>()));
    });
  });

  group('stored credential', () {
    setUp(() => FlutterSecureStorage.setMockInitialValues({}));

    test('defaults point at the Muse service and need a key', () async {
      final config = await LlmSettings.load();
      expect(config.baseUrl, 'https://api.sachinsirohi.com/v1');
      expect(config.model, 'muse-glimmer-1.5-30b');
      expect(config.displayName, 'Muse Glimmer 1.5');
      expect(config.reasoningEffort, 'low');
      expect(config.hasKey, isFalse);
      expect(await SecureVault.hasAnyLlmKey(), isFalse);
    });

    test('the key is left out of a backup', () async {
      await SecureVault.setCustomLlmApiKey(_key);
      await SecureVault.setBaseCurrency('AED');
      final backup = await SecureVault.exportForBackup();
      expect(backup.containsKey(SecureVault.customLlmApiKeyName), isFalse);
      expect(backup.values, isNot(contains(_key)));
      expect(backup['base_currency'], 'AED');
    });

    test('restoring a backup keeps this phone\'s key and takes none from the file', () async {
      await SecureVault.setCustomLlmApiKey(_key);
      await SecureVault.restoreAll({
        'base_currency': 'INR',
        SecureVault.customLlmApiKeyName: 'key-smuggled-in-a-backup',
      });
      expect(await SecureVault.getCustomLlmApiKey(), _key);
      expect(await SecureVault.getBaseCurrency(), 'INR');
    });

    test('the custom service is used alone unless Gemini is chosen', () async {
      const google = 'AIzaFAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKEFAKE';
      expect(await LlmSettings.engine(), LlmEngine.custom, reason: 'nothing configured');

      await SecureVault.setGeminiApiKey(google);
      expect(await LlmSettings.engine(), LlmEngine.gemini,
          reason: 'an install that only ever had a Gemini key keeps working');

      await SecureVault.setCustomLlmApiKey(_key);
      expect(await LlmSettings.engine(), LlmEngine.custom,
          reason: 'a stored cloud key is not a reason to use the cloud');

      await LlmSettings.setEngine(LlmEngine.gemini);
      expect(await LlmSettings.engine(), LlmEngine.gemini);

      await SecureVault.clearGeminiApiKey();
      expect(await LlmSettings.engine(), LlmEngine.custom);
    });

    test('a leftover key for the old built-in service does not count', () async {
      await SecureVault.setQwenApiKey('old-builtin-key');
      expect(await SecureVault.hasAnyLlmKey(), isFalse);
    });

    test('settings round-trip and reject a non-https address', () async {
      await LlmSettings.save(
          baseUrl: 'https://example.test/v1/', model: 'm2', reasoningEffort: 'high');
      final config = await LlmSettings.load();
      expect(config.baseUrl, 'https://example.test/v1');
      expect(config.model, 'm2');
      expect(config.reasoningEffort, 'high');
      expect(
        () => LlmSettings.save(
            baseUrl: 'http://example.test/v1', model: 'm2', reasoningEffort: 'low'),
        throwsArgumentError,
      );
    });
  });

  group('AiChatController', () {
    /// A controller wired to canned streaming replies. [requests] records the
    /// `messages` array of every request made.
    ({AiChatController chat, List<List<dynamic>> requests}) build(
      List<http.StreamedResponse Function()> replies,
    ) {
      final requests = <List<dynamic>>[];
      var i = 0;
      final chat = AiChatController(
        loadConfig: () async => _config,
        loadEngine: () async => LlmEngine.custom,
        clientFactory: (config) => OpenAiCompatClient(
          config,
          clientFactory: () => MockClient.streaming((request, _) async {
            requests.add((jsonDecode((request as http.Request).body) as Map)['messages'] as List);
            return replies[i++]();
          }),
          sleep: (_) async {},
        ),
      )..systemPrompt = 'You are a test.';
      return (chat: chat, requests: requests);
    }

    http.StreamedResponse ok(String text) =>
        _sse('${_delta(text, finish: 'stop')}data: [DONE]\n\n');

    test('a follow-up carries the conversation so far', () async {
      final t = build([() => ok('Paris.'), () => ok('About 2 million.')]);
      t.chat.addLocal('Welcome!');
      await t.chat.send('Capital of France?');
      await t.chat.send('How many people live there?');

      expect(t.chat.phase, ChatPhase.completed);
      final second = t.requests[1];
      expect(second.map((m) => m['role']), ['system', 'user', 'assistant', 'user']);
      expect(second[2]['content'], 'Paris.');
      expect(second.any((m) => m['content'] == 'Welcome!'), isFalse,
          reason: 'the greeting is never sent');
    });

    test('a second send while one is running is ignored', () async {
      final t = build([() => ok('one')]);
      final first = t.chat.send('hello');
      final second = await t.chat.send('hello');
      await first;
      expect(second, isFalse);
      expect(t.requests.length, 1);
      expect(t.chat.turns.where((x) => x.isUser).length, 1);
    });

    test('Stop keeps the partial answer and marks it interrupted', () async {
      final hanging = _HangingClient();
      final chat = AiChatController(
        loadConfig: () async => _config,
        loadEngine: () async => LlmEngine.custom,
        clientFactory: (config) =>
            OpenAiCompatClient(config, clientFactory: () => hanging),
      );
      chat.addListener(() {
        if (chat.phase == ChatPhase.receiving && chat.isBusy) chat.stop();
      });
      final sending = chat.send('Tell me a long story');
      hanging.controller.add(utf8.encode(_delta('Once upon a')));
      await sending;

      final answer = chat.turns.last;
      expect(answer.text, 'Once upon a');
      expect(answer.status, ChatTurnStatus.interrupted);
      expect(chat.phase, ChatPhase.cancelled);
      expect(chat.isBusy, isFalse);
      expect(chat.canRetry, isTrue);
      expect(chat.canContinue, isTrue);
    });

    test('a lost connection keeps the partial answer and does not restart', () async {
      final t = build([() => _sse(_delta('Half of'))]);
      await t.chat.send('question');
      final answer = t.chat.turns.last;
      expect(answer.text, 'Half of');
      expect(answer.status, ChatTurnStatus.interrupted);
      expect(t.chat.phase, ChatPhase.error);
      expect(t.requests.length, 1);
    });

    test('Continue appends to the same answer', () async {
      final t = build([() => _sse(_delta('Half of')), () => ok(' the story.')]);
      await t.chat.send('question');
      await t.chat.continueAnswer();
      expect(t.chat.turns.where((x) => !x.isUser).single.text, 'Half of the story.');
      final roles = t.requests[1].map((m) => m['role']).toList();
      expect(roles, ['system', 'user', 'assistant', 'user']);
      expect(t.requests[1].last['content'], AiChatController.continuePrompt);
    });

    test('Retry replaces a failed answer; an invalid key is not retried', () async {
      var authCalls = 0;
      final t = build([
        () {
          authCalls++;
          return http.StreamedResponse(
              Stream.value(utf8.encode('{"error":{"message":"Invalid API key"}}')), 401,
              headers: {'content-type': 'application/json'});
        },
        () => ok('Now it works.'),
      ]);
      await t.chat.send('question');
      expect(authCalls, 1);
      expect(t.chat.turns.last.status, ChatTurnStatus.failed);
      expect(t.chat.turns.last.errorKind, LlmErrorKind.auth);
      expect(t.chat.phase, ChatPhase.error);

      await t.chat.retry();
      expect(t.chat.turns.where((x) => !x.isUser).single.text, 'Now it works.');
      expect(t.requests[1].map((m) => m['role']), ['system', 'user']);
    });

    test('a question that never got an answer is not sent twice over', () async {
      final t = build([
        () => http.StreamedResponse(Stream.value(utf8.encode('down')), 503),
        () => http.StreamedResponse(Stream.value(utf8.encode('down')), 503),
        () => http.StreamedResponse(Stream.value(utf8.encode('down')), 503),
        () => ok('Answer.'),
      ]);
      await t.chat.send('first question');
      expect(t.chat.turns.last.note, contains('Desktop AI is unavailable'));
      await t.chat.send('second question');
      final last = t.requests.last;
      expect(last.map((m) => m['role']), ['system', 'user']);
      expect(last.last['content'], 'second question');
    });

    test('only the most recent image is re-sent', () async {
      final t = build([() => ok('A cat.'), () => ok('A dog.'), () => ok('Yes.')]);
      final jpeg = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0]);
      await t.chat.send('', image: jpeg, imageMime: 'image/jpeg');
      expect(t.requests[0].last['content'][0]['text'],
          AiChatController.defaultImageQuestion);
      expect(t.requests[0].last['content'][1]['type'], 'image_url');

      await t.chat.send('And this one?', image: jpeg, imageMime: 'image/jpeg');
      await t.chat.send('Are they friends?');
      final users = t.requests[2].where((m) => m['role'] == 'user').toList();
      expect(users[0]['content'], isA<String>());
      expect(users[1]['content'], isA<List>());
      expect(users[2]['content'], 'Are they friends?');
    });

    test('long histories are trimmed from the oldest end', () async {
      final t = build([for (var i = 0; i < 4; i++) () => ok('a' * 400)]);
      final chat = AiChatController(
        historyCharBudget: 1000,
        loadConfig: () async => _config,
        loadEngine: () async => LlmEngine.custom,
        clientFactory: (config) => OpenAiCompatClient(config,
            clientFactory: () => MockClient.streaming((request, _) async {
                  t.requests.add(
                      (jsonDecode((request as http.Request).body) as Map)['messages'] as List);
                  return ok('a' * 400);
                })),
      );
      for (var i = 0; i < 4; i++) {
        await chat.send('question $i ${'q' * 300}');
      }
      final last = t.requests.last;
      expect(last.first['role'], 'user');
      expect(last.last['content'], startsWith('question 3'));
      expect(last.length, lessThan(7), reason: 'older turns were dropped');
    });
  });
}
