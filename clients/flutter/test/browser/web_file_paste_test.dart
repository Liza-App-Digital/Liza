// ledger:RL-web-drop-and-paste
@TestOn('browser')
library;

import 'dart:js_interop';
import 'dart:typed_data';

import 'package:cross_file/cross_file.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:web/web.dart' as web;

import 'package:liza/utils/web_file_paste.dart';

void main() {
  late List<List<XFile>> pasted;
  late void Function() cancel;
  var enabled = true;

  setUp(() {
    pasted = [];
    enabled = true;
    cancel = listenWebFilePaste(enabled: () => enabled, onFiles: pasted.add);
  });
  tearDown(() => cancel());

  web.File file(String name, String type) => web.File(
    [
      Uint8List.fromList([1, 2, 3]).toJS,
    ].toJS,
    name,
    web.FilePropertyBag(type: type),
  );

  /// true — страница забрала вставку себе, браузер текст не вставит.
  bool paste({String? text, List<web.File> files = const []}) {
    final data = web.DataTransfer();
    if (text != null) data.items.add(text.toJS, 'text/plain');
    for (final f in files) {
      data.items.add(f);
    }
    final event = web.ClipboardEvent(
      'paste',
      web.ClipboardEventInit(
        bubbles: true,
        cancelable: true,
        clipboardData: data,
      ),
    );
    web.document.body!.dispatchEvent(event);
    return event.defaultPrevented;
  }

  // AC:RL-web-drop-and-paste/4
  test('текст вставляет браузер, мы не вмешиваемся', () {
    expect(paste(text: 'привет'), isFalse);
    expect(pasted, isEmpty);
  });

  // AC:RL-web-drop-and-paste/5
  test('картинка и несколько файлов уходят одним списком', () async {
    expect(paste(files: [file('image.png', 'image/png')]), isTrue);
    expect(pasted.single.single.name, 'image.png');
    expect(pasted.single.single.mimeType, 'image/png');
    expect(await pasted.single.single.readAsBytes(), [1, 2, 3]);

    paste(
      files: [file('a.txt', 'text/plain'), file('b.pdf', 'application/pdf')],
    );
    expect([for (final f in pasted.last) f.name], ['a.txt', 'b.pdf']);
  });

  // AC:RL-web-drop-and-paste/6
  test('ссылка рядом с картинкой — вставляется текстом', () {
    final prevented = paste(
      text: 'https://example.invalid/a.png',
      files: [file('a.png', 'image/png')],
    );
    expect(prevented, isFalse);
    expect(pasted, isEmpty);
  });

  // AC:RL-web-drop-and-paste/7
  test('поле не в фокусе или чат закрыт — не вмешиваемся', () {
    enabled = false;
    expect(paste(files: [file('a.png', 'image/png')]), isFalse);
    enabled = true;
    cancel();
    expect(paste(files: [file('a.png', 'image/png')]), isFalse);
    expect(pasted, isEmpty);
  });
}
