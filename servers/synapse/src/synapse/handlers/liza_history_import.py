"""Снимок, авторизация и повторяемая запись истории через Synapse."""

import hashlib
import json
import re
from collections.abc import Mapping
from dataclasses import dataclass
from typing import IO, TYPE_CHECKING

from synapse import event_auth
from synapse.api.constants import (
    AccountDataTypes,
    EventTypes,
    Membership,
)
from synapse.api.errors import NotFoundError, SynapseError
from synapse.appservice import ApplicationService
from synapse.events import EventBase
from synapse.events.utils import SerializeEventConfig
from synapse.handlers.liza_history_access import (
    is_assistant_user,
    is_protected_history_room,
)
from synapse.handlers.liza_history_import_content import (
    IMPORT_FIELD,
    MEDIA_SLOTS,
    MEGOLM,
    SUPPORTED_TYPES,
    build_import_content,
    invalid_content,
    relation_event_ids,
    validate_encrypted_import,
)
from synapse.logging.context import defer_to_thread
from synapse.storage.database import LoggingTransaction
from synapse.types import JsonDict, Requester, create_requester
from synapse.types.state import StateFilter
from synapse.visibility import filter_and_transform_events_for_client

if TYPE_CHECKING:
    from synapse.server import HomeServer

MAX_ITEMS = 5000
RESULT_TYPE = "ru.liza.history_import.result"
HISTORY_IMPORT_USER_ID = "@aleksandr.novokshonov:synapse.liza.laba.prodamus.tech"
_CREATE = (EventTypes.Create, "")
_POWER = (EventTypes.PowerLevels, "")
_NAME = (EventTypes.Name, "")
_JOIN = (EventTypes.JoinRules, "")
_VISIBILITY = (EventTypes.RoomHistoryVisibility, "")
_ENCRYPTION = (EventTypes.RoomEncryption, "")
_ROOM_STATE = StateFilter.from_types(
    [_CREATE, _POWER, _NAME, _JOIN, _VISIBILITY, _ENCRYPTION]
)
_OPERATION_COLUMNS = ("requester", "manifest", "completed")
_MIME = re.compile(r"[a-zA-Z0-9!#$&^_.+-]{1,63}/[a-zA-Z0-9!#$&^_.+-]{1,63}")
_DIGEST = re.compile(r"[a-f0-9]{64}")


def _problem(code: str, message: str, status: int = 403) -> SynapseError:
    return SynapseError(status, message, f"LIZA_IMPORT_{code}")


def _changed() -> SynapseError:
    return _problem("CHANGED", "The import snapshot or room permissions changed", 409)


def _unsupported_room() -> SynapseError:
    return _problem(
        "UNSUPPORTED_ROOM",
        "Two different group chats are required",
    )


def _uploaded_digest(content: IO, limit: int) -> tuple[str, int]:
    digest = hashlib.sha256()
    size = 0
    content.seek(0)
    while chunk := content.read(1024 * 1024):
        size += len(chunk)
        if size > limit:
            raise invalid_content()
        digest.update(chunk)
    content.seek(0)
    return digest.hexdigest(), size


@dataclass
class RoomSnapshot:
    room_id: str
    members: set[str]
    state: dict[tuple[str, str], EventBase]

    @property
    def encrypted(self) -> bool:
        return _ENCRYPTION in self.state

    @property
    def name(self) -> str:
        event = self.state.get(_NAME)
        name = event.content.get("name") if event else None
        return name[:255] if isinstance(name, str) and name else self.room_id

    def power(self, user_id: str) -> int:
        return event_auth.get_user_power_level(user_id, self.state)

    def can_send(self, user_id: str, event_type: str) -> bool:
        return self.power(user_id) >= event_auth.get_send_level(
            event_type, None, self.state.get(_POWER)
        )


class LizaHistoryImport:
    def __init__(self, hs: "HomeServer", appservice: ApplicationService):
        self.hs = hs
        self.service = appservice
        self.service_user_id = appservice.sender.to_string()
        self.store = hs.get_datastores().main
        self.storage = hs.get_storage_controllers()
        self.locks = hs.get_worker_locks_handler()
        self.max_upload_size = hs.config.media.max_upload_size

    def _lock(self, room_id: str):
        return self.locks.acquire_lock("liza_history_import", room_id)

    def require_allowed_account(self, requester: Requester) -> None:
        if requester.user.to_string() != HISTORY_IMPORT_USER_ID:
            raise _problem(
                "NOT_ALLOWED", "History import is unavailable to this account"
            )

    async def menu(self, requester: Requester, room_id: str) -> JsonDict:
        user_id = requester.user.to_string()
        if not await self.store.check_local_user_in_room(user_id, room_id):
            raise NotFoundError()
        audiences = await self.store.db_pool.simple_select_list(
            table="liza_history_imports",
            keyvalues={"target_room_id": room_id, "completed": True},
            retcols=("audience",),
            desc="history_import_completed_audiences",
        )
        can_import = False
        if user_id == HISTORY_IMPORT_USER_ID:
            try:
                await self._room(room_id, user_id)
            except SynapseError as error:
                if error.errcode not in (
                    "LIZA_IMPORT_REQUIRES_MEMBERSHIP",
                    "LIZA_IMPORT_UNSUPPORTED_ROOM",
                ):
                    raise
            else:
                can_import = True
        return {
            "can_import": can_import,
            "has_imported_history": any(
                user_id in json.loads(audience) for (audience,) in audiences
            ),
        }

    async def _is_direct_room(self, room_id: str, members: set[str]) -> bool:
        for member in members:
            if not self.hs.is_mine_id(member):
                continue
            direct = await self.store.get_global_account_data_by_type_for_user(
                member, AccountDataTypes.DIRECT
            )
            if direct and any(
                isinstance(rooms, list) and room_id in rooms
                for rooms in direct.values()
            ):
                return True
        return await self.store.has_direct_invite_in_room(room_id)

    async def _room(self, room_id: str, user_id: str) -> RoomSnapshot:
        if not room_id.startswith("!"):
            raise invalid_content()
        if user_id not in await self.store.get_users_in_room(room_id):
            raise _problem("REQUIRES_MEMBERSHIP", "Room membership required")
        state = await self.storage.state.get_current_state(room_id, _ROOM_STATE)
        creation = state.get(_CREATE)
        members = set(await self.store.get_users_in_room(room_id))
        if user_id not in members:
            raise _problem("REQUIRES_MEMBERSHIP", "Room membership required")
        if (
            creation is None
            or creation.content.get("type") is not None
            or isinstance(creation.content.get("com.liza.chat.type"), str)
            or creation.content.get("com.liza.stories") is True
        ):
            raise _unsupported_room()
        if await self._is_direct_room(room_id, members):
            raise _unsupported_room()
        return RoomSnapshot(room_id, members, dict(state))

    async def _rooms(
        self, requester: Requester, target_id: str, source_id: str
    ) -> tuple[RoomSnapshot, RoomSnapshot, bool]:
        if target_id == source_id:
            raise _problem("UNSUPPORTED_ROOM", "The source and target must differ")
        user_id = requester.user.to_string()
        target = await self._room(target_id, user_id)
        source = await self._room(source_id, user_id)
        audience = target.members - {self.service_user_id}
        federated_copy = await self._is_federated_copy(target, audience)
        if not target.can_send(
            user_id,
            EventTypes.Encrypted
            if target.encrypted or federated_copy
            else EventTypes.Message,
        ) or (
            target.encrypted
            and target.state[_ENCRYPTION].content.get("algorithm") != MEGOLM
        ):
            raise _problem("UNAVAILABLE", "Cannot send imported events to the target")
        return target, source, federated_copy

    async def _is_federated_copy(
        self, target: RoomSnapshot, audience: set[str]
    ) -> bool:
        has_remote_members = any(
            not self.hs.is_mine_id(member) and not is_assistant_user(member)
            for member in audience
        )
        if await is_protected_history_room(self.store, target.room_id):
            if has_remote_members:
                raise _problem(
                    "REMOTE_AUDIENCE", "This room already has local-only imported history"
                )
            return False
        if has_remote_members:
            return True
        # Импорт без записи в liza_history_import_rooms использует федерацию.
        # Сохраняем этот режим, даже если удалённые участники вышли из группы.
        return bool(
            await self.store.db_pool.execute(
                "history_import_existing_federated_copy",
                "SELECT 1 FROM liza_history_imports WHERE target_room_id = ? LIMIT 1",
                target.room_id,
            )
        )

    def _authors(self, target: RoomSnapshot) -> list[str]:
        if target.encrypted:
            return []
        return sorted(
            user_id
            for user_id in target.members - {self.service_user_id}
            if self.hs.is_mine_id(user_id)
            and self.service.is_interested_in_user(user_id)
            and all(
                target.can_send(user_id, event_type) for event_type in SUPPORTED_TYPES
            )
        )

    async def _name(self, room: RoomSnapshot, user_id: str) -> str:
        member = await self.storage.state.get_current_state_event(
            room.room_id, EventTypes.Member, user_id
        )
        name = member.content.get("displayname") if member is not None else None
        return name[:255] if isinstance(name, str) and name.strip() else user_id

    async def check(
        self, requester: Requester, target_id: str, source_id: str
    ) -> JsonDict:
        target, source, federated_copy = await self._rooms(
            requester, target_id, source_id
        )
        audience = [
            {"user_id": member, "display_name": await self._name(target, member)}
            for member in sorted(target.members - {self.service_user_id})
        ]
        return {
            "source_name": source.name,
            "target_name": target.name,
            "audience": audience,
            "preserve_authors": [] if federated_copy else self._authors(target),
            "source_members": sorted(source.members),
            "target_encrypted": target.encrypted or federated_copy,
            "federated_copy": federated_copy,
            "mode": "timeline",
            "max_upload_size": self.max_upload_size,
        }

    async def _fetch_source(
        self, requester: Requester, room_id: str, ids: list[str]
    ) -> list[EventBase]:
        events = await self.store.get_events(ids)
        if len(events) != len(ids):
            raise _changed()
        ordered = [events[event_id] for event_id in ids]
        if any(
            event.room_id != room_id
            or event.is_state()
            or event.internal_metadata.is_redacted()
            for event in ordered
        ):
            raise _changed()
        visible = await filter_and_transform_events_for_client(
            self.storage, requester.user.to_string(), ordered
        )
        if len(visible) != len(ordered) or any(
            event.internal_metadata.is_redacted() for event in visible
        ):
            raise _changed()
        return visible

    async def _check_order(self, ids: list[str]) -> None:
        entries = await self.store.db_pool.simple_select_many_batch(
            table="events",
            column="event_id",
            iterable=ids,
            keyvalues={},
            retcols=("event_id", "topological_ordering", "stream_ordering"),
            desc="history_import_check_order",
        )
        if len(entries) != len(ids):
            raise _changed()
        ordered_ids = [
            event_id
            for event_id, _, _ in sorted(entries, key=lambda row: (row[1], row[2]))
        ]
        if ordered_ids != ids:
            raise _changed()

    async def _check_imported_audience(
        self, room_id: str, original: list[EventBase], audience: set[str]
    ) -> None:
        operation_ids = {
            metadata["operation_id"]
            for event in original
            if isinstance(metadata := event.content.get(IMPORT_FIELD), Mapping)
            and isinstance(metadata.get("operation_id"), str)
        }
        if not operation_ids:
            return
        rows = await self.store.db_pool.simple_select_many_batch(
            table="liza_history_imports",
            column="operation_id",
            iterable=operation_ids,
            keyvalues={"target_room_id": room_id},
            retcols=("audience",),
            desc="history_import_original_audience",
        )
        if any(not audience.issubset(json.loads(raw)) for (raw,) in rows):
            raise _problem(
                "OUTSIDE_AUDIENCE", "A target participant cannot read previously imported events"
            )

    async def _prepare(
        self,
        requester: Requester,
        target: RoomSnapshot,
        source: RoomSnapshot,
        request: JsonDict,
    ) -> JsonDict:
        items = request["items"]
        ids = [item["event_id"] for item in items]
        start, end = request["start_ts"], request["end_ts"]
        if not 0 < len(ids) <= MAX_ITEMS or len(set(ids)) != len(ids):
            raise _problem(
                "LIMIT", "Choose a period with a supported number of events", 400
            )
        if start is not None and end is not None and start > end:
            raise invalid_content()

        await self._check_order(ids)
        original = await self._fetch_source(requester, source.room_id, ids)
        audience = set(request["audience"])
        await self._check_imported_audience(source.room_id, original, audience)
        copy_encrypted = request["target_encrypted"]
        preserved = set() if copy_encrypted else set(self._authors(target))
        initiator = requester.user.to_string()
        fallback_sender = initiator
        if not copy_encrypted:
            fallback_types = {
                item["type"]
                for item, event in zip(items, original, strict=True)
                if event.sender not in preserved
            }
            if fallback_types and self._can_use_service(
                target, requester, fallback_types
            ):
                fallback_sender = self.service_user_id
        actors: dict[str, str] = {}
        media: dict[str, JsonDict] = {}
        entries = []
        for item, event in zip(items, original, strict=True):
            kind = item["type"]
            if kind not in SUPPORTED_TYPES or event.type not in (
                kind,
                EventTypes.Encrypted,
            ):
                raise _changed()
            ts = event.origin_server_ts
            if (start is not None and ts < start) or (end is not None and ts > end):
                raise _changed()
            if event.sender not in audience and not request["include_absent"]:
                raise _changed()
            if event.sender not in actors and event.sender not in preserved:
                actors[event.sender] = await self._name(source, event.sender)
            for slot, info in item["media"].items():
                if (
                    slot not in MEDIA_SLOTS
                    or _DIGEST.fullmatch(info["sha256"]) is None
                    or _MIME.fullmatch(info["content_type"]) is None
                    or not 0 < info["size"] <= self.max_upload_size
                    or (
                        copy_encrypted
                        and info["content_type"] != "application/octet-stream"
                    )
                ):
                    raise invalid_content()
                previous = media.setdefault(info["sha256"], info)
                if previous["size"] != info["size"]:
                    raise invalid_content()
            if item.get("fallback_reply", False) and item["media"]:
                raise invalid_content()
            sender = event.sender if event.sender in preserved else fallback_sender
            if not copy_encrypted and not target.can_send(sender, kind):
                raise _problem(
                    "UNAVAILABLE", "Cannot send imported events to the target"
                )
            entries.append(
                {
                    **item,
                    "source_sender": event.sender,
                    "source_ts": ts,
                    "sender": sender,
                }
            )

        return {
            **request,
            "items": entries,
            "target_room_id": target.room_id,
            "target_name": target.name,
            "source_name": source.name,
            "author_names": actors,
            "media": media,
        }

    def _can_use_service(
        self, target: RoomSnapshot, requester: Requester, types: set[str]
    ) -> bool:
        power_event = target.state.get(_POWER)
        invite_level = int(power_event.content.get("invite", 0)) if power_event else 0
        return all(
            target.can_send(self.service_user_id, event_type) for event_type in types
        ) and (
            self.service_user_id in target.members
            or target.power(requester.user.to_string()) >= invite_level
        )

    def _insert_txn(
        self,
        txn: LoggingTransaction,
        requester: Requester,
        target: RoomSnapshot,
        source: RoomSnapshot,
        manifest: JsonDict,
    ) -> None:
        for room in (target, source):
            if set(self.store.get_users_in_room_txn(txn, room.room_id)) != room.members:
                raise _changed()
            txn.execute(
                "SELECT type, event_id FROM current_state_events WHERE room_id = ? AND state_key = ''",
                (room.room_id,),
            )
            state_ids = dict(txn.fetchall())
            for etype, skey in (_CREATE, _POWER, _JOIN, _VISIBILITY, _ENCRYPTION):
                previous = room.state.get((etype, skey))
                if state_ids.get(etype) != (previous.event_id if previous else None):
                    raise _changed()

        txn.execute(
            "SELECT operation_id FROM liza_history_imports WHERE target_room_id = ? AND completed = FALSE",
            (target.room_id,),
        )
        if txn.fetchone():
            raise _changed()
        audience = json.dumps(manifest["audience"])
        if not manifest["federated_copy"]:
            txn.execute(
                "INSERT INTO liza_history_import_rooms (room_id, audience) VALUES (?, ?) ON CONFLICT DO NOTHING",
                (target.room_id, audience),
            )
        self.store.db_pool.simple_insert_txn(
            txn,
            "liza_history_imports",
            {
                "operation_id": manifest["operation_id"],
                "target_room_id": target.room_id,
                "source_room_id": source.room_id,
                "requester": requester.user.to_string(),
                "audience": audience,
                "manifest": json.dumps(
                    manifest, separators=(",", ":"), ensure_ascii=False
                ),
                "started_ts": self.hs.get_clock().time_msec(),
            },
        )

    async def _load(
        self,
        room_id: str,
        operation_id: str,
        requester: Requester,
        *,
        reader: bool = False,
    ) -> tuple[JsonDict, bool]:
        row = await self.store.db_pool.simple_select_one(
            table="liza_history_imports",
            keyvalues={"target_room_id": room_id, "operation_id": operation_id},
            retcols=_OPERATION_COLUMNS,
            allow_none=True,
            desc="history_import_load",
        )
        if not row:
            raise NotFoundError()
        owner, raw, completed = row
        manifest = json.loads(raw)
        user_id = requester.user.to_string()
        if not reader and owner != user_id:
            raise NotFoundError()
        if not await self.store.check_local_user_in_room(user_id, room_id):
            raise NotFoundError()
        if reader and (not completed or user_id not in manifest["audience"]):
            raise NotFoundError()
        return manifest, bool(completed)

    async def _event_id(self, operation_id: str, ordinal: int) -> str | None:
        return await self.store.db_pool.simple_select_one_onecol(
            table="liza_history_import_events",
            keyvalues={"operation_id": operation_id, "ordinal": ordinal},
            retcol="event_id",
            allow_none=True,
            desc="history_import_event_id",
        )

    async def _next_index(self, operation_id: str) -> int:
        def count(txn: LoggingTransaction) -> int:
            txn.execute(
                "SELECT COUNT(*) FROM liza_history_import_events WHERE operation_id = ? AND ordinal >= 0",
                (operation_id,),
            )
            row = txn.fetchone()
            assert row is not None
            return row[0]

        return await self.store.db_pool.runInteraction(
            "history_import_next_index", count
        )

    async def _describe(self, manifest: JsonDict, completed: bool) -> JsonDict:
        operation_id = manifest["operation_id"]
        result = {
            key: value
            for key, value in manifest.items()
            if key not in ("media", "author_names")
        }
        result["items"] = [
            {
                key: value
                for key, value in item.items()
                if key not in ("sender", "source_sender", "source_ts")
            }
            for item in manifest["items"]
        ]
        result["target_encrypted"] = manifest.get("target_encrypted", False)
        if result["target_encrypted"] and not completed:
            rows = await self.store.db_pool.simple_select_list(
                table="liza_history_import_events",
                keyvalues={"operation_id": operation_id},
                retcols=("ordinal", "event_id"),
                desc="history_import_encrypted_progress",
            )
            result["copied_event_ids"] = [event_id for _, event_id in sorted(rows)]
            result["author_names"] = manifest["author_names"]
            result["next_index"] = len(rows)
        else:
            result["next_index"] = await self._next_index(operation_id)
        result["completed"] = completed
        result["marker_event_id"] = await self._event_id(operation_id, -1)
        if completed:
            result["first_event_id"] = await self._event_id(operation_id, 0)
        return result

    async def begin(
        self, requester: Requester, room_id: str, request: JsonDict
    ) -> JsonDict:
        async with self._lock(room_id):
            try:
                manifest, completed = await self._load(
                    room_id, request["operation_id"], requester
                )
            except NotFoundError:
                async with self.locks.acquire_read_write_lock(
                    "liza_history_room_admission", room_id, write=True
                ):
                    target, source, federated_copy = await self._rooms(
                        requester, room_id, request["source_room_id"]
                    )
                    if request["mode"] != "timeline" or (
                        request["target_encrypted"] != (target.encrypted or federated_copy)
                    ):
                        raise _changed()
                    if sorted(request["audience"]) != sorted(
                        target.members - {self.service_user_id}
                    ):
                        raise _changed()
                    request["audience"] = sorted(request["audience"])
                    manifest = await self._prepare(requester, target, source, request)
                    manifest["federated_copy"] = federated_copy
                    await self.store.db_pool.runInteraction(
                        "history_import_begin",
                        self._insert_txn,
                        requester,
                        target,
                        source,
                        manifest,
                    )
                completed = False
            else:
                descriptor = await self._describe(manifest, completed)
                request["audience"] = sorted(request["audience"])
                if any(descriptor[key] != value for key, value in request.items()):
                    raise _changed()
                return descriptor
            return await self._describe(manifest, completed)

    async def operation_status(
        self, requester: Requester, room_id: str, *, include_completed: bool = False
    ) -> JsonDict | None:
        user_id = requester.user.to_string()
        if not await self.store.check_local_user_in_room(user_id, room_id):
            raise NotFoundError()

        def find_operation(txn: LoggingTransaction) -> tuple[str, bool] | None:
            txn.execute(
                """
                SELECT manifest, completed FROM liza_history_imports
                WHERE target_room_id = ? AND requester = ?
                  AND (completed = FALSE OR ?)
                ORDER BY completed, started_ts DESC, operation_id DESC
                LIMIT 1
                """,
                (room_id, user_id, include_completed),
            )
            return txn.fetchone()

        row = await self.store.db_pool.runInteraction(
            "history_import_operation_status", find_operation
        )
        if row is None:
            return None
        raw, completed = row
        return await self._describe(json.loads(raw), bool(completed))

    async def _recheck(self, requester: Requester, manifest: JsonDict) -> RoomSnapshot:
        target, _, federated_copy = await self._rooms(
            requester, manifest["target_room_id"], manifest["source_room_id"]
        )
        if federated_copy != manifest.get("federated_copy", False) or (
            (target.encrypted or federated_copy) != manifest.get("target_encrypted", False)
        ):
            raise _changed()
        if not set(manifest["audience"]).issubset(
            target.members - {self.service_user_id}
        ):
            raise _changed()
        return target

    async def _media_id(self, operation_id: str, digest: str) -> str | None:
        return await self.store.db_pool.simple_select_one_onecol(
            table="liza_history_import_media",
            keyvalues={"operation_id": operation_id, "sha256": digest},
            retcol="media_id",
            allow_none=True,
            desc="history_import_media_id",
        )

    def _uri(self, media_id: str) -> str:
        return f"mxc://{self.hs.hostname}/{media_id}"

    async def upload(
        self,
        requester: Requester,
        room_id: str,
        operation_id: str,
        digest: str,
        content: IO,
    ) -> JsonDict:
        async with self._lock(room_id):
            manifest, completed = await self._load(room_id, operation_id, requester)
            info = manifest["media"].get(digest)
            if info is None:
                raise invalid_content()
            media_id = await self._media_id(operation_id, digest)
            stored = await self.store.get_local_media(media_id) if media_id else None
            if stored is not None and stored.media_length is not None:
                return {"uri": self._uri(media_id)}
            if completed:
                raise _changed()
            await self._recheck(requester, manifest)
            if await defer_to_thread(
                self.hs.get_reactor(), _uploaded_digest, content, info["size"]
            ) != (digest, info["size"]):
                raise invalid_content()
            repo = self.hs.get_media_repository()
            uploader = self.service.sender
            if media_id is None:
                # Сначала фиксируем MXC и его ACL. После потери ответа используем этот же ID.
                # По суффиксу шлюз направляет запросы на копии в Synapse.
                mxc, _ = await repo.create_media_id(
                    uploader, media_id_suffix="-liza-history"
                )
                media_id = mxc.rsplit("/", 1)[1]
                await self.store.db_pool.simple_insert(
                    table="liza_history_import_media",
                    values={
                        "operation_id": operation_id,
                        "sha256": digest,
                        "media_id": media_id,
                    },
                    desc="history_import_reserve_media",
                )
            elif stored is None:
                # В импортируемых событиях истёкший резерв ещё не использовался.
                await self.store.store_local_media_id(
                    media_id, self.hs.get_clock().time_msec(), uploader
                )
            await repo.create_or_update_content(
                info["content_type"],
                None,
                content,
                info["size"],
                uploader,
                media_id=media_id,
            )
            return {"uri": self._uri(media_id)}

    def _service_requester(self, sender: str) -> Requester:
        return create_requester(
            sender, app_service=self.service, authenticated_entity=self.service_user_id
        )

    async def _join_service(self, requester: Requester, target: RoomSnapshot) -> None:
        if self.service_user_id in target.members:
            return
        user = self.service.sender
        async with self.locks.acquire_lock(
            "liza_history_import_service", self.service.id
        ):
            if not await self.store.get_user_by_id(self.service_user_id):
                await self.hs.get_registration_handler().appservice_register(
                    user.localpart, self.service.token
                )
        member_handler = self.hs.get_room_member_handler()
        await member_handler.update_membership(
            requester, user, target.room_id, Membership.INVITE, ratelimit=False
        )
        await member_handler.update_membership(
            self._service_requester(self.service_user_id),
            user,
            target.room_id,
            Membership.JOIN,
            ratelimit=False,
            require_consent=False,
        )

    async def _send(
        self,
        requester: Requester,
        target: RoomSnapshot,
        manifest: JsonDict,
        ordinal: int,
        event_type: str,
        sender: str,
        content: JsonDict,
        source_id: str | None,
        ts: int | None,
        **metadata: object,
    ) -> str:
        copy_encrypted = manifest.get("target_encrypted", False)
        federated_copy = manifest.get("federated_copy", False)
        sent_by_initiator = sender == requester.user.to_string()
        if sent_by_initiator:
            if not target.can_send(sender, event_type) or (
                copy_encrypted and event_type != EventTypes.Encrypted
            ):
                raise _changed()
        elif copy_encrypted:
            raise _changed()
        elif sender == self.service_user_id:
            if not self._can_use_service(target, requester, {event_type}):
                raise _problem(
                    "UNAVAILABLE", "The import account cannot write to this room"
                )
            await self._join_service(requester, target)
        elif (
            sender not in target.members
            or not self.service.is_interested_in_user(sender)
            or not target.can_send(sender, event_type)
        ):
            raise _changed()
        content[IMPORT_FIELD] = {
            "kind": "marker" if ordinal < 0 else "event",
            "mode": manifest["mode"],
            "operation_id": manifest["operation_id"],
            "ordinal": ordinal,
            **metadata,
        }
        if not federated_copy:
            content[IMPORT_FIELD]["source_event_id"] = source_id
        data = {
            "room_id": target.room_id,
            "sender": sender,
            "type": event_type,
            "content": content,
        }
        if ts is not None:
            data["origin_server_ts"] = ts
        event_handler = self.hs.get_event_creation_handler()
        event, _ = await event_handler.create_and_send_nonmember_event(
            requester if sent_by_initiator else self._service_requester(sender),
            data,
            ratelimit=False,
            txn_id=f"liza_history_import:{manifest['operation_id']}:{ordinal}",
            history_import=True,
        )
        persisted = await self._event_id(manifest["operation_id"], ordinal)
        if persisted != event.event_id:
            raise _changed()
        return event.event_id

    async def replay(
        self,
        requester: Requester,
        room_id: str,
        operation_id: str,
        ordinal: int,
        payload: Mapping,
    ) -> JsonDict:
        async with self._lock(room_id):
            manifest, completed = await self._load(room_id, operation_id, requester)
            existing = await self._event_id(operation_id, ordinal)
            if existing is not None:
                return {"event_id": existing}
            if (
                completed
                or not 0 <= ordinal < len(manifest["items"])
                or ordinal != await self._next_index(operation_id)
            ):
                raise _changed()
            target = await self._recheck(requester, manifest)
            item = manifest["items"][ordinal]
            (source,) = await self._fetch_source(
                requester, manifest["source_room_id"], [item["event_id"]]
            )
            if (
                source.sender != item["source_sender"]
                or source.origin_server_ts != item["source_ts"]
            ):
                raise _changed()

            media: dict[str, str] = {}
            for slot, info in item["media"].items():
                media_id = await self._media_id(operation_id, info["sha256"])
                stored = (
                    await self.store.get_local_media(media_id) if media_id else None
                )
                if (
                    stored is None
                    or stored.media_length != info["size"]
                    or stored.quarantined_by
                ):
                    raise _changed()
                media[slot] = self._uri(media_id)

            if manifest.get("target_encrypted", False):
                return {
                    "event_id": await self._replay_encrypted(
                        requester, target, manifest, item, source, ordinal, payload
                    )
                }

            # Содержимое открытого события берём с сервера. Для E2EE серверу доступен конверт.
            if source.type == EventTypes.Encrypted:
                original = dict(payload)
                if "m.relates_to" in source.content:
                    original["m.relates_to"] = source.content["m.relates_to"]
            else:
                original = source.content
            refs = relation_event_ids(original)
            if refs:
                rows = await self.store.db_pool.simple_select_many_batch(
                    table="liza_history_import_events",
                    column="source_event_id",
                    iterable=refs,
                    keyvalues={"operation_id": operation_id},
                    retcols=("source_event_id", "event_id", "ordinal"),
                    desc="history_import_relations",
                )
            else:
                rows = []
            edits = original.get("m.relates_to")
            if isinstance(edits, Mapping) and edits.get("rel_type") == "m.replace":
                for related_id, _, related_ordinal in rows:
                    if (
                        related_id == edits.get("event_id")
                        and manifest["items"][related_ordinal]["source_sender"]
                        != source.sender
                    ):
                        raise invalid_content()
            content, fallback = build_import_content(
                item["type"],
                original,
                {source_id: event_id for source_id, event_id, _ in rows},
                source.room_id,
                room_id,
                media,
                item.get("fallback_reply", False),
            )
            name = manifest["author_names"].get(source.sender)
            metadata: JsonDict = {}
            if name is not None:
                metadata["author_name"] = name
            if fallback:
                metadata["fallback_reply"] = True
            return {
                "event_id": await self._send(
                    requester,
                    target,
                    manifest,
                    ordinal,
                    item["type"],
                    item["sender"],
                    content,
                    source.event_id,
                    source.origin_server_ts,
                    **metadata,
                )
            }

    async def _replay_encrypted(
        self,
        requester: Requester,
        target: RoomSnapshot,
        manifest: JsonDict,
        item: JsonDict,
        source: EventBase,
        ordinal: int,
        payload: Mapping,
    ) -> str:
        fallback = item.get("fallback_reply", False)
        refs = validate_encrypted_import(
            payload, requester.device_id, item["type"], fallback
        )
        if refs:
            rows = await self.store.db_pool.simple_select_many_batch(
                table="liza_history_import_events",
                column="event_id",
                iterable=refs,
                keyvalues={"operation_id": manifest["operation_id"]},
                retcols=("ordinal",),
                desc="history_import_encrypted_relations",
            )
            if len(rows) != len(refs) or any(row[0] >= ordinal for row in rows):
                raise invalid_content()

        return await self._send(
            requester,
            target,
            manifest,
            ordinal,
            EventTypes.Encrypted,
            requester.user.to_string(),
            dict(payload),
            source.event_id,
            source.origin_server_ts,
            **({"fallback_reply": True} if fallback else {}),
        )

    async def finish(
        self, requester: Requester, room_id: str, operation_id: str
    ) -> JsonDict:
        async with self._lock(room_id):
            manifest, completed = await self._load(room_id, operation_id, requester)
            if not completed:
                target = await self._recheck(requester, manifest)
                if await self._next_index(operation_id) != len(manifest["items"]):
                    raise _changed()
                if manifest["mode"] == "archive" and not await self._event_id(
                    operation_id, -1
                ):
                    await self._send(
                        requester,
                        target,
                        manifest,
                        -1,
                        EventTypes.Message,
                        self.service_user_id,
                        {
                            "msgtype": "m.notice",
                            "body": "Импортирована история из "
                            + manifest["source_name"],
                        },
                        None,
                        None,
                        source_name=manifest["source_name"],
                    )
                await self.store.db_pool.simple_update_one(
                    table="liza_history_imports",
                    keyvalues={"operation_id": operation_id},
                    updatevalues={"completed": True},
                    desc="history_import_finish",
                )
            await self.hs.get_account_data_handler().add_account_data_for_user(
                requester.user.to_string(),
                RESULT_TYPE,
                {
                    "operation_id": operation_id,
                    "room_id": room_id,
                    "source_name": manifest["source_name"],
                    "imported": len(manifest["items"]),
                },
            )
            return await self._describe(manifest, True)

    async def archive(
        self,
        requester: Requester,
        room_id: str,
        operation_id: str,
        start: int,
        limit: int,
    ) -> JsonDict:
        manifest, _ = await self._load(room_id, operation_id, requester, reader=True)
        if manifest["mode"] != "archive":
            raise NotFoundError()
        return await self.read_page(requester, manifest, start, limit)

    async def read_page(
        self, requester: Requester, manifest: JsonDict, start: int, limit: int
    ) -> JsonDict:
        operation_id = manifest["operation_id"]

        def page(txn: LoggingTransaction) -> list[str]:
            txn.execute(
                """
                SELECT event_id FROM liza_history_import_events
                WHERE operation_id = ? AND ordinal >= ? ORDER BY ordinal LIMIT ?
                """,
                (operation_id, start, limit),
            )
            return [row[0] for row in txn.fetchall()]

        ids = await self.store.db_pool.runInteraction("history_import_archive", page)
        events = await self.store.get_events_as_list(ids)
        visible = await filter_and_transform_events_for_client(
            self.storage, requester.user.to_string(), events
        )
        now = self.hs.get_clock().time_msec()
        return {
            "events": await self.hs.get_event_client_serializer().serialize_events(
                visible, now, config=SerializeEventConfig(requester=requester)
            ),
            "next": start + len(ids)
            if start + len(ids) < len(manifest["items"])
            else None,
        }
