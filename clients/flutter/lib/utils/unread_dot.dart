import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:matrix/matrix.dart';

import 'package:liza/utils/chat_topology.dart';
import 'package:liza/utils/journey.dart';
import 'package:liza/utils/matrix_sdk_extensions/history_import_event.dart';
import 'package:liza/utils/media_qoe_reporter.dart';
import 'package:liza/utils/media_qoe_session.dart';
import 'package:liza/utils/news_audience.dart';
import 'package:liza/utils/read_marker_logic.dart';
import 'package:liza/utils/read_receipt_outbox.dart';
import 'package:liza/utils/unread_count_fetch.dart';
import 'package:liza/utils/unseen_messages.dart';

/// Что рисует точка/пузырь комнаты в списке чатов. Единый предикат для
/// `UnreadBubble`, фильтра «Непрочитанные» и датчика `unread_dot`: второй
/// формулы нет.
///
/// Яркий индикатор (пилюля с числом или яркая точка) — ровно комнаты, которые
/// идут в число на иконке приложения (`countsTowardAppBadge`), поэтому иконка
/// всегда равна числу ярких строк во «Все» (LABA-3009, RL-badge-equals-list).
/// Приглушённый счётчик — «есть новое без уведомления» (заглушённый чат,
/// m.notice бота): в иконку не идёт, как приглушённый счётчик в популярных
/// мессенджерах. Серверный `notificationCount` при квитанции на последнем
/// событии больше НЕ рисуется: раньше строка держала «1», которой не было на
/// иконке.
class UnreadDotState {
  const UnreadDotState({
    required this.unread,
    required this.hasNotifications,
    required this.hasNewMessages,
    required this.branch,
    this.count,
    this.exact,
    this.exactProvisional = false,
  });

  factory UnreadDotState.of(Room room) {
    final newsHiddenTail = room.hasNewsAudienceHiddenTail;
    final hasNew = room.hasUnseenMessages && !newsHiddenTail;
    // Хвост Liza News не для этого устройства исключён в самом предикате
    // иконки (`_isUnreadForBadge`) — второй фильтр здесь развёл бы строку и
    // иконку.
    // Если вручную пометили уже прочитанное, старый счётчик из sync
    // не должен снова перекрывать точку напоминания.
    final count = room.markedUnread && !hasNew && room.visibleInChatList
        ? 0
        : room.badgeRowCount;
    final resolved = hasNew ? _exactState(room) : null;
    return UnreadDotState(
      unread: count != null,
      hasNotifications: (count ?? 0) > 0,
      hasNewMessages: hasNew,
      branch: hasNew ? room.unseenBranch : 'none',
      count: count,
      exact: resolved?.count,
      exactProvisional: resolved?.provisional ?? false,
    );
  }

  /// Точное число по ленте: локальная база (актуальный или временный до 5 с
  /// снимок), иначе дочёт с сервера (просьбу о дочёте шлёт [requestExactCount]
  /// из построенной строки).
  static ({int? count, bool provisional}) _exactState(Room room) {
    final local = UnseenOrderCache.countStateFor(room);
    if (local.count != null) {
      return (count: local.count, provisional: local.provisional);
    }
    final anchors = room.unreadCountAnchors;
    final last = room.lastEvent?.eventId;
    if (anchors.isEmpty || last == null) {
      return (count: null, provisional: false);
    }
    return (
      count: UnreadCountFetch.lookupAnchors(room, anchors, last),
      provisional: false,
    );
  }

  /// Строка построена, числа нет, а локальная лента ответила «квитанции нет»
  /// (или порядок нескольких якорей неизвестен) — просим сервер.
  static void requestExactCount(Room room) {
    if (room.isHiddenChat || room.badgeRowCount == null) return;
    final local = UnseenOrderCache.countStateFor(room);
    if (!local.known || local.count != null) return;
    final anchors = room.unreadCountAnchors;
    final last = room.lastEvent?.eventId;
    if (anchors.isEmpty || last == null) return;
    UnreadCountFetch.wantAnchors(room, anchors, last);
  }

  /// Яркий индикатор: комната в числе на иконке.
  final bool unread;

  /// Яркий индикатор с числом ([count] > 0).
  final bool hasNotifications;

  /// Есть новые сообщения после своей квитанции (приглушённый счётчик, если не [unread]).
  final bool hasNewMessages;

  /// Число в пилюле: `null` — комната не в иконке.
  final int? count;

  /// Ветка `unseenWithOverlay`, давшая `hasNewMessages` (иначе `none`).
  final String branch;

  /// Видимые чужие сообщения новее своей квитанции, посчитанные по ленте;
  /// `null` — ещё не посчитано. Только для подписи: иконка и пуш-контракт
  /// живут на [count].
  final int? exact;

  /// `true`, если [exact] — временное значение в пределах 5 с пересчёта после
  /// смены хвоста. Датчик `unread_count` не засчитывает его как точный снимок.
  final bool exactProvisional;

  /// Диагностическая причина показа точки без цифры (`null`, если есть цифра
  /// или индикатора нет): отделяет приглушённые чаты и ручную пометку от
  /// ожидания точного расчёта (LABA-3366).
  String? get dotReason {
    if (!shown || displayCount != null) return null;
    if (!unread && hasNewMessages) return 'muted';
    if (unread && !hasNewMessages && (count ?? 0) == 0) return 'manual_mark';
    if (unread && !hasNotifications) return 'no_notif';
    return 'pending_exact';
  }

  bool get shown => unread || hasNewMessages;

  /// Цифра в строке. Договорённость (владелец, 21.12): 1…99 цифрой, больше —
  /// «99+», «+» ниже 99 нет; прочитано всё — цифры нет. Точное число по ленте
  /// главнее серверного: сервер не считает заглушённые чаты и боты, а в
  /// «только упоминаниях» знает лишь упоминания (Эталон 21.12: 265 открытий с
  /// «1+», (76,2), (14,172)). Пока число считается или счёт по ленте дал 0 —
  /// серверное у яркой строки, иначе точка без цифры: яркая строка без цифры
  /// хуже неточной (прод 22–23.12: точка при 2…16 непрочитанных).
  ///
  /// Число — только у яркой строки. Приглушённая (заглушённый чат, m.notice
  /// бота) показывает точку, как было до декабря: владелец 23.12 — «менять
  /// функционал не нужно было».
  int? get displayCount {
    if (!unread) return null;
    if ((exact ?? 0) > 0) return exact;
    return hasNotifications ? count : null;
  }

  String? get displayLabel => switch (displayCount) {
    null => null,
    > 99 => '99+',
    final n => '$n',
  };

  /// Что видно в строке, для датчика: число, 100 — «99+», -1 — точка, 0 — пусто.
  int get shownForSensor {
    final n = displayCount;
    if (n != null) return n > 99 ? 100 : n;
    return shown ? -1 : 0;
  }
}

/// Датчик `unread_dot`: «прочитал чат — точка в списке погасла».
///
/// Попытка — чат, открытый с точкой, где человек хоть раз видел новейшие
/// сообщения при развёрнутом окне (там же, где уходит квитанция). Через [holdMs]
/// после выхода или сворачивания смотрим на ту же точку, что рисует
/// `UnreadBubble`. Счётчик сервера > 0 — сбой, только если известно, где стоит
/// своя квитанция (`receipt`); иначе «не знаем».
/// Фонового скана нет: до 04.12 датчик мерил все комнаты и называл «залипшей»
/// правдивую точку в непрочитанных заглушённых/m.notice-чатах и скрытых Stories
/// (135 из 147 ложных `stale`). Только читает — рендер и прочтение не меняет.
abstract final class JourneyUnreadDot {
  static const holdMs = 30 * 1000;

  /// Короче — «пролистнул мимо»: квитанция ещё не успела уйти.
  static const dwellMs = 1500;

  /// Перевзвод, пока квитанция комнаты ещё в outbox (своя придёт ближайшим sync).
  static const outboxHoldMs = 10 * 1000;

  /// Сколько раз перевзводим проверку, пока приложение в фоне.
  static const maxRearms = 20;
  static const maxPending = 50;

  static final _pending = <String, _Read>{};
  static final _reported = <String>{};
  static final _clients = <String>{};

  static bool Function() inForeground = () =>
      WidgetsBinding.instance.lifecycleState == null ||
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed;
  static bool Function(Client client) reportsFor =
      MediaQoeReporter.journey.reportsFor;
  static bool Function(Client client) online = (client) =>
      client.onSyncStatus.value?.status != SyncStatus.error;

  static void attach(Client client) => _clients.add(client.clientName);

  static void detach(String clientName) {
    _clients.remove(clientName);
    _pending.removeWhere((k, v) {
      if (!k.startsWith('$clientName|')) return false;
      v.timer?.cancel();
      return true;
    });
  }

  @visibleForTesting
  static void resetForTest() {
    for (final v in _pending.values) {
      v.timer?.cancel();
    }
    _pending.clear();
    _reported.clear();
    _clients.clear();
  }

  @visibleForTesting
  static int get pendingCount => _pending.length;

  static String _key(Room room) => '${room.client.clientName}|${room.id}';

  /// Вход в чат: снимок точки до того, как чат начнёт отмечать прочитанное.
  static UnreadDotVisit enter(Room room) {
    var shown = false;
    _guard(() {
      _pending.remove(_key(room))?.timer?.cancel();
      shown = UnreadDotState.of(room).shown;
    });
    return UnreadDotVisit._(room, Journey.clock(), shown);
  }

  static void _guard(void Function() f) {
    try {
      f();
    } catch (_) {}
  }

  static void _left(UnreadDotVisit visit, bool sawNewest, String phase) {
    final room = visit.room;
    final now = Journey.clock();
    final read = sawNewest || visit.latched;
    final blockedBy = read ? null : visit._blockedBy;
    if (!visit.shownAtEntry || !(read || blockedBy != null)) return;
    if (now - visit.enteredAt < dwellMs) return;
    if (!reportsFor(room.client)) return;
    if (room.membership != Membership.join || room.isHiddenChat) return;
    final last = room.lastEvent?.eventId;
    if (last == null) return;
    final key = _key(room);
    _pending.remove(key)?.timer?.cancel();
    // Квитанция уже на последнем (дочитал на другом устройстве, ушла до
    // запрета): запрет ни на что не повлиял — исход решает обычная проверка.
    final gate = blockedBy != null && receiptAt(room) != 'last'
        ? blockedBy
        : null;
    if (gate != null) {
      // Квитанции не было — ждать нечего: точка останется, и это уже известно.
      final blocked = _Read(room, last, now, phase);
      _report(
        room,
        'read_blocked',
        UnreadDotState.of(room).branch,
        0,
        blocked,
        gate: gate,
      );
      return;
    }
    if (_pending.length >= maxPending) {
      final oldest = _pending.keys.first;
      _pending.remove(oldest)?.timer?.cancel();
    }
    final pending = _pending[key] = _Read(room, last, now, phase);
    _arm(key, pending);
  }

  static void _arm(String key, _Read read) {
    read.timer = Timer(
      const Duration(milliseconds: holdMs),
      () => _guard(() => _check(key, read)),
    );
  }

  static void _check(String key, _Read read) {
    if (!identical(_pending[key], read)) return;
    if (!inForeground()) {
      if (read.rearms++ < maxRearms) {
        _arm(key, read);
      } else {
        _pending.remove(key);
        // Не вернулся за ~10 мин: проверить не успели. Пишем, а не теряем молча,
        // иначе из выборки уходят именно долгие случаи.
        final room = read.room.client.getRoomById(read.room.id);
        if (room != null) {
          _report(
            room,
            'read_expired',
            'none',
            Journey.clock() - read.leftAt,
            read,
          );
        }
      }
      return;
    }
    final room = read.room.client.getRoomById(read.room.id);
    // Квитанция ещё в пути (досылка после возврата из фона, outbox): точка,
    // проверенная в первом кадре после resumed, давала ложный
    // read_receipt_missing. Один перевзвод — не бесконечное ожидание.
    if (room != null &&
        !read.outboxWaited &&
        ReadReceiptOutbox.instance.hasOpen(room)) {
      read.outboxWaited = true;
      read.timer = Timer(
        const Duration(milliseconds: outboxHoldMs),
        () => _guard(() => _check(key, read)),
      );
      return;
    }
    _pending.remove(key);
    if (room == null || room.membership != Membership.join) return;
    final state = UnreadDotState.of(room);
    final String outcome;
    if (room.lastEvent?.eventId != read.lastEventId || room.markedUnread) {
      outcome = 'read_superseded';
    } else if (!online(room.client)) {
      outcome = 'read_offline';
    } else if (!state.shown) {
      // Раньше счётчика: точку не видно (хвост Liza News) — человек доволен.
      outcome = 'read_cleared';
    } else if (room.lastEvent?.type == EventTypes.Encrypted) {
      outcome = 'ambiguous';
    } else if (room.notificationCount > 0 || room.highlightCount > 0) {
      outcome = switch (receiptAt(room)) {
        'last' => 'read_counter_stuck',
        'older' => 'read_receipt_missing',
        _ => 'read_server_unread',
      };
    } else {
      outcome = 'read_stuck';
    }
    _report(room, outcome, state.branch, Journey.clock() - read.leftAt, read);
  }

  /// «Видел новейшие» считается только там, где квитанция до последнего события
  /// уходит: окно развёрнуто, не тред, нет баннера, позиционирование при открытии
  /// закончено. Иначе квитанция законно молчит — и точка честно держится.
  static bool readableForDot({
    required bool positioning,
    required bool inThread,
    required bool banner,
    required ReadableForeground readable,
  }) =>
      blockedGate(
        positioning: positioning,
        inThread: inThread,
        banner: banner,
        readable: readable,
      ) ==
      null;

  /// Что запрещает квитанцию человеку внизу ленты, или null. Порядок — от
  /// временного запрета к внешнему; условия те же, что в [readableForDot].
  static String? blockedGate({
    required bool positioning,
    required bool inThread,
    required bool banner,
    required ReadableForeground readable,
  }) {
    if (positioning) return 'positioning';
    if (inThread) return 'thread';
    if (banner) return 'banner';
    if (readable != ReadableForeground.full) return 'lifecycle';
    return null;
  }

  /// Где своя квитанция относительно последнего события: `last`, `older` или
  /// `unknown` (в памяти клиента её нет). Тяжёлый `receiptState` — раз на попытку.
  @visibleForTesting
  static String receiptAt(Room room) {
    final last = room.lastEvent;
    final me = room.client.userID;
    if (last == null || me == null) return 'unknown';
    if (last.senderId == me) return 'last';
    final receipts = room.receiptState;
    final own =
        (receipts.global.latestOwnReceipt ??
                receipts.mainThread?.latestOwnReceipt)
            ?.eventId;
    if (own == null) return 'unknown';
    if (own == last.eventId) return 'last';
    return 'older';
  }

  @visibleForTesting
  static String lastType(Event? event) {
    if (event?.type != EventTypes.Message) return 'other';
    return switch (event!.messageType) {
      MessageTypes.Text || MessageTypes.Emote => 'text',
      MessageTypes.Notice => 'notice',
      MessageTypes.Image ||
      MessageTypes.Video ||
      MessageTypes.Audio ||
      MessageTypes.File => 'media',
      _ => 'other',
    };
  }

  /// Класс последнего события: у правки `last_type` = text, отличить её
  /// и импорт истории можно только по связи (Эталон UNREAD-DOT 08.12).
  @visibleForTesting
  static String lastRel(Event? event) {
    if (event?.relationshipType == RelationshipTypes.edit) return 'edit';
    if (event?.historyImport != null) return 'import';
    return 'none';
  }

  static void _report(
    Room room,
    String outcome,
    String branch,
    int waitMs,
    _Read read, {
    String? gate,
  }) {
    final dedupe = '${_key(room)}|${read.lastEventId}|$outcome';
    if (!_reported.add(dedupe)) return;
    if (_reported.length > 500) _reported.clear();
    Journey.record('unread_dot', outcome, {
      'cause':
          const {
            'unknown_coverage',
            'own_empty',
            'sdk_fallback',
            'ordinal',
          }.contains(branch)
          ? branch
          : 'other',
      'wait_ms': waitMs.clamp(0, 86400000),
      'e2ee': room.encrypted,
      'phase': read.phase,
      'notif': room.notificationCount.clamp(0, 99),
      'hl': room.highlightCount.clamp(0, 99),
      'last_type': lastType(room.lastEvent),
      'last_rel': lastRel(room.lastEvent),
      'receipt': receiptAt(room),
      'outbox': read.outboxWaited,
      'gate': ?gate,
      ...MediaQoe.tags(roomId: room.id),
    });
  }
}

/// Один заход в чат. [leave] — ровно один раз: выход (`exit`) или
/// сворачивание приложения (`bg`), что раньше.
class UnreadDotVisit {
  UnreadDotVisit._(this.room, this.enteredAt, this.shownAtEntry);
  final Room room;
  final int enteredAt;
  final bool shownAtEntry;
  bool _done = false;

  /// Человек видел новейшие сообщения там, где уходит квитанция. Прокрутка
  /// вверх не снимает: «прочитал» уже случилось.
  bool latched = false;

  /// Вызывающий проверяет те же условия, что гейт квитанции (окно развёрнуто,
  /// не тред, не баннер, не позиционирование при открытии).
  void sawNewest() => latched = true;

  String? _blockedBy;

  /// Человек внизу ленты, но квитанцию держит [gate]
  /// ([JourneyUnreadDot.blockedGate]). Важна последняя причина: временная
  /// (открытие) могла смениться постоянной (полоса).
  void sawBottom(String gate) => _blockedBy = gate;

  void leave({required bool sawNewest, String phase = 'exit'}) {
    if (_done) return;
    _done = true;
    JourneyUnreadDot._guard(
      () => JourneyUnreadDot._left(this, sawNewest, phase),
    );
  }
}

class _Read {
  _Read(this.room, this.lastEventId, this.leftAt, this.phase);
  final Room room;
  final String lastEventId;
  final int leftAt;
  final String phase;
  Timer? timer;
  int rearms = 0;

  /// Проверку откладывали из-за несошедшейся квитанции в outbox.
  bool outboxWaited = false;
}
