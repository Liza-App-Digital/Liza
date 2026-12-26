"""Определение компании из состояния Matrix и правила приглашений первого этапа."""

import json
import logging
import re
from dataclasses import dataclass
from urllib.parse import quote

from synapse.api.errors import SynapseError

from ._company import domain_of

logger = logging.getLogger(__name__)

_SERVICE = frozenset({
    "botfather", "bot_father", "support", "reports", "capsules-admin", "tg-bot-adapter", "manage-admin-db",
})
# Внешние интеграции без записи в Bot API. Регистрация в реестре всегда
# приоритетнее такого исключения, в том числе при invitable_to_chats=0.
_NATIVE = frozenset({"@cup:liza.cyber-agro.ru"})
_SYSTEM_LIZA = "@liza:bots.liza.ru"
_ACTIVE_MEMBERSHIPS = frozenset({"join", "invite", "knock"})
_MXID = re.compile(r"@[^:\s]+:\S+")


def forbidden():
    return SynapseError(403, "Company access denied", errcode="M_FORBIDDEN")


def unavailable(reason: str = "unspecified"):
    logger.warning("user_search_guard: company scope unavailable reason=%s", reason)
    return SynapseError(503, "Company scope unavailable", errcode="M_UNAVAILABLE")


def check_id(value):
    # Начиная с v12 у room id нет суффикса домена.
    if not isinstance(value, str) or not re.fullmatch(r"!\S{1,254}", value):
        raise SynapseError(400, "Invalid room identifier", errcode="M_INVALID_PARAM")


def _service(uid):
    return uid.split(":", 1)[0][1:].lower() in _SERVICE


def _linked(content):
    via = content.get("via")
    return isinstance(via, (list, tuple)) and any(isinstance(v, str) and v for v in via)


def _parents_txn(txn, room_id):
    # Автопривязка single_space_guard пишет только child. Пустое содержимое
    # остаётся в current_state_events после отвязки, такую связь игнорируем.
    txn.execute(
        """
        SELECT s.room_id, j.json
        FROM current_state_events s
        JOIN event_json j ON j.event_id = s.event_id
        WHERE s.type = 'm.space.child' AND s.state_key = ?
        """,
        (room_id,),
    )
    return {parent for parent, raw in txn if _linked(json.loads(raw)["content"])}


def _independent_space_txn(txn, room_id, creator):
    """До правила единственного корня на сервере могли жить несколько компаний.

    Одного отсутствия родителей в текущем состоянии недостаточно. Проверяем
    местное создание и обе стороны связи за всю доступную историю. Бывшее
    подпространство после отвязки не получает самостоятельный справочник.
    """
    txn.execute(
        """
        SELECT 1 FROM rooms r
        JOIN room_stats_state s ON s.room_id = r.room_id
        WHERE r.room_id = ? AND r.creator = ? AND s.room_type = 'm.space'
          AND NOT EXISTS (
              SELECT 1 FROM state_events ev
              WHERE (ev.type = 'm.space.parent' AND ev.room_id = r.room_id)
                 OR (ev.type = 'm.space.child' AND ev.state_key = r.room_id)
          )
        """,
        (room_id, creator),
    )
    return txn.fetchone() is not None


@dataclass(frozen=True)
class Directory:
    members: frozenset[str]
    agents: frozenset[str]
    registered: frozenset[str]
    denied: frozenset[str]
    pending: frozenset[str] = frozenset()

    def human(self, uid):
        return (
            isinstance(uid, str) and _MXID.fullmatch(uid) is not None
            and uid not in self.denied and uid not in self.registered and uid not in _NATIVE
            and not _service(uid) and domain_of(uid) != "bots.liza.ru"
        )


def parse_registry(payload, room_id, domain, joined, denied):
    if not isinstance(payload, dict) or payload.get("space_id") != room_id:
        raise unavailable("registry_invalid")

    def ids(name):
        values = payload.get(name)
        if not isinstance(values, list) or not all(
            isinstance(u, str) and _MXID.fullmatch(u) for u in values
        ):
            raise unavailable("registry_invalid")
        return frozenset(values)

    registered = ids("registered")
    agents = ids("agents")
    if not agents <= registered:
        raise unavailable("registry_invalid")
    agents |= frozenset(
        u for u in _NATIVE if u not in registered and u in joined and domain_of(u) == domain
    )
    agents = frozenset(u for u in agents if u not in denied and not _service(u))
    policy = Directory(frozenset(), agents, registered, denied)
    return Directory(frozenset(u for u in joined if policy.human(u)), agents, registered, denied)


def has_user_level(state, uid):
    create = state.get(("m.room.create", ""))
    if create is None:
        return False
    if getattr(getattr(create, "room_version", None), "msc4289_creator_power_enabled", False):
        if uid == create.sender or uid in create.content.get("additional_creators", ()):
            return False
    event = state.get(("m.room.power_levels", ""))
    if not event:
        return uid != create.sender
    content = event.content
    level = content.get("users", {}).get(uid, content.get("users_default", 0))
    return type(level) is int and level == 0


def has_room_manager_power(state, uid):
    """Владелец или модератор комнаты с правом приглашения (PL >= max(50, invite))."""
    create = state.get(("m.room.create", ""))
    if create is None or not isinstance(uid, str):
        return False
    if getattr(getattr(create, "room_version", None), "msc4289_creator_power_enabled", False):
        if uid == create.sender or uid in create.content.get("additional_creators", ()):
            return True
    event = state.get(("m.room.power_levels", ""))
    if not event:
        return uid == create.sender
    content = event.content
    level = content.get("users", {}).get(uid, content.get("users_default", 0))
    invite_level = content.get("invite", 0)
    if type(level) is not int or type(invite_level) is not int:
        return False
    return level >= max(50, invite_level)


class CompanyScope:
    def __init__(self, module, registry_url, secret):
        self.module = module
        self.api = module._api
        self.local = self.api._hs.hostname
        self.registry_url = registry_url.rstrip("/")
        self.secret = secret
        self._remote_roots = {}

    async def root(self, domain):
        if domain == self.local:
            root = await self.module.company_root()
            if self.module._is_company and root is None:
                raise unavailable("root_unconfigured")
            return root
        if domain not in self.module._federation_whitelist():
            raise forbidden()
        if domain not in self._remote_roots:
            # Отсутствие нового поля у старого соседа не равно личной комнате.
            root = await self.module._fed_client.company_scope(domain)
            if root is not None:
                check_id(root)
                self._remote_roots[domain] = root
            return root
        return self._remote_roots[domain]

    async def _state(self, room_id):
        check_id(room_id)
        if await self.api._store.is_partial_state_room(room_id):
            raise unavailable("partial_state")
        return await self.api.get_room_state(
            room_id, [("m.room.create", ""), ("m.space.parent", None)],
        )

    async def _remote_scope(self, domain, room_id, requester):
        if domain not in self.module._federation_whitelist():
            raise forbidden()
        remote = await self.module._fed_client.company_scope(domain, room_id, requester)
        if remote is not None:
            check_id(remote)
        return remote

    async def resolve(self, room_id, requester, state=None, *, from_origin=False):
        """Не доверяем parent из запроса. Для старых чатов проверяем и обратную связь."""
        if state is None:
            check_id(room_id)
            if requester not in await self.api._store.get_users_in_room(room_id):
                raise forbidden()
            state = await self._state(room_id)
        elif await self.api._store.is_partial_state_room(room_id):
            raise unavailable("partial_state")
        roots = set()
        confirmed = None
        pending = [(room_id, state, frozenset())]
        seen = set()
        while pending:
            rid, events, trail = pending.pop()
            if rid in trail or len(seen) >= 64:
                raise unavailable("cycle_or_depth")
            if rid in seen:
                continue
            seen.add(rid)
            if events is None:
                events = await self._state(rid)
            create = events.get(("m.room.create", ""))
            if not create:
                # HS гостя знает m.space.parent, но не состоит в пространстве.
                # Подтверждаем исходный чат и членство на его сервере, не
                # запрашивая родительскую комнату от имени постороннего.
                if rid == room_id or from_origin:
                    raise unavailable("missing_create")
                origin = domain_of(state[("m.room.create", "")].sender)
                if origin == self.local:
                    raise unavailable("missing_create")
                if confirmed is None:
                    confirmed = await self._remote_scope(origin, room_id, requester)
                    if confirmed is None:
                        raise unavailable("remote_timeout")
                roots.add(confirmed)
                continue
            domain = domain_of(create.sender)
            is_space = create.content.get("type") == "m.space"
            if rid != room_id and not is_space:
                raise unavailable("non_space_parent")
            company_root = await self.root(domain) if is_space else None
            if rid == company_root:
                roots.add(rid)
                continue
            parents = await self.api.run_db_interaction(
                "company_scope_parents", _parents_txn, rid,
            )
            parents.update(
                key for (kind, key), event in events.items()
                if kind == "m.space.parent" and _linked(event.content)
            )
            if not parents and domain != self.local and not from_origin:
                # У HS гостя может не быть состояния родителя. О фактической
                # привязке спрашиваем только подписанного участника федерации.
                remote = await self._remote_scope(domain, rid, requester)
                if remote is not None:
                    roots.add(remote)
                    continue
            if not parents and company_root is not None:
                # Для удалённого пространства решение принимает его сервер.
                if domain == self.local and await self.api.run_db_interaction(
                    "company_independent_space", _independent_space_txn, rid, create.sender,
                ) is True:
                    roots.add(rid)
                    continue
                # Несогласованный корень (например, сосед ещё не обновлён)
                # не превращает рабочие чаты в личные.
                raise unavailable("parent_unresolved")
            for parent in parents:
                pending.append((parent, None, trail | {rid}))
        if len(roots) > 1:
            raise forbidden()
        return next(iter(roots), None)

    async def _fetch_policy(self, room_id, domain, joined=frozenset(), pending=frozenset()):
        if not self.registry_url or not self.secret:
            raise unavailable("registry_unavailable")
        try:
            payload = await self.module._http_get_json(
                self.registry_url + "/registry/v1/company-policy?space_id=" + quote(room_id, safe=""),
                {"X-Registry-Secret": self.secret},
            )
        except Exception as exc:
            raise unavailable("registry_unavailable") from exc
        directory = parse_registry(payload, room_id, domain, joined, self.module.deny_list)
        if not pending:
            return directory
        return Directory(
            directory.members,
            directory.agents,
            directory.registered,
            directory.denied,
            frozenset(u for u in pending if directory.human(u)),
        )

    async def directory(self, room_id, requester):
        check_id(room_id)
        joined = frozenset(await self.api._store.get_users_in_room(room_id))
        if requester not in joined:
            raise forbidden()
        state = await self._state(room_id)
        create = state.get(("m.room.create", ""))
        if not create or create.content.get("type") != "m.space":
            raise forbidden()
        domain = domain_of(create.sender)
        if room_id != await self.resolve(room_id, requester, state):
            raise forbidden()
        get_invited = getattr(self.api._store, "get_invited_users_in_room", None)
        pending = frozenset(await get_invited(room_id)) if callable(get_invited) else frozenset()
        return await self._fetch_policy(room_id, domain, joined, pending)

    async def _creation_root(self, sender, config):
        parents = {
            e.get("state_key") for e in config.get("initial_state") or ()
            if e.get("type") == "m.space.parent" and _linked(e.get("content") or {})
        }
        if parents:
            if len(parents) > 64:
                raise forbidden()
            roots = set()
            for parent in parents:
                state = await self._state(parent)
                create = state.get(("m.room.create", ""))
                if not create or create.content.get("type") != "m.space":
                    raise forbidden()
                root = await self.resolve(parent, sender, state)
                if root:
                    roots.add(root)
            if len(roots) > 1:
                raise forbidden()
            return next(iter(roots), None)

        # single_space_guard автоматически добавляет только чаты создателей
        # с правом размещения. Личные диалоги и группы без права остаются личными.
        if not self.module._is_company:
            return None
        from ..single_space_guard import _room_creators
        from ..single_space_guard._guard import (
            creation_kind, is_auto_add_candidate, is_dm_creation, may_create_in_company,
        )

        content = config.get("creation_content") or {}
        if not is_auto_add_candidate(
            room_type=content.get("type"), is_direct=is_dm_creation(config),
            has_space_parent=False, is_local=self.api.is_mine(sender),
        ):
            return None
        root = await self.module.company_root()
        if not root:
            return None
        state = await self.api.get_room_state(
            root, [("m.room.create", ""), ("m.room.power_levels", "")],
        )
        power = state.get(("m.room.power_levels", ""))
        if may_create_in_company(
            power.content if power else {}, sender, creation_kind(content),
            _room_creators(state.get(("m.room.create", ""))),
        ):
            return root
        return None

    async def check_initial_invites(self, requester, config, is_requester_admin):
        """Проверяем весь список до записи комнаты. Итоговый invite проверяется повторно."""
        targets = config.get("invite")
        if not targets:
            return
        sender = requester.user.to_string()
        root = await self._creation_root(sender, config)
        if not root:
            return
        directory = await self.directory(root, sender)
        power = config.get("power_level_content_override") or {}
        for target in targets:
            if target in directory.agents:
                level = power.get("users", {}).get(target, power.get("users_default", 0))
                if type(level) is int and level == 0:
                    continue
            elif directory.human(target):
                continue
            raise forbidden()

    async def allow_invite(self, event, state):
        root = await self.resolve(event.room_id, event.sender, state)
        if root is None:
            return True
        target = event.state_key
        if root == event.room_id:
            directory = await self.directory(root, event.sender)
            member_ev = state.get(("m.room.member", target))
            membership = (member_ev.content or {}).get("membership") if member_ev else None
            if membership in _ACTIVE_MEMBERSHIPS:
                return False
            return (
                directory.human(target)
                and target not in directory.members
                and target not in directory.pending
            )
        try:
            directory = await self.directory(root, event.sender)
        except SynapseError as exc:
            if exc.code != 403 or not has_room_manager_power(state, event.sender):
                raise
            create = state.get(("m.room.create", ""))
            origin = domain_of(create.sender) if create else ""
            company_domain = domain_of(root) or origin
            cross_company = bool(company_domain) and company_domain != domain_of(event.sender)
            if not cross_company and target != _SYSTEM_LIZA:
                raise
            if not has_user_level(state, target):
                return False
            policy = await self._fetch_policy(root, company_domain)
            return target in policy.agents
        if target in directory.agents:
            return has_user_level(state, target)
        # Членство адресата ограничивает выдачу каталога. Для приглашения
        # человека по известному MXID право отправителя проверяет сам Matrix.
        return directory.human(target)
