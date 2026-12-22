"""single_owner_guard: чистая логика «в комнате один владелец» (LABA-3256).

Владелец — уровень 100 (модель спеки 2026-10-14-room-owner-role-design). Новый
клиент выдаёт 100 только «Передать владение» (получателю 100, себе 99 одним
событием), а сборки до 14.10 выдавали 100 кнопкой «Сделать администратором» —
так в группах и появлялись со-владельцы. Правило проверяет не «кому выдали
100», а «не стало ли людей с 100 больше, чем было»: передача владения и выход
владельца с преемником число не меняют, а старый «сделать админом» — увеличивает.

Служебные аккаунты (боты, поддержка) не считаются: им 100 выдают серверные пути
создания комнат (agent_provision, support/cards, liza_news), и это не владение.

Спека — docs/superpowers/specs/2026-12-21-single-room-owner-design.md.
"""

from collections.abc import Iterable, Mapping
from typing import Any

POWER_LEVELS_EVENT_TYPE = "m.room.power_levels"
OWNER_LEVEL = 100

SINGLE_OWNER_ERRCODE = "RU.PRODAMUS.LIZA_SINGLE_OWNER"
SINGLE_OWNER_MESSAGE = (
    "В чате может быть только один владелец. Чтобы сделать участника "
    "владельцем, используйте «Передать владение»."
)

DEFAULT_SERVICE_DOMAINS = ("bots.liza.ru",)


def is_service_account(
    user_id: str,
    service_localparts: Iterable[str],
    service_domains: Iterable[str],
) -> bool:
    localpart, _, domain = (user_id or "").lstrip("@").partition(":")
    return localpart in set(service_localparts) or domain in set(service_domains)


def human_owners(
    content: Any,
    service_localparts: Iterable[str],
    service_domains: Iterable[str],
) -> set[str]:
    """Люди с уровнем >= 100 в `users` content-а m.room.power_levels.

    Content из Synapse может прийти immutabledict (не подкласс dict) — отсюда
    Mapping, а не dict (ловушка, пойманная в block_guard).
    """
    if not isinstance(content, Mapping):
        return set()
    users = content.get("users")
    if not isinstance(users, Mapping):
        return set()
    localparts = tuple(service_localparts)
    domains = tuple(service_domains)
    return {
        str(user_id)
        for user_id, level in users.items()
        if isinstance(level, int)
        and not isinstance(level, bool)
        and level >= OWNER_LEVEL
        and not is_service_account(str(user_id), localparts, domains)
    }


def adds_owner(
    previous_content: Any,
    new_content: Any,
    service_localparts: Iterable[str],
    service_domains: Iterable[str],
) -> bool:
    """Становится ли людей-владельцев больше, чем было (и больше одного).

    «Больше одного» — комната бота (владельцев-людей 0) может выдать 100 одному
    человеку. «Больше, чем было» — в комнате, где со-владельцы
    остались от старых сборок (или на чужом сервере, недоступном миграции),
    обычные правки прав и передача владения должны проходить.
    """
    before = human_owners(previous_content, service_localparts, service_domains)
    after = human_owners(new_content, service_localparts, service_domains)
    return len(after) > max(len(before), 1)
