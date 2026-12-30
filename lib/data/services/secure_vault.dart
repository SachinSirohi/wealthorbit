import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// A connected email account used for statement discovery (IMAP).
class EmailAccount {
  final String email;
  final String password;
  final String provider;

  const EmailAccount({required this.email, required this.password, required this.provider});

  Map<String, String> toJson() => {'email': email, 'password': password, 'provider': provider};

  factory EmailAccount.fromJson(Map<String, dynamic> json) => EmailAccount(
        email: (json['email'] ?? '') as String,
        password: (json['password'] ?? '') as String,
        provider: (json['provider'] ?? 'gmail') as String,
      );
}

/// Secure vault for storing sensitive data (API keys, PDF passwords)
class SecureVault {
  static const _storage = FlutterSecureStorage(
    aOptions: AndroidOptions(
      encryptedSharedPreferences: true,
    ),
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock,
    ),
  );

  // Keys
  // Two engines, two slots. They shared one until 4.4.0, and because the
  // qwen key was seeded over anything starting with `AIza`, storing a Google
  // key simply deleted it on the next launch.
  static const _geminiApiKey = 'gemini_api_key';   // Google, "AIza..."
  static const _qwenApiKey = 'qwen_api_key';       // self-hosted, "sk-...
  static const _baseCurrency = 'base_currency';
  static const _onboardingComplete = 'onboarding_complete';

  // ═══════════════════════════════════════════════════════════════════════════
  // GEMINI API KEY
  // ═══════════════════════════════════════════════════════════════════════════
  
  /// Store the user's Google Gemini API key (the primary engine).
  static Future<void> setGeminiApiKey(String key) async {
    await _storage.write(key: _geminiApiKey, value: key.trim());
  }

  /// The Google Gemini key, or null when the user has not supplied one.
  /// Never returns a Qwen key that landed in this slot before the two were
  /// separated — that would be sent to Google and rejected.
  static Future<String?> getGeminiApiKey() async {
    final key = (await _storage.read(key: _geminiApiKey))?.trim();
    if (key == null || key.isEmpty) return null;
    return looksLikeGeminiKey(key) ? key : null;
  }

  static Future<bool> hasGeminiApiKey() async =>
      (await getGeminiApiKey()) != null;

  /// Store the self-hosted Qwen key (the fallback engine).
  static Future<void> setQwenApiKey(String key) async {
    await _storage.write(key: _qwenApiKey, value: key.trim());
  }

  static Future<String?> getQwenApiKey() async {
    final key = (await _storage.read(key: _qwenApiKey))?.trim();
    if (key != null && key.isNotEmpty) return key;
    // Migration: before the slots were separated the Qwen key lived here.
    final legacy = (await _storage.read(key: _geminiApiKey))?.trim();
    if (legacy != null && legacy.isNotEmpty && !looksLikeGeminiKey(legacy)) {
      await setQwenApiKey(legacy);
      return legacy;
    }
    return null;
  }

  static Future<bool> hasQwenApiKey() async =>
      (await getQwenApiKey()) != null;

  /// Google API keys are `AIza` followed by 35 URL-safe characters. Used to
  /// tell the two engines' keys apart and to keep each in its own slot.
  static bool looksLikeGeminiKey(String key) =>
      RegExp(r'^AIza[0-9A-Za-z_-]{30,}$').hasMatch(key.trim());

  /// True once an engine the app can actually use has a key: the custom
  /// OpenAI-compatible service (Muse) or Google Gemini. The old Qwen slot no
  /// longer counts — nothing sends that key anywhere.
  static Future<bool> hasAnyLlmKey() async =>
      await hasCustomLlmApiKey() || await hasGeminiApiKey();

  // ═══════════════════════════════════════════════════════════════════════════
  // CUSTOM OPENAI-COMPATIBLE SERVICE (Muse)
  // ═══════════════════════════════════════════════════════════════════════════

  /// The credential for the self-hosted service. Entered by the user in AI
  /// settings, encrypted at rest behind an Android Keystore key, never built
  /// into the APK and never written to a backup (see [exportForBackup]).
  static const customLlmApiKeyName = 'custom_llm_api_key';

  static Future<void> setCustomLlmApiKey(String key) async {
    await _storage.write(key: customLlmApiKeyName, value: key.trim());
  }

  static Future<String?> getCustomLlmApiKey() async {
    final key = (await _storage.read(key: customLlmApiKeyName))?.trim();
    return (key == null || key.isEmpty) ? null : key;
  }

  static Future<bool> hasCustomLlmApiKey() async =>
      (await getCustomLlmApiKey()) != null;

  static Future<void> clearCustomLlmApiKey() async {
    await _storage.delete(key: customLlmApiKeyName);
  }

  static Future<void> clearGeminiApiKey() async {
    await _storage.delete(key: _geminiApiKey);
  }

  /// Non-secret preferences that both the app and the background isolate
  /// need (base URL, model id, chosen engine). They live here only because
  /// this store is already readable from both.
  static Future<String?> readPreference(String name) async {
    final v = (await _storage.read(key: name))?.trim();
    return (v == null || v.isEmpty) ? null : v;
  }

  static Future<void> writePreference(String name, String? value) async {
    if (value == null || value.trim().isEmpty) {
      await _storage.delete(key: name);
    } else {
      await _storage.write(key: name, value: value.trim());
    }
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // PDF PASSWORDS (Per Bank)
  // ═══════════════════════════════════════════════════════════════════════════
  
  /// Store a PDF password for a specific bank/sender
  static Future<void> setPdfPassword(String sourceId, String password) async {
    await _storage.write(key: 'pdf_pwd_$sourceId', value: password);
  }
  
  /// Get PDF password for a specific bank/sender
  static Future<String?> getPdfPassword(String sourceId) async {
    return await _storage.read(key: 'pdf_pwd_$sourceId');
  }

  /// Resolve a statement PDF password across every key space the app has
  /// ever written to.
  ///
  /// Onboarding stores passwords keyed by SENDER EMAIL, the settings screen
  /// and the extraction screen key them by SOURCE ID, and sources minted by
  /// the background worker have neither. Reading only one of those keys is
  /// why password-protected statements failed with `The password is
  /// invalid.: ""` — the lookup missed, and the PDF was opened with no
  /// password at all. Always resolve through here.
  static Future<String?> resolvePdfPassword({
    String? sourceId,
    String? senderEmail,
    String? bankName,
  }) async {
    for (final key in [sourceId, senderEmail, senderEmail?.toLowerCase(), bankName]) {
      if (key == null || key.isEmpty) continue;
      final pwd = await getPdfPassword(key);
      if (pwd != null && pwd.isNotEmpty) return pwd;
    }
    return null;
  }

  /// Every distinct PDF password the user has already saved, newest-looking
  /// first is not knowable — order is arbitrary.
  ///
  /// Most people protect every statement with one or two secrets (a PAN, a
  /// date of birth). Once one source is unlocked, the others usually open
  /// with the same string, so extraction tries these before giving up and
  /// asking. Saves the user typing the same PAN into six brokers.
  static Future<List<String>> getKnownPdfPasswords() async {
    try {
      final all = await _storage.readAll();
      final out = <String>{};
      for (final entry in all.entries) {
        if (!entry.key.startsWith('pdf_pwd_')) continue;
        final v = entry.value.trim();
        if (v.isNotEmpty) out.add(v);
      }
      return out.toList();
    } catch (_) {
      return const [];
    }
  }

  /// Write a password under every key the readers may look under, so a
  /// password captured in one flow is found by all the others.
  static Future<void> setPdfPasswordForSource({
    String? sourceId,
    String? senderEmail,
    required String password,
  }) async {
    if (password.isEmpty) return;
    for (final key in {sourceId, senderEmail, senderEmail?.toLowerCase()}) {
      if (key == null || key.isEmpty) continue;
      await setPdfPassword(key, password);
    }
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // USER PREFERENCES
  // ═══════════════════════════════════════════════════════════════════════════
  
  /// Set base currency
  static Future<void> setBaseCurrency(String currencyCode) async {
    await _storage.write(key: _baseCurrency, value: currencyCode);
  }
  
  /// Get base currency (default: AED)
  static Future<String> getBaseCurrency() async {
    final currency = await _storage.read(key: _baseCurrency);
    return currency ?? 'AED';
  }
  
  /// Set onboarding complete flag
  static Future<void> setOnboardingComplete(bool complete) async {
    await _storage.write(key: _onboardingComplete, value: complete.toString());
  }
  
  /// Onboarding is done once a base currency is chosen and the user either
  /// finished the flow or already has an engine configured.
  ///
  /// The stored flag used to be ignored in favour of "has an AI key". With no
  /// key built into the app any more, that would send every existing install
  /// back through onboarding on its next launch, so an install that had the
  /// old built-in key also counts as done.
  static Future<bool> isOnboardingComplete() async {
    final currency = await _storage.read(key: _baseCurrency);
    if (currency == null) return false;
    if ((await _storage.read(key: _onboardingComplete)) == 'true') return true;
    return await hasAnyLlmKey() || await hasQwenApiKey();
  }
  
  // ── Email accounts (IMAP) — supports MULTIPLE accounts ────────────────────
  // Stored as a JSON list under 'email_accounts'. The legacy single-account
  // keys (email_address / email_app_password / email_provider) are migrated
  // into the list on first read and kept in sync for backward compatibility.

  static const _emailAccountsKey = 'email_accounts';

  static Future<List<EmailAccount>> getEmailAccounts() async {
    final raw = await _storage.read(key: _emailAccountsKey);
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = json.decode(raw) as List;
        return decoded
            .whereType<Map>()
            .map((m) => EmailAccount.fromJson(m.cast<String, dynamic>()))
            .where((a) => a.email.isNotEmpty && a.password.isNotEmpty)
            .toList();
      } catch (_) {
        return [];
      }
    }
    // Migrate legacy single-account storage into the list.
    final legacyEmail = await _storage.read(key: 'email_address');
    final legacyPassword = await _storage.read(key: 'email_app_password');
    if (legacyEmail != null && legacyEmail.isNotEmpty && legacyPassword != null && legacyPassword.isNotEmpty) {
      final account = EmailAccount(
        email: legacyEmail,
        password: legacyPassword,
        provider: await _storage.read(key: 'email_provider') ?? 'gmail',
      );
      await _saveEmailAccounts([account]);
      return [account];
    }
    return [];
  }

  static Future<void> _saveEmailAccounts(List<EmailAccount> accounts) async {
    await _storage.write(
      key: _emailAccountsKey,
      value: json.encode(accounts.map((a) => a.toJson()).toList()),
    );
    // Mirror the first account into the legacy keys for old call sites.
    if (accounts.isEmpty) {
      await _storage.delete(key: 'email_address');
      await _storage.delete(key: 'email_app_password');
      await _storage.delete(key: 'email_provider');
    } else {
      await _storage.write(key: 'email_address', value: accounts.first.email);
      await _storage.write(key: 'email_app_password', value: accounts.first.password);
      await _storage.write(key: 'email_provider', value: accounts.first.provider);
    }
  }

  /// Add (or update) an email account. Matches on the email address.
  static Future<void> addEmailAccount(String email, String appPassword, String provider) async {
    final accounts = await getEmailAccounts();
    accounts.removeWhere((a) => a.email.toLowerCase() == email.toLowerCase());
    accounts.add(EmailAccount(email: email, password: appPassword, provider: provider));
    await _saveEmailAccounts(accounts);
  }

  static Future<void> removeEmailAccount(String email) async {
    final accounts = await getEmailAccounts();
    accounts.removeWhere((a) => a.email.toLowerCase() == email.toLowerCase());
    await _saveEmailAccounts(accounts);
  }

  /// Legacy API: sets/overwrites the FIRST account (and adds to the list).
  static Future<void> setEmailCredentials(String email, String appPassword, String provider) async {
    await addEmailAccount(email, appPassword, provider);
  }

  static Future<Map<String, String?>> getEmailCredentials() async {
    final accounts = await getEmailAccounts();
    final first = accounts.isNotEmpty ? accounts.first : null;
    return {'email': first?.email, 'password': first?.password, 'provider': first?.provider};
  }

  static Future<void> clearEmailCredentials() async {
    await _storage.delete(key: _emailAccountsKey);
    await _saveEmailAccounts(const []);
  }

  // Individual getters for IMAP service (first/primary account)
  static Future<String?> getGmailEmail() async {
    final accounts = await getEmailAccounts();
    return accounts.isNotEmpty ? accounts.first.email : null;
  }

  static Future<String?> getGmailPassword() async {
    final accounts = await getEmailAccounts();
    return accounts.isNotEmpty ? accounts.first.password : null;
  }

  static Future<bool> hasEmailCredentials() async {
    return (await getEmailAccounts()).isNotEmpty;
  }

  // ═══════════════════════════════════════════════════════════════════════════
  // UTILITIES
  // ═══════════════════════════════════════════════════════════════════════════
  
  /// Vault entries for a backup file (IMAP accounts, PDF passwords, the
  /// Gemini key, preferences). The self-hosted service credential is left
  /// out on purpose: it stays on the phone it was typed into.
  static Future<Map<String, String>> exportForBackup() async {
    final all = Map<String, String>.from(await _storage.readAll());
    all.remove(customLlmApiKeyName);
    return all;
  }

  /// Replace the vault with a backup snapshot. The backup carries no
  /// self-hosted service credential, so the one already on this phone (if
  /// any) is kept rather than wiped along with everything else.
  static Future<void> restoreAll(Map<String, String> data) async {
    final keptKey = await getCustomLlmApiKey();
    await _storage.deleteAll();
    for (final entry in data.entries) {
      if (entry.key.isEmpty || entry.key == customLlmApiKeyName) continue;
      await _storage.write(key: entry.key, value: entry.value);
    }
    if (keptKey != null) await setCustomLlmApiKey(keptKey);
  }

  /// Clear all stored data (for logout/reset)
  static Future<void> clearAll() async {
    await _storage.deleteAll();
  }
}
