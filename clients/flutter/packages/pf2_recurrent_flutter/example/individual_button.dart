import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:pf2_recurrent_flutter/pf2_recurrent_flutter.dart';

/// Embed this button in an existing Material screen. The host can use
/// [onOrder] to update its list after the bank confirms the account.
class IndividualBindingExample extends StatefulWidget {
  IndividualBindingExample({
    required this.api,
    required this.orderRef,
    required this.onOrder,
  }) : super(key: ValueKey((api, orderRef)));

  final CheckoutApi api;
  final String orderRef;
  final ValueChanged<CheckoutSnapshot> onOrder;

  @override
  State<IndividualBindingExample> createState() =>
      _IndividualBindingExampleState();
}

class _IndividualBindingExampleState extends State<IndividualBindingExample> {
  late final CheckoutController controller;

  @override
  void initState() {
    super.initState();
    controller = CheckoutController(api: widget.api, orderRef: widget.orderRef);
    controller.addListener(_reportOrder);
    unawaited(controller.refresh());
  }

  void _reportOrder() {
    final order = controller.snapshot;
    if (!controller.busy && order != null) widget.onOrder(order);
  }

  @override
  Widget build(BuildContext context) =>
      Pf2AddBindingButton(controller: controller);

  @override
  void dispose() {
    controller.removeListener(_reportOrder);
    controller.dispose();
    super.dispose();
  }
}
