import 'package:matrix/matrix.dart';

import 'package:liza/utils/journey_points.dart';

/// Суточная перепись устройства для «Эталона»: знаменатель (сколько людей вообще
/// живы на этой сборке), покрытие и adoption сборок. Только числа — без
/// Matrix ID и названий чатов.
Map<String, Object> journeyCensus(List<Client> clients) {
  final logged = clients.where((c) => c.isLogged()).toList();
  var rooms = 0;
  var unread = 0;
  var outbox = 0;
  for (final c in logged) {
    rooms += c.rooms.length;
    for (final room in c.rooms) {
      unread += room.notificationCount;
      outbox += room.lastEvent?.status.isSending == true ? 1 : 0;
    }
  }
  final e2ee = JourneyClientPoints.takeE2eeCounts();
  return {
    'accounts': logged.length,
    'e2ee_rx': e2ee.rx,
    'e2ee_utd_seen': e2ee.utdSeen,
    'rooms': rooms,
    'unread_total': unread,
    'outbox_pending': outbox,
  };
}
