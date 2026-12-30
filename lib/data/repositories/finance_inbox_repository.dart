import 'dart:convert';
import 'package:drift/drift.dart';
import '../../core/finance_obligation.dart';
import '../database/database.dart';
import 'app_repository.dart';

class FinanceInboxRepository {
  final AppDatabase db;
  final AppRepository ledger;
  FinanceInboxRepository(this.db) : ledger = AppRepository.withDatabase(db);
  Future<List<FinanceObligation>> all() => (db.select(
    db.financeObligations,
  )..orderBy([(x) => OrderingTerm.desc(x.observedAt)])).get();
  Future<List<FinanceMailJob>> issues() =>
      (db.select(db.financeMailJobs)..where(
            (j) =>
                j.status.isIn(['failed', 'partial']) |
                (j.status.equals('pending') &
                    j.attempts.isBiggerOrEqualValue(5)),
          ))
          .get();
  Future<int> pendingCount() async =>
      (await (db.select(db.financeMailJobs)
                ..where((j) => j.status.isIn(['pending', 'failed', 'partial'])))
              .get())
          .length;
  Future<void> retry() async {
    await (db.update(db.financeMailJobs)..where(
          (j) =>
              j.status.isIn(['failed', 'partial']) |
              (j.status.equals('pending') & j.attempts.isBiggerOrEqualValue(5)),
        ))
        .write(
          const FinanceMailJobsCompanion(
            status: Value('pending'),
            attempts: Value(0),
            retryAt: Value(null),
            error: Value(null),
          ),
        );
  }

  /// Collapse already-stored, reference-free renewal notices that describe
  /// the same charge within a seven-day due-date window. Evidence is merged
  /// into one review item; superseded rows remain in History as cancelled.
  Future<int>
  collapseReferenceFreeRenewalDuplicates() => db.transaction(() async {
    String norm(Object? value) =>
        '$value'.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), ' ').trim();
    final rows =
        (await all())
            .where(
              (row) =>
                  !row.userEdited &&
                  !['paid', 'cancelled'].contains(row.status),
            )
            .toList()
          ..sort((a, b) => b.observedAt.compareTo(a.observedAt));
    final consumed = <String>{};
    var collapsed = 0;
    for (final keep in rows) {
      if (consumed.contains(keep.id)) continue;
      final keepData = Map<String, dynamic>.from(
        jsonDecode(keep.payload) as Map,
      );
      if (keepData['bill_ref'] != null) continue;
      final keepDue = financeDate(keepData['due']);
      if (keepDue == null) continue;
      final duplicates = rows.where((candidate) {
        if (candidate.id == keep.id || consumed.contains(candidate.id)) {
          return false;
        }
        final data = Map<String, dynamic>.from(
          jsonDecode(candidate.payload) as Map,
        );
        if (data['bill_ref'] != null) return false;
        final due = financeDate(data['due']);
        return due != null &&
            due.difference(keepDue).inDays.abs() <= 7 &&
            candidate.observedAt.difference(keep.observedAt).inDays.abs() <=
                45 &&
            data['kind'] == keepData['kind'] &&
            norm(data['provider']) == norm(keepData['provider']) &&
            norm(data['title']) == norm(keepData['title']) &&
            (data['amount'] as num?)?.toDouble() ==
                (keepData['amount'] as num?)?.toDouble() &&
            data['currency'] == keepData['currency'] &&
            (data['account_ref'] == null ||
                keepData['account_ref'] == null ||
                norm(data['account_ref']) == norm(keepData['account_ref']));
      }).toList();
      if (duplicates.isEmpty) continue;
      final sources = List<dynamic>.from(keepData['sources'] ?? []);
      for (final duplicate in duplicates) {
        final data = Map<String, dynamic>.from(
          jsonDecode(duplicate.payload) as Map,
        );
        for (final source in List<dynamic>.from(data['sources'] ?? [])) {
          if (!sources.any(
            (existing) =>
                existing['job'] == source['job'] &&
                existing['evidence'] == source['evidence'],
          )) {
            sources.add(source);
          }
        }
        await (db.update(
          db.financeObligations,
        )..where((o) => o.id.equals(duplicate.id))).write(
          FinanceObligationsCompanion(
            status: const Value('cancelled'),
            payload: Value(
              jsonEncode({
                ...data,
                'status': 'cancelled',
                'duplicate_of': keep.id,
              }),
            ),
          ),
        );
        consumed.add(duplicate.id);
        collapsed++;
      }
      await (db.update(
        db.financeObligations,
      )..where((o) => o.id.equals(keep.id))).write(
        FinanceObligationsCompanion(
          status: const Value('review'),
          payload: Value(
            jsonEncode({
              ...keepData,
              'status': 'review',
              'sources': sources,
              'review_reason':
                  'Multiple reference-free renewal notices were combined. Confirm the final due date.',
            }),
          ),
        ),
      );
    }
    return collapsed;
  });

  Future<void> discoverOlder(int days) => db.transaction(() async {
    if (![30, 90, 365, 1095].contains(days)) {
      throw ArgumentError('Unsupported history window');
    }
    await ledger.setAppSetting('finance_lookback_days', '$days');
    await (db.delete(
      db.appSettings,
    )..where((s) => s.key.like('finance_cursor_%'))).go();
    // Existing processed mail remains deduplicated; only newly found messages are queued.
  });

  /// Read cursor advancement and discovered work are one commit: a killed
  /// worker cannot advance the cursor past messages that were never queued.
  Future<void> enqueue({
    required String mailbox,
    required String folder,
    required int epoch,
    required List<int> uids,
    required String cursorKey,
    required int cursor,
  }) => db.transaction(() async {
    for (final uid in uids) {
      final id = await financeId('$mailbox|$folder|$epoch|$uid');
      await db
          .into(db.financeMailJobs)
          .insert(
            FinanceMailJobsCompanion.insert(
              id: id,
              mailbox: mailbox,
              folder: folder,
              epoch: epoch,
              uid: uid,
            ),
            mode: InsertMode.insertOrIgnore,
          );
    }
    await ledger.setAppSetting(cursorKey, '$cursor');
  });
  Future<List<FinanceMailJob>> ready(
    String mailbox,
    String folder,
    int epoch,
    DateTime now,
  ) =>
      (db.select(db.financeMailJobs)
            ..where(
              (j) =>
                  j.mailbox.equals(mailbox) &
                  j.folder.equals(folder) &
                  j.epoch.equals(epoch) &
                  j.status.isIn(['pending', 'failed', 'partial']) &
                  j.attempts.isSmallerThanValue(5) &
                  (j.retryAt.isNull() | j.retryAt.isSmallerOrEqualValue(now)),
            )
            ..orderBy([(j) => OrderingTerm.asc(j.uid)]))
          .get();

  Future<void> ingest(
    FinanceMailJob job, {
    required String subject,
    required String sender,
    required String? messageId,
    required DateTime receivedAt,
    required List<FinanceObservation> events,
    String? attachmentError,
  }) => db.transaction(() async {
    final source = {
      'job': job.id,
      'mailbox': job.mailbox,
      'subject': subject,
      'sender': sender,
      'message_id': messageId,
      'received': receivedAt.toIso8601String(),
    };
    for (final event in events) {
      final identity = event.identity;
      var id = await financeId(
        identity ?? '${job.id}|${event.title}|${event.data['evidence']}',
      );
      var current = await (db.select(
        db.financeObligations,
      )..where((o) => o.id.equals(id))).getSingleOrNull();
      var ambiguousReference = false;
      if (current == null && event.data['bill_ref'] != null) {
        String norm(Object? v) => '$v'.trim().toLowerCase();
        final matches = (await all()).where((candidate) {
          final data = jsonDecode(candidate.payload) as Map;
          return norm(data['bill_ref']) == norm(event.data['bill_ref']) &&
              norm(data['provider']) == norm(event.data['provider']) &&
              data['kind'] == event.data['kind'] &&
              (data['account_ref'] == null ||
                  event.data['account_ref'] == null ||
                  norm(data['account_ref']) == norm(event.data['account_ref']));
        }).toList();
        ambiguousReference = matches.length > 1;
        if (matches.length == 1) {
          current = matches.single;
          id = current.id;
        }
      }
      if (current == null && event.data['bill_ref'] == null) {
        String normText(Object? value) => '$value'
            .toLowerCase()
            .replaceAll(RegExp(r'[^a-z0-9]+'), ' ')
            .trim();
        final nearDuplicates = (await all()).where((candidate) {
          final data = Map<String, dynamic>.from(
            jsonDecode(candidate.payload) as Map,
          );
          if (data['bill_ref'] != null) return false;
          final oldDue = financeDate(data['due']);
          final newDue = event.due;
          final dueClose =
              oldDue != null &&
              newDue != null &&
              oldDue.difference(newDue).inDays.abs() <= 7;
          final accountCompatible =
              data['account_ref'] == null ||
              event.data['account_ref'] == null ||
              normText(data['account_ref']) ==
                  normText(event.data['account_ref']);
          return data['kind'] == event.data['kind'] &&
              normText(data['provider']) == normText(event.data['provider']) &&
              normText(data['title']) == normText(event.title) &&
              (data['amount'] as num?)?.toDouble() == event.amount &&
              data['currency'] == event.currency &&
              dueClose &&
              accountCompatible &&
              candidate.observedAt.difference(receivedAt).inDays.abs() <= 45;
        }).toList();
        ambiguousReference = ambiguousReference || nearDuplicates.length > 1;
        if (nearDuplicates.length == 1) {
          current = nearDuplicates.single;
          id = current.id;
        }
      }
      final incoming = event.toJson();
      final previous = current == null
          ? null
          : Map<String, dynamic>.from(jsonDecode(current.payload) as Map);
      final sources = List<dynamic>.from(previous?['sources'] ?? []);
      if (!sources.any(
        (s) =>
            s['job'] == job.id &&
            s['evidence'] == event.data['evidence'] &&
            s['reported_status'] == event.status,
      )) {
        sources.add({
          ...source,
          'evidence': event.data['evidence'],
          'reported_status': event.status,
          'amount': event.amount,
        });
      }
      Map<String, dynamic> chosen = incoming;
      if (current != null) {
        // Confirmed user corrections and linked payments survive subsequent AI scans.
        final correctedBillPaid =
            current.userEdited &&
            ['due', 'scheduled'].contains(current.status) &&
            event.status == 'paid' &&
            event.amount == (previous!['amount'] as num?)?.toDouble() &&
            event.currency == previous['currency'];
        if (correctedBillPaid) {
          chosen = {...previous, 'status': 'paid'};
        } else if (current.userEdited ||
            (receivedAt.isBefore(current.observedAt) &&
                !['paid', 'cancelled'].contains(event.status))) {
          chosen = previous!;
        } else if (['paid', 'cancelled'].contains(current.status) &&
            ['due', 'scheduled'].contains(event.status)) {
          chosen =
              (event.amount != (previous!['amount'] as num?)?.toDouble() ||
                  event.currency != previous['currency'])
              ? {
                  ...previous,
                  'status': 'review',
                  'review_reason':
                      'A later bill differs from the settled obligation. Check whether it is a revision.',
                }
              : previous; // unchanged late reminders cannot resurrect a settled bill
        } else if (event.status == 'paid' &&
            (event.amount != (previous!['amount'] as num?)?.toDouble() ||
                event.currency != previous['currency'])) {
          chosen = {
            ...previous,
            'status': 'review',
            'review_reason':
                'Receipt amount or currency differs from the bill. Check for a partial payment.',
          };
        } else {
          // Receipts commonly omit the original due date; preserve it for history.
          chosen = {
            ...incoming,
            'due': incoming['due'] ?? previous!['due'],
            'account_ref': incoming['account_ref'] ?? previous?['account_ref'],
            'bill_ref': incoming['bill_ref'] ?? previous?['bill_ref'],
            'cycle': incoming['cycle'] ?? previous?['cycle'],
          };
        }
      } else if (identity == null) {
        chosen = {
          ...incoming,
          'status': 'review',
          'review_reason':
              'No unique bill reference or account and billing period. Confirm this item.',
        };
      }
      if ((ambiguousReference || previous?['ambiguous_reference'] == true) &&
          current?.userEdited != true) {
        chosen = {
          ...chosen,
          'status': 'review',
          'ambiguous_reference': true,
          'review_reason':
              'This reference appears on multiple accounts. Select the matching bill/payment manually.',
        };
      }
      chosen['sources'] = sources;
      if (attachmentError != null) {
        chosen['attachment_warning'] = attachmentError;
      }
      await db
          .into(db.financeObligations)
          .insertOnConflictUpdate(
            FinanceObligationsCompanion.insert(
              id: id,
              identity: current?.identity ?? identity ?? id,
              payload: jsonEncode(chosen),
              status: chosen['status'],
              observedAt:
                  current != null && current.observedAt.isAfter(receivedAt)
                  ? current.observedAt
                  : receivedAt,
              userEdited: Value(current?.userEdited ?? false),
              transactionId: Value(current?.transactionId),
            ),
          );
    }
    await (db.update(
      db.financeMailJobs,
    )..where((j) => j.id.equals(job.id))).write(
      FinanceMailJobsCompanion(
        subject: Value(subject),
        sender: Value(sender),
        messageId: Value(messageId),
        receivedAt: Value(receivedAt),
        status: Value(attachmentError == null ? 'processed' : 'partial'),
        error: Value(attachmentError),
        retryAt: Value(
          attachmentError == null
              ? null
              : DateTime.now().add(const Duration(hours: 2)),
        ),
        observations: Value(jsonEncode(events.map((e) => e.toJson()).toList())),
      ),
    );
  });

  Future<void> correct(
    String id,
    Map<String, dynamic> fields,
  ) => db.transaction(() async {
    final current = await (db.select(
      db.financeObligations,
    )..where((o) => o.id.equals(id))).getSingle();
    final raw = Map<String, dynamic>.from(jsonDecode(current.payload) as Map);
    final validated = FinanceObservation.parse({
      ...raw,
      ...fields,
      'confidence': 1.0,
    });
    // Preserve evidence and audit the previous observation, rather than deleting it.
    final updated = {
      ...validated.toJson(),
      'previous': {...raw}..remove('previous'),
      'review_reason': null,
    };
    await (db.update(
      db.financeObligations,
    )..where((o) => o.id.equals(id))).write(
      FinanceObligationsCompanion(
        payload: Value(jsonEncode(updated)),
        status: Value(validated.status),
        userEdited: const Value(true),
        transactionId: validated.status == 'paid'
            ? const Value.absent()
            : const Value(null),
      ),
    );
  });

  Future<void> linkPayment(
    String id,
    String transactionId,
  ) => db.transaction(() async {
    final row = await (db.select(
      db.financeObligations,
    )..where((o) => o.id.equals(id))).getSingle();
    final event = FinanceObservation.parse(jsonDecode(row.payload));
    final tx = await (db.select(
      db.transactions,
    )..where((t) => t.id.equals(transactionId))).getSingle();
    final used =
        await (db.select(db.financeObligations)..where(
              (o) =>
                  o.transactionId.equals(transactionId) & o.id.equals(id).not(),
            ))
            .get();
    if (used.isNotEmpty ||
        !['expense', 'transfer'].contains(tx.type) ||
        ['quarantined', 'merged', 'duplicate'].contains(tx.status) ||
        event.currency != tx.currencyCode ||
        event.amount == null ||
        (event.amount! - tx.amountSource).abs() >= 0.01) {
      throw const FormatException(
        'Select an unused payment with the same amount and currency.',
      );
    }
    await correct(id, {'status': 'paid', 'payment_evidence': transactionId});
    await (db.update(
      db.financeObligations,
    )..where((o) => o.id.equals(id))).write(
      FinanceObligationsCompanion(transactionId: Value(transactionId)),
    );
  });

  /// Only strong reference evidence may automatically link a bank posting.
  /// Equal amount/day alone produces no automatic "paid" state.
  Future<int> reconcile() => db.transaction(() async {
    var obligations = await all();
    final transactions = await ledger.getAllTransactions();
    final activePayments = {for (final t in transactions) t.id: t};
    for (final obligation in obligations.where(
      (o) => o.transactionId != null && o.status == 'paid',
    )) {
      final payment = activePayments[obligation.transactionId];
      final previous = Map<String, dynamic>.from(
        jsonDecode(obligation.payload) as Map,
      );
      final amount = (previous['amount'] as num?)?.toDouble();
      if (payment != null &&
          ['expense', 'transfer'].contains(payment.type) &&
          payment.currencyCode == previous['currency'] &&
          amount != null &&
          (payment.amountSource - amount).abs() < 0.01) {
        continue;
      }
      await (db.update(
        db.financeObligations,
      )..where((o) => o.id.equals(obligation.id))).write(
        FinanceObligationsCompanion(
          status: const Value('review'),
          transactionId: const Value(null),
          payload: Value(
            jsonEncode({
              ...previous,
              'status': 'review',
              'payment_evidence': null,
              'invalid_payment_evidence': obligation.transactionId,
              'review_reason':
                  'The linked bank payment changed or is no longer active. Verify payment before closing this bill.',
            }),
          ),
        ),
      );
    }
    obligations = await all();
    final consumed = obligations
        .map((o) => o.transactionId)
        .whereType<String>()
        .toSet();
    final candidates = <String, List<Transaction>>{};
    for (final o in obligations.where(
      (o) => ['due', 'scheduled'].contains(o.status),
    )) {
      final event = FinanceObservation.parse(jsonDecode(o.payload));
      final ref = event.data['bill_ref']?.toString().toLowerCase();
      if (ref == null ||
          ref.length < 6 ||
          event.due == null ||
          event.amount == null) {
        continue;
      }
      candidates[o.id] = transactions
          .where(
            (t) =>
                !['merged', 'duplicate', 'quarantined'].contains(t.status) &&
                !consumed.contains(t.id) &&
                ['expense', 'transfer'].contains(t.type) &&
                t.currencyCode == event.currency &&
                (t.amountSource - event.amount!).abs() < 0.01 &&
                RegExp(
                  r'(^|[^a-z0-9])' + RegExp.escape(ref) + r'($|[^a-z0-9])',
                ).hasMatch(t.description.toLowerCase()) &&
                t.transactionDate.difference(event.due!).inDays.abs() <= 35,
          )
          .toList();
    }
    var count = 0;
    for (final o in obligations) {
      final matches = candidates[o.id];
      if (matches == null || matches.length != 1) continue;
      final t = matches.single;
      if (candidates.values
              .where((rows) => rows.any((r) => r.id == t.id))
              .length !=
          1) {
        continue;
      }
      final raw = Map<String, dynamic>.from(jsonDecode(o.payload) as Map);
      await (db.update(
        db.financeObligations,
      )..where((x) => x.id.equals(o.id))).write(
        FinanceObligationsCompanion(
          status: const Value('paid'),
          transactionId: Value(t.id),
          payload: Value(
            jsonEncode({...raw, 'status': 'paid', 'payment_evidence': t.id}),
          ),
        ),
      );
      count++;
    }
    return count;
  });
}
