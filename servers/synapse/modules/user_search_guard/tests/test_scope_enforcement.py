"""Проверки реального обработчика Synapse со стендами БД и реестра."""

import asyncio
import json
import sqlite3
from types import SimpleNamespace
from unittest.mock import AsyncMock

import pytest
from synapse.api.errors import AuthError, SynapseError
from synapse.api.room_versions import RoomVersions
from synapse.event_auth import check_state_dependent_auth_rules
from synapse.events import make_event_from_dict
from synapse_modules.user_search_guard import UserSearchGuardModule
from synapse_modules.user_search_guard._federation_servlet import (
    UserSearchPolicyFederationServlet,
)
from synapse_modules.user_search_guard._scope import (
    _independent_space_txn,
    _parents_txn,
    parse_registry,
)
from synapse_modules.user_search_guard.tests.test_module import (
    CONFIG,
    SingleSpaceGuardModule,
    _FakeApi,
)

HOST = "liza.cyber-agro.ru"
ROOT = "!root"
SUB = "!sub"
CHAT = "!chat"
PERSONAL = "!direct"
ME = "@anna:" + HOST
PEER = "@petr:elsewhere"
OUTSIDE = "@guest:elsewhere"
LOCAL_GUEST = "@guest:" + HOST
CUP = "@cup:" + HOST
AGENT = "@allowed:bots.liza.ru"
DISABLED = "@disabled:" + HOST
SERVICE = "@bot_father:" + HOST
REGISTRY = {
    "space_id": ROOT, "registered": [AGENT, DISABLED, SERVICE], "agents": [AGENT, SERVICE],
}
run = asyncio.run


def event(content, sender=ME, **kwargs):
    return SimpleNamespace(content=content, sender=sender, room_version=RoomVersions.V11, **kwargs)


def room(space=False, parent=None):
    state = {
        ("m.room.create", ""): event({"type": "m.space"} if space else {}),
        ("m.room.member", ME): event({"membership": "join", "displayname": "Анна"}),
        ("m.room.power_levels", ""): event({"users": {ME: 100}, "invite": 50}),
        ("m.room.name", ""): event({"name": "Компания" if space else "Проект"}),
    }
    if parent:
        state[("m.space.parent", parent)] = event({"via": [HOST]})
    return state


@pytest.fixture
def guard():
    api = _FakeApi(hostname=HOST, loaded=[(SingleSpaceGuardModule, {})], main_root=ROOT)
    module = UserSearchGuardModule(CONFIG, api)
    states = {ROOT: room(True), SUB: room(True, ROOT), CHAT: room(), PERSONAL: room()}
    joined = {ROOT: [ME, PEER, CUP, DISABLED, SERVICE], CHAT: [ME], SUB: [ME], PERSONAL: [ME]}

    async def interaction(desc, func, *args):
        if desc == "user_search_guard_main_root":
            return ROOT
        return {SUB} if args[0] == CHAT else set()

    api.run_db_interaction = interaction
    api.get_room_state = AsyncMock(side_effect=lambda rid, keys: states.get(rid, {}))
    api._store.get_users_in_room = AsyncMock(side_effect=lambda rid: joined.get(rid, []))
    api._store.is_partial_state_room = AsyncMock(return_value=False)
    api._store.is_room_blocked = AsyncMock(return_value=False)
    api._store.ignored_users = AsyncMock(return_value=set())
    api._store.get_invite_config_for_user = AsyncMock(return_value=SimpleNamespace(
        get_invite_rule=lambda actor: None,
    ))
    api.account_data_manager = SimpleNamespace(get_global=AsyncMock(return_value={}))
    api.get_userinfo_by_id = AsyncMock(return_value=SimpleNamespace(
        approved=True, is_deactivated=False, locked=False, suspended=False, is_guest=False,
    ))
    api.get_profile_for_user = AsyncMock(return_value=SimpleNamespace(display_name="Гость", avatar_url=None))
    api.http_client.get_json = AsyncMock(return_value=REGISTRY)
    module._fed_client.search = AsyncMock(return_value=[])
    module._federation_whitelist = lambda: ["elsewhere", "personal"]

    async def remote(domain, action, **args):
        if action == "account":
            return {"account": {
                "user_id": args["user_id"], "account_type": "personal" if domain == "personal" else "company",
                "homeserver": domain, "display_name": "Пётр", "avatar_url": None,
                "account_company_name": None if domain == "personal" else "Вторая",
            }}
        if action == "home":
            return {"space_id": "!else", "company_domain": domain, "company_name": "Вторая",
                    "banned": False, "inviter_banned": False}
        if action == "placement":
            return {**args, "space_id": ROOT, "company_domain": HOST, "company_name": "Компания",
                    "banned": False, "inviter_banned": False}
        raise AssertionError(action)

    module._fed_client.invite_query = AsyncMock(side_effect=remote)
    module._fed_client.company_scope = AsyncMock(
        side_effect=lambda domain: None if domain == "personal" else "!else",
    )
    return module, api, states, joined


def invite(guard, target, rid=CHAT, sender=ME):
    _, api, states, _ = guard
    check = api.third_party_rules["check_event_allowed"]
    return run(check(event({"membership": "invite"}, sender,
                           type="m.room.member", state_key=target, room_id=rid), states[rid]))[0]


def test_real_root_only_and_no_guests_even_when_privacy_disabled(guard):
    module, api, _, _ = guard
    for rid, user in [(SUB, ME), (CHAT, ME), (ROOT, OUTSIDE), (PERSONAL, ME)]:
        with pytest.raises(SynapseError) as err:
            run(module.scope.directory(rid, user))
        assert err.value.code == 403
    api.http_client.get_json.assert_not_called()
    directory = run(module.scope.directory(ROOT, ME))
    assert directory.members == {ME, PEER}
    assert directory.agents == {CUP, AGENT}
    assert run(module.scope.resolve(CHAT, ME)) == ROOT
    assert run(module.scope.resolve(PERSONAL, ME)) is None
    assert run(module.scope.resolve(ROOT, ME)) == ROOT
    with pytest.raises(SynapseError):
        run(module.scope.resolve(PERSONAL, OUTSIDE))


def test_legacy_space_is_its_own_directory_not_the_main_company(guard):
    module, api, states, joined = guard
    states[SUB] = room(True)
    states[CHAT] = room(parent=SUB)
    joined[SUB] = [ME, LOCAL_GUEST]
    original = api.run_db_interaction

    async def lookup(desc, func, *args):
        if func is _independent_space_txn:
            return args == (SUB, ME)
        return await original(desc, func, *args)

    api.run_db_interaction = lookup
    api.http_client.get_json.return_value = {**REGISTRY, "space_id": SUB}
    for rid in (SUB, CHAT):
        assert run(module.scope.resolve(rid, ME)) == SUB
    assert run(module.scope.resolve(ROOT, ME)) == ROOT
    assert run(module.scope.directory(SUB, ME)).members == {ME, LOCAL_GUEST}
    with pytest.raises(SynapseError) as err:
        run(module.scope.directory(SUB, PEER))
    assert err.value.code == 403
    assert invite(guard, PEER, SUB)
    assert not invite(guard, LOCAL_GUEST, SUB)
    assert invite(guard, LOCAL_GUEST)
    assert not invite(guard, DISABLED)
    assert not invite(guard, SERVICE)
    assert not invite(guard, AGENT, SUB)
    assert invite(guard, AGENT)
    assert invite(guard, OUTSIDE)
    with pytest.raises(SynapseError):
        run(module.scope.directory(CHAT, ME))
    req = SimpleNamespace(user=SimpleNamespace(to_string=lambda: ME))
    run(module.invites.check_initial_invites(req, {
        "invite": [LOCAL_GUEST],
        "initial_state": [{"type": "m.space.parent", "state_key": SUB,
                           "content": {"via": [HOST]}}],
    }, False))
    states[CHAT][("m.space.parent", ROOT)] = event({"via": [HOST]})
    with pytest.raises(SynapseError) as err:
        run(module.scope.resolve(CHAT, ME))
    assert err.value.code == 403


def test_only_confirmed_independent_spaces_without_parent_history():
    with sqlite3.connect(":memory:") as db:
        cur = db.cursor()
        cur.executescript("""
            CREATE TABLE rooms(room_id TEXT, creator TEXT);
            CREATE TABLE room_stats_state(room_id TEXT, room_type TEXT);
            CREATE TABLE state_events(room_id TEXT, type TEXT, state_key TEXT);
        """)
        for rid in (SUB, CHAT):
            cur.execute("INSERT INTO rooms VALUES(?, ?)", (rid, ME))
            cur.execute("INSERT INTO room_stats_state VALUES(?, ?)",
                        (rid, "m.space" if rid == SUB else None))
        assert _independent_space_txn(cur, SUB, ME)
        assert not _independent_space_txn(cur, SUB, OUTSIDE)
        assert not _independent_space_txn(cur, CHAT, ME)
        assert not _independent_space_txn(cur, "!unknown", ME)
        for row in [(SUB, "m.space.parent", ROOT), (ROOT, "m.space.child", SUB)]:
            cur.execute("INSERT INTO state_events VALUES(?, ?, ?)", row)
            assert not _independent_space_txn(cur, SUB, ME)
            cur.execute("DELETE FROM state_events")


def test_unconfirmed_detached_space_still_fails_closed(guard):
    module, api, states, _ = guard
    states[SUB] = room(True)
    api.run_db_interaction = AsyncMock(side_effect=[ROOT, set(), False])
    with pytest.raises(SynapseError) as err:
        run(module.scope.resolve(SUB, ME))
    assert err.value.code == 503
    api._store.is_partial_state_room.return_value = True
    with pytest.raises(SynapseError):
        run(module.scope.directory(SUB, ME))
    api.http_client.get_json.assert_not_called()


def test_scoped_search_reads_joined_profiles_before_limit_and_never_fans_out(guard):
    module, api, _, joined = guard
    profiles = {f"@ext{i}:elsewhere": SimpleNamespace(display_name="Пётр", avatar_url=None)
                for i in range(75)}
    profiles.update({u: SimpleNamespace(display_name="Пётр", avatar_url=None) for u in joined[ROOT]})
    api._store.get_users_in_room_with_profiles = AsyncMock(return_value=profiles)
    api._store.search_user_dir = AsyncMock(side_effect=AssertionError)
    assert [r["user_id"] for r in run(module.search("пёт", ME, space_id=ROOT))] == [ME]
    joined[ROOT].remove(PEER)
    assert [r["user_id"] for r in run(module.search("пёт", ME, space_id=ROOT))] == [ME]
    module._fed_client.search.assert_not_called()
    for bad in ["", " ", "group"]:
        with pytest.raises(SynapseError):
            run(module.search("пёт", ME, space_id=bad))
    with pytest.raises(SynapseError):
        run(module.search("пёт", ME, exclude_space_members=True))


def test_external_search_and_actual_root_invite_only_allow_external_people(guard):
    module, _, _, _ = guard
    ids = [OUTSIDE, ME, PEER, CUP, AGENT, DISABLED, SERVICE, "@unknown:bots.liza.ru"]
    module.search_local_users = AsyncMock(return_value=[{"user_id": u} for u in ids])
    assert run(module.search("user", ME, space_id=ROOT, exclude_space_members=True)) == []
    assert [u for u in ids if invite(guard, u, ROOT)] == [OUTSIDE]


def test_direct_human_invite_does_not_require_joining_company_or_open_directory(guard):
    module, _, states, joined = guard
    states[CHAT][("m.room.power_levels", "")] = event({"users": {ME: 100}})
    assert invite(guard, PEER)
    assert invite(guard, OUTSIDE)
    assert invite(guard, LOCAL_GUEST, SUB)
    assert not invite(guard, OUTSIDE, PERSONAL)
    joined[ROOT].remove(PEER)
    assert invite(guard, PEER)
    directory = run(module.scope.directory(ROOT, ME))
    assert not directory.members.intersection({OUTSIDE, LOCAL_GUEST, PEER})
    with pytest.raises(SynapseError) as err:
        run(module.scope.directory(ROOT, OUTSIDE))
    assert err.value.code == 403


@pytest.mark.parametrize("level", [0, 50, 100])
def test_inviting_a_human_still_requires_matrix_invite_power(guard, level):
    _, api, states, _ = guard

    def state_event(kind, key, content):
        return make_event_from_dict({
            "room_id": CHAT, "type": kind, "sender": ME, "state_key": key,
            "content": content, "auth_events": [], "prev_events": [],
        }, room_version=RoomVersions.V11)

    state = [
        state_event("m.room.create", "", {"room_version": "11"}),
        state_event("m.room.member", ME, {"membership": "join"}),
        state_event("m.room.power_levels", "", {"invite": 50, "users": {ME: level}}),
    ]
    states[CHAT] = {(e.type, e.state_key): e for e in state}
    request = state_event("m.room.member", OUTSIDE, {"membership": "invite"})
    # Повторная проверка в колбэке совпадает с правилами самого Matrix.
    check = api.third_party_rules["check_event_allowed"]
    assert run(check(request, states[CHAT])) == (level >= 50, None)
    if level >= 50:
        check_state_dependent_auth_rules(request, state)
    else:
        with pytest.raises(AuthError) as err:
            check_state_dependent_auth_rules(request, state)
        assert err.value.code == 403


def test_direct_invite_still_enforces_agent_policy_even_for_admin(guard):
    _, _, states, joined = guard
    states[CHAT][("m.room.power_levels", "")] = event({"users": {ME: 100}})
    assert invite(guard, AGENT) and invite(guard, CUP)
    for target in [SERVICE, DISABLED, "@unknown:bots.liza.ru", "@incomplete"]:
        assert not invite(guard, target)
    joined[ROOT].remove(ME)
    assert not invite(guard, AGENT)


def test_initial_invites_checked_as_a_batch_before_writing_a_room(guard):
    _, api, _, _ = guard
    callback = api.third_party_rules["on_create_room"]
    requester = SimpleNamespace(user=SimpleNamespace(to_string=lambda: ME))
    parent = {"type": "m.space.parent", "state_key": SUB, "content": {"via": [HOST]}}
    config = {"invite": [PEER, OUTSIDE, AGENT], "initial_state": [parent]}
    run(callback(requester, config, False))
    for bad in [
        dict(config, invite=[PEER, OUTSIDE, SERVICE]),
        dict(config, invite=[OUTSIDE, "@unknown:bots.liza.ru"]),
        dict(config, invite=[DISABLED]),
        dict(config, power_level_content_override={"users": {AGENT: 50}}),
    ]:
        with pytest.raises(SynapseError) as err:
            run(callback(requester, bad, True))
        assert err.value.code == 403
    api.http_client.get_json.side_effect = TimeoutError
    with pytest.raises(SynapseError) as err:
        run(callback(requester, config, False))
    assert err.value.code == 503


def test_initial_invite_respects_automatic_placement_and_personal_groups(guard):
    _, api, states, _ = guard
    callback = api.third_party_rules["on_create_room"]
    requester = SimpleNamespace(user=SimpleNamespace(to_string=lambda: ME))
    states[ROOT][("m.room.power_levels", "")] = event({
        "users": {ME: 50}, "events": {"com.liza.space.create_channel": 100},
    })
    config = {"invite": [OUTSIDE]}
    with pytest.raises(SynapseError):
        run(callback(requester, dict(config, is_direct=True), False))
    with pytest.raises(SynapseError):
        run(callback(requester, dict(config, creation_content={"com.liza.chat.type": "channel"}), False))
    run(callback(requester, {"invite": []}, False))
    api.http_client.get_json.assert_not_called()
    run(callback(requester, config, False))
    with pytest.raises(SynapseError) as err:
        run(callback(requester, {"invite": [OUTSIDE, DISABLED]}, False))
    assert err.value.code == 403


def test_reinvited_agent_requires_effective_zero(guard):
    _, _, states, _ = guard
    for content in ({"users": {AGENT: 50}}, {"users_default": 10}, {"users": {AGENT: "bad"}}):
        states[CHAT][("m.room.power_levels", "")] = event(content)
        assert not invite(guard, AGENT)
    states[CHAT][("m.room.power_levels", "")] = event({"users_default": 50, "users": {AGENT: 0}})
    assert invite(guard, AGENT)


def test_registered_disable_overrides_even_native_integration(guard):
    payload = dict(REGISTRY, registered=REGISTRY["registered"] + [CUP])
    assert CUP not in parse_registry(payload, ROOT, HOST, {CUP}, frozenset()).agents
    assert CUP not in parse_registry(REGISTRY, ROOT, "other", {CUP}, frozenset()).agents


def test_unavailable_registry_partial_state_and_cycles_do_not_widen_scope(guard):
    module, api, states, _ = guard
    for payload in [None, {}, dict(REGISTRY, space_id=SUB), dict(REGISTRY, agents=[OUTSIDE])]:
        api.http_client.get_json.return_value = payload
        with pytest.raises(SynapseError) as err:
            run(module.scope.directory(ROOT, ME))
        assert err.value.code == 503
        with pytest.raises(SynapseError) as err:
            invite(guard, PEER)
        assert err.value.code == 503
    api.http_client.get_json.side_effect = TimeoutError
    with pytest.raises(SynapseError) as err:
        invite(guard, PEER)
    assert err.value.code == 503
    assert not invite(guard, OUTSIDE, PERSONAL)
    api._store.is_partial_state_room.return_value = True
    with pytest.raises(SynapseError) as err:
        invite(guard, PEER)
    assert err.value.code == 503
    api._store.is_partial_state_room.return_value = False
    states[SUB] = room(True, SUB)
    with pytest.raises(SynapseError):
        run(module.scope.resolve(CHAT, ME))


def test_reverse_legacy_links_ignore_removed_children():
    db = sqlite3.connect(":memory:")
    try:
        db.execute("CREATE TABLE current_state_events (room_id, type, state_key, event_id)")
        db.execute("CREATE TABLE event_json (event_id, json)")
        for index, content in enumerate([{"via": [HOST]}, {}, {"via": []}]):
            db.execute("INSERT INTO current_state_events VALUES (?, 'm.space.child', ?, ?)",
                       (f"!parent{index}", CHAT, index))
            db.execute("INSERT INTO event_json VALUES (?, ?)", (index, json.dumps({"content": content})))
        assert _parents_txn(db.cursor(), CHAT) == {"!parent0"}
    finally:
        db.close()


def test_remote_company_uses_signed_policy_and_never_trusts_arbitrary_origin(guard):
    module, _, states, _ = guard
    module._federation_whitelist = list
    states[ROOT][("m.room.create", "")].sender = PEER
    module._fed_client.company_scope = AsyncMock(return_value=ROOT)
    with pytest.raises(SynapseError):
        run(module.scope.directory(ROOT, ME))
    module._fed_client.company_scope.assert_not_called()
    module._federation_whitelist = lambda: ["elsewhere"]
    assert run(module.scope.directory(ROOT, ME)).agents == {AGENT}
    assert run(module.scope.resolve(CHAT, ME)) == ROOT
    assert all(call.args == ("elsewhere",) for call in module._fed_client.company_scope.await_args_list)


def test_guest_without_parent_state_confirms_only_the_original_room(guard):
    module, api, states, joined = guard
    joined[CHAT].append(LOCAL_GUEST)
    states[CHAT] = room(parent=SUB)
    states[CHAT][("m.room.create", "")].sender = PEER
    states[SUB] = {}
    api.run_db_interaction = AsyncMock(return_value=set())
    module._federation_whitelist = lambda: ["elsewhere"]
    module._fed_client.company_scope = AsyncMock(return_value=ROOT)
    assert run(module.scope.resolve(CHAT, LOCAL_GUEST)) == ROOT
    module._fed_client.company_scope.assert_awaited_once_with("elsewhere", CHAT, LOCAL_GUEST)
    with pytest.raises(SynapseError) as err:
        run(module.scope.directory(ROOT, LOCAL_GUEST))
    assert err.value.code == 403
    assert not invite(guard, PEER, sender=LOCAL_GUEST)
    api.http_client.get_json.assert_not_called()


def test_unconfirmed_parent_never_becomes_personal_or_recurses(guard):
    module, api, states, joined = guard
    module._federation_whitelist = list
    joined[CHAT].append(LOCAL_GUEST)
    states[CHAT] = room(parent=ROOT)
    states[ROOT] = {}
    api.run_db_interaction = AsyncMock(return_value=set())
    module._fed_client.company_scope = AsyncMock(return_value=None)
    with pytest.raises(SynapseError):
        run(module.scope.resolve(CHAT, LOCAL_GUEST))
    states[CHAT][("m.room.create", "")].sender = PEER
    with pytest.raises(SynapseError):
        run(module.scope.resolve(CHAT, LOCAL_GUEST))
    module._federation_whitelist = lambda: ["elsewhere"]
    with pytest.raises(SynapseError):
        run(module.scope.resolve(CHAT, LOCAL_GUEST, from_origin=True))
    module._fed_client.company_scope.assert_not_called()
    with pytest.raises(SynapseError) as err:
        run(module.scope.resolve(CHAT, LOCAL_GUEST))
    assert err.value.code == 503
    module._fed_client.company_scope.assert_awaited_once_with("elsewhere", CHAT, LOCAL_GUEST)


def test_wrong_remote_root_cannot_make_a_company_room_personal(guard):
    module, _, states, _ = guard
    states[ROOT][("m.room.create", "")].sender = PEER
    module._federation_whitelist = lambda: ["elsewhere"]
    module._fed_client.company_scope = AsyncMock(side_effect=["!wrong", None] * 2)
    with pytest.raises(SynapseError) as err:
        run(module.scope.resolve(CHAT, ME))
    assert err.value.code == 503
    with pytest.raises(SynapseError) as err:
        invite(guard, OUTSIDE)
    assert err.value.code == 503


def test_missing_root_or_multiple_companies_never_becomes_personal(guard):
    module, api, states, _ = guard
    api.run_db_interaction = AsyncMock(return_value=None)
    with pytest.raises(SynapseError):
        run(module.scope.resolve(ROOT, ME))
    module._main_root_id = ROOT
    api.run_db_interaction = AsyncMock(return_value=set())
    states[CHAT] = room(parent=ROOT)
    states[CHAT][("m.space.parent", "!else")] = event({"via": ["elsewhere"]})
    states["!else"] = room(True)
    states["!else"][("m.room.create", "")].sender = PEER
    module._fed_client.company_scope = AsyncMock(return_value="!else")
    module._federation_whitelist = lambda: ["elsewhere"]
    assert not invite(guard, PEER)


def test_federated_room_check_verifies_origin_and_membership(guard):
    module, _, _, joined = guard
    joined[CHAT].append(OUTSIDE)
    servlet = UserSearchPolicyFederationServlet.__new__(UserSearchPolicyFederationServlet)
    servlet._module = module
    code, response = run(servlet.on_GET("elsewhere", None, {b"scope": [b"root"]}))
    assert code == 200 and response == {"space_id": ROOT}
    args = {b"room_id": [CHAT.encode()], b"scope": [b"room"]}
    for rejected in [ME, PEER]:
        args[b"searcher"] = [rejected.encode()]
        with pytest.raises(SynapseError):
            run(servlet.on_GET("elsewhere", None, args))
    args[b"searcher"] = [OUTSIDE.encode()]
    assert run(servlet.on_GET("elsewhere", None, args)) == (
        200, {"room_id": CHAT, "space_id": ROOT},
    )


def test_old_remote_and_unavailable_legacy_parent_cannot_widen_scope(guard):
    module, api, states, _ = guard
    states[CHAT] = room()
    states[CHAT][("m.room.create", "")].sender = PEER
    api.run_db_interaction = AsyncMock(return_value=set())
    module._federation_whitelist = lambda: ["elsewhere"]
    remote = module._fed_client.invite_query
    del module._fed_client.invite_query
    module._fed_client._fed_http = SimpleNamespace(
        get_json=AsyncMock(return_value={"hidden_company": False, "room_id": None}),
    )
    with pytest.raises(SynapseError) as err:
        invite(guard, OUTSIDE)
    assert err.value.code == 503
    module._fed_client.invite_query = remote
    module._main_root_id = ROOT
    assert invite(guard, OUTSIDE)
    assert not invite(guard, DISABLED)
    assert invite(guard, PEER)


def test_cross_company_chat_owner_can_invite_liza_and_company_agents_without_root_membership(guard):
    module, api, states, joined = guard
    liza = "@liza:bots.liza.ru"
    m2_root = "!m2root:m2.liza.ru"
    m2_chat = "!m2chat:m2.liza.ru"
    m2_creator = "@owner:m2.liza.ru"
    m2_agent = "@m2bot:bots.liza.ru"
    m2_disabled = "@m2off:bots.liza.ru"

    states[m2_chat] = room(parent=m2_root)
    states[m2_chat][("m.room.create", "")].sender = m2_creator
    states[m2_chat][("m.room.power_levels", "")] = event({"users": {ME: 100}, "invite": 50})
    states[m2_root] = {}
    joined[m2_chat] = [ME, LOCAL_GUEST]
    joined[m2_root] = []  # Приглашающий не состоит в чужом root-space и HS не хранит его состав

    api.run_db_interaction = AsyncMock(return_value=set())
    module._federation_whitelist = lambda: ["m2.liza.ru"]
    module._fed_client.company_scope = AsyncMock(return_value=m2_root)
    module._fed_client.invite_query = AsyncMock(side_effect=lambda domain, action, **args: {
        **args, "space_id": m2_root, "company_name": "M2", "company_domain": "m2.liza.ru", "banned": False,
        "inviter_banned": False,
    })
    api.http_client.get_json = AsyncMock(return_value={
        "space_id": m2_root,
        "registered": [liza, m2_agent, m2_disabled, SERVICE],
        "agents": [liza, m2_agent, SERVICE],
    })

    # Внешний владелец чата может добавить системную Лизу и разрешённого агента компании чата
    assert invite(guard, liza, rid=m2_chat, sender=ME)
    assert invite(guard, m2_agent, rid=m2_chat, sender=ME)

    # Запрещённые боты, служебные аккаунты и агент с PL > 0 по-прежнему блокируются
    assert not invite(guard, m2_disabled, rid=m2_chat, sender=ME)
    assert not invite(guard, SERVICE, rid=m2_chat, sender=ME)
    assert not invite(guard, "@unknown:bots.liza.ru", rid=m2_chat, sender=ME)
    states[m2_chat][("m.room.power_levels", "")] = event({"users": {ME: 100, liza: 50}, "invite": 50})
    assert not invite(guard, liza, rid=m2_chat, sender=ME)
    states[m2_chat][("m.room.power_levels", "")] = event({"users": {ME: 100}, "invite": 50})

    # Обычный участник (PL 0) без прав владельца/модератора пригласить Лизу не может
    assert not invite(guard, liza, rid=m2_chat, sender=LOCAL_GUEST)

    # Каталог чужой компании по-прежнему закрыт для неучастника
    with pytest.raises(SynapseError) as err:
        run(module.scope.directory(m2_root, ME))
    assert err.value.code == 403


def test_company_invite_blocks_already_joined_and_pending_invited_members(guard):
    module, api, states, _ = guard
    already_invited = "@invited:elsewhere"
    already_knocking = "@knocking:elsewhere"
    api._store.get_invited_users_in_room = AsyncMock(return_value=[already_invited])
    states[ROOT][("m.room.member", already_knocking)] = event({"membership": "knock"})
    states[ROOT][("m.room.member", PEER)] = event({"membership": "join"})

    module.search_local_users = AsyncMock(return_value=[
        {"user_id": OUTSIDE},
        {"user_id": PEER},
        {"user_id": already_invited},
    ])
    assert run(module.search("user", ME, space_id=ROOT, exclude_space_members=True)) == []
    assert invite(guard, OUTSIDE, ROOT)
    assert not invite(guard, PEER, ROOT)
    assert not invite(guard, already_invited, ROOT)
    assert invite(guard, already_knocking, ROOT)  # Одобрение заявки


def test_unavailable_reasons_stay_fail_closed_503(guard, caplog):
    module, api, _, _ = guard
    caplog.set_level("WARNING")

    # 1. partial_state комнаты → 503 fail-closed с причиной partial_state
    api._store.is_partial_state_room = AsyncMock(return_value=True)
    with pytest.raises(SynapseError) as err:
        run(module.scope.resolve(CHAT, ME))
    assert err.value.code == 503
    assert err.value.errcode == "M_UNAVAILABLE"
    assert "reason=partial_state" in caplog.text

    # 2. Недоступный registry → 503 fail-closed с причиной registry_unavailable
    caplog.clear()
    api._store.is_partial_state_room = AsyncMock(return_value=False)
    api.http_client.get_json = AsyncMock(side_effect=RuntimeError("conn refused"))
    with pytest.raises(SynapseError) as err2:
        run(module.scope.directory(ROOT, ME))
    assert err2.value.code == 503
    assert err2.value.errcode == "M_UNAVAILABLE"
    assert "reason=registry_unavailable" in caplog.text

    # 3. Некорректный ответ registry → 503 с причиной registry_invalid
    caplog.clear()
    api.http_client.get_json = AsyncMock(return_value={"space_id": "!other", "registered": [], "agents": []})
    with pytest.raises(SynapseError) as err3:
        run(module.scope.directory(ROOT, ME))
    assert err3.value.code == 503
    assert "reason=registry_invalid" in caplog.text

