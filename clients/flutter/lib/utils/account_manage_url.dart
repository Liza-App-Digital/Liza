import 'package:matrix/matrix.dart';

/// Ссылка «Управление аккаунтом» из well-known (MSC2965) или null.
///
/// matrix 8.x убрал синхронный `client.wellKnown`: well-known лежит в кэше БД
/// (`getWellknown` → `requestAndCache`, 3 дня). Ошибка сети без кэша — как и
/// прежде незагруженный well-known: пункта нет.
Future<String?> accountManageUrlOf(Client client) async {
  try {
    final wellKnown = await client.getWellknown();
    return wellKnown.additionalProperties
        .tryGetMap<String, Object?>('org.matrix.msc2965.authentication')
        ?.tryGet<String>('account');
  } catch (e) {
    Logs().v('accountManageUrl: well-known недоступен', e);
    return null;
  }
}
