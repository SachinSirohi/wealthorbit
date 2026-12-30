import '../data/services/notification_service.dart';
import '../features/finance_inbox/screens/finance_inbox_screen.dart';
import 'package:flutter/material.dart';
import 'package:go_router/go_router.dart';
import '../features/dashboard/screens/home_screen.dart';
import '../features/onboarding/screens/onboarding_screen.dart';
import '../features/settings/screens/statement_automation_screen.dart';
import '../features/health/screens/data_health_screen.dart';
import '../features/net_worth/screens/net_worth_screen.dart';
import '../features/real_estate/screens/real_estate_screen.dart';
import '../features/goals/screens/goals_screen.dart';
import '../features/expenses/screens/expenses_screen.dart';
import '../features/investments/screens/investments_screen.dart';
import '../features/reports/screens/reports_screen.dart';
import '../features/transactions/screens/transactions_screen.dart';
import '../features/accounts/screens/accounts_screen.dart';
import '../features/assets/screens/assets_screen.dart';
import '../features/coach/screens/financial_coach_screen.dart';
import 'main_shell.dart';

/// App route definitions
class AppRoutes {
  static const String home = '/';
  static const String onboarding = '/onboarding';
  static const String netWorth = '/net-worth';
  static const String realEstate = '/real-estate';
  static const String goals = '/goals';
  static const String expenses = '/expenses';
  static const String investments = '/investments';
  static const String reports = '/reports';
  static const String settings = '/settings';
  static const String dataHealth = '/data-health';
  static const String transactions = '/transactions';
  static const String accounts = '/accounts';
  static const String assets = '/assets';
  static const String coach = '/coach';
  static const String financeInbox = '/finance-inbox';
  
  // Sub-routes
  static const String propertyDetail = '/real-estate/:id';
  static const String goalDetail = '/goals/:id';
  static const String addTransaction = '/add-transaction';
  static const String addProperty = '/add-property';
  static const String addInvestment = '/add-investment';
  static const String addGoal = '/add-goal';
}

/// App router configuration with go_router
class AppRouter {
  static final _rootNavigatorKey = GlobalKey<NavigatorState>();
  static final _shellNavigatorKey = GlobalKey<NavigatorState>();

  /// Build the app router. Starts on onboarding when it has not been completed.
  static GoRouter createRouter({bool onboardingComplete = true}) {
    final router = GoRouter(
    navigatorKey: _rootNavigatorKey,
    initialLocation: onboardingComplete ? AppRoutes.home : AppRoutes.onboarding,
    debugLogDiagnostics: true,
    routes: [
      // Full-screen onboarding (outside the bottom-nav shell)
      GoRoute(
        path: AppRoutes.onboarding,
        builder: (context, state) => const OnboardingScreen(),
      ),
      // Main shell with bottom navigation
      ShellRoute(
        navigatorKey: _shellNavigatorKey,
        builder: (context, state, child) => MainShell(child: child),
        routes: [
          GoRoute(path: AppRoutes.financeInbox, builder: (context, state) => const FinanceInboxScreen()),
          GoRoute(
            path: AppRoutes.home,
            pageBuilder: (context, state) => _buildPageWithAnimation(
              state,
              const HomeScreen(),
            ),
          ),
          GoRoute(
            path: AppRoutes.netWorth,
            pageBuilder: (context, state) => _buildPageWithAnimation(
              state,
              const NetWorthScreen(),
            ),
          ),
          GoRoute(
            path: AppRoutes.realEstate,
            pageBuilder: (context, state) => _buildPageWithAnimation(
              state,
              const RealEstateScreen(),
            ),
          ),
          GoRoute(
            path: AppRoutes.goals,
            pageBuilder: (context, state) => _buildPageWithAnimation(
              state,
              const GoalsScreen(),
            ),
          ),
          GoRoute(
            path: AppRoutes.expenses,
            pageBuilder: (context, state) => _buildPageWithAnimation(
              state,
              const ExpensesScreen(),
            ),
          ),
          GoRoute(
            path: AppRoutes.investments,
            pageBuilder: (context, state) => _buildPageWithAnimation(
              state,
              const InvestmentsScreen(),
            ),
          ),
          GoRoute(
            path: AppRoutes.reports,
            pageBuilder: (context, state) => _buildPageWithAnimation(
              state,
              const ReportsScreen(),
            ),
          ),
          GoRoute(
            path: AppRoutes.transactions,
            pageBuilder: (context, state) => _buildPageWithAnimation(
              state,
              const TransactionsScreen(),
            ),
          ),
          GoRoute(
            path: AppRoutes.accounts,
            pageBuilder: (context, state) => _buildPageWithAnimation(
              state,
              const AccountsScreen(),
            ),
          ),
          GoRoute(
            path: AppRoutes.assets,
            pageBuilder: (context, state) => _buildPageWithAnimation(
              state,
              const AssetsScreen(),
            ),
          ),
          GoRoute(
            path: AppRoutes.settings,
            pageBuilder: (context, state) => _buildPageWithAnimation(
              state,
              const StatementAutomationScreen(),
            ),
          ),
          GoRoute(
            path: AppRoutes.coach,
            pageBuilder: (context, state) => _buildPageWithAnimation(
              state,
              const FinancialCoachScreen(),
            ),
          ),
          GoRoute(
            path: AppRoutes.dataHealth,
            pageBuilder: (context, state) => _buildPageWithAnimation(
              state,
              const DataHealthScreen(),
            ),
          ),
        ],
      ),
    ],
  );
    NotificationService.onFinanceInboxOpen = () {
      if (onboardingComplete) router.go(AppRoutes.financeInbox);
    };
    if (onboardingComplete && NotificationService.pendingFinanceInbox) {
      NotificationService.pendingFinanceInbox = false;
      WidgetsBinding.instance.addPostFrameCallback((_) => router.go(AppRoutes.financeInbox));
    }
    return router;
  }

  /// iOS-style page transition
  static CustomTransitionPage _buildPageWithAnimation(
    GoRouterState state,
    Widget child,
  ) {
    return CustomTransitionPage(
      key: state.pageKey,
      child: child,
      transitionDuration: const Duration(milliseconds: 300),
      reverseTransitionDuration: const Duration(milliseconds: 250),
      transitionsBuilder: (context, animation, secondaryAnimation, child) {
        // iOS-style slide transition
        const begin = Offset(1.0, 0.0);
        const end = Offset.zero;
        const curve = Curves.easeInOutCubic;
        
        final tween = Tween(begin: begin, end: end).chain(
          CurveTween(curve: curve),
        );
        
        final offsetAnimation = animation.drive(tween);
        
        // Fade effect for smoother transition
        final fadeAnimation = CurvedAnimation(
          parent: animation,
          curve: Curves.easeIn,
        );

        return SlideTransition(
          position: offsetAnimation,
          child: FadeTransition(
            opacity: fadeAnimation,
            child: child,
          ),
        );
      },
    );
  }
}
