"""SingleOwnerGuardModule: в комнате один владелец (без реального Synapse).

ledger:RL-single-room-owner
Модуль собирается через __new__ (минуя регистрацию колбэков), state_events —
dict (type, state_key) -> _Ev, как в block_guard/tests.
"""

import asyncio
import unittest
from types import MappingProxyType

from synapse_modules.single_owner_guard import SingleOwnerGuardModule
from synapse_modules.single_owner_guard._logic import (
    SINGLE_OWNER_ERRCODE,
    adds_owner,
)

A = "@alice:local.test"
B = "@bob:local.test"
C = "@carol:local.test"
REMOTE = "@dave:remote.test"
LIZA = "@liza:local.test"
BOT = "@agent_x:bots.liza.ru"
ADMIN = "@admin:local.test"
ROOM = "!group:local.test"
PL = "m.room.power_levels"


class _Ev:
    def __init__(self, content, sender=A, type_=PL, state_key=""):
        self.type = type_
        self.state_key = state_key
        self.content = content
        self.sender = sender
        self.room_id = ROOM


class _Api:
    @staticmethod
    def is_mine(user_id):
        return user_id.endswith(":local.test")


def _module(enabled=True):
    module = SingleOwnerGuardModule.__new__(SingleOwnerGuardModule)
    module._api = _Api()
    module._enabled = enabled
    module._service_localparts = ("liza", "support", "admin")
    module._service_domains = ("bots.liza.ru",)
    return module


def _levels(users, **thresholds):
    return {"users": users, "users_default": 0, **thresholds}


def _check(previous_users, new_users, sender=A, module=None, **kw):
    module = module or _module()
    state = {} if previous_users is None else {(PL, ""): _Ev(_levels(previous_users))}
    event = _Ev(_levels(new_users), sender=sender, **kw)
    return asyncio.run(module._check_event_allowed(event, state))




class SingleOwnerGuardTest(unittest.TestCase):
    def assertRejected(self, *args, **kwargs):
        try:
            _check(*args, **kwargs)
        except Exception as err:  # SynapseError из контейнера или ImportError локально
            if type(err).__name__ == "SynapseError":
                self.assertEqual(err.errcode, SINGLE_OWNER_ERRCODE)
            else:
                self.assertIsInstance(err, ModuleNotFoundError)
            return
        self.fail("событие должно быть отклонено")

    def assertAllowed(self, *args, **kwargs):
        self.assertEqual(_check(*args, **kwargs), (True, None))

    # AC:RL-single-room-owner/1
    def test_old_build_make_admin_100_rejected(self):
        self.assertRejected({A: 100}, {A: 100, B: 100})

    def test_second_owner_in_room_with_bot_rejected(self):
        self.assertRejected({BOT: 100, A: 100}, {BOT: 100, A: 100, B: 100})

    # AC:RL-single-room-owner/2
    def test_transfer_ownership_allowed(self):
        self.assertAllowed({A: 100, B: 50}, {A: 99, B: 100})

    # AC:RL-single-room-owner/3
    def test_owner_leave_with_successor_allowed(self):
        self.assertAllowed({A: 100, B: 99}, {B: 100})

    # AC:RL-single-room-owner/4
    def test_make_admin_99_allowed(self):
        self.assertAllowed({A: 100}, {A: 100, B: 99})

    # AC:RL-single-room-owner/5
    def test_self_demote_of_co_owner_allowed(self):
        self.assertAllowed({A: 100, B: 100}, {A: 100, B: 99}, sender=B)

    def test_transfer_in_legacy_co_owned_room_allowed(self):
        self.assertAllowed({A: 100, B: 100, C: 0}, {A: 99, B: 100, C: 100})

    def test_unrelated_edit_in_legacy_room_allowed(self):
        self.assertAllowed({A: 100, B: 100}, {A: 100, B: 100, C: 50})

    def test_extra_owner_in_legacy_room_rejected(self):
        self.assertRejected({A: 100, B: 100}, {A: 100, B: 100, C: 100})

    # AC:RL-single-room-owner/6
    def test_room_creation_allowed(self):
        self.assertAllowed(None, {A: 100, B: 100})

    def test_agent_provision_bot_demote_allowed(self):
        self.assertAllowed({BOT: 100, A: 100}, {BOT: 50, A: 100}, sender=BOT)

    def test_bot_room_gives_first_human_owner_allowed(self):
        self.assertAllowed({BOT: 100}, {BOT: 100, A: 100}, sender=BOT)

    # AC:RL-single-room-owner/7
    def test_federated_sender_allowed(self):
        self.assertAllowed({REMOTE: 100}, {REMOTE: 100, B: 100}, sender=REMOTE)

    # AC:RL-single-room-owner/8
    def test_service_accounts_not_counted(self):
        self.assertAllowed({A: 100}, {A: 100, LIZA: 100, ADMIN: 100, BOT: 100})

    # AC:RL-single-room-owner/9
    def test_non_int_levels_not_counted(self):
        self.assertFalse(adds_owner({"users": {A: 100}}, {"users": {A: 100, B: True}}, (), ()))

    def test_frozen_content_counted(self):
        frozen = MappingProxyType({"users": MappingProxyType({A: 100, B: 100})})
        self.assertTrue(adds_owner({"users": {A: 100}}, frozen, (), ()))

    # AC:RL-single-room-owner/10
    def test_unparsable_content_fails_open(self):
        module = _module()
        state = {(PL, ""): _Ev(_levels({A: 100}))}

        class _Boom(dict):
            def get(self, *a, **k):
                raise RuntimeError("boom")

        event = _Ev(_Boom())
        self.assertEqual(asyncio.run(module._check_event_allowed(event, state)), (True, None))

    def test_disabled_allows(self):
        self.assertAllowed({A: 100}, {A: 100, B: 100}, module=_module(enabled=False))

    def test_other_event_types_ignored(self):
        self.assertAllowed({A: 100}, {A: 100, B: 100}, type_="m.room.name")


if __name__ == "__main__":
    unittest.main()
