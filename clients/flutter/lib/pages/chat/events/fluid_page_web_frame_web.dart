import 'dart:js_interop';
import 'dart:ui_web' as ui_web;

import 'package:flutter/widgets.dart';

import 'package:web/web.dart' as web;

Widget buildFluidPageWebFrame(String document, {required String sandbox}) =>
    _FluidPageWebFrame(document: document, sandbox: sandbox);

int _viewSeq = 0;

class _Slot {
  web.HTMLIFrameElement? iframe;
  _Slot(this.iframe);
}

/// Изолированный `<iframe>` без `allow-same-origin`: непрозрачный origin
/// закрывает странице доступ к хранилищу и токенам Лизы.
class _FluidPageWebFrame extends StatefulWidget {
  final String document;
  final String sandbox;

  const _FluidPageWebFrame({required this.document, required this.sandbox});

  @override
  State<_FluidPageWebFrame> createState() => _FluidPageWebFrameState();
}

class _FluidPageWebFrameState extends State<_FluidPageWebFrame> {
  late final String _viewType = 'liza-fluid-page-${_viewSeq++}';
  late final _Slot _slot;

  @override
  void initState() {
    super.initState();
    final iframe = web.document.createElement('iframe') as web.HTMLIFrameElement
      ..setAttribute('sandbox', widget.sandbox)
      ..setAttribute('referrerpolicy', 'no-referrer')
      ..setAttribute('allow', '')
      ..style.border = 'none'
      ..style.width = '100%'
      ..style.height = '100%'
      ..style.background = 'white';
    iframe.srcdoc = widget.document.toJS;
    _slot = _Slot(iframe);
    final slot = _slot;
    ui_web.platformViewRegistry.registerViewFactory(
      _viewType,
      (int _) => slot.iframe ?? web.document.createElement('div'),
    );
  }

  @override
  void dispose() {
    _slot.iframe?.srcdoc = ''.toJS;
    _slot.iframe?.remove();
    _slot.iframe = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => HtmlElementView(viewType: _viewType);
}
