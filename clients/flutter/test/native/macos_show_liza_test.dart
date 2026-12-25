// ledger:RL-macos-show-liza
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('Window → Show Liza возвращает то же окно AppKit', () async {
    const runner = 'macos/Runner';
    final temp = Directory.systemTemp.createTempSync('liza-menu-');
    addTearDown(() => temp.deleteSync(recursive: true));

    Future<void> run(String command, List<String> args) async {
      final result = await Process.run(command, args);
      expect(
        result.exitCode,
        0,
        reason: '$command\n${result.stdout}\n${result.stderr}',
      );
    }

    // Исполняем методы раннера без запуска Flutter, плагинов и профиля пользователя.
    String method(String file, String signature) {
      final source = File('$runner/$file.swift').readAsStringSync();
      final start = source.indexOf('  $signature');
      expect(start, isNonNegative);
      return source.substring(start, source.indexOf('\n  }', start) + 4);
    }

    final nib = '${temp.path}/MainMenu.nib';
    await run('ibtool', [
      '--module',
      'Runner',
      '--compile',
      nib,
      '$runner/Base.lproj/MainMenu.xib',
    ]);
    final source = File('${temp.path}/main.swift');
    source.writeAsStringSync('''
import Cocoa

class AppDelegate: NSObject, NSApplicationDelegate {
  @IBOutlet weak var applicationMenu: NSMenu?
  @IBOutlet weak var mainFlutterWindow: NSWindow?
${method('AppDelegate', '@IBAction func showLiza(')}
${method('AppDelegate', 'private func bringWindowToFront(')}
}

class MainFlutterWindow: NSWindow {
  // У тестового процесса нет своего значка в Dock. Проверяем вызов AppKit.
  var simulateMiniaturized = false
  override var isMiniaturized: Bool { simulateMiniaturized || super.isMiniaturized }
  override func deminiaturize(_ sender: Any?) {
    if simulateMiniaturized { simulateMiniaturized = false }
    else { super.deminiaturize(sender) }
  }

${method('MainFlutterWindow', 'override func close()')}
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let nib = NSNib(nibNamed: "MainMenu", bundle: .main)!
var objects: NSArray?
precondition(nib.instantiate(withOwner: app, topLevelObjects: &objects))
let delegate = app.delegate as! AppDelegate
let main = delegate.mainFlutterWindow as! MainFlutterWindow
let menu = app.windowsMenu!
let item = menu.items.first!
precondition(item.title == "Show Liza" && item.target === delegate)
func show() {
  menu.update()
  precondition(item.isEnabled)
  menu.performActionForItem(at: menu.index(of: item))
  precondition(main.isVisible && !main.isMiniaturized)
  precondition(app.windows.filter { window in window is MainFlutterWindow }.count == 1)
}

// AC:RL-macos-show-liza/1
main.makeKeyAndOrderFront(nil)
main.performClose(nil)
precondition(!main.isVisible)
show()
show()

// AC:RL-macos-show-liza/2
main.simulateMiniaturized = true
show()
precondition(!main.simulateMiniaturized)

// AC:RL-macos-show-liza/3
let other = NSWindow(contentRect: main.frame, styleMask: [.titled],
                     backing: .buffered, defer: false)
main.close()
other.makeKeyAndOrderFront(nil)
precondition(!main.isVisible && other.isVisible)
show()
precondition(other.isVisible)
''');
    final binary = '${temp.path}/menu-test';
    await run('swiftc', ['-module-name', 'Runner', source.path, '-o', binary]);
    await run(binary, []);
  }, skip: !Platform.isMacOS);
}
