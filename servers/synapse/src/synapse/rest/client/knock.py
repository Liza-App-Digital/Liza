#
# This file is licensed under the Affero General Public License (AGPL) version 3.
#
# Copyright 2020 The Matrix.org Foundation C.I.C.
# Copyright 2020 Sorunome
# Copyright (C) 2023 New Vector, Ltd
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU Affero General Public License as
# published by the Free Software Foundation, either version 3 of the
# License, or (at your option) any later version.
#
# See the GNU Affero General Public License for more details:
# <https://www.gnu.org/licenses/agpl-3.0.html>.
#
# Originally licensed under the Apache License, Version 2.0:
# <http://www.apache.org/licenses/LICENSE-2.0>.
#
# [This file includes modifications made by New Vector Limited]
#
#
import logging
from typing import TYPE_CHECKING

from synapse.api.constants import EventContentFields, Membership
from synapse.api.errors import Codes, SynapseError
from synapse.http.server import HttpServer
from synapse.http.servlet import (
    RestServlet,
    parse_json_object_from_request,
    parse_strings_from_args,
)
from synapse.http.site import SynapseRequest
from synapse.types import JsonDict, RoomAlias, RoomID, UserID

if TYPE_CHECKING:
    from synapse.app.homeserver import HomeServer

from ._base import client_patterns

logger = logging.getLogger(__name__)


class KnockRoomAliasServlet(RestServlet):
    """
    POST /knock/{roomIdOrAlias}
    """

    PATTERNS = client_patterns("/knock/(?P<room_identifier>[^/]*)")
    CATEGORY = "Event sending requests"

    def __init__(self, hs: "HomeServer"):
        super().__init__()
        self.room_member_handler = hs.get_room_member_handler()
        self.auth = hs.get_auth()

    async def on_POST(
        self,
        request: SynapseRequest,
        room_identifier: str,
    ) -> tuple[int, JsonDict]:
        requester = await self.auth.get_user_by_req(request)

        content = parse_json_object_from_request(request)
        event_content = None
        if "reason" in content:
            event_content = {"reason": content["reason"]}

        if RoomID.is_valid(room_identifier):
            room_id = room_identifier

            # twisted.web.server.Request.args is incorrectly defined as Any | None
            args: dict[bytes, list[bytes]] = request.args  # type: ignore
            # Prefer via over server_name (deprecated with MSC4156)
            remote_room_hosts = parse_strings_from_args(args, "via", required=False)
            if remote_room_hosts is None:
                remote_room_hosts = parse_strings_from_args(
                    args, "server_name", required=False
                )
        elif RoomAlias.is_valid(room_identifier):
            handler = self.room_member_handler
            room_alias = RoomAlias.from_string(room_identifier)
            room_id_obj, remote_room_hosts = await handler.lookup_room_alias(room_alias)
            room_id = room_id_obj.to_string()
        else:
            raise SynapseError(
                400, "%s was not legal room ID or room alias" % (room_identifier,)
            )

        await self.room_member_handler.update_membership(
            requester=requester,
            target=requester.user,
            room_id=room_id,
            action=Membership.KNOCK,
            third_party_signed=None,
            remote_room_hosts=remote_room_hosts,
            content=event_content,
        )

        return 200, {"room_id": room_id}


class KnockDecisionServlet(RestServlet):
    """Only transition a pending knock. Older servers fail closed on this URL."""

    # Older /knock handlers match prefixes, so never nest a decision under /knock.
    PATTERNS = client_patterns(
        "/join_requests/(?P<room_id>[^/]+)/(?P<decision>withdraw|approve)$"
    )
    CATEGORY = "Event sending requests"

    def __init__(self, hs: "HomeServer"):
        self.auth = hs.get_auth()
        self.store = hs.get_datastores().main
        self.members = hs.get_room_member_handler()
        self.locks = hs.get_worker_locks_handler()

    async def on_POST(
        self, request: SynapseRequest, room_id: str, decision: str
    ) -> tuple[int, JsonDict]:
        requester = await self.auth.get_user_by_req(request)
        actor = requester.user.to_string()
        body = parse_json_object_from_request(request)
        if not RoomID.is_valid(room_id) or body.get("account") != actor:
            raise SynapseError(400, "Invalid room or account", Codes.INVALID_PARAM)
        expected = body.get("knock_event_id")
        if expected is not None and (not isinstance(expected, str) or not expected):
            raise SynapseError(400, "Invalid request ID", Codes.INVALID_PARAM)
        if decision == "withdraw":
            if body.get("user_id", actor) != actor:
                raise SynapseError(403, "Only the applicant can withdraw", Codes.FORBIDDEN)
            membership, event_id = await self.store.get_local_current_membership_for_user_in_room(
                actor, room_id
            )
            if membership == Membership.LEAVE and event_id:
                previous = await self.store.get_event(event_id)
                ref = previous.content.get(EventContentFields.WITHDRAW_KNOCK)
                if ref and previous.sender == actor and (not expected or expected == ref):
                    return 200, {"room_id": room_id, "status": "withdrawn"}
            if (membership != Membership.KNOCK or not event_id
                    or (expected and event_id != expected)):
                raise SynapseError(409, "Join request changed", Codes.BAD_STATE)
            async with self.locks.acquire_lock("liza_knock_decision", room_id):
                await self.members.update_membership(
                    requester=requester, target=requester.user, room_id=room_id,
                    action=Membership.LEAVE,
                    content={EventContentFields.WITHDRAW_KNOCK: event_id},
                )
            return 200, {"room_id": room_id, "status": "withdrawn"}

        target = body.get("user_id")
        if not isinstance(target, str) or not UserID.is_valid(target) or not expected:
            raise SynapseError(400, "Missing applicant or request ID", Codes.INVALID_PARAM)
        # Serialise a moderator decision with an incoming federated withdrawal.
        async with self.locks.acquire_lock("liza_knock_decision", room_id):
            await self.members.update_membership(
                requester=requester, target=UserID.from_string(target), room_id=room_id,
                action=Membership.INVITE,
                content={EventContentFields.APPROVE_KNOCK: expected},
            )
        return 200, {"room_id": room_id, "status": "approved"}


def register_servlets(hs: "HomeServer", http_server: HttpServer) -> None:
    KnockRoomAliasServlet(hs).register(http_server)
    KnockDecisionServlet(hs).register(http_server)
