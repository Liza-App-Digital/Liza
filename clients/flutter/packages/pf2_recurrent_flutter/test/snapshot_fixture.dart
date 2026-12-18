const orderRef = 'test-order';
const bankUrl = 'https://bank.test/confirm?id=5';

Map<String, Object?> snapshot({
  String ref = orderRef,
  String? binding,
  String? charge,
  String? url,
  List<String>? actions,
}) =>
    {
      'orderRef': ref,
      'bindingStatus': binding,
      'chargeStatus': charge,
      'bindingUrl': url,
      'amountMinor': 12345,
      'currency': 'RUB',
      'allowedActions': actions ??
          [
            if (binding == null && charge == null) 'binding',
            if (binding == 'active' && charge == null) 'charge',
            if (binding == 'pending' || binding == 'active') 'revoke',
          ],
    };
