"""Pure predicates for single_space_guard. No synapse imports - testable standalone."""

SPACE_TYPE = "m.space"
SPACE_PARENT_EVENT = "m.space.parent"
SPACE_PARENT_MARKER = "io.liza.has_space_parent"
MEMBER_EVENT = "m.room.member"
PROTECTED_MEMBERSHIPS = ("leave", "ban")

# Пороги «кто создаёт чаты / каналы в компании» — в power_levels.events
# ГЛАВНОГО пространства. Ключа нет → модератор (50): «по умолчанию запрещено»
# рядовым (Надежда, 18.10). Умолчание держит сервер, при создании пространства
# ключи не пишутся. Зеркало — clients/flutter/lib/utils/chat_topology.dart
# (canCreateInCompany), общие кейсы — tests/create_rights_cases.json.
CREATE_CHAT_KEY = "com.liza.space.create_chat"
CREATE_CHANNEL_KEY = "com.liza.space.create_channel"
DEFAULT_CREATE_LEVEL = 50
CHAT_TYPE_KEY = "com.liza.chat.type"
LIZA_CHANNEL_ROOM_TYPE = "com.liza.channel"


def is_root_space_creation(config: dict) -> bool:
    """True если createRoom-конфиг создаёт пространство 1-го уровня (root-space).

    root-space = space без указания родителя в initial_state.
    """
    creation_content = config.get("creation_content") or {}
    if creation_content.get("type") != SPACE_TYPE:
        return False
    initial_state = config.get("initial_state") or []
    has_parent = any(
        ev.get("type") == SPACE_PARENT_EVENT for ev in initial_state
    )
    return not has_parent


def has_initial_space_parent(config: dict) -> bool:
    """True если createRoom-конфиг объявляет родителя в initial_state."""
    initial_state = config.get("initial_state") or []
    return any(
        isinstance(ev, dict)
        and ev.get("type") == SPACE_PARENT_EVENT
        and bool(ev.get("state_key"))
        for ev in initial_state
    )


def apply_space_parent_marker(config: dict) -> None:
    """Пометить в creation_content, что комната рождается с родителем.

    Автодобавление в компанию решается на m.room.create, а initial_state
    применяется позже — без маркера группа, созданная в подпространстве,
    уходила ещё и в главное пространство (второй входящий m.space.child).
    Маркер едет в content самого m.room.create, то есть привязан к комнате, а
    не к sender: параллельные createRoom не путаются, упавший createRoom не
    оставляет висящей пометки. Ставит его только сервер — присланный клиентом
    без настоящего m.space.parent снимается.

    Маркер не отменяет автодобавление, а ОТКЛАДЫВАЕТ его (auto_add_delay_ms):
    parent в initial_state сервер не проверяет, а клиент пишет m.space.child
    отдельным запросом и может не успеть (упал, сеть). Если к сроку входящего
    m.space.child нет — комната вкладывается в компанию как обычно.
    """
    creation_content = config.get("creation_content")
    if has_initial_space_parent(config):
        if not isinstance(creation_content, dict):
            creation_content = {}
            config["creation_content"] = creation_content
        creation_content[SPACE_PARENT_MARKER] = True
    elif isinstance(creation_content, dict):
        creation_content.pop(SPACE_PARENT_MARKER, None)


def auto_add_delay_ms(create_content: dict, grace_ms: int) -> int:
    """Через сколько мс вкладывать новую комнату в компанию: 0 — сразу."""
    if create_content.get(SPACE_PARENT_MARKER) is True:
        return grace_ms
    return 0


def is_dm_creation(config: dict) -> bool:
    """True если createRoom-конфиг создаёт direct-чат (DM).

    Клиент шлёт is_direct=True при создании DM (startDirectChat). Признак
    доступен в on_create_room ДО создания комнаты; m.direct/is_direct в
    state-событиях появляются позже.
    """
    return bool(config.get("is_direct"))


def is_protected_membership_change(
    *,
    event_type: str,
    membership,
    room_id: str,
    main_root_space_id,
    sender: str | None = None,
    state_key: str | None = None,
    is_local_target: bool = True,
) -> bool:
    """True если событие - запрещённый выход/бан из главного пространства.

    Защищаем только самостоятельный выход локального пользователя из своей
    компании (`sender == state_key` и локальный аккаунт). Исключение участника
    администратором (`sender != state_key`) и отписка внешнего пользователя
    (`not is_local_target`) разрешены.
    """
    if main_root_space_id is None:
        return False
    if event_type != MEMBER_EVENT:
        return False
    if membership not in PROTECTED_MEMBERSHIPS:
        return False
    if room_id != main_root_space_id:
        return False
    if sender is not None and state_key is not None:
        if sender != state_key:
            return False
        if not is_local_target:
            return False
    return True


def is_space_chunk(chunk: dict) -> bool:
    """True если элемент publicRooms-выдачи — пространство (m.space)."""
    return chunk.get("room_type") == SPACE_TYPE


def is_auto_add_candidate(
    *,
    room_type: str | None,
    is_direct: bool,
    has_space_parent: bool,
    is_local: bool,
    chat_type: str | None = None,
    legacy_stories: bool = False,
    channel_stories_of=None,
) -> bool:
    """True если комнату надо авто-добавить в компанию.

    Кандидат: локальная (на этом homeserver) группа — не space, не DM, не
    служебная комната (сторисы/обсуждение канала) и ещё не вложена ни в одно
    пространство (нет m.space.parent / не child).
    """
    if not is_local:
        return False
    if room_type == SPACE_TYPE:
        return False
    if is_direct:
        return False
    if has_space_parent:
        return False
    if legacy_stories or chat_type in ("stories", "channel_discussion"):
        return False
    if channel_stories_of is not None:
        return False
    return True


def creation_kind(create_content: dict) -> str:
    """'channel' или 'chat' — какой порог компании проверять для новой комнаты.

    Канал узнаётся по com.liza.chat.type клиента и по room_type, который ставит
    channel_guard (что-то одно из двух может не доехать у старых клиентов).
    """
    if create_content.get(CHAT_TYPE_KEY) == "channel":
        return "channel"
    if create_content.get("type") == LIZA_CHANNEL_ROOM_TYPE:
        return "channel"
    return "chat"


def _as_level(value):
    # Старые версии комнат допускают уровни строкой ("50"); bool — не уровень.
    if isinstance(value, bool):
        return None
    if isinstance(value, int):
        return value
    if isinstance(value, str):
        try:
            return int(value.strip())
        except ValueError:
            return None
    return None


def may_create_in_company(
    power_content, user_id: str, kind: str, creators=()
) -> bool:
    """Хватает ли user_id уровня, чтобы новая комната попала в компанию.

    Уровень пользователя — users[user_id], иначе users_default (0). Порог —
    events[CREATE_CHAT_KEY | CREATE_CHANNEL_KEY], иначе DEFAULT_CREATE_LEVEL;
    мусор в пороге тоже даёт умолчание, мусор в уровне — users_default.

    creators — создатели главного пространства в комнатах v12+ (MSC4289): у
    них бесконечный уровень и в users их нет. Для v≤11 передавать пусто.
    """
    if user_id in creators:
        return True
    content = power_content if isinstance(power_content, dict) else {}
    key = CREATE_CHANNEL_KEY if kind == "channel" else CREATE_CHAT_KEY

    events = content.get("events")
    required = _as_level(events.get(key)) if isinstance(events, dict) else None
    if required is None:
        required = DEFAULT_CREATE_LEVEL

    users_default = _as_level(content.get("users_default"))
    if users_default is None:
        users_default = 0
    users = content.get("users")
    level = _as_level(users.get(user_id)) if isinstance(users, dict) else None
    if level is None:
        level = users_default
    return level >= required


def is_local_room(room_id: str, server_name: str) -> bool:
    """True если комната зарождена на этом homeserver.

    room_id имеет вид !localpart:origin_server, где origin_server - homeserver,
    на котором комната создана (неизменен). Ведущий ":" в суффиксе отсекает
    ложные совпадения по поддомену.
    """
    return bool(room_id) and room_id.endswith(":" + server_name)


# Все unicode-варианты дефиса/тире, которые надо считать одним символом:
# -(U+002D) ‑(U+2011) –(U+2013) —(U+2014) −(U+2212).
_DASHES = "-‑–—−"
_DASH_TABLE = {ord(d): "-" for d in _DASHES}


def _normalize(text: str) -> str:
    """casefold + унификация тире + схлопывание пробелов. Для сравнения имён."""
    text = text.translate(_DASH_TABLE)
    text = " ".join(text.split())
    return text.casefold()


def matches_query(name: str | None, query: str | None) -> bool:
    """True если имя компании содержит query.

    Сравнение регистро- и тире-независимое (casefold + унификация дефисов),
    пробелы схлопываются. Пустой/None query совпадает со всеми. None name
    совпадает только с пустым query.
    """
    if not query:
        return True
    if not name:
        return False
    return _normalize(query) in _normalize(name)


def deduplicate_companies(companies: list[dict]) -> list[dict]:
    """Дедупликация списка компаний по room_id, порядок сохраняется."""
    seen: set[str] = set()
    result: list[dict] = []
    for c in companies:
        rid = c.get("room_id")
        if rid is None or rid in seen:
            continue
        seen.add(rid)
        result.append(c)
    return result


def root_response(room_id: str | None, company: bool) -> dict:
    """Тело ответа GET /single_space/v1/root.

    ``company`` — класс инстанса (= ``auto_add_new``): компания, где все чаты
    живут в одном главном пространстве, или общий инстанс (users.liza.ru, bots,
    стенд). Клиент по нему включает гейт приглашений «кнопка у всех, без права —
    плашка» (задача 13, спека 2026-10-14-search-sections-and-company-invite-
    admin-only). Старый сервер поля не отдаёт — клиент читает это как false.
    """
    return {"exists": room_id is not None, "room_id": room_id, "company": bool(company)}


def pick_space_sender(power_content, joined, prefer=None) -> str | None:
    """Кто пишет m.space.child в главное пространство вместо ушедшего создателя.

    Автопривязку шлёт один «системный» отправитель — создатель главного
    пространства. Он деактивируется/уходит (на Laba — 22.01.2026), и каждый
    PUT получает 403 «not in room»: новые чаты молча перестают привязываться.
    Берём участника (joined) с самым высоким уровнем, которому хватает уровня
    на m.space.child (events[m.space.child], иначе state_default, иначе 50).
    Равные уровни — по user_id, чтобы выбор был стабильным. Некого — None.
    prefer (создатель главного) выигрывает, если он joined и его уровня хватает.
    """
    content = power_content if isinstance(power_content, dict) else {}
    events = content.get("events")
    required = _as_level(events.get("m.space.child")) if isinstance(events, dict) else None
    if required is None:
        required = _as_level(content.get("state_default"))
    if required is None:
        required = 50
    users_default = _as_level(content.get("users_default"))
    if users_default is None:
        users_default = 0
    users = content.get("users")
    users = users if isinstance(users, dict) else {}
    def level_of(user_id):
        level = _as_level(users.get(user_id))
        return users_default if level is None else level

    if prefer in joined and level_of(prefer) >= required:
        return prefer
    best = None
    for user_id in sorted(joined):
        level = _as_level(users.get(user_id))
        if level is None:
            level = users_default
        if level >= required and (best is None or level > best[0]):
            best = (level, user_id)
    return best[1] if best else None
