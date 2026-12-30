import 'statement_date.dart';
import 'statement_validation.dart';

/// A financial account section, not an email sender or a whole PDF.
class StatementSection {
  final String key, name, kind, currency;
  final String? reference;
  bool activityProvided;
  double? opening, closing;
  DateTime? asOf;
  final List<Map<String, dynamic>> transactions = [];
  StatementSection({
    required this.key,
    required this.name,
    required this.kind,
    required this.currency,
    this.reference,
    this.opening,
    this.closing,
    this.asOf,
    this.activityProvided = true,
  });
  bool get isCard => kind == 'credit_card';
  bool get isSpace => kind == 'saving_space' || kind == 'fixed_saving_space';
}

class StatementDocument {
  final List<StatementSection> sections;
  final bool skipped;
  final String? reason;
  StatementDocument(this.sections, {this.skipped = false, this.reason});

  static bool isTaxInvoice(String text) =>
      RegExp(
        r'^\s*(?:\[PAGE \d+\]\s*)?TAX\s+INVOICE\b',
        caseSensitive: false,
      ).hasMatch(text) &&
      !RegExp(
        r'\bopening\s+balance\b|\bclosing\s+balance\b',
        caseSensitive: false,
      ).hasMatch(text);

  static StatementDocument merge(List<Map<String, dynamic>> chunks) {
    final sections = <String, StatementSection>{};
    final seenRows = <String, String>{};
    for (final chunk in chunks) {
      if (chunk['complete'] != true) {
        throw const FormatException(
          'Extraction incomplete; retry this page before importing.',
        );
      }
      final kind = chunk['document_kind'];
      if (['tax_invoice', 'advertisement', 'notification'].contains(kind)) {
        if (chunks.length == 1) {
          return StatementDocument(
            [],
            skipped: true,
            reason: 'Informational document, not an account statement.',
          );
        }
        continue;
      }
      final rawSections = chunk['accounts'];
      if (rawSections is! List) {
        throw const FormatException('Missing account sections.');
      }
      for (final raw in rawSections) {
        final a = Map<String, dynamic>.from(raw as Map);
        final rawReference = a['reference']
            ?.toString()
            .replaceAll(RegExp(r'\s+'), '')
            .toUpperCase();
        final reference =
            rawReference == null ||
                ['', 'NULL', 'UNKNOWN', 'N/A'].contains(rawReference)
            ? null
            : rawReference;
        final name = '${a['name'] ?? ''}'.trim();
        final accountKind = '${a['kind'] ?? ''}';
        final currency = '${a['currency'] ?? ''}'.trim().toUpperCase();
        if (![
              'bank',
              'credit_card',
              'saving_space',
              'fixed_saving_space',
            ].contains(accountKind) ||
            !RegExp(r'^[A-Z]{3}$').hasMatch(currency) ||
            name.isEmpty) {
          throw const FormatException(
            'Account type, name or currency is unclear; existing data preserved.',
          );
        }
        // Spaces can share the current account IBAN, so the printed space name is also part of their identity.
        final space = accountKind.contains('saving_space');
        final key =
            '$accountKind|$currency|${reference ?? ''}|${space || reference == null ? name.toLowerCase() : ''}';
        final section = sections.putIfAbsent(
          key,
          () => StatementSection(
            key: key,
            name: name,
            kind: accountKind,
            currency: currency,
            reference: reference,
            activityProvided: false,
          ),
        );
        if (a['activity'] != 'summary') section.activityProvided = true;
        void mergeBalance(
          String field,
          double? existing,
          void Function(double) save,
        ) {
          final value = (a[field] as num?)?.toDouble();
          if (value == null) return;
          if (!value.isFinite ||
              (existing != null && (existing - value).abs() > 0.01)) {
            throw FormatException('Conflicting $field balances for $name.');
          }
          save(value);
        }

        mergeBalance('opening', section.opening, (v) => section.opening = v);
        mergeBalance('closing', section.closing, (v) => section.closing = v);
        final date = StatementDate.parse('${a['asof'] ?? ''}');
        if (date != null) {
          if (section.asOf != null && section.asOf != date) {
            throw FormatException('Conflicting statement dates for $name.');
          }
          section.asOf = date;
        }
        final rows = a['transactions'];
        if (rows is! List) {
          throw const FormatException('Missing transaction list.');
        }
        if (a['activity'] == 'summary' && rows.isNotEmpty) {
          throw const FormatException(
            'Summary section unexpectedly contains transactions.',
          );
        }
        for (final rawRow in rows) {
          if (rawRow is! List || rawRow.length < 6 || rawRow[0] is! num) {
            throw const FormatException('Incomplete transaction evidence.');
          }
          final line = (rawRow[0] as num).toInt();
          if (line <= 0 || rawRow[0] != line) {
            throw const FormatException('Invalid source line.');
          }
          final direction = '${rawRow[4]}';
          if (!['income', 'expense', 'i', 'e'].contains(direction)) {
            throw const FormatException('Invalid transaction direction.');
          }
          final row = <String, dynamic>{
            'line': line,
            'date': rawRow[1],
            'description': rawRow[2],
            'amount': rawRow[3],
            'type': ['income', 'i'].contains(direction) ? 'income' : 'expense',
            'category_hint': rawRow[5],
            'currency': currency,
          };
          final evidence =
              '${row['date']}|${row['description']}|${row['amount']}|${row['type']}';
          final previous = seenRows['$line'];
          final ownedEvidence = '$key|$evidence';
          if (previous != null && previous != ownedEvidence) {
            throw const FormatException(
              'Conflicting extraction of one statement line.',
            );
          }
          if (previous == null) {
            section.transactions.add(row);
            seenRows['$line'] = ownedEvidence;
          }
        }
      }
    }
    for (final section in sections.values) {
      final error = validateStatementRows(
        section.transactions,
        currency: section.currency,
        isCard: section.isCard,
        opening: section.activityProvided ? section.opening : null,
        closing: section.closing,
        closingDate: section.asOf,
      );
      if (error != null) throw FormatException('${section.name}: $error');
    }
    return StatementDocument(sections.values.toList());
  }
}

class ExtractionDeferred implements Exception {
  final String message;
  const ExtractionDeferred(this.message);
  @override
  String toString() => message;
}
