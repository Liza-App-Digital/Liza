import 'package:liza/utils/journey.dart';
import 'package:liza/utils/media_qoe_session.dart';
import 'package:liza/utils/read_marker_logic.dart';

/// Точки «Эталона» экранов: открытие чата (`room_open`), переход к
/// «Непрочитанному» (`unread_jump`) и открытие mini App во вкладке
/// (`miniapp_open`, режим inline). Логика выбора исхода вынесена сюда, чтобы
/// проверяться без виджетов; экраны только сообщают о событиях.

/// Тап по уведомлению → открытие чата. Комната помнится только в памяти и
/// только несколько секунд: экран чата снимает метку в initState.
abstract final class RoomOpenPushMark {
  static const ttlMs = 15000;
  static String? _roomId;
  static int _atMs = 0;

  static void mark(String roomId) {
    _roomId = roomId;
    _atMs = Journey.clock();
  }

  /// true — этот чат открыт тапом по уведомлению. Метка одноразовая.
  static bool take(String roomId) {
    final hit = _roomId == roomId && Journey.clock() - _atMs <= ttlMs;
    if (hit) _roomId = null;
    return hit;
  }
}

/// Попытка открыть чат: от initState до первого кадра с лентой.
class RoomOpenJourney {
  RoomOpenJourney({required bool fromPush, String? roomId})
    : _fromPush = fromPush,
      _tags = MediaQoe.tags(roomId: roomId),
      _attempt = Journey.start('room_open', stage: 'rooms_loading');

  final bool _fromPush;
  final Map<String, Object> _tags;
  final JourneyAttempt _attempt;

  bool get done => _attempt.done;

  void stage(String value) => _attempt.stage(value);

  /// Лента показана: [eventsShown] — видимых событий в первом кадре.
  void shown({required int eventsShown, required bool jumpToUnread}) {
    _attempt.finish(eventsShown > 0 ? 'shown' : 'empty', {
      'open_ms': _attempt.elapsedMs,
      'events_shown': eventsShown < 0 ? 0 : eventsShown,
      'jump_to_unread': jumpToUnread,
      'from_push': _fromPush,
      ..._tags,
    });
  }

  /// Чат закрыли до первого кадра. Быстрый уход — не попытка (иначе запись
  /// осталась бы открытой и при следующем старте стала abandoned_unknown);
  /// ушёл после долгого ожидания — это провал открытия глазами человека.
  void left() {
    if (_attempt.done) return;
    final ms = _attempt.elapsedMs;
    if (ms < leftAfterWaitMs) {
      _attempt.finish('left');
      return;
    }
    _attempt.finish('failed', {
      'open_ms': ms,
      'from_push': _fromPush,
      'error_kind': 'closed_waiting',
      ..._tags,
    });
  }

  static const leftAfterWaitMs = 3000;

  void failed() => _attempt.finish('failed', {
    'open_ms': _attempt.elapsedMs,
    'from_push': _fromPush,
    ..._tags,
  });
}

/// Итог выравнивания к отсечке: низ строки маркера в координатах экрана.
typedef DividerAlignment = ({double dividerBottom, double viewportHeight});

/// Исход `unread_jump`. [markerFound] — маркер нашёлся в ленте (в т.ч. после
/// догрузки истории); [alignment] null — строка так и не разложилась.
String unreadJumpOutcome({
  required bool markerFound,
  required DividerAlignment? alignment,
  int unread = 1,
}) {
  // Чат без непрочитанного отсечки не рисует — норма, а не промах: 02.12 такие
  // открытия давали 74% «плохих». Событие остаётся (знаменатель), класс нейтральный.
  if (unread <= 0) return 'no_unread';
  if (!markerFound) return 'missing';
  if (alignment == null) return 'off_screen';
  final bottom = alignment.dividerBottom;
  return bottom >= 0 && bottom <= alignment.viewportHeight
      ? 'on_screen'
      : 'off_screen';
}

/// Отклонение отсечки от целевой доли экрана, px (сервер берёт только ≥ 0).
int? unreadJumpOffsetPx(DividerAlignment? alignment) {
  if (alignment == null) return null;
  final target = alignment.viewportHeight * unreadDividerViewportFraction;
  final offset = (alignment.dividerBottom - target).abs();
  return offset.isFinite ? offset.round() : null;
}

/// Почему отсечки нет на экране: строка не нашлась среди смонтированных
/// (`row_absent` — 07.12 так выглядели ВСЕ промахи: маркер на скрытом
/// событии) или нашлась, но доводка оставила её за краем.
String? unreadJumpReason(String outcome, DividerAlignment? alignment) {
  if (outcome != 'off_screen') return null;
  return alignment == null ? 'row_absent' : 'out_of_viewport';
}

/// Чем нашли место чтения: в загруженной ленте, по границе импорта, куском
/// ленты вокруг места чтения; `fallback` — кусок не загрузился, чат снизу.
enum UnreadJumpMode { window, import, fragment, fallback }

/// [unread] — видимые чужие сообщения новее отсечки, посчитанные по ленте:
/// серверный счётчик ([unreadNc], справочно) в заглушённых чатах и чатах
/// «только упоминания» равен 0 при видимой отсечке и прятал промахи в
/// `no_unread`. Маркер не нашёлся — локально считать не по чему, берём счётчик.
void recordUnreadJump({
  required bool markerFound,
  required DividerAlignment? alignment,
  required int unread,
  int? unreadNc,
  UnreadJumpMode? mode,
}) {
  try {
    final offset = markerFound ? unreadJumpOffsetPx(alignment) : null;
    final outcome = unreadJumpOutcome(
      markerFound: markerFound,
      alignment: alignment,
      unread: unread,
    );
    Journey.record('unread_jump', outcome, {
      'unread': unread < 0 ? 0 : unread,
      'unread_nc': ?unreadNc,
      'offset_px': ?offset,
      'reason': ?unreadJumpReason(outcome, alignment),
      'mode': ?mode?.name,
    });
  } catch (_) {}
}

/// Датчик `unread_count`: число в строке списка на входе в чат против
/// непрочитанных по ленте от той же квитанции. [shown] — как
/// `UnreadDotState.shownForSensor` (100 — «99+», -1 — точка, 0 — пусто),
/// [actual] — `countUnreadAfter`, -1 — квитанции нет в загруженной ленте.
String unreadCountOutcome({required int shown, required int actual}) {
  if (actual < 0) return 'no_anchor';
  if (shown == -1) return 'dot_pending';
  final real = actual > 99 ? 100 : actual;
  if (shown == real) return 'match';
  return shown < real ? 'mismatch_low' : 'mismatch_high';
}

/// [reachesNewest] — в ленте есть новейшие сообщения. В куске вокруг места
/// чтения непрочитанных не больше настоящего: доказать можно только занижение.
void recordUnreadCount({
  required int shown,
  required int actual,
  bool reachesNewest = true,
}) {
  if (!reachesNewest && shown >= actual) actual = -1;
  // Пусто и читать нечего, или точка ручной пометки без новых — сверять нечего.
  if (shown <= 0 && actual <= 0) return;
  try {
    Journey.record(
      'unread_count',
      unreadCountOutcome(shown: shown, actual: actual),
      {
        'shown': ?(shown >= 0 ? shown : null),
        'unread_rcpt': ?(actual >= 0 ? actual : null),
        'dot': shown == -1,
      },
    );
  } catch (_) {}
}

/// Попытка открыть mini App во вкладке: от старта загрузки (или «Повторить»)
/// до ready/load_stop, ошибки, таймаута или закрытия.
class MiniAppOpenJourney {
  JourneyAttempt? _attempt;
  int? _httpStatus;

  /// Новая попытка; незакрытая прежняя считается брошенной пользователем.
  void start() {
    _attempt?.finish('canceled', _fields(null));
    _httpStatus = null;
    _attempt = Journey.start('miniapp_open');
  }

  void stage(String value) => _attempt?.stage(value);

  /// HTTP-ответ главного документа (страница с 4xx/5xx тоже «загрузится»).
  void httpStatus(int status) => _httpStatus = status;

  /// web_app_ready или load_stop.
  void loaded(int loadMs) {
    final status = _httpStatus;
    _finish(status != null && status >= 400 ? 'failed' : 'shown', loadMs);
  }

  void failed(int loadMs) => _finish('failed', loadMs);

  void timedOut(int loadMs) => _finish('blank', loadMs);

  void disposed(int loadMs) => _finish('canceled', loadMs);

  void _finish(String outcome, int loadMs) =>
      _attempt?.finish(outcome, _fields(loadMs));

  Map<String, Object> _fields(int? loadMs) => {
    'mode': 'inline',
    'load_ms': ?loadMs,
    'http_status': ?_httpStatus,
  };
}
