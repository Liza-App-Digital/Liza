import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'package:liza/utils/journey.dart';

/// iOS 26+ может оставить клавиатуру на экране без активного поля ввода:
/// 1) при сворачивании отбирает ввод у поля, а на возврате сама поднимает
///    клавиатуру — движок Flutter 3.47.9 об этом молчит (flutter/flutter#189263);
/// 2) при закрытии чата (выход в список чатов), системных оверлеях (вставка,
///    скриншот) или открытии поповеров `FlutterTextInputView` может остаться
///    `firstResponder` без живого `EditableText` в Dart.
///
/// Страж:
/// - после возврата из фона отдаёт ввод прежнему видимому полю через
///   `onFocusReceived()`, а если поля не видно — убирает клавиатуру;
/// - в любой момент (при смене фокуса/метрик), если клавиатура держится без
///   живого поля ≥400 мс, спрашивает нативный `liza/keyboard_guard`: если
///   `firstResponder` — именно `FlutterTextInputView` (не `WKWebView` mini App),
///   принудительно снимает его и скрывает клавиатуру.
///
/// Удалить ветку возврата из фона, когда iOS-движок нашего Flutter начнёт слать
/// `onFocusReceived` (flutter/flutter#191781): искать в `FlutterTextInputPlugin.mm`.
class OrphanKeyboardGuard with WidgetsBindingObserver {
  OrphanKeyboardGuard._();

  static OrphanKeyboardGuard? _instance;

  static const MethodChannel _nativeChannel = MethodChannel(
    'liza/keyboard_guard',
  );

  static const _tick = Duration(milliseconds: 100);

  /// Держится 400 мс подряд: дольше, чем клавиатура закрывается анимацией
  /// или фокус переходит между двумя полями ввода.
  static const _orphanTicks = 4;
  static const _windowTicks = 30;

  /// iOS может отобрать ввод чуть раньше, чем сообщит об уходе с экрана.
  static const _lostBeforeLeave = Duration(seconds: 1);

  /// Нативная проверка «сейчас firstResponder — FlutterTextInputView (не WebView)».
  /// Подменяется в host-тестах.
  @visibleForTesting
  static Future<bool> Function() nativeIsFlutterTextInputFirstResponder =
      _defaultIsFlutterFirstResponder;

  /// Нативное снятие осиротевшего `FlutterTextInputView`. Подменяется в тестах.
  @visibleForTesting
  static Future<bool> Function() nativeDismissFlutterKeyboard =
      _defaultDismissFlutterKeyboard;

  static Future<bool> _defaultIsFlutterFirstResponder() async {
    try {
      final result = await _nativeChannel.invokeMethod<bool>(
        'isFlutterTextInputFirstResponder',
      );
      return result == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static Future<bool> _defaultDismissFlutterKeyboard() async {
    try {
      final result = await _nativeChannel.invokeMethod<bool>(
        'dismissFlutterKeyboard',
      );
      return result == true;
    } on PlatformException {
      return false;
    } on MissingPluginException {
      return false;
    }
  }

  static void install() {
    if (_instance != null) return;
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return;
    final guard = _instance = OrphanKeyboardGuard._();
    WidgetsBinding.instance.addObserver(guard);
    FocusManager.instance.addListener(guard._onFocus);
    guard._onFocus();
  }

  @visibleForTesting
  static void uninstallForTest() {
    final guard = _instance;
    if (guard == null) return;
    guard._timer?.cancel();
    guard._orphanWatchTimer?.cancel();
    WidgetsBinding.instance.removeObserver(guard);
    FocusManager.instance.removeListener(guard._onFocus);
    nativeIsFlutterTextInputFirstResponder = _defaultIsFlutterFirstResponder;
    nativeDismissFlutterKeyboard = _defaultDismissFlutterKeyboard;
    _instance = null;
  }

  // Слабая ссылка: страж не должен удерживать закрытый чат в памяти.
  WeakReference<EditableTextState>? _lastField;
  DateTime? _lostAt;

  /// Поле, у которого уход с экрана мог отобрать ввод. Держится до итога:
  /// повторный уход посреди проверки его не сбрасывает.
  WeakReference<EditableTextState>? _candidate;

  Timer? _timer;
  Timer? _orphanWatchTimer;
  int _orphanWatchStreak = 0;
  bool _orphanDismissing = false;
  final _sinceReturn = Stopwatch();
  int _ticks = 0;
  int _streak = 0;
  bool _restoring = false;

  /// Лиза действительно сворачивалась, а не только потеряла активность (пункт
  /// управления, системный диалог): иначе `clean` выберет лимит событий.
  bool _leftScreen = false;

  /// Поле, куда сейчас попадает ввод. `readOnly` (выделяемый текст) соединения
  /// с клавиатурой не открывает.
  static EditableTextState? get _liveField {
    final field = FocusManager.instance.primaryFocus?.context
        ?.findAncestorStateOfType<EditableTextState>();
    return field == null || field.widget.readOnly ? null : field;
  }

  static bool get _keyboardUp => WidgetsBinding
      .instance
      .platformDispatcher
      .views
      .any((view) => view.viewInsets.bottom > 0);

  void _onFocus() {
    final field = _liveField;
    if (field != null) {
      _lastField = WeakReference(field);
      _lostAt = null;
      _stopOrphanWatch();
    } else {
      if (_lastField != null) {
        _lostAt ??= DateTime.now();
      }
      _maybeStartOrphanWatch();
    }
  }

  @override
  void didChangeMetrics() {
    if (_liveField == null && _keyboardUp) {
      _maybeStartOrphanWatch();
    } else if (!_keyboardUp) {
      _stopOrphanWatch();
    }
  }

  void _stopOrphanWatch() {
    _orphanWatchTimer?.cancel();
    _orphanWatchTimer = null;
    _orphanWatchStreak = 0;
  }

  /// Следит за осиротевшей клавиатурой вне 3-секундного окна возврата из фона
  /// (выход из чата в список чатов, открытие поповера/меню, системные баннеры).
  /// Перед снятием всегда сверяется с нативным `firstResponder`, поэтому ввод
  /// внутри `WKWebView` mini App никогда не затрагивается.
  void _maybeStartOrphanWatch() {
    if (_timer != null || _orphanWatchTimer != null || _orphanDismissing) {
      return;
    }
    if (_liveField != null || !_keyboardUp) return;
    // Если дерево виджетов приложения разобрано (нет смонтированного
    // WidgetsApp — например, при teardown теста через `runApp(Container())`),
    // таймер не заводим.
    final primaryContext = FocusManager.instance.primaryFocus?.context;
    if (primaryContext == null ||
        !primaryContext.mounted ||
        primaryContext.findAncestorWidgetOfExactType<WidgetsApp>() == null) {
      return;
    }
    _orphanWatchStreak = 0;
    _orphanWatchTimer = Timer.periodic(_tick, (_) => _checkOrphanWatch());
  }

  void _checkOrphanWatch() {
    if (_timer != null || _liveField != null || !_keyboardUp) {
      _stopOrphanWatch();
      return;
    }
    _orphanWatchStreak++;
    if (_orphanWatchStreak < _orphanTicks) return;
    _stopOrphanWatch();
    unawaited(_verifyAndDismissOrphan());
  }

  Future<void> _verifyAndDismissOrphan() async {
    if (_orphanDismissing || _timer != null) return;
    _orphanDismissing = true;
    try {
      final isFlutter = await nativeIsFlutterTextInputFirstResponder();
      if (!isFlutter || _liveField != null || !_keyboardUp || _timer != null) {
        return;
      }
      final sw = Stopwatch()..start();
      _detachKeyboard();
      await Future<void>.delayed(const Duration(seconds: 1));
      sw.stop();
      if (_instance != this) return;
      final outcome = _keyboardUp && _liveField == null ? 'stuck' : 'hidden';
      Journey.record('keyboard_orphan', outcome, {
        'duration_ms': sw.elapsedMilliseconds,
      });
    } finally {
      _orphanDismissing = false;
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _timer?.cancel();
      _timer = null;
      _stopOrphanWatch();
      if (state != AppLifecycleState.inactive) _leftScreen = true;
      final lostAt = _lostAt;
      if (lostAt == null ||
          DateTime.now().difference(lostAt) <= _lostBeforeLeave) {
        _candidate = _lastField ?? _candidate;
      }
      return;
    }
    _timer?.cancel();
    _timer = null;
    _stopOrphanWatch();
    // Поля не было — проверим через нативный watcher (не трогает mini App).
    if (_candidate == null) {
      _maybeStartOrphanWatch();
      return;
    }
    _ticks = 0;
    _streak = 0;
    _restoring = false;
    _sinceReturn
      ..reset()
      ..start();
    _timer = Timer.periodic(_tick, (_) => _check());
  }

  void _check() {
    _ticks++;
    if (_liveField != null) {
      _streak = 0;
      if (_restoring) return _finish('restored');
      if (_ticks >= _windowTicks) _finish('clean');
      return;
    }
    _streak = _keyboardUp ? _streak + 1 : 0;
    if (_streak >= _orphanTicks) {
      final field = _candidate?.target;
      if (!_restoring &&
          field != null &&
          _isOnScreen(field) &&
          field.onFocusReceived()) {
        _restoring = true;
        _streak = 0;
        return;
      }
      _detachKeyboard();
      _sinceReturn.stop();
      _timer?.cancel();
      _timer = Timer(
        const Duration(seconds: 1),
        () => _finish(_keyboardUp && _liveField == null ? 'stuck' : 'hidden'),
      );
      return;
    }
    if (_ticks >= _windowTicks && _streak == 0) {
      // Поле потеряло ввод, но клавиатуры ещё нет: отвязываем, чтобы iOS не
      // подняла её позже.
      _detachKeyboard();
      _finish('clean');
    }
  }

  /// Видно ли поле человеку: замок, окно mini App и диалоги перекрывают его, не
  /// меняя маршрут чата.
  static bool _isOnScreen(EditableTextState field) {
    if (!field.mounted) return false;
    final box = field.renderEditable;
    if (!box.attached || !box.hasSize) return false;
    final result = HitTestResult();
    WidgetsBinding.instance.hitTestInView(
      result,
      box.localToGlobal(box.size.center(Offset.zero)),
      View.of(field.context).viewId,
    );
    return result.path.any((entry) => entry.target == box);
  }

  /// Только когда живого поля нет: иначе фреймворк продолжит считать себя
  /// подключённым, а ввод умрёт. Порядок важен: сначала отвязываем клиент в
  /// движке, скрываем клавиатуру, а затем нативно снимаем `FlutterTextInputView`
  /// (на случай, если firstResponder — не `_activeView`).
  static void _detachKeyboard() {
    for (final method in ['TextInput.clearClient', 'TextInput.hide']) {
      SystemChannels.textInput.invokeMethod<void>(method).ignore();
    }
    unawaited(nativeDismissFlutterKeyboard());
  }

  void _finish(String outcome) {
    _timer?.cancel();
    _timer = null;
    _candidate = null;
    final leftScreen = _leftScreen;
    _leftScreen = false;
    if (outcome == 'clean' && !leftScreen) return;
    Journey.record('keyboard_orphan', outcome, {
      if (outcome != 'clean') 'duration_ms': _sinceReturn.elapsedMilliseconds,
    });
  }
}
