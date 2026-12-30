import 'package:drift/drift.dart' hide isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wealth_orbit/data/database/database.dart';
import 'package:wealth_orbit/data/repositories/app_repository.dart';
import 'package:wealth_orbit/core/safe_errors.dart';
import 'package:wealth_orbit/core/statement_validation.dart';
import 'package:wealth_orbit/data/services/statement_processor.dart';

void main() {
  late AppDatabase db;
  late AppRepository repo;
  final now = DateTime.now();
  setUp(() {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    repo = AppRepository.withDatabase(db);
  });
  tearDown(() => db.close());
  Future<void> account(
    String id, {
    String type = 'bank',
    String currency = 'AED',
    double opening = 1000,
  }) => repo.insertAccount(
    AccountsCompanion.insert(
      id: id,
      name: id,
      type: type,
      currencyCode: currency,
      openingBalance: Value(opening),
    ),
  );
  Future<void> row(
    String id,
    String account,
    String type,
    double amount, {
    String? cls,
    DateTime? date,
    String? statement,
    String? category,
    String status = 'pending',
    String currency = 'AED',
    String description = 'same narration',
  }) async {
    await repo.insertTransaction(
      TransactionsCompanion.insert(
        id: id,
        accountId: account,
        type: type,
        amountSource: amount,
        amountBase: amount,
        currencyCode: currency,
        description: description,
        txnClass: Value(cls),
        sourceStatementId: Value(statement),
        categoryId: Value(category),
        status: Value(status),
        transactionDate: date ?? now,
      ),
    );
  }

  Future<double> balance(String id) async =>
      (await repo.getAccount(id))!.balance;

  test(
    'card purchase and partial repayment preserve net worth and spending',
    () async {
      await account('bank');
      await account('card', type: 'credit_card', opening: 0);
      await row('buy', 'card', 'expense', 300);
      await row('out', 'bank', 'expense', 200, cls: 'cc_payment');
      await row('in', 'card', 'income', 200, cls: 'cc_payment');
      expect(await repo.detectClassedTransfers(), 1);
      expect(await balance('bank'), 800);
      expect(await balance('card'), -100);
      expect(await repo.getTotalExpensesByMonth(now.year, now.month), 300);
      expect(await repo.getTotalIncomeByMonth(now.year, now.month), 0);
      expect(await repo.detectClassedTransfers(), 0);
      expect(await balance('bank') + await balance('card'), 700);
    },
  );
  test(
    'ambiguous same-amount card payments are not automatically merged',
    () async {
      await account('bank');
      await account('card', type: 'credit_card');
      await row('a', 'bank', 'expense', 100, cls: 'cc_payment');
      await row('b', 'bank', 'expense', 100, cls: 'cc_payment');
      await row('c', 'card', 'income', 100, cls: 'cc_payment');
      expect(await repo.detectClassedTransfers(), 0);
    },
  );
  test(
    'legacy bank autopay income is repaired and uniquely reconciled',
    () async {
      await account('bank');
      await account('card', type: 'credit_card', opening: 0);
      await row(
        'out',
        'bank',
        'income',
        67270,
        cls: 'income',
        category: 'cat_debt',
        description: 'CC 000652972XXXXXX0033 Autopay SI-TAD Value Dt 0',
      );
      await row(
        'in',
        'card',
        'income',
        67270,
        cls: 'income',
        description: 'AUTOPAY THANK YOU',
      );
      expect(await repo.reclassifyCardCredits(), 2);
      expect((await repo.getTransactionById('out'))!.type, 'expense');
      expect((await repo.getTransactionById('out'))!.txnClass, 'cc_payment');
      expect((await repo.getTransactionById('in'))!.txnClass, 'cc_payment');
      expect(await repo.detectClassedTransfers(), 1);
      expect(await repo.getTotalIncomeByMonth(now.year, now.month), 0);
    },
  );

  test('future-dated rows are retained but quarantined from totals', () async {
    await account('bank');
    await row('future', 'bank', 'income', 500, date: DateTime(2028, 6, 29));
    expect(
      await repo.quarantineFutureTransactions(now: DateTime(2026, 9, 17)),
      1,
    );
    expect((await repo.getTransactionById('future'))!.status, 'quarantined');
    expect(await repo.getTotalIncomeByYear(2028), 0);
  });
  test(
    'matching is reversible and retains original classification and target posting date',
    () async {
      await account('a');
      await account('b');
      await row(
        'out',
        'a',
        'expense',
        100,
        cls: 'own_transfer',
        date: DateTime(2026, 8, 31),
      );
      await row(
        'in',
        'b',
        'income',
        100,
        cls: 'own_transfer',
        date: DateTime(2026, 9, 2),
      );
      await repo.applyClosingBalance(
        'b',
        1000,
        statementDate: DateTime(2026, 8, 31),
      );
      expect(
        await repo.applyTransferPair(
          fromTxnId: 'out',
          toTxnId: 'in',
          kind: 'own_transfer',
        ),
        true,
      );
      expect(await balance('b'), 1100);
      expect(await repo.unmergeTransferPair('out'), true);
      expect((await repo.getTransactionById('out'))!.txnClass, 'own_transfer');
      expect(await balance('b'), 1100);
    },
  );
  test('merged credit cannot be consumed by a second match', () async {
    await account('a');
    await account('b');
    await account('c');
    await row('a1', 'a', 'expense', 100);
    await row('b1', 'b', 'income', 100);
    await row('c1', 'c', 'expense', 100);
    expect(
      await repo.applyTransferPair(
        fromTxnId: 'a1',
        toTxnId: 'b1',
        kind: 'own_transfer',
      ),
      true,
    );
    expect(
      await repo.applyTransferPair(
        fromTxnId: 'c1',
        toTxnId: 'b1',
        kind: 'own_transfer',
      ),
      false,
    );
    expect(await balance('b'), 1100);
  });
  test('salary and refund credits cannot become transfers', () async {
    await account('a');
    await account('b');
    await row('out', 'a', 'expense', 100);
    await row('salary', 'b', 'income', 100, category: 'cat_salary');
    await row('refund', 'b', 'income', 100, cls: 'refund');
    for (final id in ['salary', 'refund']) {
      expect(
        await repo.applyTransferPair(
          fromTxnId: 'out',
          toTxnId: id,
          kind: 'own_transfer',
        ),
        false,
      );
    }
  });
  test(
    'cross currency matching preserves both actual amounts without invented fee',
    () async {
      await account('a');
      await account('b', currency: 'INR');
      await row('out', 'a', 'expense', 100);
      await row('in', 'b', 'income', 2200, currency: 'INR');
      await repo.updateTransaction(
        'in',
        const TransactionsCompanion(amountBase: Value(99)),
      );
      expect(
        await repo.applyTransferPair(
          fromTxnId: 'out',
          toTxnId: 'in',
          kind: 'own_transfer',
        ),
        true,
      );
      expect(await balance('a'), 900);
      expect(await balance('b'), 3200);
      expect(await repo.getTotalExpensesByMonth(now.year, now.month), 0);
    },
  );
  test(
    'both imported legs of a manual card payment can be linked once',
    () async {
      await account('bank');
      await account('card', type: 'credit_card', opening: -200);
      await repo.payCreditCardBill(
        fromAccountId: 'bank',
        creditCardAccountId: 'card',
        amount: 100,
        date: now,
      );
      final manual = (await repo.getAllTransactions()).single;
      await row(
        'bank-leg',
        'bank',
        'expense',
        100,
        statement: 'bank-statement',
      );
      await row('card-leg', 'card', 'income', 100, statement: 'card-statement');
      expect(await repo.linkTransactions('bank-leg', manual.id), true);
      expect(await repo.linkTransactions('card-leg', manual.id), true);
      expect(await repo.linkTransactions('bank-leg', manual.id), false);
      expect(await balance('bank'), 900);
      expect(await balance('card'), -100);
    },
  );
  test(
    'annual and category reports include December 31 evening and subtract refunds',
    () async {
      await account('a');
      final date = DateTime(2025, 12, 31, 23, 59, 59);
      await row('buy', 'a', 'expense', 100, date: date);
      await row('refund', 'a', 'income', 20, cls: 'refund', date: date);
      await row('pay', 'a', 'expense', 500, cls: 'cc_payment', date: date);
      await row(
        'hidden',
        'a',
        'expense',
        1000,
        status: 'duplicate',
        date: date,
      );
      expect(await repo.getTotalExpensesByYear(2025), 80);
      expect(await repo.getTotalIncomeByYear(2025), 0);
      expect(
        (await repo.getExpensesByCategory(
          DateTime(2025),
          DateTime(2026),
        )).values.reduce((a, b) => a + b),
        80,
      );
    },
  );
  test(
    'reapplying anchors preserves discrepancy and later transactions',
    () async {
      await account('a');
      await repo.applyClosingBalance(
        'a',
        1000,
        statementDate: DateTime(2026, 7, 31),
      );
      await row('aug', 'a', 'expense', 100, date: DateTime(2026, 8, 4));
      await repo.applyClosingBalance(
        'a',
        850,
        statementDate: DateTime(2026, 8, 31),
      );
      await row('sep', 'a', 'expense', 25, date: DateTime(2026, 9, 2));
      await repo.reapplyAnchors();
      expect(await balance('a'), 825);
      expect((await repo.getAnchorInfo('a'))!.drift, -50);
    },
  );
  test('card overpayment stays a positive credit balance', () async {
    await account('card', type: 'credit_card');
    await repo.applyClosingBalance('card', -100, statementDate: now);
    await repo.reapplyAnchors();
    expect(await balance('card'), 100);
  });
  test('atomic replacement restores old rows when insert fails', () async {
    await account('a');
    await row('old', 'a', 'expense', 100, statement: 's');
    await expectLater(
      repo.atomicImport(() async {
        await repo.supersedeStatementTransactions('s');
        await row('new', 'a', 'expense', 200, statement: 's');
        throw StateError('simulated interruption');
      }),
      throwsStateError,
    );
    expect((await repo.getTransactionById('old'))!.status, 'pending');
    expect(await repo.getTransactionById('new'), null);
    expect(await balance('a'), 900);
  });
  test(
    'replacing a merged statement restores the other statement leg',
    () async {
      await account('a');
      await account('b');
      await row('out', 'a', 'expense', 100, statement: 's1');
      await row('in', 'b', 'income', 100, statement: 's2');
      await repo.applyTransferPair(
        fromTxnId: 'out',
        toTxnId: 'in',
        kind: 'own_transfer',
      );
      await repo.atomicImport(() => repo.supersedeStatementTransactions('s2'));
      expect((await repo.getTransactionById('out'))!.type, 'expense');
      expect((await repo.getTransactionById('in'))!.status, kQuarantinedStatus);
      expect(await balance('b'), 1000);
    },
  );
  test('identical real lines retain distinct occurrence identities', () {
    String id(int occurrence) => statementLineId(
      accountId: 'a',
      date: now,
      amount: 10,
      type: 'expense',
      description: 'Coffee',
      occurrence: occurrence,
    );
    expect(id(1), isNot(id(2)));
    expect(id(2), id(2));
  });
  test(
    'statement validator rejects bad dates, mismatched currencies and arithmetic',
    () {
      final rows = [
        <String, dynamic>{
          'date': '2026-08-01',
          'amount': 100,
          'type': 'expense',
          'currency': 'AED',
        },
      ];
      expect(
        validateStatementRows(
          rows,
          currency: 'AED',
          isCard: false,
          opening: 1000,
          closing: 900,
        ),
        null,
      );
      expect(
        validateStatementRows(
          rows,
          currency: 'AED',
          isCard: false,
          opening: 1000,
          closing: 800,
        ),
        isNotNull,
      );
      expect(
        validateStatementRows(rows, currency: 'INR', isCard: false),
        isNotNull,
      );
      rows.single['date'] = 'unknown';
      expect(
        validateStatementRows(rows, currency: 'AED', isCard: false),
        isNotNull,
      );
    },
  );
  test('password exceptions discard argument values', () {
    final message = safeErrorMessage(
      'Invalid argument (password): "EXAMPLE_PASSWORD_ONLY"',
    );
    expect(message, isNot(contains('EXAMPLE_PASSWORD_ONLY')));
    expect(message, contains('password'));
  });
  test(
    'stale and inferred account balances are excluded from verified cash',
    () async {
      await account('a');
      await account('acct_pot_test');
      await repo.applyClosingBalance('a', 1000, statementDate: DateTime(2024));
      expect(await repo.balanceTrust((await repo.getAccount('a'))!), 'stale');
      expect(
        await repo.balanceTrust((await repo.getAccount('acct_pot_test'))!),
        'estimated',
      );
      expect(await repo.getTotalAccountBalance(), 0);
    },
  );
  test('verified loan split counts only interest and is idempotent', () async {
    await account('bank');
    await repo.insertLiability(
      LiabilitiesCompanion.insert(
        id: 'loan',
        name: 'Loan',
        type: 'personal',
        currencyCode: 'AED',
        principalAmount: 1000,
        outstandingAmount: 1000,
        interestRate: 12,
        tenureMonths: 12,
        emi: 100,
        startDate: now,
      ),
    );
    await row('emi', 'bank', 'expense', 100, statement: 'loan-statement');
    await repo.recordLoanPaymentSplit(
      transactionId: 'emi',
      liabilityId: 'loan',
      principal: 90,
    );
    await repo.recordLoanPaymentSplit(
      transactionId: 'emi',
      liabilityId: 'loan',
      principal: 90,
    );
    expect((await repo.getLiability('loan'))!.outstandingAmount, 910);
    expect(await balance('bank'), 900);
    expect(await repo.getTotalExpensesByMonth(now.year, now.month), 10);
    await repo.atomicImport(
      () => repo.supersedeStatementTransactions('loan-statement'),
    );
    expect((await repo.getLiability('loan'))!.outstandingAmount, 1000);
  });
  test(
    'unknown instalment split does not automatically reduce loan outstanding',
    () async {
      await account('bank');
      await repo.insertLiability(
        LiabilitiesCompanion.insert(
          id: 'loan',
          name: 'Loan',
          type: 'personal',
          currencyCode: 'AED',
          principalAmount: 1000,
          outstandingAmount: 1000,
          interestRate: 12,
          tenureMonths: 12,
          emi: 100,
          startDate: now,
        ),
      );
      await row('emi', 'bank', 'expense', 100);
      expect(await repo.linkEmiPayments(), 0);
      expect((await repo.getLiability('loan'))!.outstandingAmount, 1000);
    },
  );
  test(
    'cross-currency manual card payment uses the entered received amount',
    () async {
      await account('bank');
      await account(
        'card',
        type: 'credit_card',
        currency: 'INR',
        opening: -3000,
      );
      await repo.payCreditCardBill(
        fromAccountId: 'bank',
        creditCardAccountId: 'card',
        amount: 100,
        toAmount: 2200,
        date: now,
      );
      expect(await balance('bank'), 900);
      expect(await balance('card'), -800);
      expect(await repo.getTotalIncomeByMonth(now.year, now.month), 0);
      expect(await repo.getTotalExpensesByMonth(now.year, now.month), 0);
    },
  );
}
