/// Never persist PDF library exception arguments: they contain attempted passwords.
String safeErrorMessage(Object error) {
  final text = error.toString();
  if (RegExp(
    r'password|encrypted document',
    caseSensitive: false,
  ).hasMatch(text)) {
    return 'PDF password required or invalid. Update the saved password and retry.';
  }
  return text;
}
