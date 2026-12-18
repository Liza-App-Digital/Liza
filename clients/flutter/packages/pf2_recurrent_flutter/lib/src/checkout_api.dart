import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'bank_logos.dart';
import 'payment_method_display.dart';

enum BindingStatus {
  pending,
  active,
  revoked,
  failed,
  expired,
  indeterminate,
  unknown
}

enum ChargeStatus {
  pending,
  succeeded,
  failed,
  conflict,

  /// The backend recorded an intent and is reconciling an uncertain result.
  indeterminate,

  /// The backend sent a status this version of the SDK does not recognize.
  unknown,
}

enum CheckoutAction { binding, charge, revoke }

const _subscriptionHosts = {'sub.nspk.ru'};
const _nspkWebHosts = {'sub.nspk.ru', 'qr.nspk.ru', 'widget.cbrpay.ru'};

/// One bank and its app or web link as returned by the SBP Widget.
class SbpBankOption {
  const SbpBankOption({
    required this.name,
    required this.url,
    String? memberId,
    this.logoUrl,
    this.popular = false,
  }) : _explicitMemberId = memberId;

  final String name;
  final Uri url;
  final Uri? logoUrl;
  final bool popular;
  final String? _explicitMemberId;

  static final _bankScheme = RegExp(r'^bank([0-9]{12})$');
  static final _memberId = RegExp(r'(?:^|[^0-9])([0-9]{12})(?![0-9])');

  /// NSPK member identifier used to look up the bundled bank logo.
  String? get memberId =>
      parseBankMemberId(_explicitMemberId) ??
      _bankScheme.firstMatch(url.scheme)?.group(1) ??
      lookupBankLogoMemberId(name, url) ??
      _memberId.firstMatch(logoUrl?.toString() ?? '')?.group(1) ??
      _memberId.firstMatch(name)?.group(1);

  static SbpBankOption? _fromJson(Map data) {
    final name = data['name'];
    final raw = data['url'];
    if (name is! String ||
        raw is! String ||
        RegExp(r'[\s\\\x00-\x1f]').hasMatch(raw)) {
      return null;
    }
    final url = Uri.tryParse(raw);
    return url == null
        ? null
        : SbpBankOption(
            name: name.trim(),
            url: url,
            memberId: data['memberId'] is String ? data['memberId'] : null,
            logoUrl: _httpsLogo(data['logoUrl']),
            popular: data['popular'] == true);
  }

  static Uri? _httpsLogo(Object? raw) {
    final url = raw is String ? Uri.tryParse(raw) : null;
    return url != null &&
            url.scheme == 'https' &&
            url.host.isNotEmpty &&
            url.userInfo.isEmpty &&
            (!url.hasPort || url.port == 443)
        ? url
        : null;
  }

  bool _matches(Uri payload, Set<String> nspkHosts, Uri? localSimulatorOrigin) {
    if (name.trim().isEmpty ||
        name.length > 100 ||
        RegExp(r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]').hasMatch(name) ||
        url.host.isEmpty ||
        url.userInfo.isNotEmpty ||
        url.scheme != 'http' && url.hasPort && url.port != 443) {
      return false;
    }
    if (payload.scheme == 'http') {
      return localSimulatorOrigin != null &&
          localSimulatorOrigin.scheme == 'http' &&
          _localHost(url.host) &&
          url == payload &&
          url.origin == localSimulatorOrigin.origin;
    }
    if (url.scheme == 'https') {
      final qrId = payload.pathSegments.single;
      return !nspkHosts.contains(url.host) &&
          [url.path, url.query, url.fragment]
              .any((value) => value.contains(qrId));
    }
    return _bankScheme.hasMatch(url.scheme) &&
        url.host == payload.host &&
        url.path == payload.path &&
        url.query == payload.query &&
        !url.hasFragment;
  }
}

/// The authenticated customer's order as reported by the merchant.
class CheckoutSnapshot {
  CheckoutSnapshot({
    required this.orderRef,
    required this.amountMinor,
    required this.currency,
    required this.bindingStatus,
    required this.chargeStatus,
    required Set<CheckoutAction> allowedActions,
    this.bindingUrl,
    this.bindingDeepLink,
    this.paymentMethodDisplay,
    this.bindingFailReason,
    this.bindingExpiresAt,
    this.chargeFailureReason,
    this.chargeAttempt,
    this.selectedBindingId,
    Iterable<SavedPaymentMethod> savedPaymentMethods = const [],
    Set<String> nspkSubscriptionHosts = _subscriptionHosts,
    Uri? localSimulatorOrigin,
    Iterable<SbpBankOption> bindingBankOptions = const [],
    String? bindingPayload,
  })  : _localSimulatorOrigin = localSimulatorOrigin,
        allowedActions = Set.unmodifiable(allowedActions),
        nspkSubscriptionHosts = Set.unmodifiable(nspkSubscriptionHosts),
        savedPaymentMethods = List.unmodifiable(
            savedPaymentMethods.where((method) => method.isActive)),
        bindingBankOptions = List.unmodifiable(
          bindingStatus == BindingStatus.pending &&
                  bindingUrl != null &&
                  (_isSubscription(bindingUrl, nspkSubscriptionHosts) ||
                      bindingUrl.scheme == 'http' &&
                          localSimulatorOrigin != null &&
                          _localHost(bindingUrl.host) &&
                          bindingUrl.origin == localSimulatorOrigin.origin)
              ? bindingBankOptions.where((bank) => bank._matches(
                  bindingUrl,
                  {..._nspkWebHosts, ...nspkSubscriptionHosts},
                  localSimulatorOrigin))
              : const [],
        ),
        bindingPayload = bindingUrl != null &&
                bindingPayload != null &&
                Uri.tryParse(bindingPayload) == bindingUrl
            ? bindingPayload
            : bindingUrl?.toString();

  final String orderRef;
  final int amountMinor;
  final String currency;
  final BindingStatus? bindingStatus;
  final ChargeStatus? chargeStatus;
  final Set<CheckoutAction> allowedActions;
  final Uri? bindingUrl;

  /// Original validated payload, preserving the bank's encoding for QR.
  final String? bindingPayload;
  final Uri? bindingDeepLink;
  final List<SbpBankOption> bindingBankOptions;
  final PaymentMethodDisplay? paymentMethodDisplay;

  final String? bindingFailReason;
  final DateTime? bindingExpiresAt;
  final String? chargeFailureReason;
  final int? chargeAttempt;
  final String? selectedBindingId;
  final List<SavedPaymentMethod> savedPaymentMethods;
  final Set<String> nspkSubscriptionHosts;
  final Uri? _localSimulatorOrigin;

  bool get hasNspkBindingUrl =>
      _nspkWebHosts.contains(bindingUrl?.host) ||
      nspkSubscriptionHosts.contains(bindingUrl?.host);

  static bool _isSubscription(Uri url, Set<String> hosts) =>
      url.scheme == 'https' &&
      hosts.contains(url.host) &&
      url.userInfo.isEmpty &&
      (!url.hasPort || url.port == 443) &&
      !url.hasFragment &&
      RegExp(r'^/[a-zA-Z0-9]{32}$').hasMatch(url.path) &&
      (url.queryParametersAll['type']?.join(',') ?? '03') == '03';

  static String? _safeText(Object? value) {
    if (value is! String ||
        value.trim().isEmpty ||
        value.length > 240 ||
        RegExp(r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]').hasMatch(value)) {
      return null;
    }
    return value.trim();
  }

  CheckoutSnapshot withChargeStatus(ChargeStatus? status,
          {String? failureReason}) =>
      CheckoutSnapshot(
        orderRef: orderRef,
        amountMinor: amountMinor,
        currency: currency,
        allowedActions: allowedActions,
        bindingStatus: bindingStatus,
        bindingUrl: bindingUrl,
        bindingPayload: bindingPayload,
        bindingDeepLink: bindingDeepLink,
        bindingBankOptions: bindingBankOptions,
        paymentMethodDisplay: paymentMethodDisplay,
        bindingFailReason: bindingFailReason,
        bindingExpiresAt: bindingExpiresAt,
        savedPaymentMethods: savedPaymentMethods,
        selectedBindingId: selectedBindingId,
        chargeStatus: status,
        chargeAttempt: chargeAttempt,
        chargeFailureReason: failureReason,
        nspkSubscriptionHosts: nspkSubscriptionHosts,
        localSimulatorOrigin: _localSimulatorOrigin,
      );

  String get formattedAmount =>
      '${amountMinor ~/ 100},${(amountMinor % 100).toString().padLeft(2, '0')} ₽';

  factory CheckoutSnapshot.fromJson(
    Map<String, dynamic> data, {
    Uri? localSimulatorOrigin,
    Set<String> nspkSubscriptionHosts = _subscriptionHosts,
  }) {
    final ref = data['orderRef'];
    final amount = data['amountMinor'];
    final actions = data['allowedActions'];
    if (ref is! String ||
        ref.trim().isEmpty ||
        amount is! int ||
        amount <= 0 ||
        data['currency'] != 'RUB' ||
        actions is! List ||
        actions.any((a) => a is! String) ||
        !data.containsKey('bindingStatus') ||
        !data.containsKey('chargeStatus')) {
      throw const FormatException('Invalid checkout snapshot');
    }
    final binding = data['bindingStatus'];
    final charge = data['chargeStatus'];
    final bankOptions = data['bindingBankOptions'];
    final methods = data['savedPaymentMethods'];
    final attempt = data['chargeAttempt'];
    final selected = data['selectedBindingId'];
    final expires = data['bindingExpiresAt'];
    if (binding != null && binding is! String ||
        charge != null && charge is! String) {
      throw const FormatException('Invalid checkout status');
    }
    final bindingStatus = switch (binding) {
      null => null,
      'pending' => BindingStatus.pending,
      'active' => BindingStatus.active,
      'revoked' => BindingStatus.revoked,
      'failed' => BindingStatus.failed,
      'expired' => BindingStatus.expired,
      'unknown' => BindingStatus.indeterminate,
      _ => BindingStatus.unknown,
    };
    final chargeStatus = switch (charge) {
      null => null,
      'pending' => ChargeStatus.pending,
      'succeeded' => ChargeStatus.succeeded,
      'failed' => ChargeStatus.failed,
      'unknown' => ChargeStatus.indeterminate,
      'conflict' => ChargeStatus.conflict,
      _ => ChargeStatus.unknown,
    };
    return CheckoutSnapshot(
      orderRef: ref,
      amountMinor: amount,
      currency: 'RUB',
      bindingStatus: bindingStatus,
      chargeStatus: chargeStatus,
      allowedActions:
          CheckoutAction.values.where((a) => actions.contains(a.name)).toSet(),
      nspkSubscriptionHosts: nspkSubscriptionHosts,
      localSimulatorOrigin: localSimulatorOrigin,
      chargeAttempt: attempt is int && attempt > 0 ? attempt : null,
      chargeFailureReason: _safeText(data['chargeFailureReason']),
      bindingFailReason: _safeText(data['bindingFailReason']),
      bindingExpiresAt: expires is String &&
              RegExp(r'(?:Z|[+-][0-9]{2}:[0-9]{2})$').hasMatch(expires)
          ? DateTime.tryParse(expires)
          : null,
      selectedBindingId: selected is String ? selected : null,
      savedPaymentMethods: methods is List
          ? methods.map(SavedPaymentMethod.tryFromJson).nonNulls
          : const [],
      bindingUrl: _bankLink(data['bindingUrl'], localSimulatorOrigin),
      bindingPayload: data['bindingUrl'] is String ? data['bindingUrl'] : null,
      bindingDeepLink:
          _bankLink(data['bindingDeepLink'], localSimulatorOrigin, deep: true),
      bindingBankOptions: bankOptions is List
          ? bankOptions.whereType<Map>().map(SbpBankOption._fromJson).nonNulls
          : const [],
      paymentMethodDisplay: bindingStatus == BindingStatus.active
          ? PaymentMethodDisplay.tryFromJson(data['paymentMethodDisplay'])
          : null,
    );
  }

  static Uri? _bankLink(Object? value, Uri? localOrigin, {bool deep = false}) {
    if (value is! String ||
        value.isEmpty ||
        RegExp(r'[\s\\\x00-\x1f]').hasMatch(value)) {
      return null;
    }
    final url = Uri.tryParse(value);
    if (url == null || url.host.isEmpty || url.userInfo.isNotEmpty) return null;
    if (url.scheme == 'https' || deep && url.scheme == 'sberpay') return url;
    if (url.scheme == 'http' &&
        localOrigin?.scheme == 'http' &&
        _localHost(url.host) &&
        url.origin == localOrigin!.origin) {
      return url;
    }
    return null;
  }
}

bool _localHost(String host) =>
    const {'localhost', '127.0.0.1', '::1', '10.0.2.2'}.contains(host);

/// Implement this interface to use an existing authenticated merchant API.
abstract interface class CheckoutApi {
  Future<CheckoutSnapshot> getCheckout(String orderRef);
  Future<CheckoutSnapshot> createBinding(String orderRef);
  Future<CheckoutSnapshot> charge(String orderRef);
  Future<CheckoutSnapshot> revokeBinding(String orderRef);
}

abstract interface class RetryChargeApi {
  Future<CheckoutSnapshot> retryCharge(String orderRef, int failedAttempt);
}

abstract interface class SavedPaymentMethodsApi {
  Future<List<SavedPaymentMethod>> getSavedPaymentMethods();
}

abstract interface class ManageSavedPaymentMethodsApi
    implements SavedPaymentMethodsApi {
  Future<void> revokeSavedPaymentMethod(String bindingId);
}

/// Implement only if the backend supports choosing an owned method for an order.
abstract interface class SelectPaymentMethodApi {
  Future<CheckoutSnapshot> selectPaymentMethod(
      String orderRef, String bindingId);
}

abstract interface class ChargeSelectedPaymentMethodApi {
  Future<CheckoutSnapshot> chargeSelectedPaymentMethod(
      String orderRef, String bindingId,
      {int? failedAttempt});
}

/// Provides an isolated binding attempt for the selected payment method.
abstract interface class PaymentMethodBindingApi {
  CheckoutApi bindingAttemptApi(SavedPaymentMethodType type);
}

class MerchantCheckoutException implements Exception {
  const MerchantCheckoutException(this.message,
      {this.statusCode, this.code, String? userMessage})
      : userMessage = userMessage ?? message;

  final String message;
  final String userMessage;
  final int? statusCode;
  final String? code;

  bool get isBindingLimit => statusCode == 409 && code == 'bindings_limit';

  @override
  String toString() => message;
}

/// HTTP adapter for the example merchant protocol. A new session token is
/// obtained on each request. No command is retried by the transport.
class MerchantCheckoutClient
    implements
        CheckoutApi,
        RetryChargeApi,
        ManageSavedPaymentMethodsApi,
        SelectPaymentMethodApi,
        ChargeSelectedPaymentMethodApi,
        PaymentMethodBindingApi {
  MerchantCheckoutClient({
    required this.baseUri,
    required this.accessToken,
    this.allowInsecureLocalhost = false,
    this.timeout = const Duration(seconds: 15),
    http.Client? client,
    Set<String> nspkSubscriptionHosts = _subscriptionHosts,
  }) : _nspkSubscriptionHosts = Set.unmodifiable(nspkSubscriptionHosts) {
    final localHttp = allowInsecureLocalhost &&
        baseUri.scheme == 'http' &&
        _localHost(baseUri.host);
    if (baseUri.host.isEmpty ||
        baseUri.userInfo.isNotEmpty ||
        baseUri.hasQuery ||
        baseUri.hasFragment ||
        baseUri.scheme != 'https' && !localHttp) {
      throw ArgumentError('Ожидается HTTPS-адрес сервера мерчанта.');
    }
    if (timeout <= Duration.zero) throw ArgumentError('Недопустимый таймаут.');
    _client = client ?? http.Client();
    _ownsClient = client == null;
  }

  final Uri baseUri;
  final Future<String> Function() accessToken;
  final bool allowInsecureLocalhost;
  final Duration timeout;
  late final http.Client _client;
  late final bool _ownsClient;
  final Set<String> _nspkSubscriptionHosts;

  @override
  Future<CheckoutSnapshot> getCheckout(String orderRef) => _request(orderRef);

  @override
  Future<CheckoutSnapshot> createBinding(String orderRef) =>
      _request(orderRef, CheckoutAction.binding);

  @override
  Future<CheckoutSnapshot> charge(String orderRef) =>
      _request(orderRef, CheckoutAction.charge);

  @override
  Future<CheckoutSnapshot> revokeBinding(String orderRef) =>
      _request(orderRef, CheckoutAction.revoke);

  @override
  Future<CheckoutSnapshot> retryCharge(String orderRef, int failedAttempt) {
    if (failedAttempt < 1) throw ArgumentError.value(failedAttempt);
    return _request(orderRef, CheckoutAction.charge, failedAttempt);
  }

  @override
  Future<CheckoutSnapshot> selectPaymentMethod(
      String orderRef, String bindingId) async {
    _validateReference(orderRef);
    _validateReference(bindingId);
    final body = await _requestJson(
        'POST', ['checkout', orderRef, 'selection', bindingId]);
    return _decodeSnapshot(orderRef, body);
  }

  @override
  Future<CheckoutSnapshot> chargeSelectedPaymentMethod(
      String orderRef, String bindingId,
      {int? failedAttempt}) {
    _validateReference(bindingId);
    if (failedAttempt != null && failedAttempt < 1) {
      throw ArgumentError.value(failedAttempt);
    }
    return _request(orderRef, CheckoutAction.charge, failedAttempt, bindingId);
  }

  /// A separate checkout adapter for one add-method dialog.
  @override
  CheckoutApi bindingAttemptApi(SavedPaymentMethodType type) =>
      _BindingAttemptClient(this, type);

  /// Reads the authenticated customer's saved methods from the merchant API.
  @override
  Future<List<SavedPaymentMethod>> getSavedPaymentMethods() async {
    final body = await _requestJson('GET', ['payment-methods']);
    final methods = body['methods'];
    if (methods is! List) {
      throw const MerchantCheckoutException(
          'Сервер вернул некорректный список способов оплаты.');
    }
    return List.unmodifiable(methods
        .map(SavedPaymentMethod.tryFromJson)
        .nonNulls
        .where((method) => method.isActive));
  }

  @override
  Future<void> revokeSavedPaymentMethod(String bindingId) async {
    if (bindingId.trim().isEmpty || bindingId == '.' || bindingId == '..') {
      throw ArgumentError.value(bindingId);
    }
    await _requestJson('POST', ['payment-methods', bindingId, 'revoke']);
  }

  Future<CheckoutSnapshot> _request(String ref,
      [CheckoutAction? action, int? failedAttempt, String? bindingId]) async {
    _validateReference(ref);
    final body = await _requestJson(
        action == null ? 'GET' : 'POST',
        [
          'checkout',
          ref,
          if (action != null) action.name,
        ],
        failedAttempt: failedAttempt,
        bindingId: bindingId);
    return _decodeSnapshot(ref, body);
  }

  static void _validateReference(String ref) {
    if (ref.trim().isEmpty || ref == '.' || ref == '..') {
      throw ArgumentError('Недопустимый идентификатор.');
    }
  }

  CheckoutSnapshot _decodeSnapshot(String ref, Map<String, dynamic> body) {
    try {
      final snapshot = CheckoutSnapshot.fromJson(body,
          localSimulatorOrigin: allowInsecureLocalhost ? baseUri : null,
          nspkSubscriptionHosts: _nspkSubscriptionHosts);
      if (snapshot.orderRef != ref) throw const FormatException();
      return snapshot;
    } on FormatException {
      throw const MerchantCheckoutException(
          'Сервер вернул некорректные данные заказа.');
    }
  }

  Future<Map<String, dynamic>> _requestJson(String method, List<String> route,
      {int? failedAttempt, String? bindingId}) async {
    final segments = [...baseUri.pathSegments];
    if (segments.isNotEmpty && segments.last.isEmpty) segments.removeLast();
    final url = baseUri.replace(pathSegments: [...segments, ...route]);
    try {
      final token = await accessToken().timeout(timeout);
      if (token.isEmpty || RegExp(r'\s').hasMatch(token)) {
        throw const MerchantCheckoutException('Сессия покупателя недоступна.');
      }
      final bankPlatform = switch (defaultTargetPlatform) {
        TargetPlatform.android => 'android',
        TargetPlatform.iOS => 'ios',
        _ => null,
      };
      final request = http.Request(method, url)
        ..followRedirects = false
        ..headers.addAll({
          'Authorization': 'Bearer $token',
          'Accept': 'application/json',
          if (failedAttempt != null) 'X-PF2-Retry-Attempt': '$failedAttempt',
          if (bindingId != null) 'X-PF2-Binding-Id': bindingId,
          if (bankPlatform != null) 'X-PF2-Platform': bankPlatform,
        });
      final response = await _client
          .send(request)
          .then(http.Response.fromStream)
          .timeout(timeout);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw MerchantCheckoutException(
            'Сервер мерчанта вернул HTTP ${response.statusCode}.',
            userMessage: switch (response.statusCode) {
              401 => 'Войдите снова, чтобы продолжить оплату.',
              403 || 404 => 'Заказ недоступен. Откройте его заново.',
              _ =>
                'Не удалось связаться с сервисом оплаты. Попробуйте ещё раз.',
            },
            statusCode: response.statusCode,
            code: _bindingLimitCode(response));
      }
      final body = jsonDecode(utf8.decode(response.bodyBytes));
      if (body is! Map<String, dynamic>) throw const FormatException();
      return body;
    } on MerchantCheckoutException {
      rethrow;
    } on FormatException {
      throw const MerchantCheckoutException(
          'Сервер вернул некорректные данные заказа.');
    } catch (_) {
      throw const MerchantCheckoutException(
          'Не удалось связаться с сервисом оплаты. Попробуйте ещё раз.');
    }
  }

  static String? _bindingLimitCode(http.Response response) {
    if (response.statusCode != 409) return null;
    try {
      final error = jsonDecode(utf8.decode(response.bodyBytes));
      if (error is Map &&
          (error['code'] == 'bindings_limit' ||
              error['detail'] == 'bindings_limit')) {
        return 'bindings_limit';
      }
    } on FormatException {
      return null;
    }
    return null;
  }

  /// A transport supplied by the caller remains open.
  void close() {
    if (_ownsClient) _client.close();
  }
}

class _BindingAttemptClient implements CheckoutApi {
  _BindingAttemptClient(this.client, this.type);

  final MerchantCheckoutClient client;
  final SavedPaymentMethodType type;
  String? _attemptId;

  Future<CheckoutSnapshot> _request(String ref, {required bool create}) async {
    MerchantCheckoutClient._validateReference(ref);
    final body = await client._requestJson(create ? 'POST' : 'GET', [
      'checkout',
      ref,
      'binding-attempt',
      type.name,
      if (!create && _attemptId != null) _attemptId!,
    ]);
    final snapshot = client._decodeSnapshot(ref, body);
    final attemptId = body['bindingAttemptId'];
    if (attemptId is String) {
      MerchantCheckoutClient._validateReference(attemptId);
      _attemptId = attemptId;
    }
    return snapshot;
  }

  @override
  Future<CheckoutSnapshot> getCheckout(String orderRef) =>
      _request(orderRef, create: false);

  @override
  Future<CheckoutSnapshot> createBinding(String orderRef) =>
      _request(orderRef, create: true);

  @override
  Future<CheckoutSnapshot> charge(String orderRef) async =>
      throw UnsupportedError('Используйте API заказа.');

  @override
  Future<CheckoutSnapshot> revokeBinding(String orderRef) async =>
      throw UnsupportedError('Используйте API списка способов оплаты.');
}
