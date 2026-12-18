import 'dart:async';

import 'package:flutter/widgets.dart';

import 'checkout_api.dart';

/// Coordinates one order. Call [refresh] once after creating the controller.
class CheckoutController extends ChangeNotifier with WidgetsBindingObserver {
  CheckoutController({
    required this.api,
    required this.orderRef,
    Duration? pollInterval,
    int? maxPollAttempts,
    this.bindingOnly = false,
  })  : _pollInterval = pollInterval,
        _maxPollAttempts = maxPollAttempts {
    if (this.pollInterval <= Duration.zero ||
        this.maxPollAttempts < 0 ||
        orderRef.trim().isEmpty) {
      throw ArgumentError('Проверьте заказ и параметры ожидания.');
    }
    final binding = WidgetsFlutterBinding.ensureInitialized();
    _foreground = binding.lifecycleState == null ||
        binding.lifecycleState == AppLifecycleState.resumed;
    binding.addObserver(this);
  }

  final CheckoutApi api;
  final String orderRef;
  final Duration? _pollInterval;
  final int? _maxPollAttempts;
  final _bindingDialogs = <Object>{};
  bool _bindingDialogClosed = false;

  bool get _monitoringBinding => bindingOnly || _bindingDialogs.isNotEmpty;
  Duration get pollInterval =>
      _pollInterval ??
      (_monitoringBinding && _polls < 60
          ? const Duration(milliseconds: 1500)
          : const Duration(seconds: 3));
  int get maxPollAttempts =>
      _maxPollAttempts ?? (_monitoringBinding ? 240 : 10);

  /// Permits a zero-amount snapshot for binding outside an order.
  final bool bindingOnly;

  CheckoutSnapshot? _snapshot;
  String? _message;
  CheckoutAction? _unconfirmed;
  bool _recoveryUsed = false;
  bool _bindingLimitReached = false;
  bool _fresh = false;
  bool _busy = false;
  bool _foreground = true;
  bool _readOnResume = false;
  bool _disposed = false;
  int _polls = 0;
  Timer? _timer;
  ChargeStatus? _finalCharge;
  int? _chargeAttempt;
  String? _chargeFailureReason;
  int? _retryingAttempt;
  CheckoutAction? _activeAction;
  bool _polling = false;

  CheckoutSnapshot? get snapshot => _snapshot;
  String? get message => _message;
  bool get busy => _busy;
  bool get fresh => _fresh;
  CheckoutAction? get activeAction => _activeAction;
  bool get polling => _polling;
  bool get pollExhausted => _waiting && !_busy && _polls >= maxPollAttempts;
  bool get canRetryCharge =>
      _snapshot?.chargeStatus == ChargeStatus.failed &&
      _snapshot?.chargeAttempt != null &&
      api is RetryChargeApi;
  bool get canSelectPaymentMethod =>
      api is SelectPaymentMethodApi &&
      _allowed(CheckoutAction.charge) &&
      !isChargeRecovery &&
      (_snapshot?.chargeStatus == null || canRetryCharge);
  bool get bindingLimitReached => _bindingLimitReached;
  CheckoutAction? get unconfirmedAction => _unconfirmed;
  bool get isBindingRecovery =>
      _unconfirmed == CheckoutAction.binding ||
      _snapshot?.bindingStatus == BindingStatus.indeterminate;
  bool get isChargeRecovery =>
      _unconfirmed == CheckoutAction.charge ||
      _snapshot?.chargeStatus == ChargeStatus.indeterminate;

  bool _allowed(CheckoutAction action) =>
      !_disposed &&
      (!bindingOnly || action == CheckoutAction.binding) &&
      !_busy &&
      _foreground &&
      _fresh &&
      _snapshot?.bindingStatus != BindingStatus.unknown &&
      _snapshot?.chargeStatus != ChargeStatus.unknown &&
      _snapshot?.chargeStatus != ChargeStatus.conflict &&
      (_unconfirmed == null || _unconfirmed == action && !_recoveryUsed) &&
      (_snapshot?.allowedActions.contains(action) ?? false);

  bool get canCreateBinding =>
      _allowed(CheckoutAction.binding) &&
      (switch (_snapshot!.bindingStatus) {
        null ||
        BindingStatus.expired ||
        BindingStatus.failed ||
        BindingStatus.revoked =>
          true,
        BindingStatus.indeterminate => !_recoveryUsed,
        _ => false,
      }) &&
      (_snapshot!.chargeStatus == null || canRetryCharge);

  bool get canCharge =>
      _allowed(CheckoutAction.charge) &&
      _snapshot!.bindingStatus == BindingStatus.active &&
      (_snapshot!.savedPaymentMethods.length <= 1 ||
          _snapshot!.savedPaymentMethods.any(
              (method) => method.bindingId == _snapshot!.selectedBindingId)) &&
      (_snapshot!.chargeStatus == null ||
          canRetryCharge ||
          _snapshot!.chargeStatus == ChargeStatus.indeterminate &&
              !_recoveryUsed);

  bool get canRevokeBinding =>
      _allowed(CheckoutAction.revoke) &&
      _snapshot!.chargeStatus != ChargeStatus.indeterminate &&
      (_snapshot!.bindingStatus == BindingStatus.pending ||
          _snapshot!.bindingStatus == BindingStatus.active);

  Uri? get qrUrl => _snapshot?.bindingStatus == BindingStatus.pending
      ? _snapshot?.bindingUrl
      : null;
  String? get qrPayload => _snapshot?.bindingStatus == BindingStatus.pending
      ? _snapshot?.bindingPayload
      : null;

  /// The current binding's HTTP(S) link, including NSPK subscription links.
  Uri? get bankUrl {
    final url = qrUrl;
    return url != null &&
            (url.scheme == 'https' || url.scheme == 'http')
        ? url
        : null;
  }

  List<SbpBankOption> get bankOptions =>
      _snapshot?.bindingBankOptions ?? const [];

  bool get canOpenBank => bankUrl != null || bankOptions.isNotEmpty;

  bool get _waiting =>
      _unconfirmed != null ||
      _snapshot?.bindingStatus == BindingStatus.pending ||
      _snapshot?.bindingStatus == BindingStatus.indeterminate ||
      _snapshot?.chargeStatus == ChargeStatus.pending ||
      _snapshot?.chargeStatus == ChargeStatus.indeterminate;

  /// Starts a new bounded read window. This method never submits a command.
  Future<void> refresh() => _read(resetPolls: true);

  /// Uses the binding polling defaults while a binding dialog is open.
  /// Call the returned callback when the dialog closes.
  VoidCallback watchBindingDialog() {
    final dialog = Object();
    _bindingDialogs.add(dialog);
    _bindingDialogClosed = false;
    return () {
      if (_bindingDialogs.remove(dialog) && _bindingDialogs.isEmpty) {
        _bindingDialogClosed = true;
        _timer?.cancel();
        _schedulePoll();
      }
    };
  }

  Future<void> _read({required bool resetPolls}) async {
    if (_disposed || _busy || !_foreground) return;
    if (resetPolls) _polls = 0;
    _polling = !resetPolls;
    _begin();
    try {
      await _readCurrent();
    } finally {
      _end();
    }
  }

  Future<void> _readCurrent() async {
    try {
      final current = await api.getCheckout(orderRef);
      if (_disposed) return;
      _accept(current);
    } catch (error) {
      _fresh = false;
      if (error is MerchantCheckoutException &&
          {401, 403, 404}.contains(error.statusCode)) {
        _snapshot = null;
      }
      _message = error is MerchantCheckoutException
          ? error.userMessage
          : 'Не удалось проверить состояние заказа.';
    }
  }

  Future<void> createBinding() =>
      _command(CheckoutAction.binding, canCreateBinding, api.createBinding);

  /// Call only after the customer confirms the displayed amount.
  Future<void> charge({int? confirmedAmountMinor}) {
    final attempt = _snapshot?.chargeAttempt;
    final retry = canRetryCharge;
    final bindingId = _snapshot?.selectedBindingId;
    final client = api;
    Future<CheckoutSnapshot> submit(String ref) {
      if (bindingId != null && client is ChargeSelectedPaymentMethodApi) {
        return (client as ChargeSelectedPaymentMethodApi)
            .chargeSelectedPaymentMethod(ref, bindingId,
                failedAttempt: retry ? attempt : null);
      }
      return retry
          ? (client as RetryChargeApi).retryCharge(ref, attempt!)
          : client.charge(ref);
    }
    return _command(
      CheckoutAction.charge,
      canCharge &&
          (retry || confirmedAmountMinor != null
              ? confirmedAmountMinor == _snapshot?.amountMinor
              : true),
      submit,
      retryingAttempt: retry ? attempt : null,
    );
  }

  Future<void> selectPaymentMethod(String bindingId) async {
    if (!canSelectPaymentMethod ||
        !_snapshot!.savedPaymentMethods
            .any((method) => method.bindingId == bindingId)) {
      return;
    }
    _begin();
    try {
      final next = await (api as SelectPaymentMethodApi)
          .selectPaymentMethod(orderRef, bindingId);
      if (!_disposed) _accept(next);
    } catch (_) {
      if (!_disposed && _foreground) await _readCurrent();
    } finally {
      _end();
    }
  }

  Future<void> revokeBinding() =>
      _command(CheckoutAction.revoke, canRevokeBinding, api.revokeBinding);

  Future<void> _command(CheckoutAction action, bool allowed,
      Future<CheckoutSnapshot> Function(String) send,
      {int? retryingAttempt}) async {
    if (!allowed) return;
    if (action == CheckoutAction.binding) _bindingLimitReached = false;
    if (_unconfirmed == action ||
        action == CheckoutAction.binding && isBindingRecovery ||
        action == CheckoutAction.charge && isChargeRecovery) {
      _recoveryUsed = true;
    }
    _polls = 0;
    _activeAction = action;
    if (action == CheckoutAction.charge) _retryingAttempt = retryingAttempt;
    _begin();
    try {
      final result = await send(orderRef);
      if (_disposed) return;
      _unconfirmed = action;
      _accept(result);
      if (_unconfirmed != null && _foreground) await _readCurrent();
    } catch (error) {
      if (_disposed) return;
      if (action == CheckoutAction.binding &&
          error is MerchantCheckoutException &&
          error.isBindingLimit) {
        _bindingLimitReached = true;
        return;
      }
      _unconfirmed = action;
      _fresh = false;
      if (_foreground) await _readCurrent();
    } finally {
      _end();
    }
  }

  void _accept(CheckoutSnapshot next) {
    final isAccountBinding = bindingOnly &&
        next.amountMinor == 0 &&
        next.chargeStatus == null &&
        next.allowedActions.every((action) => action == CheckoutAction.binding);
    if (next.orderRef != orderRef ||
        (next.amountMinor <= 0 && !isAccountBinding) ||
        next.currency != 'RUB') {
      throw const MerchantCheckoutException(
          'Сервер вернул некорректные данные заказа.');
    }
    final attempt = next.chargeAttempt;
    if (_chargeAttempt != null &&
        (attempt == null || attempt < _chargeAttempt!)) {
      throw const MerchantCheckoutException(
          'Не удалось обновить статус оплаты.');
    }
    if (attempt != _chargeAttempt && attempt != null) {
      if (_chargeAttempt != null && _finalCharge == ChargeStatus.succeeded) {
        _finalCharge = ChargeStatus.conflict;
      } else if (_finalCharge == ChargeStatus.failed) {
        _finalCharge = null;
        _chargeFailureReason = null;
      }
      _chargeAttempt = attempt;
    }
    final current = next.chargeStatus;
    final isFinal =
        current == ChargeStatus.succeeded || current == ChargeStatus.failed;
    if (current == ChargeStatus.conflict ||
        isFinal && _finalCharge != null && current != _finalCharge) {
      _finalCharge = ChargeStatus.conflict;
    } else if (isFinal) {
      _finalCharge = current;
      _chargeFailureReason = next.chargeFailureReason ?? _chargeFailureReason;
    }
    final effective = _finalCharge ?? current;
    if (effective != current || effective == ChargeStatus.failed) {
      next = next.withChargeStatus(effective,
          failureReason:
              effective == ChargeStatus.failed ? _chargeFailureReason : null);
    }
    _snapshot = next;
    if (next.bindingStatus == BindingStatus.active) {
      _bindingLimitReached = false;
    }
    _fresh = true;
    _message = null;
    final observed = switch (_unconfirmed) {
      CheckoutAction.binding => next.bindingStatus != null &&
          next.bindingStatus != BindingStatus.indeterminate,
      CheckoutAction.revoke => next.bindingStatus == BindingStatus.revoked,
      CheckoutAction.charge => next.chargeStatus == ChargeStatus.conflict ||
          next.chargeStatus != null &&
              next.chargeStatus != ChargeStatus.indeterminate &&
              (_retryingAttempt == null ||
                  next.chargeAttempt != _retryingAttempt),
      null => false,
    };
    if (observed) {
      _unconfirmed = null;
      _retryingAttempt = null;
    }
    if (_unconfirmed == null &&
        next.bindingStatus != BindingStatus.indeterminate &&
        next.chargeStatus != ChargeStatus.indeterminate) {
      _recoveryUsed = false;
    }
  }

  void _begin() {
    _timer?.cancel();
    _busy = true;
    notifyListeners();
  }

  void _end() {
    if (_disposed) return;
    _busy = false;
    _activeAction = null;
    _polling = false;
    notifyListeners();
    if (_disposed || !_foreground || _busy) return;
    if (_readOnResume) {
      _readOnResume = false;
      unawaited(refresh());
    } else {
      _schedulePoll();
    }
  }

  void _schedulePoll() {
    if (_disposed ||
        !_foreground ||
        _busy ||
        !_waiting ||
        _polls >= maxPollAttempts ||
        (bindingOnly && _bindingDialogClosed)) {
      return;
    }
    final interval = pollInterval;
    if (_monitoringBinding &&
        _snapshot?.bindingStatus == BindingStatus.pending &&
        _snapshot?.bindingExpiresAt?.isAfter(DateTime.now().add(interval)) ==
            false) {
      return;
    }
    _timer = Timer(interval, () {
      _polls++;
      unawaited(_read(resetPolls: false));
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final foreground = state == AppLifecycleState.resumed;
    if (_disposed || _foreground == foreground) return;
    _foreground = foreground;
    _timer?.cancel();
    if (_foreground) {
      if (_busy) {
        _readOnResume = true;
      } else {
        unawaited(refresh());
      }
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }
}
