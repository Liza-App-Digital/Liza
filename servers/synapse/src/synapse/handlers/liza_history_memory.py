"""Подтверждённая передача текста копии в память группы, без новых событий Matrix."""

import hashlib
import hmac
import json
import os
from collections.abc import Mapping
from typing import Final

from canonicaljson import encode_canonical_json

from synapse.api.constants import EventTypes
from synapse.api.errors import NotFoundError
from synapse.handlers.liza_history_import import (
    LizaHistoryImport,
    RoomSnapshot,
    _changed,
    _problem,
)
from synapse.handlers.liza_history_import_content import invalid_content
from synapse.types import JsonDict, Requester
from synapse.visibility import filter_and_transform_events_for_client

ASSISTANT: Final = "@liza:bots.liza.ru"
_ENDPOINT: Final = "http://liza-memory.liza.svc:8080/internal/history-import"
_DOMAIN: Final = b"liza.history-import.v1\n"


class HistoryMemory:
    def __init__(self, imports: LizaHistoryImport):
        self.imports = imports
        self.key = os.environ.get("LIZA_HISTORY_MEMORY_KEY", "").encode()

    async def _target(self, requester: Requester, room_id: str) -> RoomSnapshot:
        self.imports.require_allowed_account(requester)
        user = requester.user.to_string()
        target = await self.imports._room(room_id, user)
        if target.power(user) < 100:
            raise _problem("REQUIRES_ADMIN", "Room admin required")
        if len(self.key) < 32 or target.encrypted or ASSISTANT not in target.members:
            raise _problem("UNAVAILABLE", "Assistant unavailable in this room")
        return target

    def _allowed(self, target: RoomSnapshot, audience: list[str]) -> bool:
        # Нельзя раскрыть прежнюю копию новому участнику через общую память.
        # Ассистент получает историю отдельно после подтверждения администратора.
        return (
            target.members - {self.imports.service_user_id, ASSISTANT}
        ) <= set(audience)

    async def operations(self, requester: Requester, room_id: str) -> JsonDict:
        target = await self._target(requester, room_id)
        rows = await self.imports.store.db_pool.simple_select_list(
            table="liza_history_imports",
            keyvalues={
                "target_room_id": room_id,
                "completed": True,
                "requester": requester.user.to_string(),
            },
            retcols=("started_ts", "operation_id", "audience"),
            desc="history_memory_operations",
        )
        operations = [
            op
            for _, op, audience in sorted(rows)
            if self._allowed(target, json.loads(audience))
        ]
        return {"operations": operations, "excluded": len(rows) - len(operations)}

    async def _manifest(
        self, requester: Requester, room_id: str, op: str
    ) -> tuple[RoomSnapshot, JsonDict]:
        target = await self._target(requester, room_id)
        manifest, completed = await self.imports._load(room_id, op, requester)
        if not completed or not self._allowed(target, manifest["audience"]):
            raise NotFoundError()
        return target, manifest

    async def page(
        self, requester: Requester, room_id: str, op: str, start: int
    ) -> JsonDict:
        _, manifest = await self._manifest(requester, room_id, op)
        total = len(manifest["items"])
        if not 0 <= start < total:
            raise invalid_content()
        result = await self.imports.read_page(requester, manifest, start, 100)
        result["total"] = total
        return result

    async def submit(
        self, requester: Requester, room_id: str, op: str, messages: list[JsonDict]
    ) -> JsonDict:
        if (
            not 1 <= len(messages) <= 30
            or sum(len(m["text"].encode()) for m in messages) > 400000
        ):
            raise invalid_content()
        target, manifest = await self._manifest(requester, room_id, op)
        ids = {m["event_id"] for m in messages}
        if len(ids) != len(messages):
            raise invalid_content()
        ids.update(m["edit_id"] for m in messages if m.get("edit_id"))
        store = self.imports.store
        records = await store.db_pool.simple_select_many_batch(
            table="liza_history_import_events",
            column="event_id",
            iterable=ids,
            keyvalues={"target_room_id": room_id, "operation_id": op},
            retcols=("event_id", "ordinal"),
            desc="history_memory_sources",
        )
        indices = dict(records)
        if set(indices) != ids or min(indices.values()) < 0:
            raise invalid_content()
        events = await store.get_events_as_list(list(ids))
        visible = await filter_and_transform_events_for_client(
            self.imports.storage, requester.user.to_string(), events
        )
        relations = {
            e.event_id: e.content.get("m.relates_to", {})
            for e in visible
            if e.room_id == room_id
            and e.content
            and not e.internal_metadata.is_redacted()
        }
        if set(relations) != ids or not all(
            isinstance(v, Mapping) for v in relations.values()
        ):
            raise _changed()

        # Клиент знает открытый текст. Происхождение, автор, время и связи — из журнала.
        items = manifest["items"]
        names = dict(manifest["author_names"])
        out = []
        for message in messages:
            eid = message["event_id"]
            item = items[indices[eid]]
            if (
                item["type"] not in (EventTypes.Message, "m.sticker")
                or relations[eid].get("rel_type") == "m.replace"
                or not message["text"].strip()
                or "\x00" in message["text"]
            ):
                raise invalid_content()
            author = item["source_sender"]
            edit = message.get("edit_id")
            if edit and (
                relations[edit].get("rel_type") != "m.replace"
                or relations[edit].get("event_id") != eid
                or items[indices[edit]]["source_sender"] != author
            ):
                raise invalid_content()
            if author not in names:
                names[author] = await self.imports._name(target, author)
            origin = [room_id, manifest["source_room_id"], item["event_id"]]
            out.append(
                {
                    "event_id": eid,
                    "origin": hashlib.sha256(encode_canonical_json(origin)).hexdigest(),
                    "author": author,
                    "name": names[author] or author,
                    "ts": item["source_ts"],
                    "kind": message["kind"],
                    "text": message["text"],
                }
            )

        body = {
            "room": room_id,
            "bot": ASSISTANT,
            "messages": out,
            "ts": self.imports.hs.get_clock().time_msec(),
        }
        signature = hmac.new(
            self.key, _DOMAIN + encode_canonical_json(body), hashlib.sha256
        ).hexdigest()
        try:
            result = await self.imports.hs.get_simple_http_client().put_json(
                _ENDPOINT, body, headers={b"X-Liza-History": [signature.encode()]}
            )
            added, existing = result["added"], result["existing"]
            if (
                type(added) is int
                and type(existing) is int
                and min(added, existing) >= 0
                and added + existing == len(out)
            ):
                return {"added": added, "existing": existing}
        except Exception:
            # Ответы и исключения транспорта не должны раскрыть содержимое.
            pass
        raise _problem("UNAVAILABLE", "History memory unavailable", 503)
