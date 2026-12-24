// ignore_for_file: depend_on_referenced_packages
// ledger:RL-web-drop-and-paste
@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:typed_data';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:desktop_drop/desktop_drop_web.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_web_plugins/flutter_web_plugins.dart';
import 'package:web/web.dart' as web;

import 'package:liza/utils/web_drop_guard.dart';

/// Настоящий плагин desktop_drop и настоящие DOM-события в браузере.
void main() {
  late List<List<DropItem>> done;
  late int entered;
  late int exited;
  late List<String> errors;

  setUpAll(() {
    DesktopDropWeb.registerWith(webPluginRegistrar);
    installWebDropGuard();
    web.window.addEventListener(
      'error',
      ((web.ErrorEvent e) {
        errors.add(e.message);
        e.preventDefault();
      }).toJS,
    );
  });

  Future<void> pumpTarget(WidgetTester tester) async {
    done = [];
    entered = exited = 0;
    errors = [];
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: DropTarget(
          onDragEntered: (_) => entered++,
          onDragExited: (_) => exited++,
          onDragDone: (d) => done.add(d.files),
          child: const SizedBox.expand(),
        ),
      ),
    );
  }

  web.File file(String name, String type) => web.File(
    [
      Uint8List.fromList([1, 2, 3]).toJS,
    ].toJS,
    name,
    web.FilePropertyBag(type: type),
  );

  Future<bool> drop(WidgetTester tester, web.DataTransfer data) async {
    web.DragEvent event(String type) => web.DragEvent(
      type,
      web.DragEventInit(
        clientX: 50,
        clientY: 50,
        bubbles: true,
        cancelable: true,
        dataTransfer: data,
      ),
    );
    web.document.body!.dispatchEvent(event('dragenter'));
    await tester.pump();
    final dropEvent = event('drop');
    web.document.body!.dispatchEvent(dropEvent);
    await tester.pump();
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump();
    return dropEvent.defaultPrevented;
  }

  // AC:RL-web-drop-and-paste/1
  for (final (name, type, value) in [
    ('текст', 'text/plain', 'привет'),
    ('ссылка', 'text/uri-list', 'https://example.invalid/'),
    ('HTML', 'text/html', '<b>x</b>'),
  ]) {
    testWidgets('бросили: $name — без ошибки, зона закрылась', (tester) async {
      await pumpTarget(tester);
      final data = web.DataTransfer()..items.add(value.toJS, type);
      final prevented = await drop(tester, data);

      expect(errors, isEmpty);
      expect(entered, 1);
      expect(exited, 1);
      expect(done, isEmpty);
      expect(prevented, isTrue, reason: 'страница не уходит по ссылке');
    });
  }

  // AC:RL-web-drop-and-paste/2
  testWidgets('картинка с сайта (строки + файл) — файл дошёл', (tester) async {
    await pumpTarget(tester);
    final data = web.DataTransfer();
    data.items
      ..add('https://example.invalid/a.png'.toJS, 'text/uri-list')
      ..add('<img>'.toJS, 'text/html')
      ..add(file('a.png', 'image/png'));
    await drop(tester, data);

    expect(errors, isEmpty);
    expect(done.single.single.name, 'a.png');
    expect(done.single.single.mimeType, 'image/png');
    final bytes = await tester.runAsync(done.single.single.readAsBytes);
    expect(bytes, [1, 2, 3]);
  });

  // AC:RL-web-drop-and-paste/3
  testWidgets('обычные файлы доходят все и один раз', (tester) async {
    await pumpTarget(tester);
    final data = web.DataTransfer();
    data.items
      ..add(file('a.txt', 'text/plain'))
      ..add(file('b.pdf', 'application/pdf'));
    await drop(tester, data);

    expect(errors, isEmpty);
    expect(done, hasLength(1));
    expect([for (final f in done.single) f.name], ['a.txt', 'b.pdf']);
  });
}
