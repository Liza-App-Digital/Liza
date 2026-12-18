# -*- coding: utf-8 -*-
# Copyright 2025 New Vector Ltd.
# Copyright 2019 The Matrix.org Foundation C.I.C.
#
# SPDX-License-Identifier: AGPL-3.0-only OR LicenseRef-Element-Commercial
# Please see LICENSE files in the repository root for full details.
#
# Originally licensed under the Apache License, Version 2.0:
# <http://www.apache.org/licenses/LICENSE-2.0>.
import base64
import hashlib
import json
from typing import Any, Dict, List
from unittest.mock import MagicMock, patch
from uuid import UUID, uuid5

from aioapns.common import NotificationResult, PushType

from sygnal import apnstruncate
from sygnal._sent_cache import SentCache
from sygnal.apnspushkin import (
    STABLE_APNS_NAMESPACE,
    ApnsPushkin,
    collapse_id_for_event,
)

from tests import testutils

PUSHKIN_ID = "com.example.apns"
PUSHKIN_ID_WITH_PUSH_TYPE = "com.example.apns.push_type"
PUSHKIN_ID_IDENTITY = "com.example.apns.identity"

TEST_CERTFILE_PATH = "/path/to/my/certfile.pem"

DEVICE_EXAMPLE = {"app_id": "com.example.apns", "pushkey": "spqr", "pushkey_ts": 42}
DEVICE_EXAMPLE_WITH_DEFAULT_PAYLOAD = {
    "app_id": "com.example.apns",
    "pushkey": "spqr",
    "pushkey_ts": 42,
    "data": {
        "default_payload": {
            "aps": {
                "mutable-content": 1,
                "alert": {"loc-key": "SINGLE_UNREAD", "loc-args": []},
            }
        }
    },
}

DEVICE_EXAMPLE_WITH_BAD_DEFAULT_PAYLOAD = {
    "app_id": "com.example.apns",
    "pushkey": "badpayload",
    "pushkey_ts": 42,
    "data": {"default_payload": None},
}

DEVICE_EXAMPLE_FOR_PUSH_TYPE_PUSHKIN = {
    "app_id": "com.example.apns.push_type",
    "pushkey": "spqr",
    "pushkey_ts": 42,
}

# Зеркалит боевой default_payload клиента (background_push.dart): mutable-content
# для NSE + звук, но БЕЗ aps.alert. На таком payload баннер рисует NSE, а prio=10
# всё равно легален по критерию Apple (есть aps.sound). Нужен для RL-apns-alert-
# priority AC-3: event_id_only-пуш с этим default_payload → priority == 10.
DEVICE_EXAMPLE_WITH_SOUND_DEFAULT_PAYLOAD = {
    "app_id": "com.example.apns",
    "pushkey": "spqr",
    "pushkey_ts": 42,
    "data": {
        "default_payload": {
            "aps": {
                "mutable-content": 1,
                "sound": "liza_ding.aiff",
            }
        }
    },
}


class ApnsTestCase(testutils.TestCase):
    def _diagnostic_fields(self, message: Dict[str, Any]) -> Dict[str, Any]:
        # Динамический UUID проверяется отдельно; остальной payload по-прежнему
        # сравнивается целиком, включая запрет любых лишних полей.
        trace = message["liza_dispatch_id"]
        self.assertEqual(str(UUID(trace)), trace)
        return {"liza_dispatch_id": trace, "liza_dispatch_attempt": 0}

    def setUp(self) -> None:
        self.apns_mock_class = patch("sygnal.apnspushkin.APNs").start()
        self.apns_mock = MagicMock()
        self.apns_mock_class.return_value = self.apns_mock

        # pretend our certificate exists
        patch("os.path.exists", lambda x: x == TEST_CERTFILE_PATH).start()
        # Since no certificate exists, don't try to read it.
        patch("sygnal.apnspushkin.ApnsPushkin._report_certificate_expiration").start()
        self.addCleanup(patch.stopall)

        super().setUp()

        self.apns_pushkin_snotif = MagicMock()
        test_pushkin = self.get_test_pushkin(PUSHKIN_ID)
        test_pushkin_push_type = self.get_test_pushkin(PUSHKIN_ID_WITH_PUSH_TYPE)
        # type safety: using ignore here due to mypy not handling monkeypatching,
        # see https://github.com/python/mypy/issues/2427
        test_pushkin._send_notification = self.apns_pushkin_snotif  # type: ignore[assignment] # noqa: E501
        test_pushkin_push_type._send_notification = self.apns_pushkin_snotif  # type: ignore[assignment] # noqa: E501
        self.get_test_pushkin(PUSHKIN_ID_IDENTITY)._send_notification = self.apns_pushkin_snotif  # type: ignore[assignment] # noqa: E501
        # Тесты формы payload шлют одно и то же событие много раз подряд;
        # память об отправленном проверяется отдельно на PUSHKIN_ID_IDENTITY.
        for legacy in (test_pushkin, test_pushkin_push_type):
            legacy.sent_cache = SentCache(0, legacy.sygnal.reactor.seconds)

    def get_test_pushkin(self, name: str) -> ApnsPushkin:
        test_pushkin = self.sygnal.pushkins[name]
        assert isinstance(test_pushkin, ApnsPushkin)
        return test_pushkin

    def config_setup(self, config: Dict[str, Any]) -> None:
        super().config_setup(config)
        # send_badge_counts явно True: эти кейсы проверяют апстрим-ветку с числом.
        # Дефолт с LABA-3009 — False (см. ApnsBadgeOwnershipTestCase).
        config["apps"][PUSHKIN_ID] = {
            "type": "apns",
            "certfile": TEST_CERTFILE_PATH,
            "send_badge_counts": True,
        }
        config["apps"][PUSHKIN_ID_WITH_PUSH_TYPE] = {
            "type": "apns",
            "certfile": TEST_CERTFILE_PATH,
            "push_type": "alert",
            "send_badge_counts": True,
        }
        config["apps"][PUSHKIN_ID_IDENTITY] = {
            "type": "apns",
            "certfile": TEST_CERTFILE_PATH,
            "stable_apns_id": True,
            "collapse_by_event": True,
            "alert_clearing": True,
            "sent_timestamp": True,
        }

    def test_payload_truncation(self) -> None:
        """
        Tests that APNS message bodies will be truncated to fit the limits of
        APNS.
        """
        # Arrange
        method = self.apns_pushkin_snotif
        method.side_effect = testutils.make_async_magic_mock(
            NotificationResult("notID", "200")
        )
        test_pushkin = self.get_test_pushkin(PUSHKIN_ID)
        test_pushkin.MAX_JSON_BODY_SIZE = 240

        # Act
        self._request(self._make_dummy_notification([DEVICE_EXAMPLE]))

        # Assert
        self.assertEqual(1, method.call_count)
        ((notification_req,), _kwargs) = method.call_args
        payload = notification_req.message

        self.assertLessEqual(len(apnstruncate.json_encode(payload)), 240)

    def test_payload_truncation_test_validity(self) -> None:
        """
        This tests that L{test_payload_truncation_success} is a valid test
        by showing that not limiting the truncation size would result in a
        longer message.
        """
        # Arrange
        method = self.apns_pushkin_snotif
        method.side_effect = testutils.make_async_magic_mock(
            NotificationResult("notID", "200")
        )
        test_pushkin = self.get_test_pushkin(PUSHKIN_ID)
        test_pushkin.MAX_JSON_BODY_SIZE = 4096

        # Act
        self._request(self._make_dummy_notification([DEVICE_EXAMPLE]))

        # Assert
        self.assertEqual(1, method.call_count)
        ((notification_req,), _kwargs) = method.call_args
        payload = notification_req.message

        self.assertGreater(len(apnstruncate.json_encode(payload)), 200)

    def test_expected(self) -> None:
        """AC:RL-apns-alert-priority/7 — приоритетный фикс НЕ меняет payload:
        ассерт сверяет ВЕСЬ notification_req.message целиком, поэтому любая
        подмена содержимого (а не только заголовков) красит тест.

        Tests the expected case: a good response from APNS means we pass on
        a good response to the homeserver.
        """
        # Arrange
        method = self.apns_pushkin_snotif
        method.side_effect = testutils.make_async_magic_mock(
            NotificationResult("notID", "200")
        )

        # Act
        resp = self._request(self._make_dummy_notification([DEVICE_EXAMPLE]))

        # Assert
        self.assertEqual(1, method.call_count)
        ((notification_req,), _kwargs) = method.call_args

        self.assertEqual(
            {
                **self._diagnostic_fields(notification_req.message),
                "room_id": "!slw48wfj34rtnrf:example.com",
                "event_id": "$qTOWWTEL48yPm3uT-gdNhFcoHxfKbZuqRVnnWWSkGBs",
                "aps": {
                    "alert": {
                        "loc-key": "MSG_FROM_USER_IN_ROOM_WITH_CONTENT",
                        "loc-args": [
                            "Major Tom",
                            "Mission Control",
                            "I'm floating in a most peculiar way.",
                        ],
                    },
                    "badge": 3,
                },
                "content": {
                    "msgtype": "m.text",
                    "body": "I'm floating in a most peculiar way.",
                },
                "counts": '{"unread": 2, "missed_calls": 1}',
                "room_name": "Mission Control",
                "sender": "@exampleuser:matrix.org",
                "sender_display_name": "Major Tom",
                "type": "m.room.message",
            },
            notification_req.message,
        )

        self.assertEqual({"rejected": []}, resp)

    def test_expected_event_id_only_with_default_payload(self) -> None:
        """
        Tests the expected fallback case: a good response from APNS means we pass on
        a good response to the homeserver.
        """
        # Arrange
        method = self.apns_pushkin_snotif
        method.side_effect = testutils.make_async_magic_mock(
            NotificationResult("notID", "200")
        )

        # Act
        resp = self._request(
            self._make_dummy_notification_event_id_only(
                [DEVICE_EXAMPLE_WITH_DEFAULT_PAYLOAD]
            )
        )

        # Assert
        self.assertEqual(1, method.call_count)
        ((notification_req,), _kwargs) = method.call_args

        self.assertEqual(
            {
                **self._diagnostic_fields(notification_req.message),
                "room_id": "!slw48wfj34rtnrf:example.com",
                "event_id": "$qTOWWTEL48yPm3uT-gdNhFcoHxfKbZuqRVnnWWSkGBs",
                "unread_count": 2,
                "aps": {
                    "alert": {"loc-key": "SINGLE_UNREAD", "loc-args": []},
                    "mutable-content": 1,
                },
            },
            notification_req.message,
        )

        self.assertEqual({"rejected": []}, resp)

    def test_expected_badge_only_with_default_payload(self) -> None:
        """
        Tests the expected fallback case: a good response from APNS means we pass on
        a good response to the homeserver.
        """
        # Arrange
        method = self.apns_pushkin_snotif
        method.side_effect = testutils.make_async_magic_mock(
            NotificationResult("notID", "200")
        )

        # Act
        resp = self._request(
            self._make_dummy_notification_badge_only(
                [DEVICE_EXAMPLE_WITH_DEFAULT_PAYLOAD]
            )
        )

        # Assert
        self.assertEqual(1, method.call_count)
        ((notification_req,), _kwargs) = method.call_args

        self.assertEqual(
            {"aps": {"badge": 2}, "counts": '{"unread": 2}'},
            notification_req.message,
        )

        self.assertEqual({"rejected": []}, resp)

    def test_expected_full_with_default_payload(self) -> None:
        """
        Tests the expected fallback case: a good response from APNS means we pass on
        a good response to the homeserver.
        """
        # Arrange
        method = self.apns_pushkin_snotif
        method.side_effect = testutils.make_async_magic_mock(
            NotificationResult("notID", "200")
        )

        # Act
        resp = self._request(
            self._make_dummy_notification([DEVICE_EXAMPLE_WITH_DEFAULT_PAYLOAD])
        )

        # Assert
        self.assertEqual(1, method.call_count)
        ((notification_req,), _kwargs) = method.call_args

        self.assertEqual(
            {
                **self._diagnostic_fields(notification_req.message),
                "room_id": "!slw48wfj34rtnrf:example.com",
                "event_id": "$qTOWWTEL48yPm3uT-gdNhFcoHxfKbZuqRVnnWWSkGBs",
                "aps": {
                    "alert": {
                        "loc-key": "MSG_FROM_USER_IN_ROOM_WITH_CONTENT",
                        "loc-args": [
                            "Major Tom",
                            "Mission Control",
                            "I'm floating in a most peculiar way.",
                        ],
                    },
                    "badge": 3,
                    "mutable-content": 1,
                },
                "content": {
                    "msgtype": "m.text",
                    "body": "I'm floating in a most peculiar way.",
                },
                "counts": '{"unread": 2, "missed_calls": 1}',
                "room_name": "Mission Control",
                "sender": "@exampleuser:matrix.org",
                "sender_display_name": "Major Tom",
                "type": "m.room.message",
            },
            notification_req.message,
        )

        self.assertEqual({"rejected": []}, resp)

    def test_misconfigured_payload_is_rejected(self) -> None:
        """Test that a malformed default_payload causes pushkey to be rejected"""

        resp = self._request(
            self._make_dummy_notification([DEVICE_EXAMPLE_WITH_BAD_DEFAULT_PAYLOAD])
        )

        self.assertEqual({"rejected": ["badpayload"]}, resp)

    def test_rejection(self) -> None:
        """
        Tests the rejection case: a rejection response from APNS leads to us
        passing on a rejection to the homeserver.
        """
        # Arrange
        method = self.apns_pushkin_snotif
        method.side_effect = testutils.make_async_magic_mock(
            NotificationResult("notID", "410", description="Unregistered")
        )

        # Act
        resp = self._request(self._make_dummy_notification([DEVICE_EXAMPLE]))

        # Assert
        self.assertEqual(1, method.call_count)
        self.assertEqual({"rejected": ["spqr"]}, resp)

    def test_no_retry_on_4xx(self) -> None:
        """
        Test that we don't retry when we get a 4xx error but do not mark as
        rejected.
        """
        # Arrange
        method = self.apns_pushkin_snotif
        method.side_effect = testutils.make_async_magic_mock(
            NotificationResult("notID", "429", description="TooManyRequests")
        )

        # Act
        resp = self._request(self._make_dummy_notification([DEVICE_EXAMPLE]))

        # Assert
        self.assertEqual(1, method.call_count)
        self.assertEqual(502, resp)

    def test_retry_on_5xx(self) -> None:
        """
        Test that we DO retry when we get a 5xx error and do not mark as
        rejected.
        """
        # Arrange
        method = self.apns_pushkin_snotif
        method.side_effect = testutils.make_async_magic_mock(
            NotificationResult("notID", "503", description="ServiceUnavailable")
        )

        # Act
        resp = self._request(self._make_dummy_notification([DEVICE_EXAMPLE]))

        # Assert
        self.assertGreater(method.call_count, 1)
        self.assertEqual(502, resp)

    def test_expected_with_push_type(self) -> None:
        """
        Tests the expected case: a good response from APNS means we pass on
        a good response to the homeserver.
        """
        # Arrange
        method = self.apns_pushkin_snotif
        method.side_effect = testutils.make_async_magic_mock(
            NotificationResult("notID", "200")
        )

        # Act
        resp = self._request(
            self._make_dummy_notification([DEVICE_EXAMPLE_FOR_PUSH_TYPE_PUSHKIN])
        )

        # Assert
        self.assertEqual(1, method.call_count)
        ((notification_req,), _kwargs) = method.call_args

        self.assertEqual(
            {
                **self._diagnostic_fields(notification_req.message),
                "room_id": "!slw48wfj34rtnrf:example.com",
                "event_id": "$qTOWWTEL48yPm3uT-gdNhFcoHxfKbZuqRVnnWWSkGBs",
                "aps": {
                    "alert": {
                        "loc-key": "MSG_FROM_USER_IN_ROOM_WITH_CONTENT",
                        "loc-args": [
                            "Major Tom",
                            "Mission Control",
                            "I'm floating in a most peculiar way.",
                        ],
                    },
                    "badge": 3,
                },
                "content": {
                    "msgtype": "m.text",
                    "body": "I'm floating in a most peculiar way.",
                },
                "counts": '{"unread": 2, "missed_calls": 1}',
                "room_name": "Mission Control",
                "sender": "@exampleuser:matrix.org",
                "sender_display_name": "Major Tom",
                "type": "m.room.message",
            },
            notification_req.message,
        )

        self.assertEqual(PushType.ALERT, notification_req.push_type)

        # AC:RL-apns-alert-priority/8 — приоритет и push_type сосуществуют: даже
        # для pushkin с push_type=alert обычное сообщение уходит priority == 10.
        self.assertEqual(10, notification_req.priority)

        self.assertEqual({"rejected": []}, resp)

    # ------------------------------------------------------------------
    # RL-apns-alert-priority — приоритет доставки APNs по содержимому payload.
    #
    # Synapse шлёт prio="low" для всех обычных (не-highlight/не-encrypted)
    # сообщений (httppusher.py:472-480). Раньше apnspushkin понижал такие пуши до
    # APNs prio=5, а Apple низкоприоритетные пуши коалесцирует/придерживает
    # минутами → баннер приходил через ~10 мин, уже после прочтения. Фикс: prio=10
    # для видимых alert-пушей (aps несёт alert/sound/badge), prio=5 только для
    # истинно тихих. Матрица обязательно с prio:"low" — dummy по умолчанию "high"
    # (testutils.py) замаскировал бы регресс. Ассерт на РЕАЛЬНОМ NotificationRequest.
    # ------------------------------------------------------------------

    def _priority_of(self, notification: Dict[str, Any]) -> int:
        """Диспатчит notification и возвращает NotificationRequest.priority."""
        method = self.apns_pushkin_snotif
        method.side_effect = testutils.make_async_magic_mock(
            NotificationResult("notID", "200")
        )
        self._request(notification)
        self.assertEqual(1, method.call_count)
        ((notification_req,), _kwargs) = method.call_args
        return notification_req.priority

    def test_priority_text_message_low_prio_is_high(self) -> None:
        """ledger:RL-apns-alert-priority
        AC:RL-apns-alert-priority/1 — обычное текстовое сообщение (aps.alert),
        Synapse прислал prio="low" → APNs priority == 10 (немедленная доставка)."""
        notif = self._make_dummy_notification([DEVICE_EXAMPLE])
        notif["notification"]["prio"] = "low"
        self.assertEqual(10, self._priority_of(notif))

    def test_priority_media_message_low_prio_is_high(self) -> None:
        """AC:RL-apns-alert-priority/2 — медиа-пуш (m.image → aps.alert),
        prio="low" → priority == 10."""
        notif = self._make_dummy_notification([DEVICE_EXAMPLE])
        notif["notification"]["prio"] = "low"
        notif["notification"]["content"] = {"msgtype": "m.image", "body": "photo.jpg"}
        self.assertEqual(10, self._priority_of(notif))

    def test_priority_event_id_only_with_sound_is_high(self) -> None:
        """AC:RL-apns-alert-priority/3 — event_id_only-пуш (mention/e2ee, баннер
        рисует NSE, aps.alert НЕТ) с боевым default_payload (aps.sound),
        prio="low" → priority == 10 (aps.sound делает prio=10 легальным у Apple)."""
        notif = self._make_dummy_notification_event_id_only(
            [DEVICE_EXAMPLE_WITH_SOUND_DEFAULT_PAYLOAD]
        )
        notif["notification"]["prio"] = "low"
        self.assertEqual(10, self._priority_of(notif))

    def test_priority_story_low_prio_is_high(self) -> None:
        """AC:RL-apns-alert-priority/4 — story-пуш (com.liza.story → aps.alert),
        prio="low" → priority == 10."""
        notif = self._make_dummy_notification([DEVICE_EXAMPLE])
        notif["notification"]["prio"] = "low"
        notif["notification"]["room_name"] = "Stories - ivan"
        notif["notification"]["content"] = {"com.liza.story": {"expires_ts": 1}}
        self.assertEqual(10, self._priority_of(notif))

    def test_priority_silent_payload_without_aps_content_is_low(self) -> None:
        """AC:RL-apns-alert-priority/5 (red-proof, обратен AC-1) — event_id_only-пуш
        БЕЗ default_payload (пустой aps, нет alert/sound/badge) → priority == 5.
        Так тихий фон не будит экран; если фикс форсит 10 всем подряд — падает."""
        notif = self._make_dummy_notification_event_id_only([DEVICE_EXAMPLE])
        notif["notification"]["prio"] = "low"
        self.assertEqual(5, self._priority_of(notif))

    def test_priority_counts_only_without_badge_is_not_dispatched(self) -> None:
        """AC:RL-apns-alert-priority/6 — counts-only пуш без loc_key и без badge
        (пустой counts) → _get_payload_full == None → диспатча нет вовсе
        (регресс-якорь: приоритет к нему не применяется)."""
        method = self.apns_pushkin_snotif
        method.side_effect = testutils.make_async_magic_mock(
            NotificationResult("notID", "200")
        )
        notif = {
            "notification": {
                "id": "",
                "type": None,
                "sender": "",
                "counts": {},
                "devices": [DEVICE_EXAMPLE],
            }
        }
        self._request(notif)
        self.assertEqual(0, method.call_count)

    # ------------------------------------------------------------------
    # RL-push-clearing-silent — counts-only (своя квитанция) → тихий
    # background-пуш «почисти шторку», только клиентам с liza_clear_v.
    # howItWoks/pushes.md §21.
    # ------------------------------------------------------------------

    def _clearing_device(self, **extra: Any) -> Dict[str, Any]:
        default_payload: Dict[str, Any] = {
            "client_name": "Liza ios",
            "platform": "ios",
            "liza_clear_v": 1,
            "aps": {"mutable-content": 1, "sound": "liza_ding.aiff"},
        }
        default_payload.update(extra)
        return {
            "app_id": "com.example.apns",
            "pushkey": "spqr",
            "pushkey_ts": 42,
            "data": {"default_payload": default_payload},
        }

    def _dispatch_clearing(self, device: Dict[str, Any], unread: int = 0) -> Any:
        method = self.apns_pushkin_snotif
        method.side_effect = testutils.make_async_magic_mock(
            NotificationResult("notID", "200")
        )
        notif = self._make_dummy_notification_badge_only([device])
        notif["notification"]["counts"] = {"unread": unread}
        resp = self._request(notif)
        self.assertEqual({"rejected": []}, resp)
        return method

    def test_clearing_push_is_silent_background(self) -> None:
        """ledger:RL-push-clearing-silent
        AC:RL-push-clearing-silent/1 — counts-only + liza_clear_v → ровно одна
        отправка: push_type=background, priority 5, aps только content-available
        (без alert/sound/badge/mutable-content из default_payload), TTL задан."""
        method = self._dispatch_clearing(self._clearing_device())
        self.assertEqual(1, method.call_count)
        ((req,), _kwargs) = method.call_args
        self.assertEqual(PushType.BACKGROUND, req.push_type)
        self.assertEqual(5, req.priority)
        self.assertEqual({"content-available": 1}, req.message["aps"])
        self.assertEqual(ApnsPushkin.CLEARING_PUSH_TTL_SECONDS, req.time_to_live)

    def test_clearing_push_payload_carries_counts_and_client_name(self) -> None:
        """AC:RL-push-clearing-silent/2 — payload: counts.unread (форма, которую
        читает PushNotification.fromJson), client_name/platform из default_payload
        (маршрут мультиаккаунта), маркер liza_clear."""
        method = self._dispatch_clearing(self._clearing_device(), unread=3)
        ((req,), _kwargs) = method.call_args
        self.assertEqual({"unread": 3}, req.message["counts"])
        self.assertEqual("Liza ios", req.message["client_name"])
        self.assertEqual("ios", req.message["platform"])
        self.assertEqual(1, req.message["liza_clear"])

    def test_clearing_push_on_push_type_pushkin_is_still_background(self) -> None:
        """AC:RL-push-clearing-silent/1 — push_type per-request: даже pushkin с
        push_type=alert в конфиге шлёт clearing как background."""
        device = self._clearing_device()
        device["app_id"] = PUSHKIN_ID_WITH_PUSH_TYPE
        method = self._dispatch_clearing(device)
        ((req,), _kwargs) = method.call_args
        self.assertEqual(PushType.BACKGROUND, req.push_type)

    def test_clearing_push_not_sent_without_capability(self) -> None:
        """AC:RL-push-clearing-silent/3 — клиент без liza_clear_v (старая сборка,
        старый бандл) → 0 отправок, как раньше (RL-apns-alert-priority AC-6).
        send_badge_counts:false — как в боевом sygnal.yaml."""
        self.get_test_pushkin(PUSHKIN_ID).cfg["send_badge_counts"] = False
        method = self._dispatch_clearing(DEVICE_EXAMPLE_WITH_SOUND_DEFAULT_PAYLOAD)
        self.assertEqual(0, method.call_count)

    def test_clearing_push_kill_switch(self) -> None:
        """AC:RL-push-clearing-silent/3 — аварийный выключатель clearing_push:false
        → 0 отправок даже при liza_clear_v."""
        pushkin = self.get_test_pushkin(PUSHKIN_ID)
        pushkin.cfg["clearing_push"] = False
        pushkin.cfg["send_badge_counts"] = False
        method = self._dispatch_clearing(self._clearing_device())
        self.assertEqual(0, method.call_count)

    def test_event_push_unchanged_for_clearing_capable_device(self) -> None:
        """AC:RL-push-clearing-silent/4 — пуш С событием клиенту с liza_clear_v
        остаётся видимым: push_type pushkin'а, priority 10, aps.sound на месте."""
        for push_type_pushkin in (False, True):
            self.apns_pushkin_snotif.reset_mock()
            device = self._clearing_device()
            if push_type_pushkin:
                device["app_id"] = PUSHKIN_ID_WITH_PUSH_TYPE
            notif = self._make_dummy_notification_event_id_only([device])
            notif["notification"]["prio"] = "low"
            self.assertEqual(10, self._priority_of(notif))
            ((req,), _kwargs) = self.apns_pushkin_snotif.call_args
            self.assertEqual(
                PushType.ALERT if push_type_pushkin else None, req.push_type
            )
            self.assertEqual("liza_ding.aiff", req.message["aps"]["sound"])
            self.assertNotIn("liza_clear", req.message)

    # ------------------------------------------------------------------
    # RL-macos-push-no-nse-wakeup — macOS-pusher'у APNs уходит без
    # aps.mutable-content: расширение уведомлений Лизы на Маке не стартует,
    # usernoted убивает его за «sluggish startup» и через 120 с ПОВТОРНО
    # показывает баннер (жалоба Саши 19.10, howItWoks/pushes/pushes.md §24).
    # iOS (там NSE рабочий) и неопознанные Apple-устройства не трогаем.
    # ------------------------------------------------------------------

    def _apple_device(self, **default_payload: Any) -> Dict[str, Any]:
        payload: Dict[str, Any] = {
            "aps": {"mutable-content": 1, "sound": "liza_ding.aiff"},
        }
        payload.update(default_payload)
        return {
            "app_id": "com.example.apns",
            "pushkey": "spqr",
            "pushkey_ts": 42,
            "data": {"data_message": "ios", "default_payload": payload},
        }

    def _sent_request(self, notification: Dict[str, Any]) -> Any:
        method = self.apns_pushkin_snotif
        method.reset_mock()
        method.side_effect = testutils.make_async_magic_mock(
            NotificationResult("notID", "200")
        )
        self._request(notification)
        self.assertEqual(1, method.call_count)
        ((req,), _kwargs) = method.call_args
        return req

    def _all_payload_shapes(self, device: Dict[str, Any]) -> Dict[str, Any]:
        story = self._make_dummy_notification([device])
        story["notification"]["room_name"] = "Stories - ivan"
        story["notification"]["content"] = {"com.liza.story": {"expires_ts": 1}}
        return {
            "full": self._make_dummy_notification([device]),
            "event_id_only": self._make_dummy_notification_event_id_only([device]),
            "story": story,
            "too_large_fallback": self._make_dummy_notification_large_fields([device]),
        }

    def test_macos_push_has_no_mutable_content_in_any_payload_shape(self) -> None:
        """ledger:RL-macos-push-no-nse-wakeup
        AC:RL-macos-push-no-nse-wakeup/1 — platform=macos: во всех формах payload
        (full, event_id_only, story, фолбэк слишком длинного) нет
        aps.mutable-content, звук остаётся.
        AC:RL-macos-push-no-nse-wakeup/3 — приоритет таких пушей 10."""
        device = self._apple_device(platform="macos", client_name="Liza macos")
        for shape, notif in self._all_payload_shapes(device).items():
            notif["notification"]["prio"] = "low"
            req = self._sent_request(notif)
            self.assertNotIn("mutable-content", req.message["aps"], shape)
            self.assertEqual("liza_ding.aiff", req.message["aps"]["sound"], shape)
            self.assertEqual(10, req.priority, shape)
        full = self._sent_request(self._make_dummy_notification([device]))
        self.assertIn("alert", full.message["aps"])
        # default_payload pusher'а не мутирован — следующий пуш строится заново.
        self.assertEqual(1, device["data"]["default_payload"]["aps"]["mutable-content"])

    def test_macos_by_client_name_without_platform_field(self) -> None:
        """AC:RL-macos-push-no-nse-wakeup/1 — Мак без поля platform, но с
        client_name «Liza macos» — тоже без mutable-content."""
        device = self._apple_device(client_name="Liza macos")
        req = self._sent_request(self._make_dummy_notification([device]))
        self.assertNotIn("mutable-content", req.message["aps"])

    def test_ios_and_unknown_apple_keep_mutable_content(self) -> None:
        """AC:RL-macos-push-no-nse-wakeup/2 — iOS (явный platform и по
        client_name) и неопознанное Apple-устройство сохраняют mutable-content=1
        во всех формах payload: на iOS NSE рисует аватар и считает бейдж."""
        for device in (
            self._apple_device(platform="ios", client_name="Liza ios"),
            self._apple_device(client_name="Liza ios"),
            self._apple_device(client_name="Liza-1729000000000"),
        ):
            for shape, notif in self._all_payload_shapes(device).items():
                req = self._sent_request(notif)
                self.assertEqual(1, req.message["aps"]["mutable-content"], shape)

    # ------------------------------------------------------------------
    # ledger:RL-apns-stable-identity — Р2/Р5 спеки 2026-11-12: один apns-id на все
    # повторы одного события, collapse-id по событию, память об отправленном.
    # ------------------------------------------------------------------

    def _identity_device(
        self, client_name: str = "acc1", pushkey: str = "spqr", **extra: Any
    ) -> Dict[str, Any]:
        payload: Dict[str, Any] = {
            "client_name": client_name,
            "platform": "ios",
            "aps": {"mutable-content": 1, "sound": "liza_ding.aiff"},
        }
        payload.update(extra)
        return {
            "app_id": PUSHKIN_ID_IDENTITY,
            "pushkey": pushkey,
            "pushkey_ts": 42,
            "data": {"default_payload": payload},
        }

    def _sent_requests(self, *notifications: Dict[str, Any], status: str = "200") -> List[Any]:
        method = self.apns_pushkin_snotif
        method.reset_mock()
        method.side_effect = testutils.make_async_magic_mock(
            NotificationResult("notID", status)
        )
        for notification in notifications:
            self._request(notification)
        return [call.args[0] for call in method.call_args_list]

    def test_retries_of_one_event_share_apns_id(self) -> None:
        """AC:RL-apns-stable-identity/1 — все попытки одного события на одном
        устройстве и аккаунте несут один apns-id."""
        requests = self._sent_requests(
            self._make_dummy_notification([self._identity_device()]), status="503"
        )
        self.assertEqual(2, len(requests))
        self.assertEqual(requests[0].notification_id, requests[1].notification_id)
        expected = str(
            uuid5(STABLE_APNS_NAMESPACE, "spqr|acc1|$qTOWWTEL48yPm3uT-gdNhFcoHxfKbZuqRVnnWWSkGBs")
        )
        self.assertEqual(expected, requests[0].notification_id)

    def test_two_accounts_on_one_token_get_different_ids(self) -> None:
        """AC:RL-apns-stable-identity/2 — один токен, два аккаунта: разные
        apns-id и collapse-id, оба пуша уходят."""
        requests = self._sent_requests(
            self._make_dummy_notification([self._identity_device("acc1")]),
            self._make_dummy_notification([self._identity_device("acc2")]),
        )
        self.assertEqual(2, len(requests))
        self.assertNotEqual(requests[0].notification_id, requests[1].notification_id)
        self.assertNotEqual(requests[0].collapse_key, requests[1].collapse_key)

    def test_two_pushkeys_get_two_requests(self) -> None:
        """AC:RL-apns-stable-identity/3 — два устройства аккаунта: две отправки."""
        requests = self._sent_requests(
            self._make_dummy_notification(
                [self._identity_device(pushkey="spqr"), self._identity_device(pushkey="c3BxcnNwcXI=")]
            )
        )
        self.assertEqual(2, len(requests))
        self.assertNotEqual(requests[0].notification_id, requests[1].notification_id)

    def test_collapse_id_is_hash_of_account_and_event(self) -> None:
        """AC:RL-apns-stable-identity/4 — collapse-id = base64url(sha256(
        client_name|event_id)) без '=' (≤ 64 байт); клиент macOS считает так же."""
        (req,) = self._sent_requests(
            self._make_dummy_notification([self._identity_device()])
        )
        digest = hashlib.sha256(
            b"acc1|$qTOWWTEL48yPm3uT-gdNhFcoHxfKbZuqRVnnWWSkGBs"
        ).digest()
        expected = base64.urlsafe_b64encode(digest).decode().rstrip("=")
        self.assertEqual(expected, req.collapse_key)
        self.assertLessEqual(len(req.collapse_key.encode()), 64)

    def test_collapse_id_matches_client_vector(self) -> None:
        """AC:RL-apns-stable-identity/4 — тот же вектор закреплён в
        clients/flutter/test/utils/push_banner_id_test.dart (pushBannerId):
        поменял формулу с одной стороны — красный тест с другой."""
        self.assertEqual(
            "oMxqDcgZXOmFx8QMvUrQcMLQcSVSyb_uwEHFR7y3Hqs",
            collapse_id_for_event("Liza-1", "$abc:liza.ru"),
        )

    def test_counts_and_clearing_have_no_identity_and_no_dedup(self) -> None:
        """AC:RL-apns-stable-identity/5 — счётчики и снятие: без collapse-id и
        без памяти, каждый повтор уходит."""
        device = self._identity_device(liza_clear_v=1)
        notif = self._make_dummy_notification_badge_only([device])
        requests = self._sent_requests(notif, notif)
        self.assertEqual(2, len(requests))
        for req in requests:
            self.assertIsNone(req.collapse_key)

    def test_repeat_of_accepted_event_is_not_sent_again(self) -> None:
        """AC:RL-apns-stable-identity/6 AC:RL-push-sent-dedupe/1 — повтор
        Synapse того же события в течение 10 минут после принятия APNs не
        даёт второго звука."""
        notif = self._make_dummy_notification([self._identity_device()])
        requests = self._sent_requests(notif, notif)
        self.assertEqual(1, len(requests))

    def test_rejected_event_is_not_remembered(self) -> None:
        """AC:RL-push-sent-dedupe/6 — неудачная отправка не запоминается,
        повтор Synapse уходит."""
        notif = self._make_dummy_notification([self._identity_device()])
        requests = self._sent_requests(notif, notif, status="503")
        self.assertEqual(4, len(requests))

    def test_flags_off_keep_previous_request(self) -> None:
        """AC:RL-apns-stable-identity/7 — флаги выключены: случайный apns-id на
        каждую попытку, без collapse-id (как в 3acae450)."""
        device = self._identity_device()
        device["app_id"] = PUSHKIN_ID
        requests = self._sent_requests(
            self._make_dummy_notification([device]), status="503"
        )
        self.assertEqual(2, len(requests))
        self.assertNotEqual(requests[0].notification_id, requests[1].notification_id)
        for req in requests:
            self.assertIsNone(req.collapse_key)

    def test_apns_id_line_has_unique_id_and_no_private_data(self) -> None:
        """AC:RL-apns-stable-identity/8 — строка PUSH_APNS_ID несёт apns-id,
        apns-unique-id и хэши, но не токен и не event_id."""
        pushkin = self.get_test_pushkin(PUSHKIN_ID_IDENTITY)
        device = self._identity_device()
        stable = str(
            uuid5(STABLE_APNS_NAMESPACE, "spqr|acc1|$qTOWWTEL48yPm3uT-gdNhFcoHxfKbZuqRVnnWWSkGBs")
        )
        pushkin._remember_unique_id(stable, "a8f2a2f6-4d27-41e0-8ba0-6d7e2a9b1c11")
        with self.assertLogs("sygnal.apnspushkin", level="INFO") as captured:
            self._sent_requests(self._make_dummy_notification([device]))
        lines = [r.getMessage() for r in captured.records if "PUSH_APNS_ID " in r.getMessage()]
        self.assertEqual(1, len(lines))
        record = json.loads(lines[0].split("PUSH_APNS_ID ", 1)[1])
        self.assertEqual(stable, record["apns_id"])
        self.assertEqual("a8f2a2f6-4d27-41e0-8ba0-6d7e2a9b1c11", record["apns_unique_id"])
        self.assertTrue(record["stable"])
        self.assertNotIn("spqr", lines[0])
        self.assertNotIn("$qTOWWTEL48yPm3uT", lines[0])

    # ------------------------------------------------------------------
    # ledger:RL-push-clearing-alert-v2 — Р3 спеки: видимое снятие только по
    # liza_clear_v=2 и флагу alert_clearing, только iOS.
    # ------------------------------------------------------------------

    # ledger:RL-push-test-sender-and-acks — M6: момент отправки в payload.
    def test_sent_timestamp_in_event_push_under_flag(self) -> None:
        """AC:RL-push-test-sender-and-acks/8 — флаг sent_timestamp: у пуша с
        событием liza_sent_ms = время отправки (мс); у снятия — нет; без флага —
        нет."""
        self.reactor.advance(1_700_000_000)
        (req,) = self._sent_requests(self._make_dummy_notification([self._identity_device()]))
        self.assertEqual(int(self.reactor.seconds() * 1000), req.message["liza_sent_ms"])
        clearing = self._make_dummy_notification_badge_only([self._identity_device(liza_clear_v=1)])
        (clear_req,) = self._sent_requests(clearing)
        self.assertNotIn("liza_sent_ms", clear_req.message)
        plain = self._identity_device()
        plain["app_id"] = PUSHKIN_ID
        (off,) = self._sent_requests(self._make_dummy_notification([plain]))
        self.assertNotIn("liza_sent_ms", off.message)

    def test_alert_clearing_for_v2_ios(self) -> None:
        """AC:RL-push-clearing-alert-v2/1 — v2 + флаг: alert с запасным текстом,
        mutable-content, бейдж, push_type alert, prio 10."""
        device = self._identity_device(liza_clear_v=2)
        notif = self._make_dummy_notification_badge_only([device])
        notif["notification"]["counts"] = {"unread": 4}
        (req,) = self._sent_requests(notif)
        self.assertEqual(PushType.ALERT, req.push_type)
        self.assertEqual(10, req.priority)
        # LABA-3009: без send_badge_counts серверное число на иконку не идёт.
        self.assertEqual(
            {"alert": {"body": "Новые сообщения прочитаны"}, "mutable-content": 1},
            req.message["aps"],
        )
        self.assertEqual(2, req.message["liza_clear"])
        self.assertEqual({"unread": 4}, req.message["counts"])

    # ------------------------------------------------------------------
    # ledger:RL-sygnal-badge-client-owned — LABA-3009: числом на иконке владеет
    # клиент. Серверный counts.unread (скрытые, компании, каналы чужой роли) в
    # aps.badge не попадает ни из одной ветки payload без явного флага, а на
    # macOS — никогда.
    # ------------------------------------------------------------------

    def _all_kinds(self, device: Dict[str, Any]) -> List[Dict[str, Any]]:
        full = self._make_dummy_notification([device])
        event_only = self._make_dummy_notification_event_id_only([device])
        clear_v1 = self._make_dummy_notification_badge_only(
            [{**device, "data": {"default_payload": {
                **device["data"]["default_payload"], "liza_clear_v": 1}}}]
        )
        clear_v2 = self._make_dummy_notification_badge_only(
            [{**device, "data": {"default_payload": {
                **device["data"]["default_payload"], "liza_clear_v": 2}}}]
        )
        huge = self._make_dummy_notification([device])
        huge["notification"]["content"]["body"] = "x" * 10_000
        huge["notification"]["room_name"] = "r" * 5_000
        out = [full, event_only, clear_v1, clear_v2, huge]
        tag = device["pushkey"] + str(device["data"]["default_payload"].get("platform"))
        for i, n in enumerate(out):
            n["notification"]["counts"] = {"unread": 7}
            if n["notification"].get("event_id"):
                n["notification"]["event_id"] = f"$badge{i}{tag}"
        return out

    def test_badge_never_sent_without_flag(self) -> None:
        """AC:RL-sygnal-badge-client-owned/1 — дефолт (ключа send_badge_counts в
        конфиге нет): ни в одной ветке (полный, event_id-only, снятие v1/v2,
        фолбэк после truncate) aps.badge нет; counts для клиента остаётся."""
        sent = 0
        for notif in self._all_kinds(self._identity_device()):
            for req in self._sent_requests(notif):
                sent += 1
                self.assertNotIn("badge", req.message.get("aps", {}))
                if "counts" in req.message:
                    self.assertIn("7", str(req.message["counts"]))
        self.assertGreaterEqual(sent, 4)

    def test_badge_never_sent_to_macos_even_with_flag(self) -> None:
        """AC:RL-sygnal-badge-client-owned/2 — send_badge_counts:true: iOS получает
        число, macOS — нет ни в одной ветке (на Маке нет NSE, Dock держал бы
        сырое серверное число до запуска Лизы)."""
        pushkin = self.get_test_pushkin(PUSHKIN_ID_IDENTITY)
        pushkin.cfg["send_badge_counts"] = True
        try:
            (ios,) = self._sent_requests(self._all_kinds(self._identity_device())[0])
            self.assertEqual(7, ios.message["aps"]["badge"])
            mac = self._identity_device(pushkey="bWFj", platform="macos")
            sent = 0
            for notif in self._all_kinds(mac):
                for req in self._sent_requests(notif):
                    sent += 1
                    self.assertNotIn("badge", req.message.get("aps", {}))
            self.assertGreaterEqual(sent, 3)
        finally:
            pushkin.cfg.pop("send_badge_counts", None)

    def test_badge_strip_does_not_mutate_pusher_default_payload(self) -> None:
        """AC:RL-sygnal-badge-client-owned/3 — снятие числа не трогает
        default_payload pusher'а (он общий для всех пушей устройства)."""
        device = self._identity_device(aps={"mutable-content": 1, "badge": 3})
        self._sent_requests(self._make_dummy_notification([device]))
        self.assertEqual(3, device["data"]["default_payload"]["aps"]["badge"])

    def test_alert_clearing_falls_back_to_background(self) -> None:
        """AC:RL-push-clearing-alert-v2/2 — флаг выключен, macOS или v1 →
        прежний тихий background-пуш."""
        off = self._identity_device(liza_clear_v=2)
        off["app_id"] = PUSHKIN_ID
        mac = self._identity_device(liza_clear_v=2, platform="macos")
        v1 = self._identity_device(liza_clear_v=1)
        for device in (off, mac, v1):
            notif = self._make_dummy_notification_badge_only([device])
            (req,) = self._sent_requests(notif)
            self.assertEqual(PushType.BACKGROUND, req.push_type)
            self.assertEqual({"content-available": 1}, req.message["aps"])
            self.assertEqual(1, req.message["liza_clear"])

