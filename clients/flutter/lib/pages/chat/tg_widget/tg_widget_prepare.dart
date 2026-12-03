import 'package:matrix/matrix.dart';

import 'package:liza/pages/chat/tg_widget/tg_widget_api.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_model.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_storage.dart';
import 'package:liza/pages/chat/tg_widget/tg_widget_trust.dart';
import 'package:liza/utils/chat_topology.dart';

/// Всё, что нужно, чтобы запустить живой виджет: подпись уже проверена,
/// проверенность бота и viewer получены, Web Storage прочитан.
///
/// Одна и та же подготовка у пузыря в ленте и у хоста отдельного окна: доверие
/// решается один раз и одним кодом, иначе окно и пузырь могли бы разойтись.
class TgWidgetPrepared {
  final TgWidgetBlock block;
  final TgWidgetTrustKind trust;
  final bool verifiedBot;
  final bool started;
  final Map<String, String> localStorage;
  final Map<String, Object?>? viewer;
  final String chatType;

  const TgWidgetPrepared({
    required this.block,
    required this.trust,
    required this.verifiedBot,
    required this.started,
    required this.localStorage,
    required this.viewer,
    required this.chatType,
  });

  /// Виджет можно показать живым на этой платформе прямо сейчас.
  bool get runnable => started;

  /// Запросы боту разрешены — та же проверка, что у сессии.
  bool get mayQuery =>
      block.allowQueries &&
      (trust == TgWidgetTrustKind.original ||
          (trust == TgWidgetTrustKind.forwarded && block.isShared));
}

String tgWidgetChatType(Room room) {
  if (room.isDirectChat) return 'private';
  if (room.isChannel) return 'channel';
  return 'group';
}

String tgWidgetStorageKeyFor(Client client, Event event) =>
    TgWidgetStorage.keyFor(
      userId: client.userID ?? '',
      roomId: event.room.id,
      eventId: event.eventId,
    );

/// Проверить подпись, проверенность бота, «Запустить» и viewer.
///
/// `null` — сообщение не виджет или подпись не сходится: виджета нет вовсе.
Future<TgWidgetPrepared?> prepareTgWidget({
  required TgWidgetBlock block,
  required Event event,
  required TgWidgetApi api,
  required TgWidgetSignatureVerifier verifier,
  required bool isPreview,
}) async {
  final client = event.room.client;
  final keys = await api.widgetKeys(needKid: block.kid);
  final trust = evaluateTgWidgetTrust(
    block: block,
    eventSender: event.senderId,
    eventRoomId: event.room.id,
    keys: keys,
    verifier: verifier,
  );
  if (trust == TgWidgetTrustKind.captionOnly) return null;
  final verified = await api.botVerified(block.botId);
  final started = verified || await TgWidgetStorage.wasStarted(event.eventId);
  final storageKey = tgWidgetStorageKeyFor(client, event);
  final local = isPreview
      ? const <String, String>{}
      : await TgWidgetStorage.loadLocal(storageKey);
  final mayQuery =
      !isPreview &&
      block.allowQueries &&
      (trust == TgWidgetTrustKind.original ||
          (trust == TgWidgetTrustKind.forwarded && block.isShared));
  final viewer = mayQuery
      ? await api.viewer(
          accountId: client.userID ?? '',
          openId: TgWidgetOpenIdCache.forClient(client),
          widgetId: block.widgetId,
          roomId: trust == TgWidgetTrustKind.original ? event.room.id : null,
          eventId: trust == TgWidgetTrustKind.original ? event.eventId : null,
        )
      : null;
  return TgWidgetPrepared(
    block: block,
    trust: trust,
    verifiedBot: verified,
    started: started,
    localStorage: local,
    viewer: viewer,
    chatType: tgWidgetChatType(event.room),
  );
}
