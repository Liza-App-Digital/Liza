import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'package:liza/utils/journey.dart';

/// iOS 26+ при сворачивании отбирает ввод у поля, а на возврате сама поднимает
/// клавиатуру; движок Flutter об этом не сообщает, и клавиатура висит без поля:
/// её не убирают ни `unfocus`, ни закрытие экрана (LABA-3273,
/// flutter/flutter#189263). Страж после возврата отдаёт ввод прежнему полю, а
/// если его не видно — убирает клавиатуру.
///
/// Удалить, когда iOS-движок нашего Flutter начнёт слать `onFocusReceived`
/// (flutter/flutter#191781): искать в `FlutterTextInputPlugin.mm`, во
/// фреймворке метод есть давно.
class OrphanKeyboardGuard with WidgetsBindingObserver {
  OrphanKeyboardGuard._();

  static OrphanKeyboardGuard? _instance;

  static const _tick = Duration(milliseconds: 100);

  /// Держится 400 мс подряд: дольше, чем клавиатура закрывается анимацией.
  static const _orphanTicks = 4;
  static const _windowTicks = 30;

  /// iOS может отобрать ввод чуть раньше, чем сообщит об уходе с экрана.
  static const _lostBeforeLeave = Duration(seconds: 1);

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
    WidgetsBinding.instance.removeObserver(guard);
    FocusManager.instance.removeListener(guard._onFocus);
    _instance = null;
  }

  // Слабая ссылка: страж не должен удерживать закрытый чат в памяти.
  WeakReference<EditableTextState>? _lastField;
  DateTime? _lostAt;

  /// Поле, у которого уход с экрана мог отобрать ввод. Держится до итога:
  /// повторный уход посреди проверки его не сбрасывает.
  WeakReference<EditableTextState>? _candidate;

  Timer? _timer;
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
    } else if (_lastField != null) {
      _lostAt ??= DateTime.now();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) {
      _timer?.cancel();
      if (state != AppLifecycleState.inactive) _leftScreen = true;
      final lostAt = _lostAt;
      if (lostAt == null ||
          DateTime.now().difference(lostAt) <= _lostBeforeLeave) {
        _candidate = _lastField ?? _candidate;
      }
      return;
    }
    _timer?.cancel();
    // Поля не было — клавиатура, если она есть, чужая (веб-страница mini App).
    if (_candidate == null) return;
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
  /// подключённым, а ввод умрёт. Порядок важен: без клиента iOS не вернёт
  /// клавиатуру сама.
  static void _detachKeyboard() {
    for (final method in ['TextInput.clearClient', 'TextInput.hide']) {
      SystemChannels.textInput.invokeMethod<void>(method).ignore();
    }
  }

  void _finish(String outcome) {
    _timer?.cancel();
    _candidate = null;
    final leftScreen = _leftScreen;
    _leftScreen = false;
    if (outcome == 'clean' && !leftScreen) return;
    Journey.record('keyboard_orphan', outcome, {
      if (outcome != 'clean') 'duration_ms': _sinceReturn.elapsedMilliseconds,
    });
  }
}
