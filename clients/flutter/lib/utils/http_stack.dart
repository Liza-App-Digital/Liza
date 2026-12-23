import 'package:flutter/foundation.dart';

import 'package:matrix/matrix.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:liza/utils/platform_infos.dart';

/// Чей сетевой стек несёт HTTP-запросы приложения.
///
/// `native` — системный NSURLSession (iOS/macOS): тот же TLS-отпечаток и
/// HTTP/2, что у системных приложений. `dart` — `dart:io` HttpClient
/// (BoringSSL, HTTP/1.1).
///
/// Зачем выбор (инцидент 18.12, спека
/// docs/superpowers/specs/2026-12-21-native-http-stack-design.md): на МТС LTE
/// ~5 ч не доходило НИ одно соединение Dart-стека, а запросы того же
/// приложения через CFNetwork к тому же хосту и IP проходили за мс. IP, имя
/// хоста и ядро ОС общие — отличие только в отпечатке соединения.
enum HttpStack { native, dart }

/// Текущий стек + память «на каком стеке последний раз прошёл sync».
///
/// Живёт в статике: HTTP-клиенты пересоздаются (`_refreshHttpClients`), а
/// выбор должен это пережить. Сборщики клиентов читают [current] при каждом
/// создании, поэтому смена стека вступает в силу с ближайшего пересоздания.
abstract final class HttpStackState {
  /// `.v2`: до 22.12 стек менялся вслепую при любом простое, и в прежнем ключе
  /// мог застрять `dart`, на котором просто вернулась сеть.
  static const prefsKey = 'liza.http_stack.last_ok.v2';

  /// Аварийное отключение нативного стека на этапе сборки:
  /// `--dart-define=LIZA_HTTP_STACK=dart`.
  static const _forced = String.fromEnvironment('LIZA_HTTP_STACK');

  @visibleForTesting
  static bool? nativeSupportedOverride;

  /// Значение [nativeSupportedOverride] после [resetForTest]. Хост-тесты
  /// ставят false: TestWidgetsFlutterBinding глушит сеть только у dart:io,
  /// а NSURLSession ходил бы в настоящий DNS.
  @visibleForTesting
  static bool? testDefaultOverride;

  /// Нативный стек есть только на iOS/macOS.
  static bool get nativeSupported =>
      nativeSupportedOverride ??
      (!kIsWeb &&
          (PlatformInfos.isIOS || PlatformInfos.isMacOS) &&
          _forced != 'dart');

  static final ValueNotifier<HttpStack> notifier = ValueNotifier(
    nativeSupported ? HttpStack.native : HttpStack.dart,
  );

  static HttpStack get current => notifier.value;

  static HttpStack? _persisted;

  /// Стартовый стек = последний, на котором прошёл sync. Без записи —
  /// нативный, где он есть.
  static Future<void> load() async {
    if (!nativeSupported) {
      notifier.value = HttpStack.dart;
      return;
    }
    try {
      final prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(prefsKey);
      _persisted = HttpStack.values.where((s) => s.name == saved).firstOrNull;
      notifier.value = _persisted ?? HttpStack.native;
      Logs().i('[http-stack] старт: ${current.name} (запомнен: $saved)');
    } catch (e) {
      Logs().w('[http-stack] не прочитал выбор стека: $e');
    }
  }

  /// Sync прошёл на текущем стеке — запомнить его для следующего запуска.
  static Future<void> markWorking() async {
    if (!nativeSupported || _persisted == current) return;
    _persisted = current;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(prefsKey, current.name);
    } catch (_) {}
  }

  /// Другой стек. null — переключаться не на что.
  static HttpStack? get other {
    if (!nativeSupported) return null;
    return current == HttpStack.native ? HttpStack.dart : HttpStack.native;
  }

  /// Переключиться на другой стек. null — переключаться не на что.
  static HttpStack? toggle() {
    final next = other;
    if (next == null) return null;
    Logs().w(
      '[http-stack] sync стоит — переключаю ${current.name} → ${next.name}',
    );
    notifier.value = next;
    return next;
  }

  @visibleForTesting
  static void resetForTest() {
    nativeSupportedOverride = testDefaultOverride;
    _persisted = null;
    notifier.value = nativeSupported ? HttpStack.native : HttpStack.dart;
  }
}
