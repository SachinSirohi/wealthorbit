import 'dart:convert';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wealth_orbit/data/database/database.dart';
import 'package:wealth_orbit/data/repositories/app_repository.dart';

void main() {
  late AppDatabase db;
  late AppRepository repo;
  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    repo = AppRepository.withDatabase(db);
    await repo.insertAccount(
      AccountsCompanion.insert(
        id: 'broker',
        name: 'broker',
        type: 'brokerage',
        currencyCode: 'INR',
      ),
    );
  });
  tearDown(() => db.close());
  Map<String, dynamic> holding(String symbol, double value) => {
    'symbol': symbol,
    'name': symbol,
    'quantity': 2,
    'price': value / 2,
    'value': value,
    'currency': 'INR',
    'kind': 'stocks',
  };
  Future<int> snapshot(
    List<Map<String, dynamic>> rows, {
    int month = 8,
    bool complete = false,
    double? total,
    String currency = 'INR',
  }) => repo.importHoldingsSnapshot(
    accountId: 'broker',
    currency: currency,
    asOf: DateTime(2026, month, 1),
    holdings: rows,
    complete: complete,
    portfolioValue: total,
  );
  test(
    'new holdings have unknown cost basis and older snapshots cannot overwrite',
    () async {
      await snapshot([holding('ABC', 200)]);
      expect(await snapshot([holding('ABC', 100)], month: 7), 0);
      final asset = (await repo.getAllAssets()).single;
      expect(asset.currentValue, 200);
      expect(asset.purchaseValue, 0);
      expect(AppRepository.hasKnownCostBasis(asset), false);
    },
  );
  test(
    'partial snapshots are labelled without closing absent holdings',
    () async {
      await snapshot([holding('ABC', 200)]);
      final metadata = jsonDecode((await repo.getAllAssets()).single.metadata!);
      expect(metadata['snapshotComplete'], isFalse);
    },
  );
  test(
    'missing position survives partial snapshot but closes in verified complete snapshot',
    () async {
      await snapshot(
        [holding('ABC', 200), holding('XYZ', 300)],
        month: 6,
        complete: true,
        total: 500,
      );
      await snapshot([holding('ABC', 250)], month: 7);
      expect(
        (await repo.getAllAssets())
            .firstWhere((a) => a.name == 'XYZ')
            .currentValue,
        300,
      );
      await snapshot([holding('ABC', 260)], complete: true, total: 260);
      expect(
        (await repo.getAllAssets())
            .firstWhere((a) => a.name == 'XYZ')
            .currentValue,
        0,
      );
      expect((await repo.getAllAssets()).length, 2);
    },
  );
  test(
    'bad currency, arithmetic and quantity reject entire snapshot',
    () async {
      await snapshot([holding('ABC', 200)], month: 6);
      await expectLater(
        snapshot([holding('ABC', 250)], currency: 'AED'),
        throwsFormatException,
      );
      await expectLater(
        snapshot([holding('ABC', 250)], complete: true, total: 999),
        throwsFormatException,
      );
      await expectLater(
        snapshot([
          {...holding('ABC', 250), 'quantity': 100},
        ]),
        throwsFormatException,
      );
      expect((await repo.getAllAssets()).single.currentValue, 200);
    },
  );
  test(
    'explicit complete empty snapshot closes portfolio without deleting evidence',
    () async {
      await snapshot([holding('ABC', 200)], month: 6);
      await snapshot([], complete: true, total: 0);
      expect((await repo.getAllAssets()).single.currentValue, 0);
    },
  );
}
