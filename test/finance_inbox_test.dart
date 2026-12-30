import 'dart:async';
import 'dart:convert';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wealth_orbit/core/finance_obligation.dart';
import 'package:wealth_orbit/data/database/database.dart';
import 'package:wealth_orbit/data/repositories/finance_inbox_repository.dart';
import 'package:wealth_orbit/data/services/finance_mail_extractor.dart';
import 'package:wealth_orbit/data/services/finance_inbox_service.dart';

Map<String, dynamic> event({
  String status = 'due',
  double? amount = 100,
  String? currency = 'AED',
  String? bill = 'BILL-123456',
  String? account = 'ACCOUNT-1',
  String? due = '2026-10-15',
  String? cycle,
  double confidence = 0.99,
  String kind = 'bill',
  bool auto = false,
  String evidence = 'Your bill is due.',
}) => {
  'title': 'Electricity bill',
  'provider': 'Example Utility',
  'kind': kind,
  'status': status,
  'amount': amount,
  'currency': currency,
  'due': due,
  'account_ref': account,
  'bill_ref': bill,
  'cycle': cycle,
  'auto_debit': auto,
  'confidence': confidence,
  'evidence': evidence,
};
void main() {
  late AppDatabase db;
  late FinanceInboxRepository repo;
  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    repo = FinanceInboxRepository(db);
  });
  tearDown(() => db.close());
  Future<FinanceMailJob> job(
    int uid, {
    String mailbox = 'test@example.com',
    int epoch = 1,
  }) async {
    await repo.enqueue(
      mailbox: mailbox,
      folder: 'All Mail',
      epoch: epoch,
      uids: [uid],
      cursorKey: 'cursor_$mailbox',
      cursor: uid,
    );
    return (await repo.ready(
      mailbox,
      'All Mail',
      epoch,
      DateTime.now(),
    )).singleWhere((j) => j.uid == uid);
  }

  Future<void> ingest(
    int uid,
    Map<String, dynamic> raw, {
    int day = 1,
    String? issue,
  }) async {
    final j = await job(uid);
    await repo.ingest(
      j,
      subject: 'Bill $uid',
      sender: 'billing@example.com',
      messageId: 'message-$uid@example.com',
      receivedAt: DateTime(2026, 10, day),
      events: [FinanceObservation.parse(raw)],
      attachmentError: issue,
    );
  }

  Future<void> transaction(
    String id, {
    String description = 'Payment BILL-123456',
    double amount = 100,
  }) async {
    await repo.ledger.insertAccount(
      AccountsCompanion.insert(
        id: 'bank$id',
        name: 'Bank',
        type: 'bank',
        currencyCode: 'AED',
      ),
    );
    await repo.ledger.insertTransaction(
      TransactionsCompanion.insert(
        id: id,
        accountId: 'bank$id',
        type: 'expense',
        amountSource: amount,
        amountBase: amount,
        currencyCode: 'AED',
        description: description,
        transactionDate: DateTime(2026, 10, 15),
      ),
    );
  }

  test(
    'reminders and receipt update one obligation without posting an expense',
    () async {
      await ingest(1, event());
      await ingest(2, event(), day: 2);
      await ingest(3, event(status: 'paid', due: null), day: 3);
      final rows = await repo.all();
      expect(rows.length, 1);
      expect(rows.single.status, 'paid');
      final data = jsonDecode(rows.single.payload);
      expect(data['sources'].length, 3);
      expect(data['due'], '2026-10-15');
      expect(await repo.ledger.getAllTransactions(), isEmpty);
      await ingest(4, event(), day: 4);
      expect((await repo.all()).single.status, 'paid');
    },
  );
  test(
    'same source retry preserves one evidence entry and one obligation',
    () async {
      final j = await job(1);
      for (var i = 0; i < 2; i++) {
        await repo.ingest(
          j,
          subject: 'Bill',
          sender: 'billing@example.com',
          messageId: '1',
          receivedAt: DateTime(2026, 10),
          events: [FinanceObservation.parse(event())],
        );
      }
      expect((await repo.all()).length, 1);
      expect(
        jsonDecode((await repo.all()).single.payload)['sources'].length,
        1,
      );
    },
  );
  test(
    'near-identical subscription notices merge into one review item',
    () async {
      final first =
          event(
              kind: 'subscription',
              bill: null,
              account: null,
              amount: 69.36,
              currency: 'USD',
              due: '2026-08-14',
            )
            ..['title'] = 'NordVPN subscription renewal offer'
            ..['provider'] = 'NordVPN';
      final second = Map<String, dynamic>.from(first)
        ..['due'] = '2026-08-16'
        ..['evidence'] = 'Your NordVPN renewal offer expires soon.';
      await ingest(1, first, day: 1);
      await ingest(2, second, day: 2);
      final rows = await repo.all();
      expect(rows, hasLength(1));
      expect(jsonDecode(rows.single.payload)['sources'], hasLength(2));
    },
  );
  test(
    'existing reference-free renewal duplicates remain in history',
    () async {
      Map<String, dynamic> renewal(String due, String jobId) => {
        ...event(
          kind: 'subscription',
          bill: null,
          account: null,
          amount: 69.36,
          currency: 'USD',
          due: due,
        ),
        'title': 'NordVPN subscription renewal offer',
        'provider': 'NordVPN',
        'status': 'review',
        'sources': [
          {'job': jobId, 'evidence': 'Renewal notice $jobId'},
        ],
      };
      await db
          .into(db.financeObligations)
          .insert(
            FinanceObligationsCompanion.insert(
              id: 'one',
              identity: 'one',
              payload: jsonEncode(renewal('2026-08-14', 'a')),
              status: 'review',
              observedAt: DateTime(2026, 8, 10),
            ),
          );
      await db
          .into(db.financeObligations)
          .insert(
            FinanceObligationsCompanion.insert(
              id: 'two',
              identity: 'two',
              payload: jsonEncode(renewal('2026-08-16', 'b')),
              status: 'review',
              observedAt: DateTime(2026, 8, 12),
            ),
          );
      expect(await repo.collapseReferenceFreeRenewalDuplicates(), 1);
      final rows = await repo.all();
      expect(rows.where((r) => r.status == 'review'), hasLength(1));
      expect(rows.where((r) => r.status == 'cancelled'), hasLength(1));
      final active = rows.singleWhere((r) => r.status == 'review');
      expect(jsonDecode(active.payload)['sources'], hasLength(2));
    },
  );
  test(
    'one email can contain bill and receipt evidence without losing either',
    () async {
      final j = await job(1);
      await repo.ingest(
        j,
        subject: 'Account update',
        sender: 'billing@example.com',
        messageId: '1',
        receivedAt: DateTime(2026, 10),
        events: [
          FinanceObservation.parse(event()),
          FinanceObservation.parse(
            event(status: 'paid', evidence: 'Payment received.'),
          ),
        ],
      );
      expect((await repo.all()).single.status, 'paid');
      expect(
        jsonDecode((await repo.all()).single.payload)['sources'].length,
        2,
      );
    },
  );
  test(
    'policy renewals with the same policy number stay separate by cycle',
    () async {
      await ingest(
        1,
        event(kind: 'policy', bill: null, cycle: '2026', due: '2026-10-15'),
      );
      await ingest(
        2,
        event(kind: 'policy', bill: null, cycle: '2027', due: '2027-10-15'),
      );
      expect((await repo.all()).length, 2);
    },
  );
  test('amount-only receipt never closes an unrelated bill', () async {
    await ingest(1, event());
    await ingest(
      2,
      event(status: 'paid', bill: null, account: null, due: null),
    );
    final rows = await repo.all();
    expect(rows.length, 2);
    expect(rows.any((r) => r.status == 'due'), true);
    expect(rows.any((r) => r.status == 'review'), true);
  });
  test('partial receipt keeps original amount and requires review', () async {
    await ingest(1, event());
    await ingest(2, event(status: 'paid', amount: 25), day: 2);
    final row = (await repo.all()).single;
    expect(row.status, 'review');
    expect(jsonDecode(row.payload)['amount'], 100);
  });
  test(
    'changed bill after payment requires review rather than reopening or disappearing',
    () async {
      await ingest(1, event(status: 'paid'));
      await ingest(2, event(amount: 150), day: 2);
      expect((await repo.all()).single.status, 'review');
    },
  );
  test('late-discovered receipt can settle a newer reminder', () async {
    await ingest(1, event(), day: 5);
    await ingest(2, event(status: 'paid'), day: 2);
    expect((await repo.all()).single.status, 'paid');
  });
  test(
    'manual cancellation survives AI reminders and keeps source audit',
    () async {
      await ingest(1, event());
      final row = (await repo.all()).single;
      await repo.correct(row.id, {'status': 'cancelled'});
      await ingest(2, event(), day: 3);
      expect((await repo.all()).single.status, 'cancelled');
      expect(
        jsonDecode((await repo.all()).single.payload)['sources'].length,
        2,
      );
    },
  );
  test(
    'unknown amount/date and low confidence are excluded from confirmed dues',
    () {
      expect(FinanceObservation.parse(event(amount: null)).status, 'review');
      expect(FinanceObservation.parse(event(due: null)).status, 'review');
      expect(FinanceObservation.parse(event(confidence: 0.6)).status, 'review');
      expect(
        () => FinanceObservation.parse(event(due: '2026-02-30')),
        throwsFormatException,
      );
      expect(
        () => FinanceObservation.parse(event(amount: double.infinity)),
        throwsFormatException,
      );
    },
  );
  test(
    'mixed currencies and settled bills do not corrupt payment forecasts',
    () {
      final items = [
        FinanceObservation.parse(event()),
        FinanceObservation.parse(event(amount: 200, currency: 'INR')),
        FinanceObservation.parse(event(status: 'paid', amount: 500)),
        FinanceObservation.parse(event(amount: 900, confidence: 0.2)),
      ];
      expect(financeDueTotals(items, DateTime(2026, 10, 10), 7), {
        'AED': 100,
        'INR': 200,
      });
    },
  );
  test(
    'auto debit due date is not a failure and reminders stop for paid items',
    () {
      expect(
        financeReminderStage(
          FinanceObservation.parse(event(auto: true)),
          DateTime(2026, 10, 16),
          7,
        ),
        'confirmation',
      );
      expect(
        financeReminderStage(
          FinanceObservation.parse(event()),
          DateTime(2026, 10, 16),
          7,
        ),
        'overdue',
      );
      expect(
        financeReminderStage(
          FinanceObservation.parse(event(status: 'paid')),
          DateTime(2026, 10, 15),
          7,
        ),
        isNull,
      );
    },
  );
  test('notifications and digest are sent once per stage/day', () async {
    await ingest(1, event());
    final notices = <String>[];
    Future<void> send(int id, String title, String body) async {
      notices.add(title);
    }

    await FinanceInboxService.deliver(
      repo,
      at: DateTime(2026, 10, 8),
      notify: send,
    );
    await FinanceInboxService.deliver(
      repo,
      at: DateTime(2026, 10, 8),
      notify: send,
    );
    expect(notices.length, 2);
    expect(notices.any((s) => s.contains('upcoming')), true);
    await repo.correct((await repo.all()).single.id, {'status': 'paid'});
    notices.clear();
    await FinanceInboxService.deliver(
      repo,
      at: DateTime(2026, 10, 14),
      notify: send,
    );
    expect(notices, ['Your daily finance inbox']);
  });
  test('notification failure remains retryable', () async {
    await ingest(1, event());
    await expectLater(
      FinanceInboxService.deliver(
        repo,
        at: DateTime(2026, 10, 8),
        notify: (_, _, _) async {
          throw StateError('denied');
        },
      ),
      throwsStateError,
    );
    final notices = <String>[];
    await FinanceInboxService.deliver(
      repo,
      at: DateTime(2026, 10, 8),
      notify: (_, title, _) async {
        notices.add(title);
      },
    );
    expect(notices.length, 2);
  });
  test('queued UID identity includes mailbox and validity epoch', () async {
    final first = await job(1);
    final second = await job(1, mailbox: 'other@example.com');
    final changed = await job(1, epoch: 2);
    expect({first.id, second.id, changed.id}.length, 3);
    expect(await repo.ledger.getAppSetting('cursor_test@example.com'), '1');
  });
  test(
    'attachment failures remain visible while body obligations are retained',
    () async {
      await ingest(1, event(), issue: 'PDF password required');
      expect((await repo.issues()).length, 1);
      expect((await repo.all()).length, 1);
      await repo.retry();
      expect(
        (await repo.ready(
          'test@example.com',
          'All Mail',
          1,
          DateTime.now(),
        )).length,
        1,
      );
    },
  );
  test(
    'strong bank reference reconciles without adding or changing transactions',
    () async {
      await ingest(1, event());
      await transaction('payment');
      expect(await repo.reconcile(), 1);
      expect(await repo.reconcile(), 0);
      expect((await repo.all()).single.status, 'paid');
      expect((await repo.ledger.getAllTransactions()).length, 1);
      expect(await repo.ledger.getTotalExpensesByMonth(2026, 10), 100);
    },
  );
  test(
    'equal amount or prefix reference does not automatically match',
    () async {
      await ingest(1, event());
      await transaction('a', description: 'Unrelated debit');
      await transaction('b', description: 'BILL-1234567');
      expect(await repo.reconcile(), 0);
    },
  );
  test('ambiguous duplicate bank references need manual review', () async {
    await ingest(1, event());
    await transaction('a');
    await transaction('b');
    expect(await repo.reconcile(), 0);
    await repo.linkPayment((await repo.all()).single.id, 'a');
    expect((await repo.all()).single.transactionId, 'a');
  });
  test('one bank payment cannot pay two obligations', () async {
    await ingest(1, event());
    await ingest(2, event(bill: 'BILL-654321'));
    await transaction('a');
    final rows = await repo.all();
    await repo.linkPayment(rows.first.id, 'a');
    await expectLater(
      repo.linkPayment(rows.last.id, 'a'),
      throwsFormatException,
    );
  });
  test(
    'unrelated email is processed even when it produces no finance items',
    () async {
      final j = await job(1);
      await repo.ingest(
        j,
        subject: 'Lunch',
        sender: 'friend@example.com',
        messageId: 'a',
        receivedAt: DateTime(2026, 10),
        events: [],
      );
      expect(await repo.pendingCount(), 0);
      expect(await repo.all(), isEmpty);
    },
  );
  test(
    'extraction requires an actual source quote and caches completed windows',
    () async {
      var calls = 0;
      final extractor = FinanceMailExtractor(
        repo.ledger,
        complete: (_, _) async {
          calls++;
          return {
            'complete': true,
            'events': [event()],
          };
        },
      );
      for (var i = 0; i < 2; i++) {
        final result = await extractor.extract(
          'Your bill is due.',
          sourceKey: 'mail',
          header: 'Subject bill',
          deadline: DateTime.now().add(const Duration(minutes: 5)),
        );
        expect(result.length, 1);
      }
      expect(calls, 1);
      await expectLater(
        extractor.extract(
          'No bill in this text',
          sourceKey: 'wrong',
          header: 'bill',
          deadline: DateTime.now().add(const Duration(minutes: 5)),
        ),
        throwsFormatException,
      );
    },
  );
  test(
    'network failures resume previous windows and changed content does not reuse stale extraction',
    () async {
      var calls = 0;
      var fail = true;
      final extractor = FinanceMailExtractor(
        repo.ledger,
        complete: (_, _) async {
          calls++;
          if (calls == 2 && fail) throw TimeoutException('network');
          return {'complete': true, 'events': []};
        },
      );
      final text = '${'a' * 6900}\n${'b' * 6900}';
      await expectLater(
        extractor.extract(
          text,
          sourceKey: 'retry',
          header: 'email',
          deadline: DateTime.now().add(const Duration(minutes: 5)),
        ),
        throwsA(isA<TimeoutException>()),
      );
      fail = false;
      await extractor.extract(
        text,
        sourceKey: 'retry',
        header: 'email',
        deadline: DateTime.now().add(const Duration(minutes: 5)),
      );
      expect(calls, 3);
      await extractor.extract(
        'changed',
        sourceKey: 'retry',
        header: 'email',
        deadline: DateTime.now().add(const Duration(minutes: 5)),
      );
      expect(calls, 4);
    },
  );
  test(
    'receipt with an omitted account number still matches a unique bill reference',
    () async {
      await ingest(1, event());
      await ingest(2, event(status: 'paid', account: null, due: null), day: 2);
      expect((await repo.all()).length, 1);
      expect((await repo.all()).single.status, 'paid');
    },
  );
  test(
    'historical scan resets discovery cursor without resetting processed emails',
    () async {
      await ingest(1, event());
      await repo.ledger.setAppSetting('finance_cursor_example', '10');
      await repo.discoverOlder(365);
      expect(await repo.ledger.getAppSetting('finance_cursor_example'), isNull);
      expect(await repo.ledger.getAppSetting('finance_lookback_days'), '365');
      expect(await repo.pendingCount(), 0);
    },
  );
  test(
    'correction keeps metadata but a matching receipt can still settle the bill',
    () async {
      await ingest(1, event());
      final id = (await repo.all()).single.id;
      await repo.correct(id, {
        'title': 'My corrected bill',
        'due': '2026-10-20',
      });
      await ingest(2, event(status: 'paid'), day: 2);
      final result = (await repo.all()).single;
      expect(result.status, 'paid');
      expect(jsonDecode(result.payload)['title'], 'My corrected bill');
      expect(jsonDecode(result.payload)['due'], '2026-10-20');
    },
  );
  test(
    'ambiguous receipt cannot settle two accounts and remains in review on retry',
    () async {
      await ingest(1, event(account: 'ACCOUNT-1'));
      await ingest(2, event(account: 'ACCOUNT-2'));
      await ingest(3, event(status: 'paid', account: null, due: null));
      await ingest(4, event(status: 'paid', account: null, due: null));
      final rows = await repo.all();
      expect(rows.where((r) => r.status == 'due').length, 2);
      expect(rows.where((r) => r.status == 'review').length, 1);
    },
  );
  test(
    'receipt omitting account identifier never erases the original account identity',
    () async {
      await ingest(1, event(account: 'ACCOUNT-1'));
      await ingest(2, event(status: 'paid', account: null, due: null));
      await ingest(3, event(account: 'ACCOUNT-2'));
      expect((await repo.all()).length, 2);
    },
  );
  test(
    'refreshing summary does not consume notification delivery and exposes mailbox failures',
    () async {
      await ingest(1, event());
      await repo.ledger.setAppSetting(
        'finance_last_scan',
        jsonEncode({
          'errors': ['mail connection failed'],
        }),
      );
      await FinanceInboxService.deliver(
        repo,
        at: DateTime(2026, 10, 8),
        notifications: false,
      );
      expect(await repo.ledger.getAppSetting('finance_digest_sent'), isNull);
      expect(
        await repo.ledger.getAppSetting('finance_digest'),
        contains('1 mailbox errors'),
      );
      final notices = <String>[];
      await FinanceInboxService.deliver(
        repo,
        at: DateTime(2026, 10, 8),
        notify: (_, title, _) async {
          notices.add(title);
        },
      );
      expect(notices.length, 2);
    },
  );
  test(
    'historical backfill does not send individual overdue alerts for old bills',
    () {
      expect(
        financeReminderStage(
          FinanceObservation.parse(event()),
          DateTime(2027, 1, 1),
          7,
        ),
        isNull,
      );
    },
  );
  test(
    'a withdrawn bank posting returns its linked bill to review without inventing another expense',
    () async {
      await ingest(1, event());
      await transaction('payment');
      await repo.reconcile();
      expect((await repo.all()).single.status, 'paid');
      await db.customStatement(
        "UPDATE transactions SET status = 'quarantined' WHERE id = 'payment'",
      );
      await repo.reconcile();
      final item = (await repo.all()).single;
      expect(item.status, 'review');
      expect(item.transactionId, isNull);
      expect(jsonDecode(item.payload)['invalid_payment_evidence'], 'payment');
      expect(await repo.ledger.getAllTransactions(), isEmpty);
    },
  );
  test(
    'repeatedly interrupted jobs remain visible and manually retryable',
    () async {
      await job(1);
      await db.customStatement(
        "UPDATE finance_mail_jobs SET attempts = 5 WHERE uid = 1",
      );
      expect((await repo.issues()).length, 1);
      await repo.retry();
      expect(
        (await repo.ready(
          'test@example.com',
          'All Mail',
          1,
          DateTime.now(),
        )).length,
        1,
      );
    },
  );
}
