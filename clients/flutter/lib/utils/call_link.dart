import 'package:flutter/foundation.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/journey.dart';
import 'package:liza/utils/net_error_class.dart';

/// «Ссылка на созвон» чата — room state `io.element.call_link` (`{"url": …}`;
/// `{}` — ссылку сняли). Пишет только клиент (`ChatDetailsController`).
///
/// Локальный кеш (`room.getState`) этому state не авторитет: тип не в
/// `importantStateEvents`, поэтому в partial-комнате значение приходит только
/// через `postLoad()` из БД, а потерянная локально запись (откат сервера,
/// `clearCache`, пропущенный sync) не возвращалась НИКОГДА — трубка и секция
/// «Ссылка на созвон» исчезали при живом событии на сервере.
///
/// ⚠️ В `importantStateEvents` тип НЕ вносим: постфактум-промоушен делает уже
/// записанные значения нечитаемыми (`postLoad()` важные типы исключает), то
/// есть ломает то, что работает. Трубка живёт только в открытом чате, где
/// `postLoad()` уже отработал. Тот же класс, что
/// у `McpConnections.fetch`; повторная установка ссылки тут не лечила, потому
/// что Synapse дедуплицирует PUT с тем же содержимым (событие не рождается,
/// sync ничего не присылает).
class CallLink {
  CallLink._();

  static const eventType = 'io.element.call_link';

  /// Не чаще раза в [_ttl] на `(аккаунт, комната)`, если не `force`: один GET
  /// на открытие чата, с изоляцией по аккаунтам (globalBacklog CALL-LINK).
  static const _ttl = Duration(minutes: 5);
  // При пересоздании комнаты после выхода сверка нужна заново.
  static var _checks = Expando<_Check>();

  @visibleForTesting
  static void resetChecksForTest() => _checks = Expando<_Check>();

  /// Только http(s): state может записать чужой клиент или бот, а тап по
  /// строке отдаёт ссылку в `UrlLauncher` (не-http схемы — без подтверждения).
  static String? urlOf(Room room) =>
      _normalize(room.getState(eventType)?.content['url']);

  static String? _normalize(Object? url) {
    if (url is! String) return null;
    final trimmed = url.trim();
    final scheme = Uri.tryParse(trimmed)?.scheme.toLowerCase();
    return scheme == 'http' || scheme == 'https' ? trimmed : null;
  }

  /// Сверяет локальное состояние с сервером. `true` — локальное изменилось и
  /// экрану нужна перерисовка. Сбой сети/таймаут — `false`, показанное не
  /// затирается.
  static Future<bool> sync(Room room, {bool force = false}) async {
    final last = _checks[room];
    if (last != null && last.matches(room)) {
      final pending = last.pending;
      if (pending != null) return pending;
      final at = last.checkedAt;
      if (!force && at != null && DateTime.now().difference(at) < _ttl) {
        return false;
      }
    }
    final check = _Check(room);
    _checks[room] = check;
    final request = _fetch(room, check);
    check.pending = request;
    try {
      return await request;
    } finally {
      check.pending = null;
    }
  }

  static Future<bool> _fetch(Room room, _Check check) async {
    // PUT из деталей или /sync мог заменить событие даже при том же URL.
    bool current() => identical(_checks[room], check) && check.matches(room);
    final Map<String, Object?> content;
    try {
      content = await room.client
          .getRoomStateWithKey(room.id, eventType, '')
          .timeout(const Duration(seconds: 15));
    } on MatrixException catch (e) {
      // Ответ сервера окончательный (напр. M_FORBIDDEN в превью/инвайте) —
      // до истечения TTL не переспрашиваем; сеть/таймаут ниже — повтор сразу.
      if (!current()) return false;
      check.checkedAt = DateTime.now();
      if (e.errcode != 'M_NOT_FOUND') {
        Logs().w('CallLink: не удалось прочитать состояние', e);
        Journey.record('call_link', 'probe_failed', {
          if (e.response?.statusCode case final int code) 'http_status': code,
          'err_class': netErrorClass(e),
        });
        return false;
      }
      return _apply(room, check, const {});
    } catch (e, s) {
      if (!current()) return false;
      Logs().w('CallLink: сбой запроса состояния', e, s);
      Journey.record('call_link', 'probe_failed', {
        'err_class': netErrorClass(e),
      });
      return false;
    }
    if (!current()) return false;
    check.checkedAt = DateTime.now();
    return _apply(room, check, content);
  }

  static bool _apply(Room room, _Check check, Map<String, Object?> content) {
    // Сравниваем в одной нормализации с urlOf, иначе ссылка с пробелами или
    // не-http «расходилась» бы с сервером на каждой сверке.
    final before = urlOf(room);
    final next = _normalize(content['url']);
    final outcome = before == next
        ? 'consistent'
        : before == null
        ? 'missing_local'
        : next == null
        ? 'stale_local'
        : 'mismatch';
    // Фиксируем исход сверки ДО самовосстановления (без URL и roomId).
    Journey.record('call_link', outcome);
    if (next == before) return false;
    Logs().w(
      'CallLink: локальное состояние расходилось с сервером '
      '(было ${before == null ? "пусто" : "ссылка"}, '
      'на сервере ${next == null ? "пусто" : "ссылка"}) — исправлено',
    );
    room.setState(
      StrippedStateEvent(
        type: eventType,
        content: next == null ? {} : {'url': next},
        stateKey: '',
        senderId: room.client.userID ?? '',
      ),
    );
    check.state = room.getState(eventType);
    return true;
  }
}

class _Check {
  _Check(Room room)
    : session = _session(room),
      state = room.getState(CallLink.eventType);

  static (String?, String?, bool, Membership) _session(Room room) => (
    room.client.userID,
    room.client.deviceID,
    room.client.isLogged(),
    room.membership,
  );

  final (String?, String?, bool, Membership) session;
  StrippedStateEvent? state;
  DateTime? checkedAt;
  Future<bool>? pending;

  bool matches(Room room) =>
      session == _session(room) &&
      identical(state, room.getState(CallLink.eventType));
}
