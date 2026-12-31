import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' show ClientException;
import 'package:matrix/matrix.dart';
import 'package:mime/mime.dart';

import 'package:liza/utils/monitoring.dart';
import 'package:liza/utils/mxc_uri_validator.dart';
import 'package:liza/utils/pending_media_ledger.dart';
import 'package:liza/utils/upload_progress_tracker.dart';
import 'package:liza/utils/upload_stall_guard.dart';

/// Метка эксклюзивно запечатанных неизменяемых буферов (созданных через
/// [sealOwnedMediaBytes] или защитную копию в [_takeImmutableSnapshot]):
/// гарантирует отсутствие внешних мутабельных ссылок на `ByteBuffer`
/// (LABA-3440 P0-2 / AC-40).
final Expando<bool> _exclusivelySealedViews = Expando<bool>(
  'lizaExclusivelySealedMediaBytes',
);

/// Внутренняя карта `UnmodifiableUint8ListView → исходный NativeUint8List`
/// только для zero-copy передачи в `XMLHttpRequest.send(native.toJS)` на Web
/// (в dart2js/DDC `_UnmodifiableUint8ListView.toJS` бросает `TypeError`,
/// поймано реальным Chrome-тестом AC-44).
final Expando<Uint8List> _nativeBackingForWebXhr = Expando<Uint8List>(
  'lizaNativeBackingForWebXhr',
);

/// Оборачивает свежесозданный буфер байтов (которым никто кроме отправителя
/// не владеет, например сразу после `XFile.readAsBytes()`) в неизменяемое
/// представление `Uint8List.asUnmodifiableView()` без копирования памяти.
///
/// Любая попытка изменить байты бросает `UnsupportedError`, что гарантирует
/// неизменяемость буфера на всём жизненном цикле `PendingUploadDraft` при
/// 0 байт доп. памяти и 0 мс CPU на 49–146 МБ видео (LABA-3440 P0-2).
Uint8List sealOwnedMediaBytes(Uint8List bytes) {
  if (_exclusivelySealedViews[bytes] == true) return bytes;
  final view = bytes.asUnmodifiableView();
  _exclusivelySealedViews[view] = true;
  _nativeBackingForWebXhr[view] = bytes;
  return view;
}

/// Zero-copy извлечение `NativeUint8List` для `XMLHttpRequest.send` на Web.
Uint8List unwrapBytesForWebXhr(Uint8List bytes) =>
    _nativeBackingForWebXhr[bytes] ?? bytes;

/// Создаёт гарантированно неизменяемый снимок байтов:
/// - для эксклюзивно запечатанного через [sealOwnedMediaBytes] — 0 копий;
/// - для внешнего (возможно мутабельного) `Uint8List` — делает эксклюзивную
///   защитную копию и запечатывает её, исключая мутацию между проверкой и
///   чтением (AC-40).
Uint8List _takeImmutableSnapshot(Uint8List bytes) {
  if (_exclusivelySealedViews[bytes] == true) return bytes;
  final rawCopy = Uint8List.fromList(bytes);
  final copy = rawCopy.asUnmodifiableView();
  _exclusivelySealedViews[copy] = true;
  _nativeBackingForWebXhr[copy] = rawCopy;
  return copy;
}

bool _bytesEqual(Uint8List a, Uint8List b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// Исключение исчерпания бюджета фактических `POST /upload` за пользовательскую
/// сессию отправки одного `txid` (LABA-3440 AC-46).
class UploadPostBudgetExceededException implements Exception {
  const UploadPostBudgetExceededException(this.role, this.limit);

  final UploadMediaRole role;
  final int limit;

  @override
  String toString() =>
      'UploadPostBudgetExceededException(${role.name}, limit=$limit)';
}

/// Единый бюджет фактических `POST /upload` на пользовательскую сессию отправки
/// одного `txid` (включая авто-ретраи, 429-повторы и раунды reconnect):
/// максимум 5 POST оригинала и 3 POST превью (AC-46).
class UploadPostBudget {
  UploadPostBudget._();

  static const int maxMainPosts = 5;
  static const int maxThumbnailPosts = 3;

  static final Map<String, ({int main, int thumbnail})> _counts = {};

  static String _key(String clientName, String roomId, String txid) =>
      '$clientName|$roomId|$txid';

  /// Сбросить счётчик для новой пользовательской сессии (первая отправка или
  /// явный ручной повтор ↻).
  static void resetSession(String clientName, String roomId, String txid) {
    _counts.remove(_key(clientName, roomId, txid));
  }

  /// Совместная проверка лимита и резервирование попытки непосредственно
  /// перед физическим POST (P1 / AC-46).
  static bool tryReserve(
    String clientName,
    String roomId,
    String txid,
    UploadMediaRole role,
  ) {
    final key = _key(clientName, roomId, txid);
    final cur = _counts[key] ?? (main: 0, thumbnail: 0);
    if (role == UploadMediaRole.main) {
      if (cur.main >= maxMainPosts) return false;
      _counts[key] = (main: cur.main + 1, thumbnail: cur.thumbnail);
      return true;
    } else {
      if (cur.thumbnail >= maxThumbnailPosts) return false;
      _counts[key] = (main: cur.main, thumbnail: cur.thumbnail + 1);
      return true;
    }
  }

  static ({int main, int thumbnail}) countsFor(
    String clientName,
    String roomId,
    String txid,
  ) => _counts[_key(clientName, roomId, txid)] ?? (main: 0, thumbnail: 0);

  @visibleForTesting
  static void resetForTest() => _counts.clear();
}

/// Ключ изоляции черновика по клиенту, комнате и `txid`.
class DraftKey {
  const DraftKey(this.clientName, this.roomId, this.txid);

  final String clientName;
  final String roomId;
  final String txid;

  @override
  bool operator ==(Object other) =>
      other is DraftKey &&
      other.clientName == clientName &&
      other.roomId == roomId &&
      other.txid == txid;

  @override
  int get hashCode => Object.hash(clientName, roomId, txid);
}

/// Черновик подготовленной и частично загруженной отправки медиа в RAM.
///
/// Хранит неизменяемый снимок исходных байтов, однократно созданные E2EE-ключи
/// (`EncryptedFile`), подтверждённые `mainMxc` и `thumbnailMxc`. Шифротекст
/// (`pendingEncryptedFileBytes`) сбрасывается сразу после подтверждения
/// `mainMxc`, чтобы не удерживать лишние 49–146 МБ в RAM Web (LABA-3440).
class PendingUploadDraft {
  PendingUploadDraft({
    required this.key,
    required this.ownedFileBytes,
    required this.fileName,
    required this.mimeType,
    required this.encrypted,
    required this.ownedThumbnailBytes,
    required this.thumbnailName,
    required this.thumbnailMimeType,
  }) : instanceToken = Object();

  final DraftKey key;
  final Object instanceToken;

  /// Гарантированно неизменяемый снимок байтов основного файла.
  final Uint8List ownedFileBytes;
  final String fileName;
  final String mimeType;
  final bool encrypted;

  /// Гарантированно неизменяемый снимок байтов превью (если есть).
  Uint8List? ownedThumbnailBytes;
  String? thumbnailName;
  String? thumbnailMimeType;

  EncryptedFile? encryptedFile;
  Uint8List? pendingEncryptedFileBytes;
  Uri? mainMxc;

  EncryptedFile? encryptedThumbnail;
  Uint8List? pendingEncryptedThumbnailBytes;
  Uri? thumbnailMxc;

  void releaseHeavyBuffers() {
    pendingEncryptedFileBytes = null;
    pendingEncryptedThumbnailBytes = null;
    encryptedFile?.data = Uint8List(0);
    encryptedThumbnail?.data = Uint8List(0);
  }
}

/// Реестр черновиков `PendingUploadDraft` с жёстким разделением:
/// - **write-guard** (`_canMutate`): запрещает любую запись после отмены или
///   устаревшей попыткой A после старта B (AC-41, AC-42);
/// - **атомарная отмена** (`detachForCancel`): синхронно до первого `await`
///   удаляет черновик и сбрасывает ссылки на тяжёлые буферы (P0-3).
class PendingUploadDraftStore {
  PendingUploadDraftStore._();

  static final PendingUploadDraftStore instance = PendingUploadDraftStore._();

  static const int _maxDrafts = 64;
  final Map<DraftKey, PendingUploadDraft> _drafts = {};

  /// Получить существующий черновик, если содержимое 100% совпадает, либо
  /// создать новый. При любом расхождении байтов, имени, MIME или режима
  /// шифрования старый черновик инвалидируется полностью (AC-40).
  ///
  /// Если изменилось только превью (байты или `thumbnailMimeType`), сохраняет
  /// подтверждённый `mainMxc` основного файла, инвалидируя только превью.
  PendingUploadDraft acquireOrCreate({
    required String clientName,
    required String roomId,
    required String txid,
    required MatrixFile file,
    required bool encrypted,
    MatrixImageFile? thumbnail,
  }) {
    final key = DraftKey(clientName, roomId, txid);
    final existing = _drafts[key];
    if (existing != null) {
      final sameMain =
          existing.encrypted == encrypted &&
          existing.fileName == file.name &&
          existing.mimeType == file.mimeType &&
          _bytesEqual(existing.ownedFileBytes, file.bytes);
      if (sameMain) {
        final sameThumb = _sameThumbnail(existing, thumbnail);
        if (!sameThumb) {
          existing
            ..ownedThumbnailBytes = thumbnail == null
                ? null
                : _takeImmutableSnapshot(thumbnail.bytes)
            ..thumbnailName = thumbnail?.name
            ..thumbnailMimeType = thumbnail?.mimeType
            ..encryptedThumbnail = null
            ..pendingEncryptedThumbnailBytes = null
            ..thumbnailMxc = null;
        }
        return existing;
      }
      existing.releaseHeavyBuffers();
      _drafts.remove(key);
    }

    final draft = PendingUploadDraft(
      key: key,
      ownedFileBytes: _takeImmutableSnapshot(file.bytes),
      fileName: file.name,
      mimeType: file.mimeType,
      encrypted: encrypted,
      ownedThumbnailBytes: thumbnail == null
          ? null
          : _takeImmutableSnapshot(thumbnail.bytes),
      thumbnailName: thumbnail?.name,
      thumbnailMimeType: thumbnail?.mimeType,
    );
    _drafts[key] = draft;
    while (_drafts.length > _maxDrafts) {
      final oldestKey = _drafts.keys.first;
      _drafts.remove(oldestKey)?.releaseHeavyBuffers();
    }
    return draft;
  }

  static bool _sameThumbnail(
    PendingUploadDraft draft,
    MatrixImageFile? thumbnail,
  ) {
    final existingBytes = draft.ownedThumbnailBytes;
    if (existingBytes == null && thumbnail == null) return true;
    if (existingBytes == null || thumbnail == null) return false;
    return draft.thumbnailMimeType == thumbnail.mimeType &&
        draft.thumbnailName == thumbnail.name &&
        _bytesEqual(existingBytes, thumbnail.bytes);
  }

  bool isActive(PendingUploadDraft draft, Object expectedToken) {
    final txid = draft.key.txid;
    if (isSendCanceled(txid)) return false;
    final active = _drafts[draft.key];
    return identical(active, draft) &&
        identical(draft.instanceToken, expectedToken);
  }

  bool _canMutate(
    PendingUploadDraft draft, {
    required int? attemptId,
    required Object expectedToken,
  }) {
    final txid = draft.key.txid;
    if (isSendCanceled(txid)) return false;
    if (!UploadProgressTracker.instance.isAttemptCurrent(txid, attemptId)) {
      return false;
    }
    return isActive(draft, expectedToken);
  }

  bool recordEncryptedMain(
    PendingUploadDraft draft, {
    required EncryptedFile encryptedFile,
    required Uint8List encryptedBytes,
    required int? attemptId,
    required Object expectedToken,
  }) {
    if (!_canMutate(draft, attemptId: attemptId, expectedToken: expectedToken)) {
      return false;
    }
    draft
      ..encryptedFile = encryptedFile
      ..pendingEncryptedFileBytes = encryptedBytes;
    return true;
  }

  bool recordMainMxc(
    PendingUploadDraft draft, {
    required Uri mxcUri,
    required int? attemptId,
    required Object expectedToken,
  }) {
    if (!isValidMxcUri(mxcUri)) return false;
    if (!_canMutate(draft, attemptId: attemptId, expectedToken: expectedToken)) {
      return false;
    }
    draft
      ..mainMxc = mxcUri
      // Освобождаем ссылки на зашифрованные байты (включая `EncryptedFile.data`!)
      // сразу после подтверждения MXC, сохраняя `k`/`iv`/`sha256` (LABA-3440 P1).
      ..pendingEncryptedFileBytes = null
      ..encryptedFile?.data = Uint8List(0);
    return true;
  }

  bool recordEncryptedThumbnail(
    PendingUploadDraft draft, {
    required EncryptedFile encryptedThumbnail,
    required Uint8List encryptedBytes,
    required int? attemptId,
    required Object expectedToken,
  }) {
    if (!_canMutate(draft, attemptId: attemptId, expectedToken: expectedToken)) {
      return false;
    }
    draft
      ..encryptedThumbnail = encryptedThumbnail
      ..pendingEncryptedThumbnailBytes = encryptedBytes;
    return true;
  }

  bool recordThumbnailMxc(
    PendingUploadDraft draft, {
    required Uri mxcUri,
    required int? attemptId,
    required Object expectedToken,
  }) {
    if (!isValidMxcUri(mxcUri)) return false;
    if (!_canMutate(draft, attemptId: attemptId, expectedToken: expectedToken)) {
      return false;
    }
    draft
      ..thumbnailMxc = mxcUri
      ..pendingEncryptedThumbnailBytes = null
      ..encryptedThumbnail?.data = Uint8List(0);
    return true;
  }

  /// Очистка после успешной отправки (с проверкой поколения попытки).
  void clearForAttempt(DraftKey key, {required int? attemptId}) {
    if (!UploadProgressTracker.instance.isAttemptCurrent(key.txid, attemptId)) {
      return;
    }
    _drafts.remove(key)?.releaseHeavyBuffers();
  }

  /// Атомарная синхронная отмена: выполняется ДО первого `await`, безусловно
  /// удаляет черновик и освобождает тяжёлые буферы, не завися от write-guard
  /// (LABA-3440 P0-3 / AC-42).
  void detachForCancel(String txid) {
    final matching = _drafts.keys.where((k) => k.txid == txid).toList();
    for (final k in matching) {
      _drafts.remove(k)?.releaseHeavyBuffers();
    }
  }

  PendingUploadDraft? peek(String clientName, String roomId, String txid) =>
      _drafts[DraftKey(clientName, roomId, txid)];

  @visibleForTesting
  void resetForTest() {
    for (final d in _drafts.values) {
      d.releaseHeavyBuffers();
    }
    _drafts.clear();
  }
}

/// Исход компенсации отменённого `PUT /send` (AC-45).
enum CancelReconcileOutcome {
  pending,
  redacted,
  failed,
  expiredUnconfirmed,
  ignoredForeignScope,
}

/// Составной ключ владения для сверки отменённых `PUT /send`:
/// привязывает состояние строго к паре `(clientName, roomId)` и `txid`,
/// исключая любые коллизии между комнатами и аккаунтами (LABA-3440).
typedef ReconcileKey = ({String clientName, String roomId, String txid});

/// Двусторонний контроллер сверки и идемпотентной компенсации отменённого
/// `PUT /send` (LABA-3440 P0-1 / AC-45):
/// - отслеживает `(clientName, roomId, txid) → eventId` из `/sync` ДО и
///   независимо от момента отмены;
/// - привязывает сам факт отмены строго к `(clientName, roomId, txid)`:
///   подтверждённая отправка в аккаунте A и отмена в аккаунте B (или другой
///   комнате) с совпадающим `txid` никогда не пересекаются;
/// - объединяет одновременные источники компенсации (поздний ответ `PUT` и
///   `/sync`) в одну цепочку (максимум 3 вызова `redactEvent`);
/// - не позволяет отменённому сообщению быть отправленным повторно и переводит
///   неподтверждённые `PUT` в конечное состояние `expiredUnconfirmed` после TTL.
class CanceledPutReconciler {
  CanceledPutReconciler._();

  static final CanceledPutReconciler instance = CanceledPutReconciler._();

  static const Duration reconcileTtl = Duration(hours: 24);
  static const int _maxSeen = 250;
  static const List<Duration> _defaultRetryDelays = [
    Duration(seconds: 1),
    Duration(seconds: 3),
  ];

  static ReconcileKey _keyFor(String clientName, String roomId, String txid) =>
      (clientName: clientName, roomId: roomId, txid: txid);

  static ReconcileKey _keyForRoom(Room room, String txid) =>
      (clientName: room.client.clientName, roomId: room.id, txid: txid);

  /// `(clientName, roomId, txid) → eventId` для недавно пришедших серверных
  /// событий из `/sync` (заполняется ДО и независимо от отмены, изолировано
  /// по комнате и клиенту).
  final Map<ReconcileKey, String> _seenServerEvents = {};

  /// `txid`, для которых физический `PUT /send` был отправлен в транспорт.
  /// Сам по себе NEVER не авторизует компенсацию — используется только вместе
  /// с подтверждённой отменой конкретного `(clientName, roomId, txid)`.
  final Set<String> _putDispatched = {};

  /// Подтверждённые отмены, строго привязанные к `(clientName, roomId, txid)`.
  final Set<ReconcileKey> _canceledKeys = {};

  /// Ожидающие сверки отменённые `PUT` с неизвестным результатом, строго
  /// привязанные к `(clientName, roomId, txid) → startedMs`.
  final Map<ReconcileKey, int> _pendingReconcile = {};

  /// Дедупликация одновременной компенсации одного и того же события.
  final Map<
    ({String clientName, String roomId, String eventId}),
    Future<CancelReconcileOutcome>
  >
  _inFlightCompensations = {};
  final Set<({String clientName, String roomId, String eventId})>
  _redactedEventIds = {};
  final Set<({String clientName, String roomId, String eventId})>
  _failedEventIds = {};
  final Map<ReconcileKey, CancelReconcileOutcome> _outcomes = {};

  @visibleForTesting
  List<Duration> retryDelays = _defaultRetryDelays;

  /// Синхронно зарегистрировать подтверждённую отмену для конкретной тройки
  /// `(room.client.clientName, room.id, txid)` (до любого `await`).
  /// Не конфликтует с отправками в других комнатах или аккаунтах.
  void registerCancelScope(Room room, String txid) {
    final key = _keyForRoom(room, txid);
    _canceledKeys.remove(key);
    _canceledKeys.add(key);
    while (_canceledKeys.length > _maxSeen) {
      _canceledKeys.remove(_canceledKeys.first);
    }
  }

  /// Fail-closed проверка: подтверждена ли **именно отмена** для конкретной
  /// тройки `(clientName, roomId, txid)` (в `_canceledKeys` или как
  /// оставшийся владелец в `_pendingReconcile`).
  ///
  /// Подтверждённая отправка сама по себе и глобальный `isSendCanceled(txid)`
  /// НЕ достаточны для разрешения `redactEvent`.
  bool _isCanceledForKey(ReconcileKey key) =>
      _canceledKeys.contains(key) || _pendingReconcile.containsKey(key);

  /// Подтверждена ли отмена `txid` именно для комнаты [room] и её аккаунта.
  bool isCanceledForRoom(Room room, String txid) =>
      _isCanceledForKey(_keyForRoom(room, txid));

  /// Фиксируем, что физический `PUT /send` по [txid] передан в транспорт.
  void markPutDispatched(String txid) {
    _putDispatched.remove(txid);
    _putDispatched.add(txid);
    while (_putDispatched.length > _maxSeen) {
      _putDispatched.remove(_putDispatched.first);
    }
  }

  void _recordOutcome(ReconcileKey key, CancelReconcileOutcome outcome) {
    _outcomes.remove(key);
    _outcomes[key] = outcome;
    while (_outcomes.length > _maxSeen) {
      _outcomes.remove(_outcomes.keys.first);
    }
  }

  bool wasPutDispatched(String txid) => _putDispatched.contains(txid);

  /// Регистрирует реальное серверное событие из `/sync` по `transaction_id`
  /// независимо от момента отмены. Если **именно эта тройка**
  /// `(clientName, roomId, txid)` имеет подтверждённую отмену или ожидает
  /// сверки — немедленно запускает [compensateCanceledEvent].
  void onServerSyncEvent({
    required Client client,
    required String roomId,
    required String txid,
    required String eventId,
  }) {
    if (eventId.isEmpty || eventId == txid) return;
    final key = _keyFor(client.clientName, roomId, txid);
    _seenServerEvents.remove(key);
    _seenServerEvents[key] = eventId;
    while (_seenServerEvents.length > _maxSeen) {
      _seenServerEvents.remove(_seenServerEvents.keys.first);
    }

    if (!_isCanceledForKey(key)) {
      // Fail-closed: без подтверждённой отмены конкретной тройки
      // `(clientName, roomId, txid)` (вкл. коллизию между аккаунтами/комнатами
      // или вытеснение из кэша) компенсацию никогда не запускаем.
      return;
    }
    final room = client.getRoomById(roomId);
    // НЕ удаляем `_pendingReconcile[key]` до вызова `compensateCanceledEvent`:
    // если это единственная оставшаяся запись владения отменой,
    // `compensateCanceledEvent` проверит `_isCanceledForKey(key)` и удалит её.
    if (room != null) {
      unawaited(compensateCanceledEvent(room, txid, eventId));
    }
  }

  /// Тестовый хук для проверки гонки `/sync` во время ожидания локальной БД
  /// в [onCanceled] (P1-2).
  @visibleForTesting
  Future<void> Function(String txid)? beforeLocalDbLookupHookForTest;

  /// Вызывается при отмене [txid] (или при получении `sentId == null` после
  /// отмены): проверяет, не пришло ли уже реальное событие через `/sync` или
  /// локальный таймлайн; если нет, но `PUT` уже уходил — ставит
  /// `(clientName, roomId, txid)` в `pendingReconcile`.
  ///
  /// Fail-closed: срабатывает только при предварительно зарегистрированной
  /// отмене именно для `(room.client.clientName, room.id, txid)`.
  Future<CancelReconcileOutcome?> onCanceled(
    Room room,
    String txid, {
    DateTime? now,
  }) async {
    final key = _keyForRoom(room, txid);
    if (!_isCanceledForKey(key)) {
      return CancelReconcileOutcome.ignoredForeignScope;
    }

    final existingOutcome = _outcomes[key];
    if (existingOutcome == CancelReconcileOutcome.redacted ||
        existingOutcome == CancelReconcileOutcome.failed) {
      return existingOutcome;
    }
    final seenEventId = _seenServerEvents[key];
    if (seenEventId != null) {
      return compensateCanceledEvent(room, txid, seenEventId);
    }
    final hook = beforeLocalDbLookupHookForTest;
    if (hook != null) {
      await hook(txid);
    }
    // Проверяем локальную базу (без сетевого `room.getEventById`): событие
    // могло уже прийти по `/sync` и заменить txid.
    try {
      final existing = await room.client.database.getEventById(txid, room);
      if (existing != null &&
          existing.status.isSent &&
          existing.eventId != txid) {
        return await compensateCanceledEvent(room, txid, existing.eventId);
      }
    } catch (_) {}

    // Повторная проверка ПОСЛЕ `await` БД (P1-2): пока ждали БД, `/sync` мог
    // уже завершить компенсацию — никогда не откатываем `redacted`/`failed`
    // обратно в `pending`, а удаляем только по составному `key`!
    final outcomeAfterDb = _outcomes[key];
    if (outcomeAfterDb == CancelReconcileOutcome.redacted ||
        outcomeAfterDb == CancelReconcileOutcome.failed) {
      _pendingReconcile.remove(key);
      return outcomeAfterDb;
    }
    final seenEventIdAfterDb = _seenServerEvents[key];
    if (seenEventIdAfterDb != null) {
      return compensateCanceledEvent(room, txid, seenEventIdAfterDb);
    }

    if (_putDispatched.contains(txid)) {
      _pendingReconcile.remove(key);
      _pendingReconcile[key] = (now ?? DateTime.now()).millisecondsSinceEpoch;
      while (_pendingReconcile.length > _maxSeen) {
        _pendingReconcile.remove(_pendingReconcile.keys.first);
      }
      _recordOutcome(key, CancelReconcileOutcome.pending);
      return CancelReconcileOutcome.pending;
    }
    return null;
  }

  /// Устойчивая идемпотентная компенсация доставленного отменённого события
  /// `eventId` (макс. 3 попытки `redactEvent`, дедупликация между поздним
  /// ответом `PUT` и `/sync`, явная диагностика при отказе — AC-45).
  Future<CancelReconcileOutcome> compensateCanceledEvent(
    Room room,
    String txid,
    String eventId,
  ) {
    final key = _keyForRoom(room, txid);
    // Fail-closed: разрешаем `redactEvent` ТОЛЬКО при подтверждённой отмене
    // именно этой тройки `(clientName, roomId, txid)`.
    if (!_isCanceledForKey(key)) {
      return Future.value(CancelReconcileOutcome.ignoredForeignScope);
    }
    _pendingReconcile.remove(key);

    final eventKey = (
      clientName: room.client.clientName,
      roomId: room.id,
      eventId: eventId,
    );
    if (_redactedEventIds.contains(eventKey)) {
      _recordOutcome(key, CancelReconcileOutcome.redacted);
      return Future.value(CancelReconcileOutcome.redacted);
    }
    if (_failedEventIds.contains(eventKey)) {
      _recordOutcome(key, CancelReconcileOutcome.failed);
      return Future.value(CancelReconcileOutcome.failed);
    }
    final existing = _inFlightCompensations[eventKey];
    if (existing != null) return existing;

    final future = _runCompensation(room, key, eventId, eventKey);
    _inFlightCompensations[eventKey] = future;
    future.whenComplete(() {
      if (identical(_inFlightCompensations[eventKey], future)) {
        _inFlightCompensations.remove(eventKey);
      }
    });
    return future;
  }

  Future<CancelReconcileOutcome> _runCompensation(
    Room room,
    ReconcileKey key,
    String eventId,
    ({String clientName, String roomId, String eventId}) eventKey,
  ) async {
    final maxAttempts = retryDelays.length + 1;
    Object? lastError;
    for (var attempt = 1; attempt <= maxAttempts; attempt++) {
      try {
        await room.redactEvent(eventId);
        _redactedEventIds.remove(eventKey);
        _redactedEventIds.add(eventKey);
        while (_redactedEventIds.length > _maxSeen) {
          _redactedEventIds.remove(_redactedEventIds.first);
        }
        _recordOutcome(key, CancelReconcileOutcome.redacted);
        UploadStallGuard.statsFor(key.txid)?.cancelReconcileOutcome =
            'redacted';
        return CancelReconcileOutcome.redacted;
      } catch (e) {
        lastError = e;
        if (e is MatrixException) {
          final status = e.response?.statusCode;
          if (status == 403 || status == 404) break;
        }
        if (attempt < maxAttempts) {
          final delay = retryDelays[attempt - 1];
          if (delay > Duration.zero) {
            await Future<void>.delayed(delay);
          }
        }
      }
    }
    _failedEventIds.remove(eventKey);
    _failedEventIds.add(eventKey);
    while (_failedEventIds.length > _maxSeen) {
      _failedEventIds.remove(_failedEventIds.first);
    }
    _recordOutcome(key, CancelReconcileOutcome.failed);
    UploadStallGuard.statsFor(key.txid)?.cancelReconcileOutcome = 'failed';
    Logs().e(
      '[cancel-reconcile] не удалось отозвать отменённое событие $eventId '
      '(txid=${key.txid}): ${lastError?.runtimeType}',
    );
    Monitoring.breadcrumb('send', 'cancel-reconcile-failed');
    return CancelReconcileOutcome.failed;
  }

  /// Перевести просроченные неподтверждённые `PUT` в конечное состояние
  /// `expiredUnconfirmed` (без повторной отправки отменённого сообщения).
  void pruneExpired({DateTime? now}) {
    final cutoff = (now ?? DateTime.now())
        .subtract(reconcileTtl)
        .millisecondsSinceEpoch;
    final expired = <ReconcileKey>[];
    _pendingReconcile.forEach((key, startedMs) {
      if (startedMs < cutoff) expired.add(key);
    });
    for (final key in expired) {
      _pendingReconcile.remove(key);
      _recordOutcome(key, CancelReconcileOutcome.expiredUnconfirmed);
    }
  }

  bool isPendingReconcile(String txid, {Room? room}) {
    if (room != null) {
      return _pendingReconcile.containsKey(_keyForRoom(room, txid));
    }
    return _pendingReconcile.keys.any((k) => k.txid == txid);
  }

  CancelReconcileOutcome? outcomeFor(String txid, {Room? room}) {
    if (room != null) {
      return _outcomes[_keyForRoom(room, txid)];
    }
    for (final entry in _outcomes.entries) {
      if (entry.key.txid == txid) return entry.value;
    }
    return null;
  }

  /// Тестовый хелпер: эмулировать LRU-вытеснение `_canceledKeys` при
  /// сохранении единственной записи владения отменой в `_pendingReconcile`.
  @visibleForTesting
  void clearAuxiliaryScopesForTest(String txid, {Room? room}) {
    if (room != null) {
      _canceledKeys.remove(_keyForRoom(room, txid));
    } else {
      _canceledKeys.removeWhere((k) => k.txid == txid);
    }
  }

  @visibleForTesting
  void resetForTest() {
    _seenServerEvents.clear();
    _putDispatched.clear();
    _canceledKeys.clear();
    _pendingReconcile.clear();
    _inFlightCompensations.clear();
    _redactedEventIds.clear();
    _failedEventIds.clear();
    _outcomes.clear();
    beforeLocalDbLookupHookForTest = null;
    retryDelays = _defaultRetryDelays;
  }
}

/// Поэтапный контроллер отправки медиафайлов (LABA-3440 Stage 2):
/// - явные роли `UploadMediaRole.main` / `UploadMediaRole.thumbnail` (P0-2);
/// - переиспользование подтверждённого MXC и E2EE-ключей без повторного POST
///   основного видео при сбое превью или `PUT /send` (AC-25, AC-26, AC-40);
/// - сквозная изоляция попыток `(txid, attemptId, instanceToken)` (P0-1, P0-3);
/// - единый бюджет фактических POST (`5` main / `3` thumbnail, AC-46);
/// - 100% паритет структуры Matrix `content` с `Room.sendFileEvent`.
abstract final class StagedMediaSender {
  /// Собирает Matrix `content` для `m.room.message`, зеркально `Room.sendFileEvent`
  /// в `matrix-18.0.0/lib/src/room.dart:1116–1165`.
  static Map<String, dynamic> buildMessageContent({
    required MatrixFile file,
    required Uri mainMxc,
    EncryptedFile? encryptedFile,
    MatrixImageFile? thumbnail,
    Uri? thumbnailMxc,
    EncryptedFile? encryptedThumbnail,
    Map<String, dynamic>? extraContent,
  }) {
    final content = <String, dynamic>{
      'msgtype': file.msgType,
      'body': file.name,
      'filename': file.name,
      if (encryptedFile == null) 'url': mainMxc.toString(),
      if (encryptedFile != null)
        'file': {
          'url': mainMxc.toString(),
          'mimetype': file.mimeType,
          'v': 'v2',
          'key': {
            'alg': 'A256CTR',
            'ext': true,
            'k': encryptedFile.k,
            'key_ops': ['encrypt', 'decrypt'],
            'kty': 'oct',
          },
          'iv': encryptedFile.iv,
          'hashes': {'sha256': encryptedFile.sha256},
        },
      'info': {
        ...file.info,
        if (thumbnail != null &&
            thumbnailMxc != null &&
            encryptedThumbnail == null)
          'thumbnail_url': thumbnailMxc.toString(),
        if (thumbnail != null &&
            thumbnailMxc != null &&
            encryptedThumbnail != null)
          'thumbnail_file': {
            'url': thumbnailMxc.toString(),
            'mimetype': thumbnail.mimeType,
            'v': 'v2',
            'key': {
              'alg': 'A256CTR',
              'ext': true,
              'k': encryptedThumbnail.k,
              'key_ops': ['encrypt', 'decrypt'],
              'kty': 'oct',
            },
            'iv': encryptedThumbnail.iv,
            'hashes': {'sha256': encryptedThumbnail.sha256},
          },
        if (thumbnail != null && thumbnailMxc != null)
          'thumbnail_info': thumbnail.info,
        if (thumbnail != null &&
            thumbnailMxc != null &&
            thumbnail.info['xyz.amorgan.blurhash'] != null &&
            !file.info.containsKey('xyz.amorgan.blurhash'))
          'xyz.amorgan.blurhash': thumbnail.info['xyz.amorgan.blurhash'],
      },
      ...?extraContent,
    };
    return content;
  }

  /// Выполнить одну поэтапную попытку отправки медиа с переиспользованием
  /// подтверждённых MXC/E2EE из [PendingUploadDraftStore].
  static Future<String?> send({
    required Room room,
    required MatrixFile file,
    required String txid,
    int? attemptId,
    Event? inReplyTo,
    String? editEventId,
    int? shrinkImageMaxDimension,
    MatrixImageFile? thumbnail,
    Map<String, dynamic>? extraContent,
    String? threadRootEventId,
    String? threadLastEventId,
    Future<void> Function(SyncUpdate update)? emitPlaceholder,
    @visibleForTesting bool? forceEncryptedForTest,
    @visibleForTesting Future<EncryptedFile> Function(MatrixFile)?
    encryptFileOverride,
  }) async {
    final client = room.client;
    if (isSendCanceled(txid)) return null;

    final resolvedAttemptId =
        attemptId ?? UploadProgressTracker.instance.currentAttempt(txid);
    final effectiveAttemptId = resolvedAttemptId > 0 ? resolvedAttemptId : null;

    // Ранняя проверка актуальности попытки до и после каждого await этапа
    // подготовки и getConfig() (P1-1: устаревшая A не меняет draft/статус B).
    bool isAttemptAlive() =>
        !isSendCanceled(txid) &&
        UploadProgressTracker.instance.isAttemptCurrent(
          txid,
          effectiveAttemptId,
        );

    if (!isAttemptAlive()) return null;

    // 1. Кэш SDK + локальный placeholder (точный паритет с Room.sendFileEvent):
    // никогда не зовём сетевой `room.getEventById(txid)` — `Timeline._findEvent`
    // дедуплицирует placeholder по `txid` автоматически.
    var workingFile = file;
    var workingThumbnail = thumbnail;

    try {
      await client.database.storeFile(
        Uri(scheme: 'cache', host: 'file', path: txid),
        workingFile.bytes,
        DateTime.now().millisecondsSinceEpoch,
      );
      if (workingThumbnail != null) {
        await client.database.storeFile(
          Uri(scheme: 'cache', host: 'thumbnail', path: txid),
          workingThumbnail.bytes,
          DateTime.now().millisecondsSinceEpoch,
        );
      }
    } catch (_) {}
    if (!isAttemptAlive()) return null;

    final placeholderUpdate = _buildPlaceholderUpdate(
      room: room,
      txid: txid,
      file: workingFile,
      thumbnail: workingThumbnail,
      inReplyTo: inReplyTo,
      editEventId: editEventId,
      shrinkImageMaxDimension: shrinkImageMaxDimension,
      extraContent: extraContent,
      threadRootEventId: threadRootEventId,
      threadLastEventId: threadLastEventId,
      status: EventStatus.sending,
    );
    if (emitPlaceholder != null) {
      await emitPlaceholder(placeholderUpdate);
    } else {
      await client.database.transaction(
        () => client.handleSync(placeholderUpdate),
      );
    }
    if (!isAttemptAlive()) return null;

    // 2. Генерация превью и shrink изображений (паритет с Room.sendFileEvent).
    if (workingFile is MatrixImageFile &&
        (workingThumbnail == null || shrinkImageMaxDimension != null)) {
      try {
        workingThumbnail ??= await workingFile.generateThumbnail(
          nativeImplementations: client.nativeImplementations,
          customImageResizer: client.customImageResizer,
        );
        if (!isAttemptAlive()) return null;
        if (shrinkImageMaxDimension != null) {
          workingFile = await MatrixImageFile.shrink(
            bytes: workingFile.bytes,
            name: workingFile.name,
            maxDimension: shrinkImageMaxDimension,
            customImageResizer: client.customImageResizer,
            nativeImplementations: client.nativeImplementations,
          );
        }
        if (workingThumbnail != null &&
            workingFile.size < workingThumbnail.size) {
          workingThumbnail = null;
        }
      } catch (e, s) {
        Logs().e('Unable to shrink image before sending!', e, s);
      }
    }
    if (!isAttemptAlive()) return null;

    final customThumbGen = client.customVideoThumbnailGenerator;
    if (workingFile is MatrixVideoFile &&
        workingThumbnail == null &&
        customThumbGen != null) {
      try {
        final videoThumb = await customThumbGen(
          MatrixVideoThumbnailArguments(
            bytes: workingFile.bytes,
            fileName: workingFile.name,
            mimeType: workingFile.mimeType,
          ),
        );
        if (!isAttemptAlive()) return null;
        if (videoThumb != null) {
          final thumbMime = videoThumb.mimeType;
          final thumbExt = thumbMime == null
              ? null
              : extensionFromMime(thumbMime);
          workingThumbnail = MatrixImageFile(
            bytes: videoThumb.bytes,
            name:
                '${workingFile.name}.thumbnail${thumbExt == null ? '' : '.$thumbExt'}',
            mimeType: thumbMime,
            width: videoThumb.width,
            height: videoThumb.height,
            blurhash: videoThumb.blurhash,
          );
          workingFile = MatrixVideoFile(
            bytes: workingFile.bytes,
            name: workingFile.name,
            mimeType: workingFile.mimeType,
            width: workingFile.width ?? videoThumb.originalWidth,
            height: workingFile.height ?? videoThumb.originalHeight,
            duration: workingFile.duration ?? videoThumb.duration,
          );
        }
      } catch (e, s) {
        Logs().e('Unable to generate video thumbnail before sending!', e, s);
      }
    }
    if (!isAttemptAlive()) return null;

    // 3. Проверка серверного лимита через getConfig(): при таймауте/недоступности
    // лимит неизвестен → НЕ отклоняем локально крупные файлы вроде 146 МБ (AC-43).
    try {
      final mediaConfig = await client.getConfig();
      // P1-1: проверяем актуальность СРАЗУ после getConfig(), до изменения
      // placeholder и до acquireOrCreate()!
      if (!isAttemptAlive()) return null;
      final maxMediaSize = mediaConfig.mUploadSize;
      if (maxMediaSize != null &&
          maxMediaSize < workingFile.bytes.lengthInBytes) {
        await _markPlaceholderErrorIfNotCanceled(
          room: room,
          txid: txid,
          attemptId: effectiveAttemptId,
          file: workingFile,
          thumbnail: workingThumbnail,
          inReplyTo: inReplyTo,
          editEventId: editEventId,
          shrinkImageMaxDimension: shrinkImageMaxDimension,
          extraContent: extraContent,
          threadRootEventId: threadRootEventId,
          threadLastEventId: threadLastEventId,
          emitPlaceholder: emitPlaceholder,
        );
        throw FileTooBigMatrixException(
          workingFile.bytes.lengthInBytes,
          maxMediaSize,
        );
      }
    } on FileTooBigMatrixException {
      rethrow;
    } on MatrixException catch (e) {
      if (!isAttemptAlive()) return null;
      final status = e.response?.statusCode;
      // 429 (rate-limit), 5xx (временный сбой) и 404 без `M_UNRECOGNIZED`
      // (эндпоинт конфигурации отсутствует) означают неизвестный лимит —
      // продолжаем без локального порога (AC-43 / P1-4). 401/403 (авторизация)
      // и прочие 4xx пробрасываем.
      final treatAsUnknownLimit =
          status == 429 ||
          (status != null && status >= 500) ||
          (status == 404 && e.errcode != 'M_UNRECOGNIZED');
      if (treatAsUnknownLimit) {
        Logs().v(
          '[staged-send] getConfig ($status), продолжаю без локального лимита',
        );
      } else {
        await _markPlaceholderErrorIfNotCanceled(
          room: room,
          txid: txid,
          attemptId: effectiveAttemptId,
          file: workingFile,
          thumbnail: workingThumbnail,
          inReplyTo: inReplyTo,
          editEventId: editEventId,
          shrinkImageMaxDimension: shrinkImageMaxDimension,
          extraContent: extraContent,
          threadRootEventId: threadRootEventId,
          threadLastEventId: threadLastEventId,
          emitPlaceholder: emitPlaceholder,
        );
        rethrow;
      }
    } catch (e) {
      Logs().v(
        '[staged-send] getConfig недоступен (${e.runtimeType}), продолжаю без локального лимита',
      );
    }
    if (!isAttemptAlive()) return null;

    // 4. Получаем или создаём неизменяемый draft (P0-2 / AC-40).
    final encrypted =
        forceEncryptedForTest ??
        (room.encrypted && client.fileEncryptionEnabled);
    final draft = PendingUploadDraftStore.instance.acquireOrCreate(
      clientName: client.clientName,
      roomId: room.id,
      txid: txid,
      file: workingFile,
      encrypted: encrypted,
      thumbnail: workingThumbnail,
    );
    final draftToken = draft.instanceToken;

    bool isStillCurrent() =>
        !isSendCanceled(txid) &&
        UploadProgressTracker.instance.isAttemptCurrent(
          txid,
          effectiveAttemptId,
        ) &&
        PendingUploadDraftStore.instance.isActive(draft, draftToken);

    try {
      // 5. Этап MAIN: загрузка основного файла (пропускается, если mainMxc
      // уже подтверждён в draft — AC-25 / AC-26).
      if (draft.mainMxc == null) {
        if (!isStillCurrent()) return null;

        Uint8List uploadBytes;
        String uploadName;
        String uploadMime;
        if (encrypted) {
          if (draft.encryptedFile == null ||
              draft.pendingEncryptedFileBytes == null) {
            final sourceCopy = MatrixFile(
              bytes: draft.ownedFileBytes,
              name: draft.fileName,
              mimeType: draft.mimeType,
            );
            final enc = encryptFileOverride != null
                ? await encryptFileOverride(sourceCopy)
                : await sourceCopy.encrypt();
            if (!isStillCurrent()) return null;
            final encFile = enc.toMatrixFile();
            final saved = PendingUploadDraftStore.instance.recordEncryptedMain(
              draft,
              encryptedFile: enc,
              encryptedBytes: encFile.bytes,
              attemptId: effectiveAttemptId,
              expectedToken: draftToken,
            );
            // P0-1: если черновик вытеснен, попытка устарела или отменена —
            // немедленно выходим ДО POST. Никогда не падаем на plaintext!
            if (!saved) return null;
          }
          final cipherBytes = draft.pendingEncryptedFileBytes;
          if (cipherBytes == null || !isStillCurrent()) return null;
          uploadBytes = cipherBytes;
          uploadName = 'file';
          uploadMime = 'application/octet-stream';
        } else {
          if (!isStillCurrent()) return null;
          uploadBytes = draft.ownedFileBytes;
          uploadName = draft.fileName;
          uploadMime = draft.mimeType;
        }

        final uploadDeadline = DateTime.now().add(
          client.sendTimelineEventTimeout,
        );
        late Uri uri;
        while (true) {
          if (!isStillCurrent()) return null;
          if (!UploadPostBudget.tryReserve(
            client.clientName,
            room.id,
            txid,
            UploadMediaRole.main,
          )) {
            throw const UploadPostBudgetExceededException(
              UploadMediaRole.main,
              UploadPostBudget.maxMainPosts,
            );
          }
          try {
            uri = await UploadStallGuard.runWithContext(
              txid: txid,
              attemptId: effectiveAttemptId,
              role: UploadMediaRole.main,
              hasPendingThumbnail: workingThumbnail != null,
              body: () => client.uploadContent(
                uploadBytes,
                filename: uploadName,
                contentType: uploadMime,
              ),
            );
            break;
          } on ClientException {
            if (!isStillCurrent()) return null;
            if (DateTime.now().isAfter(uploadDeadline)) rethrow;
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
        }
        if (!isValidMxcUri(uri)) {
          throw const FormatException(
            'Invalid media upload response: malformed main content_uri',
          );
        }
        if (!isStillCurrent()) return null;
        final recordedMain = PendingUploadDraftStore.instance.recordMainMxc(
          draft,
          mxcUri: uri,
          attemptId: effectiveAttemptId,
          expectedToken: draftToken,
        );
        if (!recordedMain) return null;
        PendingMediaLedger.instance.recordUploadedMxc(txid, uri.toString());
      }

      // 6. Этап THUMBNAIL: загрузка превью с явной ролью thumbnail (P0-2).
      if (workingThumbnail != null && draft.thumbnailMxc == null) {
        if (!isStillCurrent()) return null;

        final thumbOwned = draft.ownedThumbnailBytes ?? workingThumbnail.bytes;
        Uint8List thumbUploadBytes;
        String thumbUploadName;
        String thumbUploadMime;
        if (encrypted) {
          if (draft.encryptedThumbnail == null ||
              draft.pendingEncryptedThumbnailBytes == null) {
            final sourceThumb = MatrixImageFile(
              bytes: thumbOwned,
              name: workingThumbnail.name,
              mimeType: workingThumbnail.mimeType,
              width: workingThumbnail.width,
              height: workingThumbnail.height,
              blurhash: workingThumbnail.blurhash,
            );
            final encThumb = encryptFileOverride != null
                ? await encryptFileOverride(sourceThumb)
                : await sourceThumb.encrypt();
            if (!isStillCurrent()) return null;
            final encThumbFile = encThumb.toMatrixFile();
            final savedThumb = PendingUploadDraftStore.instance
                .recordEncryptedThumbnail(
                  draft,
                  encryptedThumbnail: encThumb,
                  encryptedBytes: encThumbFile.bytes,
                  attemptId: effectiveAttemptId,
                  expectedToken: draftToken,
                );
            // P0-1: никогда не падаем на незашифрованный thumbnail!
            if (!savedThumb) return null;
          }
          final cipherThumb = draft.pendingEncryptedThumbnailBytes;
          if (cipherThumb == null || !isStillCurrent()) return null;
          thumbUploadBytes = cipherThumb;
          thumbUploadName = 'file';
          thumbUploadMime = 'application/octet-stream';
        } else {
          if (!isStillCurrent()) return null;
          thumbUploadBytes = thumbOwned;
          thumbUploadName = workingThumbnail.name;
          thumbUploadMime = workingThumbnail.mimeType;
        }

        final thumbDeadline = DateTime.now().add(
          client.sendTimelineEventTimeout,
        );
        late Uri thumbUri;
        while (true) {
          if (!isStillCurrent()) return null;
          if (!UploadPostBudget.tryReserve(
            client.clientName,
            room.id,
            txid,
            UploadMediaRole.thumbnail,
          )) {
            throw const UploadPostBudgetExceededException(
              UploadMediaRole.thumbnail,
              UploadPostBudget.maxThumbnailPosts,
            );
          }
          try {
            thumbUri = await UploadStallGuard.runWithContext(
              txid: txid,
              attemptId: effectiveAttemptId,
              role: UploadMediaRole.thumbnail,
              hasPendingThumbnail: false,
              body: () => client.uploadContent(
                thumbUploadBytes,
                filename: thumbUploadName,
                contentType: thumbUploadMime,
              ),
            );
            break;
          } on ClientException {
            if (!isStillCurrent()) return null;
            if (DateTime.now().isAfter(thumbDeadline)) rethrow;
            await Future<void>.delayed(const Duration(milliseconds: 50));
          }
        }
        if (!isValidMxcUri(thumbUri)) {
          throw const FormatException(
            'Invalid media upload response: malformed thumbnail content_uri',
          );
        }
        if (!isStillCurrent()) return null;
        final recordedThumb = PendingUploadDraftStore.instance
            .recordThumbnailMxc(
              draft,
              mxcUri: thumbUri,
              attemptId: effectiveAttemptId,
              expectedToken: draftToken,
            );
        if (!recordedThumb) return null;
      }

      // 7. Этап PUT /send: проверяем актуальность попытки и черновика до PUT (P1-1).
      if (!isStillCurrent()) return null;
      final mainMxc = draft.mainMxc;
      if (mainMxc == null) return null;
      if (encrypted && draft.encryptedFile == null) return null;
      if (workingThumbnail != null &&
          (draft.thumbnailMxc == null ||
              (encrypted && draft.encryptedThumbnail == null))) {
        return null;
      }

      final content = buildMessageContent(
        file: workingFile,
        mainMxc: mainMxc,
        encryptedFile: encrypted ? draft.encryptedFile : null,
        thumbnail: workingThumbnail,
        thumbnailMxc: draft.thumbnailMxc,
        encryptedThumbnail: encrypted ? draft.encryptedThumbnail : null,
        extraContent: extraContent,
      );

      final sentId = await UploadStallGuard.runWithContext(
        txid: txid,
        attemptId: effectiveAttemptId,
        role: null,
        body: () => room.sendEvent(
          content,
          txid: txid,
          inReplyTo: inReplyTo,
          editEventId: editEventId,
          threadRootEventId: threadRootEventId,
          threadLastEventId: threadLastEventId,
        ),
      );
      if (sentId != null) {
        PendingUploadDraftStore.instance.clearForAttempt(
          draft.key,
          attemptId: effectiveAttemptId,
        );
      }
      return sentId;
    } catch (e) {
      // Устаревшая попытка A после старта B не переводит B в error (P1-1).
      final currentAttemptStillAlive =
          !isSendCanceled(txid) &&
          UploadProgressTracker.instance.isAttemptCurrent(
            txid,
            effectiveAttemptId,
          );
      if (currentAttemptStillAlive) {
        await _markPlaceholderErrorIfNotCanceled(
          room: room,
          txid: txid,
          attemptId: effectiveAttemptId,
          file: workingFile,
          thumbnail: workingThumbnail,
          inReplyTo: inReplyTo,
          editEventId: editEventId,
          shrinkImageMaxDimension: shrinkImageMaxDimension,
          extraContent: extraContent,
          threadRootEventId: threadRootEventId,
          threadLastEventId: threadLastEventId,
          emitPlaceholder: emitPlaceholder,
        );
      }
      rethrow;
    }
  }

  static Future<void> _markPlaceholderErrorIfNotCanceled({
    required Room room,
    required String txid,
    int? attemptId,
    required MatrixFile file,
    required MatrixImageFile? thumbnail,
    required Event? inReplyTo,
    required String? editEventId,
    required int? shrinkImageMaxDimension,
    required Map<String, dynamic>? extraContent,
    required String? threadRootEventId,
    required String? threadLastEventId,
    Future<void> Function(SyncUpdate update)? emitPlaceholder,
  }) async {
    if (isSendCanceled(txid)) return;
    if (!UploadProgressTracker.instance.isAttemptCurrent(txid, attemptId)) {
      return;
    }
    final update = _buildPlaceholderUpdate(
      room: room,
      txid: txid,
      file: file,
      thumbnail: thumbnail,
      inReplyTo: inReplyTo,
      editEventId: editEventId,
      shrinkImageMaxDimension: shrinkImageMaxDimension,
      extraContent: extraContent,
      threadRootEventId: threadRootEventId,
      threadLastEventId: threadLastEventId,
      status: EventStatus.error,
    );
    try {
      if (emitPlaceholder != null) {
        await emitPlaceholder(update);
      } else {
        await room.client.database.transaction(
          () => room.client.handleSync(update),
        );
      }
    } catch (_) {}
  }

  static SyncUpdate _buildPlaceholderUpdate({
    required Room room,
    required String txid,
    required MatrixFile file,
    required MatrixImageFile? thumbnail,
    required Event? inReplyTo,
    required String? editEventId,
    required int? shrinkImageMaxDimension,
    required Map<String, dynamic>? extraContent,
    required String? threadRootEventId,
    required String? threadLastEventId,
    required EventStatus status,
  }) {
    final info = <String, dynamic>{
      ...file.info,
      if (thumbnail != null) 'thumbnail_info': thumbnail.info,
    };
    final content = <String, dynamic>{
      'msgtype': file.msgType,
      'body': file.name,
      'filename': file.name,
      'info': info,
      ...?extraContent,
      if (threadRootEventId != null)
        'm.relates_to': {
          'event_id': threadRootEventId,
          'rel_type': RelationshipTypes.thread,
          'is_falling_back': true,
          if (threadLastEventId != null)
            'm.in_reply_to': {'event_id': threadLastEventId},
        },
    };
    return SyncUpdate(
      nextBatch: '',
      rooms: RoomsUpdate(
        join: {
          room.id: JoinedRoomUpdate(
            timeline: TimelineUpdate(
              events: [
                MatrixEvent(
                  content: content,
                  type: EventTypes.Message,
                  eventId: txid,
                  senderId: room.client.userID!,
                  originServerTs: DateTime.now(),
                  unsigned: {
                    messageSendingStatusKey: status.intValue,
                    'transaction_id': txid,
                    if (inReplyTo != null) 'in_reply_to': inReplyTo.eventId,
                    if (editEventId != null) 'edit_event_id': editEventId,
                    if (shrinkImageMaxDimension != null)
                      'shrink_image_max_dimension': shrinkImageMaxDimension,
                    if (extraContent != null) 'extra_content': extraContent,
                  },
                ),
              ],
            ),
          ),
        },
      ),
    );
  }
}
