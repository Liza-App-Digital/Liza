import hashlib
import hmac
import os
from unittest.mock import AsyncMock, patch

from canonicaljson import encode_canonical_json

from twisted.test.proto_helpers import MemoryReactor

import synapse.rest.admin
from synapse.api.constants import EventTypes, Membership
from synapse.api.liza_roles import USER_ROLE_ACCOUNT_DATA
from synapse.appservice import ApplicationService
from synapse.handlers import liza_history_import as handler
from synapse.handlers.liza_history_access import (
    ASSISTANT_USER_ID,
    get_history_import_media_access,
    is_protected_history_room,
)
from synapse.handlers.liza_history_import_content import (
    AUDIO_FIELD,
    IMPORT_FIELD,
    IMPORT_SERVICE,
    MEGOLM,
    VOICE_FIELD,
)
from synapse.rest.client import liza_history_import, login, room
from synapse.server import HomeServer
from synapse.types import UserID
from synapse.util.clock import Clock
from synapse.visibility import filter_events_for_server

from tests.test_utils.event_injection import inject_member_event
from tests.unittest import FederatingHomeserverTestCase


class HistoryImportAccessTestCase(FederatingHomeserverTestCase):
    servlets = [
        synapse.rest.admin.register_servlets,
        login.register_servlets,
        room.register_servlets,
        liza_history_import.register_servlets,
        liza_history_import.register_media_servlets,
    ]

    def make_homeserver(self, reactor: MemoryReactor, clock: Clock) -> HomeServer:
        appservice = ApplicationService(
            token="test-import-service",
            id=IMPORT_SERVICE,
            namespaces={
                "users": [{"regex": r"@import-service:test", "exclusive": True}]
            },
            sender=UserID.from_string("@import-service:test"),
        )
        with patch(
            "synapse.storage.databases.main.appservice.load_appservices",
            return_value=[appservice],
        ):
            return self.setup_test_homeserver()

    def prepare(self, reactor: MemoryReactor, clock: Clock, hs: HomeServer) -> None:
        super().prepare(reactor, clock, hs)
        owner = self.register_user("owner", "pass", admin=True)
        self.owner_token = self.login("owner", "pass")
        self.importer = self.register_user("importer", "pass")
        self.importer_token = self.login("importer", "pass", device_id="IMPORTER")
        self.author = self.register_user("author", "pass")
        self.author_token = self.login("author", "pass")
        # Подменяем только разрешённый MXID. Права и членство проверяет Synapse.
        access = patch.object(
            handler, "HISTORY_IMPORT_USER_ID", self.importer, create=True
        )
        access.start()
        self.addCleanup(access.stop)
        self.get_success(
            hs.get_datastores().main.add_account_data_for_user(
                owner, USER_ROLE_ACCOUNT_DATA, {"role": "developer"}
            )
        )
        self.source = self._group()
        self.target = self._group()
        self.helper.invite(self.source, targ=self.author, tok=self.owner_token)
        self.helper.join(self.source, user=self.author, tok=self.author_token)
        self.helper.invite(self.source, targ=self.importer, tok=self.owner_token)
        self.helper.join(self.source, user=self.importer, tok=self.importer_token)
        self.helper.invite(self.target, targ=self.importer, tok=self.owner_token)
        self.helper.join(self.target, user=self.importer, tok=self.importer_token)
        self.audience = sorted([owner, self.importer])
        self.path = (
            f"/_matrix/client/unstable/ru.liza.history_import/v1/rooms/{self.target}"
        )

    def _group(self) -> str:
        return self.helper.create_room_as(
            is_public=False,
            tok=self.owner_token,
            extra_content={"power_level_content_override": {"invite": 50}},
        )

    def _send_encrypted_source_event(self) -> str:
        self.helper.send_state(
            self.source,
            EventTypes.RoomEncryption,
            {"algorithm": MEGOLM},
            tok=self.owner_token,
        )
        event = self.helper.send_event(
            self.source,
            EventTypes.Encrypted,
            {"algorithm": MEGOLM, "ciphertext": "c291cmNl"},
            tok=self.author_token,
        )
        return event["event_id"]

    def test_allowed_member_can_copy_without_inviting_service(self) -> None:
        menu = self.make_request(
            "GET", f"{self.path}/menu", access_token=self.importer_token
        )
        self.assertEqual(menu.code, 200, menu.json_body)
        self.assertTrue(menu.json_body["can_import"])

        check = self.make_request(
            "POST",
            f"{self.path}/check",
            {"source_room_id": self.source},
            access_token=self.importer_token,
        )
        self.assertEqual(check.code, 200, check.json_body)
        sent = self.helper.send(
            self.source, "Переносимое сообщение", tok=self.author_token
        )
        original = self.get_success(
            self.hs.get_datastores().main.get_event(sent["event_id"])
        )
        operation_id = "5a78c9c4-ec58-43bf-85c1-a6bd3ef87911"
        begin = self.make_request(
            "POST",
            f"{self.path}/operation",
            {
                "source_room_id": self.source,
                "operation_id": operation_id,
                "start_ts": None,
                "end_ts": None,
                "include_absent": True,
                "audience": self.audience,
                "mode": "timeline",
                "items": [
                    {
                        "event_id": original.event_id,
                        "type": EventTypes.Message,
                        "media": {},
                    }
                ],
            },
            access_token=self.importer_token,
        )
        self.assertEqual(begin.code, 200, begin.json_body)
        replay = self.make_request(
            "PUT",
            f"{self.path}/operation/{operation_id}/events/0",
            {"content": dict(original.content)},
            access_token=self.importer_token,
        )
        self.assertEqual(replay.code, 200, replay.json_body)
        finish = self.make_request(
            "POST",
            f"{self.path}/operation/{operation_id}/finish",
            access_token=self.importer_token,
        )
        self.assertEqual(finish.code, 200, finish.json_body)
        self.assertTrue(finish.json_body["operation"]["completed"])

        store = self.hs.get_datastores().main
        copied = self.get_success(store.get_event(replay.json_body["event_id"]))
        self.assertEqual(copied.sender, self.importer)
        self.assertEqual(copied.origin_server_ts, original.origin_server_ts)
        self.assertEqual(copied.content["body"], original.content["body"])
        self.assertEqual(copied.content[IMPORT_FIELD]["author_name"], "author")
        self.assertEqual(
            set(self.get_success(store.get_users_in_room(self.target))),
            set(self.audience),
        )

    def test_unencrypted_target_audience_can_include_new_local_participant(
        self,
    ) -> None:
        recipient = self.register_user("recipient", "pass")
        recipient_token = self.login("recipient", "pass")
        self.helper.invite(self.target, targ=recipient, tok=self.owner_token)
        self.helper.join(self.target, user=recipient, tok=recipient_token)
        source_event_id = self._send_encrypted_source_event()
        check = self.make_request(
            "POST",
            f"{self.path}/check",
            {"source_room_id": self.source},
            access_token=self.importer_token,
        )
        self.assertEqual(check.code, 200, check.json_body)
        self.assertFalse(check.json_body["target_encrypted"])
        self.assertNotIn(recipient, check.json_body["source_members"])
        audience = sorted(member["user_id"] for member in check.json_body["audience"])
        self.assertEqual(audience, sorted([*self.audience, recipient]))

        operation_id = "bd7f63a7-e498-4b21-b41d-3c32fa842b24"
        begin = self.make_request(
            "POST",
            f"{self.path}/operation",
            {
                "source_room_id": self.source,
                "operation_id": operation_id,
                "start_ts": None,
                "end_ts": None,
                "include_absent": True,
                "audience": audience,
                "mode": "timeline",
                "items": [
                    {
                        "event_id": source_event_id,
                        "type": EventTypes.Message,
                        "media": {},
                    }
                ],
            },
            access_token=self.importer_token,
        )
        self.assertEqual(begin.code, 200, begin.json_body)
        body = {"msgtype": "m.text", "body": "Сообщение, расшифрованное на устройстве"}
        replay = self.make_request(
            "PUT",
            f"{self.path}/operation/{operation_id}/events/0",
            {"content": body},
            access_token=self.importer_token,
        )
        self.assertEqual(replay.code, 200, replay.json_body)
        event_id = replay.json_body["event_id"]
        visible = self.make_request(
            "GET",
            f"/_matrix/client/v3/rooms/{self.target}/event/{event_id}",
            access_token=recipient_token,
        )
        self.assertEqual(visible.code, 200, visible.json_body)
        self.assertEqual(visible.json_body["type"], EventTypes.Message)
        self.assertEqual(visible.json_body["content"]["body"], body["body"])

    def test_other_developer_and_room_admin_has_no_import_access(self) -> None:
        menu = self.make_request(
            "GET", f"{self.path}/menu", access_token=self.owner_token
        )
        self.assertEqual(menu.code, 200, menu.json_body)
        self.assertFalse(menu.json_body["can_import"])

        operation = "operation/5a78c9c4-ec58-43bf-85c1-a6bd3ef87911"
        for method, suffix in (
            ("POST", "check"),
            ("GET", "operation"),
            ("POST", "operation"),
            ("PUT", f"{operation}/events/0"),
            ("PUT", f"{operation}/media/" + "a" * 64),
            ("POST", f"{operation}/finish"),
        ):
            denied = self.make_request(
                method, f"{self.path}/{suffix}", access_token=self.owner_token
            )
            self.assertEqual(denied.code, 403, denied.json_body)
            self.assertEqual(denied.json_body["errcode"], "LIZA_IMPORT_NOT_ALLOWED")

    def test_federated_target_requires_encrypted_copy_and_keeps_federating(
        self,
    ) -> None:
        remote_id = f"@participant:{self.OTHER_SERVER_NAME}"
        self.get_success(
            inject_member_event(self.hs, self.target, remote_id, Membership.JOIN)
        )
        source_event_id = self._send_encrypted_source_event()
        endpoint = f"{self.path}/operation"
        check = self.make_request(
            "POST",
            f"{self.path}/check",
            {"source_room_id": self.source},
            access_token=self.importer_token,
        )
        self.assertEqual(check.code, 200, check.json_body)
        self.assertTrue(check.json_body["federated_copy"])
        self.assertTrue(check.json_body["target_encrypted"])
        self.assertNotIn(remote_id, check.json_body["source_members"])
        audience = sorted([*self.audience, remote_id])
        self.assertEqual(
            sorted(member["user_id"] for member in check.json_body["audience"]),
            audience,
        )
        attachment = b"encrypted attachment fixture"
        digest = hashlib.sha256(attachment).hexdigest()
        operation_id = "698c50df-5c25-41eb-9411-86a60aa97d6b"
        plan = {
            "source_room_id": self.source,
            "operation_id": operation_id,
            "start_ts": None,
            "end_ts": None,
            "include_absent": True,
            "audience": audience,
            "mode": "timeline",
            "items": [
                {
                    "event_id": source_event_id,
                    "type": EventTypes.Message,
                    "media": {
                        "url": {
                            "sha256": digest,
                            "size": len(attachment),
                            "content_type": "application/octet-stream",
                        }
                    },
                }
            ],
        }
        rejected = self.make_request(
            "POST", endpoint, plan, access_token=self.importer_token
        )
        self.assertEqual(rejected.code, 409, rejected.json_body)
        plan["target_encrypted"] = True
        begin = self.make_request(
            "POST", endpoint, plan, access_token=self.importer_token
        )
        self.assertEqual(begin.code, 200, begin.json_body)
        self.assertTrue(begin.json_body["operation"]["federated_copy"])

        upload = self.make_request(
            "PUT",
            f"{endpoint}/{operation_id}/media/{digest}",
            attachment,
            access_token=self.importer_token,
        )
        self.assertEqual(upload.code, 200, upload.json_body)
        media_id = upload.json_body["uri"].rsplit("/", 1)[-1]
        encrypted = {
            "content": {
                "algorithm": MEGOLM,
                "ciphertext": "Y29waWVk",
                "device_id": "IMPORTER",
                "sender_key": "A" * 43,
                "session_id": "B" * 43,
            }
        }
        replay = self.make_request(
            "PUT",
            f"{endpoint}/{operation_id}/events/0",
            encrypted,
            access_token=self.importer_token,
        )
        self.assertEqual(replay.code, 200, replay.json_body)
        progress = self.make_request("GET", endpoint, access_token=self.importer_token)
        self.assertEqual(progress.code, 200, progress.json_body)
        self.assertEqual(progress.json_body["operation"]["next_index"], 1)
        retried = self.make_request(
            "PUT",
            f"{endpoint}/{operation_id}/events/0",
            encrypted,
            access_token=self.importer_token,
        )
        self.assertEqual(retried.code, 200, retried.json_body)
        self.assertEqual(replay.json_body, retried.json_body)
        finish = self.make_request(
            "POST",
            f"{endpoint}/{operation_id}/finish",
            access_token=self.importer_token,
        )
        self.assertEqual(finish.code, 200, finish.json_body)

        store = self.hs.get_datastores().main
        self.assertFalse(
            self.get_success(is_protected_history_room(store, self.target))
        )
        self.assertIsNone(
            self.get_success(
                self.hs.get_storage_controllers().state.get_current_state_event(
                    self.target, EventTypes.RoomEncryption, ""
                )
            )
        )
        ordinary = self.helper.send(
            self.target, "Обычное сообщение", tok=self.owner_token
        )
        events = self.get_success(
            store.get_events_as_list(
                [replay.json_body["event_id"], ordinary["event_id"]]
            )
        )
        to_remote = self.get_success(
            filter_events_for_server(
                self.hs.get_storage_controllers(),
                self.OTHER_SERVER_NAME,
                "test",
                events,
                redact=False,
                filter_out_erased_senders=False,
                filter_out_remote_partial_state_events=False,
            )
        )
        self.assertEqual(
            [event.type for event in to_remote],
            [EventTypes.Encrypted, EventTypes.Message],
        )
        self.assertNotIn("body", to_remote[0].content)
        self.assertNotIn("source_event_id", to_remote[0].content[IMPORT_FIELD])
        self.assertEqual(to_remote[1].content["body"], "Обычное сообщение")
        download_path = f"/_matrix/federation/v1/media/download/{media_id}"
        download = self.make_signed_federation_request("GET", download_path)
        self.assertEqual(download.code, 200)
        self.assertIn(attachment, download.result["body"])
        self.assertFalse(
            self.get_success(
                get_history_import_media_access(
                    store, media_id, None, federation_origin="outsider.test"
                )
            )
        )
        self.get_success(
            inject_member_event(self.hs, self.target, remote_id, Membership.LEAVE)
        )
        self.assertEqual(
            self.make_signed_federation_request("GET", download_path).code, 404
        )

        self.helper.invite(self.target, targ=self.author, tok=self.owner_token)
        self.helper.join(self.target, user=self.author, tok=self.author_token)
        event_path = f"/_matrix/client/v3/rooms/{self.target}/event/{replay.json_body['event_id']}"
        visible = self.make_request("GET", event_path, access_token=self.importer_token)
        self.assertEqual(visible.code, 200, visible.json_body)
        denied = self.make_request("GET", event_path, access_token=self.author_token)
        self.assertEqual(denied.code, 404, denied.json_body)

    # AC:RL-private-history-import/58
    def test_memory_requires_admin_consent_and_real_completed_copy(self) -> None:
        bot = f"@liza:{self.OTHER_SERVER_NAME}"
        key = "test-key-" * 5
        op = "698c50df-5c25-41eb-9411-86a60aa97d6b"
        index = f"{self.path}/memory"
        path = f"{index}/{op}"
        self.get_success(
            inject_member_event(self.hs, self.target, bot, Membership.JOIN)
        )
        token = self.importer_token
        with (
            patch.dict(os.environ, LIZA_HISTORY_MEMORY_KEY=key),
            patch("synapse.handlers.liza_history_memory.ASSISTANT", bot),
            patch.object(
                self.hs.get_simple_http_client(), "put_json", new_callable=AsyncMock
            ) as send,
        ):
            self.assertEqual(
                self.make_request("GET", index, access_token=token).code, 403
            )
            power = self.helper.get_state(
                self.target, EventTypes.PowerLevels, tok=self.owner_token
            )
            power["users"][self.importer] = 100
            self.helper.send_state(
                self.target, EventTypes.PowerLevels, power, tok=self.owner_token
            )
            self.assertEqual(
                self.make_request("GET", index, access_token=self.owner_token).code, 403
            )
            source = self._send_encrypted_source_event()
            begin = self.make_request(
                "POST",
                f"{self.path}/operation",
                {
                    "source_room_id": self.source,
                    "operation_id": op,
                    "start_ts": None,
                    "end_ts": None,
                    "include_absent": True,
                    "audience": sorted([*self.audience, bot]),
                    "mode": "timeline",
                    "target_encrypted": True,
                    "items": [
                        {"event_id": source, "type": EventTypes.Message, "media": {}}
                    ],
                },
                access_token=token,
            )
            self.assertEqual(begin.code, 200, begin.json_body)
            self.assertEqual(
                self.make_request("GET", path, access_token=token).code, 404
            )
            replay = self.make_request(
                "PUT",
                f"{self.path}/operation/{op}/events/0",
                {
                    "content": {
                        "algorithm": MEGOLM,
                        "ciphertext": "Y29waWVk",
                        "device_id": "IMPORTER",
                        "sender_key": "A" * 43,
                        "session_id": "B" * 43,
                    }
                },
                access_token=token,
            )
            eid = replay.json_body["event_id"]
            finish = self.make_request(
                "POST", f"{self.path}/operation/{op}/finish", access_token=token
            )
            self.assertEqual(finish.code, 200, finish.json_body)
            self.assertEqual(
                self.make_request("GET", index, access_token=token).json_body,
                {"operations": [op], "excluded": 0},
            )
            page = self.make_request("GET", path, access_token=token)
            self.assertEqual(page.code, 200, page.json_body)
            self.assertEqual(page.json_body["events"][0]["event_id"], eid)
            row = {"event_id": eid, "kind": "text", "text": "Задача на пятницу"}
            body = {"confirmed": False, "messages": [row]}
            self.assertEqual(
                self.make_request("POST", path, body, access_token=token).code, 400
            )
            body["confirmed"] = True
            row["event_id"] = source
            self.assertEqual(
                self.make_request("POST", path, body, access_token=token).code, 400
            )
            row["event_id"] = eid
            send.assert_not_awaited()
            send.return_value = {"added": 1, "existing": 0}
            result = self.make_request("POST", path, body, access_token=token)
            self.assertEqual(result.code, 200, result.json_body)
            send.assert_awaited_once()
            sent = send.await_args.args[1]
            self.assertEqual(sent["messages"][0]["author"], self.author)
            self.assertEqual(sent["room"], self.target)
            self.assertNotIn("ciphertext", sent["messages"][0])
            expected = (
                hmac.new(
                    key.encode(),
                    b"liza.history-import.v1\n" + encode_canonical_json(sent),
                    hashlib.sha256,
                )
                .hexdigest()
                .encode()
            )
            self.assertEqual(
                send.await_args.kwargs["headers"][b"X-Liza-History"], [expected]
            )
            # Участник вне аудитории, а затем сам бот покинул группу.
            outsider = f"@other:{self.OTHER_SERVER_NAME}"
            self.get_success(
                inject_member_event(self.hs, self.target, outsider, Membership.JOIN)
            )
            self.assertEqual(
                self.make_request("POST", path, body, access_token=token).code, 404
            )
            self.get_success(
                inject_member_event(self.hs, self.target, bot, Membership.LEAVE)
            )
            self.assertEqual(
                self.make_request("POST", path, body, access_token=token).code, 403
            )
            send.assert_awaited_once()

    def test_allowed_account_must_belong_to_both_groups(self) -> None:
        other = self._group()
        for path, source in (
            (self.path, other),
            (
                f"/_matrix/client/unstable/ru.liza.history_import/v1/rooms/{other}",
                self.source,
            ),
        ):
            denied = self.make_request(
                "POST",
                f"{path}/check",
                {"source_room_id": source},
                access_token=self.importer_token,
            )
            self.assertEqual(denied.code, 403, denied.json_body)
            self.assertEqual(
                denied.json_body["errcode"], "LIZA_IMPORT_REQUIRES_MEMBERSHIP"
            )

    def test_voice_metadata_preserved_on_unencrypted_import(self) -> None:
        # AC:RL-private-history-import/69
        audio_bytes = b"OggS-fake-voice"
        digest = hashlib.sha256(audio_bytes).hexdigest()
        voice = self.helper.send_event(
            self.source,
            EventTypes.Message,
            {
                "msgtype": "m.audio",
                "body": "voice.ogg",
                "url": "mxc://test/original-voice",
                "info": {"mimetype": "audio/ogg", "duration": 28400, "size": len(audio_bytes)},
                VOICE_FIELD: {},
                AUDIO_FIELD: {"duration": 28400, "waveform": [10, 500, 2048]},
            },
            tok=self.author_token,
        )["event_id"]
        plain_audio = self.helper.send_event(
            self.source,
            EventTypes.Message,
            {
                "msgtype": "m.audio",
                "body": "track.mp3",
                "url": "mxc://test/original-track",
                "info": {"mimetype": "audio/mpeg", "duration": 12000, "size": len(audio_bytes)},
            },
            tok=self.author_token,
        )["event_id"]
        operation_id = "2f4a7c8d-1b2e-4f9a-8c3d-5e6f7a8b9c01"
        media_spec = {
            "url": {
                "sha256": digest,
                "size": len(audio_bytes),
                "content_type": "audio/ogg",
            }
        }
        begin = self.make_request(
            "POST",
            f"{self.path}/operation",
            {
                "source_room_id": self.source,
                "operation_id": operation_id,
                "start_ts": None,
                "end_ts": None,
                "include_absent": True,
                "audience": self.audience,
                "mode": "timeline",
                "items": [
                    {"event_id": voice, "type": EventTypes.Message, "media": media_spec},
                    {"event_id": plain_audio, "type": EventTypes.Message, "media": media_spec},
                ],
            },
            access_token=self.importer_token,
        )
        self.assertEqual(begin.code, 200, begin.json_body)
        upload = self.make_request(
            "PUT",
            f"{self.path}/operation/{operation_id}/media/{digest}",
            audio_bytes,
            access_token=self.importer_token,
            content_type=b"application/octet-stream",
        )
        self.assertEqual(upload.code, 200, upload.json_body)
        replay_voice = self.make_request(
            "PUT",
            f"{self.path}/operation/{operation_id}/events/0",
            {"content": {}},
            access_token=self.importer_token,
        )
        self.assertEqual(replay_voice.code, 200, replay_voice.json_body)
        replay_audio = self.make_request(
            "PUT",
            f"{self.path}/operation/{operation_id}/events/1",
            {"content": {}},
            access_token=self.importer_token,
        )
        self.assertEqual(replay_audio.code, 200, replay_audio.json_body)

        store = self.hs.get_datastores().main
        copied_voice = self.get_success(
            store.get_event(replay_voice.json_body["event_id"])
        )
        self.assertEqual(copied_voice.content.get(VOICE_FIELD), {})
        self.assertEqual(
            copied_voice.content.get(AUDIO_FIELD),
            {"duration": 28400, "waveform": [10, 500, 1024]},
        )
        copied_audio = self.get_success(
            store.get_event(replay_audio.json_body["event_id"])
        )
        self.assertNotIn(VOICE_FIELD, copied_audio.content)
        self.assertNotIn(AUDIO_FIELD, copied_audio.content)

    def test_assistant_in_local_room_keeps_local_copy_and_allows_memory_after_join(
        self,
    ) -> None:
        # AC:RL-private-history-import/68
        key = "test-key-" * 5
        power = self.helper.get_state(
            self.target, EventTypes.PowerLevels, tok=self.owner_token
        )
        power["users"][self.importer] = 100
        self.helper.send_state(
            self.target, EventTypes.PowerLevels, power, tok=self.owner_token
        )
        # Имя при импорте берётся из членства в исходной комнате.
        self.helper.send_state(
            self.source,
            EventTypes.Member,
            {"membership": Membership.JOIN, "displayname": "Александр Новокшонов"},
            state_key=self.importer,
            tok=self.importer_token,
        )
        sent = self.helper.send(
            self.source, "Решение из старого чата", tok=self.importer_token
        )["event_id"]
        op = "7d2b4f0e-4d1c-4c3b-9a21-5f8e1a2b3c4d"
        begin = self.make_request(
            "POST",
            f"{self.path}/operation",
            {
                "source_room_id": self.source,
                "operation_id": op,
                "start_ts": None,
                "end_ts": None,
                "include_absent": True,
                "audience": self.audience,
                "mode": "timeline",
                "items": [{"event_id": sent, "type": EventTypes.Message, "media": {}}],
            },
            access_token=self.importer_token,
        )
        self.assertEqual(begin.code, 200, begin.json_body)
        replay = self.make_request(
            "PUT",
            f"{self.path}/operation/{op}/events/0",
            {"content": {}},
            access_token=self.importer_token,
        )
        self.assertEqual(replay.code, 200, replay.json_body)
        copied_id = replay.json_body["event_id"]
        finish = self.make_request(
            "POST",
            f"{self.path}/operation/{op}/finish",
            access_token=self.importer_token,
        )
        self.assertEqual(finish.code, 200, finish.json_body)

        # Лиза вступила в локальную группу ПОСЛЕ импорта.
        self.get_success(
            inject_member_event(self.hs, self.target, ASSISTANT_USER_ID, Membership.JOIN)
        )
        # Проверка для переноса капсул и новых импортов не падает с REMOTE_AUDIENCE.
        recheck = self.make_request(
            "POST",
            f"{self.path}/check",
            {"source_room_id": self.source},
            access_token=self.importer_token,
        )
        self.assertEqual(recheck.code, 200, recheck.json_body)
        self.assertFalse(recheck.json_body["federated_copy"])
        self.assertFalse(recheck.json_body["target_encrypted"])

        with (
            patch.dict(os.environ, LIZA_HISTORY_MEMORY_KEY=key),
            patch.object(
                self.hs.get_simple_http_client(), "put_json", new_callable=AsyncMock
            ) as send,
        ):
            index = self.make_request(
                "GET", f"{self.path}/memory", access_token=self.importer_token
            )
            self.assertEqual(index.code, 200, index.json_body)
            self.assertEqual(index.json_body, {"operations": [op], "excluded": 0})

            send.return_value = {"added": 1, "existing": 0}
            submit = self.make_request(
                "POST",
                f"{self.path}/memory/{op}",
                {
                    "confirmed": True,
                    "messages": [
                        {
                            "event_id": copied_id,
                            "kind": "text",
                            "text": "Решение из старого чата",
                        }
                    ],
                },
                access_token=self.importer_token,
            )
            self.assertEqual(submit.code, 200, submit.json_body)
            sent_payload = send.await_args.args[1]
            self.assertEqual(
                sent_payload["messages"][0]["name"], "Александр Новокшонов"
            )

            # Новый живой участник по-прежнему исключает прошлую операцию из памяти.
            self.helper.invite(self.target, targ=self.author, tok=self.owner_token)
            self.helper.join(self.target, user=self.author, tok=self.author_token)
            excluded = self.make_request(
                "GET", f"{self.path}/memory", access_token=self.importer_token
            )
            self.assertEqual(excluded.code, 200, excluded.json_body)
            self.assertEqual(excluded.json_body, {"operations": [], "excluded": 1})

        # Новая локальная комната, где Лиза уже состоит до импорта, остаётся локальной копией.
        fresh_target = self._group()
        self.helper.invite(fresh_target, targ=self.importer, tok=self.owner_token)
        self.helper.join(fresh_target, user=self.importer, tok=self.importer_token)
        self.get_success(
            inject_member_event(self.hs, fresh_target, ASSISTANT_USER_ID, Membership.JOIN)
        )
        fresh_check = self.make_request(
            "POST",
            f"/_matrix/client/unstable/ru.liza.history_import/v1/rooms/{fresh_target}/check",
            {"source_room_id": self.source},
            access_token=self.importer_token,
        )
        self.assertEqual(fresh_check.code, 200, fresh_check.json_body)
        self.assertFalse(fresh_check.json_body["federated_copy"])
        self.assertFalse(fresh_check.json_body["target_encrypted"])
