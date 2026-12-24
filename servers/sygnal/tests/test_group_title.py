"""Уведомление из группы, которое рисует сама система: первая строка — чат.

ledger:RL-push-group-chat-title
"""

import json
import unittest
from unittest.mock import Mock

from sygnal import apnstruncate
from sygnal.apnspushkin import ApnsPushkin
from sygnal.gcmpushkin import GcmPushkin
from sygnal.notifications import Device, Notification

TEXT = {"msgtype": "m.text", "body": "привет"}


def notification(content=None, **fields):
    return Notification(
        {
            "devices": [],
            "type": "m.room.message",
            "sender": "@nadya:test",
            "sender_display_name": "Надя",
            "room_id": "!room:test",
            "event_id": "$event:test",
            "room_name": "Команда",
            "content": content,
            **fields,
        }
    )


def apns(n):
    device = Device({"app_id": "ru.prodamus.liza", "pushkey": "test-only"})
    pushkin = object.__new__(ApnsPushkin)
    return pushkin._get_payload_full(n, device, Mock(), True)


def alert(n):
    return apns(n)["aps"]["alert"]


def android(n):
    built = GcmPushkin._build_android_notification(n)
    return built["title"], built["body"]


class GroupTitleTest(unittest.TestCase):
    # AC:RL-push-group-chat-title/6
    def test_apns_group_title_is_room_and_text_has_no_room(self):
        cases = {
            "MSG_FROM_USER_WITH_CONTENT": TEXT,
            "IMAGE_FROM_USER": {"msgtype": "m.image", "body": "photo.jpg"},
            "ACTION_FROM_USER": {"msgtype": "m.emote", "body": "машет"},
            "MSG_FROM_USER": {
                "msgtype": "m.audio",
                "body": "a.ogg",
                "filename": "a.ogg",
            },
        }
        for key, content in cases.items():
            with self.subTest(key=key):
                result = alert(notification(content))
                self.assertEqual(result["title"], "Команда")
                self.assertEqual(result["loc-key"], key)
                self.assertEqual(result["loc-args"][0], "Надя")
                self.assertNotIn("Команда", result["loc-args"])
        encrypted = alert(notification(type="m.room.encrypted"))
        self.assertEqual(
            encrypted,
            {"title": "Команда", "loc-key": "MSG_FROM_USER", "loc-args": ["Надя"]},
        )

    # AC:RL-push-group-chat-title/6 — свои типы событий, не m.room.message
    def test_sticker_and_poll_in_group(self):
        for event_type in ("m.sticker", "org.matrix.msc3381.poll.start"):
            with self.subTest(event_type):
                n = notification({"body": "котик"}, type=event_type)
                self.assertEqual(alert(n)["title"], "Команда")
                self.assertEqual(alert(n)["loc-args"], ["Надя"])
                self.assertEqual(android(n), ("Команда", "Надя: котик"))

    # AC:RL-push-group-chat-title/7
    def test_apns_other_pushes_have_no_title(self):
        invite = {
            "type": "m.room.member",
            "membership": "invite",
            "user_is_target": True,
        }
        for name, n in {
            "личный": notification(TEXT, room_name=None),
            "чат назван именем автора": notification(TEXT, room_name="Надя"),
            "приглашение": notification(**invite),
            "звонок": notification(type="m.call.invite"),
        }.items():
            with self.subTest(name):
                self.assertNotIn("title", alert(n))
        self.assertEqual(
            alert(notification(**invite))["loc-key"], "USER_INVITE_TO_NAMED_ROOM"
        )

    # AC:RL-push-group-chat-title/8
    def test_apns_long_room_name_keeps_the_push(self):
        n = notification({"msgtype": "m.text", "body": "я" * 1000}, room_name="Ч" * 200)
        payload = apnstruncate.truncate(apns(n), max_length=4096)
        self.assertEqual(payload["aps"]["alert"]["title"], "Ч" * 128)
        self.assertLessEqual(
            len(json.dumps(payload, ensure_ascii=False).encode()), 4096
        )

    # AC:RL-push-group-chat-title/9
    def test_android_group_names_the_author_once(self):
        self.assertEqual(android(notification(TEXT)), ("Команда", "Надя: привет"))
        self.assertEqual(
            android(notification({"msgtype": "m.image", "body": "a", "filename": "a"})),
            ("Команда", "Надя: 🖼 Фото"),
        )
        self.assertEqual(
            android(notification(type="m.room.encrypted")),
            ("Команда", "Надя: Новое сообщение"),
        )
        self.assertEqual(
            android(notification(TEXT, room_name=None)), ("Надя", "привет")
        )
        self.assertEqual(
            android(notification(TEXT, room_name="Надя")), ("Надя", "привет")
        )
        self.assertEqual(
            android(notification(TEXT, sender_display_name=None)),
            ("Команда", "привет"),
        )
        story = {"msgtype": "m.image", "body": "a.jpg", "com.liza.story": {}}
        self.assertEqual(android(notification(story)), ("Надя", "опубликовал историю"))
