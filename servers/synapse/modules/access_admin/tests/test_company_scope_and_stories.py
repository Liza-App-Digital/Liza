"""Тесты изоляции досье по поддереву компании (space_id) и фильтрации сторисов."""

import asyncio
import json
import unittest

from synapse_modules.access_admin._api import AccessAdminHandler
from synapse_modules.access_admin._dossier import build_dossier_groups
from synapse_modules.access_admin._logic import classify_room

SERVER = "nadezhda.liza.ru"
TARGET = "@daniel.furman:synapse.liza.laba.prodamus.tech"


def _run(coro):
    return asyncio.run(coro)


def _power_json(users: dict, default: int = 0) -> str:
    return json.dumps({"content": {"users": users, "users_default": default}})


def _create_json(content: dict | None = None) -> str:
    return json.dumps({"content": content or {}})


def _row(
    room_id,
    name,
    room_type=None,
    *,
    power_json=None,
    create_content=None,
    topology_json=None,
    tombstone=None,
):
    return (
        room_id,
        name,
        None,
        room_type,
        power_json if power_json is not None else _power_json({}),
        _create_json(create_content),
        topology_json,
        tombstone,
    )


class CompanyScopeIsolationTestCase(unittest.TestCase):
    def test_allowed_room_ids_excludes_liza_news_and_foreign_company(self):
        rows = [
            _row("!company:nadezhda.liza.ru", "Компания Розенталь", "m.space",
                 power_json=_power_json({TARGET: 50})),
            _row("!chat1:nadezhda.liza.ru", "Групповой чат", None,
                 power_json=_power_json({TARGET: 99})),
            _row("!news:synapse.liza.laba.prodamus.tech", "Liza News", "com.liza.channel",
                 power_json=_power_json({TARGET: 0})),
            _row("!other:other.liza.ru", "Чужая компания", "m.space",
                 power_json=_power_json({TARGET: 100})),
            _row("!dm:nadezhda.liza.ru", "Даниэль Фурман", None,
                 power_json=_power_json({TARGET: 100})),
        ]
        allowed = {"!company:nadezhda.liza.ru", "!chat1:nadezhda.liza.ru"}

        result = build_dossier_groups(
            rows,
            target_id=TARGET,
            server_name=SERVER,
            dm_room_ids=frozenset(),
            bot_dm_room_ids=frozenset(),
            allowed_room_ids=allowed,
        )

        self.assertEqual([e["room_id"] for e in result["spaces"]], ["!company:nadezhda.liza.ru"])
        self.assertEqual(result["spaces"][0]["power_level"], 50)
        self.assertEqual([e["room_id"] for e in result["chats"]], ["!chat1:nadezhda.liza.ru"])
        self.assertEqual(result["chats"][0]["power_level"], 99)
        self.assertEqual(result["channels"], [])
        self.assertEqual(result["bots"], [])

    def test_stories_rooms_filtered_by_channel_stories_and_name_even_if_bot_dm(self):
        rows = [
            _row("!st1:nadezhda.liza.ru", None, None,
                 create_content={"com.liza.channel.stories_of": {"channel_id": "!ch:srv"}}),
            _row("!st2:nadezhda.liza.ru", "Stories - daniel", None),
            _row("!st3:nadezhda.liza.ru", "Stories", None),
            _row("!real:nadezhda.liza.ru", "Рабочий чат", None),
        ]

        result = build_dossier_groups(
            rows,
            target_id=TARGET,
            server_name=SERVER,
            dm_room_ids=frozenset(),
            bot_dm_room_ids={"!st1:nadezhda.liza.ru", "!st2:nadezhda.liza.ru"},
        )

        self.assertEqual([e["room_id"] for e in result["chats"]], ["!real:nadezhda.liza.ru"])
        self.assertEqual(result["bots"], [])

    def test_classify_room_rejects_channel_stories_and_stories_names(self):
        self.assertIsNone(
            classify_room(None, None, channel_stories_of={"channel_id": "!c:srv"})
        )
        self.assertIsNone(classify_room(None, None, room_name="Stories"))
        self.assertIsNone(classify_room(None, None, room_name="Stories - ivan"))
        self.assertEqual(classify_room("m.space", None, room_name="Stories"), "space")


class _StubPermissions:
    def __init__(self, *, may_view=True, may_view_space=True):
        self._may_view = may_view
        self._may_view_space = may_view_space
        self.space_calls = []

    async def may_view(self, caller_id, target_id):
        return self._may_view

    async def may_view_space(self, caller_id, space_id):
        self.space_calls.append((caller_id, space_id))
        return self._may_view_space


class _StubSpaceMembers:
    def __init__(self, room_ids):
        self._room_ids = room_ids
        self.calls = []

    async def collect_room_ids(self, root_id):
        self.calls.append(root_id)
        return list(self._room_ids)


class _StubDossier:
    def __init__(self):
        self.calls = []

    async def collect(self, target_id, *, allowed_room_ids=None):
        self.calls.append((target_id, allowed_room_ids))
        return {"spaces": [], "channels": [], "chats": [], "bots": []}


class _StubAccountData:
    async def get_global(self, user_id, data_type):
        return None


class _StubModuleApi:
    def __init__(self):
        self.account_data_manager = _StubAccountData()

    async def get_userinfo_by_id(self, user_id):
        return None


class _StubStore:
    async def get_profileinfo(self, user_id):
        return None


class DossierSpaceIdHandlerTestCase(unittest.TestCase):
    def test_space_id_checks_space_permission_and_passes_subtree(self):
        perms = _StubPermissions(may_view=False, may_view_space=True)
        sm = _StubSpaceMembers(["!sp:nadezhda.liza.ru", "!c1:nadezhda.liza.ru"])
        dossier = _StubDossier()
        handler = AccessAdminHandler(
            permissions=perms,
            dossier=dossier,
            accounts=None,
            module_api=_StubModuleApi(),
            server_name=SERVER,
            store=_StubStore(),
            space_members=sm,
        )

        status, _ = _run(
            handler.dossier(
                "@owner:nadezhda.liza.ru",
                TARGET,
                space_id="!sp:nadezhda.liza.ru",
            )
        )

        self.assertEqual(status, 200)
        self.assertEqual(perms.space_calls, [("@owner:nadezhda.liza.ru", "!sp:nadezhda.liza.ru")])
        self.assertEqual(sm.calls, ["!sp:nadezhda.liza.ru"])
        self.assertEqual(
            dossier.calls,
            [(TARGET, {"!sp:nadezhda.liza.ru", "!c1:nadezhda.liza.ru"})],
        )

    def test_space_id_forbidden_short_circuits(self):
        perms = _StubPermissions(may_view=True, may_view_space=False)
        sm = _StubSpaceMembers(["!sp:nadezhda.liza.ru"])
        dossier = _StubDossier()
        handler = AccessAdminHandler(
            permissions=perms,
            dossier=dossier,
            accounts=None,
            module_api=_StubModuleApi(),
            server_name=SERVER,
            store=_StubStore(),
            space_members=sm,
        )

        status, payload = _run(
            handler.dossier(
                "@stranger:nadezhda.liza.ru",
                TARGET,
                space_id="!sp:nadezhda.liza.ru",
            )
        )

        self.assertEqual(status, 403)
        self.assertEqual(payload["error"], "forbidden")
        self.assertEqual(sm.calls, [])
        self.assertEqual(dossier.calls, [])
