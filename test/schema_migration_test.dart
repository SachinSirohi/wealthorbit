import 'dart:io';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wealth_orbit/data/database/database.dart';
import 'package:wealth_orbit/data/repositories/app_repository.dart';

void main() {
  test(
    'v10 migration retains existing ledger and leaves unknown principal null',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'wealthorbit-migration-',
      );
      final file = File('${dir.path}/ledger.sqlite');
      var db = AppDatabase.forTesting(NativeDatabase(file));
      var repo = AppRepository.withDatabase(db);
      try {
        await repo.insertAccount(
          AccountsCompanion.insert(
            id: 'bank',
            name: 'Bank',
            type: 'bank',
            currencyCode: 'AED',
          ),
        );
        await repo.insertTransaction(
          TransactionsCompanion.insert(
            id: 'old',
            accountId: 'bank',
            type: 'expense',
            amountSource: 100,
            amountBase: 100,
            currencyCode: 'AED',
            description: 'Existing payment',
            transactionDate: DateTime(2026, 8),
          ),
        );
        await db.customStatement('ALTER TABLE transactions DROP COLUMN loan_principal');
        await db.customStatement('DROP TABLE finance_mail_jobs');
        await db.customStatement('DROP TABLE finance_obligations');
        await db.customStatement('PRAGMA user_version = 10');
        await db.close();
        db = AppDatabase.forTesting(NativeDatabase(file));
        repo = AppRepository.withDatabase(db);
        final row = await repo.getTransactionById('old');
        expect(row!.amountSource, 100);
        expect(row.loanPrincipal, null);
        expect((await repo.getAccount('bank'))!.name, 'Bank');
      } finally {
        await db.close();
        await dir.delete(recursive: true);
      }
    },
  );
}
