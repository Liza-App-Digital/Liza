"""Личная очередь сообщений с проверкой прав в момент публикации."""

import hashlib
import json
import logging
import re
import secrets
from typing import TYPE_CHECKING

from synapse import event_auth
from synapse.api.constants import (
    AccountDataTypes,
    EventTypes,
    Membership,
    PresenceState,
    UserTypes,
)
from synapse.api.errors import Codes, NotFoundError, SynapseError
from synapse.metrics.background_process_metrics import wrap_as_background_process
from synapse.storage.databases.main.liza_scheduled_messages import (
    TABLE,
    TXN_PREFIX,
    conflict,
)
from synapse.types import JsonDict, Requester, UserID, create_requester
from synapse.types.state import StateFilter
from synapse.util.duration import Duration

if TYPE_CHECKING:
    from synapse.server import HomeServer

logger = logging.getLogger(__name__)
MEGOLM = "m.megolm.v1.aes-sha2"


def problem(error: str, code: int = 400) -> SynapseError:
    return SynapseError(code, "Scheduled message cannot be processed", error)


def public_message(row: JsonDict) -> JsonDict:
    result = {
        "id": row["message_id"],
        "version": row["version"],
        "status": row["status"],
        **row["payload"],
    }
    for key in ("error", "event_id"):
        if row[key] is not None:
            result[key] = row[key]
    return result


class LizaScheduledMessagesHandler:
    def __init__(self, hs: "HomeServer"):
        self.hs = hs
        self.store = hs.get_datastores().main
        self.clock = hs.get_clock()
        self.locks = hs.get_worker_locks_handler()
        self._running = False
        if hs.config.worker.run_background_tasks:
            self.clock.looping_call(self.dispatch, Duration(seconds=1))

    def _lock(self, user_id: str, room_id: str, message_id: str):
        key = hashlib.sha256(
            json.dumps([user_id, room_id, message_id]).encode()
        ).hexdigest()
        return self.locks.acquire_lock("liza_scheduled", key)

    async def _account(self, user_id: str) -> None:
        user = await self.store.get_user_by_id(user_id)
        if (
            user is None
            or user.is_deactivated
            or user.locked
            or user.suspended
            or user.is_shadow_banned
            or not user.approved
        ):
            raise problem("account_unavailable", 403)

    def _validate(self, data: JsonDict, *, future: bool = True) -> None:
        if data.get("type") not in (
            EventTypes.Message,
            EventTypes.Encrypted,
        ) or not isinstance(data.get("content"), dict):
            raise problem(Codes.BAD_JSON)
        if len(json.dumps(data, ensure_ascii=False).encode()) > 60000:
            raise problem(Codes.TOO_LARGE, 413)
        send_at = data.get("send_at")
        online = data.get("online_user_id")
        if (send_at is None) == (online is None):
            raise problem(Codes.BAD_JSON)
        if send_at is not None and (
            type(send_at) is not int
            or send_at < 0
            or send_at > 253402300799999
            or (future and send_at <= self.clock.time_msec())
        ):
            raise problem("invalid_send_at")
        if online is not None:
            if not isinstance(online, str) or not UserID.is_valid(online):
                raise problem(Codes.BAD_JSON)
        content = data["content"]
        if data["type"] == EventTypes.Encrypted:
            if content.get("algorithm") != MEGOLM or any(
                not isinstance(content.get(key), str) or not content[key]
                for key in ("ciphertext", "session_id", "sender_key", "device_id")
            ):
                raise problem(Codes.BAD_JSON)
        elif not isinstance(content.get("body"), str) or not isinstance(
            content.get("msgtype"), str
        ):
            raise problem(Codes.BAD_JSON)

    async def _snapshot(self, user_id: str, room_id: str, data: JsonDict) -> JsonDict:
        await self._account(user_id)
        if await self.store.is_partial_state_room(room_id):
            raise problem("blocked_needs_reencrypt", 409)
        state = await self.hs.get_storage_controllers().state.get_current_state(
            room_id,
            StateFilter.from_types(
                [
                    (EventTypes.Member, None),
                    (EventTypes.Create, ""),
                    (EventTypes.PowerLevels, ""),
                    (EventTypes.RoomEncryption, ""),
                ]
            ),
        )
        members = {
            key: event.event_id
            for (event_type, key), event in state.items()
            if event_type == EventTypes.Member
            and event.content.get("membership") == Membership.JOIN
        }
        if user_id not in members:
            raise problem("membership_required", 403)
        if event_auth.get_user_power_level(user_id, state) < event_auth.get_send_level(
            data["type"], None, state.get((EventTypes.PowerLevels, ""))
        ):
            raise problem("cannot_send", 403)
        encryption = state.get((EventTypes.RoomEncryption, ""))
        if bool(encryption) != (data["type"] == EventTypes.Encrypted):
            raise problem("blocked_needs_reencrypt", 409)
        online = data.get("online_user_id")
        if online is not None:
            direct = await self.store.get_global_account_data_by_type_for_user(
                user_id, AccountDataTypes.DIRECT
            )
            direct_rooms = direct.get(online, []) if direct else []
            if (
                set(members) != {user_id, online}
                or online == user_id
                or (
                    room_id not in direct_rooms
                    and not await self.store.has_direct_invite_in_room(room_id)
                )
            ):
                raise problem("online_requires_direct_room", 403)
            await self._require_human(online)
            if (
                not self.hs.config.server.presence_enabled
                or not await self._presence_visible(online, user_id)
            ):
                raise problem("presence_not_visible", 403)
        if not encryption:
            return {}
        if encryption.content.get("algorithm") != MEGOLM:
            raise problem("blocked_needs_reencrypt", 409)
        keys: JsonDict = {}
        remote = {member for member in members if not self.hs.is_mine_id(member)}
        missing, cached = await self.store.get_user_devices_from_cache(remote, [])
        if missing:
            raise problem("blocked_needs_reencrypt", 409)
        for member in members:
            if member in remote:
                devices = cached[member].values()
            else:
                _, devices = await self.store.get_e2e_device_keys_for_federation_query(
                    member
                )
            for device in devices:
                device_keys = device.get("keys")
                if device_keys:
                    identity = json.dumps([member, device["device_id"]])
                    keys[identity] = hashlib.sha256(
                        json.dumps(device_keys.get("keys", {}), sort_keys=True).encode()
                    ).hexdigest()
        return {
            "members": await self.store.get_scheduled_membership_epochs(
                room_id, members
            ),
            "keys": keys,
            "encryption": encryption.event_id,
            "local_members": sorted(set(members) - remote),
        }

    async def _require_human(self, user_id: str) -> None:
        user = UserID.from_string(user_id)
        if user.domain == "bots.liza.ru" or user.localpart in {
            "liza",
            "botfather",
            "bot_father",
        }:
            raise problem("online_requires_human", 403)
        if self.hs.is_mine(user):
            target = await self.store.get_user_by_id(user_id)
            role = await self.store.get_global_account_data_by_type_for_user(
                user_id, "com.liza.user_role"
            )
            if (
                target is None
                or target.user_type == UserTypes.BOT
                or target.appservice_id is not None
                or (role and role.get("role") == "ai")
            ):
                raise problem("online_requires_human", 403)
        else:
            # Используем существующий подписанный federation API ролей Liza.
            # Неизвестный ответ не превращаем в доказательство «человек».
            try:
                response = await self.hs.get_federation_http_client().get_json(
                    destination=user.domain,
                    path="/_matrix/federation/v1/com.liza/user_roles_batch",
                    args={"user_ids": user_id},
                    timeout=5000,
                )
            except Exception:
                raise problem("online_identity_unavailable", 503) from None
            roles = response.get("roles") if isinstance(response, dict) else None
            role = roles.get(user_id) if isinstance(roles, dict) else None
            if not isinstance(role, dict) or not isinstance(role.get("code"), str):
                raise problem("online_identity_unavailable", 503)
            if role["code"] == "ai":
                raise problem("online_requires_human", 403)

    @staticmethod
    def _check_audience(old: JsonDict, current: JsonDict) -> None:
        # Logout исходного устройства сохраняет задание. Остальные изменения
        # состава устройств требуют подтверждения доверенного клиента.
        keys = current.get("keys", {})
        expected = {
            key: value
            for key, value in old.get("keys", {}).items()
            if key != old.get("origin_device") or key in keys
        }
        if (
            old.get("members") != current.get("members")
            or old.get("encryption") != current.get("encryption")
            or expected != keys
        ):
            raise problem("blocked_needs_reencrypt", 409)

    @staticmethod
    def _audience_token(audience: JsonDict) -> str:
        return hashlib.sha256(json.dumps(audience, sort_keys=True).encode()).hexdigest()

    async def audience(self, requester: Requester, room_id: str) -> JsonDict:
        snapshot = await self._snapshot(
            requester.user.to_string(), room_id, {"type": EventTypes.Encrypted}
        )
        return {"audience_token": self._audience_token(snapshot)}

    async def list(self, requester: Requester, room_id: str) -> JsonDict:
        rows = await self.store.list_scheduled_messages(
            requester.user.to_string(), room_id
        )
        return {"messages": [public_message(row) for row in rows]}

    async def put(
        self, requester: Requester, room_id: str, message_id: str, data: JsonDict
    ) -> JsonDict:
        user_id = requester.user.to_string()
        if not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", message_id):
            raise problem(Codes.BAD_JSON)
        async with self._lock(user_id, room_id, message_id):
            old = await self.store.get_scheduled_message(user_id, room_id, message_id)
            if old:
                return public_message(old)
            data = dict(data)
            token = data.pop("audience_token", None)
            self._validate(data)
            audience = await self._snapshot(user_id, room_id, data)
            if audience:
                if token != self._audience_token(audience):
                    raise problem("blocked_needs_reencrypt", 409)
                audience["origin_device"] = json.dumps([user_id, requester.device_id])
            now = self.clock.time_msec()
            row = {
                "user_id": user_id,
                "room_id": room_id,
                "message_id": message_id,
                "version": 1,
                "status": "queued",
                "payload": data,
                "audience": audience,
                "dispatch_token": secrets.token_hex(32),
                "event_id": None,
                "error": None,
                "next_attempt_ts": data.get("send_at") or now,
                "created_ts": now,
            }
            async with self.locks.acquire_lock("liza_scheduled_quota", user_id):
                counts = await self.store.db_pool.execute(
                    "scheduled_quota",
                    "SELECT room_id FROM liza_scheduled_messages WHERE user_id = ? "
                    "AND status NOT IN ('sent', 'cancelled')",
                    user_id,
                )
                if (
                    len(counts) >= 1000
                    or sum(item[0] == room_id for item in counts) >= 100
                ):
                    raise problem("queue_full", 429)
                await self.store.create_scheduled_message(row)
        if self.hs.config.worker.run_background_tasks:
            self.hs.run_as_background_process("scheduled_after_put", self.dispatch)
        return public_message(row)

    async def update(
        self, requester: Requester, room_id: str, message_id: str, body: JsonDict
    ) -> JsonDict:
        user_id = requester.user.to_string()
        async with self._lock(user_id, room_id, message_id):
            old = await self.store.get_scheduled_message(user_id, room_id, message_id)
            if not old:
                raise NotFoundError()
            if body["version"] != old["version"] or old["status"] not in (
                "queued",
                "failed",
            ):
                raise conflict()
            action = body["action"]
            if action == "cancel":
                await self.store.update_scheduled_message(
                    old,
                    status="cancelled",
                    error=None,
                    payload={"type": old["payload"]["type"], "content": {}},
                    audience={},
                )
            else:
                data = dict(old["payload"])
                changes = {
                    key: value
                    for key, value in body.items()
                    if key not in ("version", "action", "audience_token")
                }
                if (
                    "send_at" in changes
                    or "online_user_id" in changes
                    or action == "send"
                ):
                    data.pop("send_at", None)
                    data.pop("online_user_id", None)
                data.update(changes)
                if action == "send":
                    data["send_at"] = self.clock.time_msec()
                self._validate(
                    data,
                    future=action != "send"
                    and ("send_at" in changes or "online_user_id" in changes),
                )
                audience = await self._snapshot(user_id, room_id, data)
                renewed = (
                    "content" in changes
                    and changes["content"] != old["payload"]["content"]
                )
                if (
                    audience
                    and renewed
                    and body.get("audience_token") != self._audience_token(audience)
                ):
                    raise problem("blocked_needs_reencrypt", 409)
                if not renewed:
                    self._check_audience(old["audience"], audience)
                if audience:
                    audience["origin_device"] = (
                        old["audience"].get("origin_device")
                        if not renewed
                        else json.dumps([user_id, requester.device_id])
                    )
                await self.store.update_scheduled_message(
                    old,
                    payload=data,
                    audience=audience,
                    status="queued",
                    error=None,
                    next_attempt_ts=data.get("send_at") or self.clock.time_msec(),
                )
            row = await self.store.get_scheduled_message(user_id, room_id, message_id)
        assert row is not None
        if action == "send":
            await self._dispatch_one(row)
            row = await self.store.get_scheduled_message(user_id, room_id, message_id)
            assert row is not None
        return public_message(row)

    async def _presence_visible(self, observed: str, observer: str) -> bool:
        try:
            return await self.hs.get_presence_handler().is_visible(
                UserID.from_string(observed), UserID.from_string(observer)
            )
        except NotImplementedError:
            # Очередь разбирает background_worker, а is_visible есть только у
            # writer'а присутствия. Правило PresenceHandler — общая комната.
            observer_rooms = await self.store.get_rooms_for_user(observer)
            observed_rooms = await self.store.get_rooms_for_user(observed)
            return bool(observer_rooms & observed_rooms)

    @wrap_as_background_process("liza_scheduled_dispatch")
    async def dispatch(self) -> None:
        if self._running:
            return
        self._running = True
        try:
            due_at = self.clock.time_msec()
            # Дренируем backlog ограниченными пачками, не обходя ожидающие
            # presence задания повторно в одном проходе.
            for _ in range(10):
                rows = await self.store.due_scheduled_messages(due_at)
                for row in rows:
                    try:
                        await self._dispatch_one(row)
                    except Exception:
                        logger.exception("Ошибка обработки задания очереди")
                if len(rows) < 100:
                    break
        finally:
            self._running = False

    async def _dispatch_one(self, row: JsonDict) -> None:
        user_id, room_id, message_id = (
            row[key] for key in ("user_id", "room_id", "message_id")
        )
        async with self._lock(user_id, room_id, message_id):
            row = await self.store.get_scheduled_message(user_id, room_id, message_id)
            if (
                not row
                or row["status"] not in ("queued", "sending")
                or row["next_attempt_ts"] > self.clock.time_msec()
            ):
                return
            try:
                data = row["payload"]
                if data.get("online_user_id") and row["status"] == "queued":
                    if (
                        not self.hs.config.server.presence_enabled
                        or not await self._presence_visible(
                            data["online_user_id"], user_id
                        )
                    ):
                        raise problem("presence_not_visible", 403)
                    state = await self.hs.get_presence_handler().get_state(
                        UserID.from_string(data["online_user_id"])
                    )
                    if state.state != PresenceState.ONLINE:
                        await self.store.db_pool.simple_update(
                            TABLE,
                            {"dispatch_token": row["dispatch_token"]},
                            {"next_attempt_ts": self.clock.time_msec() + 5000},
                            desc="scheduled_wait_presence",
                        )
                        return
                audience = await self._snapshot(user_id, room_id, data)
                self._check_audience(row["audience"], audience)
                if data.get("online_user_id"):
                    state = await self.hs.get_presence_handler().get_state(
                        UserID.from_string(data["online_user_id"])
                    )
                    if state.state != PresenceState.ONLINE:
                        await self.store.db_pool.simple_update(
                            TABLE,
                            {"dispatch_token": row["dispatch_token"]},
                            {"next_attempt_ts": self.clock.time_msec() + 5000},
                            desc="scheduled_wait_presence",
                        )
                        return
                if row["status"] != "sending":
                    await self.store.update_scheduled_message(row, status="sending")
                    row["status"] = "sending"
                    row["version"] += 1
                requester = create_requester(
                    user_id, is_guest=await self.store.is_guest(user_id)
                )
                await self.hs.get_event_creation_handler().create_and_send_nonmember_event(
                    requester,
                    {
                        "sender": user_id,
                        "room_id": room_id,
                        "type": data["type"],
                        "content": data["content"],
                    },
                    txn_id=TXN_PREFIX + row["dispatch_token"],
                )
            except Exception as error:
                # ACK мог потеряться уже после commit события. Никогда не возвращаем sent в очередь.
                current = await self.store.get_scheduled_message(
                    user_id, room_id, message_id
                )
                if not current or current["status"] == "sent":
                    return
                permanent = (
                    isinstance(error, SynapseError)
                    and error.code < 500
                    and error.code != 429
                )
                if not isinstance(error, SynapseError):
                    logger.exception("Временный сбой публикации отложенного сообщения")
                await self.store.update_scheduled_message(
                    current,
                    status="failed" if permanent else "queued",
                    error=error.errcode if permanent else "temporary_failure",
                    next_attempt_ts=self.clock.time_msec() + 30000,
                )
