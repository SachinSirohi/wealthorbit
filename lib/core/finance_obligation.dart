import 'dart:convert';
import 'package:cryptography/cryptography.dart';

Future<String> financeId(String value) async => (await Sha256().hash(
  utf8.encode(value),
)).bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
String financeDay(DateTime value) =>
    '${value.year.toString().padLeft(4, '0')}-${value.month.toString().padLeft(2, '0')}-${value.day.toString().padLeft(2, '0')}';
DateTime? financeDate(Object? value) {
  if (value == null || value == '') return null;
  final s = '$value';
  if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(s)) {
    throw const FormatException('Date must be YYYY-MM-DD.');
  }
  final d = DateTime.tryParse(s);
  if (d == null ||
      financeDay(d) != s ||
      d.year < 2000 ||
      d.year > DateTime.now().year + 30) {
    throw const FormatException('Invalid finance due date.');
  }
  return d;
}

/// One observed obligation or action. No inferred future recurrence or ledger posting.
class FinanceObservation {
  final Map<String, dynamic> data;
  FinanceObservation._(this.data);
  static const kinds = [
    'bill',
    'policy',
    'sip',
    'card',
    'subscription',
    'loan',
    'tax',
    'action',
  ];
  static const statuses = ['due', 'scheduled', 'paid', 'cancelled', 'review'];
  factory FinanceObservation.parse(Map<String, dynamic> raw) {
    final d = Map<String, dynamic>.from(raw);
    for (final key in ['title', 'provider', 'kind', 'status', 'evidence']) {
      if (d[key] is! String || (d[key] as String).trim().isEmpty) {
        throw FormatException('Missing $key in finance extraction.');
      }
      d[key] = (d[key] as String).trim();
    }
    if (!kinds.contains(d['kind']) || !statuses.contains(d['status'])) {
      throw const FormatException('Unknown finance event type.');
    }
    final amount = d['amount'];
    if (amount != null && (amount is! num || !amount.isFinite || amount < 0)) {
      throw const FormatException('Invalid bill amount.');
    }
    final currency = d['currency']?.toString().toUpperCase();
    if (currency != null && !RegExp(r'^[A-Z]{3}$').hasMatch(currency)) {
      throw const FormatException('Invalid bill currency.');
    }
    d['currency'] = currency;
    d['due'] = financeDate(d['due']) == null
        ? null
        : financeDay(financeDate(d['due'])!);
    for (final key in ['account_ref', 'bill_ref', 'cycle']) {
      final value = d[key]?.toString().trim();
      d[key] =
          value == null ||
              ['', 'null', 'unknown', 'n/a'].contains(value.toLowerCase())
          ? null
          : value;
    }
    d['auto_debit'] = d['auto_debit'] == true;
    d['confidence'] = (d['confidence'] is num)
        ? (d['confidence'] as num).toDouble()
        : 0.0;
    if (!(d['confidence'] as double).isFinite ||
        (d['confidence'] as double) < 0 ||
        (d['confidence'] as double) > 1) {
      throw const FormatException('Invalid finance confidence.');
    }
    if ((d['confidence'] as double) < 0.85 ||
        (d['status'] != 'cancelled' &&
            d['kind'] != 'action' &&
            (amount == null || currency == null)) ||
        (['due', 'scheduled'].contains(d['status']) && d['due'] == null)) {
      d['status'] = 'review';
    }
    return FinanceObservation._(d);
  }
  String get status => data['status'];
  double? get amount => (data['amount'] as num?)?.toDouble();
  String? get currency => data['currency'];
  DateTime? get due => financeDate(data['due']);
  String get title => data['title'];
  bool get autoDebit => data['auto_debit'] == true;
  String? get identity {
    String norm(dynamic v) => '$v'.toLowerCase().replaceAll(RegExp(r'\s+'), '');
    final bill = data['bill_ref'];
    final account = data['account_ref'];
    // A policy/account reference repeats each year/month; never use it alone.
    final cycle = data['cycle'] ?? data['due'];
    if (bill == null && (account == null || cycle == null)) return null;
    return [
      data['provider'],
      data['kind'],
      account ?? '',
      bill ?? cycle,
    ].map(norm).join('|');
  }

  Map<String, dynamic> toJson() => Map<String, dynamic>.from(data);
}

/// Deterministic cash requirements: mixed currencies are never added together.
Map<String, double> financeDueTotals(
  Iterable<FinanceObservation> items,
  DateTime now,
  int days,
) {
  final start = DateTime(now.year, now.month, now.day);
  final end = DateTime(now.year, now.month, now.day + days);
  final totals = <String, double>{};
  for (final item in items) {
    if (!['due', 'scheduled'].contains(item.status) ||
        item.due == null ||
        item.due!.isBefore(start) ||
        item.due!.isAfter(end) ||
        item.amount == null ||
        item.currency == null) {
      continue;
    }
    totals.update(
      item.currency!,
      (v) => v + item.amount!,
      ifAbsent: () => item.amount!,
    );
  }
  return totals;
}

String? financeReminderStage(
  FinanceObservation item,
  DateTime now,
  int leadDays,
) {
  if (!['due', 'scheduled'].contains(item.status) || item.due == null) {
    return null;
  }
  final today = DateTime(now.year, now.month, now.day);
  final days = DateTime.utc(
    item.due!.year,
    item.due!.month,
    item.due!.day,
  ).difference(DateTime.utc(today.year, today.month, today.day)).inDays;
  // Older unmatched bills remain in the summary; a historical backfill must not flood alerts.
  if (days < -14) return null;
  if (days < 0) return item.autoDebit ? 'confirmation' : 'overdue';
  if (days == 0) return 'today';
  if (days <= 1) return 'tomorrow';
  if (days <= leadDays) return 'upcoming';
  return null;
}
