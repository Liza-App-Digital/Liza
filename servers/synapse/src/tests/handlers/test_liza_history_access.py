# SPDX-License-Identifier: AGPL-3.0-or-later

import hashlib
import json
from io import BytesIO
from unittest.mock import AsyncMock, Mock

from twisted.test.proto_helpers import MemoryReactor
from twisted.web.resource import Resource

from synapse.api.constants import Membership
from synapse.api.errors import AuthError
from synapse.appservice import ApplicationService
from synapse.handlers import liza_history_access
from synapse.handlers.liza_history_access import (
    ASSISTANT_SERVER_NAME,
    ASSISTANT_USER_ID,
    filter_outbound_pdus_for_history_rooms,
    is_federation_pdu_allowed_for_history_room,
)
from synapse.handlers.liza_history_import import LizaHistoryImport
from synapse.handlers.liza_history_import_content import (
    IMPORT_FIELD,
    IMPORT_SERVICE,
    VOICE_FIELD,
)
from synapse.rest import ClientRestResource, admin
from synapse.rest.client import login, media, room, sync
from synapse.server import HomeServer
from synapse.types import JsonDict, UserID, create_requester
from synapse.util.clock import Clock
from synapse.visibility import (
    filter_and_transform_events_for_client,
    filter_events_for_server,
)

from tests.test_utils import SMALL_PNG
from tests.test_utils.event_injection import inject_event, inject_member_event
from tests.unittest import HomeserverTestCase, override_config


class LizaHistoryAccessTestCase(HomeserverTestCase):
    servlets = [
        admin.register_servlets,
        login.register_servlets,
        media.register_servlets,
        room.register_servlets,
        sync.register_servlets,
    ]

    def make_homeserver(self, reactor: MemoryReactor, clock: Clock) -> HomeServer:
        config = self.default_config()
        config["media_store_path"] = self.mktemp()
        config["enable_authenticated_media"] = False
        return self.setup_test_homeserver(config=config)

    def create_resource_dict(self) -> dict[str, Resource]:
        resources = super().create_resource_dict()
        resources["/_matrix/media"] = self.hs.get_media_repository_resource()
        return resources

    def prepare(self, reactor: MemoryReactor, clock: Clock, hs: HomeServer) -> None:
        self.store = hs.get_datastores().main
        self.alice = self.register_user("alice", "pass")
        self.alice_token = self.login("alice", "pass")
        self.bob = self.register_user("bob", "pass")
        self.bob_token = self.login("bob", "pass")
        self.room_id = self.helper.create_room_as(
            self.alice, is_public=False, tok=self.alice_token
        )

    def _protect_room(self) -> None:
        self.get_success(
            self.store.db_pool.simple_insert(
                "liza_history_import_rooms",
                {"room_id": self.room_id, "audience": json.dumps([self.alice])},
            )
        )

    def _create_job(self, manifest: JsonDict | None = None) -> str:
        operation_id = "test-operation"
        manifest = {"items": [{"source_sender": self.alice}], **(manifest or {})}
        self.get_success(
            self.store.db_pool.simple_insert(
                "liza_history_imports",
                {
                    "operation_id": operation_id,
                    "target_room_id": self.room_id,
                    "source_room_id": "!source:test",
                    "requester": self.alice,
                    "audience": json.dumps([self.alice]),
                    "manifest": json.dumps(manifest),
                    "started_ts": 1,
                },
            )
        )
        return operation_id

    def _register_imported_event(self, event_id: str, operation_id: str) -> None:
        self.get_success(
            self.store.db_pool.simple_insert(
                "liza_history_import_events",
                {
                    "operation_id": operation_id,
                    "ordinal": 0,
                    "event_id": event_id,
                    "target_room_id": self.room_id,
                },
            )
        )

    def _send(self, body: str) -> str:
        return self.helper.send(self.room_id, body, tok=self.alice_token)["event_id"]

    def _join_bob(self) -> None:
        self.helper.invite(self.room_id, self.alice, self.bob, tok=self.alice_token)
        self.helper.join(self.room_id, self.bob, tok=self.bob_token)

    def test_future_joiner_only_receives_messages_sent_while_joined(self) -> None:
        before_join = self._send("Before joining")
        self._protect_room()
        self._join_bob()
        after_join = self._send("After joining")

        channel = self.make_request(
            "GET", f"/rooms/{self.room_id}/messages?dir=b", access_token=self.bob_token
        )
        self.assertEqual(channel.code, 200, channel.result)
        message_ids = {event["event_id"] for event in channel.json_body["chunk"]}
        self.assertIn(after_join, message_ids)
        self.assertNotIn(before_join, message_ids)

        channel = self.make_request(
            "GET",
            "/sync",
            access_token=self.bob_token,
        )
        self.assertEqual(channel.code, 200, channel.result)
        timeline = channel.json_body["rooms"]["join"][self.room_id]["timeline"][
            "events"
        ]
        self.assertIn(after_join, {event["event_id"] for event in timeline})
        self.assertNotIn(before_join, {event["event_id"] for event in timeline})

    def test_visibility_override_does_not_expose_history_to_future_joiner(self) -> None:
        before_join = self._send("Before joining")
        self._protect_room()
        self._join_bob()
        event = self.get_success(self.store.get_event(before_join))

        result = self.get_success(
            filter_and_transform_events_for_client(
                self.hs.get_storage_controllers(),
                self.bob,
                [event],
                always_include_ids=frozenset({before_join}),
                filter_send_to_client=False,
            )
        )
        self.assertEqual(result, [])

    def test_unprotected_room_keeps_shared_history(self) -> None:
        before_join = self._send("Shared history")
        self._join_bob()

        channel = self.make_request(
            "GET",
            f"/rooms/{self.room_id}/event/{before_join}",
            access_token=self.bob_token,
        )
        self.assertEqual(channel.code, 200, channel.result)

    def test_protected_room_rejects_federation(self) -> None:
        self._protect_room()
        self.get_failure(
            self.hs.get_federation_server().check_server_matches_acl(
                "another.example", self.room_id
            ),
            AuthError,
        )

    def test_protected_room_rejects_remote_invite(self) -> None:
        self._protect_room()
        self.helper.invite(
            self.room_id,
            self.alice,
            "@remote:another.example",
            tok=self.alice_token,
            expect_code=403,
        )
        self.helper.invite(
            self.room_id,
            self.alice,
            f"@otherbot:{ASSISTANT_SERVER_NAME}",
            tok=self.alice_token,
            expect_code=403,
        )

    def test_protected_room_allows_assistant_without_exposing_history(self) -> None:
        before_join = self._send("Before assistant joined")
        self._protect_room()
        operation_id = self._create_job()
        imported = self._send("Imported private history")
        self._register_imported_event(imported, operation_id)

        # Пока ассистент не приглашён, сервер ботов не проходит проверку доступа.
        self.get_failure(
            self.hs.get_federation_server().check_server_matches_acl(
                ASSISTANT_SERVER_NAME, self.room_id
            ),
            AuthError,
        )

        # Приглашение @liza:bots.liza.ru проходит проверку защищённой комнаты.
        # При приглашении Synapse запрашивает профиль бота на удалённом сервере.
        self.patch(
            self.hs.get_federation_client(),
            "make_query",
            AsyncMock(return_value={"displayname": "Лиза"}),
        )
        send_invite = AsyncMock(side_effect=lambda target_host, event: event)
        self.patch(self.hs.get_federation_handler(), "send_invite", send_invite)
        self.helper.invite(
            self.room_id,
            self.alice,
            ASSISTANT_USER_ID,
            tok=self.alice_token,
            expect_code=200,
        )
        send_invite.assert_awaited_once()
        self.get_success(
            self.hs.get_federation_server().check_server_matches_acl(
                ASSISTANT_SERVER_NAME, self.room_id
            )
        )

        # После вступления ассистент видит только новые сообщения, но не импорт и не старые.
        self.get_success(
            inject_member_event(self.hs, self.room_id, ASSISTANT_USER_ID, Membership.JOIN)
        )
        after_join = self._send("After assistant joined")

        events = self.get_success(
            self.store.get_events_as_list([before_join, imported, after_join])
        )
        visible_no_redact = self.get_success(
            filter_events_for_server(
                self.hs.get_storage_controllers(),
                ASSISTANT_SERVER_NAME,
                self.hs.hostname,
                events,
                redact=False,
                filter_out_erased_senders=False,
                filter_out_remote_partial_state_events=False,
            )
        )
        self.assertEqual([e.event_id for e in visible_no_redact], [after_join])

        visible_with_redact = self.get_success(
            filter_events_for_server(
                self.hs.get_storage_controllers(),
                ASSISTANT_SERVER_NAME,
                self.hs.hostname,
                events,
                redact=True,
                filter_out_erased_senders=False,
                filter_out_remote_partial_state_events=False,
            )
        )
        # Импортированная копия не отдаётся даже в усечённом виде; сообщение до входа — только без тела.
        by_id = {e.event_id: e for e in visible_with_redact}
        self.assertNotIn(imported, by_id)
        self.assertIn(after_join, by_id)
        self.assertEqual(by_id[after_join].content.get("body"), "After assistant joined")
        if before_join in by_id:
            self.assertEqual(dict(by_id[before_join].content), {})

        # Исходящие PDU для bots.liza.ru отбрасывают импорт, но пропускают живые сообщения.
        outbound_assistant = self.get_success(
            filter_outbound_pdus_for_history_rooms(
                self.store, ASSISTANT_SERVER_NAME, events
            )
        )
        self.assertNotIn(imported, {e.event_id for e in outbound_assistant})
        self.assertIn(after_join, {e.event_id for e in outbound_assistant})
        outbound_other = self.get_success(
            filter_outbound_pdus_for_history_rooms(
                self.store, "another.example", events
            )
        )
        self.assertEqual(outbound_other, [])

        # Входящий PDU в защищённую комнату допускается только от @liza:bots.liza.ru.
        assistant_pdu = Mock(
            type="m.room.message",
            sender=ASSISTANT_USER_ID,
            state_key=None,
            content={"body": "Ответ"},
        )
        other_bot_pdu = Mock(
            type="m.room.message",
            sender=f"@otherbot:{ASSISTANT_SERVER_NAME}",
            state_key=None,
            content={"body": "Чужой бот"},
        )
        self.assertTrue(
            self.get_success(
                is_federation_pdu_allowed_for_history_room(
                    self.store, self.room_id, ASSISTANT_SERVER_NAME, assistant_pdu
                )
            )
        )
        self.assertFalse(
            self.get_success(
                is_federation_pdu_allowed_for_history_room(
                    self.store, self.room_id, ASSISTANT_SERVER_NAME, other_bot_pdu
                )
            )
        )

        # После выхода ассистента сервер ботов снова полностью отрезан от защищённой комнаты.
        self.get_success(
            inject_member_event(
                self.hs, self.room_id, ASSISTANT_USER_ID, Membership.LEAVE
            )
        )
        self.get_failure(
            self.hs.get_federation_server().check_server_matches_acl(
                ASSISTANT_SERVER_NAME, self.room_id
            ),
            AuthError,
        )
        self.assertEqual(
            self.get_success(
                filter_events_for_server(
                    self.hs.get_storage_controllers(),
                    ASSISTANT_SERVER_NAME,
                    self.hs.hostname,
                    events,
                    redact=True,
                    filter_out_erased_senders=False,
                    filter_out_remote_partial_state_events=False,
                )
            ),
            [],
        )

    def test_imported_event_requires_audience_and_current_membership(self) -> None:
        self._protect_room()
        operation_id = self._create_job()
        self._join_bob()
        imported = self._send("Imported copy")
        self._register_imported_event(imported, operation_id)
        path = f"/rooms/{self.room_id}/event/{imported}"

        self.assertEqual(
            self.make_request("GET", path, access_token=self.alice_token).code, 200
        )
        self.assertEqual(
            self.make_request("GET", path, access_token=self.bob_token).code, 404
        )
        self.helper.leave(self.room_id, self.alice, tok=self.alice_token)
        self.assertEqual(
            self.make_request("GET", path, access_token=self.alice_token).code, 404
        )

    def test_redaction_does_not_remove_import_protection(self) -> None:
        self._protect_room()
        operation_id = self._create_job()
        self._join_bob()
        imported = self._send("Imported copy")
        self._register_imported_event(imported, operation_id)
        channel = self.make_request(
            "PUT",
            f"/rooms/{self.room_id}/redact/{imported}/redact1",
            {},
            access_token=self.alice_token,
        )
        self.assertEqual(channel.code, 200, channel.result)
        channel = self.make_request(
            "GET",
            f"/rooms/{self.room_id}/event/{imported}",
            access_token=self.bob_token,
        )
        self.assertEqual(channel.code, 404, channel.result)

    def test_search_does_not_reveal_hidden_copy_count(self) -> None:
        self._protect_room()
        operation_id = self._create_job()
        self._join_bob()
        imported = self._send("blueviolet")
        self._register_imported_event(imported, operation_id)
        channel = self.make_request(
            "POST",
            "/search",
            {"search_categories": {"room_events": {"search_term": "blueviolet"}}},
            access_token=self.bob_token,
        )
        self.assertEqual(channel.code, 200, channel.result)
        results = channel.json_body["search_categories"]["room_events"]
        self.assertEqual(results["results"], [])
        self.assertEqual(results["count"], 0)
        self.assertEqual(results["highlights"], [])

    def test_bundled_edit_cannot_reveal_hidden_copy(self) -> None:
        self._protect_room()
        operation_id = self._create_job()
        self._join_bob()
        original = self._send("Visible message")
        edit = self.helper.send_event(
            self.room_id,
            "m.room.message",
            {
                "msgtype": "m.text",
                "body": "* Imported edit",
                "m.new_content": {"msgtype": "m.text", "body": "Imported edit"},
                "m.relates_to": {"rel_type": "m.replace", "event_id": original},
            },
            tok=self.alice_token,
        )["event_id"]
        self._register_imported_event(edit, operation_id)

        channel = self.make_request(
            "GET",
            f"/rooms/{self.room_id}/event/{original}",
            access_token=self.bob_token,
        )
        self.assertEqual(channel.code, 200, channel.result)
        self.assertNotIn(
            "m.replace", channel.json_body.get("unsigned", {}).get("m.relations", {})
        )

    def test_federation_cannot_receive_even_redacted_copies(self) -> None:
        self._protect_room()
        operation_id = self._create_job()
        imported = self._send("Imported copy")
        self._register_imported_event(imported, operation_id)
        event = self.get_success(self.store.get_event(imported))
        result = self.get_success(
            filter_events_for_server(
                self.hs.get_storage_controllers(),
                "another.example",
                self.hs.hostname,
                [event],
                redact=True,
                filter_out_erased_senders=False,
                filter_out_remote_partial_state_events=False,
            )
        )
        self.assertEqual(result, [])

    @override_config({"experimental_features": {"msc2654_enabled": True}})
    def test_imported_mention_does_not_create_push_or_unread_actions(self) -> None:
        self._protect_room()
        self._join_bob()
        service = ApplicationService(
            "test-token", IMPORT_SERVICE, UserID.from_string(self.alice)
        )
        requester = create_requester(self.alice, app_service=service)
        event_handler = self.hs.get_event_creation_handler()
        evaluator = self.hs.get_bulk_push_rule_evaluator()
        for kind in (None, "event", "marker"):
            with self.subTest(kind=kind):
                content = {
                    "msgtype": "m.text",
                    "body": "Mention in a message",
                    "m.mentions": {"user_ids": [self.bob]},
                }
                if kind:
                    content[IMPORT_FIELD] = {"kind": kind}

                event, unpersisted = self.get_success(
                    event_handler.create_event(
                        requester,
                        {
                            "type": "m.room.message",
                            "room_id": self.room_id,
                            "sender": self.alice,
                            "content": content,
                        },
                        history_import=kind is not None,
                    )
                )
                context = self.get_success(unpersisted.persist(event))
                self.get_success(
                    evaluator.action_for_events_by_user([(event, context)])
                )
                actions = self.get_success(
                    self.store.db_pool.simple_select_list(
                        "event_push_actions_staging",
                        {"event_id": event.event_id, "user_id": self.bob},
                        ("notif", "unread"),
                    )
                )
                self.assertEqual(actions, [] if kind else [(1, 1)])

    def test_import_upload_and_room_api_are_registered_on_their_workers(self) -> None:
        service = ApplicationService(
            "test-token", IMPORT_SERVICE, UserID.from_string(self.alice)
        )
        self.patch(self.store, "get_app_service_by_id", Mock(return_value=service))
        main_registrations = Mock()
        self.patch(ClientRestResource, "register_paths", main_registrations)
        self.patch(self.hs.config.media, "can_load_media_repo", False)
        ClientRestResource(self.hs, servlet_groups=["client"])
        main_servlets = {call.args[3] for call in main_registrations.call_args_list}
        self.assertIn("_MenuServlet", main_servlets)
        self.assertNotIn("_MediaServlet", main_servlets)

        media_registrations = Mock()
        self.patch(ClientRestResource, "register_paths", media_registrations)
        self.patch(self.hs.config.worker, "worker_app", "synapse.app.generic_worker")
        self.patch(self.hs.config.media, "can_load_media_repo", True)
        ClientRestResource(self.hs, servlet_groups=["media"])
        media_servlets = {call.args[3] for call in media_registrations.call_args_list}
        self.assertIn("_MediaServlet", media_servlets)
        self.assertNotIn("_MenuServlet", media_servlets)

    def test_import_media_ids_are_routable_and_stable_across_retries(self) -> None:
        digest = hashlib.sha256(SMALL_PNG).hexdigest()
        operation_id = self._create_job(
            {"media": {digest: {"content_type": "image/png", "size": len(SMALL_PNG)}}}
        )
        service = ApplicationService(
            "test-token", IMPORT_SERVICE, UserID.from_string(self.alice)
        )
        importer = LizaHistoryImport(self.hs, service)
        self.patch(importer, "_recheck", AsyncMock())
        requester = create_requester(self.alice)

        def upload() -> JsonDict:
            return self.get_success(
                importer.upload(
                    requester, self.room_id, operation_id, digest, BytesIO(SMALL_PNG)
                )
            )

        first_upload = upload()
        self.assertRegex(first_upload["uri"], r"/[A-Za-z]{24}-liza-history$")
        self.assertEqual(upload(), first_upload)

    def test_media_requires_current_membership_and_disables_caching(self) -> None:
        self._protect_room()
        operation_id = self._create_job()
        self._join_bob()
        upload = self.make_request(
            "POST",
            "/_matrix/media/v3/upload?filename=picture.png",
            SMALL_PNG,
            access_token=self.alice_token,
            shorthand=False,
            content_type=b"image/png",
        )
        self.assertEqual(upload.code, 200, upload.result)
        uri = upload.json_body["content_uri"].removeprefix("mxc://")
        self.get_success(
            self.store.db_pool.simple_insert(
                "liza_history_import_media",
                {
                    "operation_id": operation_id,
                    "sha256": "0" * 64,
                    "media_id": uri.split("/", 1)[1],
                },
            )
        )

        for endpoint in (f"download/{uri}", f"thumbnail/{uri}?width=32&height=32"):
            with self.subTest(endpoint=endpoint):
                auth_path = f"/_matrix/client/v1/media/{endpoint}"
                legacy_path = f"/_matrix/media/v3/{endpoint}"
                response = self.make_request(
                    "GET",
                    auth_path,
                    access_token=self.alice_token,
                    shorthand=False,
                    custom_headers=[("If-None-Match", "1")],
                )
                self.assertEqual(response.code, 200, response.result)
                self.assertEqual(
                    response.headers.getRawHeaders(b"Cache-Control"),
                    [b"private, no-store"],
                )
                self.assertFalse(response.headers.hasHeader(b"ETag"))
                response = self.make_request(
                    "GET",
                    auth_path,
                    access_token=self.bob_token,
                    shorthand=False,
                    custom_headers=[("If-None-Match", "1")],
                )
                self.assertEqual(response.code, 404, response.result)
                response = self.make_request("GET", legacy_path, shorthand=False)
                self.assertEqual(response.code, 404, response.result)

        self.helper.leave(self.room_id, self.alice, tok=self.alice_token)
        response = self.make_request(
            "GET",
            f"/_matrix/client/v1/media/download/{uri}",
            access_token=self.alice_token,
            shorthand=False,
        )
        self.assertEqual(response.code, 404, response.result)

    def test_legacy_imported_audio_becomes_voice_for_client_without_mutating_cache(
        self,
    ) -> None:
        # AC:RL-private-history-import/70
        self._protect_room()
        operation_id = self._create_job()
        # Событие уже в истории. Обычный клиент не вправе задавать IMPORT_FIELD.
        imported_audio_id = self.get_success(
            inject_event(
                self.hs,
                room_id=self.room_id,
                sender=self.alice,
                type="m.room.message",
                content={
                    "msgtype": "m.audio",
                    "body": "voice.ogg",
                    "url": "mxc://test/imported-voice",
                    "info": {"mimetype": "audio/ogg", "duration": 15000},
                    IMPORT_FIELD: {
                        "kind": "event",
                        "mode": "timeline",
                        "operation_id": operation_id,
                        "ordinal": 0,
                    },
                },
            )
        ).event_id
        self._register_imported_event(imported_audio_id, operation_id)
        regular_audio_id = self.helper.send_event(
            self.room_id,
            "m.room.message",
            {
                "msgtype": "m.audio",
                "body": "song.mp3",
                "url": "mxc://test/regular-song",
                "info": {"mimetype": "audio/mpeg", "duration": 180000},
            },
            tok=self.alice_token,
        )["event_id"]

        self.patch(
            liza_history_access,
            "LEGACY_IMPORTED_VOICE_ROOMS",
            frozenset({self.room_id}),
        )
        cached_imported = self.get_success(self.store.get_event(imported_audio_id))
        cached_regular = self.get_success(self.store.get_event(regular_audio_id))
        self.assertNotIn(VOICE_FIELD, cached_imported.content)

        delivered = self.get_success(
            filter_and_transform_events_for_client(
                self.hs.get_storage_controllers(),
                self.alice,
                [cached_imported, cached_regular],
            )
        )
        by_id = {event.event_id: event for event in delivered}
        self.assertIn(imported_audio_id, by_id)
        self.assertEqual(by_id[imported_audio_id].content.get(VOICE_FIELD), {})
        # Кэш исходного события не мутируется, а обычное аудио не становится голосовым.
        self.assertNotIn(VOICE_FIELD, cached_imported.content)
        self.assertNotIn(VOICE_FIELD, by_id[regular_audio_id].content)

        # Клиентский HTTP-ответ сохраняет исходный event_id и отдаёт маркер голосового.
        channel = self.make_request(
            "GET",
            f"/rooms/{self.room_id}/event/{imported_audio_id}",
            access_token=self.alice_token,
        )
        self.assertEqual(channel.code, 200, channel.result)
        self.assertEqual(channel.json_body["event_id"], imported_audio_id)
        self.assertEqual(channel.json_body["content"].get(VOICE_FIELD), {})
