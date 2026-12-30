import 'dart:convert';
import 'package:cryptography/cryptography.dart';
import '../../core/statement_document.dart';
import 'document_extraction_service.dart';
import 'dart:io';
import 'package:path_provider/path_provider.dart';
import 'package:drift/drift.dart';
import 'package:flutter/foundation.dart';
import '../../core/statement_validation.dart';
import '../../core/transaction_semantics.dart';
import '../../core/statement_date.dart';
import '../../core/savings_space.dart';
import '../database/database.dart';
import '../repositories/app_repository.dart';
import 'gemini_service.dart';
import 'pdf_extraction_service.dart';
import 'secure_vault.dart';

/// Map a Gemini "category_hint" (e.g. "groceries") to a seeded category id
/// (e.g. "cat_groceries"). Returns null when the hint is unknown/"other".
String? mapCategoryHint(String? hint) {
  if (hint == null) return null;
  const known = {
    'housing', 'utilities', 'groceries', 'transport', 'insurance',
    'dining', 'leisure', 'travel', 'shopping', 'subscriptions',
    'investments', 'savings', 'debt',
    // income categories
    'salary', 'business', 'interest', 'refund', 'rent_income',
  };
  final key = hint.trim().toLowerCase();
  return known.contains(key) ? 'cat_$key' : null;
}

/// Brokers/demat senders whose statements carry HOLDINGS, not transactions.
bool isBrokerageSender(String text) {
  final s = text.toLowerCase();
  return RegExp(
    r'zerodha|groww|upstox|angelone|angel one|5paisa|icicidirect|hdfcsec|kotaksecurities|cdsl|nsdl|kfintech|cams(online|nps)?|npscra|protean|\bnps\b|\bdemat\b|reportsmailer',
  ).hasMatch(s);
}

/// Keyword fallback for income classification when the AI gives no hint.
String? incomeCategoryFromText(String text) {
  final s = text.toLowerCase();
  if (RegExp(r'salar|payroll|sal cr|wages|stipend').hasMatch(s)) {
    return 'cat_salary';
  }
  if (RegExp(r'interest|int\.cr|int cr|dividend').hasMatch(s)) {
    return 'cat_interest';
  }
  if (RegExp(r'refund|reversal|cashback|chargeback').hasMatch(s)) {
    return 'cat_refund';
  }
  if (RegExp(r'\brent\b').hasMatch(s)) return 'cat_rent_income';
  return null;
}

/// Shared pipeline for turning a statement PDF into transactions. Used by the
/// manual upload flow, the foreground "Sync Now" flow, and the scheduled
/// background task so they all behave identically.
class StatementProcessor {
  final AppRepository repository;
  StatementProcessor(this.repository);

  /// Ensure the statement LLM is configured and initialized.
  /// Returns null on success, or a user-facing error message.
  static Future<String?> ensureGeminiReady() async {
    await GeminiService.seedDefaultKey();
    if (!await SecureVault.hasAnyLlmKey()) {
      return 'Add an AI API key in Settings to extract statements.';
    }
    final ok = await GeminiService.initialize();
    return ok
        ? null
        : 'Could not initialize AI. Check your API key and connection.';
  }

  /// Open a statement PDF, trying passwords the user has already saved for
  /// other sources when the one on file does not work.
  ///
  /// A household usually protects every statement with the same one or two
  /// secrets. Without this, unlocking Zerodha did nothing for CDSL, NSDL or
  /// CAMS — each had to be typed separately, and until it was, every one of
  /// their statements failed. A password that works is written back to this
  /// source so the next sync uses it directly.
  Future<String?> _extractText({
    required Uint8List bytes,
    String? password,
    String? sourceId,
    String? senderEmail,
  }) async {
    try {
      return await PdfExtractionService.extractText(bytes, password: password);
    } catch (firstError) {
      final candidates = (await SecureVault.getKnownPdfPasswords())
          .where((p) => p != password)
          .toList();
      for (final candidate in candidates) {
        try {
          final text = await PdfExtractionService.extractText(
            bytes,
            password: candidate,
          );
          debugPrint('🔑 Opened with a password saved for another source');
          if (sourceId != null || senderEmail != null) {
            await SecureVault.setPdfPasswordForSource(
              sourceId: sourceId,
              senderEmail: senderEmail,
              password: candidate,
            );
          }
          return text;
        } catch (_) {
          // wrong password for this PDF — keep trying
        }
      }
      rethrow; // surface the original "needs a password" error
    }
  }

  /// Extract transactions from [bytes] and persist them against [accountId].
  /// Imported transactions are marked `pending` for reconciliation.
  ///
  /// Returns a [StatementImportResult]. A result with `imported == 0` always
  /// carries an `emptyReason` — callers must surface it instead of recording
  /// the statement as a silent success.
  static Future<String> documentFingerprint(Uint8List bytes) async =>
      (await Sha256().hash(
        bytes,
      )).bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  Future<StatementImportResult> processPdf({
    required Uint8List bytes,
    required String accountId,
    String? pdfPassword,
    String? statementId,
    String? sourceId,
    String? senderEmail,
    DateTime? statementDate,
    DateTime? deadline,
    void Function(String)? onProgress,
  }) async {
    final fingerprint = await documentFingerprint(bytes);
    // Content identity prevents different attachments/emails from superseding one another.
    final documentId = 'document_${accountId}_$fingerprint';
    final text = await _extractText(
      bytes: bytes,
      password: pdfPassword,
      sourceId: sourceId,
      senderEmail: senderEmail,
    );
    if (text == null || text.trim().isEmpty) {
      return const StatementImportResult(
        emptyReason:
            'The PDF has no readable text. A scanned document needs OCR or a text-based statement.',
      );
    }
    final account = await repository.getAccount(accountId);
    await _sampleStatementText(account?.name ?? accountId, text);
    final document = await DocumentExtractionService(repository).extract(
      text,
      documentId: documentId,
      deadline: deadline,
      onProgress: onProgress,
    );
    if (document.skipped) {
      return StatementImportResult(skipped: true, emptyReason: document.reason);
    }
    return importDocument(
      document,
      accountId: accountId,
      documentId: documentId,
      parentStatementId: statementId,
    );
  }

  /// Public, I/O-free extraction boundary for tests and validated document observations.
  Future<StatementImportResult> importDocument(
    StatementDocument document, {
    required String accountId,
    required String documentId,
    String? parentStatementId,
  }) async {
    if (document.sections.isEmpty) {
      return const StatementImportResult(
        emptyReason: 'No readable account sections were found.',
      );
    }
    // Validate all sections before creating accounts or replacing previous data.
    for (final section in document.sections) {
      final error = validateStatementRows(
        section.transactions,
        currency: section.currency,
        isCard: section.isCard,
        opening: section.activityProvided ? section.opening : null,
        closing: section.closing,
        closingDate: section.asOf,
      );
      if (error != null) throw FormatException(error);
    }
    return repository.atomicImport(() async {
      final accounts = <String, Account>{};
      final primary = document.sections.where((s) => !s.isSpace).firstOrNull;
      for (final section in document.sections) {
        accounts[section.key] = await repository.resolveDocumentAccount(
          mappedAccountId: accountId,
          name: section.name,
          kind: section.kind,
          currency: section.currency,
          reference: section.reference,
          primary: section == primary,
        );
      }
      await repository.supersedeStatementTransactions(documentId);
      int count = 0, duplicates = 0, balances = 0;
      for (final section in document.sections) {
        final account = accounts[section.key]!;
        final rate = (await repository.getCurrency(
          section.currency,
        ))!.rateToBase;
        final occurrences = <String, int>{};
        for (final tx in section.transactions) {
          final date = StatementDate.parse('${tx['date']}')!;
          final amount = (tx['amount'] as num).toDouble();
          final description = '${tx['description'] ?? ''}';
          var type = '${tx['type']}';
          final hint = '${tx['category_hint'] ?? ''}';
          final potMove = SavingsSpace.detect(description);
          final interest =
              RegExp(
                r'\binterest\b|\bprofit\b',
                caseSensitive: false,
              ).hasMatch(description) ||
              hint == 'interest';
          final refund =
              TransactionSemantics.isRefund(description) ||
              _looksLikeRefund(description) ||
              hint == 'refund';
          String txnClass = GeminiService.classifyTransaction(
            description,
            type,
          );
          if (section.isCard && type == 'income') {
            txnClass = refund ? 'refund' : 'cc_payment';
          } else if (!section.isCard &&
              TransactionSemantics.isBankCardPayment(description)) {
            // Narrations such as "CC 000... Autopay SI-TAD" are explicit
            // bank-side card payments. Older model output sometimes reversed
            // their direction; keep future imports out of income.
            type = 'expense';
            txnClass = 'cc_payment';
          } else if (refund && type == 'income') {
            txnClass = 'refund';
          } else if ((interest || hint == 'salary') && type == 'income') {
            txnClass = 'income';
          } else if (potMove != null ||
              (section.isSpace &&
                  ['other', 'savings', ''].contains(hint) &&
                  !RegExp(
                    r'fee|charge',
                    caseSensitive: false,
                  ).hasMatch(description)) ||
              hint == 'savings') {
            txnClass = 'own_transfer';
          }
          final identity = statementLineId(
            accountId: account.id,
            date: date,
            amount: amount,
            type: type,
            description: description,
          );
          final occurrence = (occurrences[identity] ?? 0) + 1;
          occurrences[identity] = occurrence;
          if (await repository.transactionExists(
            accountId: account.id,
            amountSource: amount,
            date: date,
            type: type,
            description: description,
            occurrence: occurrence,
          )) {
            duplicates++;
            continue;
          }
          String from = account.id;
          String? to;
          // If the other account's row is printed, keep both observations and
          // let reconciliation link them. Otherwise model the evidenced pot movement.
          if (potMove != null && !section.isSpace) {
            final matches = document.sections
                .where(
                  (s) =>
                      s.isSpace &&
                      s.currency == section.currency &&
                      s.name.toLowerCase() == potMove.pot.toLowerCase(),
                )
                .toList();
            final printed =
                matches.length == 1 &&
                matches.single.transactions.any(
                  (r) =>
                      r['type'] != type &&
                      (r['amount'] as num).toDouble() == amount &&
                      r['date'] == tx['date'],
                );
            if (!printed && matches.length <= 1) {
              final pot = matches.isNotEmpty
                  ? accounts[matches.single.key]!
                  : await repository.ensureSavingsPotAccount(
                      bankName: account.institution ?? account.name,
                      pot: potMove.pot,
                      currencyCode: section.currency,
                    );
              from = potMove.intoPot ? account.id : pot.id;
              to = potMove.intoPot ? pot.id : account.id;
            }
          }
          await repository.insertTransaction(
            TransactionsCompanion.insert(
              id: statementLineId(
                accountId: account.id,
                date: date,
                amount: amount,
                type: type,
                description: description,
                occurrence: occurrence,
              ),
              accountId: from,
              transferAccountId: Value(to),
              type: to == null ? type : 'transfer',
              amountSource: amount,
              amountBase: amount * rate,
              currencyCode: section.currency,
              description: description,
              categoryId: Value(
                interest ? 'cat_interest' : mapCategoryHint(hint),
              ),
              txnClass: Value(txnClass),
              transactionDate: date,
              sourceStatementId: Value(documentId),
              status: const Value('pending'),
              linkedTransactionId: const Value(null),
              toAmount: const Value(null),
              toCurrency: const Value(null),
              liabilityId: const Value(null),
              loanPrincipal: const Value(null),
            ),
            replaceExisting: true,
          );
          count++;
        }
        if (section.closing != null && section.asOf != null) {
          await repository.applyClosingBalance(
            account.id,
            section.closing!,
            statementDate: section.asOf,
            statementId: '${documentId}_${section.key}',
          );
          balances++;
        }
      }
      await repository.setAppSetting(
        'document_manifest_$documentId',
        jsonEncode({
          'parent': parentStatementId,
          'accounts': accounts.values.map((a) => a.id).toList(),
          'transactions': count,
          'balances': balances,
          'completedAt': DateTime.now().toIso8601String(),
        }),
      );
      return StatementImportResult(
        imported: count,
        duplicates: duplicates,
        balances: balances,
        emptyReason: count + duplicates + balances == 0
            ? 'No usable transactions or balances found.'
            : null,
      );
    });
  }

  /// A credit on a card statement that really is money coming back to you,
  /// rather than a repayment you made.
  static bool _looksLikeRefund(String description) => RegExp(
    r'refund|reversal|reversed|cashback|cash back|chargeback|charge back|'
    r'goods return|returned|credit adjustment|adjustment credit|'
    r'annual fee waiver|waiver|dispute',
    caseSensitive: false,
  ).hasMatch(description);

  /// Why a brokerage statement yielded no holdings.
  ///
  /// Most broker mail is not a holdings report at all: Zerodha sends a
  /// weekly "Statement of Account of Securities" listing the week's
  /// transactions, which is empty in a week with no trades. Reporting that
  /// as a failure sends the user hunting for a problem that does not exist.
  /// Positions live in the monthly CDSL/NSDL consolidated account statement.
  static String _noHoldingsReason(String text) {
    final t = text.toLowerCase();
    final looksTransactional = RegExp(
      r'statement of account|transaction date|execution date|pending obligation|'
      r'settlement|contract note|ledger',
    ).hasMatch(t);
    if (looksTransactional) {
      return 'This is a transaction statement, not a holdings report — it '
          'lists trades for the period, not what you own. Portfolio positions '
          'come from the monthly CDSL/NSDL consolidated account statement '
          '(CAS); add edcas@cdslindia.com as a source to import them.';
    }
    return 'No holdings were found in this portfolio statement.';
  }

  /// Sample of a bank statement's extracted text, for inspection over ADB.
  static Future<void> _sampleStatementText(String label, String text) async {
    try {
      final dir = await getExternalStorageDirectory();
      if (dir == null) return;
      final safe = label.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '_');
      final file = File('${dir.path}/statement_sample_$safe.txt');
      await file.writeAsString(
        text.length > 8000 ? text.substring(0, 8000) : text,
      );
    } catch (_) {
      // diagnostics only — never let this affect an import
    }
  }

  /// Write the first few thousand characters of a brokerage statement to
  /// the app's external files directory for inspection over ADB.
  static Future<void> _sampleBrokerageText(String label, String text) async {
    try {
      final dir = await getExternalStorageDirectory();
      if (dir == null) return;
      final safe = label.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]'), '_');
      final file = File('${dir.path}/brokerage_sample_$safe.txt');
      await file.writeAsString(
        text.length > 6000 ? text.substring(0, 6000) : text,
      );
      debugPrint('📄 Brokerage sample written: ${file.path}');
    } catch (e) {
      debugPrint('Brokerage sample skipped: $e');
    }
  }

  /// Brokerage path: extract HOLDINGS and upsert them as investment Assets
  /// (Investments tab), instead of treating portfolio lines as transactions.
  /// Returns how many holdings were upserted, with a reason when none were.
  Future<StatementImportResult> processBrokeragePdf({
    required Uint8List bytes,
    required String accountId,
    String? pdfPassword,
    String? bankName,
    String? sourceId,
    String? senderEmail,
    DateTime? deadline,
  }) async {
    final text = await _extractText(
      bytes: bytes,
      password: pdfPassword,
      sourceId: sourceId,
      senderEmail: senderEmail,
    );
    if (text == null || text.trim().isEmpty) {
      return const StatementImportResult(
        emptyReason:
            'The PDF opened but contained no extractable text '
            '(it is probably a scanned image).',
      );
    }

    final account = await repository.getAccount(accountId);
    final currency = account?.currencyCode ?? 'INR';

    // Evidence before guesswork. Twenty-two Zerodha statements have been
    // processed successfully and produced zero holdings, which means the
    // holdings prompt is being shown something it does not recognise — a
    // P&L or a ledger rather than a positions list. Keep a sample of the
    // extracted text so the prompt can be fixed against the real document
    // instead of a guess. Overwritten each run; app-private storage.
    await _sampleBrokerageText(bankName ?? accountId, text);

    final holdings = await GeminiService.parseBrokerageStatement(
      text,
      deadline: deadline,
    );
    final asOf = GeminiService.lastStatementDate;
    final date = StatementDate.parse(asOf ?? '');
    final reportedCurrency = GeminiService.lastHoldingCurrency?.toUpperCase();
    if (date == null || reportedCurrency == null) {
      return const StatementImportResult(
        emptyReason:
            'Holdings need a stated valuation date and currency. Previous portfolio preserved.',
      );
    }
    if (reportedCurrency != currency) {
      return StatementImportResult(
        emptyReason:
            'Holdings are in $reportedCurrency but this brokerage account is in $currency. Correct the account mapping.',
      );
    }
    final complete = GeminiService.lastHoldingsComplete;
    int count;
    try {
      count = await repository.importHoldingsSnapshot(
        accountId: accountId,
        currency: currency,
        asOf: date,
        holdings: holdings,
        complete: complete,
        portfolioValue: GeminiService.lastClosingBalance,
      );
    } on FormatException catch (e) {
      if (!complete || !e.message.toString().contains('stated total')) {
        rethrow;
      }
      if (holdings.isEmpty) {
        return StatementImportResult(emptyReason: _noHoldingsReason(text));
      }
      // Individually validated positions remain useful even when the model
      // missed a line and their sum cannot prove a complete portfolio. Import
      // them as a partial snapshot so no absent holding is closed.
      count = await repository.importHoldingsSnapshot(
        accountId: accountId,
        currency: currency,
        asOf: date,
        holdings: holdings,
        complete: false,
        portfolioValue: GeminiService.lastClosingBalance,
      );
      debugPrint(
        '📈 Holdings total mismatch; kept $count validated position(s) '
        'as a partial snapshot',
      );
    }
    debugPrint('📈 ${bankName ?? accountId}: upserted $count holdings');
    return StatementImportResult(
      imported: count,
      emptyReason: count > 0 ? null : _noHoldingsReason(text),
    );
  }
}

/// Outcome of importing one statement PDF.
///
/// `imported == 0` always carries an [emptyReason]. The queue records that
/// reason instead of marking the statement `completed`, so "processed but
/// nothing changed" can never look like success again.
class StatementImportResult {
  final int imported;
  final int duplicates;
  final int rejected;
  final int balances;
  final bool skipped;
  final String? emptyReason;

  const StatementImportResult({
    this.imported = 0,
    this.duplicates = 0,
    this.rejected = 0,
    this.balances = 0,
    this.skipped = false,
    this.emptyReason,
  });

  bool get isEmpty => imported == 0 && duplicates == 0 && balances == 0;
}

/// Stable, content-derived id for one imported statement line.
///
/// Ids used to be `<millisecondsSinceEpoch>_<index>`, which made re-imports
/// produce fresh rows and let two PDFs finishing in the same millisecond
/// collide on the primary key. Hashing the line's own content fixes both.
String statementLineId({
  required String accountId,
  required DateTime date,
  required double amount,
  required String type,
  required String description,
  int occurrence = 1,
}) {
  final normalized = description
      .toLowerCase()
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim();
  final seed =
      '$accountId|${date.toIso8601String().split('T').first}'
      '|${amount.toStringAsFixed(2)}|$type|$normalized'
      '${occurrence == 1 ? '' : '|occurrence:$occurrence'}';
  // FNV-1a 64-bit — stable across runs and isolates, unlike String.hashCode.
  var hash = 0xcbf29ce484222325;
  for (final unit in seed.codeUnits) {
    hash ^= unit;
    hash = (hash * 0x100000001b3) & 0xFFFFFFFFFFFFFFFF;
  }
  return 'tx_${hash.toRadixString(16).padLeft(16, '0')}';
}
