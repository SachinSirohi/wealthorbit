import 'package:drift/drift.dart' show Value;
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
    await r.insertAccount(
      AccountsCompanion.insert(
        id: 'a',
        name: 'a',
        type: 'bank',
        currencyCode: 'AED',
      ),
    );
  });
  tearDown(() async => db.close());

  Future<void> spend(
    String id,
    double amount,
    DateTime date, {
    String? category,
  }) => r.insertTransaction(
    TransactionsCompanion.insert(
      id: id,
      accountId: 'a',
      type: 'expense',
      amountSource: amount,
      amountBase: amount,
      currencyCode: 'AED',
      description: 'Ordinary transaction',
      categoryId: Value(category),
      status: const Value('cleared'),
      transactionDate: date,
    ),
  );

  Future<void> budget(int year, int month, String category, double limit) =>
      r.insertBudget(
        BudgetsCompanion.insert(
          id: 'bud_$year${month}_$category',
          categoryId: category,
          year: year,
          month: month,
          limitAmount: limit,
          currencyCode: 'AED',
        ),
      );

  test('a month is budgeted from its own rows, not every month', () async {
    await budget(2026, 10, 'cat_groceries', 1000);
    await budget(2026, 11, 'cat_groceries', 1200);
    final november = await r.getBudgetMonth(2026, 11);
    expect(november.totalLimit, 1200);
    expect(november.carriedFrom, isNull);
  });

  test('a month with no budgets inherits the latest earlier set', () async {
    await budget(2026, 10, 'cat_groceries', 1000);
    await budget(2026, 10, 'cat_dining', 300);
    final december = await r.getBudgetMonth(2026, 12);
    expect(december.totalLimit, 1300);
    expect(december.carriedFrom, DateTime(2026, 10));
    // Nothing is inherited backwards.
    expect((await r.getBudgetMonth(2026, 9)).budgets, isEmpty);
  });

  test('spending counts against its own category and month', () async {
    await budget(2026, 11, 'cat_groceries', 1000);
    await spend('g', 400, DateTime(2026, 11, 5), category: 'cat_groceries');
    await spend('d', 50, DateTime(2026, 11, 6), category: 'cat_dining');
    await spend('u', 70, DateTime(2026, 11, 7));
    await spend('old', 999, DateTime(2026, 10, 31), category: 'cat_groceries');
    final november = await r.getBudgetMonth(2026, 11);
    expect(november.totalSpent, 400);
    expect(november.unbudgetedSpend, 120);
  });

  test('changing one budget in an inherited month keeps the rest', () async {
    await budget(2026, 10, 'cat_groceries', 1000);
    await budget(2026, 10, 'cat_dining', 300);
    await r.setBudget(
      year: 2026,
      month: 12,
      categoryId: 'cat_groceries',
      limit: 1500,
      currencyCode: 'AED',
    );
    final december = await r.getBudgetMonth(2026, 12);
    expect(december.carriedFrom, isNull);
    expect(december.limitByCategory['cat_groceries'], 1500);
    expect(december.limitByCategory['cat_dining'], 300);
    expect((await r.getBudgetMonth(2026, 10)).totalLimit, 1300);
  });

  test('setting a budget twice replaces it', () async {
    for (final limit in [500.0, 800.0]) {
      await r.setBudget(
        year: 2026,
        month: 11,
        categoryId: 'cat_groceries',
        limit: limit,
        currencyCode: 'AED',
      );
    }
    expect((await r.getAllBudgets()).length, 1);
    expect((await r.getBudgetMonth(2026, 11)).totalLimit, 800);
  });

  test('budget alerts follow the requested month', () async {
    await budget(2026, 11, 'cat_groceries', 1000);
    await spend('g', 800, DateTime(2026, 11, 5), category: 'cat_groceries');
    final november = await r.checkBudgetThresholds(year: 2026, month: 11);
    expect(november.length, 1);
    expect(november.single['percentUsed'], closeTo(80, 1e-9));
    expect(await r.checkBudgetThresholds(year: 2026, month: 10), isEmpty);
  });

  test('trend returns the newest snapshots, oldest first', () async {
    for (var i = 0; i < 14; i++) {
      await r.insertNetWorthSnapshot(
        NetWorthSnapshotsCompanion.insert(
          id: 's$i',
          date: DateTime(2025, 1 + i, 15),
          netWorth: Value(i.toDouble()),
        ),
      );
    }
    final trend = await r.getNetWorthSnapshots(limit: 12);
    expect(trend.length, 12);
    expect(trend.first.netWorth, 2);
    expect(trend.last.netWorth, 13);
  });
}
