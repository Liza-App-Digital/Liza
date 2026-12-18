import 'package:flutter/widgets.dart';
import 'package:pf2_recurrent_flutter/pf2_recurrent_flutter.dart';

/// Example merchant server addressed through localhost (or adb reverse).
/// The application owns this client and closes it when its session ends.
MerchantCheckoutClient localMerchant(
        Future<String> Function() currentSession) =>
    MerchantCheckoutClient(
      baseUri: Uri.parse('http://127.0.0.1:8765'),
      accessToken: currentSession,
      allowInsecureLocalhost: true,
    );

/// The host restores this reference from its authenticated order history.
class CheckoutBlockExample extends StatelessWidget {
  const CheckoutBlockExample(
      {super.key, required this.api, required this.savedOrderRef});
  final CheckoutApi api;
  final String savedOrderRef;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Pf2CheckoutView(api: api, orderRef: savedOrderRef),
        ),
      );
}
