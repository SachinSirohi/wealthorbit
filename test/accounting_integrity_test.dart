import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wealth_orbit/data/database/database.dart';
import 'package:wealth_orbit/data/repositories/app_repository.dart';

void main() {
  late AppDatabase db;
  late AppRepository r;
  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    r = AppRepository.withDatabase(db);
    for (final id in ['a', 'b']) {
      await r.insertAccount(
        AccountsCompanion.insert(
          id: id,
          name: id,
          type: 'bank',
          currencyCode: 'AED',
          openingBalance: const Value(1000),
        ),
      );
    }
  });
  tearDown(() async => db.close());
  Future<void> row(
    String id,
    String account,
    String type,
    double amount, {
    String? cls,
    String status = 'cleared',
    DateTime? date,
    String description = 'Ordinary transaction',
    String? statement,
  }) async {
    await r.insertTransaction(
      TransactionsCompanion.insert(
        id: id,
        accountId: account,
        type: type,
        amountSource: amount,
        amountBase: amount,
        currencyCode: 'AED',
        description: description,
        sourceStatementId: Value(statement),
        txnClass: Value(cls),
        status: Value(status),
        transactionDate: date ?? DateTime.now(),
      ),
    );
  }

  test('annual income excludes card payments and quarantined rows', () async {
    await row('pay', 'a', 'income', 500, cls: 'cc_payment');
    await row('bad', 'a', 'income', 700, status: 'quarantined');
    final now = DateTime.now();
    expect(await r.getTotalIncomeByMonth(now.year, now.month), 0);
    expect(await r.getTotalIncomeByYear(now.year), 0);
  });
  test('unrelated equal amounts do not auto-match', () async {
    await row('shop', 'a', 'expense', 100, description: 'Grocery store');
    await row('gift', 'b', 'income', 100, description: 'Birthday gift');
    expect(await r.detectInterAccountTransfers(), 0);
    expect((await r.getTransactionById('gift'))!.status, 'cleared');
  });
  test('matching transfer preserves gross bank debit', () async {
    await row('sent', 'a', 'expense', 100);
    await row('got', 'b', 'income', 99);
    await r.applyTransferPair(
      fromTxnId: 'sent',
      toTxnId: 'got',
      kind: 'own_transfer',
    );
    expect(
      (await r.getAccount('a'))!.balance,
      900,
    ); // Correct bank balance is 900.
  });
  test('anchor retains newer spending', () async {
    await row('later', 'a', 'expense', 100, date: DateTime(2026, 9, 2));
    await r.applyClosingBalance(
      'a',
      1000,
      statementDate: DateTime(2026, 8, 31),
    );
    expect(
      (await r.getAccount('a'))!.balance,
      900,
    ); // Correct current balance is 900.
  });
  test('linking imported and manual rows removes duplicate effect', () async {
    await row('manual', 'a', 'expense', 100);
    await row('import', 'a', 'expense', 100, statement: 's1');
    await r.linkTransactions('import', 'manual');
    expect((await r.getAccount('a'))!.balance, 900); // Correct is 900.
  });
  test('pair mutation rejects two expenses', () async {
    await row('one', 'a', 'expense', 100);
    await row('two', 'b', 'expense', 100);
    expect(
      await r.applyTransferPair(
        fromTxnId: 'one',
        toTxnId: 'two',
        kind: 'own_transfer',
      ),
      false,
    );
    expect(
      (await r.getAccount('b'))!.balance,
      900,
    ); // Original debit should leave 900.
  });
  test('manual balance edit does not count the ledger twice', () async {
    await row('spend', 'a', 'expense', 100);
    expect(await r.setManualBalance('a', 5000), true);
    expect((await r.getAccount('a'))!.balance, 5000);
    // The next recompute must not add the earlier 100 a second time.
    await row('more', 'a', 'expense', 50);
    expect((await r.getAccount('a'))!.balance, 4950);
  });
  test('manual balance edit cannot override a statement anchor', () async {
    await r.applyClosingBalance(
      'a',
      1000,
      statementDate: DateTime(2026, 8, 31),
    );
    expect(await r.setManualBalance('a', 5000), false);
    expect((await r.getAccount('a'))!.balance, 1000);
  });
}
