import 'package:flutter/material.dart';
import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:drift/drift.dart' show Value;
import '../../../core/theme/wo_design.dart';
import '../../../core/utils/currency_utils.dart';
import '../../../data/database/database.dart';
import '../../../data/repositories/app_repository.dart';
import '../../../data/services/secure_vault.dart';
import '../widgets/transfer_sheet.dart';
import '../../reconciliation/screens/reconciliation_screen.dart';

class AccountsScreen extends StatefulWidget {
  const AccountsScreen({super.key});

  @override
  State<AccountsScreen> createState() => _AccountsScreenState();
}

class _AccountsScreenState extends State<AccountsScreen> {
  AppRepository? _repo;
  List<Account> _accounts = [];
  bool _isLoading = true;
  double _totalBalance = 0;
  double _cardDebt = 0;
  List<Account> _untrusted = [];
  String _base = 'AED';
  Map<String, String> _accountLabels = {};


  @override
  void initState() {
    super.initState();
    _initializeData();
  }

  Future<void> _initializeData() async {
    try {
      _repo = await AppRepository.getInstance();
      if (!mounted) return;
      await _loadData();
    } catch (e) {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  Future<void> _loadData() async {
    if (!mounted) return;
    setState(() => _isLoading = true);

    try {
      final accounts = await _repo!.getAllAccounts();
      if (!mounted) return;
      // Convert each account to the base currency for the headline total.
      final total = await _repo!.getTotalAccountBalance();
      final cardDebt = await _repo!.getCreditCardOutstanding();
      final untrusted = await _repo!.getUntrustworthyAccounts();
      final base = await SecureVault.getBaseCurrency();
      final labels = <String, String>{};
      const kinds = {'bank': 'Bank account', 'credit_card': 'Credit card',
        'saving_space': 'Saving Space', 'fixed_saving_space': 'Fixed Saving Space'};
      for (final account in accounts) {
        final kind = await _repo!.getAppSetting('account_kind_${account.id}');
        final name = await _repo!.getAppSetting('document_label_${account.id}');
        if (kind != null) labels[account.id] = {?name, kinds[kind] ?? kind}.join(' · ');
      }

      if (!mounted) return;
      setState(() {
        _accounts = accounts;
        _accountLabels = labels;
        _totalBalance = total;
        _cardDebt = cardDebt;
        _untrusted = untrusted;
        _base = base;
        _isLoading = false;
      });
    } catch (e) {
      if (mounted) {
        setState(() => _isLoading = false);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: WoColors.bg,
      body: CustomScrollView(
        slivers: [
          _buildAppBar(),
          _buildTotalCard(),
          if (_isLoading)
            SliverFillRemaining(
              child: Center(child: CircularProgressIndicator(color: WoColors.gold)),
            )
          else if (_accounts.isEmpty)
            _buildEmptyState()
          else
            _buildAccountList(),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _showAddAccountSheet(),
        backgroundColor: WoColors.gold,
        icon: const Icon(CupertinoIcons.add, color: Colors.black),
        label: Text('Add Account', style: GoogleFonts.poppins(color: Colors.black, fontWeight: FontWeight.w600)),
      ).animate().scale(delay: 300.ms),
    );
  }

  Widget _buildAppBar() {
    return SliverAppBar(
      expandedHeight: 100,
      floating: true,
      pinned: true,
      backgroundColor: WoColors.bg,
      actions: [
        IconButton(
          tooltip: 'Transfer / Pay Bill',
          icon: Icon(CupertinoIcons.arrow_right_arrow_left, color: WoColors.textMid),
          onPressed: _accounts.length < 2 ? null : _showTransfer,
        ),
        IconButton(
          tooltip: 'Reconcile',
          icon: Icon(CupertinoIcons.checkmark_seal, color: WoColors.textMid),
          onPressed: _accounts.isEmpty
              ? null
              : () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const ReconciliationScreen()),
                  ),
        ),
      ],
      flexibleSpace: FlexibleSpaceBar(
        title: Text('Accounts', style: WoText.display()),
        titlePadding: const EdgeInsets.only(left: 20, bottom: 16),
      ),
    );
  }

  Future<void> _showTransfer({Account? creditCard}) async {
    final ok = await TransferSheet.show(
      context,
      repository: _repo!,
      accounts: _accounts,
      creditCard: creditCard,
    );
    if (ok == true) _loadData();
  }

  Widget _buildTotalCard() {
    return SliverToBoxAdapter(
      child: Container(
        margin: const EdgeInsets.all(20),
        padding: const EdgeInsets.all(24),
        decoration: woCard(goldGlow: true),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('CASH BALANCE', style: WoText.label(color: WoColors.gold)),
            const SizedBox(height: 10),
            Text(CurrencyUtils.format(_totalBalance, _base, decimals: 2), style: WoText.hero()),
            const SizedBox(height: 6),
            Text(
              _cardDebt > 0
                  // The headline deliberately excludes credit cards; saying so
                  // stops it reading as net position when a card is in debt.
                  ? '${_accounts.length} accounts · ${CurrencyUtils.format(_cardDebt, _base, decimals: 0)} card debt not included'
                  : '${_accounts.length} accounts connected',
              style: WoText.caption(color: WoColors.textLo)),
            if (_untrusted.isNotEmpty) ...[
              const SizedBox(height: 10),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                  color: WoColors.red.withValues(alpha: 0.10),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(CupertinoIcons.exclamationmark_triangle_fill,
                        color: WoColors.red, size: 15),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '${_untrusted.map((a) => a.name).join(', ')} '
                        '${_untrusted.length == 1 ? 'is' : 'are'} not counted above — '
                        'balances are unverified, estimated, stale or unexplained. '
                        'Add the PDF password in Statements & Automation and sync.',
                        style: WoText.caption(color: WoColors.red),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ).animate().fadeIn().slideY(begin: 0.1),
    );
  }

  Widget _buildEmptyState() {
    return SliverFillRemaining(
      child: WoEmptyState(
        icon: CupertinoIcons.creditcard,
        title: 'No accounts yet',
        hint: 'Add your bank accounts, cards & wallets',
        ctaLabel: 'Add Account',
        onCta: _showAddAccountSheet,
      ).animate().fadeIn(),
    );
  }

  Widget _buildAccountList() {
    // Group by type
    final byType = <String, List<Account>>{};
    for (var a in _accounts) {
      byType.putIfAbsent(a.type, () => []).add(a);
    }

    return SliverList(
      delegate: SliverChildBuilderDelegate(
        (context, index) {
          final types = byType.keys.toList();
          final type = types[index];
          final accounts = byType[type]!;

          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              WoSectionHeader(
                _getTypeLabel(type),
                padding: const EdgeInsets.fromLTRB(22, 14, 22, 8),
              ),
              ...accounts.asMap().entries.map((entry) {
                return _buildAccountTile(entry.value)
                  .animate(delay: (entry.key * 50).ms)
                  .fadeIn()
                  .slideX(begin: 0.05);
              }),
            ],
          );
        },
        childCount: byType.keys.length,
      ),
    );
  }

  String _getTypeLabel(String type) {
    final labels = {
      'bank': 'Bank Accounts',
      'credit_card': 'Credit Cards',
      'wallet': 'Digital Wallets',
      'cash': 'Cash',
      'investment': 'Investment Accounts',
      'brokerage': 'Brokerage · net contributions',
    };
    return labels[type] ?? type.toUpperCase();
  }

  Widget _buildAccountTile(Account account) {
    final typeIcons = {
      'bank': CupertinoIcons.building_2_fill,
      'credit_card': CupertinoIcons.creditcard_fill,
      'wallet': CupertinoIcons.money_dollar_circle_fill,
      'cash': CupertinoIcons.money_dollar,
      'investment': CupertinoIcons.chart_bar_fill,
      'brokerage': CupertinoIcons.graph_square_fill,
    };

    final typeColors = {
      'bank': WoColors.blue,
      'credit_card': WoColors.red,
      'wallet': WoColors.indigo,
      'cash': WoColors.mint,
      'investment': WoColors.gold,
      'brokerage': WoColors.gold,
    };

    final icon = typeIcons[account.type] ?? CupertinoIcons.circle;
    final color = typeColors[account.type] ?? WoColors.textMid;

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 20, vertical: 5),
      decoration: woCard(radius: 18),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
        leading: WoIconBubble(icon, color: color, size: 46),
        title: Text(account.name, style: WoText.subtitle()),
        // A brokerage balance is money sent in minus money taken out — the
        // holdings themselves live on the Invest tab, so this is not cash.
        subtitle: account.type == 'brokerage'
            ? Text('Contributions · holdings on Invest tab', style: WoText.caption())
            : (_accountLabels[account.id] ?? account.institution) != null
                ? Text(_accountLabels[account.id] ?? account.institution!, style: WoText.caption())
                : null,
        trailing: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Text(
              CurrencyUtils.format(account.balance, account.currencyCode, decimals: 2),
              style: WoText.num(color: account.balance >= 0 ? WoColors.textHi : WoColors.red),
            ),
            Text(account.currencyCode, style: WoText.caption(color: WoColors.textLo)),
          ],
        ),
        onTap: () => _showEditAccountSheet(account),
      ),
    );
  }

  void _showAddAccountSheet() {
    _showAccountSheet(null);
  }

  void _showEditAccountSheet(Account account) {
    _showAccountSheet(account);
  }

  Future<void> _showAccountSheet(Account? existing) async {
    final isEditing = existing != null;
    // A dated statement anchor owns the balance; a typed figure would be
    // overwritten by the next recompute, so the field is locked instead.
    final anchor = isEditing ? await _repo!.getAnchorInfo(existing.id) : null;
    if (!mounted) return;
    final anchored = anchor != null && anchor.date != null;
    final initialBalanceText =
        existing == null ? '0' : CurrencyUtils.plainAmount(existing.balance);
    final nameController = TextEditingController(text: existing?.name ?? '');
    final balanceController = TextEditingController(text: initialBalanceText);
    final institutionController = TextEditingController(text: existing?.institution ?? '');
    String type = existing?.type ?? 'bank';
    String currency = existing?.currencyCode ?? 'AED';

    final types = [
      {'value': 'bank', 'label': 'Bank Account'},
      {'value': 'credit_card', 'label': 'Credit Card'},
      {'value': 'wallet', 'label': 'Digital Wallet'},
      {'value': 'cash', 'label': 'Cash'},
      {'value': 'investment', 'label': 'Investment Account'},
    ];

    final currencies = ['AED', 'USD', 'INR', 'EUR', 'GBP'];

    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (context) => StatefulBuilder(
        builder: (context, setSheetState) => Container(
          height: MediaQuery.of(context).size.height * 0.8,
          decoration: BoxDecoration(
            color: WoColors.surface,
            borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
            border: Border(top: BorderSide(color: WoColors.borderHi, width: 1)),
          ),
          child: Column(
            children: [
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: WoSheetHandle(),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(isEditing ? 'Edit Account' : 'Add Account', style: WoText.title()),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (isEditing && existing.type == 'credit_card' && _accounts.length > 1)
                          TextButton.icon(
                            icon: Icon(CupertinoIcons.creditcard, color: WoColors.gold, size: 18),
                            label: Text('Pay Bill', style: GoogleFonts.poppins(color: WoColors.gold)),
                            onPressed: () {
                              Navigator.pop(context);
                              _showTransfer(creditCard: existing);
                            },
                          ),
                        if (isEditing)
                          IconButton(
                            icon: Icon(CupertinoIcons.trash, color: WoColors.red),
                            onPressed: () async {
                              await _repo!.deleteAccount(existing.id);
                              if (!context.mounted) return;
                              Navigator.pop(context);
                              _loadData();
                              HapticFeedback.heavyImpact();
                            },
                          ),
                      ],
                    ),
                  ],
                ),
              ),
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Column(
                    children: [
                      // Account Name
                      TextField(
                        controller: nameController,
                        style: WoText.bodyHi(),
                        decoration: woInput('Account Name'),
                      ),
                      const SizedBox(height: 16),
                      // Institution
                      TextField(
                        controller: institutionController,
                        style: WoText.bodyHi(),
                        decoration: woInput('Bank/Institution (Optional)'),
                      ),
                      const SizedBox(height: 16),
                      // Type Dropdown
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        decoration: woWell(),
                        child: DropdownButtonHideUnderline(
                          child: DropdownButton<String>(
                            value: type,
                            dropdownColor: WoColors.surface,
                            isExpanded: true,
                            items: types.map((t) => DropdownMenuItem(
                              value: t['value'],
                              child: Text(t['label']!, style: WoText.bodyHi()),
                            )).toList(),
                            onChanged: (val) => setSheetState(() => type = val!),
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      // Currency & Balance Row
                      Row(
                        children: [
                          SizedBox(
                            width: 100,
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 16),
                              decoration: woWell(),
                              child: DropdownButtonHideUnderline(
                                child: DropdownButton<String>(
                                  value: currency,
                                  dropdownColor: WoColors.surface,
                                  items: currencies.map((c) => DropdownMenuItem(
                                    value: c,
                                    child: Text(c, style: WoText.bodyHi()),
                                  )).toList(),
                                  onChanged: (val) => setSheetState(() => currency = val!),
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: TextField(
                              controller: balanceController,
                              enabled: !anchored,
                              keyboardType: const TextInputType.numberWithOptions(decimal: true, signed: true),
                              style: WoText.bodyHi(),
                              decoration: woInput(anchored ? 'Balance (set by statement)' : 'Current Balance'),
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(20),
                child: SizedBox(
                  width: double.infinity,
                  child: ElevatedButton(
                    onPressed: () async {
                      if (nameController.text.isEmpty) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text('Please enter account name')),
                        );
                        return;
                      }

                      final balanceText = balanceController.text.trim();
                      final balanceChanged = !anchored && balanceText != initialBalanceText;
                      final parsedBalance = double.tryParse(balanceText);
                      if (isEditing && balanceChanged && parsedBalance == null) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Please enter a valid balance')),
                        );
                        return;
                      }
                      final institution = Value(institutionController.text.isNotEmpty ? institutionController.text : null);

                      if (isEditing) {
                        // The balance is derived from the ledger, so an edit
                        // never writes it directly: saving the displayed
                        // balance as the opening balance counted every
                        // existing transaction twice, even on a rename.
                        await _repo!.updateAccount(
                          existing.id,
                          AccountsCompanion(
                            name: Value(nameController.text),
                            type: Value(type),
                            currencyCode: Value(currency),
                            institution: institution,
                          ),
                        );
                        if (balanceChanged) {
                          await _repo!.setManualBalance(existing.id, parsedBalance!);
                        } else if (type != existing.type) {
                          await _repo!.recomputeAccountBalance(existing.id);
                        }
                      } else {
                        // A new account has no ledger yet, so what the user
                        // types is both its opening and its current balance.
                        final enteredBalance = parsedBalance ?? 0;
                        await _repo!.insertAccount(AccountsCompanion(
                          id: Value(DateTime.now().millisecondsSinceEpoch.toString()),
                          name: Value(nameController.text),
                          type: Value(type),
                          currencyCode: Value(currency),
                          balance: Value(enteredBalance),
                          openingBalance: Value(enteredBalance),
                          institution: institution,
                        ));
                      }

                      if (!context.mounted) return;
                      Navigator.pop(context);
                      _loadData();
                      HapticFeedback.mediumImpact();
                    },
                    style: WoButtons.primary,
                    child: Text(isEditing ? 'Update' : 'Add Account'),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

}
