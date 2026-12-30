import 'package:flutter/foundation.dart';

import '../../data/services/llm_settings.dart';
import '../../data/services/openai_compat_client.dart';

/// Where a generation is, for the status line under the conversation.
enum ChatPhase {
  idle,
  connecting,
  waiting,
  receiving,
  completed,
  cancelled,
  error,
}

/// How one turn ended.
enum ChatTurnStatus {
  /// A finished turn.
  done,

  /// The answer is still arriving.
  streaming,

  /// Part of an answer arrived, then it stopped (Stop, or a lost connection).
  interrupted,

  /// Stopped before any answer text arrived.
  cancelled,

  /// The answer ran into the token limit.
  truncated,

  /// No answer; [ChatTurn.note] says why.
  failed,
}

class ChatTurn {
  final int id;
  final bool isUser;
  final DateTime timestamp;
  final Uint8List? image;
  final String? imageMime;

  /// Shown in the conversation but never sent to the model (the greeting).
  final bool local;

  String text;
  ChatTurnStatus status;

  /// Why the turn is not [ChatTurnStatus.done], in words for the user.
  String? note;
  LlmErrorKind? errorKind;

  ChatTurn({
    required this.id,
    required this.isUser,
    required this.text,
    required this.timestamp,
    this.image,
    this.imageMime,
    this.local = false,
    this.status = ChatTurnStatus.done,
    this.note,
    this.errorKind,
  });

  bool get hasImage => image != null && imageMime != null;
}

/// One conversation with the AI: its turns, the request in flight, and the
/// rules around it.
///
/// - One generation at a time. A second [send] while one is running is
///   ignored, so a double tap or a rebuilt screen cannot submit twice.
/// - The service is stateless, so every request carries the conversation so
///   far, trimmed to [historyCharBudget] so there is room for the answer.
/// - Stopping keeps whatever arrived and marks it interrupted. Nothing is
///   restarted on its own once part of an answer is on screen: [retry] and
///   [continueAnswer] are the user's choice.
class AiChatController extends ChangeNotifier {
  AiChatController({
    Future<LlmConfig> Function()? loadConfig,
    Future<LlmEngine> Function()? loadEngine,
    OpenAiCompatClient Function(LlmConfig config)? clientFactory,
    Future<String> Function(String question, String context)? cloudOneShot,
    this.historyCharBudget = 24000,
  })  : _loadConfig = loadConfig ?? LlmSettings.load,
        _loadEngine = loadEngine ?? LlmSettings.engine,
        _clientFactory = clientFactory ?? OpenAiCompatClient.new,
        _cloudOneShot = cloudOneShot;

  static const textMaxTokens = 2048;
  static const imageMaxTokens = 1024;
  static const defaultImageQuestion = 'What is in this image?';
  static const continuePrompt =
      'Continue exactly where you stopped. Do not repeat what you already wrote.';

  final Future<LlmConfig> Function() _loadConfig;
  final Future<LlmEngine> Function() _loadEngine;
  final OpenAiCompatClient Function(LlmConfig) _clientFactory;
  final Future<String> Function(String question, String context)? _cloudOneShot;

  /// Roughly how many characters of conversation to send with a request.
  final int historyCharBudget;

  /// The system prompt (persona and the user's financial summary).
  String systemPrompt = '';

  /// The financial summary on its own, for the single-prompt cloud path.
  String contextSummary = '';

  /// Overrides the stored reasoning effort for this conversation.
  String? reasoningEffort;

  final List<ChatTurn> turns = [];
  ChatPhase phase = ChatPhase.idle;

  bool _busy = false;
  bool _disposed = false;
  LlmCancelToken? _cancel;
  int _nextId = 0;

  bool get isBusy => _busy;

  /// The assistant turn that Retry / Continue would act on, if any.
  ChatTurn? get lastAnswer {
    for (final t in turns.reversed) {
      if (t.local) continue;
      return t.isUser ? null : t;
    }
    return null;
  }

  bool get canRetry {
    final a = lastAnswer;
    return !_busy && a != null && a.status != ChatTurnStatus.done;
  }

  bool get canContinue {
    final a = lastAnswer;
    return !_busy &&
        a != null &&
        a.text.trim().isNotEmpty &&
        (a.status == ChatTurnStatus.interrupted ||
            a.status == ChatTurnStatus.truncated);
  }

  void addLocal(String text) {
    turns.add(ChatTurn(
      id: _nextId++,
      isUser: false,
      text: text,
      timestamp: DateTime.now(),
      local: true,
    ));
    _notify();
  }

  /// Start over. Any request in flight is cancelled.
  void reset() {
    _cancel?.cancel();
    turns.clear();
    phase = ChatPhase.idle;
    _notify();
  }

  /// Send a message. Returns false when it was not sent: empty, or a
  /// generation is already running.
  Future<bool> send(String text, {Uint8List? image, String? imageMime}) async {
    if (_busy) return false;
    var message = text.trim();
    final withImage = image != null && imageMime != null;
    if (message.isEmpty && !withImage) return false;
    if (message.isEmpty) message = defaultImageQuestion;

    // Claimed before the first await: nothing can slip in between.
    _busy = true;
    turns.add(ChatTurn(
      id: _nextId++,
      isUser: true,
      text: message,
      timestamp: DateTime.now(),
      image: withImage ? image : null,
      imageMime: withImage ? imageMime : null,
    ));
    await _generate();
    return true;
  }

  /// Abort the request in flight. What already arrived stays on screen.
  void stop() => _cancel?.cancel();

  /// Throw away the unfinished answer and ask again.
  Future<void> retry() async {
    if (!canRetry) return;
    _busy = true;
    turns.remove(lastAnswer);
    await _generate();
  }

  /// Ask the model to carry on from an interrupted or truncated answer.
  Future<void> continueAnswer() async {
    if (!canContinue) return;
    _busy = true;
    await _generate(continuing: true);
  }

  Future<void> _generate({bool continuing = false}) async {
    final cancel = LlmCancelToken();
    _cancel = cancel;

    final ChatTurn answer;
    if (continuing) {
      answer = lastAnswer!
        ..status = ChatTurnStatus.streaming
        ..note = null;
    } else {
      answer = ChatTurn(
        id: _nextId++,
        isUser: false,
        text: '',
        timestamp: DateTime.now(),
        status: ChatTurnStatus.streaming,
      );
      turns.add(answer);
    }
    phase = ChatPhase.connecting;
    _notify();

    try {
      final engine = await _loadEngine();
      if (engine == LlmEngine.gemini && _cloudOneShot != null) {
        await _generateViaCloud(answer, cancel);
        return;
      }

      final config = await _loadConfig();
      final effort = reasoningEffort ?? config.reasoningEffort;
      final lastUser = turns.lastWhere((t) => t.isUser && !t.local);
      // More reasoning draws on the same token limit as the answer.
      final extra = _reasoningExtra(effort);
      String? finish;

      await for (final event in _clientFactory(config).stream(
        messages: buildMessages(continuing: continuing),
        maxTokens: (lastUser.hasImage ? imageMaxTokens : textMaxTokens) + extra,
        reasoningEffort: effort,
        cancel: cancel,
      )) {
        switch (event) {
          case LlmPhaseChanged(:final phase):
            this.phase = switch (phase) {
              LlmPhase.connecting => ChatPhase.connecting,
              LlmPhase.waiting => ChatPhase.waiting,
              LlmPhase.receiving => ChatPhase.receiving,
            };
          case LlmDelta(:final text):
            answer.text += text;
          case LlmDone(:final finishReason):
            finish = finishReason;
        }
        _notify();
      }

      if (answer.text.trim().isEmpty) {
        answer
          ..status = ChatTurnStatus.failed
          ..errorKind = LlmErrorKind.emptyAnswer
          ..note = finish == 'length'
              ? 'The AI reached its token limit before writing an answer. '
                  'Try a lower reasoning effort.'
              : 'The AI returned an empty answer.';
        phase = ChatPhase.error;
      } else if (finish == 'length') {
        answer
          ..status = ChatTurnStatus.truncated
          ..note = 'Reached the token limit.';
        phase = ChatPhase.completed;
      } else {
        answer.status = ChatTurnStatus.done;
        phase = ChatPhase.completed;
      }
    } on LlmException catch (e) {
      _fail(answer, cancel, e);
    } catch (_) {
      _fail(
        answer,
        cancel,
        const LlmException(
            LlmErrorKind.malformed, 'Something went wrong talking to the AI.'),
      );
    } finally {
      _busy = false;
      if (identical(_cancel, cancel)) _cancel = null;
      _notify();
    }
  }

  /// The cloud engine answers in one piece and takes a single prompt, so the
  /// recent conversation is folded into the question.
  Future<void> _generateViaCloud(ChatTurn answer, LlmCancelToken cancel) async {
    phase = ChatPhase.waiting;
    _notify();
    try {
      final text = await _cloudOneShot!(_transcriptForOneShot(), contextSummary);
      if (cancel.isCancelled) {
        answer.status = ChatTurnStatus.cancelled;
        answer.note = 'Stopped by you.';
        phase = ChatPhase.cancelled;
      } else {
        answer
          ..text = text
          ..status = ChatTurnStatus.done;
        phase = ChatPhase.completed;
      }
    } catch (e) {
      if (cancel.isCancelled) {
        answer.status = ChatTurnStatus.cancelled;
        answer.note = 'Stopped by you.';
        phase = ChatPhase.cancelled;
      } else {
        answer
          ..status = ChatTurnStatus.failed
          ..note = 'The AI could not answer. Check AI settings and try again.';
        phase = ChatPhase.error;
      }
    }
  }

  void _fail(
    ChatTurn answer,
    LlmCancelToken cancel,
    LlmException e,
  ) {
    final stopped = cancel.isCancelled || e.kind == LlmErrorKind.cancelled;
    final hasText = answer.text.trim().isNotEmpty;
    if (stopped) {
      answer
        ..status = hasText ? ChatTurnStatus.interrupted : ChatTurnStatus.cancelled
        ..note = 'Stopped by you.';
      phase = ChatPhase.cancelled;
    } else if (hasText) {
      // Keep what arrived. Whether to ask again is the user's call.
      answer
        ..status = ChatTurnStatus.interrupted
        ..errorKind = e.kind
        ..note = e.userMessage;
      phase = ChatPhase.error;
    } else {
      answer
        ..status = ChatTurnStatus.failed
        ..errorKind = e.kind
        ..note = e.toString();
      phase = ChatPhase.error;
    }
  }

  static int _reasoningExtra(String effort) => switch (effort) {
        'medium' => 1024,
        'high' => 3072,
        'xhigh' => 7168,
        _ => 0,
      };

  /// The turns worth sending: no greeting, no empty or failed answers, and no
  /// earlier question that never got an answer (two user messages in a row
  /// are rejected by some chat templates, and it adds nothing).
  List<ChatTurn> _sendable() {
    final kept = <ChatTurn>[];
    for (final t in turns) {
      if (t.local) continue;
      if (!t.isUser && t.text.trim().isEmpty) continue;
      if (!t.isUser && t.status == ChatTurnStatus.failed) continue;
      if (t.isUser && kept.isNotEmpty && kept.last.isUser) kept.removeLast();
      kept.add(t);
    }
    return kept;
  }

  /// The `messages` array for the next request.
  @visibleForTesting
  List<Map<String, dynamic>> buildMessages({bool continuing = false}) {
    final sendable = _sendable();

    // Newest first until the budget is spent; the newest turn always goes.
    var used = 0;
    var from = sendable.length;
    for (var i = sendable.length - 1; i >= 0; i--) {
      used += sendable[i].text.length;
      if (i < sendable.length - 1 && used > historyCharBudget) break;
      from = i;
    }
    var window = sendable.sublist(from);
    // A conversation must open on the user's side.
    while (window.isNotEmpty && !window.first.isUser) {
      window = window.sublist(1);
    }

    // Only the most recent image is re-sent: every image costs context and
    // upload time on each request.
    final imageTurn = window.lastWhere((t) => t.hasImage,
        orElse: () => ChatTurn(
            id: -1, isUser: true, text: '', timestamp: DateTime(0)));

    final out = <Map<String, dynamic>>[
      if (systemPrompt.trim().isNotEmpty) OpenAiCompatClient.system(systemPrompt),
    ];
    for (final t in window) {
      if (!t.isUser) {
        out.add(OpenAiCompatClient.assistant(t.text));
      } else if (t.hasImage && identical(t, imageTurn)) {
        out.add(OpenAiCompatClient.userWithImage(t.text, t.image!, t.imageMime!));
      } else if (t.hasImage) {
        out.add(OpenAiCompatClient.user('${t.text}\n[An image was attached here.]'));
      } else {
        out.add(OpenAiCompatClient.user(t.text));
      }
    }
    if (continuing) out.add(OpenAiCompatClient.user(continuePrompt));
    return out;
  }

  String _transcriptForOneShot() {
    final sendable = _sendable();
    if (sendable.length <= 1) return sendable.isEmpty ? '' : sendable.last.text;
    final recent = sendable.length > 7
        ? sendable.sublist(sendable.length - 7)
        : sendable;
    final earlier = recent.sublist(0, recent.length - 1);
    final buffer = StringBuffer('Conversation so far:\n');
    for (final t in earlier) {
      buffer.writeln('${t.isUser ? 'User' : 'Assistant'}: ${t.text}');
    }
    buffer.write('\nNew question: ${recent.last.text}');
    return buffer.toString();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _cancel?.cancel();
    super.dispose();
  }
}
