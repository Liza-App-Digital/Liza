"""Federation-эндпоинт поиска пользователей.

Почему не register_web_resource: ``/_matrix/federation/*`` обслуживается
``TransportLayerServer``, который наследуется от ``JsonResource`` с
``isLeaf = True``. Twisted никогда не обходит детей такого ресурса —
вызывает render() сразу, поэтому любой web-ресурс под этим префиксом
недостижим и получает 404 Unrecognized request.

Решение: регистрируем сервлет ВНУТРИ TransportLayerServer, наследуясь от
``BaseFederationServlet`` — он автоматически даёт X-Matrix auth,
federation_domain_whitelist и ratelimit. Регистрация — monkey-patch
module-level ``register_servlets``, которую TransportLayerServer.__init__
зовёт сразу после создания.

Паттерн скопирован с modules/user_roles/_federation_servlet.py.
"""

from __future__ import annotations

import logging
from typing import TYPE_CHECKING, Any

from synapse.federation.transport.server._base import (
    BaseFederationServlet,
)
from synapse.types import JsonDict

from ._company import trusted_remote_searcher
from ._scope import BOT_DOMAIN, forbidden

if TYPE_CHECKING:
    from synapse.federation.transport.server._base import Authenticator
    from synapse.http.server import HttpServer
    from synapse.module_api import ModuleApi
    from synapse.server import HomeServer
    from synapse.util.ratelimitutils import FederationRateLimiter

logger = logging.getLogger(__name__)

# Больше 50 профилей в выдаче поиска не показываем — незачем гонять по федерации.
_MAX_RESULTS = 50


class UserSearchFederationServlet(BaseFederationServlet):
    """``GET /_matrix/federation/v1/com.liza/user_search?query=...``

    Отдаёт ТОЛЬКО локальных пользователей этого homeserver-а, без
    приватных ботов и аккаунтов из hidden_users.
    X-Matrix-аутентификация, ratelimit и federation_domain_whitelist
    обеспечиваются базовым классом — до on_GET доходят только запросы с
    валидной подписью разрешённого homeserver-а.
    """

    PATH = "/com.liza/user_search"
    CATEGORY = "Liza user search"

    def __init__(self, module: Any = None, **kwargs: Any) -> None:
        super().__init__(**kwargs)
        self._module = module

    async def on_GET(
        self,
        origin: str,
        content: bytes | None,
        query: dict[bytes, list[bytes]],
    ) -> tuple[int, JsonDict]:
        raw = query.get(b"query", [b""])[0]
        search_term = raw.decode("utf-8", "ignore").strip()
        if not search_term:
            return 200, {"results": []}

        if (self._module is None or not self._module.share_users_over_federation
                or self._module.scope.local != BOT_DOMAIN):
            # Включая старых соседей: отдельный контракт для точного адреса.
            return 200, {"results": []}

        # Ищущего называет сам сосед (searcher), и только своего: чужой MXID
        # или его отсутствие (старый сосед) = ищущий неизвестен, люди скрытой
        # компании не уходят никому.
        raw_searcher = query.get(b"searcher", [b""])[0].decode("utf-8", "ignore")
        searcher = trusted_remote_searcher(raw_searcher, origin)
        try:
            # Приватные боты по-прежнему считают ищущего неизвестным
            # (federated=True): они не уходят наружу ни к кому, даже к
            # владельцу — он найдёт бота в директории своего HS через общий DM.
            results = await self._module.search_local_users(
                search_term, _MAX_RESULTS, searcher=searcher, federated=True,
            )
        except Exception as e:  # noqa: BLE001 — федеративный запрос не должен ронять HS
            logger.warning("user_search_guard: локальный поиск для %s упал: %s", origin, e)
            return 200, {"results": []}

        return 200, {"results": results}


class UserSearchPolicyFederationServlet(BaseFederationServlet):
    """``GET /_matrix/federation/v1/com.liza/user_search_policy``

    Скрыты ли люди этого сервера из поиска по имени и какое пространство
    делает ищущего «своим»: ``{"hidden_company": bool, "room_id": str|None}``.
    Соседи кэшируют ответ и режут по нему свою директорию, куда наши люди
    попадают через общие комнаты.
    """

    PATH = "/com.liza/user_search_policy"
    CATEGORY = "Liza user search"

    def __init__(self, module: Any = None, **kwargs: Any) -> None:
        super().__init__(**kwargs)
        self._module = module

    async def on_GET(
        self,
        origin: str,
        content: bytes | None,
        query: dict[bytes, list[bytes]],
    ) -> tuple[int, JsonDict]:
        scope = query.get(b"scope", [b""])[0]
        if scope in (b"account", b"placement", b"preview", b"home", b"eligibility"):
            if origin not in self._module._federation_whitelist():
                raise forbidden()
            action = scope.decode("ascii")
            return 200, {
                "scope": action,
                **await self._module.invites.federation_query(action, origin, query),
            }
        if scope == b"root":
            scope_service = self._module.scope
            return 200, {"space_id": await scope_service.root(scope_service.local)}
        if scope == b"room":
            user = trusted_remote_searcher(
                query.get(b"searcher", [b""])[0].decode("utf-8"), origin,
            )
            if not user:
                raise forbidden()
            rid = query.get(b"room_id", [b""])[0].decode("utf-8")
            root = await self._module.scope.resolve(rid, user, from_origin=True)
            return 200, {"room_id": rid, "space_id": root}
        policy = await self._module.own_policy()
        return 200, policy.to_json()


def install_servlet(module_api: ModuleApi, module: Any) -> None:
    """Зарегистрировать сервлет внутри TransportLayerServer (monkey-patch).

    Идемпотентно: повторный вызов ничего не делает.

    synapse.federation.transport.server — это пакет (__init__.py), а
    register_servlets — в нём же. Импортируем модуль, чтобы patch'ить
    атрибут на самом модуле (не на копии в нашем namespace) — тот же
    приём, что и в modules/user_roles/_federation_servlet.py.
    """
    from synapse.federation.transport import server as fed_server_pkg

    if getattr(fed_server_pkg.register_servlets, "_user_search_patched", False):
        logger.debug("UserSearchFederationServlet patch already installed")
        return

    original_register = fed_server_pkg.register_servlets

    def patched_register_servlets(
        hs: HomeServer,
        resource: HttpServer,
        authenticator: Authenticator,
        ratelimiter: FederationRateLimiter,
        servlet_groups: Any = None,
    ) -> None:
        original_register(
            hs,
            resource=resource,
            authenticator=authenticator,
            ratelimiter=ratelimiter,
            servlet_groups=servlet_groups,
        )
        # На federation listener Synapse вызывает register_servlets без
        # servlet_groups; на openid listener — с servlet_groups=["openid"].
        # Свой servlet регистрируем только в полном federation-роутере,
        # чтобы не светить пользователями через openid resource.
        if servlet_groups is not None and "openid" in servlet_groups:
            return
        for servlet_cls in (UserSearchFederationServlet, UserSearchPolicyFederationServlet):
            try:
                servlet = servlet_cls(
                    module=module,
                    hs=hs,
                    authenticator=authenticator,
                    ratelimiter=ratelimiter,
                    server_name=hs.hostname,
                )
                servlet.register(resource)
                logger.info(
                    "%s registered at %s%s",
                    servlet_cls.__name__,
                    servlet.PREFIX,
                    servlet.PATH,
                )
            except Exception as e:  # noqa: BLE001
                logger.error(
                    "user_search_guard: регистрация %s не удалась: %s", servlet_cls.__name__, e,
                )

    patched_register_servlets._user_search_patched = True  # type: ignore[attr-defined]
    fed_server_pkg.register_servlets = patched_register_servlets
    logger.info("UserSearchFederationServlet patch installed")
