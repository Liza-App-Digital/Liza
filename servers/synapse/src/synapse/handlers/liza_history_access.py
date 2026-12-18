# SPDX-License-Identifier: AGPL-3.0-or-later

from collections.abc import Collection, Iterable
from typing import TYPE_CHECKING, Final

from synapse.api.constants import Membership
from synapse.api.errors import AuthError
from synapse.handlers.liza_history_import_content import IMPORT_FIELD
from synapse.storage.database import make_in_list_sql_clause
from synapse.types import JsonDict, get_domain_from_id
from synapse.util.iterutils import batch_iter
from synapse.util.json import json_decoder

if TYPE_CHECKING:
    from synapse.events import EventBase
    from synapse.storage.databases.main import DataStore


HISTORY_ROOM_ADMISSION_LOCK: Final = "liza_history_room_admission"
HISTORY_IMPORT_AUTHOR_FIELD: Final = "ru.liza.history_import.author"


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
    store: "DataStore", room_id: str
) -> None:
    if await is_protected_history_room(store, room_id):
        raise AuthError(403, "Federation is disabled in this room")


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
