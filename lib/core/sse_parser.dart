import 'dart:convert';

/// One complete Server-Sent Event: the `data:` lines of a block joined by
/// newlines, and its `event:` name if it had one.
class SseEvent {
  final String data;
  final String? event;
  const SseEvent(this.data, {this.event});

  @override
  String toString() => 'SseEvent(${event ?? 'message'}: $data)';
}

/// Incremental Server-Sent Events parser.
///
/// The network hands over arbitrary byte chunks: one chunk may hold several
/// events, and one event (or one multi-byte character, or a CRLF) may be
/// split across chunks. Feed every chunk to [add]; it returns the events that
/// became complete. Nothing is assumed about chunk boundaries.
///
/// Comment lines (`: keepalive`, `: connected`) are counted and dropped —
/// they are liveness signals, never answer text.
class SseParser {
  late final ByteConversionSink _bytes;
  String _pending = '';
  final List<String> _data = [];
  String? _event;
  bool _sawFirstChar = false;

  /// Comment lines seen so far. A caller can treat a rising count as proof
  /// the server is alive while the model is still working.
  int comments = 0;

  SseParser() {
    // The chunked decoder holds back an incomplete multi-byte sequence until
    // the rest of it arrives, so a character split across chunks is decoded
    // once, correctly.
    _bytes = const Utf8Decoder(allowMalformed: true)
        .startChunkedConversion(_Collector((s) => _pending += s));
  }

  /// Feed the next chunk of bytes; returns the events it completed.
  List<SseEvent> add(List<int> chunk) {
    _bytes.add(chunk);
    return _drain(flush: false);
  }

  /// The stream ended. Returns whatever was still buffered as a final event
  /// (some servers do not send the closing blank line).
  List<SseEvent> close() {
    _bytes.close();
    final out = _drain(flush: true);
    if (_pending.isNotEmpty) {
      _line(_pending, out);
      _pending = '';
    }
    _dispatch(out);
    return out;
  }

  List<SseEvent> _drain({required bool flush}) {
    final out = <SseEvent>[];
    final s = _pending;
    var start = 0;
    var i = 0;
    for (; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      if (c == 0x0A) {
        _line(s.substring(start, i), out);
        start = i + 1;
      } else if (c == 0x0D) {
        if (i + 1 < s.length) {
          _line(s.substring(start, i), out);
          if (s.codeUnitAt(i + 1) == 0x0A) i++;
          start = i + 1;
        } else if (flush) {
          _line(s.substring(start, i), out);
          start = i + 1;
        } else {
          // A lone CR at the end of a chunk: the LF of a CRLF may be the
          // first byte of the next one. Wait for it.
          break;
        }
      }
    }
    _pending = s.substring(start);
    return out;
  }

  void _line(String raw, List<SseEvent> out) {
    var line = raw;
    if (!_sawFirstChar && line.isNotEmpty) {
      _sawFirstChar = true;
      if (line.codeUnitAt(0) == 0xFEFF) line = line.substring(1);
    }
    if (line.isEmpty) {
      _dispatch(out);
      return;
    }
    if (line.startsWith(':')) {
      comments++;
      return;
    }
    final colon = line.indexOf(':');
    final field = colon < 0 ? line : line.substring(0, colon);
    var value = colon < 0 ? '' : line.substring(colon + 1);
    if (value.startsWith(' ')) value = value.substring(1);
    switch (field) {
      case 'data':
        _data.add(value);
      case 'event':
        _event = value;
      // `id` and `retry` are not used by this client.
    }
  }

  void _dispatch(List<SseEvent> out) {
    if (_data.isNotEmpty) {
      out.add(SseEvent(_data.join('\n'), event: _event));
    }
    _data.clear();
    _event = null;
  }
}

class _Collector implements Sink<String> {
  final void Function(String) _onData;
  _Collector(this._onData);

  @override
  void add(String data) => _onData(data);

  @override
  void close() {}
}
