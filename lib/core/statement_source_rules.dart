final RegExp _statementSubject = RegExp(
  r'statement|e-?statement|summary|transaction|credit card|bank|portfolio|'
  r'holding|\bdemat\b|\bfolio\b|\bcas\b|\be-?cas\b|\bnps\b',
  caseSensitive: false,
);

final RegExp _strongStatementSubject = RegExp(
  r'(?:bank|account|credit card|card|portfolio|holding|demat|folio|nps)'
  r'.{0,24}(?:statement|summary)|'
  r'(?:statement|summary).{0,24}(?:bank|account|credit card|card|portfolio)|'
  r'\b(?:e-?cas|consolidated account statement)\b',
  caseSensitive: false,
);

final RegExp _financialSender = RegExp(
  r'bank|wio|deem|card|credit|zerodha|reportsmailer|cdsl|nsdl|cams|nps|'
  r'kfin|broker|invest|wealth|statement|fi\.money|federal|rakbank|'
  r'emiratesnbd|hdfc|kotak|axisbank|sbi',
  caseSensitive: false,
);

final RegExp _nonLedgerSender = RegExp(
  r'insurance|maxlife|policy|survey|police|government|newsletter|marketing',
  caseSensitive: false,
);

bool isLikelyFinancialStatementSender(String sender) =>
    !_nonLedgerSender.hasMatch(sender) && _financialSender.hasMatch(sender);

bool looksLikeStatementEmail(String sender, String subject) {
  if (_nonLedgerSender.hasMatch(sender)) return false;
  if (!_statementSubject.hasMatch(subject)) return false;
  return _strongStatementSubject.hasMatch(subject) ||
      isLikelyFinancialStatementSender(sender);
}
