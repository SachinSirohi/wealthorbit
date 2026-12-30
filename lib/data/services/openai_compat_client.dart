import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../../core/sse_parser.dart';
import 'llm_settings.dart';

/// Why a request failed, in terms the UI can act on.
enum LlmErrorKind {
  notConfigured,
  invalidRequest, // 400
  auth, // 401
  denied, // 403, including a Cloudflare page
  notFound, // 404
  tooLarge, // 413
  busy, // 429
  unavailable, // 5xx, or an error event inside a stream
  offline, // could not connect at all
  timeout,
  cancelled,
  interrupted, // the stream ended before the answer did
  emptyAnswer,
  malformed,
}

/// A failed request. [userMessage] is safe to show: it never contains a key,
/// a header, a stack trace or raw server internals. [detail] is the server's
/// own short explanation when it gave one, with anything key-shaped removed.
class LlmException implements Exception {
  final LlmErrorKind kind;
  final String userMessage;
  final int? statusCode;
  final Duration? retryAfter;
  final String? detail;

  const LlmException(
    this.kind,
    this.userMessage, {
    this.statusCode,
    this.retryAfter,
    this.detail,
  });

  /// Worth one more automatic attempt. Authentication and request errors
  /// fail identically every time, so they are never retried.
  bool get isTransient =>
      kind == LlmErrorKind.busy || kind == LlmErrorKind.unavailable;

  @override
  String toString() => detail == null || detail!.isEmpty
      ? userMessage
      : '$userMessage ($detail)';
}

/// Lets the UI abort a request that is still connecting or still streaming.
class LlmCancelToken {
  bool _cancelled = false;
  void Function()? _abort;

  bool get isCancelled => _cancelled;

  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _abort?.call();
  }
}

enum LlmPhase { connecting, waiting, receiving }

/// What a streaming request reports as it goes.
sealed class LlmStreamEvent {
  const LlmStreamEvent();
}

class LlmPhaseChanged extends LlmStreamEvent {
  final LlmPhase phase;
  const LlmPhaseChanged(this.phase);
}

/// A piece of the visible answer.
class LlmDelta extends LlmStreamEvent {
  final String text;
  const LlmDelta(this.text);
}

/// The answer is complete. `length` means it stopped at the token limit.
class LlmDone extends LlmStreamEvent {
  final String? finishReason;
  const LlmDone(this.finishReason);
  bool get hitTokenLimit => finishReason == 'length';
}

class LlmResult {
  final String content;
  final String? finishReason;
  const LlmResult(this.content, this.finishReason);
  bool get hitTokenLimit => finishReason == 'length';
}

/// Client for an OpenAI-compatible Chat Completions service.
///
/// Speaks only `/chat/completions` and `/models`. The answer is read from
/// `choices[0].message.content` (or `delta.content` when streaming);
/// `reasoning_content` is never shown or returned.
class OpenAiCompatClient {
  static const connectTimeout = Duration(seconds: 15);
  static const streamIdleTimeout = Duration(seconds: 60);
  static const interactiveTimeout = Duration(minutes: 10);
  static const maxRetryWait = Duration(seconds: 30);

  final LlmConfig config;
  final http.Client Function() _newClient;
  final Future<void> Function(Duration) _sleep;

  OpenAiCompatClient(
    this.config, {
    http.Client Function()? clientFactory,
    Future<void> Function(Duration)? sleep,
  })  : _newClient = clientFactory ?? _defaultClient,
        _sleep = sleep ?? ((d) => Future<void>.delayed(d));

  static http.Client _defaultClient() =>
      IOClient(HttpClient()..connectionTimeout = connectTimeout);

  // ── Message helpers ───────────────────────────────────────────────────────

  static Map<String, dynamic> system(String text) =>
      {'role': 'system', 'content': text};
  static Map<String, dynamic> user(String text) =>
      {'role': 'user', 'content': text};
  static Map<String, dynamic> assistant(String text) =>
      {'role': 'assistant', 'content': text};

  /// A user turn carrying one image as a data URL.
  static Map<String, dynamic> userWithImage(
    String text,
    Uint8List imageBytes,
    String mimeType,
  ) =>
      {
        'role': 'user',
        'content': [
          {'type': 'text', 'text': text},
          {
            'type': 'image_url',
            'image_url': {
              'url': 'data:$mimeType;base64,${base64Encode(imageBytes)}',
            },
          },
        ],
      };

  // ── Non-streaming ─────────────────────────────────────────────────────────

  /// One ordinary JSON request. Transient failures (busy, backend
  /// unavailable) are retried a bounded number of times, honouring
  /// `Retry-After`.
  Future<LlmResult> complete({
    required List<Map<String, dynamic>> messages,
    int maxTokens = 2048,
    double temperature = 1.0,
    double topP = 0.95,
    String? reasoningEffort,
    Duration timeout = const Duration(minutes: 2),
    int maxRetries = 2,
    LlmCancelToken? cancel,
  }) async {
    _requireConfigured();
    final body = _body(
      messages: messages,
      maxTokens: maxTokens,
      temperature: temperature,
      topP: topP,
      reasoningEffort: reasoningEffort,
      stream: false,
    );
    LlmException? last;
    for (var attempt = 0;; attempt++) {
      if (cancel?.isCancelled ?? false) throw _cancelled();
      if (attempt > 0) await _sleep(_backoff(attempt, last?.retryAfter));
      try {
        return await _completeOnce(body, timeout, cancel);
      } on LlmException catch (e) {
        if (!e.isTransient || attempt >= maxRetries) rethrow;
        last = e;
      }
    }
  }

  Future<LlmResult> _completeOnce(
    Map<String, dynamic> body,
    Duration timeout,
    LlmCancelToken? cancel,
  ) async {
    final client = _newClient();
    cancel?._abort = client.close;
    try {
      final http.Response response;
      try {
        response = await client
            .post(config.chatUri, headers: _headers(), body: json.encode(body))
            .timeout(timeout);
      } on TimeoutException {
        throw _timedOut();
      } catch (e) {
        throw _transportFailure(e, cancel);
      }
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw _httpFailure(
            response.statusCode, utf8.decode(response.bodyBytes, allowMalformed: true), response.headers);
      }
      return _readCompletion(utf8.decode(response.bodyBytes, allowMalformed: true));
    } finally {
      cancel?._abort = null;
      client.close();
    }
  }

  LlmResult _readCompletion(String responseBody) {
    final Object? decoded;
    try {
      decoded = json.decode(responseBody);
    } catch (_) {
      throw const LlmException(
          LlmErrorKind.malformed, 'The AI sent a reply this app could not read.');
    }
    if (decoded is! Map) {
      throw const LlmException(
          LlmErrorKind.malformed, 'The AI sent a reply this app could not read.');
    }
    if (decoded['error'] != null) throw _errorEvent(decoded['error']);

    final choices = decoded['choices'];
    if (choices is! List || choices.isEmpty || choices.first is! Map) {
      throw const LlmException(
          LlmErrorKind.emptyAnswer, 'The AI returned no answer.');
    }
    final first = choices.first as Map;
    final message = first['message'];
    final finish = first['finish_reason']?.toString();
    final content = message is Map ? _contentText(message['content']) : '';
    if (content.trim().isEmpty) {
      // An empty answer is its own condition, not a cue to show the model's
      // private reasoning instead.
      if (message is Map && message['tool_calls'] != null) {
        throw const LlmException(LlmErrorKind.emptyAnswer,
            'The AI asked to use a tool, which this app does not offer.');
      }
      if (finish == 'length') {
        throw const LlmException(
            LlmErrorKind.emptyAnswer,
            'The AI reached its token limit before writing an answer. '
            'Try a lower reasoning effort.');
      }
      throw const LlmException(
          LlmErrorKind.emptyAnswer, 'The AI returned an empty answer.');
    }
    return LlmResult(content, finish);
  }

  // ── Streaming ─────────────────────────────────────────────────────────────

  /// A streaming request. Emits phase changes, then answer text as it
  /// arrives, then [LlmDone]. A failure is thrown as an [LlmException].
  ///
  /// A transient failure is retried only while no answer text has been
  /// emitted: once part of an answer is on screen, restarting it is the
  /// user's decision.
  Stream<LlmStreamEvent> stream({
    required List<Map<String, dynamic>> messages,
    int maxTokens = 2048,
    double temperature = 1.0,
    double topP = 0.95,
    String? reasoningEffort,
    Duration idleTimeout = streamIdleTimeout,
    Duration overallTimeout = interactiveTimeout,
    int maxRetries = 2,
    LlmCancelToken? cancel,
  }) async* {
    _requireConfigured();
    final body = json.encode(_body(
      messages: messages,
      maxTokens: maxTokens,
      temperature: temperature,
      topP: topP,
      reasoningEffort: reasoningEffort,
      stream: true,
    ));
    final deadline = DateTime.now().add(overallTimeout);
    var emittedText = false;
    LlmException? last;

    for (var attempt = 0;; attempt++) {
      if (cancel?.isCancelled ?? false) throw _cancelled();
      if (attempt > 0) await _sleep(_backoff(attempt, last?.retryAfter));
      yield const LlmPhaseChanged(LlmPhase.connecting);

      final client = _newClient();
      cancel?._abort = client.close;
      try {
        final request = http.Request('POST', config.chatUri)
          ..headers.addAll(_headers())
          ..headers['Accept'] = 'text/event-stream'
          ..body = body;

        final http.StreamedResponse response;
        try {
          response = await client.send(request).timeout(idleTimeout);
        } on TimeoutException {
          throw _timedOut();
        } catch (e) {
          throw _transportFailure(e, cancel);
        }

        if (response.statusCode < 200 || response.statusCode >= 300) {
          final text = await _readLimited(response.stream);
          throw _httpFailure(response.statusCode, text, response.headers);
        }

        final contentType = response.headers['content-type'] ?? '';
        if (contentType.contains('application/json')) {
          // The server answered in one piece (or with a JSON error) despite
          // being asked to stream.
          final result = _readCompletion(await _readLimited(response.stream, limit: 4 << 20));
          emittedText = true;
          yield const LlmPhaseChanged(LlmPhase.receiving);
          yield LlmDelta(result.content);
          yield LlmDone(result.finishReason);
          return;
        }

        yield const LlmPhaseChanged(LlmPhase.waiting);
        final parser = SseParser();
        String? finishReason;
        var sawDone = false;

        try {
          await for (final chunk in response.stream.timeout(idleTimeout)) {
            if (DateTime.now().isAfter(deadline)) throw _timedOut();
            for (final event in parser.add(chunk)) {
              final step = _readStreamEvent(event);
              if (step.done) sawDone = true;
              if (step.finishReason != null) finishReason = step.finishReason;
              if (step.text.isNotEmpty) {
                if (!emittedText) {
                  emittedText = true;
                  yield const LlmPhaseChanged(LlmPhase.receiving);
                }
                yield LlmDelta(step.text);
              }
            }
            if (sawDone) break;
          }
          if (!sawDone) {
            for (final event in parser.close()) {
              final step = _readStreamEvent(event);
              if (step.done) sawDone = true;
              if (step.finishReason != null) finishReason = step.finishReason;
              if (step.text.isNotEmpty) {
                if (!emittedText) {
                  emittedText = true;
                  yield const LlmPhaseChanged(LlmPhase.receiving);
                }
                yield LlmDelta(step.text);
              }
            }
          }
        } on TimeoutException {
          throw _timedOut();
        } on LlmException {
          rethrow;
        } catch (e) {
          throw _transportFailure(e, cancel, midStream: true);
        }

        if (!sawDone && finishReason == null) {
          throw const LlmException(LlmErrorKind.interrupted,
              'The connection closed before the answer was finished.');
        }
        yield LlmDone(finishReason);
        return;
      } on LlmException catch (e) {
        if (emittedText || !e.isTransient || attempt >= maxRetries) rethrow;
        last = e;
      } finally {
        cancel?._abort = null;
        client.close();
      }
    }
  }

  /// A streaming request collected into one answer. Used for long background
  /// work: the gateway's keepalive comments stop a proxy from cutting off a
  /// reply that takes minutes to start.
  Future<LlmResult> completeViaStream({
    required List<Map<String, dynamic>> messages,
    int maxTokens = 2048,
    double temperature = 1.0,
    double topP = 0.95,
    String? reasoningEffort,
    Duration timeout = interactiveTimeout,
    LlmCancelToken? cancel,
  }) async {
    final buffer = StringBuffer();
    String? finish;
    await for (final event in stream(
      messages: messages,
      maxTokens: maxTokens,
      temperature: temperature,
      topP: topP,
      reasoningEffort: reasoningEffort,
      overallTimeout: timeout,
      cancel: cancel,
    )) {
      if (event is LlmDelta) buffer.write(event.text);
      if (event is LlmDone) finish = event.finishReason;
    }
    final content = buffer.toString();
    if (content.trim().isEmpty) {
      throw LlmException(
        LlmErrorKind.emptyAnswer,
        finish == 'length'
            ? 'The AI reached its token limit before writing an answer. '
                'Try a lower reasoning effort.'
            : 'The AI returned an empty answer.',
      );
    }
    return LlmResult(content, finish);
  }

  ({String text, String? finishReason, bool done}) _readStreamEvent(SseEvent event) {
    final data = event.data.trim();
    if (data.isEmpty) return (text: '', finishReason: null, done: false);
    if (data == '[DONE]') return (text: '', finishReason: null, done: true);

    final Object? decoded;
    try {
      decoded = json.decode(data);
    } catch (_) {
      // One unreadable event is not worth abandoning the answer for.
      return (text: '', finishReason: null, done: false);
    }
    if (decoded is! Map) return (text: '', finishReason: null, done: false);

    // A 200 response can still carry an error as an event.
    if (decoded['error'] != null) throw _errorEvent(decoded['error']);

    final choices = decoded['choices'];
    if (choices is! List || choices.isEmpty) {
      return (text: '', finishReason: null, done: false);
    }
    final text = StringBuffer();
    String? finish;
    for (final choice in choices) {
      if (choice is! Map) continue;
      final delta = choice['delta'];
      // Role-only deltas, reasoning and tool-call fragments carry no
      // `content` and are skipped.
      if (delta is Map) text.write(_contentText(delta['content']));
      final reason = choice['finish_reason'];
      if (reason != null) finish = reason.toString();
    }
    return (text: text.toString(), finishReason: finish, done: false);
  }

  // ── Discovery and connection test ─────────────────────────────────────────

  /// Model ids the service lists. Listing proves the key and address, not
  /// that a model is loaded — [testConnection] does that.
  Future<List<String>> listModels({Duration timeout = const Duration(seconds: 30)}) async {
    _requireConfigured();
    final client = _newClient();
    try {
      final http.Response response;
      try {
        response = await client.get(config.modelsUri, headers: _headers()).timeout(timeout);
      } on TimeoutException {
        throw _timedOut();
      } catch (e) {
        throw _transportFailure(e, null);
      }
      final text = utf8.decode(response.bodyBytes, allowMalformed: true);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw _httpFailure(response.statusCode, text, response.headers);
      }
      final Object? decoded;
      try {
        decoded = json.decode(text);
      } catch (_) {
        throw const LlmException(
            LlmErrorKind.malformed, 'The model list could not be read.');
      }
      final data = decoded is Map ? decoded['data'] : decoded;
      if (data is! List) return const [];
      return [
        for (final m in data)
          if (m is Map && m['id'] != null) m['id'].toString() else if (m is String) m,
      ];
    } finally {
      client.close();
    }
  }

  /// A small real completion: proves the address, the key, and that the
  /// model is loaded and answering. No retries — the point is to report what
  /// happens right now.
  Future<LlmResult> testConnection() => complete(
        messages: [user('Reply with the single word PONG.')],
        maxTokens: 512,
        temperature: 0,
        reasoningEffort: 'low',
        timeout: const Duration(seconds: 90),
        maxRetries: 0,
      );

  // ── Internals ─────────────────────────────────────────────────────────────

  void _requireConfigured() {
    if (!config.hasKey) {
      throw const LlmException(LlmErrorKind.notConfigured,
          'No AI key is set. Add it under AI settings.');
    }
    final problem = LlmSettings.validateBaseUrl(config.baseUrl);
    if (problem != null) {
      throw LlmException(LlmErrorKind.notConfigured, problem);
    }
  }

  Map<String, String> _headers() => {
        'Authorization': 'Bearer ${config.apiKey}',
        'Content-Type': 'application/json',
      };

  Map<String, dynamic> _body({
    required List<Map<String, dynamic>> messages,
    required int maxTokens,
    required double temperature,
    required double topP,
    required String? reasoningEffort,
    required bool stream,
  }) =>
      {
        'model': config.model,
        'messages': messages,
        'reasoning_effort': reasoningEffort ?? config.reasoningEffort,
        'max_tokens': maxTokens,
        'temperature': temperature,
        'top_p': topP,
        'stream': stream,
      };

  /// Text of a `content` field, which is a string or a list of typed parts.
  static String _contentText(Object? content) {
    if (content is String) return content;
    if (content is List) {
      final out = StringBuffer();
      for (final part in content) {
        if (part is Map && part['type'] == 'text' && part['text'] is String) {
          out.write(part['text']);
        }
      }
      return out.toString();
    }
    return '';
  }

  static Duration _backoff(int attempt, Duration? retryAfter) {
    if (retryAfter != null) {
      return retryAfter > maxRetryWait ? maxRetryWait : retryAfter;
    }
    return Duration(seconds: attempt == 1 ? 2 : 6);
  }

  static Future<String> _readLimited(Stream<List<int>> stream, {int limit = 64 << 10}) async {
    final bytes = BytesBuilder(copy: false);
    try {
      await for (final chunk in stream.timeout(const Duration(seconds: 20))) {
        bytes.add(chunk);
        if (bytes.length >= limit) break;
      }
    } catch (_) {
      // Whatever arrived is enough to explain the failure.
    }
    return utf8.decode(bytes.takeBytes(), allowMalformed: true);
  }

  LlmException _cancelled() =>
      const LlmException(LlmErrorKind.cancelled, 'Stopped.');

  LlmException _timedOut() => const LlmException(
      LlmErrorKind.timeout, 'The AI took too long to respond.');

  LlmException _transportFailure(Object error, LlmCancelToken? cancel, {bool midStream = false}) {
    if (error is LlmException) return error;
    if (cancel?.isCancelled ?? false) return _cancelled();
    if (midStream) {
      return const LlmException(LlmErrorKind.interrupted,
          'The connection was lost before the answer was finished.');
    }
    if (error is HandshakeException || error is TlsException) {
      return const LlmException(LlmErrorKind.offline,
          'A secure connection to the AI could not be made.');
    }
    return const LlmException(
        LlmErrorKind.offline,
        'Desktop AI is unavailable. Check this phone\'s connection, and that '
        'the desktop and its tunnel are running.');
  }

  LlmException _httpFailure(int status, String body, Map<String, String> headers) {
    final detail = _serverMessage(body);
    final retryAfter = parseRetryAfter(headers['retry-after']);
    switch (status) {
      case 400:
      case 422:
        return LlmException(LlmErrorKind.invalidRequest,
            'The AI did not accept the request. Check the model ID.',
            statusCode: status, detail: detail);
      case 401:
        return LlmException(LlmErrorKind.auth,
            'The API key was rejected. Enter it again in AI settings.',
            statusCode: status);
      case 403:
        return LlmException(LlmErrorKind.denied,
            'Access to the AI was denied.',
            statusCode: status, detail: detail);
      case 404:
        return LlmException(LlmErrorKind.notFound,
            'The AI address or model was not found. Check the base URL and model ID.',
            statusCode: status, detail: detail);
      case 408:
        return LlmException(LlmErrorKind.timeout,
            'The AI took too long to respond.', statusCode: status);
      case 413:
        return LlmException(LlmErrorKind.tooLarge,
            'That is too large to send. Use a smaller image or a shorter message.',
            statusCode: status);
      case 429:
        return LlmException(LlmErrorKind.busy, 'AI is busy — please retry.',
            statusCode: status, retryAfter: retryAfter);
    }
    if (status >= 500) {
      return LlmException(LlmErrorKind.unavailable, 'Desktop AI is unavailable.',
          statusCode: status, retryAfter: retryAfter);
    }
    return LlmException(LlmErrorKind.invalidRequest,
        'The AI did not accept the request.',
        statusCode: status, detail: detail);
  }

  /// An `{"error": ...}` object, from a response body or a stream event.
  LlmException _errorEvent(Object? error) {
    String? message;
    String? type;
    if (error is Map) {
      message = error['message']?.toString();
      type = error['type']?.toString();
    } else if (error != null) {
      message = error.toString();
    }
    final lower = '${type ?? ''} ${message ?? ''}'.toLowerCase();
    if (lower.contains('auth') || lower.contains('api key')) {
      return const LlmException(LlmErrorKind.auth,
          'The API key was rejected. Enter it again in AI settings.');
    }
    if (lower.contains('busy') || lower.contains('rate') || lower.contains('queue')) {
      return const LlmException(LlmErrorKind.busy, 'AI is busy — please retry.');
    }
    return LlmException(LlmErrorKind.unavailable, 'Desktop AI is unavailable.',
        detail: message == null ? null : redact(_clip(message), key: config.apiKey));
  }

  /// The server's own short explanation, or null for HTML and other bodies
  /// that are not meant for a person (a Cloudflare page, a stack trace).
  String? _serverMessage(String body) {
    final text = body.trim();
    if (text.isEmpty || text.startsWith('<')) return null;
    try {
      final decoded = json.decode(text);
      if (decoded is Map) {
        final error = decoded['error'];
        final message = error is Map
            ? error['message']
            : (error ?? decoded['message'] ?? decoded['detail']);
        if (message != null) {
          return redact(_clip(message.toString()), key: config.apiKey);
        }
      }
    } catch (_) {
      // Not JSON: say nothing rather than echo an unknown body.
    }
    return null;
  }

  static String _clip(String s) {
    final one = s.replaceAll(RegExp(r'\s+'), ' ').trim();
    return one.length > 160 ? '${one.substring(0, 160)}…' : one;
  }

  /// Strip anything key-shaped from text that may reach a log or the screen.
  static String redact(String text, {String? key}) {
    var out = text;
    if (key != null && key.length >= 6) out = out.replaceAll(key, '‹key›');
    return out
        .replaceAll(RegExp(r'Bearer\s+\S+', caseSensitive: false), 'Bearer ‹key›')
        .replaceAll(RegExp(r'sk-[A-Za-z0-9._\-]{3,}'), '‹key›')
        .replaceAll(RegExp(r'AIza[0-9A-Za-z_\-]{10,}'), '‹key›');
  }

  /// `Retry-After` as either a number of seconds or an HTTP date.
  static Duration? parseRetryAfter(String? header, {DateTime? now}) {
    if (header == null || header.trim().isEmpty) return null;
    final seconds = double.tryParse(header.trim());
    if (seconds != null) {
      return seconds <= 0 ? Duration.zero : Duration(milliseconds: (seconds * 1000).round());
    }
    try {
      final when = HttpDate.parse(header.trim());
      final wait = when.difference(now ?? DateTime.now());
      return wait.isNegative ? Duration.zero : wait;
    } catch (_) {
      return null;
    }
  }
}
