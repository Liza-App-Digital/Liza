import 'dart:async';

// This package also supports Flutter releases before the Material split.
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:url_launcher/url_launcher.dart';

import 'checkout_api.dart';
import 'checkout_controller.dart';
import 'payment_method_display.dart';
import 'payment_methods_style.dart';
import 'saved_payment_method_tile.dart';

typedef BankUrlOpener = Future<bool> Function(Uri);

const _bindingMethods = {
  SavedPaymentMethodType.sbp,
  SavedPaymentMethodType.card
};

class Pf2CheckoutStrings {
  const Pf2CheckoutStrings({
    this.paymentMethod = 'Способ оплаты',
    this.addBinding = 'Добавить счёт СБП',
    this.addPaymentMethod = 'Добавить способ',
    this.addPaymentMethodTitle = 'Добавить способ оплаты',
    this.sbpOption = 'Счёт СБП',
    this.sbpOptionHint = 'Подтверждение в приложении банка',
    this.cardOption = 'Банковская карта',
    this.cardOptionHint = 'Добавление через защищённую форму',
    this.bindingHint =
        'Привяжите счёт, чтобы платить через СБП. При привязке деньги не списываются.',
    this.paid = 'Оплачено',
    this.refresh = 'Проверить статус',
    this.pay = 'Оплатить',
    this.payAgain = 'Попробовать снова',
    this.manageMethods = 'Управлять счетами',
    this.englishBinding = false,
  });

  final bool englishBinding;

  final String paymentMethod,
      addBinding,
      addPaymentMethod,
      addPaymentMethodTitle,
      sbpOption,
      sbpOptionHint,
      cardOption,
      cardOptionHint,
      bindingHint,
      paid,
      refresh,
      pay,
      payAgain,
      manageMethods;
}

const _strings = Pf2CheckoutStrings();
Widget _spinner([double size = 20]) => SizedBox.square(
    dimension: size, child: const CircularProgressIndicator(strokeWidth: 2));

bool get _hasMobileBankApps =>
    defaultTargetPlatform == TargetPlatform.android ||
    defaultTargetPlatform == TargetPlatform.iOS;

Future<bool> _launchBankUrl(Uri uri,
    {required bool selected, bool card = false}) async {
  final useBrowser = defaultTargetPlatform == TargetPlatform.iOS ||
      (card && defaultTargetPlatform == TargetPlatform.android);
  if (!selected &&
      !kIsWeb &&
      useBrowser &&
      await supportsLaunchMode(LaunchMode.inAppBrowserView)) {
    return launchUrl(uri, mode: LaunchMode.inAppBrowserView);
  }
  return launchUrl(uri, mode: LaunchMode.externalApplication);
}

class Pf2CreateBindingButton extends StatelessWidget {
  const Pf2CreateBindingButton({super.key, required this.controller});
  final CheckoutController controller;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: controller,
        builder: (_, __) => FilledButton(
          onPressed:
              controller.canCreateBinding ? controller.createBinding : null,
          child: Text(controller.isBindingRecovery
              ? 'Восстановить привязку СБП'
              : 'Создать привязку СБП'),
        ),
      );
}

class Pf2OpenBankButton extends StatefulWidget {
  const Pf2OpenBankButton({
    super.key,
    required this.controller,
    this.openBankUrl,
    this.primary = false,
  });
  final CheckoutController controller;
  final BankUrlOpener? openBankUrl;
  final bool primary;

  @override
  State<Pf2OpenBankButton> createState() => _Pf2OpenBankButtonState();
}

class _Pf2OpenBankButtonState extends State<Pf2OpenBankButton> {
  bool _opening = false;
  Uri? _unavailable;

  Future<bool> _tryOpen(Uri uri, {required bool selected}) async {
    try {
      final opener = widget.openBankUrl;
      return await (opener != null
          ? opener(uri)
          : _launchBankUrl(uri, selected: selected));
    } catch (_) {
      return false;
    }
  }

  Future<void> _open() async {
    final controller = widget.controller;
    final binding = controller.qrUrl;
    if (_opening || binding == null || !controller.canOpenBank) return;
    setState(() {
      _opening = true;
      _unavailable = null;
    });
    var failed = false;
    try {
      final options = controller.bankOptions;
      final selected = options.isNotEmpty;
      final url = selected ? await _selectBank(options) : controller.bankUrl;
      if (!mounted ||
          widget.controller != controller ||
          controller.qrUrl != binding ||
          url == null) {
        return;
      }
      if (selected && !controller.bankOptions.any((bank) => bank.url == url)) {
        return;
      }
      failed = !await _tryOpen(url, selected: selected);
    } finally {
      if (mounted) {
        setState(() {
          _opening = false;
          _unavailable = failed ? binding : null;
        });
      }
    }
  }

  Future<Uri?> _selectBank(List<SbpBankOption> options) {
    var query = '';
    return showDialog<Uri>(
      context: context,
      builder: (context) => StatefulBuilder(builder: (context, setDialogState) {
        final results = options.where(
          (bank) => bank.name.toLowerCase().contains(query),
        );
        return SimpleDialog(
          title: const Text('Выберите банк'),
          children: [
            if (options.length > 8)
              Padding(
                padding: const EdgeInsets.fromLTRB(24, 0, 24, 8),
                child: TextField(
                  decoration: const InputDecoration(labelText: 'Найти банк'),
                  onChanged: (value) => setDialogState(
                    () => query = value.trim().toLowerCase(),
                  ),
                ),
              ),
            for (final bank in results)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(context, bank.url),
                child: Text(bank.name),
              ),
            if (results.isEmpty)
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 24, vertical: 12),
                child: Text('Банк не найден'),
              ),
          ],
        );
      }),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.controller,
        builder: (_, __) {
          final controller = widget.controller;
          final open = !_opening && controller.canOpenBank ? _open : null;
          final launchFailed =
              _unavailable != null && _unavailable == controller.qrUrl;
          const label = Text('Выбрать банк');
          return Column(mainAxisSize: MainAxisSize.min, children: [
            if (widget.primary)
              FilledButton(onPressed: open, child: label)
            else
              OutlinedButton(onPressed: open, child: label),
            if (launchFailed && controller.bankOptions.isEmpty)
              const Text(
                  'Не удалось открыть список банков. Попробуйте ещё раз.'),
            if (launchFailed && controller.bankOptions.isNotEmpty) ...[
              Text(_hasMobileBankApps
                  ? 'Не удалось открыть приложение. Выберите другой банк или попробуйте ещё раз.'
                  : 'Не удалось открыть приложение. Выберите другой банк или отсканируйте QR.'),
              if (!_hasMobileBankApps) Pf2BindingQr(controller: controller),
            ],
          ]);
        },
      );
}

class Pf2BindingQr extends StatelessWidget {
  const Pf2BindingQr({super.key, required this.controller, this.size = 200});
  final CheckoutController controller;
  final double size;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: controller,
        builder: (_, __) {
          final payload = controller.qrPayload;
          if (payload == null) return const SizedBox.shrink();
          return Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(16),
              border: Border.all(
                color: Theme.of(context).colorScheme.outlineVariant,
              ),
            ),
            child: SizedBox.square(
              dimension: size,
              child: QrImageView(
                data: payload,
                size: size,
                backgroundColor: Colors.white,
                padding: EdgeInsets.all(size * 0.15),
                semanticsLabel: 'QR-код для подтверждения привязки в банке',
              ),
            ),
          );
        },
      );
}

/// Opens a binding flow from a list of saved payment methods.
Future<void> showPf2BindingDialog(
  BuildContext context, {
  required CheckoutController controller,
  SavedPaymentMethodType type = SavedPaymentMethodType.sbp,
  BankUrlOpener? openBankUrl,
  bool? preferQr,
  Pf2CheckoutStrings strings = _strings,
}) =>
    Navigator.of(context).push(_bindingDialogRoute(
      context,
      controller: controller,
      type: type,
      opener: openBankUrl,
      preferQr: preferQr,
      strings: strings,
    ));

ModalRoute<void> _bindingDialogRoute(
  BuildContext context, {
  required CheckoutController controller,
  SavedPaymentMethodType type = SavedPaymentMethodType.sbp,
  BankUrlOpener? opener,
  VoidCallback? manage,
  Pf2CheckoutStrings strings = _strings,
  bool? preferQr,
}) {
  final theme = paymentMethodsTheme(Theme.of(context));
  return _bindingFlowRoute(
    context,
    (sheet) {
      final dialog = _Pf2BindingDialog(
        controller: controller,
        opener: opener,
        manage: manage,
        strings: strings,
        sheet: sheet,
        type: type,
      );
      return sheet ? dialog : Theme(data: theme, child: dialog);
    },
    preferQr: preferQr,
  );
}

ModalRoute<void> _bindingFlowRoute(
  BuildContext context,
  Widget Function(bool sheet) buildFlow, {
  bool? preferQr,
  Color? sheetColor,
}) {
  final sheet = preferQr == null ? _hasMobileBankApps : !preferQr;
  Widget builder(BuildContext _) => buildFlow(sheet);
  return sheet
      ? ModalBottomSheetRoute<void>(
          builder: builder,
          backgroundColor: sheetColor,
          isScrollControlled: true,
          useSafeArea: true,
          barrierLabel:
              MaterialLocalizations.of(context).modalBarrierDismissLabel,
          capturedThemes: InheritedTheme.capture(
              from: context, to: Navigator.of(context).context))
      : DialogRoute<void>(context: context, builder: builder);
}

/// Lets the customer choose a method and then opens its binding flow.
/// The [api] must support each of the enabled [methods].
Future<void> showPf2AddPaymentMethodDialog(
  BuildContext context, {
  required PaymentMethodBindingApi api,
  required String orderRef,
  Set<SavedPaymentMethodType> methods = _bindingMethods,
  Map<SavedPaymentMethodType, String> unavailableMethods = const {},
  BankUrlOpener? openBankUrl,
  Pf2CheckoutStrings strings = _strings,
}) async {
  if (methods.isEmpty && unavailableMethods.isEmpty) return;
  await Navigator.of(context).push(_addPaymentMethodRoute(
    context,
    api,
    orderRef,
    methods,
    unavailableMethods,
    openBankUrl,
    strings,
  ));
}

/// A ready-to-use entry point for adding a saved payment method.
class Pf2AddPaymentMethodButton extends StatefulWidget {
  const Pf2AddPaymentMethodButton({
    super.key,
    required this.api,
    required this.orderRef,
    this.methods = _bindingMethods,
    this.unavailableMethods = const {},
    this.openBankUrl,
    this.onClosed,
    this.strings = _strings,
    this.enabled = true,
    this.preferQr,
  });

  final PaymentMethodBindingApi api;
  final String orderRef;
  final Set<SavedPaymentMethodType> methods;
  final Map<SavedPaymentMethodType, String> unavailableMethods;
  final BankUrlOpener? openBankUrl;
  final VoidCallback? onClosed;
  final Pf2CheckoutStrings strings;
  final bool enabled;
  final bool? preferQr;

  @override
  State<Pf2AddPaymentMethodButton> createState() =>
      _Pf2AddPaymentMethodButtonState();
}

class _Pf2AddPaymentMethodButtonState extends State<Pf2AddPaymentMethodButton> {
  ModalRoute<void>? _dialog;

  bool get _canOpen =>
      widget.enabled &&
      (widget.methods.isNotEmpty || widget.unavailableMethods.isNotEmpty) &&
      _dialog == null;

  Future<void> _open() async {
    if (!_canOpen) return;
    final dialog = _addPaymentMethodRoute(
      context,
      widget.api,
      widget.orderRef,
      widget.methods,
      widget.unavailableMethods,
      widget.openBankUrl,
      widget.strings,
      preferQr: widget.preferQr,
    );
    setState(() => _dialog = dialog);
    await Navigator.of(context).push(dialog);
    if (!mounted || _dialog != dialog) return;
    setState(() => _dialog = null);
    widget.onClosed?.call();
  }

  @override
  void didUpdateWidget(Pf2AddPaymentMethodButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.api != widget.api ||
        oldWidget.orderRef != widget.orderRef ||
        !setEquals(oldWidget.methods, widget.methods) ||
        !mapEquals(oldWidget.unavailableMethods, widget.unavailableMethods)) {
      _dismissDialog();
    }
  }

  @override
  void dispose() {
    _dismissDialog();
    super.dispose();
  }

  void _dismissDialog() {
    final dialog = _dialog;
    _dialog = null;
    if (dialog == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (dialog.isActive) dialog.navigator?.removeRoute(dialog);
    });
  }

  @override
  Widget build(BuildContext context) => FilledButton.icon(
        onPressed: _canOpen ? _open : null,
        icon: const Icon(Icons.add),
        label: Text(widget.strings.addPaymentMethod),
      );
}

ModalRoute<void> _addPaymentMethodRoute(
  BuildContext context,
  PaymentMethodBindingApi api,
  String orderRef,
  Set<SavedPaymentMethodType> methods,
  Map<SavedPaymentMethodType, String> unavailableMethods,
  BankUrlOpener? opener,
  Pf2CheckoutStrings strings, {
  bool? preferQr,
}) {
  final enabledMethods = Set<SavedPaymentMethodType>.unmodifiable(methods);
  final disabledMethods = Map<SavedPaymentMethodType, String>.unmodifiable(
    unavailableMethods,
  );
  final theme = paymentMethodsTheme(Theme.of(context));
  return _bindingFlowRoute(
    context,
    (sheet) => Theme(
      data: theme,
      child: _Pf2PaymentMethodFlow(
        api: api,
        orderRef: orderRef,
        methods: enabledMethods,
        unavailableMethods: disabledMethods,
        opener: opener,
        strings: strings,
        sheet: sheet,
      ),
    ),
    preferQr: preferQr,
    sheetColor: theme.colorScheme.surface,
  );
}

class _Pf2PaymentMethodFlow extends StatefulWidget {
  const _Pf2PaymentMethodFlow({
    required this.api,
    required this.orderRef,
    required this.methods,
    required this.unavailableMethods,
    required this.opener,
    required this.strings,
    required this.sheet,
  });

  final PaymentMethodBindingApi api;
  final String orderRef;
  final Set<SavedPaymentMethodType> methods;
  final Map<SavedPaymentMethodType, String> unavailableMethods;
  final BankUrlOpener? opener;
  final Pf2CheckoutStrings strings;
  final bool sheet;

  @override
  State<_Pf2PaymentMethodFlow> createState() => _Pf2PaymentMethodFlowState();
}

class _Pf2PaymentMethodFlowState extends State<_Pf2PaymentMethodFlow> {
  CheckoutController? _controller;
  late SavedPaymentMethodType _type;

  void _select(SavedPaymentMethodType type) {
    if (!widget.methods.contains(type) ||
        widget.unavailableMethods.containsKey(type) ||
        _controller != null ||
        ModalRoute.of(context)?.isCurrent != true) {
      return;
    }
    final controller = CheckoutController(
      api: widget.api.bindingAttemptApi(type),
      orderRef: widget.orderRef,
      bindingOnly: true,
    );
    setState(() {
      _controller = controller;
      _type = type;
    });
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_controller case final controller?) {
      return _Pf2BindingDialog(
        controller: controller,
        opener: widget.opener,
        manage: null,
        strings: widget.strings,
        sheet: widget.sheet,
        type: _type,
      );
    }

    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final strings = widget.strings;
    final title = Row(children: [
      Expanded(
          child: Text(strings.addPaymentMethodTitle,
              style: theme.textTheme.titleLarge
                  ?.copyWith(fontWeight: FontWeight.w700))),
      IconButton(
        onPressed: () => Navigator.pop(context),
        tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
        icon: const Icon(Icons.close),
      ),
    ]);

    Widget option(SavedPaymentMethodType type) {
      final sbp = type == SavedPaymentMethodType.sbp;
      final unavailable = widget.unavailableMethods[type];
      final enabled = unavailable == null;
      return Material(
        color: enabled ? colors.surface : colors.surfaceContainerHigh,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: colors.outlineVariant),
        ),
        clipBehavior: Clip.antiAlias,
        child: ListTile(
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          enabled: enabled,
          leading: PaymentMethodMark(
            icon: sbp ? Icons.account_balance_outlined : Icons.credit_card,
            accent: sbp,
          ),
          title: Text(
            sbp ? strings.sbpOption : strings.cardOption,
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w600,
              color: enabled ? colors.onSurface : colors.onSurfaceVariant,
            ),
          ),
          subtitle: Text(
            unavailable ??
                (sbp ? strings.sbpOptionHint : strings.cardOptionHint),
            style: theme.textTheme.bodySmall
                ?.copyWith(color: colors.onSurfaceVariant),
          ),
          trailing: enabled ? const Icon(Icons.chevron_right) : null,
          onTap: enabled ? () => _select(type) : null,
        ),
      );
    }

    final visibleMethods = [
      for (final type in SavedPaymentMethodType.values)
        if (widget.methods.contains(type) ||
            widget.unavailableMethods.containsKey(type))
          type,
    ];
    final options = [
      for (final (index, type) in visibleMethods.indexed) ...[
        if (index > 0) const SizedBox(height: 8),
        option(type),
      ],
    ];
    if (widget.sheet) {
      return SafeArea(
        top: false,
        child: ConstrainedBox(
          constraints: BoxConstraints(
              maxHeight: MediaQuery.sizeOf(context).height * .85),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
            shrinkWrap: true,
            children: [title, const SizedBox(height: 12), ...options],
          ),
        ),
      );
    }
    return AlertDialog(
      scrollable: true,
      title: title,
      content: SizedBox(width: 400, child: Column(children: options)),
    );
  }
}

/// Opens the same dialog when the customer returns to an unfinished binding.
class Pf2AddBindingButton extends StatefulWidget {
  const Pf2AddBindingButton({
    super.key,
    required this.controller,
    this.openBankUrl,
    this.onManagePaymentMethods,
    this.strings = _strings,
  });

  final CheckoutController controller;
  final BankUrlOpener? openBankUrl;
  final VoidCallback? onManagePaymentMethods;
  final Pf2CheckoutStrings strings;

  @override
  State<Pf2AddBindingButton> createState() => _Pf2AddBindingButtonState();
}

class _Pf2AddBindingButtonState extends State<Pf2AddBindingButton> {
  ModalRoute<void>? _dialog;

  Future<void> _open() async {
    if (_dialog != null) return;
    final navigator = Navigator.of(context);
    final dialog = _bindingDialogRoute(context,
        controller: widget.controller,
        opener: widget.openBankUrl,
        manage: widget.onManagePaymentMethods,
        strings: widget.strings);
    setState(() => _dialog = dialog);
    try {
      await navigator.push(dialog);
    } finally {
      if (mounted && _dialog == dialog) setState(() => _dialog = null);
    }
  }

  @override
  void didUpdateWidget(Pf2AddBindingButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) _dismissDialog();
  }

  @override
  void dispose() {
    _dismissDialog();
    super.dispose();
  }

  void _dismissDialog() {
    final dialog = _dialog;
    _dialog = null;
    if (dialog == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (dialog.isActive) dialog.navigator?.removeRoute(dialog);
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.controller,
        builder: (_, __) {
          final controller = widget.controller;
          final order = controller.snapshot;
          if (order == null ||
              order.bindingStatus == BindingStatus.active ||
              order.chargeStatus != null && !controller.canRetryCharge ||
              controller.unconfirmedAction == CheckoutAction.charge) {
            return const SizedBox.shrink();
          }
          final canOpen = controller.fresh &&
              !controller.busy &&
              (controller.canCreateBinding ||
                  order.bindingStatus == BindingStatus.pending ||
                  controller.isBindingRecovery);
          return FilledButton(
            onPressed: canOpen && _dialog == null ? _open : null,
            style: FilledButton.styleFrom(minimumSize: const Size(0, 44)),
            child: Text(widget.strings.addBinding),
          );
        },
      );
}

class _Pf2BindingDialog extends StatefulWidget {
  const _Pf2BindingDialog({
    required this.controller,
    required this.opener,
    required this.manage,
    required this.strings,
    required this.sheet,
    required this.type,
  });

  final CheckoutController controller;
  final BankUrlOpener? opener;
  final VoidCallback? manage;
  final Pf2CheckoutStrings strings;
  final bool sheet;
  final SavedPaymentMethodType type;

  @override
  State<_Pf2BindingDialog> createState() => _Pf2BindingDialogState();
}

class _Pf2BindingDialogState extends State<_Pf2BindingDialog> {
  late final VoidCallback _stopWatchingBinding;
  bool _preparing = true;
  bool _openingBank = false;
  String _query = '';
  Uri? _unavailable;
  Timer? _countdown;
  DateTime? _expiresAt;

  @override
  void initState() {
    super.initState();
    _stopWatchingBinding = widget.controller.watchBindingDialog();
    widget.controller.addListener(_updateCountdown);
    _updateCountdown();
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_prepare()));
  }

  @override
  void dispose() {
    widget.controller.removeListener(_updateCountdown);
    _stopWatchingBinding();
    _countdown?.cancel();
    super.dispose();
  }

  void _updateCountdown() {
    final snapshot = widget.controller.snapshot;
    final expires = snapshot?.bindingStatus == BindingStatus.pending
        ? snapshot?.bindingExpiresAt
        : null;
    if (expires == _expiresAt) return;
    _expiresAt = expires;
    _countdown?.cancel();
    if (expires != null && expires.isAfter(DateTime.now())) {
      _countdown = Timer.periodic(const Duration(seconds: 1), (timer) {
        if (!expires.isAfter(DateTime.now())) timer.cancel();
        if (mounted) setState(() {});
      });
    }
  }

  Future<void> _prepare() async {
    if (!mounted) return;
    final controller = widget.controller;
    if (!controller.canCreateBinding) await controller.refresh();
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
    if (controller.canCreateBinding) await controller.createBinding();
    if (!mounted) return;
    setState(() => _preparing = false);
  }

  Future<void> _renew() async {
    setState(() {
      _unavailable = null;
      _query = '';
    });
    await widget.controller.createBinding();
  }

  Future<void> _openBank(Uri url, {required bool selected}) async {
    final controller = widget.controller;
    final binding = controller.qrUrl;
    final isCurrent = controller.bankUrl == url ||
        (selected && controller.bankOptions.any((bank) => bank.url == url));
    if (_openingBank ||
        binding == null ||
        !isCurrent ||
        !controller.fresh ||
        _linkTimedOut) {
      return;
    }
    setState(() {
      _openingBank = true;
      _unavailable = null;
    });
    var opened = false;
    try {
      opened = await (widget.opener?.call(url) ??
          _launchBankUrl(url,
              selected: selected,
              card: widget.type == SavedPaymentMethodType.card));
    } catch (_) {
      // A launcher exception is handled like a rejected link.
    } finally {
      if (mounted) {
        setState(() {
          _openingBank = false;
          if (!opened && widget.controller.qrUrl == binding) {
            _unavailable = binding;
          }
        });
      }
    }
  }

  List<Widget> _bankList(List<SbpBankOption> banks) {
    final matches =
        banks.where((bank) => _bankSearch(bank.name).contains(_query));
    return [
      const SizedBox(height: 16),
      TextField(
        decoration: InputDecoration(
          prefixIcon: const Icon(Icons.search),
          labelText: _copy('Найти банк', 'Search for a bank'),
          isDense: true,
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
        ),
        onChanged: (value) => setState(() => _query = _bankSearch(value)),
      ),
      const SizedBox(height: 12),
      if (matches.isEmpty)
        Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Text(_copy('Банк не найден', 'No banks found'))),
      for (final bank in matches)
        ListTile(
          contentPadding:
              const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
          horizontalTitleGap: 12,
          visualDensity: VisualDensity.compact,
          leading: PaymentMethodMark(
            icon: Icons.account_balance_outlined,
            bankMemberId: bank.memberId,
            logoUrl: bank.logoUrl,
            size: 36,
          ),
          title: Text(bank.name),
          subtitle: bank.popular
              ? Text(_copy('Популярный банк', 'Popular bank'))
              : null,
          onTap: _openingBank || !widget.controller.fresh
              ? null
              : () => _openBank(bank.url, selected: true),
        ),
    ];
  }

  String _bankSearch(String value) =>
      value.trim().toLowerCase().replaceAll('ё', 'е');

  String _copy(String ru, String en) => widget.strings.englishBinding ? en : ru;

  String _displayLabel(PaymentMethodDisplay display) {
    if (!widget.strings.englishBinding) return display.label;
    final label = display.isSbp ? 'SBP account' : 'Card';
    final bank = display.bankName;
    final digits = display.last4;
    return [
      if (bank == null) label else '$label $bank',
      if (digits != null)
        display.isSbp
            ? '•••• ${digits.substring(0, 2)}-${digits.substring(2)}'
            : '•••• $digits',
    ].join(', ');
  }

  bool get _linkTimedOut => _expiresAt?.isAfter(DateTime.now()) == false;

  String? _remaining() {
    final duration = _expiresAt?.difference(DateTime.now());
    if (duration == null) return null;
    if (duration <= Duration.zero) {
      return _copy('Срок действия ссылки истёк. Проверьте статус привязки.',
          'This link has expired. Check the status to continue.');
    }
    final seconds =
        (duration.inMicroseconds + Duration.microsecondsPerSecond - 1) ~/
            Duration.microsecondsPerSecond;
    final time =
        '${(seconds ~/ 60).toString().padLeft(2, '0')}:${(seconds % 60).toString().padLeft(2, '0')}';
    return _copy('QR действует ещё $time', 'QR code expires in $time');
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.controller,
        builder: (context, _) {
          final controller = widget.controller;
          final theme = Theme.of(context);
          final colors = theme.colorScheme;
          final status = controller.snapshot?.bindingStatus;
          final active = status == BindingStatus.active;
          final display = controller.snapshot?.paymentMethodDisplay;
          final card = widget.type == SavedPaymentMethodType.card;
          final reachedLimit = controller.bindingLimitReached && !active;
          final hasLink = controller.qrPayload != null;
          final desktopQr = !card && !widget.sheet;
          final direct =
              desktopQr && controller.snapshot?.hasNspkBindingUrl == true
                  ? null
                  : controller.bankUrl;
          final showBanks =
              !card && widget.sheet && controller.bankOptions.isNotEmpty;
          final renewing = controller.activeAction == CheckoutAction.binding;
          final canRenew = controller.canCreateBinding &&
              (status == BindingStatus.expired ||
                  status == BindingStatus.failed ||
                  controller.isBindingRecovery);
          final title = Text(active
              ? (card
                  ? _copy('Карта привязана', 'Card linked')
                  : _copy('Счёт привязан', 'Account linked'))
              : reachedLimit
                  ? _copy(
                      'Достигнут лимит счетов', 'Saved account limit reached')
                  : card
                      ? _copy('Добавить карту', 'Add a card')
                      : widget.strings.addBinding);
          final header = Row(children: [
            Expanded(child: title),
            const SizedBox(width: 12),
            IconButton(
              onPressed: () => Navigator.pop(context),
              tooltip: _copy('Закрыть', 'Close'),
              icon: const Icon(Icons.close),
            ),
          ]);
          final body = <Widget>[
            if (active) ...[
              Icon(Icons.check_circle_outline,
                  color: Theme.of(context).colorScheme.primary),
              if (display != null)
                Text(_displayLabel(display), textAlign: TextAlign.center),
              if (display?.maskHint case final hint?)
                Text(_copy(hint, 'Last digits of your phone number'),
                    textAlign: TextAlign.center),
              Text(
                  _copy('Этот способ доступен при оплате.',
                      'You can use this payment method at checkout.'),
                  textAlign: TextAlign.center),
            ] else if (reachedLimit)
              Text(_copy(
                  'Чтобы добавить новый счёт, отвяжите один из сохранённых.',
                  'Remove a saved account before adding a new one.'))
            else if (_preparing || renewing) ...[
              Align(child: _spinner()),
              Text(
                  card
                      ? _copy(
                          'Готовим форму привязки…', 'Preparing the card form…')
                      : _copy('Готовим ссылку для банка…',
                          'Preparing the bank link…'),
                  textAlign: TextAlign.center),
            ] else if (hasLink && _linkTimedOut)
              Text(_copy(
                  'Срок действия ссылки истёк. Проверьте статус привязки.',
                  'This link has expired. Check the status to continue.'))
            else if (hasLink) ...[
              if (card)
                Text(_copy('Откройте защищённую форму, чтобы привязать карту.',
                    'Open the secure form to link your card.'))
              else if (widget.sheet)
                Text(showBanks || direct != null
                    ? _copy(
                        'Выберите банк и подтвердите привязку в его приложении.',
                        'Choose your bank and confirm in its app.')
                    : _copy(
                        'Ссылка банка пока недоступна. Проверьте статус привязки.',
                        'The bank link is unavailable. Check the binding status.'))
              else
                Text(controller.snapshot?.hasNspkBindingUrl == true
                    ? _copy(
                        'Отсканируйте QR-код в приложении своего банка и подтвердите привязку.',
                        'Scan the QR code in your bank app and confirm.')
                    : _copy(
                        'Отсканируйте QR-код и подтвердите привязку в банке.',
                        'Scan the QR code to confirm with your bank.')),
              if (showBanks) ..._bankList(controller.bankOptions),
              if (card &&
                  _unavailable != null &&
                  _unavailable == controller.qrUrl)
                Text(_copy('Не удалось открыть форму. Попробуйте ещё раз.',
                    'Could not open the form. Try again.'))
              else if (_unavailable == controller.qrUrl && _unavailable != null)
                Text(desktopQr
                    ? _copy(
                        'Не удалось открыть страницу банка. Отсканируйте QR-код.',
                        'Could not open the bank page. Scan the QR code to continue.')
                    : showBanks
                        ? _copy(
                            'Не удалось открыть приложение. Выберите другой банк или попробуйте ещё раз.',
                            'Could not open the app. Choose another bank or try again.')
                        : _copy('Не удалось открыть банк. Попробуйте ещё раз.',
                            'Could not open the bank. Try again.')),
              if (desktopQr) ...[
                const SizedBox(height: 16),
                Center(child: Pf2BindingQr(controller: controller)),
                if (_remaining() case final remaining?) ...[
                  const SizedBox(height: 12),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(Icons.schedule,
                          size: 16, color: colors.onSurfaceVariant),
                      const SizedBox(width: 6),
                      Flexible(
                          child: Text(remaining,
                              textAlign: TextAlign.center,
                              style: theme.textTheme.bodySmall
                                  ?.copyWith(color: colors.onSurfaceVariant))),
                    ],
                  ),
                ],
              ],
              if (!showBanks && direct != null) ...[
                const SizedBox(height: 16),
                FilledButton(
                    onPressed: _openingBank || !controller.fresh
                        ? null
                        : () => _openBank(direct, selected: false),
                    child: Text(card
                        ? _copy('Открыть форму', 'Open secure form')
                        : widget.sheet
                            ? _copy('Выбрать банк', 'Choose a bank')
                            : _copy(
                                'Открыть страницу банка', 'Open bank page'))),
              ],
              const SizedBox(height: 12),
              if (controller.pollExhausted)
                Text(_copy(
                    'Банк пока не подтвердил привязку. Нажмите «Проверить статус».',
                    'Your bank has not confirmed yet. Select Check status to try again.'))
              else
                Text(
                    _copy('Ждём подтверждения банка',
                        'Waiting for bank confirmation'),
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: colors.onSurfaceVariant)),
            ] else
              Text(switch (status) {
                BindingStatus.expired => desktopQr
                    ? _copy('Срок действия QR-кода истёк.',
                        'This QR code has expired.')
                    : _copy('Срок действия ссылки истёк.',
                        'This link has expired.'),
                BindingStatus.failed =>
                  controller.snapshot?.bindingFailReason ??
                      _copy('Банк не подтвердил привязку.',
                          'Your bank did not confirm the request.'),
                BindingStatus.revoked =>
                  _copy('Привязка отменена.', 'Linking was cancelled.'),
                BindingStatus.pending => _copy('Банк пока готовит ссылку.',
                    'Your bank is preparing a link.'),
                BindingStatus.indeterminate =>
                  controller.snapshot?.bindingFailReason ??
                      _copy('Проверяем, удалось ли привязать счёт.',
                          'Checking whether your account was linked.'),
                _ => _copy('Проверяем, удалось ли привязать счёт.',
                    'Checking whether your account was linked.'),
              }),
            if (controller.message case final message?) Text(message),
          ];
          final actions = [
            if (canRenew)
              FilledButton(
                  onPressed: _renew,
                  child: Text(status == BindingStatus.expired
                      ? _copy('Получить новую ссылку', 'Get a new link')
                      : widget.strings.payAgain)),
            if (!active &&
                !reachedLimit &&
                !_preparing &&
                !canRenew &&
                (status == BindingStatus.pending ||
                    controller.isBindingRecovery ||
                    !controller.fresh))
              Pf2RefreshButton(controller: controller, strings: widget.strings),
            if (reachedLimit && widget.manage != null)
              FilledButton(
                  onPressed: () {
                    Navigator.pop(context);
                    widget.manage!();
                  },
                  child: Text(widget.strings.manageMethods)),
            TextButton(
                onPressed: () => Navigator.pop(context),
                child: Text(active
                    ? _copy('Готово', 'Done')
                    : reachedLimit
                        ? _copy('Понятно', 'OK')
                        : _copy('Закрыть', 'Close'))),
          ];
          if (!widget.sheet) {
            return Padding(
              padding: const EdgeInsets.symmetric(horizontal: 24),
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 420),
                  child: AlertDialog(
                    insetPadding: const EdgeInsets.symmetric(vertical: 24),
                    scrollable: true,
                    titlePadding: const EdgeInsets.fromLTRB(24, 16, 16, 0),
                    contentPadding: const EdgeInsets.fromLTRB(24, 16, 24, 16),
                    title: header,
                    content: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: body,
                    ),
                    actionsOverflowButtonSpacing: 8,
                    actions: actions,
                  ),
                ),
              ),
            );
          }
          return Padding(
            padding: EdgeInsets.only(
                bottom: MediaQuery.viewInsetsOf(context).bottom),
            child: SafeArea(
              top: false,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                    maxHeight: MediaQuery.sizeOf(context).height * .78),
                child: Padding(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      DefaultTextStyle(
                          style: Theme.of(context).textTheme.titleLarge!,
                          child: header),
                      const SizedBox(height: 8),
                      Flexible(
                        child: ListView(
                          shrinkWrap: true,
                          padding: EdgeInsets.zero,
                          children: body,
                        ),
                      ),
                      Divider(height: 1, color: colors.outlineVariant),
                      const SizedBox(height: 12),
                      OverflowBar(
                          alignment: MainAxisAlignment.end, children: actions),
                    ],
                  ),
                ),
              ),
            ),
          );
        },
      );
}

/// Asks for confirmation, showing the amount from the current order.
class Pf2ChargeButton extends StatefulWidget {
  const Pf2ChargeButton({
    super.key,
    required this.controller,
    this.confirmInDialog = true,
    this.strings = _strings,
  });
  final CheckoutController controller;
  final bool confirmInDialog;
  final Pf2CheckoutStrings strings;

  @override
  State<Pf2ChargeButton> createState() => _Pf2ChargeButtonState();
}

class _Pf2ChargeButtonState extends State<Pf2ChargeButton> {
  bool _confirming = false;

  Future<void> _confirm() async {
    final controller = widget.controller;
    if (_confirming || !controller.canCharge) return;
    final order = controller.snapshot!;
    final recovery = controller.isChargeRecovery;
    final retry = controller.canRetryCharge;
    setState(() => _confirming = true);
    try {
      if (!widget.confirmInDialog && !recovery && !retry) {
        await controller.charge(confirmedAmountMinor: order.amountMinor);
        return;
      }
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title:
              Text(recovery ? 'Восстановить оплату?' : 'Подтвердить оплату?'),
          content: Text(recovery
              ? 'Проверим прежнюю оплату на ${order.formattedAmount}. Повторного списания не будет.'
              : 'Списать ${order.formattedAmount} с привязанного счёта?'),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(context, false),
                child: const Text('Отмена')),
            FilledButton(
                onPressed: () => Navigator.pop(context, true),
                child: Text(recovery ? 'Восстановить' : 'Подтвердить')),
          ],
        ),
      );
      if (confirmed == true &&
          mounted &&
          widget.controller == controller &&
          controller.isChargeRecovery == recovery &&
          controller.snapshot?.chargeAttempt == order.chargeAttempt &&
          controller.snapshot?.selectedBindingId == order.selectedBindingId &&
          controller.snapshot?.chargeStatus == order.chargeStatus) {
        await controller.charge(confirmedAmountMinor: order.amountMinor);
      }
    } finally {
      if (mounted) setState(() => _confirming = false);
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.controller,
        builder: (_, __) {
          final amount = widget.controller.snapshot?.formattedAmount;
          final retry = widget.controller.canRetryCharge &&
              !widget.controller.isChargeRecovery;
          final label = widget.controller.isChargeRecovery
              ? 'Восстановить оплату'
              : widget.confirmInDialog
                  ? 'Списать'
                  : widget.strings.pay;
          return FilledButton(
              onPressed:
                  !_confirming && widget.controller.canCharge ? _confirm : null,
              child: widget.controller.activeAction == CheckoutAction.charge
                  ? _spinner()
                  : Text(retry
                      ? amount == null
                          ? widget.strings.payAgain
                          : '${widget.strings.payAgain} · $amount'
                      : amount == null
                          ? 'Оплатить заказ'
                          : '$label $amount'));
        },
      );
}

class Pf2RevokeBindingButton extends StatelessWidget {
  const Pf2RevokeBindingButton({
    super.key,
    required this.controller,
    this.confirmInDialog = true,
  });
  final CheckoutController controller;
  final bool confirmInDialog;

  Future<void> _revoke(BuildContext context) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final card = controller.snapshot?.paymentMethodDisplay?.isSbp == false;
    final paymentPending =
        controller.snapshot?.chargeStatus == ChargeStatus.pending;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(card ? 'Отвязать карту?' : 'Отвязать счёт?'),
        content: Text(paymentPending
            ? 'Текущий платёж продолжит обрабатываться. Для следующих оплат понадобится другой способ.'
            : 'Для следующих оплат здесь понадобится другой способ.'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Оставить'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Отвязать'),
          ),
        ],
      ),
    );
    if (confirmed == true && context.mounted) {
      await controller.revokeBinding();
      if (messenger?.mounted == true &&
          controller.snapshot?.bindingStatus == BindingStatus.revoked) {
        messenger!.showSnackBar(
            SnackBar(content: Text(card ? 'Карта отвязана' : 'Счёт отвязан')));
      }
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: controller,
        builder: (_, __) => TextButton(
            onPressed: controller.canRevokeBinding
                ? (confirmInDialog
                    ? () => _revoke(context)
                    : controller.revokeBinding)
                : null,
            child: Text(!confirmInDialog
                ? 'Отозвать привязку'
                : controller.snapshot?.paymentMethodDisplay?.isSbp == false
                    ? 'Отвязать карту'
                    : 'Отвязать счёт')),
      );
}

class Pf2RefreshButton extends StatelessWidget {
  const Pf2RefreshButton(
      {super.key, required this.controller, this.strings = _strings});
  final CheckoutController controller;
  final Pf2CheckoutStrings strings;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: controller,
        builder: (_, __) => OutlinedButton(
            onPressed: controller.busy ? null : controller.refresh,
            child: Text(strings.refresh)),
      );
}

class Pf2CheckoutStatus extends StatelessWidget {
  const Pf2CheckoutStatus({
    super.key,
    required this.controller,
    this.showBindingDetails = true,
    this.strings = _strings,
  });
  final CheckoutController controller;
  final bool showBindingDetails;
  final Pf2CheckoutStrings strings;
  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          final order = controller.snapshot;
          final message = controller.message;
          if (order == null) {
            return message == null && controller.busy
                ? _spinner()
                : Text(message ?? 'Заказ пока недоступен. Проверьте статус.');
          }
          final binding = switch (order.bindingStatus) {
            null => 'Счёт не привязан',
            BindingStatus.pending => 'Ожидает подтверждения в банке',
            BindingStatus.active => 'Активна',
            BindingStatus.revoked => 'Отозвана',
            BindingStatus.expired => 'Срок истёк',
            BindingStatus.failed => 'Банк отклонил привязку',
            BindingStatus.indeterminate => 'Результат уточняется',
            BindingStatus.unknown => 'Статус неизвестен',
          };
          final charge = switch (order.chargeStatus) {
            null => controller.unconfirmedAction == CheckoutAction.charge
                ? 'Результат уточняется'
                : 'Ещё не начата',
            ChargeStatus.pending => 'В обработке',
            ChargeStatus.succeeded => 'Оплачено',
            ChargeStatus.failed => 'Отклонена',
            ChargeStatus.conflict => 'Требуется сверка у продавца',
            ChargeStatus.indeterminate ||
            ChargeStatus.unknown =>
              'Результат уточняется',
          };
          return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(order.formattedAmount,
                    style: Theme.of(context).textTheme.headlineSmall),
                if (order.chargeStatus == ChargeStatus.succeeded)
                  Row(mainAxisSize: MainAxisSize.min, children: [
                    Icon(Icons.check_circle_outline,
                        color: Theme.of(context).colorScheme.primary),
                    const SizedBox(width: 8),
                    Text(strings.paid),
                  ])
                else ...[
                  if (showBindingDetails) Text('Привязка СБП · $binding'),
                  if (showBindingDetails ||
                      order.chargeStatus != null ||
                      controller.unconfirmedAction == CheckoutAction.charge)
                    Text('Оплата · $charge'),
                  if (order.chargeStatus == ChargeStatus.failed &&
                      order.chargeFailureReason != null)
                    Text(order.chargeFailureReason!),
                  if (order.chargeStatus == ChargeStatus.conflict)
                    Text(
                        'Обратитесь в поддержку продавца и назовите номер заказа ${order.orderRef}.'),
                  if (showBindingDetails &&
                      order.bindingStatus == BindingStatus.pending &&
                      controller.qrUrl == null)
                    const Text(
                        'Ссылка банка пока недоступна. Проверьте статус привязки.'),
                  if (controller.polling) _spinner(),
                  if (controller.pollExhausted)
                    Text(
                        'Результат пока неизвестен. Нажмите «${strings.refresh}».'),
                ],
                if (message != null) Text(message),
              ]);
        },
      );
}

/// Displays the customer's saved account or its add action.
class Pf2SbpPaymentMethod extends StatelessWidget {
  const Pf2SbpPaymentMethod({
    super.key,
    required this.controller,
    this.openBankUrl,
    this.onManagePaymentMethods,
    this.strings = _strings,
  });

  final CheckoutController controller;
  final BankUrlOpener? openBankUrl;
  final VoidCallback? onManagePaymentMethods;
  final Pf2CheckoutStrings strings;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: controller,
        builder: (context, _) => Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // The button owns its dialog and stays mounted while the account
            // becomes active, so the customer sees the success state.
            if (controller.snapshot?.bindingStatus == null &&
                controller.canCreateBinding)
              Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Text(strings.bindingHint)),
            Pf2AddBindingButton(
                controller: controller,
                openBankUrl: openBankUrl,
                onManagePaymentMethods: onManagePaymentMethods,
                strings: strings),
            if (controller.snapshot case final order?)
              if (order.savedPaymentMethods.length > 1)
                for (final method in order.savedPaymentMethods)
                  ListTile(
                    title: Text(method.display.label),
                    subtitle: method.display.maskHint != null
                        ? Text(method.display.maskHint!)
                        : null,
                    leading: Icon(method.bindingId == order.selectedBindingId
                        ? Icons.radio_button_checked
                        : Icons.radio_button_unchecked),
                    selected: method.bindingId == order.selectedBindingId,
                    trailing: method.bindingId == order.selectedBindingId &&
                            order.allowedActions.contains(CheckoutAction.revoke)
                        ? Pf2RevokeBindingButton(controller: controller)
                        : null,
                    onTap: controller.canSelectPaymentMethod &&
                            method.bindingId != order.selectedBindingId
                        ? () => controller.selectPaymentMethod(method.bindingId)
                        : null,
                  ),
            if (controller.snapshot?.bindingStatus == BindingStatus.active &&
                controller.snapshot!.savedPaymentMethods.length <= 1)
              Material(
                color: Theme.of(context).colorScheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(12),
                child: Pf2SavedPaymentMethodTile(
                  display: controller.snapshot?.paymentMethodDisplay ??
                      PaymentMethodDisplay.sbp(),
                  trailing: controller.snapshot!.allowedActions
                          .contains(CheckoutAction.revoke)
                      ? Pf2RevokeBindingButton(
                          controller: controller, confirmInDialog: true)
                      : null,
                ),
              ),
          ],
        ),
      );
}

/// A self-contained, embeddable checkout. Changing the API or order reference
/// disposes the previous controller and reads the selected order.
class Pf2CheckoutView extends StatefulWidget {
  const Pf2CheckoutView({
    super.key,
    CheckoutApi? api,
    String? orderRef,
    this.controller,
    this.openBankUrl,
    Duration? pollInterval,
    int? maxPollAttempts,
    this.onSnapshotChanged,
    this.onPaid,
    this.onManagePaymentMethods,
    this.strings = _strings,
  })  : _api = api,
        _orderRef = orderRef,
        _pollInterval = pollInterval,
        _maxPollAttempts = maxPollAttempts,
        assert(controller != null || api != null && orderRef != null);

  final CheckoutApi? _api;
  final String? _orderRef;
  CheckoutApi get api => controller?.api ?? _api!;
  String get orderRef => controller?.orderRef ?? _orderRef!;
  final CheckoutController? controller;
  final BankUrlOpener? openBankUrl;
  final Duration? _pollInterval;
  final int? _maxPollAttempts;
  Duration get pollInterval => _pollInterval ?? const Duration(seconds: 3);
  int get maxPollAttempts => _maxPollAttempts ?? 10;
  final ValueChanged<CheckoutSnapshot>? onSnapshotChanged;
  final ValueChanged<CheckoutSnapshot>? onPaid;
  final VoidCallback? onManagePaymentMethods;
  final Pf2CheckoutStrings strings;

  @override
  State<Pf2CheckoutView> createState() => _Pf2CheckoutViewState();
}

class _Pf2CheckoutViewState extends State<Pf2CheckoutView> {
  late CheckoutController _controller;
  late bool _ownsController;
  CheckoutSnapshot? _lastSnapshot;
  bool _paidDelivered = false;

  void _start() {
    _lastSnapshot = null;
    _paidDelivered = false;
    _ownsController = widget.controller == null;
    _controller = widget.controller ??
        CheckoutController(
            api: widget.api,
            orderRef: widget.orderRef,
            pollInterval: widget._pollInterval,
            maxPollAttempts: widget._maxPollAttempts);
    _controller.addListener(_snapshotChanged);
    final observed = _controller;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || observed != _controller) return;
      _snapshotChanged();
      if (!observed.fresh && !observed.busy) unawaited(observed.refresh());
    });
  }

  void _snapshotChanged() {
    final next = _controller.snapshot;
    if (next == null || identical(_lastSnapshot, next)) return;
    _lastSnapshot = next;
    final observed = _controller;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          _controller != observed ||
          !identical(_lastSnapshot, next)) {
        return;
      }
      widget.onSnapshotChanged?.call(next);
      if (!_paidDelivered && next.chargeStatus == ChargeStatus.succeeded) {
        _paidDelivered = true;
        widget.onPaid?.call(next);
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _stop() {
    _controller.removeListener(_snapshotChanged);
    if (_ownsController) _controller.dispose();
  }

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void didUpdateWidget(Pf2CheckoutView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller ||
        _ownsController &&
            (oldWidget.orderRef != widget.orderRef ||
                oldWidget.api != widget.api ||
                oldWidget._pollInterval != widget._pollInterval ||
                oldWidget._maxPollAttempts != widget._maxPollAttempts)) {
      _stop();
      _start();
    }
  }

  @override
  void dispose() {
    _stop();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: _controller,
        builder: (context, _) {
          final order = _controller.snapshot;
          final paid = order?.chargeStatus == ChargeStatus.succeeded;
          final showMethod = !paid &&
              (order?.bindingStatus == BindingStatus.active ||
                  order != null &&
                      (order.chargeStatus == null ||
                          _controller.canRetryCharge) &&
                      _controller.unconfirmedAction != CheckoutAction.charge);
          return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Pf2CheckoutStatus(
                    controller: _controller,
                    showBindingDetails: false,
                    strings: widget.strings),
                if (showMethod) ...[
                  const SizedBox(height: 12),
                  Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(widget.strings.paymentMethod)),
                ],
                if (!paid)
                  Pf2SbpPaymentMethod(
                      controller: _controller,
                      openBankUrl: widget.openBankUrl,
                      strings: widget.strings,
                      onManagePaymentMethods: widget.onManagePaymentMethods),
                if (order?.bindingStatus == BindingStatus.active &&
                    (order?.chargeStatus == null ||
                        _controller.canRetryCharge ||
                        _controller.activeAction == CheckoutAction.charge ||
                        _controller.isChargeRecovery &&
                            order!.allowedActions
                                .contains(CheckoutAction.charge)))
                  Padding(
                    padding: const EdgeInsets.only(top: 16),
                    child: SizedBox(
                        width: double.infinity,
                        height: 44,
                        child: Pf2ChargeButton(
                            controller: _controller,
                            confirmInDialog: false,
                            strings: widget.strings)),
                  ),
                if (_controller.message != null ||
                    (!_controller.fresh && !_controller.busy) ||
                    _controller.pollExhausted ||
                    order?.chargeStatus == ChargeStatus.pending ||
                    order?.chargeStatus == ChargeStatus.indeterminate ||
                    order?.chargeStatus == ChargeStatus.unknown ||
                    order?.chargeStatus == ChargeStatus.conflict ||
                    _controller.unconfirmedAction == CheckoutAction.charge)
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Pf2RefreshButton(
                        controller: _controller, strings: widget.strings),
                  ),
              ]);
        },
      );
}
