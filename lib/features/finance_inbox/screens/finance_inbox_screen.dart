import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';
import '../../../../core/finance_obligation.dart';
import '../../../../core/theme/wo_design.dart';
import '../../../../data/database/database.dart';
import '../../../../data/repositories/app_repository.dart';
import '../../../../data/repositories/finance_inbox_repository.dart';
import '../../../../data/services/finance_inbox_service.dart';

class FinanceInboxScreen extends StatefulWidget {
  final FinanceInboxRepository? repository;
  const FinanceInboxScreen({super.key, this.repository});
  @override
  State<FinanceInboxScreen> createState() => _FinanceInboxScreenState();
}

class _FinanceInboxScreenState extends State<FinanceInboxScreen> {
  FinanceInboxRepository? _repo;
  List<FinanceObligation> _rows = [];
  List<FinanceMailJob> _issues = [];
  bool _loading = true, _syncing = false, _enabled = true, _reminders = true;
  int _lead = 7, _filter = 0, _pending = 0;
  String? _digest, _scan, _error;
  String _progress = '';
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      if (_repo == null) {
        if (widget.repository != null) {
          _repo = widget.repository;
        } else {
          await AppRepository.getInstance();
          _repo = FinanceInboxRepository(AppRepository.database!);
        }
      }
      await FinanceInboxService.deliver(_repo!, notifications: false);
      final rows = await _repo!.all();
      final issues = await _repo!.issues();
      final pending = await _repo!.pendingCount();
      final digest = await _repo!.ledger.getAppSetting('finance_digest');
      final scan = await _repo!.ledger.getAppSetting('finance_last_scan');
      final enabled = await _repo!.ledger.getBoolSetting(
        'finance_inbox_enabled',
        defaultValue: true,
      );
      final reminders = await _repo!.ledger.getBoolSetting(
        'finance_reminders_enabled',
        defaultValue: true,
      );
      final lead =
          int.tryParse(
            await _repo!.ledger.getAppSetting('finance_reminder_lead') ?? '',
          ) ??
          7;
      if (!mounted) return;
      setState(() {
        _rows = rows;
        _issues = issues;
        _pending = pending;
        _enabled = enabled;
        _reminders = reminders;
        _lead = [3, 7, 14].contains(lead) ? lead : 7;
        _loading = false;
        _error = null;
        _digest = digest == null
            ? null
            : '${jsonDecode(digest)['day']}\n${jsonDecode(digest)['body']}';
        _scan = scan == null
            ? null
            : 'Last scan: ${jsonDecode(scan)['at']}\n${(jsonDecode(scan)['errors'] as List? ?? []).join('\n')}';
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = '$e';
          _loading = false;
        });
      }
    }
  }

  Future<void> _sync() async {
    setState(() {
      _syncing = true;
      _progress = 'Connecting…';
    });
    try {
      await FinanceInboxService.scan(
        budget: const Duration(minutes: 20),
        progress: (value) {
          if (mounted) setState(() => _progress = value);
        },
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('$e')));
      }
    } finally {
      if (mounted) {
        setState(() => _syncing = false);
        await _load();
      }
    }
  }

  Future<void> _setting(String key, String value) async {
    await _repo!.ledger.setAppSetting(key, value);
    if (key == 'finance_inbox_enabled') {
      try {
        await FinanceInboxService.configure(value == 'true');
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text('Background scheduling needs attention: $e'),
            ),
          );
        }
      }
    }
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final observations = _rows
        .map((r) => FinanceObservation.parse(jsonDecode(r.payload)))
        .toList();
    final visible = _rows
        .where(
          (r) => _filter == 0
              ? ['due', 'scheduled'].contains(r.status)
              : _filter == 1
              ? r.status == 'review'
              : ['paid', 'cancelled'].contains(r.status),
        )
        .toList();
    visible.sort(
      (a, b) => (financeDate(jsonDecode(a.payload)['due']) ?? DateTime(2100))
          .compareTo(
            financeDate(jsonDecode(b.payload)['due']) ?? DateTime(2100),
          ),
    );
    return Scaffold(
      backgroundColor: WoColors.bg,
      appBar: AppBar(
        title: const Text('Finance inbox'),
        actions: [
          IconButton(
            tooltip: 'Refresh',
            onPressed: _syncing ? null : _load,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: _load,
              child: ListView(
                padding: const EdgeInsets.all(16),
                children: [
                  if (_error != null)
                    Text(_error!, style: const TextStyle(color: Colors.red)),
                  Text(
                    'Your bills, commitments and next actions',
                    style: Theme.of(context).textTheme.titleLarge,
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Your AI reads new emails and PDFs daily. Gmail includes archived mail. The first scan covers 30 days; unrelated emails are processed once. Bills do not create ledger expenses.',
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Daily email analysis'),
                    value: _enabled,
                    onChanged: _syncing
                        ? null
                        : (v) => _setting('finance_inbox_enabled', '$v'),
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Payment reminders & daily summary'),
                    subtitle: const Text(
                      'Android chooses background run times. Auto-debits prompt you to keep funds available.',
                    ),
                    value: _reminders,
                    onChanged: (v) =>
                        _setting('finance_reminders_enabled', '$v'),
                  ),
                  Row(
                    children: [
                      const Expanded(child: Text('First reminder')),
                      DropdownButton<int>(
                        value: _lead,
                        items: [3, 7, 14]
                            .map(
                              (d) => DropdownMenuItem(
                                value: d,
                                child: Text('$d days before'),
                              ),
                            )
                            .toList(),
                        onChanged: (v) {
                          if (v != null) {
                            _setting('finance_reminder_lead', '$v');
                          }
                        },
                      ),
                    ],
                  ),
                  const Text(
                    'Also reminds you one day before, on the due date, and once if overdue or awaiting auto-debit confirmation.',
                  ),
                  const SizedBox(height: 12),
                  FilledButton.icon(
                    onPressed: _syncing || !_enabled ? null : _sync,
                    icon: const Icon(Icons.sync),
                    label: Text(_syncing ? _progress : 'Scan new emails now'),
                  ),
                  if (_syncing) const LinearProgressIndicator(),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: PopupMenuButton<int>(
                      enabled: !_syncing && _enabled,
                      onSelected: (days) async {
                        await _repo!.discoverOlder(days);
                        await _sync();
                      },
                      itemBuilder: (_) => [90, 365, 1095]
                          .map(
                            (d) => PopupMenuItem(
                              value: d,
                              child: Text('Scan the last $d days'),
                            ),
                          )
                          .toList(),
                      child: const Padding(
                        padding: EdgeInsets.symmetric(vertical: 12),
                        child: Text(
                          'Find policies and bills in older emails ▾',
                        ),
                      ),
                    ),
                  ),
                  if (_scan != null)
                    Text(_scan!, style: Theme.of(context).textTheme.bodySmall),
                  if (_pending > 0)
                    Text(
                      '$_pending emails still need processing. The summary may be incomplete.',
                    ),
                  if (_digest != null)
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: Text(_digest!),
                      ),
                    ),
                  const SizedBox(height: 16),
                  Text(
                    'Known upcoming payments',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  for (final days in [7, 30, 90])
                    Builder(
                      builder: (context) {
                        final totals = financeDueTotals(
                          observations,
                          DateTime.now(),
                          days,
                        );
                        return ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text('Next $days days'),
                          subtitle: Text(
                            totals.isEmpty
                                ? 'No confirmed unpaid amounts'
                                : totals.entries
                                      .map(
                                        (e) =>
                                            '${e.key} ${e.value.toStringAsFixed(2)}',
                                      )
                                      .join(' · '),
                          ),
                        );
                      },
                    ),
                  const Text(
                    'Currencies are shown separately. Review items and overdue amounts are listed below, outside these upcoming totals.',
                  ),
                  if (_issues.isNotEmpty)
                    ExpansionTile(
                      title: Text('${_issues.length} emails need attention'),
                      children: [
                        for (final issue in _issues)
                          ListTile(
                            title: Text(issue.subject),
                            subtitle: Text(
                              '${issue.mailbox}\n${issue.error ?? 'Retry extraction'}',
                            ),
                          ),
                        TextButton(
                          onPressed: _syncing
                              ? null
                              : () async {
                                  await _repo!.retry();
                                  await _sync();
                                },
                          child: const Text('Retry incomplete emails'),
                        ),
                      ],
                    ),
                  const SizedBox(height: 16),
                  Wrap(
                    spacing: 8,
                    children: List.generate(
                      3,
                      (i) => ChoiceChip(
                        label: Text(
                          ['Upcoming & overdue', 'Review', 'History'][i],
                        ),
                        selected: _filter == i,
                        onSelected: (_) => setState(() => _filter = i),
                      ),
                    ),
                  ),
                  const SizedBox(height: 12),
                  if (visible.isEmpty)
                    Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        _rows.isEmpty
                            ? 'Your finance inbox is empty. Scan your email to find bills, policy renewals, SIPs and actions.'
                            : 'No items in this view.',
                      ),
                    ),
                  for (final row in visible) _tile(row),
                  const SizedBox(height: 30),
                ],
              ),
            ),
    );
  }

  Widget _tile(FinanceObligation row) {
    final data = Map<String, dynamic>.from(jsonDecode(row.payload));
    final item = FinanceObservation.parse(data);
    final stage = financeReminderStage(item, DateTime.now(), _lead);
    return Card(
      child: ListTile(
        isThreeLine: true,
        title: Text(item.title),
        subtitle: Text(
          '${data['provider']} · ${data['kind']}\n${item.due == null ? 'Date needs review' : 'Due ${financeDay(item.due!)}'} · ${stage ?? row.status}${item.autoDebit ? ' · Auto-debit' : ''}',
        ),
        trailing: Text(
          item.amount == null
              ? 'Amount unknown'
              : '${item.currency ?? ''}\n${item.amount!.toStringAsFixed(2)}',
        ),
        onTap: () => _details(row),
      ),
    );
  }

  Future<void> _details(FinanceObligation row) async {
    final data = Map<String, dynamic>.from(jsonDecode(row.payload));
    await showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(data['title'], style: Theme.of(ctx).textTheme.titleLarge),
              Text('${data['provider']} · ${row.status}'),
              if (data['review_reason'] != null) Text(data['review_reason']),
              if (data['attachment_warning'] != null)
                Text(
                  'Attachment needs attention: ${data['attachment_warning']}',
                ),
              if (row.transactionId != null)
                Text('Matched bank transaction: ${row.transactionId}'),
              const SizedBox(height: 12),
              for (final source in (data['sources'] as List? ?? []))
                Card(
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${source['subject']}\n${source['sender']}\n${source['received']}',
                        ),
                        Text('“${source['evidence']}”'),
                        Wrap(
                          children: [
                            if (source['message_id'] != null)
                              TextButton(
                                onPressed: () async {
                                  final query =
                                      'rfc822msgid:${source['message_id'].toString().replaceAll(RegExp(r'[<>]'), '')}';
                                  final uri =
                                      Uri.https('mail.google.com', '/mail/', {
                                        'authuser': '${source['mailbox']}',
                                      }).replace(
                                        fragment:
                                            'search/$query',
                                      );
                                  if (!await launchUrl(
                                        uri,
                                        mode: LaunchMode.externalApplication,
                                      ) &&
                                      mounted) {
                                    ScaffoldMessenger.of(context).showSnackBar(
                                      const SnackBar(
                                        content: Text(
                                          'Could not open Gmail. Copy the email reference instead.',
                                        ),
                                      ),
                                    );
                                  }
                                },
                                child: const Text('Find in Gmail'),
                              ),
                            TextButton(
                              onPressed: () => Clipboard.setData(
                                ClipboardData(
                                  text:
                                      '${source['mailbox']}\n${source['subject']}\n${source['message_id'] ?? ''}',
                                ),
                              ),
                              child: const Text('Copy email reference'),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              Wrap(
                spacing: 8,
                children: [
                  FilledButton(
                    onPressed: () {
                      Navigator.pop(ctx);
                      _edit(row);
                    },
                    child: const Text('Review / correct'),
                  ),
                  OutlinedButton(
                    onPressed: () {
                      Navigator.pop(ctx);
                      _link(row);
                    },
                    child: const Text('Match a payment'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _edit(FinanceObligation row) async {
    final data = Map<String, dynamic>.from(jsonDecode(row.payload));
    final title = TextEditingController(text: data['title']);
    final amount = TextEditingController(text: '${data['amount'] ?? ''}');
    final currency = TextEditingController(text: data['currency'] ?? '');
    final due = TextEditingController(text: data['due'] ?? '');
    var status = row.status;
    var automatic = data['auto_debit'] == true;
    final save = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, change) => AlertDialog(
          title: const Text('Correct this item'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: title,
                  decoration: const InputDecoration(labelText: 'Title'),
                ),
                TextField(
                  controller: amount,
                  keyboardType: const TextInputType.numberWithOptions(
                    decimal: true,
                  ),
                  decoration: const InputDecoration(labelText: 'Amount'),
                ),
                TextField(
                  controller: currency,
                  decoration: const InputDecoration(
                    labelText: 'Currency (AED, INR…)',
                  ),
                ),
                TextField(
                  controller: due,
                  decoration: const InputDecoration(
                    labelText: 'Due date (YYYY-MM-DD)',
                  ),
                ),
                DropdownButton<String>(
                  isExpanded: true,
                  value: status,
                  items: FinanceObservation.statuses
                      .map((s) => DropdownMenuItem(value: s, child: Text(s)))
                      .toList(),
                  onChanged: (v) => change(() => status = v!),
                ),
                SwitchListTile(
                  title: const Text('Automatic debit'),
                  value: automatic,
                  onChanged: (v) => change(() => automatic = v),
                ),
                const Text(
                  'Confirming paid records your correction; it does not add a transaction. Choose cancelled for an irrelevant or withdrawn item.',
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Save'),
            ),
          ],
        ),
      ),
    );
    if (save == true) {
      try {
        await _repo!.correct(row.id, {
          'title': title.text.trim(),
          'amount': amount.text.trim().isEmpty
              ? null
              : double.parse(amount.text),
          'currency': currency.text.trim().isEmpty
              ? null
              : currency.text.trim().toUpperCase(),
          'due': due.text.trim().isEmpty ? null : due.text.trim(),
          'status': status,
          'auto_debit': automatic,
        });
        await _load();
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('$e')));
        }
      }
    }
    title.dispose();
    amount.dispose();
    currency.dispose();
    due.dispose();
  }

  Future<void> _link(FinanceObligation row) async {
    final item = FinanceObservation.parse(jsonDecode(row.payload));
    final transactions = (await _repo!.ledger.getAllTransactions())
        .where(
          (t) =>
              ['expense', 'transfer'].contains(t.type) &&
              !['merged', 'duplicate', 'quarantined'].contains(t.status) &&
              t.currencyCode == item.currency &&
              item.amount != null &&
              (t.amountSource - item.amount!).abs() < 0.01,
        )
        .toList();
    if (!mounted) return;
    final selected = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('Select matching bank payment'),
        children: [
          if (transactions.isEmpty)
            const Padding(
              padding: EdgeInsets.all(20),
              child: Text(
                'No bank payments match this amount and currency. Import the statement or correct the bill first.',
              ),
            ),
          for (final t in transactions)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, t.id),
              child: Text(
                '${t.description}\n${financeDay(t.transactionDate)} · ${t.currencyCode} ${t.amountSource.toStringAsFixed(2)} · ${t.accountId}',
              ),
            ),
        ],
      ),
    );
    if (selected != null) {
      try {
        await _repo!.linkPayment(row.id, selected);
        await _load();
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(
            context,
          ).showSnackBar(SnackBar(content: Text('$e')));
        }
      }
    }
  }
}
