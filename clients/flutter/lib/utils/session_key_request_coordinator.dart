import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:matrix/matrix.dart';

/// Состояние авто-запроса Megolm-ключа для одной `(account, roomId, sessionId)`.
enum SessionKeyRequestPhase { inFlight, succeeded, failed }

class _KeyRequestRecord {
  _KeyRequestRecord({
    required this.phase,
    required this.failedAttempts,
    required this.updatedAtMs,
  });

  SessionKeyRequestPhase phase;
  int failedAttempts;
  int updatedAtMs;
}

/// Координатор автоматических запросов Megolm-ключей для UTD-сообщений (P-10).
///
/// Заменяет вечный статический `Set<String>` в `message_content.dart`:
/// - изолирует ключи по аккаунту (`clientName|roomId|sessionId`),
/// - ждёт `Future` от `event.requestKey()` и ловит отказы,
/// - после ошибки допускает ограниченные повторы с экспоненциальным backoff
///   ([baseFailureBackoffMs] × 2^(failedAttempts-1), максимум [maxAttempts]),
/// - после успеха не дублирует запрос в течение [successTtlMs] и не расходует
///   лимит неудачных попыток,
/// - при переполнении [maxEntries] никогда не вытесняет `inFlight`-записи,
/// - умеет очищать состояние на logout/смене клиента и при восстановлении сессии.
class SessionKeyRequestCoordinator {
  SessionKeyRequestCoordinator({
    this.maxAttempts = 3,
    this.baseFailureBackoffMs = 30 * 1000,
    this.successTtlMs = 10 * 60 * 1000,
    this.maxEntries = 1000,
    int Function()? clock,
  }) : _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);

  static final SessionKeyRequestCoordinator instance =
      SessionKeyRequestCoordinator();

  final int maxAttempts;
  final int baseFailureBackoffMs;
  final int successTtlMs;
  final int maxEntries;
  final int Function() _clock;

  final Map<String, _KeyRequestRecord> _records = {};

  static String keyOf({
    required String clientName,
    required String roomId,
    required String sessionId,
  }) => '$clientName|$roomId|$sessionId';

  /// Возвращает `true`, если новый запрос реально запущен; `false` — пропущен
  /// (нельзя запросить, уже в полёте, ещё не истёк TTL/backoff, лимит отказов
  /// исчерпан или пул заполнен активными `inFlight`-запросами).
  bool requestIfNeeded(
    Event event, {
    @visibleForTesting Future<void> Function(Event event)? performRequest,
  }) {
    if (event.content['can_request_session'] != true) return false;
    final sessionId = event.content.tryGet<String>('session_id');
    if (sessionId == null || sessionId.isEmpty) return false;
    final clientName = event.room.client.clientName;
    final key = keyOf(
      clientName: clientName,
      roomId: event.room.id,
      sessionId: sessionId,
    );
    final now = _clock();
    final existing = _records[key];
    if (existing != null) {
      switch (existing.phase) {
        case SessionKeyRequestPhase.inFlight:
          return false;
        case SessionKeyRequestPhase.succeeded:
          if (now - existing.updatedAtMs < successTtlMs) return false;
        case SessionKeyRequestPhase.failed:
          if (existing.failedAttempts >= maxAttempts) return false;
          final shift = (existing.failedAttempts - 1).clamp(0, 6);
          final backoffMs = baseFailureBackoffMs * (1 << shift);
          if (now - existing.updatedAtMs < backoffMs) return false;
      }
    }

    if (_records.length >= maxEntries && !_records.containsKey(key)) {
      String? evictKey;
      for (final entry in _records.entries) {
        if (entry.value.phase != SessionKeyRequestPhase.inFlight) {
          evictKey = entry.key;
          break;
        }
      }
      if (evictKey == null) return false;
      _records.remove(evictKey);
    }

    final priorFailures = existing?.failedAttempts ?? 0;
    final record = _KeyRequestRecord(
      phase: SessionKeyRequestPhase.inFlight,
      failedAttempts: priorFailures,
      updatedAtMs: now,
    );
    _records[key] = record;

    Logs().d(
      '[encrypted-placeholder] auto-requestKey '
      'priorFailures=$priorFailures/$maxAttempts',
    );

    final runner = performRequest ?? ((e) => Future.sync(() => e.requestKey()));
    unawaited(
      Future<void>(() => runner(event)).then(
        (_) {
          if (identical(_records[key], record)) {
            record
              ..phase = SessionKeyRequestPhase.succeeded
              ..failedAttempts = 0
              ..updatedAtMs = _clock();
          }
        },
        onError: (Object error, StackTrace stack) {
          final failures = record.failedAttempts + 1;
          Logs().w(
            '[encrypted-placeholder] auto-requestKey failed '
            '(attempt=$failures/$maxAttempts)',
            error,
            stack,
          );
          if (identical(_records[key], record)) {
            record
              ..phase = SessionKeyRequestPhase.failed
              ..failedAttempts = failures
              ..updatedAtMs = _clock();
          }
        },
      ),
    );
    return true;
  }

  void markSessionRecovered(
    String clientName,
    String roomId,
    String sessionId,
  ) {
    _records.remove(
      keyOf(clientName: clientName, roomId: roomId, sessionId: sessionId),
    );
  }

  void clearForClient(String clientName) {
    final prefix = '$clientName|';
    _records.removeWhere((key, _) => key.startsWith(prefix));
  }

  @visibleForTesting
  SessionKeyRequestPhase? phaseOf(
    String clientName,
    String roomId,
    String sessionId,
  ) => _records[keyOf(clientName: clientName, roomId: roomId, sessionId: sessionId)]
      ?.phase;

  @visibleForTesting
  void resetForTest() => _records.clear();
}
