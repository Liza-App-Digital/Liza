import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:matrix/matrix.dart';

import 'package:liza/utils/invite_target.dart';

/// Только для начала личного диалога. Поиск участников группы и подсказки
/// не получают исключения из правил справочника.
String? externalPersonalAddress(String? requester, String input) {
  final query = input.trim();
  final address = query.startsWith('@') ? query : '@$query';
  if (requester == null ||
      requester.sigil != '@' ||
      !address.endsWith(':user.liza.ru') ||
      !isFullUserAddress(address) ||
      sameUserDirectory(requester, address) ||
      isAgentAddress(requester)) {
    return null;
  }
  return address;
}

/// Запись поиска пользователя на произвольном инстансе федерации.
class FederatedUserEntry {
  final String userId;
  final String? displayName;
  final String? avatarUrl;
  final String? homeserver;

  const FederatedUserEntry({
    required this.userId,
    this.displayName,
    this.avatarUrl,
    this.homeserver,
  });

  factory FederatedUserEntry.fromJson(Map<String, dynamic> json) =>
      FederatedUserEntry(
        userId: json['user_id'] as String,
        displayName: json['display_name'] as String?,
        avatarUrl: json['avatar_url'] as String?,
        homeserver: json['homeserver'] as String?,
      );

  Profile toProfile() => Profile(
    userId: userId,
    displayName: displayName,
    avatarUrl: avatarUrl == null ? null : Uri.tryParse(avatarUrl!),
  );
}

/// Ошибка получения состава root-space компании (fail-closed).
class CompanyScopeFetchException implements Exception {
  final int? statusCode;
  final String message;

  const CompanyScopeFetchException(this.message, {this.statusCode});

  @override
  String toString() => 'CompanyScopeFetchException($statusCode): $message';
}

/// Поиск людей в пределах своего справочника и проверка адреса для конкретного чата.
class FederatedUserSearchService {
  final Client client;

  FederatedUserSearchService(this.client);

  Future<List<Profile>> directTarget(String address) async {
    final requester = client.userID;
    if (externalPersonalAddress(requester, address) != address) return const [];
    final body = await _scope('direct_target', {
      'user_id': address,
    }, transport: client.httpClient);
    final profile = body['profile'];
    if (client.userID != requester ||
        body['requester'] != requester ||
        profile is! Map<String, dynamic> ||
        profile['user_id'] != address ||
        profile['account_type'] != 'personal' ||
        profile['homeserver'] != address.domain) {
      return const [];
    }
    return [FederatedUserEntry.fromJson(profile).toProfile()];
  }

  Future<InviteTarget> inviteTarget(String roomId, {String? userId}) async =>
      InviteTarget.fromJson(
        await _scope('invite_target', {
          'room_id': roomId,
          if (userId != null) 'user_id': userId,
        }, transport: client.httpClient),
        roomId: roomId,
        userId: userId,
      );

  Future<InviteTarget> creationTarget({
    required bool channel,
    String? parentId,
  }) async {
    final target = InviteTarget.fromJson(
      await _scope('invite_target', {
        'creating': '1',
        'kind': channel ? 'channel' : 'chat',
        if (parentId != null) 'parent_id': parentId,
      }, transport: client.httpClient),
      roomId: null,
    );
    if (!target.canInvite) {
      throw const CompanyScopeFetchException(
        'Creation forbidden',
        statusCode: 403,
      );
    }
    return target;
  }

  // Только подтверждённый сервером null означает личную комнату.
  // Неизвестный маршрут старого Synapse не даёт разрешения на общий поиск.
  Future<String?> resolveCompanyForRoom(String roomId) async {
    final body = await _scope('room_company', {'room_id': roomId});
    final id = body['space_id'];
    if (body['room_id'] != roomId ||
        !body.containsKey('space_id') ||
        (id != null &&
            (id is! String || !id.startsWith('!') || id.length < 2))) {
      throw const CompanyScopeFetchException('Malformed room scope');
    }
    return id as String?;
  }

  Future<Set<String>> fetchCompanyMembers(String spaceId) async =>
      (await fetchCompanyDirectory(spaceId)).members;

  Future<({Set<String> members, Set<String> agents})> fetchCompanyDirectory(
    String spaceId,
  ) async {
    final body = await _scope('company_members', {'space_id': spaceId});
    Set<String> ids(String field) {
      final values = body[field];
      if (values is! List ||
          values.any(
            (id) => id is! String || !RegExp(r'^@[^:\s]+:\S+$').hasMatch(id),
          )) {
        throw const CompanyScopeFetchException('Malformed company directory');
      }
      return values.cast<String>().toSet();
    }

    final members = ids('members');
    final agents = ids('agents');
    if (body['space_id'] != spaceId ||
        !members.contains(client.userID) ||
        members.intersection(agents).isNotEmpty) {
      throw const CompanyScopeFetchException('Invalid company membership');
    }
    // Старые серверные ответы могли включать гостей из других компаний.
    // Их роль и профиль не должны попасть в локальный кэш подсказок.
    members.removeWhere((id) => !sameUserDirectory(client.userID, id));
    return (members: members, agents: agents);
  }

  Future<Map<String, dynamic>> _scope(
    String endpoint,
    Map<String, String> params, {
    http.Client? transport,
  }) async {
    final homeserver = client.homeserver;
    final accessToken = client.accessToken;
    if (homeserver == null || accessToken == null || accessToken.isEmpty) {
      throw const CompanyScopeFetchException('Missing Matrix session');
    }
    try {
      final uri = homeserver
          .resolve('/_synapse/client/user_search/v1/$endpoint')
          .replace(queryParameters: params);
      final get = transport?.get ?? http.get;
      final response = await get(
        uri,
        headers: {'Authorization': 'Bearer $accessToken'},
      ).timeout(const Duration(seconds: 10));
      if (response.statusCode != 200) {
        throw CompanyScopeFetchException(
          '$endpoint status ${response.statusCode}',
          statusCode: response.statusCode,
        );
      }
      return jsonDecode(utf8.decode(response.bodyBytes))
          as Map<String, dynamic>;
    } on CompanyScopeFetchException {
      rethrow;
    } catch (e) {
      throw CompanyScopeFetchException('Unable to verify $endpoint');
    }
  }

  /// Федеративный поиск пользователей. При [spaceId] сервер ограничивает выдачу
  /// составом root-space (или исключает его при [excludeSpaceMembers]).
  Future<List<FederatedUserEntry>> searchUsers(
    String query, {
    String? spaceId,
    bool excludeSpaceMembers = false,
  }) async {
    final homeserver = client.homeserver;
    final accessToken = client.accessToken;
    if (homeserver == null ||
        accessToken == null ||
        (spaceId != null && !spaceId.startsWith('!')) ||
        (excludeSpaceMembers && spaceId == null)) {
      return const [];
    }
    try {
      final uri = homeserver
          .resolve('/_synapse/client/user_search/v1/search')
          .replace(
            queryParameters: {
              'query': query,
              if (spaceId != null && spaceId.isNotEmpty) 'space_id': spaceId,
              if (excludeSpaceMembers) 'exclude_space_members': '1',
            },
          );
      final response = await http
          .get(uri, headers: {'Authorization': 'Bearer $accessToken'})
          .timeout(const Duration(seconds: 10));
      if (response.statusCode != 200) {
        if (spaceId != null) {
          throw CompanyScopeFetchException(
            'Search failed',
            statusCode: response.statusCode,
          );
        }
        Logs().w('[UserSearch] status ${response.statusCode}');
        return const [];
      }
      final body = jsonDecode(response.body) as Map<String, dynamic>;
      final list = (body['results'] as List?) ?? const [];
      return list
          .map((e) => FederatedUserEntry.fromJson(e as Map<String, dynamic>))
          .toList();
    } on CompanyScopeFetchException {
      rethrow;
    } catch (e, s) {
      if (spaceId != null) {
        throw const CompanyScopeFetchException('Unable to verify search');
      }
      Logs().w('[UserSearch] searchUsers failed', e, s);
      return const [];
    }
  }
}

/// Слить два источника, дедуплицируя по userId: локальные → федеративные.
/// Первое вхождение выигрывает — у локального профиля данные полнее.
List<Profile> mergeSearchResults({
  required List<Profile> local,
  required List<FederatedUserEntry> federated,
}) {
  final seen = <String>{};
  final result = <Profile>[];

  void add(Profile profile) {
    if (!seen.add(profile.userId)) return;
    result.add(profile);
  }

  for (final p in local) {
    add(p);
  }
  for (final e in federated) {
    add(e.toProfile());
  }
  return result;
}

/// Догружает имя и аватар профилям, у которых нет имени.
///
/// Находки по @-нику (auth-proxy отдаёт только `{handle, mxid}`), ввод полного
/// MXID и матч по телефону приходят голым `Profile(userId)`; без этого шага
/// экран показывал бы технический localpart `user_<hex8>` (LABA-2552).
/// Контракт «сервер отдаёт только mxid, имя клиент подтягивает сам» принят
/// комиссией 2026-08-19 (howItWoks/addContacts.md §4.1).
///
/// Правила:
/// - трогаем ТОЛЬКО элементы с `displayName == null`; профиль из directory
///   (полнее) не подменяется — иначе ломается приоритет [mergeSearchResults];
/// - подменяем ТОЛЬКО если пришло имя: пустой ответ (таймаут, федерация
///   запрещена, M_NOT_FOUND) оставляет исходный элемент. Урок
///   stories_extension.dart:313-317 — там null-Profile затирал известный аватар;
/// - длина, порядок и `userId` элементов сохраняются (пин ИИ/Лизы, телефон на
///   индексе 0, дедуп — всё уже выполнено выше по конвейеру);
/// - никогда не бросает и не мутирует вход — возвращает новый список.
///
/// [timeout] — per-элементный, через параметр SDK: внешний `.timeout` на
/// `Future.wait` не отменил бы уже ушедшие запросы. Дефолт SDK (30с) для
/// живого поиска неприемлем. [maxCacheAge] короче SDK-дефолта (сутки): флаг
/// `outdated` SDK ставит только по m.room.member в ОБЩИХ комнатах, а человек
/// из поиска общих комнат с нами, как правило, не имеет — иначе сменённое им
/// имя висело бы «неактуальным» до суток. Верхняя граница параллельных
/// запросов = cap источников (20 у auth-proxy), отдельно не ограничиваем.
Future<List<Profile>> hydrateProfilesWithoutDisplayName(
  Client client,
  List<Profile> profiles, {
  Duration timeout = const Duration(seconds: 5),
  Duration maxCacheAge = const Duration(minutes: 10),
}) async {
  final pending = <int, Future<Profile?>>{};
  for (var i = 0; i < profiles.length; i++) {
    if (_hasName(profiles[i])) continue;
    pending[i] = _fetchProfileOrNull(
      client,
      profiles[i].userId,
      timeout: timeout,
      maxCacheAge: maxCacheAge,
    );
  }
  final result = List<Profile>.of(profiles);
  if (pending.isEmpty) return result;
  final fetched = await Future.wait(pending.values);
  var j = 0;
  for (final i in pending.keys) {
    final profile = fetched[j++];
    if (profile == null || !_hasName(profile)) continue;
    if (profile.userId != profiles[i].userId) continue;
    result[i] = profile;
  }
  return result;
}

bool _hasName(Profile profile) {
  final name = profile.displayName;
  return name != null && name.isNotEmpty;
}

Future<Profile?> _fetchProfileOrNull(
  Client client,
  String userId, {
  required Duration timeout,
  required Duration maxCacheAge,
}) async {
  try {
    // SDK сам не бросает (отдаёт Profile с null-полями), catch — на случай
    // смены этого контракта: один сбой не должен ронять весь Future.wait.
    return await client.getProfileFromUserId(
      userId,
      timeout: timeout,
      maxCacheAge: maxCacheAge,
    );
  } catch (e, s) {
    Logs().v('[UserSearch] profile hydration failed for $userId', e, s);
    return null;
  }
}

/// Вторая стадия публикации на главном экране: подменяет в УЖЕ показанном
/// списке [target] элементы гидратированными из [hydrated] по индексу, не
/// меняя порядок и не пересоздавая список (карусель читает именно его; страж
/// RL-user-handles фиксирует публикацию мутацией). Элемент подменяется только
/// при совпадении `userId` на том же индексе — если список успели пересобрать
/// под другой запрос, ничего не портим. Возвращает, изменилось ли что-то
/// (нужен ли setState).
bool applyHydratedProfiles(List<Profile> target, List<Profile> hydrated) {
  var changed = false;
  final n = target.length < hydrated.length ? target.length : hydrated.length;
  for (var i = 0; i < n; i++) {
    if (identical(target[i], hydrated[i])) continue;
    if (target[i].userId != hydrated[i].userId) continue;
    target[i] = hydrated[i];
    changed = true;
  }
  return changed;
}

/// Выдача поиска людей, разбитая на разделы «Люди» и «Боты и ИИ»
/// (задача 12, RL-search-people-vs-bots-sections). Одна форма на всех трёх
/// экранах поиска: главный экран, «Новый личный чат», приглашение в группу.
class PeopleAndBots {
  const PeopleAndBots({this.people = const [], this.botsAndAi = const []});

  final List<Profile> people;
  final List<Profile> botsAndAi;

  bool get isEmpty => people.isEmpty && botsAndAi.isEmpty;

  bool get isNotEmpty => !isEmpty;
}

/// Разбить [profiles] на людей и ботов/ИИ, сохраняя относительный порядок
/// внутри каждого раздела. [isBotOrAi] — общий классификатор
/// `MatrixState.isBotOrAiUser` (роль `ai` ∪ bot-like MXID).
///
/// Лиза идёт первой в «Боты и ИИ»: она — основной ассистент, и во всех трёх
/// экранах поиска ожидается именно вверху. Правило живёт здесь, а не в
/// вызывающем коде, чтобы экраны не расходились в поведении.
PeopleAndBots partitionPeopleAndBots(
  Iterable<Profile> profiles, {
  required bool Function(String userId) isBotOrAi,
  String? lizaMxid,
}) {
  final bots = <Profile>[];
  final people = <Profile>[];
  for (final p in profiles) {
    (isBotOrAi(p.userId) ? bots : people).add(p);
  }
  if (lizaMxid != null) {
    final lizaIndex = bots.indexWhere((p) => p.userId == lizaMxid);
    if (lizaIndex > 0) {
      bots.insert(0, bots.removeAt(lizaIndex));
    }
  }
  return PeopleAndBots(people: people, botsAndAi: bots);
}

/// Сколько поиск ждёт роли перед публикацией разделов. Роль `ai` решает, в
/// какой раздел попадёт бот вне bots.liza.ru; дольше держать выдачу нельзя —
/// поиск должен оставаться отзывчивым.
const Duration searchRolesWaitTimeout = Duration(milliseconds: 1500);

/// Ждёт загрузку ролей [roles] не дольше [timeout]. Если роли пришли позже,
/// вызывает [onLate] — экран переразбивает УЖЕ показанную выдачу (проверку
/// «запрос ещё актуален» делает сам [onLate]). Ошибка загрузки ролей поиск
/// не роняет: разбиваем по тому, что есть в кэше.
///
/// Без гонки «таймер сработал, а роли пришли в тот же тик»: исход решает
/// один синхронный флаг `isCompleted`, поэтому [onLate] вызывается ровно
/// тогда, когда ожидание уже завершилось по таймауту.
Future<void> waitForRolesBounded(
  Future<void> roles, {
  Duration timeout = searchRolesWaitTimeout,
  void Function()? onLate,
}) {
  final waited = Completer<void>();
  final timer = Timer(timeout, () {
    if (!waited.isCompleted) waited.complete();
  });
  roles.then(
    (_) {
      timer.cancel();
      if (waited.isCompleted) {
        onLate?.call();
      } else {
        waited.complete();
      }
    },
    onError: (Object e, StackTrace s) {
      timer.cancel();
      Logs().v('[UserSearch] roles fetch failed', e, s);
      if (!waited.isCompleted) waited.complete();
    },
  );
  return waited.future;
}
