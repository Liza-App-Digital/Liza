import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/staged_media_sender.dart';
import 'package:liza/utils/upload_progress_tracker.dart';

/// [Client] Лизы: архив ушедших комнат в памяти, HTTP-статус в
/// [MatrixException], soft logout без refresh-токена.
///
/// Обёртка локального [PushruleEvaluator] под `content.m\.mentions.*` (MSC3873)
/// снята на С3: SDK сам раскрывает `\.` в ключах условий (`_PatternCondition`,
/// `_EventPropertyCondition`). Страж — `test/utils/outgoing_mentions_test.dart`.
class LizaClient extends Client {
  LizaClient(
    super.clientName, {
    required super.database,
    super.verificationMethods,
    super.httpClient,
    super.importantStateEvents,
    super.supportedLoginTypes,
    super.nativeImplementations,
    super.logLevel,
    super.syncFilter,
    super.defaultNetworkRequestTimeout,
    super.sendTimelineEventTimeout,
    super.customImageResizer,
    super.customVideoThumbnailGenerator,
    super.shareKeysWith,
    super.enableDehydratedDevices,
    super.onSoftLogout,
    super.convertLinebreaksInFormatting,
  }) {
    // Встроенная команда SDK `/myroomavatar` без аргумента перезаписывает
    // `m.room.member` на `avatar_url: ""`, из-за чего аватарка пользователя в
    // этой комнате пропадает для всех участников. Запрещаем пустой/не-mxc URI.
    final sdkMyRoomAvatar = commands['myroomavatar'];
    if (sdkMyRoomAvatar != null) {
      addCommand('myroomavatar', (args, stdout) async {
        final raw = args.msg.trim();
        final uri = Uri.tryParse(raw);
        if (raw.isEmpty ||
            uri == null ||
            uri.scheme != 'mxc' ||
            uri.host.isEmpty) {
          throw CommandException(
            'Укажите корректный mxc:// URI для /myroomavatar',
          );
        }
        return sdkMyRoomAvatar(args, stdout);
      });
    }
  }

  // -- Архив ушедших комнат ---------------------------------------------------
  //
  // matrix 12.0 убрал из Client кэш архива: `loadArchive()` больше его не
  // заполняет, `getRoomById` не видит ушедших, а уход по синку просто
  // выбрасывает комнату из `rooms`. У нас на старом поведении держатся
  // `/rooms/archive/:roomid` (ChatPage берёт комнату через `getRoomById`,
  // иначе уходит в ChannelPeekPage), matrix.to-ссылка на архивный чат и
  // открытый чат, из которого пользователь вышел или был исключён. Возвращаем
  // кэш здесь — так, как он работал в SDK до 12.0 (включить `includeLeave` в
  // фильтр синка нельзя: ушедшие поедут в каждый синк и в список чатов).

  final Map<String, Room> _archivedRooms = {};

  Iterable<String> get archivedRoomIds => _archivedRooms.keys;

  void forgetArchivedRoom(String roomId) => _archivedRooms.remove(roomId);

  void clearArchivesFromCache() => _archivedRooms.clear();

  @override
  Room? getRoomById(String id) => super.getRoomById(id) ?? _archivedRooms[id];

  @override
  Future<List<ArchivedRoom>> loadArchiveWithTimeline() async {
    final archive = await super.loadArchiveWithTimeline();
    _archivedRooms
      ..clear()
      ..addEntries(archive.map((a) => MapEntry(a.room.id, a.room)));
    return archive;
  }

  /// `Room.forget()` до 12.0 сам вычищал комнату из архива.
  @override
  Future<void> forgetRoom(String roomId) async {
    await super.forgetRoom(roomId);
    _archivedRooms.remove(roomId);
  }

  // Кеш `getConfig()` (изолирован по homeserver, TTL 5 мин). Транспортный
  // таймаут 10 с для `/media/.../config` обеспечивается в
  // `UploadProgressHttpClient` (не плодит FakeTimer в виджет-тестах без
  // CustomHttpClient), а `configTimeoutOverride` позволяет задавать дедлайн
  // напрямую в unit-тестах (LABA-3440 P1 / AC-43).
  static const Duration _configCacheTtl = Duration(minutes: 5);

  @visibleForTesting
  Duration? configTimeoutOverride;

  ({String homeserver, DateTime fetchedAt, MediaConfig config})?
  _cachedMediaConfig;

  @override
  Future<MediaConfig> getConfig({
    Duration cacheLifetime = const Duration(days: 3),
    bool throwOnUpdateFailure = false,
  }) async {
    final hs = homeserver?.toString() ?? '';
    final cached = _cachedMediaConfig;
    if (cached != null &&
        cached.homeserver == hs &&
        DateTime.now().difference(cached.fetchedAt) < _configCacheTtl) {
      return cached.config;
    }
    final req = super.getConfig(
      cacheLifetime: cacheLifetime,
      throwOnUpdateFailure: throwOnUpdateFailure,
    );
    final timeout = configTimeoutOverride;
    try {
      final config = timeout != null ? await req.timeout(timeout) : await req;
      _cachedMediaConfig = (
        homeserver: hs,
        fetchedAt: DateTime.now(),
        config: config,
      );
      return config;
    } on MatrixException catch (e) {
      final status = e.response?.statusCode;
      // B3 / LABA-3440: Matrix SDK внутри `uploadContent()` повторно вызывает
      // `getConfig()`. При 429, 5xx и 404 без `M_UNRECOGNIZED` лимит
      // неизвестен — возвращаем некешируемый `MediaConfig()`, чтобы не
      // блокировать рабочий `/upload`. 401/403 и прочие 4xx пробрасываем.
      final treatAsUnknownLimit =
          !throwOnUpdateFailure &&
          (status == 429 ||
              (status != null && status >= 500) ||
              (status == 404 && e.errcode != 'M_UNRECOGNIZED'));
      if (treatAsUnknownLimit) {
        Logs().v(
          '[liza-client] getConfig fallback on HTTP $status (unknown limit)',
        );
        return MediaConfig();
      }
      rethrow;
    } catch (e) {
      if (throwOnUpdateFailure) rethrow;
      // Таймаут или сетевой сбой `/media/.../config` без кеша: возвращаем
      // пустой `MediaConfig()` (`mUploadSize == null`), не кешируя его —
      // отправка 146 МБ файла не блокируется искусственным порогом, а реальный
      // серверный лимит при необходимости вернёт HTTP 413 (LABA-3440 AC-43).
      Logs().v(
        '[liza-client] getConfig fallback (unknown limit): ${e.runtimeType}',
      );
      return MediaConfig();
    }
  }

  @override
  Future<void> handleSync(SyncUpdate sync, {Direction? direction}) async {
    final update = sync.rooms;
    final joined = update?.join;
    final syncedOwnEvents = <({String roomId, String txid, String eventId})>[];
    if (joined != null && joined.isNotEmpty) {
      for (final entry in joined.entries) {
        final roomId = entry.key;
        final events = entry.value.timeline?.events;
        if (events == null || events.isEmpty) continue;
        // 1. Блокируем воскрешение отменённого placeholder через fake sync
        // SDK с `EventStatus.error` (LABA-3440 P0-1 / AC-37, AC-38).
        events.removeWhere((ev) {
          final statusVal = ev.unsigned?[messageSendingStatusKey];
          final txid = ev.unsigned?['transaction_id'] as String? ?? ev.eventId;
          final isFakeError =
              statusVal == EventStatus.error.intValue && ev.eventId == txid;
          return isFakeError && isSendCanceled(txid);
        });
        // 2. Регистрируем реальные серверные события с `transaction_id` ДО и
        // независимо от момента отмены (двусторонняя сверка PUT, AC-45).
        for (final ev in events) {
          final txid = ev.unsigned?['transaction_id'];
          if (txid is String &&
              txid.isNotEmpty &&
              ev.eventId.isNotEmpty &&
              ev.eventId != txid &&
              ev.senderId == userID) {
            syncedOwnEvents.add((
              roomId: roomId,
              txid: txid,
              eventId: ev.eventId,
            ));
          }
        }
      }
    }
    final leaving = <Room>[
      if (syncFilter.room?.includeLeave != true)
        for (final id in update?.leave?.keys ?? const <String>[])
          ?super.getRoomById(id),
    ];
    await super.handleSync(sync, direction: direction);
    for (final id in [...?update?.join?.keys, ...?update?.invite?.keys]) {
      _archivedRooms.remove(id);
    }
    for (final room in leaving) {
      if (super.getRoomById(room.id) != null) continue;
      // SDK выкинул комнату из `rooms`, не сменив ей membership.
      room.membership = Membership.leave;
      _archivedRooms[room.id] = room;
    }
    for (final synced in syncedOwnEvents) {
      CanceledPutReconciler.instance.onServerSyncEvent(
        client: this,
        roomId: synced.roomId,
        txid: synced.txid,
        eventId: synced.eventId,
      );
    }
  }

  /// HTTP-статус на [MatrixException].
  ///
  /// matrix 4.1 превращал в `MatrixException` только 4xx, а 5xx — в
  /// безликое `Exception('http error response')`, и код считал её временной.
  /// С 8.x любой ответ с `errcode` (Synapse отдаёт JSON и на 500) становится
  /// `MatrixException.fromJson` без `response`: статуса нет, 500 неотличим от
  /// 403, и повтор квитанции (`chat.dart`, `e.response?.statusCode`) решал, что
  /// ошибка постоянная. Возвращаем статус в исключение, тип не меняем.
  @override
  Never unexpectedResponse(http.BaseResponse response, Uint8List body) {
    try {
      super.unexpectedResponse(response, body);
    } on MatrixException catch (e) {
      e.response ??= http.Response.bytes(
        body,
        response.statusCode,
        headers: response.headers,
        request: response.request,
      );
      rethrow;
    }
  }

  /// Soft logout без refresh-токена (вход Лизы через auth-proxy их не просит).
  ///
  /// matrix 4.1 на `M_UNKNOWN_TOKEN` + `soft_logout: true` без `onSoftLogout`
  /// звал `logout()` → экран входа. С 6.2 SDK вместо этого зовёт
  /// `refreshAccessToken()`, а тот без refresh-токена бросает обычный
  /// `Exception` — ветка «Try again»: клиент молча висит в `softLoggedOut`, синк
  /// крутится с мёртвым токеном. `MatrixException` переводит SDK в его же ветку
  /// `clear()` — итог как на 4.1. Страж: `test/utils/soft_logout_test.dart`.
  @override
  Future<void> refreshAccessToken({
    Duration? customRefreshTokenLifetime,
  }) async {
    final stored = await database.getClient(clientName);
    if (stored?.tryGet<String>('refresh_token') == null) {
      throw MatrixException.fromJson({
        'errcode': 'M_UNKNOWN_TOKEN',
        'error': 'Soft logout without refresh token',
        'soft_logout': true,
      });
    }
    return super.refreshAccessToken(
      // ignore: deprecated_member_use
      customRefreshTokenLifetime: customRefreshTokenLifetime,
    );
  }
}
