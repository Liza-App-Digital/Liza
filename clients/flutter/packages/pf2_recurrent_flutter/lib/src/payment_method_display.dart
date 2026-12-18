import 'bank_logos.dart' show parseBankMemberId;

enum SavedPaymentMethodType { sbp, card }

/// A method from the authenticated customer's list on the merchant server.
class SavedPaymentMethod {
  const SavedPaymentMethod({
    required this.bindingId,
    required this.status,
    required this.display,
    this.isDefault = false,
  });

  final String bindingId;
  final String status;
  final PaymentMethodDisplay display;
  final bool isDefault;

  bool get isActive => status == 'active';

  static SavedPaymentMethod? tryFromJson(Object? data) {
    if (data is! Map) return null;
    final bindingId = data['bindingId'];
    final status = data['bindingStatus'];
    final display =
        PaymentMethodDisplay.tryFromJson(data['paymentMethodDisplay']);
    if (bindingId is! String ||
        bindingId.trim().isEmpty ||
        status is! String ||
        display == null) {
      return null;
    }
    return SavedPaymentMethod(
      bindingId: bindingId,
      status: status,
      display: display,
      isDefault: data['isDefault'] == true,
    );
  }
}

/// Metadata from the merchant's server after a successful binding.
class PaymentMethodDisplay {
  PaymentMethodDisplay.sbp({
    String? bankName,
    String? last4,
    String? bankMemberId,
  }) : this._(SavedPaymentMethodType.sbp, bankName, last4, bankMemberId);

  PaymentMethodDisplay.card({
    String? issuerName,
    String? last4,
    String? bankMemberId,
  }) : this._(SavedPaymentMethodType.card, issuerName, last4, bankMemberId);

  PaymentMethodDisplay._(
      this.type, String? name, String? digits, String? memberId)
      : bankName = _bankName(name),
        bankMemberId = parseBankMemberId(memberId),
        last4 = digits != null &&
                digits.length == 4 &&
                RegExp(r'^[0-9]{4}$').hasMatch(digits)
            ? digits
            : null;

  final SavedPaymentMethodType type;
  final String? bankName;
  final String? bankMemberId;
  final String? last4;

  bool get isSbp => type == SavedPaymentMethodType.sbp;

  String get label {
    final name = bankName;
    final base = isSbp
        ? (name == null ? 'Счёт СБП' : 'СБП $name')
        : (name == null ? 'Карта' : 'Карта $name');
    final digits = last4;
    if (digits == null) return base;
    final suffix =
        isSbp ? '${digits.substring(0, 2)}-${digits.substring(2)}' : digits;
    return '$base, •••• $suffix';
  }

  String? get maskHint =>
      isSbp && last4 != null ? 'Окончание номера телефона' : null;

  /// Compatible with the Python SDK presentation JSON.
  /// Build the label from structured data, ignoring arbitrary server labels.
  static PaymentMethodDisplay? tryFromJson(Object? data) {
    if (data is! Map) return null;
    final name = data['bankName'];
    final digits = data['last4'];
    final member = data['bankMemberId'];
    final bankMemberId = member is String ? member : null;
    final last4 = digits is String ? digits : null;
    final bankName = name is String ? name : null;
    return switch (data['paymentMethod']) {
      'sbp' => PaymentMethodDisplay.sbp(
          bankName: bankName, last4: last4, bankMemberId: bankMemberId),
      'card' => PaymentMethodDisplay.card(
          issuerName: bankName, last4: last4, bankMemberId: bankMemberId),
      _ => null,
    };
  }

  static String? _bankName(String? name) {
    if (name == null ||
        RegExp(r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]').hasMatch(name)) {
      return null;
    }
    final trimmed = name.trim();
    if (trimmed == 'Озон Банк (Ozon)') return 'Озон Банк';
    if (RegExp(r'^(?:bank)?[0-9]{12}$', caseSensitive: false)
        .hasMatch(trimmed)) {
      return null;
    }
    return trimmed.isNotEmpty && trimmed.length <= 100 ? trimmed : null;
  }
}
