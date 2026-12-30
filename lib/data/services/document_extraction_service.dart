import 'dart:async';
import 'dart:convert';
import '../../core/statement_document.dart';
import '../repositories/app_repository.dart';
import 'gemini_service.dart';

typedef DocumentCompletion =
    Future<Map<String, dynamic>> Function(String prompt, Duration timeout);

/// Bounded, resumable extraction with account identity and source-line evidence.
class DocumentExtractionService {
  final AppRepository repository;
  final DocumentCompletion complete;
  DocumentExtractionService(this.repository, {DocumentCompletion? complete})
    : complete = complete ?? GeminiService.extractDocumentChunk;

  static List<String> windows(String text, {int maxChars = 7000}) {
    if (maxChars < 100) {
      throw ArgumentError.value(maxChars, 'maxChars', 'Must be at least 100');
    }
    // Bound malformed PDFs that put an entire page on a single text line.
    final lines = text.split('\n').expand((line) sync* {
      final width = maxChars - 30;
      if (line.isEmpty) yield '';
      for (var offset = 0; offset < line.length; offset += width) {
        yield line.substring(offset, (offset + width).clamp(0, line.length));
      }
    }).toList();
    final result = <String>[];
    var current = StringBuffer();
    for (var i = 0; i < lines.length; i++) {
      final line = '${i + 1}: ${lines[i]}\n';
      if (current.length + line.length > maxChars && current.isNotEmpty) {
        result.add(current.toString());
        current = StringBuffer();
      }
      current.write(line);
    }
    if (current.isNotEmpty) result.add(current.toString());
    return result;
  }

  Future<StatementDocument> extract(
    String text, {
    required String documentId,
    DateTime? deadline,
    void Function(String)? onProgress,
  }) async {
    if (StatementDocument.isTaxInvoice(text)) {
      return StatementDocument(
        [],
        skipped: true,
        reason:
            'Tax invoice: no account balances or statement transactions imported.',
      );
    }
    final chunks = windows(text);
    final results = <Map<String, dynamic>>[];
    // A compact header catalogue carries section identity into continuation pages.
    final catalogue = text
        .split('\n')
        .where(
          (l) => RegExp(
            r'account|iban|saving|space|salary|statement|currency|balance|credit limit',
            caseSensitive: false,
          ).hasMatch(l),
        )
        .take(100)
        .join('\n');
    for (var i = 0; i < chunks.length; i++) {
      final cacheKey = 'extraction_v416_${documentId}_$i';
      final cached = await repository.getAppSetting(cacheKey);
      if (cached != null) {
        results.add(Map<String, dynamic>.from(jsonDecode(cached) as Map));
        continue;
      }
      final remaining =
          deadline?.difference(DateTime.now()) ?? const Duration(minutes: 5);
      if (remaining < const Duration(seconds: 35)) {
        throw ExtractionDeferred(
          'Paused at page/window ${i + 1}/${chunks.length}; saved progress will resume.',
        );
      }
      final timeout = remaining < const Duration(seconds: 135)
          ? remaining - const Duration(seconds: 15)
          : const Duration(seconds: 120);
      onProgress?.call('Reading section ${i + 1}/${chunks.length}');
      final prompt =
          '''Read this bank document window, keeping EACH account separate.
Return JSON only:
{"document_kind":"bank|credit_card|combined|tax_invoice|notification|unknown","complete":true,"accounts":[
{"reference":"printed account number/IBAN/card identifier or null","name":"exact account or Saving Space name","kind":"bank|credit_card|saving_space|fixed_saving_space","currency":"AED","opening":null,"closing":null,"asof":null,"activity":"transactions|summary","transactions":[[sourceLine,"YYYY-MM-DD","complete narration",100,"income|expense","category_hint"]]}]}
Rules:
- Wio may include salary/current accounts AND several named Saving Spaces. Never combine their rows, balances or currencies.
- Salary from an employer is income. Moving that salary to a Saving Space is an internal movement, not another salary or purchase. Keep the full source/destination narration.
- If an account appears only in a balances overview, use activity=summary with an empty transaction list. Do not pretend a summary is a complete activity ledger. Use activity=transactions for a section with transaction detail, even when it has no movements.
- Include every printed transaction, including interest and repeated identical purchases. SourceLine is the numbered FIRST line of that transaction, not an invented sequence number.
- Opening/closing must be explicitly stated ACCOUNT summary balances; never invoice totals, credit limits, transaction balances or a combined portfolio total. Use null when absent. asof is the actual statement closing date.
- A tax invoice is not a bank statement. Do not treat its total as a balance.
- For cards: positive opening/closing mean debt; a credit balance is negative. A transaction amount is positive; direction follows the statement debit/credit columns.
- A bank-account debit labelled credit-card payment, CC-number Autopay, SI-TAD, or card-bill payment is expense. The corresponding credit on the card statement is income direction. Never call either salary or external income.
- Only emit rows whose starting sourceLine is in THIS window. The catalogue and preceding context are identity aids, not extra transactions to repeat.
- A NO READABLE TEXT page may be scanned. Set complete=false unless it is clearly an intentionally blank page; never silently skip it.
- If a row or account cannot be read confidently, set complete=false. Do not guess or silently omit it.
- category_hint: salary, interest, refund, groceries, dining, shopping, transport, debt, savings, investments, other.
DOCUMENT CATALOGUE (may contain other account balances; only attribute a figure when its account is explicit):
$catalogue
PRECEDING CONTEXT (do not emit its rows):
${i == 0 ? '' : chunks[i - 1].split('\n').reversed.take(12).toList().reversed.join('\n')}
FOLLOWING CONTEXT (finish a row that starts in THIS window; do not emit rows starting here):
${i + 1 == chunks.length ? '' : chunks[i + 1].split('\n').take(12).join('\n')}
WINDOW ${i + 1}/${chunks.length}:
${chunks[i]}
''';
      Map<String, dynamic> parsed;
      try {
        parsed = await complete(prompt, timeout).timeout(timeout);
      } on TimeoutException {
        throw TimeoutException(
          'Extraction timed out; saved sections will resume on retry.',
        );
      }
      if (parsed['complete'] != true) {
        throw const FormatException(
          'The document window is incomplete or unreadable. Existing ledger preserved.',
        );
      }
      // Only syntactically valid account observations are cached. Full account
      // arithmetic is checked after all windows have been assembled.
      if (parsed['accounts'] is! List) {
        throw const FormatException('Missing account sections in extraction.');
      }
      final lineNumbers = RegExp(
        r'^(\d+):',
        multiLine: true,
      ).allMatches(chunks[i]).map((m) => int.parse(m[1]!)).toSet();
      for (final account in parsed['accounts'] as List) {
        if (account is! Map || account['transactions'] is! List) {
          throw const FormatException('Incomplete account section.');
        }
        for (final row in account['transactions'] as List) {
          if (row is! List || row.isEmpty || !lineNumbers.contains(row[0])) {
            throw const FormatException(
              'Transaction has no source line in this window. Retry extraction.',
            );
          }
        }
      }
      await repository.setAppSetting(cacheKey, jsonEncode(parsed));
      await repository.setAppSetting(
        'extraction_progress_$documentId',
        jsonEncode({'done': i + 1, 'total': chunks.length}),
      );
      results.add(parsed);
    }
    try {
      return StatementDocument.merge(results);
    } catch (_) {
      // Incorrect cached model output must not make Retry repeat forever.
      for (var i = 0; i < chunks.length; i++) {
        await repository.removeAppSetting('extraction_v416_${documentId}_$i');
      }
      rethrow;
    }
  }
}
