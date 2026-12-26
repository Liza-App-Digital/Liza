# SPDX-License-Identifier: AGPL-3.0-or-later

from collections.abc import Collection, Iterable, Mapping
from typing import TYPE_CHECKING, Final

from synapse.api.constants import EventTypes, Membership
from synapse.api.errors import AuthError
from synapse.events import FrozenEventV2, make_event_from_dict
from synapse.events.utils import clone_event
from synapse.handlers.liza_history_import_content import IMPORT_FIELD, VOICE_FIELD
from synapse.storage.database import make_in_list_sql_clause
from synapse.types import JsonDict, get_domain_from_id
from synapse.util.iterutils import batch_iter
from synapse.util.json import json_decoder

if TYPE_CHECKING:
    from synapse.events import EventBase
    from synapse.storage.databases.main import DataStore


HISTORY_ROOM_ADMISSION_LOCK: Final = "liza_history_room_admission"
HISTORY_IMPORT_AUTHOR_FIELD: Final = "ru.liza.history_import.author"
ASSISTANT_USER_ID: Final = "@liza:bots.liza.ru"
ASSISTANT_SERVER_NAME: Final = "bots.liza.ru"
LEGACY_IMPORTED_VOICE_ROOMS: Final = frozenset(
    {"!kOtmRlJufxfxAMFvoZ:synapse.liza.laba.prodamus.tech"}
)


def clone_event_with_legacy_imported_voice(event: "EventBase") -> "EventBase":
    """Возвращает копию события, восстанавливая маркер голосового у прежнего импорта."""
    if (
        event.room_id not in LEGACY_IMPORTED_VOICE_ROOMS
        or event.type != EventTypes.Message
        or event.internal_metadata.is_redacted()
        or IMPORT_FIELD not in event.content
    ):
        return clone_event(event)

    needs_top = (
        event.content.get("msgtype") == "m.audio" and VOICE_FIELD not in event.content
    )
    new_content = event.content.get("m.new_content")
    needs_nested = (
        isinstance(new_content, Mapping)
        and new_content.get("msgtype") == "m.audio"
        and VOICE_FIELD not in new_content
    )
    if not needs_top and not needs_nested:
        return clone_event(event)

    # Вычисляем оригинальный event_id до модификации content, чтобы не менять ID.
    original_event_id = event.event_id
    event_dict = dict(event.get_dict())
    content = dict(event.content)
    if needs_top:
        content[VOICE_FIELD] = {}
    if needs_nested and isinstance(new_content, Mapping):
        updated_new_content = dict(new_content)
        updated_new_content[VOICE_FIELD] = {}
        content["m.new_content"] = updated_new_content
    event_dict["content"] = content

    new_event = make_event_from_dict(
        event_dict, event.room_version, event.internal_metadata.get_dict()
    )
    if isinstance(new_event, FrozenEventV2):
        new_event._event_id = original_event_id
    new_event.internal_metadata.stream_ordering = (
        event.internal_metadata.stream_ordering
    )
    new_event.internal_metadata.instance_name = event.internal_metadata.instance_name
    new_event.internal_metadata.outlier = event.internal_metadata.outlier
    new_event.internal_metadata.redacted_by = event.internal_metadata.redacted_by
    return new_event


def is_assistant_user(user_id: str | None) -> bool:
    return user_id == ASSISTANT_USER_ID


def is_assistant_server(server_name: str | None) -> bool:
    return server_name == ASSISTANT_SERVER_NAME


async def get_assistant_admitted_rooms(
    store: "DataStore", room_ids: Collection[str]
) -> set[str]:
    """Возвращает защищённые комнаты, где ассистент сейчас приглашён или состоит."""
    if not room_ids:
        return set()
    admitted: set[str] = set()
    for batch in batch_iter(room_ids, 500):
        clause, args = make_in_list_sql_clause(
            store.database_engine, "room_id", batch
        )
        rows = await store.db_pool.execute(
            "get_assistant_admitted_rooms",
            f"""
            SELECT DISTINCT room_id
            FROM current_state_events
            WHERE type = ? AND state_key = ? AND membership IN (?, ?)
              AND {clause}
            """,
            EventTypes.Member,
            ASSISTANT_USER_ID,
            Membership.JOIN,
            Membership.INVITE,
            *args,
        )
        admitted.update(room_id for (room_id,) in rows)
    return admitted


async def is_assistant_admitted_to_room(store: "DataStore", room_id: str) -> bool:
    return bool(await get_assistant_admitted_rooms(store, (room_id,)))


async def is_protected_history_room(store: "DataStore", room_id: str) -> bool:
    return (
        await store.db_pool.simple_select_one_onecol(
            "liza_history_import_rooms",
            {"room_id": room_id},
            "room_id",
            allow_none=True,
            desc="is_protected_history_room",
        )
        is not None
    )


async def assert_federation_allowed_for_history_room(
    store: "DataStore",
    room_id: str,
    *,
    target_server: str | None = None,
    target_user_id: str | None = None,
    require_admitted: bool = True,
) -> None:
    if not await is_protected_history_room(store, room_id):
        return
    if target_user_id is not None:
        if is_assistant_user(target_user_id) and (
            target_server is None or is_assistant_server(target_server)
        ):
            if not require_admitted or await is_assistant_admitted_to_room(
                store, room_id
            ):
                return
    elif target_server is not None and is_assistant_server(target_server):
        if not require_admitted or await is_assistant_admitted_to_room(store, room_id):
            return
    raise AuthError(403, "Federation is disabled in this room")


async def is_federation_pdu_allowed_for_history_room(
    store: "DataStore",
    room_id: str,
    origin: str,
    event: "EventBase",
) -> bool:
    if not await is_protected_history_room(store, room_id):
        return True
    if not (is_assistant_server(origin) and is_assistant_user(event.sender)):
        return False
    if (
        event.type == EventTypes.Member
        and event.state_key != ASSISTANT_USER_ID
        and event.content.get("membership") in (Membership.JOIN, Membership.INVITE)
    ):
        return False
    return await is_assistant_admitted_to_room(store, room_id)


async def filter_outbound_pdus_for_history_rooms(
    store: "DataStore",
    destination: str,
    pdus: list["EventBase"],
) -> list["EventBase"]:
    if not pdus:
        return pdus
    protected_rooms = await get_protected_history_rooms(
        store, {pdu.room_id for pdu in pdus}
    )
    if not protected_rooms:
        return pdus
    if not is_assistant_server(destination):
        return [pdu for pdu in pdus if pdu.room_id not in protected_rooms]

    admitted_rooms = await get_assistant_admitted_rooms(store, protected_rooms)
    protected_pdus = [pdu for pdu in pdus if pdu.room_id in protected_rooms]
    imported_ids = await get_imported_event_ids(store, protected_pdus)

    def _allow(pdu: "EventBase") -> bool:
        if pdu.room_id not in protected_rooms:
            return True
        if pdu.event_id in imported_ids or IMPORT_FIELD in pdu.content:
            return False
        if pdu.room_id in admitted_rooms:
            return True
        # Пропускаем собственное событие членства ассистента (например, исключение
        # или выход), чтобы сервер ботов получил актуальный статус участия.
        return pdu.type == EventTypes.Member and pdu.state_key == ASSISTANT_USER_ID

    return [pdu for pdu in pdus if _allow(pdu)]


async def get_protected_history_rooms(
    store: "DataStore", room_ids: Collection[str]
) -> set[str]:
    # Отсутствие защиты нельзя кешировать, поскольку её включают на другом воркере.
    rows = await store.db_pool.simple_select_many_batch(
        "liza_history_import_rooms",
        "room_id",
        room_ids,
        ("room_id",),
        desc="get_protected_history_rooms",
    )
    return {room_id for (room_id,) in rows}


async def get_imported_event_ids(
    store: "DataStore", events: Iterable["EventBase"]
) -> set[str]:
    events = tuple(events)
    protected_rooms = await get_protected_history_rooms(
        store, {event.room_id for event in events}
    )
    rows = await store.db_pool.simple_select_many_batch(
        "liza_history_import_events",
        "event_id",
        (
            event.event_id
            for event in events
            if event.room_id in protected_rooms or IMPORT_FIELD in event.content
        ),
        ("event_id",),
        desc="get_imported_event_ids",
    )
    return {event_id for (event_id,) in rows}


async def get_history_import_event_access(
    store: "DataStore",
    user_id: str,
    events: Collection["EventBase"],
    *,
    include_authors: bool,
) -> tuple[set[str], set[str], dict[str, JsonDict]]:
    """Возвращает ограничения видимости и исходных авторов доступных копий."""
    baselines = dict(
        await store.db_pool.simple_select_many_batch(
            "liza_history_import_rooms",
            "room_id",
            {event.room_id for event in events},
            ("room_id", "audience"),
            desc="get_history_import_room_audiences",
        )
    )
    denied_event_ids: set[str] = set()
    copies_by_operation: dict[str, list[tuple[str, int]]] = {}
    # Проверяем текущее членство вместе с правами операции, даже если локальный
    # кеш состояния ещё не видел выход пользователя из чата.
    event_ids = (
        event.event_id
        for event in events
        if event.room_id in baselines or IMPORT_FIELD in event.content
    )
    for batch in batch_iter(event_ids, 500):
        clause, args = make_in_list_sql_clause(
            store.database_engine, "e.event_id", batch
        )
        rows = await store.db_pool.execute(
            "get_history_import_event_audiences",
            f"""
            SELECT e.event_id, i.audience, m.user_id, e.operation_id, e.ordinal
            FROM liza_history_import_events AS e
            LEFT JOIN liza_history_imports AS i
                ON i.operation_id = e.operation_id AND i.target_room_id = e.target_room_id
            LEFT JOIN local_current_membership AS m
                ON m.room_id = e.target_room_id AND m.user_id = ? AND m.membership = ?
            WHERE {clause}
            """,
            user_id,
            Membership.JOIN,
            *args,
        )
        audience_checks: dict[str, bool] = {}
        for event_id, audience, joined_user, operation_id, ordinal in rows:
            if joined_user is None or audience is None:
                denied_event_ids.add(event_id)
                continue
            if audience not in audience_checks:
                audience_checks[audience] = user_id in json_decoder.decode(audience)
            if not audience_checks[audience]:
                denied_event_ids.add(event_id)
            elif include_authors and ordinal >= 0:
                copies_by_operation.setdefault(operation_id, []).append(
                    (event_id, ordinal)
                )

    joined_history_rooms = {
        room_id
        for room_id, audience in baselines.items()
        if user_id not in json_decoder.decode(audience)
    }
    authors = await _get_imported_authors(store, copies_by_operation)
    return denied_event_ids, joined_history_rooms, authors


async def _get_imported_authors(
    store: "DataStore", copies_by_operation: dict[str, list[tuple[str, int]]]
) -> dict[str, JsonDict]:
    if not copies_by_operation:
        return {}
    # Читаем снимок один раз на операцию. Авторство сохраняется даже после
    # удаления события из исходной группы.
    operations = await store.db_pool.simple_select_many_batch(
        "liza_history_imports",
        "operation_id",
        copies_by_operation,
        ("operation_id", "target_room_id", "manifest"),
        desc="get_history_import_original_authors",
    )
    authors: dict[str, JsonDict] = {}
    members_by_room: dict[str, set[str]] = {}
    for operation_id, room_id, manifest in operations:
        items = json_decoder.decode(manifest)["items"]
        if room_id not in members_by_room:
            members_by_room[room_id] = set(await store.get_users_in_room(room_id))
        for event_id, ordinal in copies_by_operation[operation_id]:
            if ordinal >= len(items):
                continue
            author_id = items[ordinal].get("source_sender")
            if isinstance(author_id, str):
                authors[event_id] = {
                    "user_id": author_id,
                    "joined": author_id in members_by_room[room_id],
                }
    return authors


async def get_history_import_media_access(
    store: "DataStore",
    media_id: str,
    user_id: str | None,
    *,
    federation_origin: str | None = None,
) -> bool | None:
    """Возвращает None для обычного медиа и решение по доступу для копии."""
    if federation_origin is not None:
        rows = await store.db_pool.execute(
            "get_federated_history_import_media_access",
            """
            SELECT i.target_room_id, i.audience, i.manifest
            FROM liza_history_import_media AS media
            LEFT JOIN liza_history_imports AS i ON i.operation_id = media.operation_id
            WHERE media.media_id = ?
            """,
            media_id,
        )
        if not rows:
            return None
        ((room_id, audience, manifest),) = rows
        if room_id is None or audience is None or manifest is None:
            return False
        options = json_decoder.decode(manifest)
        if options.get("federated_copy") is not True or (
            options.get("target_encrypted") is not True
        ):
            return False
        allowed = set(json_decoder.decode(audience))
        return any(
            member in allowed and get_domain_from_id(member) == federation_origin
            for member in await store.get_users_in_room(room_id)
        )

    rows = await store.db_pool.execute(
        "get_history_import_media_access",
        """
        SELECT i.audience, m.user_id
        FROM liza_history_import_media AS media
        LEFT JOIN liza_history_imports AS i ON i.operation_id = media.operation_id
        LEFT JOIN local_current_membership AS m
            ON m.room_id = i.target_room_id AND m.user_id = ? AND m.membership = ?
        WHERE media.media_id = ?
        """,
        user_id,
        Membership.JOIN,
        media_id,
    )
    if not rows:
        return None

    ((audience, joined_user),) = rows
    return (
        joined_user is not None
        and audience is not None
        and joined_user in json_decoder.decode(audience)
    )
