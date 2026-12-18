"""Владелец очереди определяется только по авторизованному requester."""

from typing import TYPE_CHECKING, Literal

from pydantic import StrictInt, StrictStr, ValidationError

from synapse.api.errors import Codes, SynapseError
from synapse.http.server import HttpServer
from synapse.http.servlet import RestServlet, parse_json_object_from_request
from synapse.http.site import SynapseRequest
from synapse.rest.client._base import client_patterns
from synapse.types import JsonDict, Requester
from synapse.types.rest import RequestBodyModel

if TYPE_CHECKING:
    from synapse.server import HomeServer

BASE = r"/ru\.liza\.scheduled/rooms/(?P<room_id>[^/]+)/messages"


class CreateBody(RequestBodyModel):
    type: Literal["m.room.message", "m.room.encrypted"]
    content: JsonDict
    send_at: StrictInt | None = None
    online_user_id: StrictStr | None = None
    audience_token: StrictStr | None = None


class UpdateBody(RequestBodyModel):
    action: Literal["edit", "send", "cancel"]
    version: StrictInt
    type: Literal["m.room.message", "m.room.encrypted"] | None = None
    content: JsonDict | None = None
    send_at: StrictInt | None = None
    online_user_id: StrictStr | None = None
    audience_token: StrictStr | None = None


def parse(request: SynapseRequest, model: type[RequestBodyModel]) -> JsonDict:
    data = parse_json_object_from_request(request)
    try:
        result = model.model_validate(data).model_dump(exclude_unset=True)
    except ValidationError:
        raise SynapseError(400, "Invalid scheduled message", Codes.BAD_JSON) from None
    if (
        model is UpdateBody
        and result["action"] != "edit"
        and set(result) != {"action", "version"}
    ):
        raise SynapseError(400, "Invalid scheduled action", Codes.BAD_JSON)
    return result


class _ScheduledServlet(RestServlet):
    def __init__(self, hs: "HomeServer"):
        self.auth = hs.get_auth()
        self.handler = hs.get_liza_scheduled_messages_handler()
        self.limiter = hs.get_request_ratelimiter()

    async def requester(self, request: SynapseRequest) -> Requester:
        requester = await self.auth.get_user_by_req(request)
        if requester.app_service or requester.shadow_banned or requester.is_guest:
            raise SynapseError(403, "User session required", Codes.FORBIDDEN)
        return requester


class ScheduledMessagesServlet(_ScheduledServlet):
    PATTERNS = client_patterns(BASE + "$", releases=())

    async def on_GET(
        self, request: SynapseRequest, room_id: str
    ) -> tuple[int, JsonDict]:
        return 200, await self.handler.list(await self.requester(request), room_id)


class ScheduledMessageServlet(_ScheduledServlet):
    PATTERNS = client_patterns(BASE + r"/(?P<message_id>[^/]+)$", releases=())

    async def on_PUT(
        self, request: SynapseRequest, room_id: str, message_id: str
    ) -> tuple[int, JsonDict]:
        requester = await self.requester(request)
        await self.limiter.ratelimit(requester)
        return 200, await self.handler.put(
            requester, room_id, message_id, parse(request, CreateBody)
        )

    async def on_POST(
        self, request: SynapseRequest, room_id: str, message_id: str
    ) -> tuple[int, JsonDict]:
        requester = await self.requester(request)
        await self.limiter.ratelimit(requester)
        return 200, await self.handler.update(
            requester, room_id, message_id, parse(request, UpdateBody)
        )


class ScheduledAudienceServlet(_ScheduledServlet):
    PATTERNS = client_patterns(BASE + "/audience$", releases=())

    async def on_GET(
        self, request: SynapseRequest, room_id: str
    ) -> tuple[int, JsonDict]:
        return 200, await self.handler.audience(await self.requester(request), room_id)


def register_servlets(hs: "HomeServer", http_server: HttpServer) -> None:
    ScheduledMessagesServlet(hs).register(http_server)
    ScheduledAudienceServlet(hs).register(http_server)
    ScheduledMessageServlet(hs).register(http_server)
