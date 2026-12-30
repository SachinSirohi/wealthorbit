import 'amount_sanity.dart';
import 'statement_date.dart';

/// Fail closed before replacing any prior statement version.
String? validateStatementRows(
  List<Map<String, dynamic>> rows, {
  required String currency,
  required bool isCard,
  double? opening,
  double? closing,
  DateTime? closingDate,
}) {
  double movement = 0;
  for (final row in rows) {
    final amount = (row['amount'] as num?)?.toDouble();
    final date = StatementDate.parse('${row['date'] ?? ''}');
    final code = row['currency']?.toString().toUpperCase();
    if (code != null && code.isNotEmpty && code != currency) {
      return 'Statement currency does not match the account.';
    }
    if (amount == null ||
        !amount.isFinite ||
        amount <= 0 ||
        !AmountSanity.isPlausible(amount, currency)) {
      return 'Statement contains an invalid amount. Existing transactions were preserved.';
    }
    if (date == null || (closingDate != null && date.isAfter(closingDate))) {
      return 'Statement contains an unreadable or out-of-period date. Existing transactions were preserved.';
    }
    final type = '${row['type'] ?? ''}'.toLowerCase();
    if (![
      'income',
      'expense',
      'credit',
      'debit',
      'refund',
      'deposit',
      'withdrawal',
      'payment',
      'purchase',
    ].contains(type)) {
      return 'Statement contains an unknown transaction direction.';
    }
    movement += ['income', 'credit', 'refund', 'deposit'].contains(type)
        ? amount
        : -amount;
  }
  if (opening != null && closing != null) {
    final signedOpening = isCard ? -opening : opening;
    final signedClosing = isCard ? -closing : closing;
    if (!signedOpening.isFinite ||
        !signedClosing.isFinite ||
        (signedOpening + movement - signedClosing).abs() > 0.02) {
      return 'Statement does not balance: opening plus credits minus debits must equal closing. Existing transactions were preserved.';
    }
  }
  return null;
}
