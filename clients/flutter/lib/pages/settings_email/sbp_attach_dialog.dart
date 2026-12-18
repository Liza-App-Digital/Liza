import 'package:flutter/material.dart';
import 'package:liza/l10n/l10n.dart';
import 'package:liza/pages/settings_email/sbp_methods.dart';
import 'package:liza/pages/settings_email/sbp_sdk_adapter.dart';
import 'package:pf2_recurrent_flutter/pf2_recurrent_flutter.dart' as pf2;

/// Shared SDK entry point for a checkout that already selected SBP.
Future<SbpMethod?> showSbpAttachDialog({
  required BuildContext context,
  required SbpMethodsApi api,
  Future<bool> Function(String url)? openLink,
}) async {
  final sdk = SbpSdkAdapter(api, L10n.of(context));
  final binding = sdk.bindingAttemptApi(pf2.SavedPaymentMethodType.sbp);
  final controller = pf2.CheckoutController(
    api: binding,
    orderRef: SbpSdkAdapter.accountRef,
    bindingOnly: true,
  );
  try {
    await pf2.showPf2BindingDialog(
      context,
      controller: controller,
      strings: sdk.strings(
        english: Localizations.localeOf(context).languageCode != 'ru',
      ),
      openBankUrl: openLink == null ? null : (uri) => openLink(uri.toString()),
    );
    return binding.boundMethod;
  } finally {
    controller.dispose();
  }
}
