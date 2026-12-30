import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';

import '../../../core/theme/wo_design.dart';
import '../../../data/services/gemini_service.dart';
import '../../../data/services/llm_settings.dart';
import '../../../data/services/openai_compat_client.dart';
import '../../../data/services/secure_vault.dart';

/// Where the app's AI is configured: the self-hosted OpenAI-compatible
/// service (address, model, reasoning effort, key, connection test) and the
/// optional Google Gemini engine.
///
/// A stored key is never loaded back into a text field. The screen only
/// shows whether one is saved; typing a new one replaces it.
class AiSettingsScreen extends StatefulWidget {
  const AiSettingsScreen({super.key});

  @override
  State<AiSettingsScreen> createState() => _AiSettingsScreenState();
}

enum _TestState { idle, running, ok, failed }

class _AiSettingsScreenState extends State<AiSettingsScreen> {
  final _baseUrl = TextEditingController();
  final _model = TextEditingController();
  final _key = TextEditingController();
  final _geminiKey = TextEditingController();

  bool _loading = true;
  bool _hasKey = false;
  bool _hasGeminiKey = false;
  String _effort = LlmSettings.defaultReasoningEffort;
  LlmEngine _engine = LlmEngine.custom;

  bool _saving = false;
  bool _findingModels = false;
  bool _savingGemini = false;
  String? _formError;
  String? _geminiError;
  _TestState _test = _TestState.idle;
  String? _testMessage;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _baseUrl.dispose();
    _model.dispose();
    _key.dispose();
    _geminiKey.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final config = await LlmSettings.load();
    final engine = await LlmSettings.engine();
    final hasGemini = await SecureVault.hasGeminiApiKey();
    if (!mounted) return;
    setState(() {
      _baseUrl.text = config.baseUrl;
      _model.text = config.model;
      _effort = config.reasoningEffort;
      _hasKey = config.hasKey;
      _hasGeminiKey = hasGemini;
      _engine = engine;
      _loading = false;
    });
  }

  /// Null when the address and model fields are usable.
  String? _validateForm() {
    final url = LlmSettings.normalizeBaseUrl(_baseUrl.text);
    final problem = LlmSettings.validateBaseUrl(url);
    if (problem != null) return problem;
    if (_model.text.trim().isEmpty) return 'Enter a model ID.';
    return null;
  }

  /// Store the address, model, effort and (if one was typed) the key.
  Future<bool> _save({bool quiet = false}) async {
    final problem = _validateForm();
    if (problem != null) {
      setState(() => _formError = problem);
      return false;
    }
    setState(() {
      _saving = true;
      _formError = null;
    });
    try {
      await LlmSettings.save(
        baseUrl: _baseUrl.text,
        model: _model.text,
        reasoningEffort: _effort,
      );
      final typed = _key.text.trim();
      if (typed.isNotEmpty) {
        await SecureVault.setCustomLlmApiKey(typed);
        _key.clear();
      }
      final hasKey = await SecureVault.hasCustomLlmApiKey();
      final engine = await LlmSettings.engine();
      if (!mounted) return true;
      setState(() {
        _baseUrl.text = LlmSettings.normalizeBaseUrl(_baseUrl.text);
        _hasKey = hasKey;
        _engine = engine;
        _saving = false;
      });
      if (!quiet) _toast('Saved');
      return true;
    } catch (_) {
      if (mounted) {
        setState(() {
          _saving = false;
          _formError = 'Could not save these settings.';
        });
      }
      return false;
    }
  }

  /// Save, then ask the model for one small reply.
  Future<void> _testConnection() async {
    FocusScope.of(context).unfocus();
    if (_key.text.trim().isEmpty && !_hasKey) {
      setState(() {
        _test = _TestState.failed;
        _testMessage = 'Enter your API key first.';
      });
      return;
    }
    if (!await _save(quiet: true)) return;
    if (!mounted) return;
    setState(() {
      _test = _TestState.running;
      _testMessage = null;
    });
    final problem = await GeminiService.testCustomConnection();
    if (!mounted) return;
    setState(() {
      _test = problem == null ? _TestState.ok : _TestState.failed;
      _testMessage = problem ??
          '${LlmSettings.displayNameFor(_model.text.trim())} answered. '
              'The address, the key and the model all work.';
    });
  }

  Future<void> _findModels() async {
    FocusScope.of(context).unfocus();
    final problem = LlmSettings.validateBaseUrl(
        LlmSettings.normalizeBaseUrl(_baseUrl.text));
    if (problem != null) {
      setState(() => _formError = problem);
      return;
    }
    final typed = _key.text.trim();
    if (typed.isEmpty && !_hasKey) {
      setState(() => _formError = 'Enter your API key to list models.');
      return;
    }
    setState(() {
      _findingModels = true;
      _formError = null;
    });
    try {
      var config = await LlmSettings.load();
      config = config.copyWith(
        baseUrl: LlmSettings.normalizeBaseUrl(_baseUrl.text),
        apiKey: typed.isEmpty ? null : typed,
      );
      final models = await OpenAiCompatClient(config).listModels();
      if (!mounted) return;
      setState(() => _findingModels = false);
      if (models.isEmpty) {
        setState(() => _formError = 'The service listed no models.');
        return;
      }
      final picked = await showModalBottomSheet<String>(
        context: context,
        backgroundColor: Colors.transparent,
        isScrollControlled: true,
        builder: (ctx) => WoSheet(
          child: ConstrainedBox(
            constraints: BoxConstraints(
                maxHeight: MediaQuery.of(ctx).size.height * 0.6),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text('Models on this service', style: WoText.title()),
                const SizedBox(height: 4),
                Text(
                  'Listed is not the same as loaded — run Test connection '
                  'after choosing.',
                  style: WoText.caption(),
                ),
                const SizedBox(height: 12),
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      for (final id in models)
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(id, style: WoText.bodyHi()),
                          trailing: id == _model.text.trim()
                              ? Icon(CupertinoIcons.checkmark_alt,
                                  color: WoColors.gold)
                              : null,
                          onTap: () => Navigator.pop(ctx, id),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      if (picked != null && mounted) {
        setState(() {
          _model.text = picked;
          _test = _TestState.idle;
        });
      }
    } on LlmException catch (e) {
      if (mounted) {
        setState(() {
          _findingModels = false;
          _formError = e.toString();
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _findingModels = false;
          _formError = 'Could not list models.';
        });
      }
    }
  }

  Future<void> _removeKey() async {
    final yes = await _confirm(
      'Remove the API key?',
      'The key is deleted from this phone. AI features that use this '
          'service stop working until you enter it again.',
    );
    if (yes != true) return;
    await SecureVault.clearCustomLlmApiKey();
    final engine = await LlmSettings.engine();
    if (!mounted) return;
    setState(() {
      _hasKey = false;
      _engine = engine;
      _test = _TestState.idle;
    });
  }

  Future<void> _setEngine(LlmEngine engine) async {
    if (engine == LlmEngine.gemini && !_hasGeminiKey) {
      _toast('Add a Google Gemini key below first');
      return;
    }
    await LlmSettings.setEngine(engine);
    final now = await LlmSettings.engine();
    if (mounted) setState(() => _engine = now);
  }

  Future<void> _saveGeminiKey() async {
    FocusScope.of(context).unfocus();
    final typed = _geminiKey.text.trim();
    if (typed.isEmpty) {
      setState(() => _geminiError = 'Paste a Google API key.');
      return;
    }
    setState(() {
      _savingGemini = true;
      _geminiError = null;
    });
    final problem = await GeminiService.validateAndStoreGeminiKey(typed);
    final engine = await LlmSettings.engine();
    if (!mounted) return;
    setState(() {
      _savingGemini = false;
      _geminiError = problem?.split('\n').first;
      if (problem == null) {
        _geminiKey.clear();
        _hasGeminiKey = true;
        _engine = engine;
      }
    });
    if (problem == null) _toast('Gemini key saved');
  }

  Future<void> _removeGeminiKey() async {
    final yes = await _confirm(
      'Remove the Gemini key?',
      'The key is deleted from this phone and nothing more is sent to Google.',
    );
    if (yes != true) return;
    await SecureVault.clearGeminiApiKey();
    final engine = await LlmSettings.engine();
    if (!mounted) return;
    setState(() {
      _hasGeminiKey = false;
      _engine = engine;
    });
  }

  Future<bool?> _confirm(String title, String body) => showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          backgroundColor: WoColors.surface,
          title: Text(title, style: WoText.title()),
          content: Text(body, style: WoText.body()),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text('Cancel', style: TextStyle(color: WoColors.textMid)),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text('Remove', style: TextStyle(color: WoColors.red)),
            ),
          ],
        ),
      );

  void _toast(String text) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: WoColors.bg,
      appBar: AppBar(
        backgroundColor: WoColors.bg,
        elevation: 0,
        scrolledUnderElevation: 0,
        surfaceTintColor: Colors.transparent,
        iconTheme: IconThemeData(color: WoColors.textHi),
        title: Text('AI settings', style: WoText.title()),
      ),
      body: _loading
          ? Center(child: CircularProgressIndicator(color: WoColors.gold))
          : SafeArea(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(20, 8, 20, 32),
                children: [
                  _engineSection(),
                  const SizedBox(height: 20),
                  _customSection(),
                  const SizedBox(height: 20),
                  _geminiSection(),
                ],
              ),
            ),
    );
  }

  // ── Engine choice ─────────────────────────────────────────────────────────

  Widget _engineSection() {
    final name = LlmSettings.displayNameFor(_model.text.trim());
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: woCard(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('Engine', style: WoText.subtitle()),
          const SizedBox(height: 4),
          Text('Which AI reads your statements and answers your questions.',
              style: WoText.caption()),
          const SizedBox(height: 10),
          _engineOption(
            engine: LlmEngine.custom,
            title: '$name only',
            blurb: 'Runs on your desktop. Nothing is sent to any other AI '
                'service, even when your desktop is unreachable.',
            enabled: true,
          ),
          _engineOption(
            engine: LlmEngine.gemini,
            title: 'Google Gemini first',
            blurb: _hasGeminiKey
                ? 'Statement text and questions go to Google. A request '
                    'Gemini cannot serve goes to your desktop service if it '
                    'has a key.'
                : 'Needs a Google Gemini key (below).',
            enabled: _hasGeminiKey,
          ),
        ],
      ),
    );
  }

  Widget _engineOption({
    required LlmEngine engine,
    required String title,
    required String blurb,
    required bool enabled,
  }) {
    final selected = _engine == engine;
    return InkWell(
      onTap: () => _setEngine(engine),
      borderRadius: BorderRadius.circular(WoRadius.control),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 2),
              child: Icon(
                selected
                    ? CupertinoIcons.largecircle_fill_circle
                    : CupertinoIcons.circle,
                size: 20,
                color: selected
                    ? WoColors.gold
                    : (enabled ? WoColors.textMid : WoColors.textLo),
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(title,
                      style: WoText.bodyHi(
                          color: enabled ? null : WoColors.textLo)),
                  const SizedBox(height: 2),
                  Text(blurb, style: WoText.caption(color: WoColors.textLo)),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ── Custom OpenAI-compatible service ──────────────────────────────────────

  Widget _customSection() {
    final busy = _saving || _test == _TestState.running;
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: woCard(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(LlmSettings.providerName, style: WoText.subtitle()),
              ),
              WoChip(_hasKey ? 'Key saved' : 'No key',
                  color: _hasKey ? WoColors.mint : WoColors.orange),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'The model runs on your desktop; this phone only sends requests. '
            'The desktop, the model service and its tunnel must be running.',
            style: WoText.caption(),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _baseUrl,
            keyboardType: TextInputType.url,
            autocorrect: false,
            enableSuggestions: false,
            style: GoogleFonts.inter(color: WoColors.textHi, fontSize: 14),
            decoration: woInput('Base URL', hint: LlmSettings.defaultBaseUrl),
            onChanged: (_) => _clearTest(),
          ),
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(
                child: TextField(
                  controller: _model,
                  autocorrect: false,
                  enableSuggestions: false,
                  style:
                      GoogleFonts.inter(color: WoColors.textHi, fontSize: 14),
                  decoration:
                      woInput('Model ID', hint: LlmSettings.defaultModel),
                  onChanged: (_) => _clearTest(),
                ),
              ),
              const SizedBox(width: 8),
              OutlinedButton(
                style: WoButtons.ghost,
                onPressed: _findingModels ? null : _findModels,
                child: _findingModels
                    ? _spinner(WoColors.textMid)
                    : const Text('Find'),
              ),
            ],
          ),
          const SizedBox(height: 16),
          Text('Reasoning effort', style: WoText.label()),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final level in LlmSettings.reasoningLevels)
                ChoiceChip(
                  label: Text(level),
                  selected: _effort == level,
                  showCheckmark: false,
                  selectedColor: WoColors.goldDim,
                  backgroundColor: WoColors.surfaceLo,
                  side: BorderSide(
                      color:
                          _effort == level ? WoColors.gold : WoColors.borderHi),
                  labelStyle: GoogleFonts.inter(
                    fontSize: 13,
                    color: _effort == level ? WoColors.gold : WoColors.textMid,
                    fontWeight: FontWeight.w600,
                  ),
                  onSelected: (_) => setState(() => _effort = level),
                ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            'Low is quickest. Raise it for hard questions; every level above '
            'low is slower.',
            style: WoText.caption(color: WoColors.textLo),
          ),
          const SizedBox(height: 16),
          TextField(
            controller: _key,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            keyboardType: TextInputType.visiblePassword,
            style: GoogleFonts.inter(color: WoColors.textHi, fontSize: 14),
            decoration: woInput(
              'API key',
              hint: _hasKey ? 'Saved — type to replace' : 'Paste your key',
              icon: CupertinoIcons.lock,
            ),
            onChanged: (_) => _clearTest(),
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              Expanded(
                child: Text(
                  'Encrypted on this phone. Never shown again, never logged, '
                  'never put in a backup.',
                  style: WoText.caption(color: WoColors.textLo),
                ),
              ),
              if (_hasKey)
                TextButton(
                  onPressed: _removeKey,
                  child: Text('Remove', style: TextStyle(color: WoColors.red)),
                ),
            ],
          ),
          if (_formError != null) ...[
            const SizedBox(height: 8),
            Text(_formError!,
                style: GoogleFonts.inter(color: WoColors.red, fontSize: 12.5)),
          ],
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  style: WoButtons.ghost,
                  onPressed: busy ? null : _save,
                  child: _saving ? _spinner(WoColors.textMid) : const Text('Save'),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: ElevatedButton(
                  style: WoButtons.primary,
                  onPressed: busy ? null : _testConnection,
                  child: _test == _TestState.running
                      ? _spinner(Colors.black)
                      : const Text('Test connection'),
                ),
              ),
            ],
          ),
          if (_test == _TestState.running) ...[
            const SizedBox(height: 10),
            Text(
              'Asking the model for a one-word reply. A model that is still '
              'loading can take a minute.',
              style: WoText.caption(),
            ),
          ],
          if (_test == _TestState.ok || _test == _TestState.failed) ...[
            const SizedBox(height: 12),
            WoNotice(
              _testMessage ?? '',
              color: _test == _TestState.ok ? WoColors.mint : WoColors.red,
              icon: _test == _TestState.ok
                  ? Icons.check_circle
                  : Icons.error_outline,
            ),
          ],
        ],
      ),
    );
  }

  void _clearTest() {
    if (_test != _TestState.idle || _formError != null) {
      setState(() {
        _test = _TestState.idle;
        _formError = null;
      });
    }
  }

  // ── Gemini ────────────────────────────────────────────────────────────────

  Widget _geminiSection() {
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: woCard(),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text('Google Gemini · optional', style: WoText.subtitle()),
              ),
              WoChip(_hasGeminiKey ? 'Key saved' : 'Not set',
                  color: _hasGeminiKey ? WoColors.mint : WoColors.textLo),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            'A cloud engine. It is used only while "Google Gemini first" is '
            'selected above. Free key from aistudio.google.com/apikey.',
            style: WoText.caption(),
          ),
          const SizedBox(height: 14),
          TextField(
            controller: _geminiKey,
            obscureText: true,
            autocorrect: false,
            enableSuggestions: false,
            keyboardType: TextInputType.visiblePassword,
            style: GoogleFonts.inter(color: WoColors.textHi, fontSize: 14),
            decoration: woInput(
              'Gemini API key',
              hint: _hasGeminiKey ? 'Saved — type to replace' : 'AIza…',
              icon: CupertinoIcons.lock,
            ),
          ),
          if (_geminiError != null) ...[
            const SizedBox(height: 8),
            Text(_geminiError!,
                style: GoogleFonts.inter(color: WoColors.red, fontSize: 12.5)),
          ],
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  style: WoButtons.ghost,
                  onPressed: _savingGemini ? null : _saveGeminiKey,
                  child: _savingGemini
                      ? _spinner(WoColors.textMid)
                      : const Text('Validate & save'),
                ),
              ),
              if (_hasGeminiKey) ...[
                const SizedBox(width: 10),
                TextButton(
                  onPressed: _removeGeminiKey,
                  child: Text('Remove', style: TextStyle(color: WoColors.red)),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget _spinner(Color color) => SizedBox(
        width: 18,
        height: 18,
        child: CircularProgressIndicator(strokeWidth: 2, color: color),
      );
}
