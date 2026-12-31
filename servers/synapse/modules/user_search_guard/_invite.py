"""Единая проверка назначения, адресата и прав для выдачи и записи приглашений."""

import json
from dataclasses import dataclass

from synapse.api.errors import SynapseError
from synapse.event_auth import get_named_level, get_user_power_level
from synapse.storage.invite_rule import InviteRule
from synapse.types import UserID, contains_invalid_mxid_characters
from synapse_modules.single_space_guard._guard import creation_kind

from ._company import domain_of
from ._scope import (
    _MXID,
    _NATIVE,
    BOT_DOMAIN,
    Directory,
    check_id,
    forbidden,
    has_room_manager_power,
    has_user_level,
    unavailable,
)

_DIRECT = "io.liza.direct_to"
_PERSONAL_SERVER = "user.liza.ru"
_LIZA = "@liza:" + BOT_DOMAIN
_PUBLIC = ("public", "knock", "knock_restricted")
_MEMBERSHIP = ("join", "invite", "knock", "ban")
_ROOM_EVENTS = (
    ("m.room.create", ""), ("m.space.parent", None), ("m.room.name", ""),
    ("m.room.power_levels", ""), ("m.room.join_rules", ""), ("m.room.tombstone", ""),
    ("com.liza.miniapp.config", ""),
)


def _valid(uid):
    return (
        isinstance(uid, str) and len(uid.encode()) <= 255
        and bool(_MXID.fullmatch(uid)) and UserID.is_valid_strict(uid)
    )


def _get(state, kind, key=""):
    event = state.get((kind, key))
    return event.content if event else {}


def _membership(state, uid):
    status = _get(state, "m.room.member", uid).get("membership")
    return status if status in _MEMBERSHIP else None


def _can_invite(state, uid):
    if not uid or _membership(state, uid) != "join":
        return False
    # Те же правила Matrix, включая creators v12 и порог из конкретной комнаты.
    try:
        return get_user_power_level(uid, state) >= get_named_level(state, "invite", 0)
    except (TypeError, ValueError, KeyError):
        return False


def _name(state):
    name = _get(state, "m.room.name").get("name")
    return name.strip() if isinstance(name, str) and name.strip() else None


def _bot(uid):
    return domain_of(uid) == BOT_DOMAIN or uid in _NATIVE


def _work_to_personal(creator, peer):
    return (
        domain_of(peer) == _PERSONAL_SERVER
        and domain_of(creator) not in (_PERSONAL_SERVER, BOT_DOMAIN)
        and not _bot(creator)
    )


def _direct_pair(creator, peer, *, marked=False):
    if not _valid(peer) or peer == creator:
        return None
    if (domain_of(peer) != domain_of(creator) and not (_bot(peer) or _bot(creator))
            and not (marked and _work_to_personal(creator, peer))):
        return None
    return frozenset((creator, peer))


def _legacy_peer_txn(txn, room, creator):
    # m.direct — изменяемые данные клиента. Для старого диалога нужна
    # исходная пара в истории комнаты и первое приглашение от создателя.
    txn.execute(
        """
        SELECT DISTINCT user_id FROM room_memberships
        WHERE room_id = ? AND user_id <> ? LIMIT 2
        """,
        (room, creator),
    )
    peers = list(txn)
    if len(peers) != 1:
        return None
    peer = peers[0][0]
    txn.execute(
        """
        SELECT j.json FROM room_memberships m
        JOIN events e ON e.event_id = m.event_id
        JOIN event_json j ON j.event_id = m.event_id
        WHERE m.room_id = ? AND m.user_id = ? AND m.sender = ? AND m.membership = 'invite'
        ORDER BY e.stream_ordering LIMIT 1
        """,
        (room, peer, creator),
    )
    row = txn.fetchone()
    if row and json.loads(row[0]).get("content", {}).get("is_direct") is True:
        return peer
    return None


def _active(user):
    return bool(user and user.approved and not (
        user.is_deactivated or user.locked or user.suspended or user.is_guest
    ))


def _not_found():
    return SynapseError(404, "Room not found", errcode="M_NOT_FOUND")


@dataclass(frozen=True)
class Placement:
    space_id: str | None = None
    company_name: str | None = None
    company_domain: str | None = None
    banned: bool = False
    inviter_banned: bool = False

    def public(self):
        return {
            "space_id": self.space_id,
            "company_name": self.company_name,
            "company_domain": self.company_domain,
        }

    @classmethod
    def from_remote(cls, data):
        if not {"space_id", "company_name", "company_domain", "banned"} <= data.keys():
            raise unavailable("incomplete_placement")
        root, name, domain = data["space_id"], data["company_name"], data["company_domain"]
        if root is not None:
            try:
                check_id(root)
            except SynapseError as exc:
                raise unavailable("invalid_placement") from exc
            if not all(isinstance(s, str) and s.strip() for s in (name, domain)):
                raise unavailable("invalid_placement")
        elif name is not None or domain is not None:
            raise unavailable("invalid_placement")
        if type(data["banned"]) is not bool or type(data.get("inviter_banned")) is not bool:
            raise unavailable("invalid_placement")
        return cls(root, name, domain, data["banned"], data["inviter_banned"])


class InvitePolicy:
    def __init__(self, module):
        self.module = module
        self.api = module._api
        self.store = self.api._store
        self.scope = module.scope
        self.local = self.scope.local

    async def _remote(self, domain, action, **args):
        if domain == self.local or domain not in self.module._federation_whitelist():
            raise forbidden()
        return await self.module._fed_client.invite_query(domain, action, **args)

    async def registration_context(self):
        config = self.api._hs.config
        auto = config.auto_accept_invites
        return {
            "account_type": "company" if self.module._is_company else "personal",
            "space_id": await self.scope.root(self.local),
            "auto_join": bool(config.registration.auto_join_rooms or (
                auto.enabled and not auto.accept_invites_only_for_direct_messages
            )),
        }

    async def _company(self, root, target=None, *, inviter=None, need_name=True):
        if root is None:
            return Placement()
        if await self.store.is_partial_state_room(root):
            raise unavailable("partial_root")
        keys = [("m.room.create", ""), ("m.room.name", ""), ("m.room.tombstone", "")]
        keys.extend(("m.room.member", user) for user in (target, inviter) if user)
        state = await self.api.get_room_state(root, keys)
        create = state.get(("m.room.create", ""))
        if (not create or create.content.get("type") != "m.space"
                or ("m.room.tombstone", "") in state or await self.store.is_room_blocked(root)):
            raise unavailable("missing_root")
        if need_name and not _name(state):
            raise unavailable("missing_company_name")
        return Placement(
            root, _name(state), domain_of(create.sender),
            bool(target and _membership(state, target) == "ban"),
            bool(inviter and _membership(state, inviter) == "ban"),
        )

    async def _home(self, user):
        domain = domain_of(user)
        if domain == self.local:
            return await self._company(await self.scope.root(domain))
        home = Placement.from_remote(await self._remote(domain, "home"))
        if home.space_id and home.company_domain != domain:
            raise unavailable("foreign_home")
        return home

    async def _state(self, room, *users):
        check_id(room)
        if await self.store.is_partial_state_room(room):
            raise unavailable("partial_state")
        keys = [*_ROOM_EVENTS, *(("m.room.member", u) for u in users if u)]
        state = await self.api.get_room_state(room, keys)
        if (("m.room.create", "") not in state or ("m.room.tombstone", "") in state
                or await self.store.is_room_blocked(room)):
            raise _not_found()
        return state

    async def _placement(self, room, actor, state, target=None, *, origin=False, need_name=True):
        create = state.get(("m.room.create", ""))
        if not create:
            raise unavailable("missing_create")
        if ("m.room.tombstone", "") in state or await self.store.is_room_blocked(room):
            raise forbidden()
        server = domain_of(create.sender)
        # На сервере гостя может быть только сам чат, без m.space.child и
        # состояния закрытого родителя. О его связи знает хостящий сервер.
        if server != self.local and not origin:
            if await self.store.is_partial_state_room(room):
                raise unavailable("partial_state")
            result = await self._remote(
                server, "placement", room_id=room, user_id=target or "", inviter=actor or "",
            )
            if (result.get("room_id") != room or result.get("user_id") != (target or "")
                    or result.get("inviter") != (actor or "")):
                raise unavailable("placement_mismatch")
            return Placement.from_remote(result)
        root = await self.scope.resolve(room, actor, state, from_origin=origin)
        return await self._company(root, target, inviter=actor, need_name=need_name)

    async def _local_account(self, uid, actor):
        if not _valid(uid) or domain_of(uid) != self.local:
            return None
        if not _active(await self.api.get_userinfo_by_id(uid)):
            return None
        if actor is None:
            return {"user_id": uid}
        if (self.module.is_hidden(uid, actor) or actor in await self.store.ignored_users(uid)
                or (await self.store.get_invite_config_for_user(uid)).get_invite_rule(actor)
                == InviteRule.BLOCK):
            return None
        profile = await self.api.get_profile_for_user(UserID.from_string(uid).localpart)
        # Только для разрешённого точного адреса. Базовую компанию знает
        # домашний сервер получателя, даже если его приглашают в другой чат.
        home = await self._company(await self.scope.root(self.local), need_name=False)
        if home.space_id and home.company_domain != self.local:
            raise unavailable("foreign_home")
        return {
            "user_id": uid,
            "display_name": profile.display_name,
            "avatar_url": profile.avatar_url,
            "homeserver": self.local,
            "account_type": "company" if home.space_id else "personal",
            "account_company_name": home.company_name,
        }

    async def _account(self, uid, actor=None):
        if not _valid(uid):
            return None
        domain = domain_of(uid)
        if actor and (self.module.is_hidden(uid, actor)
                      or uid in await self.store.ignored_users(actor)):
            return None
        if domain == self.local:
            return await self._local_account(uid, actor)
        if domain not in self.module._federation_whitelist():
            return None
        result = await self._remote(domain, "account", user_id=uid, searcher=actor or "")
        profile = result.get("account")
        if not isinstance(profile, dict) or profile.get("user_id") != uid:
            return None
        if actor is None:
            return {"user_id": uid}
        company = profile.get("account_company_name")
        if (profile.get("homeserver") != domain
                or (company is not None and (
                    profile.get("account_type") != "company"
                    or not isinstance(company, str) or not company.strip()
                ))
                or profile.get("account_type") not in ("personal", "company")
                or any(not isinstance(profile.get(k), (str, type(None)))
                       for k in ("display_name", "avatar_url"))):
            return None
        return {key: profile.get(key) for key in (
            "user_id", "display_name", "avatar_url", "homeserver", "account_type", "account_company_name",
        )}

    async def direct_target(self, actor, address):
        """Одно направление и один адрес. Не запрашиваем чужие справочники."""
        if not address or not self.module._is_company or not self.api.is_mine(actor):
            return None
        target = address if address.startswith("@") else "@" + address
        people = Directory(frozenset(), frozenset(), frozenset(), self.module.deny_list)
        if (not _valid(target) or not _work_to_personal(actor, target)
                or contains_invalid_mxid_characters(UserID.from_string(target).localpart)
                or not people.human(target) or not people.human(actor)
                or not _active(await self.api.get_userinfo_by_id(actor))
                or not await self.scope.root(self.local)):
            return None
        profile = await self._account(target, actor)
        return profile if profile and profile["account_type"] == "personal" else None

    async def _can_receive(self, room, inviter, user):
        if self.api.is_mine(inviter) or self.api.is_mine(user):
            return bool(await self._account(user, inviter))
        # Ссылка создана через представителя на сервере чата. Два чужих
        # домена: только сервер автора может говорить от его имени.
        reply = await self._remote(
            domain_of(inviter), "eligibility", room_id=room, inviter=inviter, user_id=user,
        )
        if (reply.get("room_id") != room or reply.get("inviter") != inviter
                or reply.get("user_id") != user or type(reply.get("allowed")) is not bool):
            raise unavailable("eligibility_mismatch")
        return reply["allowed"]

    async def _profile(self, placement, actor, target, state, directory=None):
        if (not _valid(target) or _bot(target) or placement.banned or placement.inviter_banned
                or _membership(state, target) == "ban"):
            return None
        if placement.space_id:
            directory = directory or await self.scope._fetch_policy(
                placement.space_id, placement.company_domain,
            )
        else:
            directory = Directory(frozenset(), frozenset(), frozenset(), self.module.deny_list)
            # Для личной группы не отправляем введённый адрес на сервер компании.
            if domain_of(target) != self.local:
                if domain_of(target) not in self.module._federation_whitelist():
                    return None
                if await self.scope.root(domain_of(target)) is not None:
                    return None
            elif self.module._is_company:
                return None
        if not directory.human(target):
            return None
        profile = await self._account(target, actor)
        if not profile or (placement.space_id is None and profile["account_type"] != "personal"):
            return None
        return {
            **profile, "membership": _membership(state, target),
            "external": bool(placement.space_id and domain_of(target) != placement.company_domain),
        }

    async def _target_result(self, room, actor, target, state, placement, allowed):
        home = await self.scope.root(self.local)
        allowed = allowed and not placement.inviter_banned
        can_search = (
            home is None if placement.space_id is None else (
                placement.company_domain == self.local and
                actor in await self.store.get_users_in_room(placement.space_id)
            )
        )
        result = {
            "room_id": room, **placement.public(),
            "account_space_id": home,
            "requester_type": "company" if home else "personal",
            "can_invite": allowed,
            "can_search_people": allowed and can_search, "results": [],
        }
        if target and allowed:
            profile = await self._profile(placement, actor, target, state)
            if profile:
                if profile["membership"] == "knock" and has_room_manager_power(state, actor):
                    profile["knock_event_id"] = state[("m.room.member", target)].event_id
                result["results"].append(profile)
        return result

    async def invite_target(self, room, actor, target=None):
        state = await self._state(room, actor, target if _valid(target) else None)
        if _membership(state, actor) != "join":
            raise forbidden()
        allowed = _can_invite(state, actor) and _active(await self.api.get_userinfo_by_id(actor))
        placement = await self._placement(room, actor, state, target if allowed and _valid(target) else None)
        if not placement.space_id and await self._direct(room, state):
            allowed = False
        return await self._target_result(room, actor, target, state, placement, allowed)

    async def creation_target(self, actor, target, parent, kind):
        if kind not in ("chat", "channel"):
            raise SynapseError(400, "Invalid room type", errcode="M_INVALID_PARAM")
        config = {"creation_content": {"com.liza.chat.type": kind}}
        if parent is not None:
            check_id(parent)
            config["initial_state"] = [
                {"type": "m.space.parent", "state_key": parent, "content": {"via": [self.local]}},
            ]
        root = await self.scope.creation_root(actor, config)
        placement = await self._company(root, target if _valid(target) else None, inviter=actor)
        return await self._target_result(None, actor, target, {}, placement, True)

    async def check_threepid(self, medium, address, state):
        # Внешний идентификатор без подтверждённого MXID не определяет
        # базовый сервер адресата. Поиск по телефону проходит через auth-proxy.
        return False

    async def check_initial_invites(self, requester, config, is_requester_admin):
        sender = requester.user.to_string()
        targets = config.get("invite") or []
        content = config.setdefault("creation_content", {})
        # Клиент не может назначить комнате исключение через creation_content.
        content.pop(_DIRECT, None)
        if config.get("invite_3pid") or any(
            e.get("type") == "m.room.member" and (e.get("content") or {}).get("membership")
            in ("invite", "join", "knock") for e in config.get("initial_state") or ()
        ):
            raise forbidden()
        if not targets:
            return
        if not isinstance(targets, list) or not all(_valid(t) for t in targets):
            raise forbidden()
        if (len(set(targets)) != len(targets) or sender in targets
                or not _active(await self.api.get_userinfo_by_id(sender))):
            raise forbidden()

        root = await self.scope.creation_root(sender, config)
        # Между сотрудниками диалог не является группой. Признак
        # закреплён в неизменяемом create и относится только к этой паре.
        if (not root and config.get("is_direct") is True and len(targets) == 1
                and _direct_pair(sender, targets[0], marked=True) and not config.get("name")
                and not content.get("type") and config.get("visibility") != "public"
                and config.get("preset") != "public_chat"
                and not any(e.get("type") == "m.room.join_rules"
                            and (e.get("content") or {}).get("join_rule") != "invite"
                            for e in config.get("initial_state") or ())):
            if _work_to_personal(sender, targets[0]):
                if not await self.direct_target(sender, targets[0]):
                    raise forbidden()
            elif not (_bot(targets[0]) or _bot(sender)) and not await self._account(targets[0], sender):
                raise forbidden()
            content[_DIRECT] = targets[0]
            return

        # Неподходящий межсерверный диалог не должен стать личной группой.
        if (not root and config.get("is_direct") and any(
                domain_of(t) != self.local and not _bot(t) for t in targets)):
            raise forbidden()
        directory = await self.scope.directory(root, sender) if root else None
        power = config.get("power_level_content_override") or {}
        for target in targets:
            if directory and target in directory.agents:
                level = power.get("users", {}).get(target, power.get("users_default", 0))
                if type(level) is int and level == 0:
                    continue
                raise forbidden()
            if root is None and _bot(target):
                continue
            placement = await self._company(root, target, inviter=sender, need_name=False)
            if not await self._profile(placement, sender, target, {}, directory):
                raise forbidden()

        if root and not any(e.get("type") == "m.space.parent" for e in config.get("initial_state") or ()):
            # Автопривязка через m.space.child выполняется в фоне и может
            # прийти позже первого invite. Сохраняем подтверждённую связь
            # в состоянии новой комнаты до приглашений. При повторной
            # проверке resolve также проверит право автора размещать чат.
            config.setdefault("initial_state", []).append({
                "type": "m.space.parent", "state_key": root,
                "content": {"via": [self.local]},
            })

    async def _direct(self, room, state):
        create = state.get(("m.room.create", ""))
        if not create:
            return None
        peer = create.content.get(_DIRECT)
        if peer:
            return _direct_pair(create.sender, peer, marked=True)
        if (_name(state) or create.content.get("type") or create.content.get("com.liza.chat.type")
                or _get(state, "m.room.join_rules").get("join_rule", "invite") != "invite"):
            return None
        peer = await self.api.run_db_interaction(
            "liza_original_direct_peer", _legacy_peer_txn, room, create.sender,
        )
        return _direct_pair(create.sender, peer)

    async def allow_invite(self, event, state):
        actor, target, room = event.sender, event.state_key, event.room_id
        # A normal invite permission alone is not permission to review knocks.
        # Dedicated bots retain their existing permission checks.
        if (_membership(state, target) == "knock" and not _bot(actor)
                and not has_room_manager_power(state, actor)):
            return False
        if (not _valid(target) or not _can_invite(state, actor)
                or _membership(state, target) in ("invite", "join", "ban")
                or not _active(await self.api.get_userinfo_by_id(actor))):
            return False
        if _get(state, "m.room.create").get(_DIRECT):
            pair = await self._direct(room, state)
            if not pair or target not in pair or actor not in pair:
                return False
            create = state["m.room.create", ""]
            if _work_to_personal(create.sender, create.content[_DIRECT]):
                return actor == create.sender and bool(await self.direct_target(actor, target))
        placement = await self._placement(room, actor, state, target, need_name=False)
        if placement.inviter_banned:
            return False
        root = placement.space_id
        if root is None:
            pair = await self._direct(room, state)
            if pair:
                return actor in pair and target in pair and (
                    _bot(target) or _bot(actor) or bool(await self._account(target, actor))
                )
            if _bot(target):
                return True
            return bool(await self._profile(placement, actor, target, state))
        if root == room:
            directory = await self.scope.directory(root, actor)
            if target in directory.members or target in directory.pending:
                return False
        else:
            # Доступ к справочнику здесь не нужен. Гостю достаточно права
            # приглашать в чате, проверенного выше по текущему состоянию.
            joined = frozenset(await self.store.get_users_in_room(root))
            directory = await self.scope._fetch_policy(root, placement.company_domain, joined)
            if target in directory.agents:
                if actor not in joined and (
                    not has_room_manager_power(state, actor)
                    or (placement.company_domain == domain_of(actor) and target != _LIZA)
                ):
                    return False
                return has_user_level(state, target)
        return bool(await self._profile(placement, actor, target, state, directory))

    async def allow_entry(self, event, state):
        user, room = event.state_key, event.room_id
        status = _membership(state, user)
        if status == "join":
            # Обновление профиля уже вступившего участника.
            return True
        if status == "ban":
            return False
        create = state.get(("m.room.create", ""))
        if not create:
            raise unavailable("missing_create")
        if user == create.sender and len(state) == 1 and event.content.get("membership") == "join":
            return True
        if create.content.get(_DIRECT):
            pair = await self._direct(room, state)
            if not pair or user not in pair:
                return False
        if _bot(user):
            return True
        placement = await self._placement(room, user, state, user, need_name=False)
        if placement.space_id:
            return not placement.banned
        pair = await self._direct(room, state)
        if pair:
            return user in pair
        return await self.scope.root(domain_of(user)) is None

    async def context(self, room, inviter, user=None, *, preview=False):
        if (not preview and not _valid(inviter)) or (user is not None and not _valid(user)):
            raise SynapseError(400, "Invalid account", errcode="M_INVALID_PARAM")
        state = await self._state(room, inviter, user)
        create = _get(state, "m.room.create")
        rule = _get(state, "m.room.join_rules").get("join_rule", "invite")
        membership = _membership(state, user)
        if preview:
            if membership not in ("join", "invite", "knock") and rule not in _PUBLIC:
                raise forbidden()
            if membership == "invite":
                inviter = state[("m.room.member", user)].sender
                state.update(await self.api.get_room_state(room, [("m.room.member", inviter)]))
        placement = await self._placement(room, inviter or user, state, user)
        pair = None if placement.space_id else await self._direct(room, state)
        home = await self._home(user) if user else None
        account_type = ("company" if home.space_id else "personal") if home else None
        can_join = membership != "ban" and not placement.banned
        if can_join and user and membership != "join":
            if pair:
                can_join = user in pair
            elif home.space_id and not placement.space_id:
                can_join = False
        if can_join and user and inviter and membership != "join":
            can_join = await self._can_receive(room, inviter, user)
        allowed = (not placement.inviter_banned and _can_invite(state, inviter)
                   and bool(await self._account(inviter)))
        miniapp = _get(state, "com.liza.miniapp.config")
        return {
            "room_id": room, **placement.public(),
            "room_name": _name(state), "room_type": create.get("type"),
            "is_channel": creation_kind(create) == "channel",
            "is_direct": bool(pair),
            "is_miniapp": bool(miniapp.get("app_url")),
            "join_rule": rule, "can_invite": allowed,
            "can_manage_approval": bool(allowed and has_room_manager_power(state, inviter)),
            "inviter_name": _get(state, "m.room.member", inviter).get("displayname"),
            "membership": membership, "member": membership == "join",
            "account_type": account_type, "requester_type": account_type,
            "account_mxid": user,
            "account_space_id": home.space_id if home else None,
            "account_company_name": home.company_name if home else None,
            "can_join": can_join,
        }

    async def preview(self, room, user, via):
        check_id(room)
        if await self.store.get_local_users_in_room(room):
            return await self.context(room, None, user, preview=True)
        # При первой федеративной доставке локально есть лишь outlier invite.
        # Нельзя определять по нему компанию, роль или текущее право войти.
        membership, event_id = await self.store.get_local_current_membership_for_user_in_room(
            user, room,
        )
        if membership == "invite" and event_id:
            event = await self.store.get_event(event_id, check_room_id=room)
            server = domain_of(event.sender)
        else:
            server = via or domain_of(room)
        if not server:
            raise unavailable("missing_origin")
        if server == self.local:
            raise _not_found()
        payload = await self._remote(server, "preview", room_id=room, searcher=user)
        data = payload.get("context")
        if not isinstance(data, dict) or data.get("room_id") != room or data.get("account_mxid") != user:
            raise unavailable("preview_mismatch")
        if (not {"company_name", "room_name", "space_id", "room_type", "join_rule", "is_direct",
                 "membership", "is_channel", "member", "account_company_name", "account_space_id",
                 "company_domain"} <= data.keys()
                or type(data.get("can_join")) is not bool
                or data.get("account_space_id") != await self.scope.root(self.local)
                or data.get("requester_type") != ("company" if self.module._is_company else "personal")
                or (data["space_id"] is not None and not data["company_name"])):
            raise unavailable("preview_invalid")
        return data

    async def federation_query(self, action, origin, query):
        def arg(key):
            values = query.get(key, [b""])
            if len(values) != 1:
                raise forbidden()
            try:
                return values[0].decode("utf-8")
            except UnicodeError as exc:
                raise forbidden() from exc

        actor = arg(b"searcher")
        if actor and (not _valid(actor) or domain_of(actor) != origin):
            raise forbidden()
        if action == "home":
            return vars(await self._company(await self.scope.root(self.local)))
        target = arg(b"user_id")
        if action == "account":
            if (not self.module.share_users_over_federation
                    and origin not in self.module.exact_invite_origins):
                return {"account": None}
            return {"account": await self._local_account(target, actor or None)}
        room = arg(b"room_id")
        check_id(room)
        if action in ("placement", "eligibility"):
            if origin not in await self.store.get_current_hosts_in_room(room):
                raise forbidden()
            inviter = arg(b"inviter")
            if (target and not _valid(target)) or (inviter and not _valid(inviter)):
                raise forbidden()
            if action == "eligibility":
                if not _valid(inviter) or not self.api.is_mine(inviter) or not target:
                    raise forbidden()
                state = await self._state(room, inviter)
                return {
                    "room_id": room, "user_id": target, "inviter": inviter,
                    "allowed": _can_invite(state, inviter) and bool(await self._account(target, inviter)),
                }
            state = await self._state(room)
            if not self.api.is_mine(state[("m.room.create", "")].sender):
                raise forbidden()
            placement = await self._placement(room, inviter or None, state, target or None, origin=True)
            return {"room_id": room, "user_id": target, "inviter": inviter, **vars(placement)}
        if action == "preview" and actor:
            return {"context": await self.context(room, None, actor, preview=True)}
        raise forbidden()
