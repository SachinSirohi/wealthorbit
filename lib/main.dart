import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:google_fonts/google_fonts.dart';
import 'core/amount_sanity.dart';
import 'core/statement_backlog.dart';
import 'core/theme/wo_design.dart';
import 'data/services/secure_vault.dart';
import 'data/services/notification_service.dart';
import 'data/services/background_service.dart';
import 'data/services/gemini_service.dart';
import 'data/repositories/app_repository.dart';
import 'data/services/fx_service.dart';
import 'data/services/demo_data_service.dart';
import 'data/services/diagnostics_service.dart';
import 'features/security/screens/app_lock_screen.dart';
import 'navigation/app_router.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Fonts are bundled in assets/google_fonts/ — never fetch from the network
  // (runtime fetching crashed with unhandled exceptions on flaky connections).
  GoogleFonts.config.allowRuntimeFetching = false;

  // Keep diagnostic logging alive in release builds: debugPrint is a no-op
  // there, which made on-device debugging impossible (logcat showed nothing
  // while sync/extraction visibly ran).
  if (kReleaseMode) {
    debugPrint = (String? message, {int? wrapWidth}) {
      if (message != null) {
        // ignore: avoid_print
        print(message);
      }
    };
  }

  // Set system UI overlay style
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.dark,
      systemNavigationBarColor: Color(0xFFF5F6FA),
      systemNavigationBarIconBrightness: Brightness.dark,
    ),
  );

  // Initialize local notifications (used by background tasks & insights)
  try {
    await NotificationService().initialize();
  } catch (e) {
    debugPrint('Notification init error: $e');
  }

  // Wire up scheduled statement processing if the user has connected email
  // and enabled automation. Tasks are also (de)registered when the user
  // toggles automation in StatementAutomationScreen.
  try {
    if (await SecureVault.hasEmailCredentials()) {
      await BackgroundService.initialize();
      await BackgroundService.registerTasks();
      await Permission.ignoreBatteryOptimizations.request();
      // One-shot catch-up: older builds crashed the worker on a 32-bit
      // notification id, so statements sat unprocessed for months.
      // v402 re-queues AI timeouts after thinking was disabled.
      try {
        final repo = await AppRepository.getInstance();
        if (!await repo.getBoolSetting('catchup_sync_v402')) {
          for (final item in await repo.getAllStatementQueue()) {
            if (item.status == 'failed' || item.status == 'processing') {
              await repo.updateStatementQueueStatus(item.id, 'pending');
            }
          }
          await BackgroundService.executeNow(
            BackgroundService.statementProcessingTask,
          );
          await repo.setAppSetting('catchup_sync_v402', 'true');
        }
      } catch (e) {
        debugPrint('Catch-up sync schedule error: $e');
      }
    }
  } catch (e) {
    debugPrint('Background service init error: $e');
  }

  // Check if onboarding is complete (with error handling)
  bool onboardingComplete = false;
  try {
    onboardingComplete = await SecureVault.isOnboardingComplete();
  } catch (e) {
    debugPrint('Error checking onboarding status: $e');
    onboardingComplete = false;
  }

  // App-lock preference + currency setup
  bool biometricEnabled = false;
  try {
    final repo = await AppRepository.getInstance();
    biometricEnabled = await repo.getBoolSetting('biometric_enabled');

    // Theme: Light by default (brand direction); user choice persisted in settings.
    final savedTheme = await repo.getAppSetting('theme_mode') ?? 'light';
    final mode = WoThemeMode.values.firstWhere(
      (m) => m.name == savedTheme,
      orElse: () => WoThemeMode.system,
    );
    WoTheme.apply(
      mode,
      WidgetsBinding.instance.platformDispatcher.platformBrightness,
    );

    // Data maintenance: merge per-sender duplicate accounts & sources, and
    // retype credit-card accounts (idempotent, cheap — run every launch).
    // Each step is isolated so one FK failure cannot skip FX seeding.
    try {
      await repo.mergeDuplicateAccounts();
    } catch (e) {
      debugPrint('mergeDuplicateAccounts skipped: $e');
    }
    try {
      await repo.mergeDuplicateSources();
    } catch (e) {
      debugPrint('mergeDuplicateSources skipped: $e');
    }
    try {
      await repo.retypeCardAccounts();
    } catch (e) {
      debugPrint('retypeCardAccounts skipped: $e');
    }
    try {
      await repo.retypeBrokerageAccounts();
    } catch (e) {
      debugPrint('retypeBrokerageAccounts skipped: $e');
    }
    // Anchoring sets opening = closing - effects at the moment it runs, and
    // statements imported afterwards move the balance away from the figure
    // the bank reported. Re-deriving it every launch keeps each account on
    // the number its own statement last stated.
    // One-shot (v4.13.0): anchors written while a statement was routed to
    // the wrong account outlived the misrouting — Deem's card and Emirates
    // NBD's card both sat on the same figure from one document. Forget them
    // all and re-read only the newest statement per source, which is enough
    // to re-anchor every account without three years of history again.
    // One-shot (v4.14.0): senders the app could not name kept pointing at
    // whichever account they were handed years ago, so a Deem statement
    // anchored Emirates NBD's card to Deem's balance. Name them from their
    // domain, re-map, and re-anchor from correctly-routed statements.
    try {
      if (!await repo.getBoolSetting('name_unknown_sources_v4140')) {
        final named = await repo.renameUnknownSources();
        await repo.unmapMisroutedSources();
        await repo.autoMapUnmappedSources();
        await repo.clearAllAnchors();
        final n = await repo.requeueNewestPerSource();
        await repo.setAppSetting('name_unknown_sources_v4140', 'true');
        debugPrint(
          '🏷️ Named $named source(s); $n statement(s) re-queued to re-anchor',
        );
      }
    } catch (e) {
      debugPrint('name_unknown_sources_v4140 skipped: $e');
    }

    try {
      if (!await repo.getBoolSetting('anchor_provenance_v4130')) {
        await repo.clearAllAnchors();
        final n = await repo.requeueNewestPerSource();
        await repo.setAppSetting('anchor_provenance_v4130', 'true');
        debugPrint('⚓ Anchor reset: $n newest statement(s) re-queued');
      }
    } catch (e) {
      debugPrint('anchor_provenance_v4130 skipped: $e');
    }
    try {
      await repo.reapplyAnchors();
    } catch (e) {
      debugPrint('reapplyAnchors skipped: $e');
    }
    // A pot only shows up when money moves through it, so whatever was
    // parked before the imported window is invisible and the balance can
    // read negative. Infer the smallest opening balance consistent with the
    // movements on record.
    try {
      await repo.inferPotOpeningBalances();
    } catch (e) {
      debugPrint('inferPotOpeningBalances skipped: $e');
    }

    // One-shot (v4.1.0): repair the statement pipeline.
    //  * accounts the old loose card heuristic flipped to credit_card (and
    //    re-signed as debt) go back to being bank accounts;
    //  * every statement that failed or imported nothing is re-queued, now
    //    that PDF passwords resolve across all key spaces and statements are
    //    windowed instead of clipped.
    try {
      if (!await repo.getBoolSetting('pipeline_repair_v410')) {
        final fixed = await repo.repairMiscardedAccounts();
        final requeued = await repo.requeueFailedStatements();
        await repo.setAppSetting('pipeline_repair_v410', 'true');
        debugPrint(
          '🩹 Pipeline repair: $fixed account(s) retyped, '
          '$requeued statement(s) re-queued',
        );
      }
    } catch (e) {
      debugPrint('pipeline_repair_v410 skipped: $e');
    }

    // One-shot (v4.1.1): v4.1.0's card repair retyped accounts to `bank`
    // without checking the balance, which moved deeply negative card ledgers
    // into the cash total. Put those back.
    try {
      if (!await repo.getBoolSetting('card_retype_guard_v411')) {
        int n = 0;
        for (final a in await repo.getAllAccounts()) {
          if (a.type != 'bank') continue;
          if (a.balance >= -AmountSanity.maxForCurrency(a.currencyCode) * 0.1) {
            continue;
          }
          await repo.updateAccountType(a.id, 'credit_card');
          n++;
          debugPrint('↩️ ${a.name} back to credit_card (balance ${a.balance})');
        }
        await repo.setAppSetting('card_retype_guard_v411', 'true');
        if (n > 0) debugPrint('🩹 Reverted $n mis-retyped account(s)');
      }
    } catch (e) {
      debugPrint('card_retype_guard_v411 skipped: $e');
    }

    // One-shot (v4.2.1): sources that the old "route to the first account"
    // fallback pointed at the wrong bank are unmapped, so they ask to be
    // mapped rather than importing rupees into an AED card.
    try {
      if (!await repo.getBoolSetting('unmap_misrouted_sources_v421')) {
        final n = await repo.unmapMisroutedSources();
        await repo.setAppSetting('unmap_misrouted_sources_v421', 'true');
        if (n > 0) debugPrint('🔀 Unmapped $n misrouted source(s)');
      }
    } catch (e) {
      debugPrint('unmap_misrouted_sources_v421 skipped: $e');
    }

    // One-shot (v4.3.0): put the ledger back on a sound footing.
    //
    // Statement dates were being invented until 4.2.1 — anything not in
    // ISO-8601 was filed under "today", so years of history sat in the
    // current month. Nothing downstream of that can be trusted until the
    // statements are read again, so this re-queues every processed one.
    // Dedupe means nothing already correct is duplicated; the queue drains
    // a batch at a time in the background.
    try {
      if (!await repo.getBoolSetting('ledger_rebuild_v430')) {
        final mapped = await repo.autoMapUnmappedSources();
        final brokerage = await repo.resetBrokerageLedgers();
        final categorised = await repo.autoCategoriseUncategorised();
        final requeued = await repo.requeueCompletedStatements();
        await repo.setAppSetting('ledger_rebuild_v430', 'true');
        debugPrint(
          '🧱 Ledger rebuild: $mapped source(s) mapped, '
          '$brokerage brokerage row(s) quarantined, '
          '$categorised categorised, $requeued statement(s) re-queued',
        );
      }
    } catch (e) {
      debugPrint('ledger_rebuild_v430 skipped: $e');
    }

    // One-shot (v4.4.2): the 4.3.0 rebuild re-read statements without
    // superseding what the previous read produced, so corrected dates were
    // inserted BESIDE the wrong rows rather than replacing them. Quarantine
    // everything statement-derived and read them all again, now that
    // extraction supersedes properly. Manual entries are untouched.
    try {
      if (!await repo.getBoolSetting('clean_rebuild_v442')) {
        final superseded = await repo.quarantineAllStatementTransactions();
        final requeued = await repo.requeueCompletedStatements();
        await repo.setAppSetting('clean_rebuild_v442', 'true');
        debugPrint(
          '🧱 Clean rebuild: $superseded row(s) quarantined, '
          '$requeued statement(s) re-queued',
        );
      }
    } catch (e) {
      debugPrint('clean_rebuild_v442 skipped: $e');
    }

    // Card repayments arrive as positive numbers on the card statement, so
    // everything imported before 4.5.0 typed them as income. Correct the
    // rows already on file — re-extraction only fixes what it re-reads.
    // Cheap and idempotent, so it runs every launch.
    try {
      final future = await repo.quarantineFutureTransactions();
      final detached = await repo.detachNonFinancialSources();
      if (!await repo.getBoolSetting('gmail_all_mail_backfill_v418')) {
        await repo.removeAppSetting(StatementBacklog.enqueuedFlagKey);
        await repo.setAppSetting('gmail_all_mail_backfill_v418', 'true');
        debugPrint('📬 Archived statement backfill enabled');
      }
      final holdingsRetry = await repo.requeueFailuresMatching(
        'complete holdings snapshot does not match',
      );
      final renamed = await repo.normalizeCardAccountNames();
      final repaired = await repo.reclassifyCardCredits();
      final matched = await repo.detectClassedTransfers();
      if (future + detached + holdingsRetry + renamed + repaired + matched >
          0) {
        debugPrint(
          '🧹 Startup ledger repair: future=$future sources=$detached '
          'holdingsRetry=$holdingsRetry labels=$renamed '
          'payments=$repaired matched=$matched',
        );
      }
    } catch (e) {
      debugPrint('reclassifyCardCredits skipped: $e');
    }

    // One-shot (v4.5.2): the rebuild quarantined each statement's rows and
    // then the duplicate gate matched against those very rows, so every
    // re-read imported nothing and closed itself as "already imported".
    // Re-open them now the gate ignores set-aside rows.
    try {
      if (!await repo.getBoolSetting('requeue_false_empty_v452')) {
        final n = await repo.requeueFalselyEmptyStatements();
        await repo.setAppSetting('requeue_false_empty_v452', 'true');
        if (n > 0) {
          debugPrint('♻️ Re-opened $n statement(s) closed as already-imported');
        }
      }
    } catch (e) {
      debugPrint('requeue_false_empty_v452 skipped: $e');
    }

    // Statements that died on "UNIQUE constraint failed: transactions.id"
    // hit a bug, not a problem with the statement. Re-open them.
    try {
      if (!await repo.getBoolSetting('requeue_pk_failures_v461')) {
        final n = await repo.requeueFailuresMatching('unique constraint');
        await repo.setAppSetting('requeue_pk_failures_v461', 'true');
        if (n > 0) {
          debugPrint('♻️ Re-opened $n statement(s) lost to a key collision');
        }
      }
    } catch (e) {
      debugPrint('requeue_pk_failures_v461 skipped: $e');
    }

    // One-shot (v4.7.0): statements were routed by sender, so card and
    // account statements from the same bank shared one account — which is
    // why Wio card repayments read as income. Routing now follows the
    // document, so everything must be read again to land correctly.
    try {
      if (!await repo.getBoolSetting('route_by_kind_v470')) {
        final superseded = await repo.quarantineAllStatementTransactions();
        final requeued = await repo.requeueCompletedStatements();
        await repo.setAppSetting('route_by_kind_v470', 'true');
        debugPrint(
          '🔀 Re-route rebuild: $superseded row(s) set aside, '
          '$requeued statement(s) re-queued',
        );
      }
    } catch (e) {
      debugPrint('route_by_kind_v470 skipped: $e');
    }

    // One-shot (v4.8.0): savings pots are now modelled, so money parked in
    // a fixed deposit stops reading as spending. Read everything once more
    // so the whole history lands with correct dates, the right account per
    // document, card repayments out of income, and pots as balances.
    try {
      if (!await repo.getBoolSetting('savings_pots_rebuild_v480')) {
        final superseded = await repo.quarantineAllStatementTransactions();
        final requeued = await repo.requeueCompletedStatements();
        await repo.setAppSetting('savings_pots_rebuild_v480', 'true');
        debugPrint(
          '🪣 Pot rebuild: $superseded row(s) set aside, '
          '$requeued statement(s) re-queued',
        );
      }
    } catch (e) {
      debugPrint('savings_pots_rebuild_v480 skipped: $e');
    }

    // One-shot (v4.9.0): a savings statement that scored too few markers
    // stayed in the credit-card account it had been aimed at, where its
    // balance was stored as debt. Marker set widened; read everything once
    // more so each statement lands in the right account. Also reclassifies
    // non-statements out of the failure list.
    try {
      if (!await repo.getBoolSetting('kind_markers_rebuild_v490')) {
        await repo.reclassifyNonStatements();
        final superseded = await repo.quarantineAllStatementTransactions();
        final requeued = await repo.requeueCompletedStatements();
        await repo.setAppSetting('kind_markers_rebuild_v490', 'true');
        debugPrint(
          '🧭 Routing rebuild: $superseded row(s) set aside, '
          '$requeued statement(s) re-queued',
        );
      }
    } catch (e) {
      debugPrint('kind_markers_rebuild_v490 skipped: $e');
    }

    // One-shot (v4.10.0): narrations were capped at 40 characters, which cut
    // the pot name off the FUNDING side of a savings transfer — so deposits
    // read as spending while withdrawals were recognised, and a fixed
    // deposit showed a large negative balance. Also re-runs source mapping,
    // since splitting Emirates NBD left other banks' senders pointing at it.
    try {
      if (!await repo.getBoolSetting('narration_rebuild_v4100')) {
        await repo.unmapMisroutedSources();
        await repo.autoMapUnmappedSources();
        final superseded = await repo.quarantineAllStatementTransactions();
        final requeued = await repo.requeueCompletedStatements();
        await repo.setAppSetting('narration_rebuild_v4100', 'true');
        debugPrint(
          '📝 Narration rebuild: $superseded row(s) set aside, '
          '$requeued statement(s) re-queued',
        );
      }
    } catch (e) {
      debugPrint('narration_rebuild_v4100 skipped: $e');
    }

    // One-shot: remove AI-misparsed mega-amounts (e.g. Travclan ₹billions)
    // and reset affected account closing anchors so balances can recover.
    try {
      if (!await repo.getBoolSetting('absurd_tx_quarantine_v1')) {
        final n = await repo.quarantineAbsurdTransactions();
        await repo.setAppSetting('absurd_tx_quarantine_v1', 'true');
        debugPrint('🧹 Absurd-tx quarantine removed $n rows');
      }
    } catch (e) {
      debugPrint('absurd_tx_quarantine skipped: $e');
    }

    // Built-in Qwen key so extraction works without a Google Gemini key.
    try {
      await GeminiService.seedDefaultKey();
    } catch (e) {
      debugPrint('AI key seed error: $e');
    }

    // Marketing/demo builds only (flutter build … --dart-define=DEMO=true):
    // seeds a fully fictional dataset for screenshots.
    if (const bool.fromEnvironment('DEMO')) {
      await DemoDataService.seed(repo);
    }

    // Leave a health report behind on every launch. The release build cannot
    // be inspected with `run-as`, and a periodic WorkManager job refuses to
    // be forced early, so an ordinary app open is the reliable way to make
    // the ledger's state readable over ADB:
    //   adb shell cat /sdcard/Android/data/<pkg>/files/wo_diagnostics.json
    try {
      final db = AppRepository.database;
      if (db != null) await DiagnosticsService.dump(db, repo);
    } catch (e) {
      debugPrint('Diagnostics dump skipped: $e');
    }

    // Ensure FX rates are populated, repair any pre-multi-currency data once,
    // then refresh live rates in the background.
    await FxService.ensureSeeded(repo);
    if (!await repo.getBoolSetting('currency_repaired_v1')) {
      await repo.repairCurrencies();
      await repo.setAppSetting('currency_repaired_v1', 'true');
    }
    // DEMO builds use the fixed fallback rates only — skipping the live refresh
    // keeps every screen's conversions identical for reproducible screenshots.
    if (!const bool.fromEnvironment('DEMO')) {
      FxService.refresh(repo).then((_) => repo.repairCurrencies());
    }
  } catch (e) {
    debugPrint('Startup currency/setting error: $e');
  }

  runApp(
    ProviderScope(
      child: WealthOrbitApp(
        onboardingComplete: onboardingComplete,
        biometricEnabled: biometricEnabled,
      ),
    ),
  );
}

class WealthOrbitApp extends StatefulWidget {
  final bool onboardingComplete;
  final bool biometricEnabled;

  const WealthOrbitApp({
    super.key,
    required this.onboardingComplete,
    required this.biometricEnabled,
  });

  @override
  State<WealthOrbitApp> createState() => _WealthOrbitAppState();
}

class _WealthOrbitAppState extends State<WealthOrbitApp>
    with WidgetsBindingObserver {
  late bool _unlocked = !widget.biometricEnabled;
  late final _router = AppRouter.createRouter(
    onboardingComplete: widget.onboardingComplete,
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    WoTheme.revision.addListener(_onThemeChanged);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    WoTheme.revision.removeListener(_onThemeChanged);
    _router.dispose();
    super.dispose();
  }

  void _onThemeChanged() {
    if (mounted) setState(() {});
    _syncSystemChrome();
  }

  @override
  void didChangePlatformBrightness() {
    // Follow OS theme when in System mode.
    WoTheme.apply(
      WoTheme.mode,
      WidgetsBinding.instance.platformDispatcher.platformBrightness,
    );
  }

  void _syncSystemChrome() {
    SystemChrome.setSystemUIOverlayStyle(
      SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: WoTheme.isDark
            ? Brightness.light
            : Brightness.dark,
        systemNavigationBarColor: WoColors.bg,
        systemNavigationBarIconBrightness: WoTheme.isDark
            ? Brightness.light
            : Brightness.dark,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    _syncSystemChrome();
    return MaterialApp.router(
      title: 'WealthOrbit',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: WoTheme.isDark ? Brightness.dark : Brightness.light,
        primaryColor: WoColors.gold,
        scaffoldBackgroundColor: WoColors.bg,
        colorScheme:
            (WoTheme.isDark
                    ? const ColorScheme.dark()
                    : const ColorScheme.light())
                .copyWith(
                  primary: WoColors.gold,
                  secondary: WoColors.indigo,
                  surface: WoColors.surface,
                  error: WoColors.red,
                ),
        textTheme: GoogleFonts.poppinsTextTheme(
          (WoTheme.isDark ? ThemeData.dark() : ThemeData.light()).textTheme,
        ),
        appBarTheme: AppBarTheme(backgroundColor: WoColors.bg, elevation: 0),
        datePickerTheme: DatePickerThemeData(backgroundColor: WoColors.surface),
        snackBarTheme: SnackBarThemeData(
          backgroundColor: WoColors.surfaceHi,
          contentTextStyle: GoogleFonts.inter(
            color: WoColors.textHi,
            fontSize: 13,
          ),
          behavior: SnackBarBehavior.floating,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
          ),
        ),
      ),
      routerConfig: _router,
      builder: (context, child) {
        if (_unlocked) return child ?? const SizedBox.shrink();
        return AppLockScreen(
          onUnlocked: () => setState(() => _unlocked = true),
        );
      },
    );
  }
}
