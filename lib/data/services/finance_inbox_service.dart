import 'dart:convert';
import 'package:drift/drift.dart';
import 'package:html/parser.dart' as html;
import 'package:workmanager/workmanager.dart';
import '../../core/finance_obligation.dart';
import '../../core/safe_errors.dart';
import '../../core/statement_document.dart';
import '../database/database.dart';
import '../repositories/app_repository.dart';
import '../repositories/finance_inbox_repository.dart';
import 'extraction_lease.dart';
import 'finance_mail_extractor.dart';
import 'imap_service.dart';
import 'notification_service.dart';
import 'pdf_extraction_service.dart';
import 'secure_vault.dart';

class FinanceInboxService {
  static const scanTask = 'finance_inbox_daily';
  static const reminderTask = 'finance_inbox_reminders';

  static Future<void> register() async {
    await Workmanager().registerPeriodicTask(
      scanTask,
      scanTask,
      frequency: const Duration(hours: 24),
      constraints: Constraints(
        networkType: NetworkType.connected,
        requiresBatteryNotLow: true,
      ),
    );
    // Reminders for known obligations do not require a working mail connection.
    await Workmanager().registerPeriodicTask(
      reminderTask,
      reminderTask,
      frequency: const Duration(hours: 24),
    );
  }

  static Future<void> configure(bool enabled) async {
    if (enabled) {
      await register();
    } else {
      await Workmanager().cancelByUniqueName(scanTask);
      await Workmanager().cancelByUniqueName(reminderTask);
    }
  }

  static Future<void> scan({
    Duration budget = const Duration(minutes: 8),
    void Function(String)? progress,
  }) async {
    final existing = AppRepository.database;
    final db = existing ?? AppDatabase();
    final repo = FinanceInboxRepository(db);
    final start = DateTime.now();
    final deadline = start.add(budget);
    final lease = ExtractionLease(
      repo.ledger,
      '${start.microsecondsSinceEpoch}',
      storageKey: 'finance_inbox_lease',
    );
    var acquired = false;
    var deferred = false;
    var processed = 0;
    try {
      if (!await repo.ledger.getBoolSetting(
        'finance_inbox_enabled',
        defaultValue: true,
      )) {
        return;
      }
      acquired = await lease.acquire(
        start,
        budget + const Duration(minutes: 5),
      );
      if (!acquired) {
        progress?.call('Finance inbox is already syncing.');
        return;
      }
      final accounts = await SecureVault.getEmailAccounts();
      if (accounts.isEmpty) {
        throw StateError('Connect a mailbox in Statements & Automation first.');
      }
      final lookback =
          int.tryParse(
            await repo.ledger.getAppSetting('finance_lookback_days') ?? '',
          ) ??
          30;
      final errors = <String>[];
      for (final account in accounts) {
        if (DateTime.now().isAfter(
          deadline.subtract(const Duration(seconds: 40)),
        )) {
          deferred = true;
          break;
        }
        final imap = ImapService(
          account: account,
          responseTimeout: const Duration(seconds: 90),
        );
        try {
          progress?.call('Finding new emails in ${account.email}');
          if (!await imap.connect()) {
            throw StateError(
              'Cannot connect to ${account.email}. Check email credentials or network.',
            );
          }
          final folder = await imap.selectFinanceMailbox();
          final epoch = folder.uidValidity!;
          final cursorKey =
              'finance_cursor_${await financeId('${account.email}|${folder.path}|$epoch')}';
          final cursor =
              int.tryParse(await repo.ledger.getAppSetting(cursorKey) ?? '') ??
              0;
          if (folder.uidNext == null) {
            throw StateError(
              'Mailbox did not supply UIDNEXT; scan will retry without advancing.',
            );
          }
          final upper = folder.uidNext! - 1;
          final uids = await imap.financeUids(
            after: cursor,
            upper: upper,
            since: start.subtract(Duration(days: lookback)),
          );
          await repo.enqueue(
            mailbox: account.email,
            folder: folder.path,
            epoch: epoch,
            uids: uids,
            cursorKey: cursorKey,
            cursor: upper > cursor ? upper : cursor,
          );
          // Old UID epochs cannot be fetched from a rebuilt mailbox. Keep them visible.
          await (db.update(db.financeMailJobs)..where(
                (j) =>
                    j.mailbox.equals(account.email) &
                    j.folder.equals(folder.path) &
                    j.epoch.equals(epoch).not() &
                    j.status.isIn(['pending', 'failed', 'partial']),
              ))
              .write(
                const FinanceMailJobsCompanion(
                  status: Value('failed'),
                  attempts: Value(5),
                  error: Value(
                    'Mailbox identifiers changed. Use a historical rescan to rediscover this email.',
                  ),
                ),
              );
          final jobs = await repo.ready(
            account.email,
            folder.path,
            epoch,
            DateTime.now(),
          );
          for (final job in jobs) {
            if (!await repo.ledger.getBoolSetting(
              'finance_inbox_enabled',
              defaultValue: true,
            )) {
              break;
            }
            if (DateTime.now().isAfter(
              deadline.subtract(const Duration(seconds: 40)),
            )) {
              deferred = true;
              break;
            }
            progress?.call('Reading email ${++processed} · ${account.email}');
            await (db.update(
              db.financeMailJobs,
            )..where((j) => j.id.equals(job.id))).write(
              FinanceMailJobsCompanion(attempts: Value(job.attempts + 1)),
            );
            try {
              final message = await imap.fetchFullMessage(job.uid);
              if (message == null) {
                throw StateError(
                  'Email download failed or message was removed.',
                );
              }
              final subject = message.decodeSubject() ?? '(No subject)';
              final sender = message.from?.map((a) => a.email).join(', ') ?? '';
              final received = message.decodeDate();
              if (received == null) {
                throw const FormatException(
                  'Email has no readable sent date; review the source.',
                );
              }
              final messageId = message.getHeaderValue('message-id');
              final header =
                  'From: $sender\nMailbox: ${account.email}\nSubject: $subject\nEmail date: ${received.toIso8601String()}\nOutgoing: ${sender.toLowerCase() == account.email.toLowerCase()}';
              final plain = message.decodeTextPlainPart();
              final parsedHtml = html.parse(message.decodeTextHtmlPart() ?? '');
              for (final element in parsedHtml.querySelectorAll(
                'script,style',
              )) {
                element.remove();
              }
              final body = plain?.trim().isNotEmpty == true
                  ? plain!
                  : parsedHtml.body?.text ?? '';
              final extractor = FinanceMailExtractor(repo.ledger);
              final events = await extractor.extract(
                '$subject\n$body',
                sourceKey: job.id,
                header: header,
                deadline: deadline,
              );
              String? attachmentError;
              final unsupported = imap
                  .getAttachmentInfo(message)
                  .where(
                    (a) =>
                        !a.filename.toLowerCase().endsWith('.pdf') &&
                        !a.contentType.toLowerCase().contains('pdf') &&
                        !a.contentType.toLowerCase().startsWith('text/'),
                  )
                  .toList();
              if (extractor.financeRelated && unsupported.isNotEmpty) {
                attachmentError =
                    'Attachment format needs manual review: ${unsupported.map((a) => a.filename).join(', ')}. This scan reads email text and text-based PDFs.';
              }
              try {
                final pdfs = await imap.extractPdfAttachments(message);
                for (var p = 0; p < pdfs.length; p++) {
                  String? text;
                  try {
                    text = await PdfExtractionService.extractText(pdfs[p]);
                  } catch (e) {
                    if (!safeErrorMessage(
                      e,
                    ).toLowerCase().contains('password')) {
                      rethrow;
                    }
                    for (final password
                        in await SecureVault.getKnownPdfPasswords()) {
                      try {
                        text = await PdfExtractionService.extractText(
                          pdfs[p],
                          password: password,
                        );
                        break;
                      } catch (_) {
                        /* try next stored password */
                      }
                    }
                    if (text == null) {
                      throw const FormatException(
                        'PDF password required. Save its password in Statements & Automation and retry.',
                      );
                    }
                  }
                  if (text == null || text.contains('[NO READABLE TEXT')) {
                    throw const FormatException(
                      'PDF contains a scanned or unreadable page; OCR is required.',
                    );
                  }
                  events.addAll(
                    await extractor.extract(
                      text,
                      sourceKey: '${job.id}_pdf$p',
                      header: header,
                      deadline: deadline,
                    ),
                  );
                }
              } on ExtractionDeferred {
                rethrow;
              } catch (e) {
                attachmentError = safeErrorMessage(e);
              }
              await repo.ingest(
                job,
                subject: subject,
                sender: sender,
                messageId: messageId,
                receivedAt: received,
                events: events,
                attachmentError: attachmentError,
              );
            } on ExtractionDeferred {
              await (db.update(
                db.financeMailJobs,
              )..where((j) => j.id.equals(job.id))).write(
                FinanceMailJobsCompanion(attempts: Value(job.attempts)),
              );
              deferred = true;
              break;
            } catch (e) {
              await (db.update(
                db.financeMailJobs,
              )..where((j) => j.id.equals(job.id))).write(
                FinanceMailJobsCompanion(
                  status: const Value('failed'),
                  error: Value(safeErrorMessage(e)),
                  retryAt: Value(
                    DateTime.now().add(
                      Duration(minutes: 15 * (1 << job.attempts)),
                    ),
                  ),
                ),
              );
            } finally {
              imap.releaseMessage(job.uid);
            }
          }
        } catch (e) {
          errors.add(safeErrorMessage(e));
        } finally {
          await imap.disconnect();
        }
      }
      await repo.reconcile();
      await repo.ledger.setAppSetting(
        'finance_last_scan',
        jsonEncode({
          'at': DateTime.now().toIso8601String(),
          'processed': processed,
          'pending': await repo.pendingCount(),
          'errors': errors,
          'paused': deferred,
        }),
      );
      await deliver(repo);
      progress?.call(
        deferred
            ? 'Saved progress. Remaining emails will resume in the background.'
            : 'Finance inbox updated.',
      );
      if (errors.isNotEmpty) throw StateError(errors.join('\n'));
    } finally {
      try {
        if (acquired) await lease.release();
        if (deferred) {
          await Workmanager().registerOneOffTask(
            'finance_resume_${DateTime.now().millisecondsSinceEpoch}',
            scanTask,
            initialDelay: const Duration(minutes: 1),
            constraints: Constraints(networkType: NetworkType.connected),
          );
        }
      } finally {
        if (existing == null) await db.close();
      }
    }
  }

  static Future<void> reminders() async {
    final existing = AppRepository.database;
    final db = existing ?? AppDatabase();
    try {
      await deliver(FinanceInboxRepository(db));
    } finally {
      if (existing == null) await db.close();
    }
  }

  static Future<void> deliver(
    FinanceInboxRepository repo, {
    DateTime? at,
    bool notifications = true,
    Future<void> Function(int id, String title, String body)? notify,
  }) async {
    if (notifications &&
        !await repo.ledger.getBoolSetting(
          'finance_inbox_enabled',
          defaultValue: true,
        )) {
      return;
    }
    final now = at ?? DateTime.now();
    final day = financeDay(now);
    await repo.collapseReferenceFreeRenewalDuplicates();
    await repo.reconcile();
    final rows = await repo.all();
    final items = rows
        .map((o) => FinanceObservation.parse(jsonDecode(o.payload)))
        .toList();
    final totals = financeDueTotals(items, now, 7);
    final review = rows.where((o) => o.status == 'review').length;
    final overdue = items
        .where(
          (o) =>
              ['due', 'scheduled'].contains(o.status) &&
              o.due != null &&
              o.due!.isBefore(DateTime(now.year, now.month, now.day)),
        )
        .length;
    final paid = rows
        .where(
          (o) =>
              o.status == 'paid' && financeDay(o.observedAt.toLocal()) == day,
        )
        .length;
    final pending = await repo.pendingCount();
    final scan = await repo.ledger.getAppSetting('finance_last_scan');
    final scanErrors = scan == null
        ? 0
        : ((jsonDecode(scan)['errors'] as List?)?.length ?? 0);
    final actions =
        items
            .where((i) => ['due', 'scheduled', 'review'].contains(i.status))
            .toList()
          ..sort(
            (a, b) =>
                (a.due ?? DateTime(2100)).compareTo(b.due ?? DateTime(2100)),
          );
    final nextActions = actions
        .take(3)
        .map(
          (i) =>
              '${i.title}${i.due == null ? ' (review)' : ' (${financeDay(i.due!)})'}',
        )
        .join('; ');
    final body =
        'Next 7 days: ${totals.isEmpty ? 'no confirmed dues' : totals.entries.map((e) => '${e.key} ${e.value.toStringAsFixed(2)}').join(' · ')}. '
        '${nextActions.isEmpty ? '' : 'Next actions: $nextActions. '}$overdue past due / awaiting confirmation. $review need review. $paid payment confirmations received today. $pending emails await processing. ${scanErrors > 0 ? '$scanErrors mailbox errors; summary may be incomplete.' : ''}';
    await repo.ledger.setAppSetting(
      'finance_digest',
      jsonEncode({
        'day': day,
        'body': body,
        'generated': now.toIso8601String(),
      }),
    );
    if (!notifications ||
        !await repo.ledger.getBoolSetting(
          'finance_reminders_enabled',
          defaultValue: true,
        )) {
      return;
    }
    final send =
        notify ??
        (id, title, body) => NotificationService().showFinanceInbox(
          id: id,
          title: title,
          body: body,
        );
    final lead =
        int.tryParse(
          await repo.ledger.getAppSetting('finance_reminder_lead') ?? '',
        ) ??
        7;
    final noticeLease = ExtractionLease(
      repo.ledger,
      '${DateTime.now().microsecondsSinceEpoch}',
      storageKey: 'finance_notice_lease',
    );
    if (!await noticeLease.acquire(
      DateTime.now(),
      const Duration(minutes: 3),
    )) {
      return;
    }
    try {
      for (var i = 0; i < rows.length; i++) {
        final item = items[i];
        final stage = financeReminderStage(item, now, lead);
        if (stage == null) continue;
        final key =
            'finance_notice_${await financeId('${rows[i].id}|${item.due}|${item.amount}|$stage')}';
        if (await repo.ledger.getAppSetting(key) != null) continue;
        final id = int.parse((await financeId(key)).substring(0, 7), radix: 16);
        await send(
          id,
          '${item.title} · $stage',
          '${item.currency ?? ''} ${item.amount?.toStringAsFixed(2) ?? 'Amount needs review'} · Due ${financeDay(item.due!)}. '
              '${item.autoDebit ? (stage == 'confirmation' ? 'Check whether the scheduled debit completed.' : 'Ensure sufficient balance for the scheduled debit.') : 'Check the bill and pay if still outstanding.'}',
        );
        await repo.ledger.setAppSetting(key, day);
      }
      if (await repo.ledger.getAppSetting('finance_digest_sent') != day) {
        await send(417001, 'Your daily finance inbox', body);
        await repo.ledger.setAppSetting('finance_digest_sent', day);
      }
    } finally {
      await noticeLease.release();
    }
  }
}
