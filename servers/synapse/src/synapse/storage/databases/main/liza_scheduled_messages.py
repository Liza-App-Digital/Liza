"""Персистентная очередь и CAS переходы отложенных сообщений."""

import hashlib
import json
from typing import Any

from synapse.api.errors import SynapseError
from synapse.storage._base import SQLBaseStore
from synapse.storage.database import LoggingTransaction
from synapse.types import JsonDict

TABLE = "liza_scheduled_messages"
TXN_PREFIX = "liza_scheduled:"
COLUMNS = (
    "user_id",
    "room_id",
    "message_id",
    "version",
    "status",
    "payload",
    "audience",
    "dispatch_token",
    "event_id",
    "error",
    "next_attempt_ts",
    "created_ts",
)


def decode(row: tuple) -> JsonDict:
    result = dict(zip(COLUMNS, row))
    result["payload"] = json.loads(result["payload"])
    result["audience"] = json.loads(result["audience"])
    return result


def conflict() -> SynapseError:
    return SynapseError(409, "Scheduled message changed", "M_CONFLICT")


def membership_epochs_txn(
    txn: LoggingTransaction, room_id: str, members: dict[str, str]
) -> dict[str, str]:
    """Имя/аватар не меняют аудиторию; выход и повторный вход меняют её.

    replaces_state записывает сам Synapse при вычислении контекста события.
    Неполная история или чрезмерная цепочка не дают безопасного снимка.
    """
    result = {}
    for user_id, event_id in members.items():
        current = event_id
        epoch = event_id
        seen: set[str] = set()
        for _ in range(1000):
            if current in seen:
                break
            seen.add(current)
            txn.execute("SELECT json FROM event_json WHERE event_id = ?", (current,))
            row = txn.fetchone()
            if row is None:
                break
            event = json.loads(row[0])
            if event.get("room_id") != room_id or event.get("state_key") != user_id:
                break
            if event.get("content", {}).get("membership") != "join":
                result[user_id] = epoch
                break
            epoch = current
            current = event.get("unsigned", {}).get("replaces_state")
            if not current:
                result[user_id] = epoch
                break
        if user_id not in result:
            raise SynapseError(
                409, "Membership history unavailable", "blocked_needs_reencrypt"
            )
    return result


def persist_scheduled_event_txn(
    txn: LoggingTransaction, token: str, user_id: str, room_id: str, event_id: str
) -> None:
    """CAS внутри транзакции события: второй publisher откатывается целиком."""
    txn.execute(
        "SELECT audience, payload FROM liza_scheduled_messages WHERE dispatch_token = ? "
        "AND user_id = ? AND room_id = ? AND status = 'sending' AND event_id IS NULL",
        (token, user_id, room_id),
    )
    row = txn.fetchone()
    if row is None:
        raise conflict()
    audience, payload = (json.loads(value) for value in row)
    txn.execute(
        "SELECT event_id FROM current_state_events WHERE room_id = ? "
        "AND type = 'm.room.encryption' AND state_key = ''",
        (room_id,),
    )
    encryption = txn.fetchone()
    if bool(encryption) != (payload["type"] == "m.room.encrypted"):
        raise SynapseError(409, "Room encryption changed", "blocked_needs_reencrypt")
    if audience:
        # Проверяем снова в транзакции события: между подготовкой и persistence
        # могла измениться аудитория. Ни ciphertext, ни его ключи не публикуются.
        txn.execute(
            "SELECT c.state_key, c.event_id FROM current_state_events c "
            "INNER JOIN room_memberships m ON c.event_id = m.event_id "
            "WHERE c.room_id = ? AND c.type = 'm.room.member' AND m.membership = 'join'",
            (room_id,),
        )
        members = dict(txn.fetchall())
        if (
            membership_epochs_txn(txn, room_id, members) != audience["members"]
            or not encryption
            or encryption[0] != audience["encryption"]
        ):
            raise SynapseError(
                409, "Encryption audience changed", "blocked_needs_reencrypt"
            )
        keys = {}
        for member in members:
            if member in audience["local_members"]:
                txn.execute(
                    "SELECT device_id, key_json FROM e2e_device_keys_json WHERE user_id = ?",
                    (member,),
                )
                devices = [
                    (device_id, json.loads(value))
                    for device_id, value in txn.fetchall()
                ]
            else:
                txn.execute(
                    "SELECT user_id FROM device_lists_remote_resync WHERE user_id = ?",
                    (member,),
                )
                if txn.fetchone():
                    raise SynapseError(
                        409, "Device list unavailable", "blocked_needs_reencrypt"
                    )
                txn.execute(
                    "SELECT device_id, content FROM device_lists_remote_cache WHERE user_id = ?",
                    (member,),
                )
                devices = [
                    (device_id, json.loads(value).get("keys"))
                    for device_id, value in txn.fetchall()
                ]
            for device_id, device_keys in devices:
                if device_keys:
                    identity = json.dumps([member, device_id])
                    keys[identity] = hashlib.sha256(
                        json.dumps(device_keys.get("keys", {}), sort_keys=True).encode()
                    ).hexdigest()
        original = audience.get("origin_device")
        expected = {
            key: value
            for key, value in audience["keys"].items()
            if key != original or key in keys
        }
        if keys != expected:
            raise SynapseError(
                409, "Device audience changed", "blocked_needs_reencrypt"
            )
    txn.execute(
        "UPDATE liza_scheduled_messages SET event_id = ?, status = 'sent', "
        "version = version + 1, error = NULL, audience = '{}', payload = ? WHERE dispatch_token = ? "
        "AND user_id = ? AND room_id = ? AND status = 'sending' AND event_id IS NULL",
        (
            event_id,
            json.dumps({"type": payload["type"], "content": {}}),
            token,
            user_id,
            room_id,
        ),
    )
    if txn.rowcount != 1:
        raise conflict()


class LizaScheduledMessagesStore(SQLBaseStore):
    async def get_scheduled_membership_epochs(
        self, room_id: str, members: dict[str, str]
    ) -> dict[str, str]:
        return await self.db_pool.runInteraction(
            "scheduled_membership_epochs", membership_epochs_txn, room_id, members
        )

    async def get_scheduled_message(
        self, user_id: str, room_id: str, message_id: str
    ) -> JsonDict | None:
        row = await self.db_pool.simple_select_one(
            TABLE,
            {"user_id": user_id, "room_id": room_id, "message_id": message_id},
            COLUMNS,
            allow_none=True,
            desc="get_scheduled_message",
        )
        return decode(row) if row else None

    async def list_scheduled_messages(
        self, user_id: str, room_id: str
    ) -> list[JsonDict]:
        rows = await self.db_pool.execute(
            "list_scheduled_messages",
            "SELECT " + ", ".join(COLUMNS) + " FROM liza_scheduled_messages "
            "WHERE user_id = ? AND room_id = ? AND status NOT IN ('sent', 'cancelled') "
            "ORDER BY created_ts, message_id",
            user_id,
            room_id,
        )
        return [decode(row) for row in rows]

    async def create_scheduled_message(self, values: JsonDict) -> None:
        values = dict(values)
        values["payload"] = json.dumps(values["payload"])
        values["audience"] = json.dumps(values["audience"])
        await self.db_pool.simple_insert(TABLE, values, desc="create_scheduled_message")

    async def update_scheduled_message(self, old: JsonDict, **values: Any) -> None:
        for field in ("payload", "audience"):
            if field in values:
                values[field] = json.dumps(values[field])
        values["version"] = old["version"] + 1
        updated = await self.db_pool.simple_update(
            TABLE,
            {
                key: old[key]
                for key in ("user_id", "room_id", "message_id", "version", "status")
            },
            values,
            desc="update_scheduled_message",
        )
        if updated != 1:
            raise conflict()

    async def due_scheduled_messages(self, now: int) -> list[JsonDict]:
        rows = await self.db_pool.execute(
            "due_scheduled_messages",
            "SELECT " + ", ".join(COLUMNS) + " FROM liza_scheduled_messages "
            "WHERE status IN ('queued', 'sending') AND next_attempt_ts <= ? "
            "ORDER BY next_attempt_ts, created_ts LIMIT 100",
            now,
        )
        return [decode(row) for row in rows]
