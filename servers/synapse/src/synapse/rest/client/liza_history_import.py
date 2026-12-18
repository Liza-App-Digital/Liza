"""Клиентский API импорта истории между группами Liza."""

import re
from typing import TYPE_CHECKING, Literal, TypeVar

from pydantic import StrictBool, StrictInt, StrictStr, ValidationError

from synapse.api.errors import Codes, SynapseError
from synapse.appservice import ApplicationService
from synapse.handlers.liza_history_import import LizaHistoryImport
from synapse.handlers.liza_history_import_content import IMPORT_SERVICE, invalid_content
from synapse.handlers.liza_history_memory import HistoryMemory
from synapse.http.server import HttpServer
from synapse.http.servlet import (
    RestServlet,
    parse_boolean,
    parse_integer,
    parse_json_object_from_request,
)
from synapse.http.site import SynapseRequest
from synapse.rest.client._base import client_patterns
from synapse.types import JsonDict, Requester
from synapse.types.rest import RequestBodyModel

if TYPE_CHECKING:
    from synapse.server import HomeServer

_BASE = r"/ru\.liza\.history_import/v1/rooms/(?P<room_id>[^/]+)"
_ID = r"(?P<operation_id>[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12})"
_Model = TypeVar("_Model", bound=RequestBodyModel)


class _Check(RequestBodyModel):
    source_room_id: StrictStr


class _Media(RequestBodyModel):
    sha256: StrictStr
    size: StrictInt
    content_type: StrictStr


class _Item(RequestBodyModel):
    event_id: StrictStr
    type: StrictStr
    media: dict[str, _Media]
    fallback_reply: StrictBool = False


class _Start(_Check):
    operation_id: StrictStr
    start_ts: StrictInt | None
    end_ts: StrictInt | None
    include_absent: StrictBool
    audience: list[StrictStr]
    mode: Literal["timeline", "archive"]
    target_encrypted: StrictBool = False
    items: list[_Item]


def _parse(request: SynapseRequest, model: type[_Model]) -> _Model:
    data = parse_json_object_from_request(request)
    try:
        return model.model_validate(data)
    except ValidationError:
        # Сообщения валидатора могут содержать фрагменты входных данных.
        raise SynapseError(400, "Invalid import request", Codes.BAD_JSON) from None


class _ImportServlet(RestServlet):
    def __init__(self, hs: "HomeServer", service: LizaHistoryImport):
        self.auth = hs.get_auth()
        self.service = service

    async def requester(self, request: SynapseRequest) -> Requester:
        requester = await self.auth.get_user_by_req(request)
        if requester.app_service or requester.shadow_banned:
            raise SynapseError(403, "User session required", Codes.FORBIDDEN)
        return requester


class _AuthorizedImportServlet(_ImportServlet):
    async def requester(self, request: SynapseRequest) -> Requester:
        requester = await super().requester(request)
        self.service.require_allowed_account(requester)
        return requester


class _MenuServlet(_ImportServlet):
    PATTERNS = client_patterns(_BASE + "/menu$", releases=())

    async def on_GET(
        self, request: SynapseRequest, room_id: str
    ) -> tuple[int, JsonDict]:
        requester = await self.requester(request)
        return 200, await self.service.menu(requester, room_id)


class _CheckServlet(_AuthorizedImportServlet):
    PATTERNS = client_patterns(_BASE + "/check$", releases=())

    async def on_POST(
        self, request: SynapseRequest, room_id: str
    ) -> tuple[int, JsonDict]:
        requester = await self.requester(request)
        body = _parse(request, _Check)
        return 200, await self.service.check(requester, room_id, body.source_room_id)


class _OperationServlet(_AuthorizedImportServlet):
    PATTERNS = client_patterns(_BASE + "/operation$", releases=())

    async def on_GET(
        self, request: SynapseRequest, room_id: str
    ) -> tuple[int, JsonDict]:
        requester = await self.requester(request)
        operation = await self.service.operation_status(
            requester,
            room_id,
            include_completed=parse_boolean(
                request, "include_completed", default=False
            ),
        )
        return 200, {"operation": operation}

    async def on_POST(
        self, request: SynapseRequest, room_id: str
    ) -> tuple[int, JsonDict]:
        requester = await self.requester(request)
        body = _parse(request, _Start)
        if not re.fullmatch(_ID, body.operation_id):
            raise invalid_content()
        operation = await self.service.begin(requester, room_id, body.model_dump())
        return 200, {"operation": operation}


class _MediaServlet(_AuthorizedImportServlet):
    PATTERNS = client_patterns(
        _BASE + f"/operation/{_ID}/media/(?P<digest>[0-9a-f]{{64}})$", releases=()
    )

    async def on_PUT(
        self, request: SynapseRequest, room_id: str, operation_id: str, digest: str
    ) -> tuple[int, JsonDict]:
        requester = await self.requester(request)
        if request.content is None:
            raise invalid_content()
        return 200, await self.service.upload(
            requester, room_id, operation_id, digest, request.content
        )


class _ReplayServlet(_AuthorizedImportServlet):
    PATTERNS = client_patterns(
        _BASE + f"/operation/{_ID}/events/(?P<ordinal>[0-9]{{1,5}})$", releases=()
    )

    async def on_PUT(
        self, request: SynapseRequest, room_id: str, operation_id: str, ordinal: str
    ) -> tuple[int, JsonDict]:
        requester = await self.requester(request)
        content = parse_json_object_from_request(request).get("content")
        if not isinstance(content, dict):
            raise invalid_content()
        return 200, await self.service.replay(
            requester, room_id, operation_id, int(ordinal), content
        )


class _FinishServlet(_AuthorizedImportServlet):
    PATTERNS = client_patterns(_BASE + f"/operation/{_ID}/finish$", releases=())

    async def on_POST(
        self, request: SynapseRequest, room_id: str, operation_id: str
    ) -> tuple[int, JsonDict]:
        requester = await self.requester(request)
        return 200, {
            "operation": await self.service.finish(requester, room_id, operation_id)
        }


class _MemoryMessage(RequestBodyModel):
    event_id: StrictStr
    edit_id: StrictStr | None = None
    kind: Literal[
        "text", "photo", "voice", "audio", "video", "document", "sticker", "location"
    ]
    text: StrictStr


class _MemoryBatch(RequestBodyModel):
    confirmed: StrictBool
    messages: list[_MemoryMessage]


class _MemoryIndexServlet(_AuthorizedImportServlet):
    PATTERNS = client_patterns(_BASE + "/memory$", releases=())

    async def on_GET(
        self, request: SynapseRequest, room_id: str
    ) -> tuple[int, JsonDict]:
        requester = await self.requester(request)
        return 200, await HistoryMemory(self.service).operations(requester, room_id)


class _MemoryServlet(_AuthorizedImportServlet):
    PATTERNS = client_patterns(_BASE + f"/memory/{_ID}$", releases=())

    async def on_GET(
        self, request: SynapseRequest, room_id: str, operation_id: str
    ) -> tuple[int, JsonDict]:
        requester = await self.requester(request)
        start = parse_integer(request, "from", default=0)
        return 200, await HistoryMemory(self.service).page(
            requester, room_id, operation_id, start
        )

    async def on_POST(
        self, request: SynapseRequest, room_id: str, operation_id: str
    ) -> tuple[int, JsonDict]:
        requester = await self.requester(request)
        body = _parse(request, _MemoryBatch)
        if not body.confirmed:
            raise invalid_content()
        return 200, await HistoryMemory(self.service).submit(
            requester, room_id, operation_id, [m.model_dump() for m in body.messages]
        )


class _ArchiveServlet(_ImportServlet):
    PATTERNS = client_patterns(_BASE + f"/history/{_ID}$", releases=())

    async def on_GET(
        self, request: SynapseRequest, room_id: str, operation_id: str
    ) -> tuple[int, JsonDict]:
        requester = await self.requester(request)
        start = parse_integer(request, "from", default=0)
        limit = parse_integer(request, "limit", default=100)
        if start < 0 or start > 5000 or not 1 <= limit <= 100:
            raise invalid_content()
        return 200, await self.service.archive(
            requester, room_id, operation_id, start, limit
        )


def _import_handler(hs: "HomeServer") -> LizaHistoryImport | None:
    service: ApplicationService | None = hs.get_datastores().main.get_app_service_by_id(
        IMPORT_SERVICE
    )
    if service is None or service.url is not None:
        return None
    return LizaHistoryImport(hs, service)


def register_servlets(hs: "HomeServer", http_server: HttpServer) -> None:
    if hs.config.worker.worker_app is not None:
        return
    handler = _import_handler(hs)
    if handler is None:
        return
    for servlet in (
        _MenuServlet,
        _CheckServlet,
        _OperationServlet,
        _ReplayServlet,
        _FinishServlet,
        _MemoryIndexServlet,
        _MemoryServlet,
        _ArchiveServlet,
    ):
        servlet(hs, handler).register(http_server)


def register_media_servlets(hs: "HomeServer", http_server: HttpServer) -> None:
    if not hs.config.media.can_load_media_repo:
        return
    handler = _import_handler(hs)
    if handler is not None:
        _MediaServlet(hs, handler).register(http_server)
