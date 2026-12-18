import 'package:flutter/foundation.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/settings_email/sbp_methods.dart';
import 'package:pf2_recurrent_flutter/pf2_recurrent_flutter.dart' as pf2;

final _sbpQrPath = RegExp(r'^/[A-Za-z0-9]{32}$');

Uri? sbpQrChooserUri(Uri? nspkUri) {
  if (nspkUri == null ||
      nspkUri.scheme != 'https' ||
      nspkUri.host != 'sub.nspk.ru' ||
      !_sbpQrPath.hasMatch(nspkUri.path) ||
      (nspkUri.queryParametersAll['type']?.any((type) => type != '03') ??
          false)) {
    return nspkUri;
  }
  return Uri(
    scheme: 'https',
    host: 'pf2-bind.lebedev.exp.laba.prodamus.tech',
    path: '/binding-demo/sbp${nspkUri.path}',
    query: nspkUri.hasQuery ? nspkUri.query : null,
  );
}

/// Maps the authenticated account API to an SDK binding flow outside an order.
class SbpSdkAdapter implements pf2.PaymentMethodBindingApi {
  const SbpSdkAdapter(this.api, this.l10n, {this.platform});

  static const accountRef = 'saved-payment-methods';
  static const methods = {pf2.SavedPaymentMethodType.sbp};

  static Map<pf2.SavedPaymentMethodType, String> unavailableTypes({
    required bool english,
  }) => {
    pf2.SavedPaymentMethodType.card: english
        ? 'Temporarily unavailable'
        : 'Пока недоступно',
  };

  final SbpMethodsApi api;
  final L10n l10n;
  final TargetPlatform? platform;

  pf2.Pf2CheckoutStrings strings({required bool english}) =>
      pf2.Pf2CheckoutStrings(
        addPaymentMethod: english
            ? 'Add payment method'
            : 'Добавить способ оплаты',
        cardOption: english ? 'Bank card' : 'Банковская карта',
        addPaymentMethodTitle: english
            ? 'Add a payment method'
            : 'Добавить способ оплаты',
        addBinding: l10n.sbpAttachTitle,
        sbpOption: l10n.sbpMethodGeneric,
        sbpOptionHint: l10n.sbpAttachBankHint,
        refresh: l10n.settingsSbpCheck,
        payAgain: english ? 'Try again' : 'Попробовать снова',
        englishBinding: english,
      );

  @override
  SbpSdkBinding bindingAttemptApi(pf2.SavedPaymentMethodType type) {
    if (type != pf2.SavedPaymentMethodType.sbp) {
      throw UnsupportedError('This account API supports SBP only');
    }
    return SbpSdkBinding(api, l10n, platform ?? defaultTargetPlatform);
  }
}

class SbpSdkBinding implements pf2.CheckoutApi {
  SbpSdkBinding(this._api, this._l10n, this._platform);

  final SbpMethodsApi _api;
  final L10n _l10n;
  final TargetPlatform _platform;
  SbpAttachAttempt? _attempt;
  SbpMethod? boundMethod;
  pf2.BindingStatus? _status;
  String? _failureMessage;

  String get _scope => _api.attemptScope;

  @override
  Future<pf2.CheckoutSnapshot> getCheckout(String orderRef) async {
    _attempt ??= SbpAttachAttempt.current(_scope);
    final attempt = _attempt;
    if (attempt == null) return _snapshot(orderRef, null);

    final id = attempt.bindingId;
    if (id == null) {
      return _snapshot(orderRef, _status ?? pf2.BindingStatus.indeterminate);
    }

    try {
      final methods = await _api.list(refresh: true);
      final method = methods.where((item) => item.bindingId == id).firstOrNull;
      if (method != null) return _observe(orderRef, method);
      return _snapshot(
        orderRef,
        attempt.isExpired
            ? pf2.BindingStatus.expired
            : pf2.BindingStatus.indeterminate,
      );
    } on SbpMethodsException catch (error) {
      throw pf2.MerchantCheckoutException(
        error.code,
        userMessage: _messageFor(error.code),
      );
    }
  }

  @override
  Future<pf2.CheckoutSnapshot> createBinding(String orderRef) async {
    final previous = _attempt;
    final renew =
        _status == pf2.BindingStatus.expired ||
        _status == pf2.BindingStatus.revoked ||
        _status == pf2.BindingStatus.failed && previous?.bindingId != null;
    if (renew && identical(previous, SbpAttachAttempt.current(_scope))) {
      SbpAttachAttempt.reset(_scope);
    }
    final attempt = _attempt = SbpAttachAttempt.of(_scope);
    _failureMessage = null;
    try {
      final result = await _api.attach(attempt.key);
      attempt.remember(result);
      final method = result.method;
      if (method != null) return _observe(orderRef, method);
      _failureMessage = _l10n.settingsSbpLinkFailed;
      return _snapshot(orderRef, pf2.BindingStatus.indeterminate);
    } on SbpMethodsException catch (error) {
      if (error.code == 'bindings_limit') {
        throw pf2.MerchantCheckoutException(
          error.code,
          statusCode: 409,
          code: error.code,
          userMessage: _messageFor(error.code),
        );
      }
      _failureMessage = _messageFor(error.code);
      final definitive = const {
        'no_contact',
        'link_failed',
        'payments_disabled',
        'payments_unavailable',
      }.contains(error.code);
      return _snapshot(
        orderRef,
        definitive ? pf2.BindingStatus.failed : pf2.BindingStatus.indeterminate,
      );
    }
  }

  pf2.CheckoutSnapshot _observe(String ref, SbpMethod method) {
    final status = switch (method.state) {
      'active' when method.chargeable => pf2.BindingStatus.active,
      'active' => pf2.BindingStatus.indeterminate,
      'pending' when _attempt?.isExpired == true => pf2.BindingStatus.expired,
      'pending' when _bindingUrl == null => pf2.BindingStatus.indeterminate,
      'pending' => pf2.BindingStatus.pending,
      'failed' => pf2.BindingStatus.failed,
      'revoked' => pf2.BindingStatus.revoked,
      'expired' => pf2.BindingStatus.expired,
      _ => pf2.BindingStatus.unknown,
    };
    if (status == pf2.BindingStatus.active) {
      boundMethod = method;
      if (identical(_attempt, SbpAttachAttempt.current(_scope))) {
        SbpAttachAttempt.reset(_scope);
      }
    }
    return _snapshot(ref, status);
  }

  Uri? get _bindingUrl {
    final link = _attempt?.link;
    if (link == null || !SbpBankOption.isSafeLink(link)) return null;
    final uri = Uri.parse(link);
    return uri.scheme == 'https' ? uri : null;
  }

  pf2.CheckoutSnapshot _snapshot(String ref, pf2.BindingStatus? status) {
    _status = status;
    final attempt = _attempt;
    final mobilePlatform = switch (_platform) {
      TargetPlatform.iOS => 'ios',
      TargetPlatform.android => 'android',
      _ => null,
    };
    final bindingUrl = mobilePlatform == null
        ? sbpQrChooserUri(_bindingUrl)
        : _bindingUrl;
    final banks =
        attempt?.bankOptions[mobilePlatform] ?? const <SbpBankOption>[];
    final bound = boundMethod;
    return pf2.CheckoutSnapshot(
      orderRef: ref,
      amountMinor: 0,
      currency: 'RUB',
      bindingStatus: status,
      chargeStatus: null,
      allowedActions: const {pf2.CheckoutAction.binding},
      bindingUrl: bindingUrl,
      bindingPayload: mobilePlatform == null
          ? bindingUrl?.toString()
          : attempt?.link,
      bindingExpiresAt: attempt?.expiresAt,
      bindingFailReason: _failureMessage,
      paymentMethodDisplay: bound == null ? null : sbpMethodDisplay(bound),
      bindingBankOptions: [
        for (final bank in banks)
          pf2.SbpBankOption(
            name: bank.name,
            url: Uri.parse(bank.url),
            logoUrl: bank.logoUrl,
            popular: bank.popular,
          ),
      ],
    );
  }

  String _messageFor(String code) => switch (code) {
    'no_contact' => _l10n.settingsSbpNoContact,
    'link_failed' => _l10n.settingsSbpLinkFailed,
    'bindings_limit' => _l10n.settingsSbpLimit,
    'payments_disabled' ||
    'payments_unavailable' => _l10n.settingsSbpUnavailable,
    _ => _l10n.settingsSbpError,
  };

  @override
  Future<pf2.CheckoutSnapshot> charge(String orderRef) =>
      throw UnsupportedError('Binding flow cannot charge an order');

  @override
  Future<pf2.CheckoutSnapshot> revokeBinding(String orderRef) =>
      throw UnsupportedError('Binding flow cannot revoke saved methods');
}

pf2.PaymentMethodDisplay sbpMethodDisplay(SbpMethod method) =>
    pf2.PaymentMethodDisplay.sbp(
      bankMemberId: method.bank,
      bankName: method.bankName,
      last4: method.last4,
    );
