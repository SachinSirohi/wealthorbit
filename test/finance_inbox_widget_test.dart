import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:wealth_orbit/core/finance_obligation.dart';
import 'package:wealth_orbit/data/database/database.dart';
import 'package:wealth_orbit/data/repositories/finance_inbox_repository.dart';
import 'package:wealth_orbit/features/finance_inbox/screens/finance_inbox_screen.dart';

void main() {
  testWidgets(
    'finance inbox loads on a phone-sized viewport and shows review and source evidence',
    (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final repo = FinanceInboxRepository(db);
      await tester.binding.setSurfaceSize(const Size(390, 844));
      addTearDown(() async {
        await tester.binding.setSurfaceSize(null);
        await db.close();
      });
      await tester.runAsync(() async {
        await repo.enqueue(
          mailbox: 'test@example.com',
          folder: 'All Mail',
          epoch: 1,
          uids: [1],
          cursorKey: 'cursor',
          cursor: 1,
        );
        final job = (await repo.ready(
          'test@example.com',
          'All Mail',
          1,
          DateTime.now(),
        )).single;
        await repo.ingest(
          job,
          subject: 'Annual policy premium',
          sender: 'insurance@example.com',
          messageId: 'synthetic@example.com',
          receivedAt: DateTime(2026, 9, 11),
          events: [
            FinanceObservation.parse({
              'title': 'Annual insurance policy premium',
              'provider': 'Example insurer',
              'kind': 'policy',
              'status': 'review',
              'amount': 30000,
              'currency': 'INR',
              'due': null,
              'account_ref': 'POLICY-1',
              'bill_ref': 'RENEWAL-2026',
              'confidence': 0.5,
              'evidence': 'Your policy renewal requires attention.',
            }),
          ],
        );
        await tester.pumpWidget(
          MaterialApp(home: FinanceInboxScreen(repository: repo)),
        );
        await Future<void>.delayed(const Duration(milliseconds: 150));
      });
      await tester.pumpAndSettle();
      expect(find.text('Finance inbox'), findsOneWidget);
      expect(find.text('Daily email analysis'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('Review'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.text('Review'));
      await tester.pumpAndSettle();
      await tester.scrollUntilVisible(
        find.text('Annual insurance policy premium'),
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.tap(find.text('Annual insurance policy premium'));
      await tester.pumpAndSettle();
      expect(find.text('Review / correct'), findsOneWidget);
      expect(
        find.textContaining('Your policy renewal requires attention.'),
        findsOneWidget,
      );
      expect(find.text('Find in Gmail'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
