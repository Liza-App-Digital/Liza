"""single_owner_guard — в групповом чате, канале и пространстве один владелец (LABA-3256).

Отклоняет локальное событие m.room.power_levels, после которого людей с уровнем
100 становится больше, чем было. Закрывает старые сборки клиента (до 14.10),
где «Сделать администратором» выдавала 100 и плодила со-владельцев. Передача
владения и выход владельца с преемником число не меняют и проходят.

Что модуль НЕ делает (осознанно):
- не трогает первое power_levels комнаты (создание): личные чаты создаются
  пресетом trusted_private_chat с 100 у обоих, Bot API — с {бот: 100, владелец: 100};
- не трогает события с чужих серверов: отказ федеративному событию расщепил бы
  состояние комнаты между серверами. Своих пользователей каждый наш инстанс
  закрывает сам — модуль подключён на всех;
- не считает служебные аккаунты (боты, поддержка, @admin): их 100 — не владение.

Существующие со-владельцы приводятся к одному владельцу отдельно —
servers/auth-proxy/scripts/single_owner.py.

Конфигурация в homeserver.yaml:

    modules:
      - module: synapse_modules.single_owner_guard.SingleOwnerGuardModule
        config:
          enabled: true          # рубильник отката без снятия модуля
"""

import logging
from typing import Any

from synapse_modules.block_guard._logic import DEFAULT_SERVICE_LOCALPARTS

from ._logic import (
    DEFAULT_SERVICE_DOMAINS,
    POWER_LEVELS_EVENT_TYPE,
    SINGLE_OWNER_ERRCODE,
    SINGLE_OWNER_MESSAGE,
    adds_owner,
)

logger = logging.getLogger(__name__)

# @admin — технический админ инстанса (скрипты компаний, liza-company): его 100
# в старых компаниях — не владение (howItWoks/lizaSpaces.md, ловушка А).
EXTRA_SERVICE_LOCALPARTS = ("admin",)


def _single_owner_error() -> Exception:
    # Ленивый импорт: пакет импортируется без установленного Synapse, тесты
    # модуля гоняются локально (приём block_guard).
    from synapse.api.errors import SynapseError

    return SynapseError(403, SINGLE_OWNER_MESSAGE, SINGLE_OWNER_ERRCODE)


class SingleOwnerGuardModule:
    def __init__(self, config: dict[str, Any], api: Any) -> None:
        self._api = api
        self._enabled = bool(config.get("enabled", True))
        self._service_localparts = tuple(
            config.get(
                "service_localparts",
                (*DEFAULT_SERVICE_LOCALPARTS, *EXTRA_SERVICE_LOCALPARTS),
            )
        )
        self._service_domains = tuple(
            config.get("service_domains", DEFAULT_SERVICE_DOMAINS)
        )
        api.register_third_party_rules_callbacks(
            check_event_allowed=self._check_event_allowed,
        )
        logger.info(
            "SingleOwnerGuardModule loaded (enabled=%s)", self._enabled
        )

    @staticmethod
    def parse_config(config: dict) -> dict:
        return config or {}

    async def _check_event_allowed(
        self, event: Any, state_events: Any
    ) -> tuple[bool, dict | None]:
        if not self._enabled:
            return True, None
        if event.type != POWER_LEVELS_EVENT_TYPE or event.state_key != "":
            return True, None
        if not self._api.is_mine(event.sender):
            return True, None
        previous = state_events.get((POWER_LEVELS_EVENT_TYPE, ""))
        if previous is None:
            return True, None
        try:
            grows = adds_owner(
                previous.content,
                event.content,
                self._service_localparts,
                self._service_domains,
            )
        except Exception:
            # Ошибка разбора не должна запирать правку прав в комнате.
            logger.warning(
                "single_owner_guard: не разобрал power_levels в %s",
                event.room_id,
                exc_info=True,
            )
            return True, None
        if not grows:
            return True, None
        logger.info(
            "single_owner_guard: %s пытался добавить владельца в %s — отказ",
            event.sender,
            event.room_id,
        )
        raise _single_owner_error()
