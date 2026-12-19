# ledger:RL-scheduled-message-delivery
"""Страж серверной очереди LABA-3238: API, БД и настоящая публикация Matrix."""

from unittest.mock import patch

from twisted.internet.testing import MemoryReactor

from synapse.api.constants import PresenceState
from synapse.api.errors import SynapseError
from synapse.handlers.liza_scheduled_messages import LizaScheduledMessagesHandler
from synapse.rest import admin
from synapse.rest.client import liza_scheduled_messages, login, logout, room
from synapse.server import HomeServer
from synapse.storage.databases.main.liza_scheduled_messages import TXN_PREFIX
from synapse.types import JsonDict, UserID, create_requester
from synapse.util.clock import Clock

from tests.replication._base import BaseMultiWorkerStreamTestCase
from tests.test_utils.event_injection import inject_member_event
from tests.unittest import HomeserverTestCase


class ScheduledMessagesTestCase(HomeserverTestCase):
    servlets = [
        admin.register_servlets,
        login.register_servlets,
        logout.register_servlets,
        room.register_servlets,
        liza_scheduled_messages.register_servlets,
    ]

    def default_config(self) -> JsonDict:
        config = super().default_config()
        config["rc_message"] = {"per_second": 10000, "burst_count": 10000}
        config["rc_admin_redaction"] = {"per_second": 10000, "burst_count": 10000}
        return config

    def prepare(self, reactor: MemoryReactor, clock: Clock, hs: HomeServer) -> None:
        self.owner = self.register_user("owner", "pass")
        self.token = self.login("owner", "pass", device_id="SOURCE")
        self.other = self.register_user("other", "pass")
        self.other_token = self.login("other", "pass")
        self.room_id = self.helper.create_room_as(self.owner, tok=self.token)
        self.helper.join(self.room_id, self.other, tok=self.other_token)
        self.base = (
            f"/_matrix/client/unstable/ru.liza.scheduled/rooms/{self.room_id}/messages"
        )
        self.handler = hs.get_liza_scheduled_messages_handler()
        self.store = hs.get_datastores().main
        self.content = {"msgtype": "m.text", "body": "Отправить позднее"}

    def put(self, message_id: str = "job", **changes: object):
        data = {
            "type": "m.room.message",
            "content": self.content,
            "send_at": self.clock.time_msec() + 60000,
        }
        data.update(changes)
        if data["type"] == "m.room.encrypted" and "audience_token" not in changes:
            token = self.make_request(
                "GET", self.base + "/audience", access_token=self.token
            )
            self.assertEqual(token.code, 200, token.result)
            data["audience_token"] = token.json_body["audience_token"]
        return self.make_request(
            "PUT", self.base + "/" + message_id, data, access_token=self.token
        )

    def update(self, action: str, version: int = 1, **changes: object):
        return self.make_request(
            "POST",
            self.base + "/job",
            {"action": action, "version": version, **changes},
            access_token=self.token,
        )

    def row(self):
        return self.get_success(
            self.store.get_scheduled_message(self.owner, self.room_id, "job")
        )

    def queued(self):
        channel = self.make_request("GET", self.base, access_token=self.token)
        self.assertEqual(channel.code, 200, channel.result)
        return channel.json_body["messages"]

    def delivered(self):
        return self.get_success(
            self.store.db_pool.execute(
                "scheduled_test_events",
                "SELECT event_id FROM events WHERE room_id = ? AND type IN ('m.room.message', 'm.room.encrypted')",
                self.room_id,
            )
        )

    def test_no_early_send_and_idempotent_retry(self) -> None:
        # AC:RL-scheduled-message-delivery/3
        first = self.put()
        self.assertEqual(first.code, 200, first.result)
        second = self.put(
            content={"msgtype": "m.text", "body": "Повтор с другим шифротекстом"}
        )
        self.assertEqual(second.json_body, first.json_body)
        self.get_success(self.handler.dispatch())
        self.assertEqual(self.delivered(), [])
        self.assertEqual(len(self.queued()), 1)
        self.reactor.advance(61)
        self.get_success(self.handler.dispatch())
        self.assertEqual(len(self.delivered()), 1)
        self.assertEqual(self.queued(), [])
        self.assertEqual(self.row()["status"], "sent")
        self.assertEqual(self.row()["payload"]["content"], {})

    def test_owner_isolation_and_auth(self) -> None:
        # AC:RL-scheduled-message-delivery/4
        self.assertEqual(self.put().code, 200)
        listed = self.make_request("GET", self.base, access_token=self.other_token)
        self.assertEqual(listed.json_body, {"messages": []})
        changed = self.make_request(
            "POST",
            self.base + "/job",
            {"action": "cancel", "version": 1},
            access_token=self.other_token,
        )
        self.assertEqual(changed.code, 404)
        self.assertEqual(self.make_request("GET", self.base).code, 401)

    def test_strict_time_and_trigger_validation(self) -> None:
        for send_at in (self.clock.time_msec(), -1, True, 1.5, "123", 253402300800000):
            channel = self.put(send_at=send_at)
            self.assertEqual(channel.code, 400, channel.result)
        self.assertEqual(self.put(send_at=None).code, 400)
        self.assertEqual(self.put(online_user_id=self.other).code, 400)
        self.assertEqual(self.queued(), [])

    def test_edit_cancel_race_uses_version(self) -> None:
        # AC:RL-scheduled-message-delivery/2
        self.assertEqual(self.put().code, 200)
        edited = self.update("edit", content={"msgtype": "m.text", "body": "Изменено"})
        self.assertEqual(edited.code, 200, edited.result)
        self.assertEqual(edited.json_body["version"], 2)
        self.assertEqual(self.update("send").code, 409)
        cancelled = self.update("cancel", 2)
        self.assertEqual(cancelled.code, 200, cancelled.result)
        self.reactor.advance(61)
        self.get_success(self.handler.dispatch())
        self.assertEqual(self.delivered(), [])
        self.assertEqual(self.row()["payload"]["content"], {})

    def test_send_now_and_cancel_after_send_conflicts(self) -> None:
        self.assertEqual(self.put().code, 200)
        sent = self.update("send")
        self.assertEqual(sent.code, 200, sent.result)
        self.assertEqual(sent.json_body["status"], "sent")
        self.assertEqual(len(self.delivered()), 1)
        self.assertEqual(self.update("cancel", sent.json_body["version"]).code, 409)

    def test_logout_does_not_cancel(self) -> None:
        self.assertEqual(self.put().code, 200)
        channel = self.make_request(
            "POST", "/_matrix/client/v3/logout", {}, access_token=self.token
        )
        self.assertEqual(channel.code, 200, channel.result)
        self.reactor.advance(61)
        self.get_success(self.handler.dispatch())
        self.assertEqual(len(self.delivered()), 1)

    def test_lost_post_commit_ack_never_requeues(self) -> None:
        self.assertEqual(self.put().code, 200)
        creation = self.hs.get_event_creation_handler()
        original = creation.create_and_send_nonmember_event

        async def lost_ack(*args, **kwargs):
            await original(*args, **kwargs)
            raise RuntimeError("lost response after commit")

        with patch.object(creation, "create_and_send_nonmember_event", lost_ack):
            channel = self.update("send")
        self.assertEqual(channel.code, 200, channel.result)
        self.assertEqual(self.row()["status"], "sent")
        self.reactor.advance(61)
        restarted = LizaScheduledMessagesHandler(self.hs)
        self.get_success(restarted.dispatch())
        self.assertEqual(len(self.delivered()), 1)

    def test_temporary_failure_retries(self) -> None:
        self.assertEqual(self.put().code, 200)
        creation = self.hs.get_event_creation_handler()

        async def unavailable(*args, **kwargs):
            raise SynapseError(503, "unavailable")

        with patch.object(creation, "create_and_send_nonmember_event", unavailable):
            channel = self.update("send")
        self.assertEqual(channel.code, 200, channel.result)
        self.assertEqual(self.row()["status"], "queued")
        self.assertEqual(self.row()["error"], "temporary_failure")
        self.reactor.advance(31)
        self.get_success(self.handler.dispatch())
        self.assertEqual(len(self.delivered()), 1)

    def test_restart_recovers_sending_without_duplicate(self) -> None:
        self.assertEqual(self.put().code, 200)
        old = self.row()
        self.get_success(
            self.store.update_scheduled_message(
                old,
                status="sending",
                next_attempt_ts=self.clock.time_msec(),
                payload={**old["payload"], "send_at": self.clock.time_msec()},
            )
        )
        restarted = LizaScheduledMessagesHandler(self.hs)
        self.get_success(restarted.dispatch())
        self.get_success(self.handler.dispatch())
        self.assertEqual(len(self.delivered()), 1)

    def test_atomic_duplicate_publisher_rolls_back_event(self) -> None:
        self.assertEqual(self.put().code, 200)
        token = self.row()["dispatch_token"]
        self.assertEqual(self.update("send").code, 200)
        self.get_failure(
            self.hs.get_event_creation_handler().create_and_send_nonmember_event(
                create_requester(self.owner),
                {
                    "sender": self.owner,
                    "room_id": self.room_id,
                    "type": "m.room.message",
                    "content": self.content,
                },
                txn_id=TXN_PREFIX + token,
            ),
            SynapseError,
        )
        self.assertEqual(len(self.delivered()), 1)

    def test_membership_and_account_rechecked(self) -> None:
        # AC:RL-scheduled-message-delivery/6
        self.assertEqual(self.put().code, 200)
        self.helper.leave(self.room_id, self.owner, tok=self.token)
        self.reactor.advance(61)
        self.get_success(self.handler.dispatch())
        self.assertEqual(self.row()["status"], "failed")
        self.assertEqual(self.row()["error"], "membership_required")
        self.assertEqual(self.delivered(), [])
        self.assertEqual(len(self.queued()), 1)

    def encrypted(self) -> JsonDict:
        self.helper.send_state(
            self.room_id,
            "m.room.encryption",
            {"algorithm": "m.megolm.v1.aes-sha2"},
            tok=self.token,
        )
        return {
            "algorithm": "m.megolm.v1.aes-sha2",
            "ciphertext": "opaque",
            "session_id": "session",
            "sender_key": "key",
            "device_id": "SOURCE",
        }

    def test_encrypted_payload_and_changed_membership(self) -> None:
        content = self.encrypted()
        self.assertEqual(self.put(type="m.room.encrypted", content=content).code, 200)
        self.helper.leave(self.room_id, self.other, tok=self.other_token)
        self.reactor.advance(61)
        self.get_success(self.handler.dispatch())
        self.assertEqual(self.row()["error"], "blocked_needs_reencrypt")
        self.assertEqual(self.delivered(), [])

    def test_plaintext_refused_in_encrypted_room(self) -> None:
        self.encrypted()
        self.assertEqual(self.put().code, 409)

    def test_profile_update_keeps_encrypted_audience(self) -> None:
        content = self.encrypted()
        self.assertEqual(self.put(type="m.room.encrypted", content=content).code, 200)
        before = self.make_request(
            "GET", self.base + "/audience", access_token=self.token
        )
        self.helper.send_state(
            self.room_id,
            "m.room.member",
            {"membership": "join", "displayname": "Новое имя"},
            state_key=self.other,
            tok=self.other_token,
        )
        after = self.make_request(
            "GET", self.base + "/audience", access_token=self.token
        )
        self.assertEqual(before.json_body, after.json_body)
        self.assertEqual(self.update("send").json_body["status"], "sent")
        self.assertEqual(len(self.delivered()), 1)

    def test_leave_rejoin_changes_encrypted_audience(self) -> None:
        content = self.encrypted()
        self.assertEqual(self.put(type="m.room.encrypted", content=content).code, 200)
        self.helper.leave(self.room_id, self.other, tok=self.other_token)
        self.helper.join(self.room_id, self.other, tok=self.other_token)
        self.reactor.advance(61)
        self.get_success(self.handler.dispatch())
        self.assertEqual(self.row()["error"], "blocked_needs_reencrypt")
        self.assertEqual(self.delivered(), [])

    def test_encrypted_send_preserves_ciphertext(self) -> None:
        content = self.encrypted()
        self.assertEqual(self.put(type="m.room.encrypted", content=content).code, 200)
        channel = self.update("send")
        self.assertEqual(channel.code, 200, channel.result)
        self.assertEqual(channel.json_body["status"], "sent", channel.result)
        event = self.get_success(self.store.get_event(channel.json_body["event_id"]))
        self.assertEqual(event.content, content)

    def direct(self) -> None:
        self.get_success(
            self.store.add_account_data_for_user(
                self.owner, "m.direct", {self.other: [self.room_id]}
            )
        )

    def test_visible_online_sends_immediately(self) -> None:
        self.direct()
        self.get_success(
            self.hs.get_presence_handler().set_state(
                UserID.from_string(self.other), None, {"presence": PresenceState.ONLINE}
            )
        )
        channel = self.put(send_at=None, online_user_id=self.other)
        self.assertEqual(channel.code, 200, channel.result)
        self.get_success(self.handler.dispatch())
        self.assertEqual(len(self.delivered()), 1)

    def test_offline_waits_then_online_dispatches(self) -> None:
        self.direct()
        self.get_success(
            self.hs.get_presence_handler().set_state(
                UserID.from_string(self.other),
                None,
                {"presence": PresenceState.OFFLINE},
            )
        )
        self.assertEqual(self.put(send_at=None, online_user_id=self.other).code, 200)
        self.get_success(self.handler.dispatch())
        self.assertEqual(self.delivered(), [])
        self.get_success(
            self.hs.get_presence_handler().set_state(
                UserID.from_string(self.other), None, {"presence": PresenceState.ONLINE}
            )
        )
        self.reactor.advance(6)
        self.get_success(self.handler.dispatch())
        self.assertEqual(len(self.delivered()), 1)

    def test_hidden_presence_is_not_used(self) -> None:
        self.direct()

        async def hidden(*args, **kwargs):
            return False

        with patch.object(self.hs.get_presence_handler(), "is_visible", hidden):
            channel = self.put(send_at=None, online_user_id=self.other)
        self.assertEqual(channel.code, 403, channel.result)
        self.assertEqual(self.delivered(), [])

    def device_keys(self, user_id: str, device_id: str, key: str = "identity") -> None:
        self.get_success(self.store.store_device(user_id, device_id, "Test"))
        self.get_success(
            self.store.set_e2e_device_keys(
                user_id,
                device_id,
                self.clock.time_msec(),
                {
                    "user_id": user_id,
                    "device_id": device_id,
                    "keys": {"curve25519:" + device_id: key},
                },
            )
        )

    def test_audience_token_rejects_stale_ciphertext(self) -> None:
        content = self.encrypted()
        token = self.make_request(
            "GET", self.base + "/audience", access_token=self.token
        ).json_body["audience_token"]
        self.device_keys(self.other, "NEW")
        self.assertEqual(
            self.put(
                type="m.room.encrypted", content=content, audience_token=token
            ).code,
            409,
        )
        self.assertEqual(
            self.put(
                type="m.room.encrypted", content=content, audience_token=None
            ).code,
            409,
        )
        self.assertEqual(self.delivered(), [])

    def test_new_device_blocks_and_reencrypt_unblocks(self) -> None:
        content = self.encrypted()
        self.assertEqual(self.put(type="m.room.encrypted", content=content).code, 200)
        self.device_keys(self.other, "NEW")
        blocked = self.update("send")
        self.assertEqual(blocked.code, 409, blocked.result)
        self.assertEqual(self.update("edit", content=content).code, 409)
        token = self.make_request(
            "GET", self.base + "/audience", access_token=self.token
        ).json_body["audience_token"]
        renewed = self.update(
            "edit",
            content={**content, "ciphertext": "new ciphertext"},
            audience_token=token,
        )
        self.assertEqual(renewed.code, 200, renewed.result)
        sent = self.update("send", renewed.json_body["version"])
        self.assertEqual(sent.json_body["status"], "sent", sent.result)

    def test_encrypted_source_logout_allowed(self) -> None:
        content = self.encrypted()
        self.device_keys(self.owner, "SOURCE")
        self.assertEqual(self.put(type="m.room.encrypted", content=content).code, 200)
        channel = self.make_request(
            "POST", "/_matrix/client/v3/logout", {}, access_token=self.token
        )
        self.assertEqual(channel.code, 200)
        self.reactor.advance(61)
        self.get_success(self.handler.dispatch())
        self.assertEqual(self.row()["status"], "sent")

    def test_removing_recipient_device_blocks(self) -> None:
        content = self.encrypted()
        self.device_keys(self.other, "RECIPIENT")
        self.assertEqual(self.put(type="m.room.encrypted", content=content).code, 200)
        self.get_success(self.store.delete_e2e_keys_by_device(self.other, "RECIPIENT"))
        self.reactor.advance(61)
        self.get_success(self.handler.dispatch())
        self.assertEqual(self.row()["error"], "blocked_needs_reencrypt")
        self.assertEqual(self.delivered(), [])

    def test_device_change_between_check_and_persistence_rolls_back(self) -> None:
        content = self.encrypted()
        self.device_keys(self.other, "RECIPIENT")
        self.assertEqual(self.put(type="m.room.encrypted", content=content).code, 200)
        creation = self.hs.get_event_creation_handler()
        original = creation.create_and_send_nonmember_event

        async def changed_audience(*args, **kwargs):
            await self.store.set_e2e_device_keys(
                self.other,
                "RECIPIENT",
                self.clock.time_msec(),
                {
                    "user_id": self.other,
                    "device_id": "RECIPIENT",
                    "keys": {"curve25519:RECIPIENT": "changed"},
                },
            )
            return await original(*args, **kwargs)

        with patch.object(
            creation, "create_and_send_nonmember_event", changed_audience
        ):
            channel = self.update("send")
        self.assertEqual(channel.code, 200, channel.result)
        self.assertEqual(channel.json_body["error"], "blocked_needs_reencrypt")
        self.assertEqual(self.delivered(), [])

    def test_deactivated_account_is_not_dispatched(self) -> None:
        self.assertEqual(self.put().code, 200)
        self.get_success(self.store.set_user_deactivated_status(self.owner, True))
        self.reactor.advance(61)
        self.get_success(self.handler.dispatch())
        self.assertEqual(self.row()["error"], "account_unavailable")
        self.assertEqual(self.delivered(), [])

    def test_media_and_reply_content_are_preserved(self) -> None:
        contents = [
            {
                "msgtype": "m.file",
                "body": "file.pdf",
                "url": "mxc://test/file",
                "info": {"mimetype": "application/pdf", "size": 123},
            },
            {
                "msgtype": "m.audio",
                "body": "voice.ogg",
                "url": "mxc://test/voice",
                "org.matrix.msc3245.voice": {},
                "info": {"duration": 5000, "mimetype": "audio/ogg"},
            },
            {
                "msgtype": "m.text",
                "body": "reply",
                "m.relates_to": {"m.in_reply_to": {"event_id": "$previous:test"}},
                "m.mentions": {"user_ids": [self.other]},
            },
        ]
        for index, content in enumerate(contents):
            channel = self.put(message_id=f"media{index}", content=content)
            self.assertEqual(channel.code, 200, channel.result)
        self.reactor.advance(61)
        self.get_success(self.handler.dispatch())
        events = [
            self.get_success(self.store.get_event(row[0])).content
            for row in self.delivered()
        ]
        self.assertCountEqual(events, contents)

    def test_federated_human_online_uses_signed_roles(self) -> None:
        self.helper.leave(self.room_id, self.other, tok=self.other_token)
        remote = "@human:company.example"
        self.get_success(inject_member_event(self.hs, self.room_id, remote, "join"))
        self.get_success(
            self.store.add_account_data_for_user(
                self.owner, "m.direct", {remote: [self.room_id]}
            )
        )
        presence = self.hs.get_presence_handler()
        state = self.get_success(presence.get_state(UserID.from_string(remote)))
        self.get_success(
            presence._update_states(
                [state.copy_and_replace(state=PresenceState.ONLINE)]
            )
        )
        requests = []

        async def roles(**kwargs):
            requests.append(kwargs)
            return {"roles": {remote: {"code": "user"}}}

        with patch.object(self.hs.get_federation_http_client(), "get_json", roles):
            channel = self.put(send_at=None, online_user_id=remote)
            self.assertEqual(channel.code, 200, channel.result)
            self.get_success(self.handler.dispatch())
        self.assertEqual(len(self.delivered()), 1)
        self.assertTrue(requests)
        self.assertEqual(requests[0]["destination"], "company.example")
        self.assertEqual(requests[0]["args"], {"user_ids": remote})

    def test_federated_unknown_identity_fails_closed(self) -> None:
        self.helper.leave(self.room_id, self.other, tok=self.other_token)
        remote = "@human:company.example"
        self.get_success(inject_member_event(self.hs, self.room_id, remote, "join"))
        self.get_success(
            self.store.add_account_data_for_user(
                self.owner, "m.direct", {remote: [self.room_id]}
            )
        )

        async def unknown(**kwargs):
            return {"roles": {remote: None}}

        with patch.object(self.hs.get_federation_http_client(), "get_json", unknown):
            channel = self.put(send_at=None, online_user_id=remote)
        self.assertEqual(channel.code, 503, channel.result)
        self.assertEqual(self.queued(), [])

    def test_bot_online_trigger_is_rejected(self) -> None:
        self.direct()
        self.get_success(
            self.store.add_account_data_for_user(
                self.other, "com.liza.user_role", {"role": "ai"}
            )
        )
        self.assertEqual(self.put(send_at=None, online_user_id=self.other).code, 403)


# AC:RL-scheduled-message-delivery/7
class ScheduledMessagesBackgroundWorkerTestCase(BaseMultiWorkerStreamTestCase):
    """Прод-раскладка: запись создаёт main, очередь разбирает background_worker.

    Инцидент 18.12: на проде run_background_tasks_on=background_worker, а в
    GenericWorkerStore не было хранилища очереди — dispatch падал каждую
    секунду с AttributeError, ни одно отложенное сообщение не уходило.
    """

    servlets = [
        admin.register_servlets,
        login.register_servlets,
        room.register_servlets,
        liza_scheduled_messages.register_servlets,
    ]

    def default_config(self) -> JsonDict:
        config = super().default_config()
        config["run_background_tasks_on"] = "background_worker1"
        config["rc_message"] = {"per_second": 10000, "burst_count": 10000}
        return config

    def prepare(self, reactor: MemoryReactor, clock: Clock, hs: HomeServer) -> None:
        super().prepare(reactor, clock, hs)
        self.owner = self.register_user("owner", "pass")
        self.token = self.login("owner", "pass")
        self.other = self.register_user("other", "pass")
        self.other_token = self.login("other", "pass")
        self.room_id = self.helper.create_room_as(self.owner, tok=self.token)
        self.helper.join(self.room_id, self.other, tok=self.other_token)
        self.base = (
            f"/_matrix/client/unstable/ru.liza.scheduled/rooms/{self.room_id}/messages"
        )
        self.store = hs.get_datastores().main
        # main очередь не разбирает — иначе тест прошёл бы мимо воркера.
        self.assertFalse(hs.config.worker.run_background_tasks)

    def background_worker(self) -> LizaScheduledMessagesHandler:
        worker = self.make_worker_hs(
            "synapse.app.generic_worker",
            extra_config={"worker_name": "background_worker1"},
        )
        self.assertTrue(worker.config.worker.run_background_tasks)
        return worker.get_liza_scheduled_messages_handler()

    def delivered(self) -> list:
        return self.get_success(
            self.store.db_pool.execute(
                "scheduled_worker_events",
                "SELECT event_id FROM events WHERE room_id = ? AND type = 'm.room.message'",
                self.room_id,
            )
        )

    def test_background_worker_dispatches_due_message(self) -> None:
        channel = self.make_request(
            "PUT",
            self.base + "/job",
            {
                "type": "m.room.message",
                "content": {"msgtype": "m.text", "body": "по таймингу"},
                "send_at": self.clock.time_msec() + 5000,
            },
            access_token=self.token,
        )
        self.assertEqual(channel.code, 200, channel.result)
        handler = self.background_worker()
        self.get_success(handler.dispatch())
        self.assertEqual(self.delivered(), [])
        self.reactor.advance(6)
        # Публикация уходит с воркера в main по HTTP-репликации — качаем реактор.
        self.get_success(handler.dispatch(), by=0.1)
        row = self.get_success(
            self.store.get_scheduled_message(self.owner, self.room_id, "job")
        )
        self.assertEqual(len(self.delivered()), 1, row)
        self.assertEqual(row["status"], "sent")

    def test_background_worker_dispatches_online_trigger(self) -> None:
        # На воркере WorkerPresenceHandler.is_visible бросает NotImplementedError.
        self.get_success(
            self.store.add_account_data_for_user(
                self.owner, "m.direct", {self.other: [self.room_id]}
            )
        )
        self.get_success(
            self.hs.get_presence_handler().set_state(
                UserID.from_string(self.other), None, {"presence": PresenceState.ONLINE}
            )
        )
        handler = self.background_worker()
        channel = self.make_request(
            "PUT",
            self.base + "/job",
            {
                "type": "m.room.message",
                "content": {"msgtype": "m.text", "body": "когда в сети"},
                "online_user_id": self.other,
            },
            access_token=self.token,
        )
        self.assertEqual(channel.code, 200, channel.result)
        self.pump(0.1)
        self.get_success(handler.dispatch(), by=0.1)
        row = self.get_success(
            self.store.get_scheduled_message(self.owner, self.room_id, "job")
        )
        self.assertEqual(len(self.delivered()), 1, row)
