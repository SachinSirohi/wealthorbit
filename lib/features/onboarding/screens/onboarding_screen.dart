import 'package:flutter/material.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:permission_handler/permission_handler.dart';
import '../../../core/theme/wo_design.dart';
import '../../../data/services/secure_vault.dart';
import '../../../data/services/gemini_service.dart';
import '../../../data/services/llm_settings.dart';
import '../../../data/services/imap_service.dart';
import '../../../data/services/backup_service.dart';
import 'package:go_router/go_router.dart';
import 'statement_discovery_screen.dart';

class OnboardingScreen extends StatefulWidget {
  const OnboardingScreen({super.key});

  @override
  State<OnboardingScreen> createState() => _OnboardingScreenState();
}

class _OnboardingScreenState extends State<OnboardingScreen> {
  final PageController _pageController = PageController();
  int _currentPage = 0;
  
  // Form controllers
  final _apiKeyController = TextEditingController();
  String _selectedCurrency = 'AED';
  bool _isValidatingKey = false;
  bool _keyValidated = false;
  String? _keyError;

  // Permission states
  final bool _gmailPermissionGranted = false;
  bool _notificationPermissionGranted = false;

  final List<String> _currencies = ['AED', 'USD', 'INR', 'EUR', 'GBP'];

  @override
  void dispose() {
    _pageController.dispose();
    _apiKeyController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: WoColors.bg,
      body: SafeArea(
        child: Column(
          children: [
            // Progress indicator
            _buildProgressIndicator(),
            
            // Pages
            Expanded(
              child: PageView(
                controller: _pageController,
                physics: const NeverScrollableScrollPhysics(),
                onPageChanged: (index) => setState(() => _currentPage = index),
                children: [
                  _buildWelcomePage(),
                  _buildCurrencyPage(),
                  _buildApiKeyPage(),
                  _buildPermissionsPage(),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildProgressIndicator() {
    return Padding(
      padding: const EdgeInsets.all(24),
      child: Row(
        children: List.generate(4, (index) {
          return Expanded(
            child: Container(
              height: 4,
              margin: const EdgeInsets.symmetric(horizontal: 4),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(2),
                color: index <= _currentPage
                    ? WoColors.gold
                    : WoColors.borderHi,
              ),
            ).animate(delay: Duration(milliseconds: index * 100))
              .fadeIn()
              .slideX(begin: -0.2),
          );
        }),
      ),
    );
  }

  Widget _buildWelcomePage() {
    return Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          // Logo
          Container(
            width: 120,
            height: 120,
            decoration: woCard(radius: 30, goldGlow: true),
            child: Icon(
              CupertinoIcons.globe,
              size: 60,
              color: WoColors.gold,
            ),
          ).animate().scale(duration: 600.ms, curve: Curves.elasticOut),

          const SizedBox(height: 40),

          Text(
            'WealthOrbit',
            style: WoText.hero(),
          ).animate().fadeIn(delay: 200.ms).slideY(begin: 0.3),

          const SizedBox(height: 16),

          Text(
            'Your Global Finance\nCommand Center',
            textAlign: TextAlign.center,
            style: GoogleFonts.poppins(
              fontSize: 18,
              color: WoColors.textMid,
              height: 1.5,
            ),
          ).animate().fadeIn(delay: 400.ms),

          const SizedBox(height: 60),

          // Features list
          ...[
            ('🔐', 'Bank-grade Security'),
            ('🤖', 'AI-Powered Automation'),
            ('🌍', 'Multi-Currency Support'),
          ].asMap().entries.map((entry) {
            return Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Text(entry.value.$1, style: const TextStyle(fontSize: 24)),
                  const SizedBox(width: 12),
                  Text(
                    entry.value.$2,
                    style: GoogleFonts.poppins(
                      fontSize: 16,
                      color: WoColors.textHi.withValues(alpha: 0.85),
                    ),
                  ),
                ],
              ).animate(delay: Duration(milliseconds: 500 + entry.key * 100))
                .fadeIn()
                .slideX(begin: -0.2),
            );
          }),
          
          const Spacer(),

          TextButton(
            onPressed: () => BackupService.showImportFlow(context),
            child: Text(
              'Restore from another phone',
              style: GoogleFonts.poppins(
                color: WoColors.gold,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(height: 8),
          
          _buildPrimaryButton('Get Started', () => _nextPage()),
        ],
      ),
    );
  }

  Widget _buildCurrencyPage() {
    return Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 40),
          
          Text(
            'Select Your\nBase Currency',
            style: GoogleFonts.poppins(
              fontSize: 32,
              fontWeight: FontWeight.w700,
              color: WoColors.textHi,
              letterSpacing: -0.8,
              height: 1.2,
            ),
          ).animate().fadeIn().slideY(begin: 0.2),

          const SizedBox(height: 16),

          Text(
            'All your assets and transactions will be consolidated in this currency for reporting.',
            style: WoText.body(),
          ).animate().fadeIn(delay: 200.ms),
          
          const SizedBox(height: 40),
          
          Expanded(
            child: ListView.builder(
              itemCount: _currencies.length,
              itemBuilder: (context, index) {
                final currency = _currencies[index];
                final isSelected = currency == _selectedCurrency;
                final symbols = {
                  'AED': ('🇦🇪', 'UAE Dirham'),
                  'USD': ('🇺🇸', 'US Dollar'),
                  'INR': ('🇮🇳', 'Indian Rupee'),
                  'EUR': ('🇪🇺', 'Euro'),
                  'GBP': ('🇬🇧', 'British Pound'),
                };
                
                return GestureDetector(
                  onTap: () {
                    HapticFeedback.selectionClick();
                    setState(() => _selectedCurrency = currency);
                  },
                  child: Container(
                    margin: const EdgeInsets.only(bottom: 12),
                    padding: const EdgeInsets.all(20),
                    decoration: isSelected
                        ? woCard(radius: 18, goldGlow: true, tint: WoColors.gold)
                        : woCard(radius: 18),
                    child: Row(
                      children: [
                        Text(
                          symbols[currency]!.$1,
                          style: const TextStyle(fontSize: 32),
                        ),
                        const SizedBox(width: 16),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                currency,
                                style: GoogleFonts.poppins(
                                  fontSize: 18,
                                  fontWeight: FontWeight.w600,
                                  color: WoColors.textHi,
                                ),
                              ),
                              Text(
                                symbols[currency]!.$2,
                                style: WoText.body(),
                              ),
                            ],
                          ),
                        ),
                        if (isSelected)
                          Icon(
                            CupertinoIcons.checkmark_circle_fill,
                            color: WoColors.gold,
                            size: 28,
                          ),
                      ],
                    ),
                  ).animate(delay: Duration(milliseconds: index * 100))
                    .fadeIn()
                    .slideX(begin: 0.1),
                );
              },
            ),
          ),
          
          _buildPrimaryButton('Continue', () async {
            await SecureVault.setBaseCurrency(_selectedCurrency);
            _nextPage();
          }),
        ],
      ),
    );
  }

  Widget _buildApiKeyPage() {
    return Padding(
      padding: const EdgeInsets.all(32),
      child: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SizedBox(height: 40),
            
            Text(
              'Activate AI\nIntelligence',
              style: GoogleFonts.poppins(
                fontSize: 32,
                fontWeight: FontWeight.w700,
                color: WoColors.textHi,
                letterSpacing: -0.8,
                height: 1.2,
              ),
            ).animate().fadeIn().slideY(begin: 0.2),

            const SizedBox(height: 16),

            Text(
              'WealthOrbit reads your statements with ${LlmSettings.defaultDisplayName}, the model running on your own desktop. Paste its API key below, or skip this and add it later under Settings.',
              style: WoText.body(),
            ).animate().fadeIn(delay: 200.ms),

            const SizedBox(height: 32),

            Container(
              padding: const EdgeInsets.all(20),
              decoration: woCard(),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Your key stays on this phone',
                    style: GoogleFonts.poppins(
                      fontSize: 16,
                      fontWeight: FontWeight.w600,
                      color: WoColors.gold,
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'It is encrypted on this device, never built into the app and never put in a backup. Your desktop and its tunnel must be running for the test to pass.',
                    style: WoText.caption(),
                  ),
                ],
              ),
            ).animate().fadeIn(delay: 300.ms).slideY(begin: 0.1),

            const SizedBox(height: 24),

            // API Key Input
            TextField(
              controller: _apiKeyController,
              style: GoogleFonts.inter(
                fontSize: 14,
                letterSpacing: 0.5,
                color: WoColors.textHi,
              ),
              decoration: woInput(
                'AI API key',
                hint: 'Leave blank to add it later',
                icon: CupertinoIcons.sparkles,
              ).copyWith(
                errorText: _keyError,
                errorMaxLines: 4,
                suffixIcon: _keyValidated
                    ? Icon(CupertinoIcons.checkmark_circle_fill, color: WoColors.mint)
                    : null,
              ),
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              keyboardType: TextInputType.visiblePassword,
              onChanged: (_) {
                if (_keyValidated || _keyError != null) {
                  setState(() {
                    _keyValidated = false;
                    _keyError = null;
                  });
                }
              },
            ),

            const SizedBox(height: 16),

            // Validate button
            SizedBox(
              width: double.infinity,
              child: OutlinedButton(
                onPressed: _isValidatingKey ? null : _validateApiKey,
                style: WoButtons.ghost,
                child: _isValidatingKey
                    ? SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2, color: WoColors.textMid),
                      )
                    : const Text('Test connection'),
              ),
            ),

            const SizedBox(height: 40),

            _buildPrimaryButton(
              'Continue',
              () async {
                // A key that has not been tested is still kept: the desktop
                // may simply be off right now, and that must not block setup.
                final typed = _apiKeyController.text.trim();
                if (typed.isNotEmpty && !_keyValidated) {
                  if (SecureVault.looksLikeGeminiKey(typed)) {
                    await SecureVault.setGeminiApiKey(typed);
                  } else {
                    await SecureVault.setCustomLlmApiKey(typed);
                  }
                }
                _apiKeyController.clear();
                _nextPage();
              },
            ),

            const SizedBox(height: 16),

            // Skip option
            Center(
              child: TextButton(
                onPressed: () => _nextPage(),
                child: Text(
                  'Skip for now (limited features)',
                  style: GoogleFonts.poppins(
                    color: WoColors.textLo,
                    fontSize: 14,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPermissionsPage() {
    return Padding(
      padding: const EdgeInsets.all(32),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const SizedBox(height: 40),
          
          Text(
            'Almost\nThere!',
            style: GoogleFonts.poppins(
              fontSize: 32,
              fontWeight: FontWeight.w700,
              color: WoColors.textHi,
              letterSpacing: -0.8,
              height: 1.2,
            ),
          ).animate().fadeIn().slideY(begin: 0.2),

          const SizedBox(height: 16),

          Text(
            'Grant permissions to enable automatic statement syncing from your email.',
            style: WoText.body(),
          ).animate().fadeIn(delay: 200.ms),
          
          const SizedBox(height: 40),
          
          // Permission cards
          _buildPermissionCard(
            icon: CupertinoIcons.mail,
            title: 'Email Access',
            description: 'Configure email for auto-sync statements',
            isGranted: _gmailPermissionGranted,
            onTap: () {
              HapticFeedback.mediumImpact();
              _showEmailConfigSheet();
            },
          ).animate(delay: 300.ms).fadeIn().slideX(begin: 0.1),
          
          const SizedBox(height: 16),
          
          _buildPermissionCard(
            icon: CupertinoIcons.bell,
            title: 'Notifications',
            description: 'Get alerts for new statements and budget warnings',
            isGranted: _notificationPermissionGranted,
            onTap: () async {
              HapticFeedback.mediumImpact();
              // Request actual notification permission
              final status = await Permission.notification.request();
              if (!mounted) return;
              setState(() {
                _notificationPermissionGranted = status.isGranted;
              });

              if (_notificationPermissionGranted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(
                    content: Text('Notifications enabled! You will receive budget alerts.'),
                    backgroundColor: Colors.green,
                  ),
                );
              } else if (status.isPermanentlyDenied) {
                openAppSettings();
              }
            },
          ).animate(delay: 400.ms).fadeIn().slideX(begin: 0.1),
          
          const Spacer(),
          
          _buildPrimaryButton('Launch WealthOrbit', () async {
            await SecureVault.setOnboardingComplete(true);
            if (mounted) {
              context.go('/');
            }
          }),
          
          const SizedBox(height: 16),
          
          Center(
            child: TextButton(
              onPressed: () async {
                await SecureVault.setOnboardingComplete(true);
                if (mounted) {
                  context.go('/');
                }
              },
              child: Text(
                'Set up later',
                style: GoogleFonts.poppins(
                  color: WoColors.textLo,
                  fontSize: 14,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPermissionCard({
    required IconData icon,
    required String title,
    required String description,
    required bool isGranted,
    required VoidCallback onTap,
  }) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque, // Ensures clicks work everywhere on the card
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.all(20),
        decoration: isGranted
            ? woCard(radius: 18, tint: WoColors.mint)
            : woCard(radius: 18),
        child: Row(
          children: [
            WoIconBubble(icon, color: WoColors.gold, size: 50),
            const SizedBox(width: 16),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: WoText.title(),
                  ),
                  Text(
                    description,
                    style: WoText.caption(),
                  ),
                ],
              ),
            ),
            Icon(
              isGranted
                  ? CupertinoIcons.checkmark_circle_fill
                  : CupertinoIcons.chevron_right,
              color: isGranted ? WoColors.mint : WoColors.textLo,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPrimaryButton(String text, VoidCallback? onPressed) {
    return SizedBox(
      width: double.infinity,
      child: ElevatedButton(
        onPressed: onPressed,
        style: WoButtons.primary,
        child: Text(text),
      ),
    );
  }

  void _showEmailConfigSheet() {
    final emailController = TextEditingController();
    final passwordController = TextEditingController();
    String provider = 'Gmail';
    
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheetState) => Container(
          height: MediaQuery.of(context).size.height * 0.7,
          padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
          decoration: BoxDecoration(
            color: WoColors.surface,
            borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
            border: Border(top: BorderSide(color: WoColors.borderHi, width: 1)),
          ),
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Drag handle
                const WoSheetHandle(),

                Text(
                  'Email Configuration',
                  style: WoText.display(),
                ),
                const SizedBox(height: 8),
                Text(
                  'Connect your email to auto-sync bank statements',
                  style: WoText.body(),
                ),
                const SizedBox(height: 32),

                // Provider dropdown
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
                  decoration: woWell(),
                  child: DropdownButtonHideUnderline(
                    child: DropdownButton<String>(
                      value: provider,
                      isExpanded: true,
                      dropdownColor: WoColors.surfaceHi,
                      style: GoogleFonts.poppins(color: WoColors.textHi),
                      items: ['Gmail', 'Outlook', 'Yahoo'].map((p) {
                        return DropdownMenuItem(value: p, child: Text(p));
                      }).toList(),
                      onChanged: (val) => setSheetState(() => provider = val!),
                    ),
                  ),
                ),
                const SizedBox(height: 16),

                // Email field
                TextField(
                  controller: emailController,
                  keyboardType: TextInputType.emailAddress,
                  style: GoogleFonts.poppins(color: WoColors.textHi),
                  decoration: woInput(
                    'Email Address',
                    hint: 'your.email@gmail.com',
                    icon: CupertinoIcons.mail,
                  ),
                ),
                const SizedBox(height: 16),

                // App password field
                TextField(
                  controller: passwordController,
                  obscureText: true,
                  style: GoogleFonts.poppins(color: WoColors.textHi),
                  decoration: woInput(
                    'App Password',
                    hint: '16-character password',
                    icon: CupertinoIcons.lock,
                  ),
                ),
                const SizedBox(height: 12),

                // Help text
                WoNotice(
                  'Create app password at:\nmyaccount.google.com/apppasswords',
                  color: WoColors.gold,
                  icon: CupertinoIcons.info_circle,
                ),

                const Spacer(),
                
                // Save button
                SizedBox(
                  width: double.infinity,
                  child: ElevatedButton(
                    onPressed: () async {
                      final email = emailController.text.trim();
                      final password = passwordController.text.trim();
                      
                      if (email.isEmpty || password.isEmpty) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Please fill all fields')),
                        );
                        return;
                      }
                      
                      // Show loading state
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Verifying credentials...')),
                      );
                      
                      // Verify via IMAP
                      final imap = ImapService();
                      // Temporarily save to checking
                      await SecureVault.setEmailCredentials(email, password, provider);
                      
                      final success = await imap.connect();
                      
                      if (success) {
                        await imap.disconnect();
                        if (context.mounted) {
                          Navigator.pop(context); // Close sheet
                          // Navigate to statement discovery
                          Navigator.pushReplacement(
                            context,
                            MaterialPageRoute(builder: (context) => const StatementDiscoveryScreen()),
                          );
                        }
                      } else {
                        // Failed - clear unsafe creds? Or let user retry?
                        // For now just warn
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text('❌ Connection failed. Check email/password.'),
                              backgroundColor: Colors.red,
                            ),
                          );
                        }
                      }
                    },
                    style: WoButtons.primary,
                    child: const Text('Save Configuration'),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _nextPage() {
    if (_currentPage < 3) {
      _pageController.nextPage(
        duration: const Duration(milliseconds: 400),
        curve: Curves.easeInOut,
      );
    }
  }

  Future<void> _validateApiKey() async {
    final key = _apiKeyController.text.trim();
    if (key.isEmpty) {
      setState(() => _keyError = 'Please enter your API key');
      return;
    }
    
    setState(() {
      _isValidatingKey = true;
      _keyError = null;
    });
    
    try {
      // A Google key is checked with Google; anything else is the key for
      // the desktop service, proven with one small real completion.
      String? errorMsg;
      if (SecureVault.looksLikeGeminiKey(key)) {
        errorMsg = await GeminiService.validateAndStoreGeminiKey(key);
      } else {
        errorMsg = await GeminiService.testCustomConnection(apiKey: key);
        if (errorMsg == null) await SecureVault.setCustomLlmApiKey(key);
      }
      if (!mounted) return;
      setState(() {
        _isValidatingKey = false;
        if (errorMsg == null) {
          _keyValidated = true;
          _keyError = null;
        } else {
          _keyError = errorMsg;
        }
      });
    } catch (e) {
      setState(() {
        _isValidatingKey = false;
        _keyError = 'The connection test failed.';
      });
    }
  }
}
