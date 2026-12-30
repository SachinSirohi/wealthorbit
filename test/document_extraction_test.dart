import 'package:syncfusion_flutter_pdf/pdf.dart';
import 'package:wealth_orbit/data/services/pdf_extraction_service.dart';
import 'dart:convert';
import 'package:enough_mail/enough_mail.dart';
import 'package:wealth_orbit/data/services/imap_service.dart';
import 'dart:async';
import 'package:drift/drift.dart' hide isNotNull, isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wealth_orbit/core/statement_document.dart';
import 'package:wealth_orbit/data/database/database.dart';
import 'package:wealth_orbit/data/repositories/app_repository.dart';
import 'package:wealth_orbit/data/services/document_extraction_service.dart';
import 'package:wealth_orbit/data/services/extraction_lease.dart';
import 'package:wealth_orbit/data/services/statement_processor.dart';

Map<String, dynamic> section(
  String name, {
  String kind = 'bank',
  String? reference,
  double? opening,
  double? closing,
  String activity = 'transactions',
  List<List<Object>> rows = const [],
}) => {
  'name': name,
  'reference': reference,
  'kind': kind,
  'currency': 'AED',
  'opening': opening,
  'closing': closing,
  'asof': '2026-08-31',
  'activity': activity,
  'transactions': rows,
};
Map<String, dynamic> response(List<Map<String, dynamic>> accounts) => {
  'complete': true,
  'document_kind': 'combined',
  'accounts': accounts,
};
List<Object> row(
  int line,
  double amount,
  String direction,
  String description, {
  String hint = 'other',
}) => [line, '2026-08-15', description, amount, direction, hint];

void main() {
  late AppDatabase db;
  late AppRepository repo;
  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    repo = AppRepository.withDatabase(db);
    await repo.insertAccount(
      AccountsCompanion.insert(
        id: 'wio',
        name: 'Wio',
        type: 'bank',
        currencyCode: 'AED',
        institution: const Value('Wio'),
      ),
    );
  });
  tearDown(() => db.close());

  test(
    'Wio salary, Saving Space and interest remain separate and transfers are not income',
    () async {
      final document = StatementDocument.merge([
        response([
          section(
            'Salary Account',
            reference: 'CURRENT1',
            opening: 0,
            closing: 5000,
            rows: [
              row(10, 25000, 'income', 'Employer payroll', hint: 'salary'),
              row(
                11,
                20000,
                'expense',
                'Salary Account to Saving Space',
                hint: 'savings',
              ),
            ],
          ),
          section(
            'Saving Space',
            kind: 'saving_space',
            reference: 'CURRENT1',
            opening: 0,
            closing: 20100,
            rows: [
              row(
                20,
                20000,
                'income',
                'Salary Account to Saving Space',
                hint: 'savings',
              ),
              row(21, 100, 'income', 'Monthly interest', hint: 'interest'),
            ],
          ),
        ]),
      ]);
      final result = await StatementProcessor(
        repo,
      ).importDocument(document, accountId: 'wio', documentId: 'combined');
      expect(result.imported, 4);
      expect(result.balances, 2);
      final accounts = await repo.getAllAccounts();
      expect(accounts.length, 2);
      expect((await repo.getAccount('wio'))!.balance, 5000);
      final space = accounts.singleWhere((a) => a.id != 'wio');
      expect(space.balance, 20100);
      expect(
        await repo.getAppSetting('account_kind_${space.id}'),
        'saving_space',
      );
      expect(await repo.getTotalIncomeByMonth(2026, 8), 25100);
      expect(await repo.getTotalExpensesByMonth(2026, 8), 0);
      await repo.detectClassedTransfers();
      expect(
        (await repo.getAllAccounts()).fold<double>(
          0,
          (sum, a) => sum + a.balance,
        ),
        25100,
      );
    },
  );

  test(
    'multiple spaces sharing an IBAN have distinct balances; summary does not invent activity',
    () async {
      final document = StatementDocument.merge([
        response([
          section('Salary', reference: 'SHARED', opening: 100, closing: 100),
          section(
            'Emergency',
            kind: 'saving_space',
            reference: 'SHARED',
            opening: 0,
            closing: 2000,
            activity: 'summary',
          ),
          section(
            'Holiday',
            kind: 'fixed_saving_space',
            reference: 'SHARED',
            closing: 3000,
            activity: 'summary',
          ),
        ]),
      ]);
      final result = await StatementProcessor(
        repo,
      ).importDocument(document, accountId: 'wio', documentId: 'summary');
      expect(result.isEmpty, false);
      expect(result.balances, 3);
      expect((await repo.getAllAccounts()).length, 3);
      expect(await repo.getAllTransactions(), isEmpty);
      expect(
        (await repo.getAllAccounts()).fold<double>(0, (s, a) => s + a.balance),
        5100,
      );
    },
  );

  test(
    'separate PDFs in one email preserve all history and repeat import is stable',
    () async {
      final processor = StatementProcessor(repo);
      for (var i = 1; i <= 2; i++) {
        await processor.importDocument(
          StatementDocument.merge([
            response([
              section(
                'Salary',
                reference: 'CURRENT',
                rows: [row(i, i * 100, 'income', 'Salary $i', hint: 'salary')],
              ),
            ]),
          ]),
          accountId: 'wio',
          documentId: 'pdf$i',
          parentStatementId: 'same-email',
        );
      }
      final original = await repo.getAllTransactions();
      expect(original.length, 2);
      await processor.importDocument(
        StatementDocument.merge([
          response([
            section(
              'Salary',
              reference: 'CURRENT',
              rows: [row(1, 100, 'income', 'Salary 1', hint: 'salary')],
            ),
          ]),
        ]),
        accountId: 'wio',
        documentId: 'pdf1',
        parentStatementId: 'same-email',
      );
      expect(await repo.getTotalIncomeByMonth(2026, 8), 300);
      expect((await repo.getAllAccounts()).length, 1);
    },
  );

  test(
    'same bank and currency but different account numbers never collapse',
    () async {
      final processor = StatementProcessor(repo);
      for (final reference in ['ACCOUNT1', 'ACCOUNT2']) {
        await processor.importDocument(
          StatementDocument.merge([
            response([
              section(
                'Current Account',
                reference: reference,
                closing: 500,
                activity: 'summary',
              ),
            ]),
          ]),
          accountId: 'wio',
          documentId: reference,
        );
      }
      expect((await repo.getAllAccounts()).length, 2);
    },
  );

  test('a bad second account prevents any account or row mutation', () async {
    expect(
      () => StatementDocument.merge([
        response([
          section(
            'Salary',
            opening: 0,
            closing: 100,
            rows: [row(1, 100, 'income', 'Salary')],
          ),
          section(
            'Space',
            kind: 'saving_space',
            opening: 0,
            closing: 500,
            rows: [row(2, 50, 'income', 'Transfer')],
          ),
        ]),
      ]),
      throwsFormatException,
    );
    expect((await repo.getAllAccounts()).length, 1);
    expect(await repo.getAllTransactions(), isEmpty);
  });

  test('identical purchases on different printed lines survive', () async {
    final document = StatementDocument.merge([
      response([
        section(
          'Salary',
          rows: [
            row(10, 10, 'expense', 'Coffee'),
            row(11, 10, 'expense', 'Coffee'),
          ],
        ),
      ]),
    ]);
    await StatementProcessor(
      repo,
    ).importDocument(document, accountId: 'wio', documentId: 'coffee');
    expect(await repo.getTotalExpensesByMonth(2026, 8), 20);
  });

  test(
    'one source line cannot be emitted as transactions for two accounts',
    () {
      expect(
        () => StatementDocument.merge([
          response([
            section('Salary', rows: [row(10, 10, 'expense', 'Coffee')]),
            section(
              'Space',
              kind: 'saving_space',
              rows: [row(10, 10, 'expense', 'Coffee')],
            ),
          ]),
        ]),
        throwsFormatException,
      );
    },
  );

  test('tax invoice total is never imported as a closing balance', () async {
    var calls = 0;
    final service = DocumentExtractionService(
      repo,
      complete: (_, _) async {
        calls++;
        return response([]);
      },
    );
    final result = await service.extract(
      '[PAGE 1]\nTAX INVOICE\nAccount number TEST\nInvoice total AED 1.67',
      documentId: 'invoice',
    );
    expect(result.skipped, true);
    expect(calls, 0);
    expect((await repo.getAccount('wio'))!.balance, 0);
  });

  test(
    'completed windows resume after network timeout without calling the model again',
    () async {
      final text = List.generate(
        400,
        (i) => 'Statement row $i ${'x' * 30}',
      ).join('\n');
      var calls = 0;
      var fail = true;
      final service = DocumentExtractionService(
        repo,
        complete: (_, _) async {
          calls++;
          if (calls == 2 && fail) throw TimeoutException('network');
          return response([]);
        },
      );
      await expectLater(
        service.extract(text, documentId: 'resume'),
        throwsA(isA<TimeoutException>()),
      );
      fail = false;
      await service.extract(text, documentId: 'resume');
      expect(calls, DocumentExtractionService.windows(text).length + 1);
    },
  );

  test(
    'near-deadline extraction pauses before starting another model request',
    () async {
      var calls = 0;
      final service = DocumentExtractionService(
        repo,
        complete: (_, _) async {
          calls++;
          return response([]);
        },
      );
      await expectLater(
        service.extract(
          'Account',
          documentId: 'deadline',
          deadline: DateTime.now().add(const Duration(seconds: 10)),
        ),
        throwsA(isA<ExtractionDeferred>()),
      );
      expect(calls, 0);
    },
  );

  test('out-of-window rows are rejected and not cached', () async {
    final service = DocumentExtractionService(
      repo,
      complete: (_, _) async => response([
        section('Current', rows: [row(100, 10, 'expense', 'Coffee')]),
      ]),
    );
    await expectLater(
      service.extract('only one line', documentId: 'badline'),
      throwsFormatException,
    );
    expect(await repo.getAppSetting('extraction_v416_badline_0'), isNull);
  });

  test(
    'invalid merged arithmetic clears cached output so retry can correct it',
    () async {
      final service = DocumentExtractionService(
        repo,
        complete: (_, _) async => response([
          section(
            'Current',
            opening: 0,
            closing: 100,
            rows: [row(1, 10, 'income', 'Salary')],
          ),
        ]),
      );
      await expectLater(
        service.extract('Salary 10', documentId: 'badmath'),
        throwsFormatException,
      );
      expect(await repo.getAppSetting('extraction_v416_badmath_0'), isNull);
    },
  );

  test('long source lines are bounded and globally numbered', () {
    final chunks = DocumentExtractionService.windows('x' * 25000);
    expect(chunks.length, greaterThan(1));
    expect(chunks.every((s) => s.length <= 7000), true);
  });

  test(
    'all PDF MIME attachments are extracted, including unnamed inline PDFs',
    () async {
      final encoded = base64Encode(utf8.encode('%PDF-1.7 synthetic test'));
      final message = MimeMessage.parseFromText(
        'From: test@example.com\r\n'
        'MIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary="test"\r\n\r\n'
        '--test\r\nContent-Type: application/pdf\r\nContent-Disposition: attachment; filename="current.pdf"\r\nContent-Transfer-Encoding: base64\r\n\r\n$encoded\r\n'
        '--test\r\nContent-Type: application/pdf\r\nContent-Disposition: inline\r\nContent-Transfer-Encoding: base64\r\n\r\n$encoded\r\n--test--\r\n',
      );
      expect((await ImapService().extractPdfAttachments(message)).length, 2);
    },
  );

  test(
    'one damaged PDF rejects the attachment set rather than returning a partial success',
    () async {
      final encoded = base64Encode(utf8.encode('%PDF-1.7 synthetic test'));
      final message = MimeMessage.parseFromText(
        'MIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary="test"\r\n\r\n'
        '--test\r\nContent-Type: application/pdf\r\nContent-Disposition: attachment; filename="current.pdf"\r\nContent-Transfer-Encoding: base64\r\n\r\n$encoded\r\n'
        '--test\r\nContent-Type: application/pdf\r\nContent-Disposition: attachment; filename="space.pdf"\r\n\r\nnot a pdf\r\n--test--\r\n',
      );
      await expectLater(
        ImapService().extractPdfAttachments(message),
        throwsFormatException,
      );
    },
  );

  test(
    'lease prevents competing drain and allows stale worker recovery',
    () async {
      final now = DateTime(2026, 8, 1);
      final first = ExtractionLease(repo, 'first');
      final second = ExtractionLease(repo, 'second');
      expect(await first.acquire(now, const Duration(minutes: 10)), true);
      expect(await second.acquire(now, const Duration(minutes: 10)), false);
      expect(
        await second.acquire(
          now.add(const Duration(minutes: 11)),
          const Duration(minutes: 10),
        ),
        true,
      );
      await first.release();
      expect(await repo.getAppSetting(ExtractionLease.key), contains('second'));
      await second.release();
      expect(await repo.getAppSetting(ExtractionLease.key), isNull);
    },
  );
  test('a standalone PDF MIME body is not lost', () async {
    final encoded = base64Encode(utf8.encode('%PDF-1.7 synthetic test'));
    final message = MimeMessage.parseFromText(
      'MIME-Version: 1.0\r\nContent-Type: application/pdf\r\nContent-Transfer-Encoding: base64\r\n\r\n$encoded',
    );
    expect((await ImapService().extractPdfAttachments(message)).length, 1);
  });

  test(
    'PDF text extraction retains every page boundary and account heading',
    () async {
      final pdf = PdfDocument();
      final font = PdfStandardFont(PdfFontFamily.helvetica, 12);
      pdf.pages.add().graphics.drawString(
        'Salary account opening 0 closing 5000',
        font,
      );
      pdf.pages.add().graphics.drawString(
        'Saving Space opening 0 closing 20000',
        font,
      );
      final bytes = Uint8List.fromList(await pdf.save());
      pdf.dispose();
      final text = await PdfExtractionService.extractText(bytes);
      expect(text, contains('[PAGE 1]'));
      expect(text, contains('[PAGE 2]'));
      expect(text, contains('Salary account'));
      expect(text, contains('Saving Space'));
    },
  );
}
