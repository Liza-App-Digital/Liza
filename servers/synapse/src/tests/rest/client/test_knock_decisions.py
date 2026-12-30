"""Проверки отзыва и одобрения локальных и межсерверных заявок."""
import asyncio
from contextlib import nullcontext
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock, patch

import pytest
from synapse.api.constants import EventContentFields as F
from synapse.api.errors import SynapseError
from synapse.rest.client.knock import KnockDecisionServlet, KnockRoomAliasServlet
from synapse.federation.federation_server import FederationServer
from synapse.handlers.federation import FederationHandler
from synapse.handlers.room_member import RoomMemberMasterHandler
from synapse.types import UserID

ROOM = "!project:org.example"
ACTOR = "@maxim:other.example"
KNOCK = "$original"
REQUESTER = SimpleNamespace(user=UserID.from_string(ACTOR))


@pytest.mark.parametrize("action", ["withdraw", "approve"])
def test_decision_cannot_create_another_knock_even_on_legacy_servers(action):
    url = f"/_matrix/client/v3/join_requests/{ROOM}/{action}"
    assert not any(pattern.match(url) for pattern in KnockRoomAliasServlet.PATTERNS)
    assert any(pattern.match(url) for pattern in KnockDecisionServlet.PATTERNS)
    assert not any(pattern.match(url + "/extra") for pattern in KnockDecisionServlet.PATTERNS)


def decision(membership, action="withdraw", **fields):
    s = Mock()
    s.auth.get_user_by_req = AsyncMock(return_value=REQUESTER)
    s.store.get_local_current_membership_for_user_in_room = AsyncMock(return_value=(membership, KNOCK))
    s.store.get_event = AsyncMock(return_value=SimpleNamespace(sender=ACTOR, content={F.WITHDRAW_KNOCK: KNOCK}))
    s.locks.acquire_lock.return_value = nullcontext()
    s.members.update_membership = AsyncMock()
    body = {"account": ACTOR, **fields}
    with patch("synapse.rest.client.knock.parse_json_object_from_request", return_value=body):
        result = asyncio.run(KnockDecisionServlet.on_POST(s, Mock(), ROOM, action))
    return s.members.update_membership, result


@pytest.mark.parametrize("membership", ["join", "invite", "ban", None])
def test_withdrawal_requires_pending_knock(membership):
    with pytest.raises(SynapseError) as err:
        decision(membership)
    assert err.value.code == 409


def test_own_knock_and_repeated_withdrawal():
    write, result = decision("knock")
    assert result == (200, {"room_id": ROOM, "status": "withdrawn"})
    assert write.await_args.kwargs["target"] == REQUESTER.user
    assert write.await_args.kwargs["content"] == {F.WITHDRAW_KNOCK: KNOCK}
    retry, repeated = decision("leave")
    assert repeated == result
    retry.assert_not_awaited()


def test_decision_pins_account_and_knock():
    for fields in ({"account": "@other:h"}, {"user_id": "@other:h"}, {"knock_event_id": "$later"}):
        with pytest.raises(SynapseError):
            decision("knock", **fields)
    with pytest.raises(SynapseError):
        decision("knock", "approve", user_id="@other:h")
    write, _ = decision("knock", "approve", user_id="@other:h", knock_event_id=KNOCK)
    assert write.await_args.kwargs["action"] == "invite"
    assert write.await_args.kwargs["content"] == {F.APPROVE_KNOCK: KNOCK}


@pytest.mark.parametrize("via", ["relay.example", None])
def test_remote_leave_only_after_remote_ack(via):
    s = Mock()
    s.hs.is_mine_server_name.return_value = False
    s.store.get_event = AsyncMock(return_value=SimpleNamespace(
        room_id=ROOM, state_key=ACTOR, membership="knock", unsigned={F.KNOCK_VIA: via},
    ))
    remote = s.federation_handler.do_remotely_reject_invite = AsyncMock(
        return_value=(SimpleNamespace(event_id="$leave"), 23)
    )

    def withdraw():
        return asyncio.run(RoomMemberMasterHandler.remote_rescind_knock(s, KNOCK, None, REQUESTER, {}))

    assert withdraw() == ("$leave", 23)
    remote.assert_awaited_once_with(
        [via or "org.example"], ROOM, ACTOR, content={F.WITHDRAW_KNOCK: KNOCK},
    )
    remote.side_effect = SynapseError(503, "offline")
    with pytest.raises(SynapseError):
        withdraw()
    s._generate_local_out_of_band_leave.assert_not_called()


@pytest.mark.parametrize("creator", ["@alex:org.example", "@alex:other.invalid", None])
def test_legacy_opaque_room_uses_only_trusted_creator(creator):
    s = Mock()
    s.hs.is_mine_server_name.return_value = False
    s.config.federation.federation_domain_whitelist = {"org.example": True}
    s.store.get_event = AsyncMock(return_value=SimpleNamespace(
        room_id="!opaque", state_key=ACTOR, membership="knock",
        unsigned={"knock_room_state": [
            {"type": "m.room.name", "state_key": "", "sender": "@alex:org.example"},
            {"type": "m.room.create", "state_key": "", "sender": creator},
        ]},
    ))
    remote = s.federation_handler.do_remotely_reject_invite = AsyncMock(
        return_value=(SimpleNamespace(event_id="$leave"), 23)
    )
    op = RoomMemberMasterHandler.remote_rescind_knock(s, KNOCK, None, REQUESTER, {})
    if creator == "@alex:org.example":
        assert asyncio.run(op) == ("$leave", 23)
        assert remote.await_args.args[0] == ["org.example"]
    else:
        with pytest.raises(SynapseError) as err:
            asyncio.run(op)
        assert err.value.code == 503
        remote.assert_not_awaited()


def test_approval_arriving_before_make_leave_stops_the_withdrawal():
    s = Mock()
    event = Mock()
    event.auth_event_ids.return_value = ["$other"]
    s._make_and_verify_event = AsyncMock(return_value=("org.example", event, None))
    with pytest.raises(SynapseError):
        asyncio.run(FederationHandler.do_remotely_reject_invite(
            s, ["org.example"], ROOM, ACTOR, {F.WITHDRAW_KNOCK: KNOCK},
        ))
    s.federation_client.send_leave.assert_not_called()


def test_chat_checks_federated_withdrawal_against_current_knock():
    s = Mock()
    s._worker_lock_handler.acquire_lock.return_value = nullcontext()
    current = SimpleNamespace(membership="knock", event_id=KNOCK)
    leave = SimpleNamespace(membership="leave", event_id="$leave")
    read = s._state_storage_controller.get_current_state_event = AsyncMock(
        side_effect=[current, leave, current, current],
    )
    s._on_send_membership_event = AsyncMock(return_value=(leave, None))
    content = {"state_key": ACTOR, "sender": ACTOR, "content": {F.WITHDRAW_KNOCK: KNOCK}}

    def send():
        return asyncio.run(FederationServer.on_send_leave_request(s, "other.example", content, ROOM))

    assert send() == {}
    with pytest.raises(SynapseError):
        send()  # Only a soft-failed leave was persisted.
    read.side_effect = None
    read.return_value = current
    current.event_id = "$newer"
    with pytest.raises(SynapseError):
        send()
    current.membership = "invite"
    with pytest.raises(SynapseError):
        send()
    assert s._on_send_membership_event.await_count == 2
