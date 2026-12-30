class TransactionSemantics {
  static final RegExp _refund = RegExp(
    r'refund|reversal|reversed|cashback|cash back|chargeback|charge back|'
    r'goods return|returned|credit adjustment|waiver|dispute|'
    r'payment returned|autopay returned|rev-payment',
    caseSensitive: false,
  );

  static final RegExp _cardPayment = RegExp(
    r'credit card.{0,24}(?:payment|pymt|autopay)|'
    r'card bill.{0,16}(?:payment|pay)|'
    r'\bcc payment\b|\bcard payment\b|\bbppy\b.{0,20}(?:pymt|payment)|'
    r'\bcc\s+[x*0-9]{4,}.{0,24}\bautopay\b|'
    r'\bautopay\b.{0,24}\bcc\s+[x*0-9]{4,}',
    caseSensitive: false,
  );

  static final RegExp _cardCredit = RegExp(
    r'payment received|payment thank you|autopay thank you|'
    r'neft payment received|upi.{0,20}(?:cred|credit).{0,20}card bill',
    caseSensitive: false,
  );

  static bool isRefund(String text) => _refund.hasMatch(text);

  /// Evidence that a bank/wallet line is funding a credit card. This is
  /// deliberately narrower than a generic "payment" or "autopay" match.
  static bool isBankCardPayment(String text) =>
      !_refund.hasMatch(text) && _cardPayment.hasMatch(text);

  /// Repayment evidence printed on either side of the movement.
  static bool isCardPayment(String text) =>
      !_refund.hasMatch(text) &&
      (_cardPayment.hasMatch(text) || _cardCredit.hasMatch(text));
}
