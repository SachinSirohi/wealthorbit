import 'secure_vault.dart';

/// Connection details for the custom OpenAI-compatible service.
///
/// Out of the box this is the self-hosted Muse service: the model runs on the
/// owner's desktop and the phone is only an API client. Nothing here is a
/// secret except [apiKey], which is never given a default.
class LlmConfig {
  final String baseUrl;
  final String model;
  final String reasoningEffort;
  final String? apiKey;

  const LlmConfig({
    required this.baseUrl,
    required this.model,
    required this.reasoningEffort,
    this.apiKey,
  });

  bool get hasKey => apiKey != null && apiKey!.isNotEmpty;

  Uri get chatUri => Uri.parse('$baseUrl/chat/completions');
  Uri get modelsUri => Uri.parse('$baseUrl/models');

  /// What to call the engine in the UI.
  String get displayName => LlmSettings.displayNameFor(model);

  LlmConfig copyWith({
    String? baseUrl,
    String? model,
    String? reasoningEffort,
    String? apiKey,
  }) =>
      LlmConfig(
        baseUrl: baseUrl ?? this.baseUrl,
        model: model ?? this.model,
        reasoningEffort: reasoningEffort ?? this.reasoningEffort,
        apiKey: apiKey ?? this.apiKey,
      );
}

/// Which engine the app sends its requests to.
enum LlmEngine {
  /// The custom OpenAI-compatible service only. Nothing is ever sent to a
  /// cloud provider, even if one of its keys is stored.
  custom,

  /// Google Gemini first; a call Gemini cannot serve goes to the custom
  /// service if that is configured.
  gemini,
}

class LlmSettings {
  static const providerName = 'Custom OpenAI-compatible API';
  static const defaultDisplayName = 'Muse Glimmer 1.5';
  static const defaultBaseUrl = 'https://api.sachinsirohi.com/v1';
  static const defaultModel = 'muse-glimmer-1.5-30b';
  static const defaultReasoningEffort = 'low';
  static const reasoningLevels = <String>['low', 'medium', 'high', 'xhigh'];

  static const _baseUrlPref = 'custom_llm_base_url';
  static const _modelPref = 'custom_llm_model';
  static const _reasoningPref = 'custom_llm_reasoning';
  static const _enginePref = 'llm_engine';

  static String displayNameFor(String model) =>
      model == defaultModel ? defaultDisplayName : model;

  /// The stored configuration, with defaults for anything not set.
  static Future<LlmConfig> load({String? apiKeyOverride}) async {
    final baseUrl = await SecureVault.readPreference(_baseUrlPref);
    final model = await SecureVault.readPreference(_modelPref);
    final effort = await SecureVault.readPreference(_reasoningPref);
    return LlmConfig(
      baseUrl: baseUrl ?? defaultBaseUrl,
      model: model ?? defaultModel,
      reasoningEffort:
          reasoningLevels.contains(effort) ? effort! : defaultReasoningEffort,
      apiKey: apiKeyOverride ?? await SecureVault.getCustomLlmApiKey(),
    );
  }

  static Future<void> save({
    required String baseUrl,
    required String model,
    required String reasoningEffort,
  }) async {
    final url = normalizeBaseUrl(baseUrl);
    final problem = validateBaseUrl(url);
    if (problem != null) throw ArgumentError(problem);
    if (model.trim().isEmpty) throw ArgumentError('Enter a model ID.');
    // Defaults are stored as "not set", so a later change to the default
    // reaches installs that never customised it.
    await SecureVault.writePreference(
        _baseUrlPref, url == defaultBaseUrl ? null : url);
    await SecureVault.writePreference(
        _modelPref, model.trim() == defaultModel ? null : model.trim());
    await SecureVault.writePreference(
      _reasoningPref,
      reasoningLevels.contains(reasoningEffort) &&
              reasoningEffort != defaultReasoningEffort
          ? reasoningEffort
          : null,
    );
  }

  /// Trim, drop trailing slashes, and forgive a pasted full endpoint.
  static String normalizeBaseUrl(String raw) {
    var url = raw.trim();
    while (url.endsWith('/')) {
      url = url.substring(0, url.length - 1);
    }
    for (final suffix in const ['/chat/completions', '/models']) {
      if (url.toLowerCase().endsWith(suffix)) {
        url = url.substring(0, url.length - suffix.length);
      }
    }
    return url;
  }

  /// Null when [url] is usable. HTTPS only: the key travels in a header, and
  /// the app does not allow cleartext traffic.
  static String? validateBaseUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
      return 'Enter a full address, for example $defaultBaseUrl';
    }
    if (uri.scheme != 'https') {
      return 'The address must start with https://';
    }
    if (uri.host == 'localhost' || uri.host == '127.0.0.1') {
      return 'On a phone, localhost is the phone itself. Use the public '
          'https address of the service.';
    }
    if (uri.hasQuery || uri.userInfo.isNotEmpty) {
      return 'The address must not contain a key, a login or a query string.';
    }
    return null;
  }

  /// The engine in force.
  ///
  /// When the user has not chosen: the custom service if it has a key,
  /// otherwise Gemini if that has one (how installs that only ever had a
  /// Gemini key keep working), otherwise the custom service — which then
  /// reports that it is not configured rather than reaching for anything else.
  static Future<LlmEngine> engine() async {
    final stored = await SecureVault.readPreference(_enginePref);
    if (stored == LlmEngine.custom.name) return LlmEngine.custom;
    if (stored == LlmEngine.gemini.name) {
      // A chosen engine whose key has since been removed cannot serve.
      return await SecureVault.hasGeminiApiKey()
          ? LlmEngine.gemini
          : LlmEngine.custom;
    }
    if (await SecureVault.hasCustomLlmApiKey()) return LlmEngine.custom;
    if (await SecureVault.hasGeminiApiKey()) return LlmEngine.gemini;
    return LlmEngine.custom;
  }

  static Future<void> setEngine(LlmEngine engine) =>
      SecureVault.writePreference(_enginePref, engine.name);
}
