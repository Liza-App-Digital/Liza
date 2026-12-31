"""Матрица приглашений и чтение условий без записи членства."""

import sqlite3
from types import SimpleNamespace
from unittest.mock import AsyncMock, Mock

import pytest
from synapse.api.errors import SynapseError
from synapse.handlers.federation_event import FederationEventHandler
from synapse_modules.user_search_guard import (
    UserSearchGuardModule,
    _DirectTargetResource,
    _InviteContextResource,
    _InviteTargetResource,
    _RegistrationContextResource,
    _RoomCompanyResource,
)
from synapse_modules.user_search_guard._federation_servlet import (
    UserSearchFederationServlet,
    UserSearchPolicyFederationServlet,
)
from synapse_modules.user_search_guard._invite import _legacy_peer_txn
from synapse_modules.user_search_guard.tests.test_module import (
    CONFIG,
    SingleSpaceGuardModule,
    _FakeApi,
)
from synapse_modules.user_search_guard.tests.test_scope_enforcement import (
    CHAT,
    HOST,
    LOCAL_GUEST,
    ME,
    OUTSIDE,
    PEER,
    PERSONAL,
    ROOT,
    event,
    invite,
    room,
    run,
)

pytest_plugins = ("synapse_modules.user_search_guard.tests.test_scope_enforcement",)

GUEST = "@petr:personal"
PERSONAL_USER = "@maxim:user.liza.ru"


def _request(api, actor=ME, **params):
    api.get_user_by_req = AsyncMock(return_value=SimpleNamespace(
        user=SimpleNamespace(to_string=lambda: actor),
    ))
    return SimpleNamespace(args={k.encode(): [v.encode()] for k, v in params.items()})


def _get(guard, cls=_InviteTargetResource, **params):
    module, api, _, _ = guard
    endpoint = cls(api, module)
    endpoint._json = Mock()
    request = _request(api, **params)
    run(endpoint._handle_get(request))
    return endpoint._json.call_args.args[1]


def _create(guard, **config):
    _, api, _, _ = guard
    req = SimpleNamespace(user=SimpleNamespace(to_string=lambda: ME))
    run(api.third_party_rules["on_create_room"](req, config, True))
    return config


def _entry(guard, rid, user, action):
    _, api, states, _ = guard
    e = event({"membership": action}, user, room_id=rid, type="m.room.member", state_key=user)
    return run(api.third_party_rules["check_event_allowed"](e, states[rid]))[0]


def personal(guard):
    module, _, states, _ = guard
    module._is_company = False
    states[PERSONAL][("m.room.name", "")] = event({"name": "Компания"})


@pytest.fixture
def direct(guard):
    module, _, _, _ = guard
    module._federation_whitelist = lambda: ["elsewhere", "user.liza.ru"]
    module._fed_client.invite_query = AsyncMock(return_value={"account": {
        "user_id": PERSONAL_USER, "account_type": "personal",
        "homeserver": "user.liza.ru", "display_name": "Максим",
    }})
    return guard


@pytest.mark.parametrize("query", [PERSONAL_USER, PERSONAL_USER[1:]])
def test_direct_target_is_exact_and_separate_from_directory(direct, query):
    module, api, _, _ = direct
    assert "/_synapse/client/user_search/v1/direct_target" in api.web_resources
    result = _get(direct, _DirectTargetResource, user_id=query)
    assert result["requester"] == ME and result["profile"]["user_id"] == PERSONAL_USER
    assert result["profile"]["account_type"] == "personal"
    module._fed_client.invite_query.assert_awaited_once_with(
        "user.liza.ru", "account", user_id=PERSONAL_USER, searcher=ME,
    )
    assert run(module.check_username_for_spam(result["profile"], ME))
    module._fed_client.search.assert_not_awaited()


@pytest.mark.parametrize("query", ["maxim", "@maxim", "Максим", "@max im:user.liza.ru",
                                    "@maxim:user.liza.r", "@maxim:elsewhere", "@support:user.liza.ru",
                                    "@@maxim:user.liza.ru", PERSONAL_USER + ":8448"])
def test_direct_target_does_not_probe_other_directories_or_partial_addresses(direct, query):
    assert _get(direct, _DirectTargetResource, user_id=query)["profile"] is None
    direct[0]._fed_client.invite_query.assert_not_awaited()


def test_reverse_search_and_direct_creation_are_forbidden(direct):
    module, api, _, _ = direct
    personal(direct)
    api._hs.hostname = "user.liza.ru"
    module.scope.local = "user.liza.ru"
    module.invites.local = "user.liza.ru"
    module._federation_whitelist = lambda: [HOST]
    module._fed_client.company_scope = AsyncMock(return_value=ROOT)
    for query in [ME, ME[1:]]:
        assert _get(direct, _DirectTargetResource, actor=PERSONAL_USER, user_id=query)["profile"] is None
    assert run(module.check_username_for_spam({"user_id": ME}, PERSONAL_USER))
    request = SimpleNamespace(user=SimpleNamespace(to_string=lambda: PERSONAL_USER))
    for flag in [True, False]:
        with pytest.raises(SynapseError) as err:
            run(module.invites.check_initial_invites(request, {
                "is_direct": flag, "invite": [ME], "creation_content": {"io.liza.direct_to": ME},
            }, False))
        assert err.value.code == 403
    module._fed_client.invite_query.assert_not_awaited()


@pytest.mark.parametrize("change", [{"user_id": ME}, {"account_type": "company"},
                                     {"homeserver": HOST}, None])
def test_direct_lookup_and_first_message_recheck_remote_answer(direct, change):
    module = direct[0]
    assert _get(direct, _DirectTargetResource, user_id=PERSONAL_USER)["profile"]
    answer = module._fed_client.invite_query.return_value
    answer["account"] = {**answer["account"], **change} if change else None
    assert _get(direct, _DirectTargetResource, user_id=PERSONAL_USER)["profile"] is None
    with pytest.raises(SynapseError) as err:
        _create(direct, is_direct=True, invite=[PERSONAL_USER])
    assert err.value.code == 403


def test_direct_pair_cannot_be_extended_or_invited_back(direct):
    module, api, states, _ = direct
    cfg = _create(direct, is_direct=True, invite=[PERSONAL_USER])
    assert "initial_state" not in cfg
    assert cfg["creation_content"]["io.liza.direct_to"] == PERSONAL_USER
    state = states[PERSONAL]
    state["m.room.create", ""] = event(cfg["creation_content"])
    assert invite(direct, PERSONAL_USER, PERSONAL)
    assert _entry(direct, PERSONAL, PERSONAL_USER, "join")
    assert not invite(direct, LOCAL_GUEST, PERSONAL)
    assert not _entry(direct, PERSONAL, LOCAL_GUEST, "join")
    api._store.ignored_users.return_value = {PERSONAL_USER}
    assert not invite(direct, PERSONAL_USER, PERSONAL)
    assert _get(direct, _DirectTargetResource, user_id=PERSONAL_USER)["profile"] is None
    state["m.room.member", PERSONAL_USER] = event({"membership": "join"})
    state["m.room.member", ME] = event({"membership": "leave"})
    state["m.room.power_levels", ""] = event({"invite": 0})
    # Исходящие приглашения фильтрует домашний сервер отправителя.
    api._hs.hostname = "user.liza.ru"
    assert not invite(direct, ME, PERSONAL, sender=PERSONAL_USER)
    api._hs.hostname = HOST
    with pytest.raises(SynapseError):
        _create(direct, is_direct=True, invite=[PERSONAL_USER, LOCAL_GUEST])
    with pytest.raises(SynapseError):
        _create(direct, is_direct=True, name="Группа", invite=[PERSONAL_USER])


def test_only_reviewers_get_the_current_request_id_and_can_approve(guard):
    _, _, states, _ = guard
    state = states[CHAT]
    state["m.room.member", OUTSIDE] = event({"membership": "knock"}, OUTSIDE, event_id="$pending")
    assert _get(guard, room_id=CHAT, user_id=OUTSIDE)["results"][0]["knock_event_id"] == "$pending"
    assert invite(guard, OUTSIDE)
    state["m.room.power_levels", ""] = event({"users": {ME: 0}, "invite": 0})
    assert "knock_event_id" not in _get(guard, room_id=CHAT, user_id=OUTSIDE)["results"][0]
    assert not invite(guard, OUTSIDE)
    del state["m.room.member", OUTSIDE]
    assert invite(guard, OUTSIDE)


def test_personal_group_never_probes_corporate_profile_including_raw_batch(guard):
    personal(guard)
    module, api, states, _ = guard
    for target in (OUTSIDE, "@missing:elsewhere", "@guest:unknown"):
        assert _get(guard, room_id=PERSONAL, user_id=target)["results"] == []
        assert not invite(guard, target, PERSONAL)
        with pytest.raises(SynapseError) as err:
            _create(guard, invite=[LOCAL_GUEST, target])
        assert err.value.code == 403
    module._fed_client.invite_query.assert_not_awaited()
    with pytest.raises(SynapseError):
        _create(guard, invite_3pid=[{"medium": "email"}])
    with pytest.raises(SynapseError):
        _create(guard, initial_state=[{
            "type": "m.room.member", "state_key": OUTSIDE, "content": {"membership": "invite"},
        }])
    assert not run(module.invites.check_threepid("email", "", states[PERSONAL]))
    assert run(module.check_username_for_spam({"user_id": OUTSIDE}, ME))
    api._store.ignored_users.return_value = {LOCAL_GUEST}
    assert not invite(guard, LOCAL_GUEST, PERSONAL)


def test_personal_to_personal_uses_one_invite_and_preserves_old_members(guard):
    personal(guard)
    _, _, states, _ = guard
    _create(guard, invite=[LOCAL_GUEST])
    with pytest.raises(SynapseError):
        _create(guard, invite=[LOCAL_GUEST, LOCAL_GUEST])
    assert invite(guard, LOCAL_GUEST, PERSONAL)
    states[PERSONAL]["m.room.member", LOCAL_GUEST] = event({"membership": "invite"})
    assert not invite(guard, LOCAL_GUEST, PERSONAL)
    assert _entry(guard, PERSONAL, LOCAL_GUEST, "join")
    states[PERSONAL]["m.room.member", OUTSIDE] = event({"membership": "join"})
    assert _entry(guard, PERSONAL, OUTSIDE, "join")


@pytest.mark.parametrize("action", ["join", "knock"])
def test_corporate_direct_entry_and_knock_blocked_even_when_invited(guard, action):
    module, _, states, _ = guard
    states[PERSONAL]["m.room.member", PEER] = event({"membership": "invite"})
    assert not _entry(guard, PERSONAL, PEER, action)
    assert not _entry(guard, PERSONAL, LOCAL_GUEST, action)
    assert _entry(guard, PERSONAL, GUEST, action)
    assert _entry(guard, CHAT, PEER, action)
    module._fed_client.company_scope.side_effect = SynapseError(503, "scope")
    with pytest.raises(SynapseError) as err:
        _entry(guard, PERSONAL, PEER, action)
    assert err.value.code == 503


def test_corporate_direct_dialog_bound_to_pair_and_marker_cannot_be_forged(guard):
    _, api, states, _ = guard
    cfg = _create(guard, is_direct=True, invite=[LOCAL_GUEST])
    states[PERSONAL]["m.room.create", ""] = event(cfg["creation_content"])
    assert invite(guard, LOCAL_GUEST, PERSONAL)
    assert _entry(guard, PERSONAL, LOCAL_GUEST, "join")
    assert not invite(guard, "@third:" + HOST, PERSONAL)
    assert not invite(guard, GUEST, PERSONAL)
    assert not _entry(guard, PERSONAL, GUEST, "join")
    assert not invite(guard, "@other:bots.liza.ru", PERSONAL)
    api._store.get_local_users_in_room = AsyncMock(return_value=[ME])
    states[PERSONAL]["m.room.member", LOCAL_GUEST] = event({"membership": "invite"})
    context = _get(guard, actor=LOCAL_GUEST, preview="1", room_id=PERSONAL)
    assert context["is_direct"] and context["can_join"]
    assert context["account_space_id"] == ROOT and context["company_domain"] is None
    cfg = _create(guard, creation_content={"io.liza.direct_to": PEER})
    assert "io.liza.direct_to" not in cfg["creation_content"]
    with pytest.raises(SynapseError):
        _create(guard, is_direct=True, invite=[LOCAL_GUEST, PEER])


def test_exact_address_single_home_no_fallback_to_typed_value(guard):
    module, _, _, _ = guard
    for uid, kind in [(PEER, "company"), (GUEST, "personal")]:
        result = _get(guard, room_id=CHAT, user_id="  " + uid + "  ")
        assert result["space_id"] == ROOT
        assert result["company_name"] == "Компания"
        assert result["can_invite"] and result["can_search_people"]
        assert [(row["user_id"], row["account_type"], row["external"]) for row in result["results"]] == [
            (uid, kind, True),
        ]
        assert result["results"][0]["account_company_name"] == ("Вторая" if kind == "company" else None)
        module._fed_client.invite_query.assert_awaited_with(
            uid.split(":")[1], "account", user_id=uid, searcher=ME,
        )
    for bad in ["", "petr", "@petr", "@petr:unknown", "@petr:elsewhere/path"]:
        assert not _get(guard, room_id=CHAT, user_id=bad)["results"]
    module._fed_client.search.assert_not_awaited()
    module._fed_client.invite_query.side_effect = None
    for result in [{"account": None}, {"account": {"user_id": GUEST}}, {"results": [{"user_id": PEER}]}]:
        module._fed_client.invite_query.return_value = result
        assert not _get(guard, room_id=CHAT, user_id=PEER)["results"]
        assert not invite(guard, PEER)


def test_exact_address_does_not_infer_a_company_from_the_chat_or_domain(guard):
    module, _, _, _ = guard
    module._fed_client.invite_query.side_effect = None
    account = {"user_id": PEER, "account_type": "company", "homeserver": "elsewhere"}
    module._fed_client.invite_query.return_value = {"account": account}
    row = _get(guard, room_id=CHAT, user_id=PEER)["results"][0]
    assert row["account_company_name"] is None
    for extra in (
        {"account_company_name": ["Вторая"]},
        {"account_company_name": " "},
        {"account_type": "personal", "account_company_name": "Вторая"},
    ):
        module._fed_client.invite_query.return_value = {"account": {**account, **extra}}
        assert not _get(guard, room_id=CHAT, user_id=PEER)["results"]


def test_status_is_current_and_power_rechecked_before_send(guard):
    module, _, states, _ = guard
    for membership in ("invite", "join"):
        states[CHAT]["m.room.member", PEER] = event({"membership": membership})
        assert _get(guard, room_id=CHAT, user_id=PEER)["results"][0]["membership"] == membership
        assert not invite(guard, PEER)
    del states[CHAT]["m.room.member", PEER]
    assert _get(guard, room_id=CHAT, user_id=PEER)["can_invite"]
    states[CHAT]["m.room.power_levels", ""] = event({"invite": 50, "users": {ME: 49}})
    assert not invite(guard, PEER)
    module._fed_client.invite_query.reset_mock()
    denied = _get(guard, room_id=CHAT, user_id=PEER)
    assert not denied["can_invite"] and denied["results"] == []
    module._fed_client.invite_query.assert_not_called()


def test_guest_uses_only_chat_power_and_cannot_open_another_directory(guard):
    module, api, states, joined = guard
    foreign = "!room:elsewhere"
    states[foreign] = room()
    states[foreign]["m.room.create", ""] = event({}, sender=PEER)
    states[foreign]["m.room.power_levels", ""] = event({"invite": 10, "users": {ME: 9}})
    joined[foreign] = [ME]
    module._fed_client.invite_query = AsyncMock(side_effect=lambda domain, action, **args: {
        **args, "space_id": "!else", "company_name": "Вторая", "company_domain": "elsewhere", "banned": False,
        "inviter_banned": False,
    })
    api.http_client.get_json.return_value = {"space_id": "!else", "agents": [], "registered": []}
    assert not invite(guard, LOCAL_GUEST, foreign)
    states[foreign]["m.room.power_levels", ""] = event({"invite": 10, "users": {ME: 10}})
    result = _get(guard, room_id=foreign, user_id=LOCAL_GUEST)
    assert result["can_invite"] and not result["can_search_people"]
    assert result["results"][0]["external"]
    assert invite(guard, LOCAL_GUEST, foreign)
    states["!else"] = room(True)
    states["!else"]["m.room.create", ""] = event({"type": "m.space"}, sender=PEER)
    joined["!else"] = [ME, PEER]
    with pytest.raises(SynapseError) as err:
        run(module.scope.directory("!else", ME, local_people_only=True))
    assert err.value.code == 403


@pytest.mark.parametrize("endpoint", [_InviteContextResource, _RegistrationContextResource])
def test_service_context_is_admin_only(guard, endpoint):
    _, api, _, _ = guard
    api.is_user_admin = AsyncMock(return_value=False)
    with pytest.raises(SynapseError) as err:
        _get(guard, endpoint, room_id=CHAT, inviter=ME)
    assert err.value.code == 403
    api.get_room_state.assert_not_called()


def test_registration_context_reads_current_configuration_without_registering(guard):
    _, api, _, _ = guard
    api.is_user_admin = AsyncMock(return_value=True)
    config = api._hs.config
    config.registration = SimpleNamespace(auto_join_rooms=[])
    config.auto_accept_invites = SimpleNamespace(enabled=False, accept_invites_only_for_direct_messages=False)
    assert _get(guard, _RegistrationContextResource) == {
        "account_type": "company", "space_id": ROOT, "auto_join": False,
    }
    personal(guard)
    config.registration.auto_join_rooms = ["#room:elsewhere"]
    assert _get(guard, _RegistrationContextResource) == {
        "account_type": "personal", "space_id": None, "auto_join": True,
    }
    config.registration.auto_join_rooms = []
    config.auto_accept_invites.enabled = True
    assert _get(guard, _RegistrationContextResource)["auto_join"]
    config.auto_accept_invites.accept_invites_only_for_direct_messages = True
    assert not _get(guard, _RegistrationContextResource)["auto_join"]


def test_link_checks_actual_company_status_and_inviter_every_time(guard):
    _, api, states, _ = guard
    api.is_user_admin = AsyncMock(return_value=True)
    args = {"room_id": CHAT, "inviter": ME, "user_id": PEER}
    result = _get(guard, _InviteContextResource, **args)
    assert result["space_id"] == ROOT and result["company_name"] == "Компания"
    assert result["room_name"] == "Проект" and result["inviter_name"] == "Анна"
    assert result["account_company_name"] == "Вторая" and result["account_type"] == "company"
    assert result["can_join"] and result["can_invite"] and result["membership"] is None
    states[CHAT]["m.room.power_levels", ""] = event({"users": {ME: 50}, "invite": 0})
    assert _get(guard, _InviteContextResource, **args)["can_manage_approval"]
    states[CHAT]["m.room.power_levels", ""] = event({"users": {ME: 0}, "invite": 0})
    assert not _get(guard, _InviteContextResource, **args)["can_manage_approval"]
    states[ROOT]["m.room.member", PEER] = event({"membership": "ban"})
    assert not _get(guard, _InviteContextResource, **args)["can_join"]
    assert not invite(guard, PEER)
    del states[ROOT]["m.room.member", PEER]
    states[CHAT]["m.room.member", PEER] = event({"membership": "ban"})
    assert not _get(guard, _InviteContextResource, **args)["can_join"]
    api.get_userinfo_by_id.return_value.locked = True
    assert not _get(guard, _InviteContextResource, **args)["can_invite"]
    api.get_userinfo_by_id.return_value.locked = False
    states[CHAT]["m.room.member", ME] = event({"membership": "leave"})
    assert not _get(guard, _InviteContextResource, **args)["can_invite"]
    states[CHAT]["m.room.tombstone", ""] = event({"replacement_room": "!new"})
    with pytest.raises(SynapseError) as err:
        _get(guard, _InviteContextResource, **args)
    assert err.value.code == 404


def test_root_is_own_company_and_creation_predicts_real_parent(guard):
    _, api, states, _ = guard
    api.is_user_admin = AsyncMock(return_value=True)
    result = _get(guard, _InviteContextResource, room_id=ROOT, inviter=ME)
    assert result["space_id"] == result["room_id"] == ROOT
    assert result["room_type"] == "m.space" and result["account_type"] is None
    result = _get(guard, creating="1", kind="chat", parent_id=ROOT)
    assert result["space_id"] == ROOT and result["room_id"] is None
    assert result["can_search_people"] and result["company_name"] == "Компания"
    states[ROOT]["m.room.power_levels", ""] = event({"users": {ME: 0}})
    with pytest.raises(SynapseError) as err:
        _get(guard, creating="1", kind="channel", parent_id=ROOT)
    assert err.value.code == 403
    assert _get(guard, creating="1", kind="channel")["space_id"] is None
    with pytest.raises(SynapseError):
        _get(guard, creating="1", room_id=CHAT)
    with pytest.raises(SynapseError):
        _get(guard, room_id=CHAT, parent_id=ROOT)


def test_one_sided_links_cannot_convert_personal_group_to_company(guard):
    _, _, states, joined = guard
    states[PERSONAL]["m.space.parent", ROOT] = event({"via": [HOST]}, sender=LOCAL_GUEST)
    joined[ROOT].append(LOCAL_GUEST)
    assert not invite(guard, PEER, PERSONAL)
    with pytest.raises(SynapseError):
        _get(guard, room_id=PERSONAL)
    states["!fake"] = room(True)
    states["!fake"]["m.space.parent", ROOT] = event({"via": [HOST]}, sender=LOCAL_GUEST)
    joined["!fake"] = [ME]
    states[PERSONAL] = room(parent="!fake")
    assert not invite(guard, PEER, PERSONAL)


def test_public_preview_and_private_invite_recheck_personal_restriction(guard):
    _, api, states, _ = guard
    api._store.get_local_users_in_room = AsyncMock(return_value=[ME])
    with pytest.raises(SynapseError) as err:
        _get(guard, actor=LOCAL_GUEST, preview="1", room_id=PERSONAL)
    assert err.value.code == 403
    states[PERSONAL]["m.room.join_rules", ""] = event({"join_rule": "knock"})
    result = _get(guard, actor=LOCAL_GUEST, preview="1", room_id=PERSONAL)
    assert not result["can_join"] and not result["member"] and result["space_id"] is None
    assert result["requester_type"] == "company" and result["account_mxid"] == LOCAL_GUEST
    personal(guard)
    assert _get(guard, actor=LOCAL_GUEST, preview="1", room_id=PERSONAL)["can_join"]
    states[PERSONAL]["m.room.member", LOCAL_GUEST] = event({"membership": "invite"})
    del states[PERSONAL]["m.room.join_rules", ""]
    result = _get(guard, actor=LOCAL_GUEST, preview="1", room_id=PERSONAL)
    assert result["membership"] == "invite" and result["inviter_name"] == "Анна"
    assert result["requester_type"] == "personal" and result["company_name"] is None
    with pytest.raises(SynapseError):
        _get(guard, actor=LOCAL_GUEST, preview="1", room_id=PERSONAL, user_id=ME)


def test_outlier_uses_inviter_server_and_requires_a_bound_response(guard):
    module, api, states, _ = guard
    states[CHAT]["m.room.member", LOCAL_GUEST] = event({"membership": "invite"})
    context = run(module.invites.context(CHAT, None, LOCAL_GUEST, preview=True))
    api._store.get_local_users_in_room = AsyncMock(return_value=[])
    api._store.get_local_current_membership_for_user_in_room = AsyncMock(return_value=("invite", "$a"))
    api._store.get_event = AsyncMock(return_value=event({}, sender=PEER))
    module._fed_client.invite_query = AsyncMock(return_value={"context": context})
    result = _get(guard, actor=LOCAL_GUEST, preview="1", room_id=CHAT, via="untrusted")
    assert result == context
    module._fed_client.invite_query.assert_awaited_once_with(
        "elsewhere", "preview", room_id=CHAT, searcher=LOCAL_GUEST,
    )
    for malformed in ({"account_mxid": ME}, {"room_id": PERSONAL}, {"company_name": None}):
        module._fed_client.invite_query.return_value = {"context": {**context, **malformed}}
        with pytest.raises(SynapseError) as err:
            _get(guard, actor=LOCAL_GUEST, preview="1", room_id=CHAT)
        assert err.value.code == 503


def test_closed_directory_allows_exact_invites_only_from_configured_peer(guard):
    _, api, _, _ = guard
    args = {b"scope": [b"account"], b"user_id": [ME.encode()], b"searcher": [PEER.encode()]}
    exact = UserSearchPolicyFederationServlet.__new__(UserSearchPolicyFederationServlet)
    search = UserSearchFederationServlet.__new__(UserSearchFederationServlet)
    for opts in ({}, {"exact_invite_origins": "elsewhere"}, {"exact_invite_origins": ["personal"]}):
        config = {**CONFIG, "share_users_over_federation": False, **opts}
        exact._module = UserSearchGuardModule(config, api)
        exact._module._federation_whitelist = lambda: ["elsewhere", "personal"]
        assert run(exact.on_GET("elsewhere", None, args))[1]["account"] is None

    config = {**CONFIG, "share_users_over_federation": False, "exact_invite_origins": ["elsewhere"]}
    module = UserSearchGuardModule(config, api)
    module._federation_whitelist = lambda: ["elsewhere", "personal"]
    search._module = exact._module = module
    reply = run(exact.on_GET("elsewhere", None, args))[1]["account"]
    assert reply["user_id"] == ME and reply["account_company_name"] == "Компания"
    check = {k: v for k, v in args.items() if k != b"searcher"}
    assert run(exact.on_GET("elsewhere", None, check))[1]["account"] == {"user_id": ME}
    assert run(exact.on_GET("personal", None, check))[1]["account"] is None
    other = {**args, b"searcher": [GUEST.encode()]}
    assert run(exact.on_GET("personal", None, other))[1]["account"] is None
    assert run(exact.on_GET("elsewhere", None, {**args, b"user_id": [b"@pet"]}))[1]["account"] is None
    assert run(search.on_GET("elsewhere", None, {b"query": [ME.encode()]}))[1]["results"] == []
    api._store.ignored_users.return_value = {PEER}
    assert run(exact.on_GET("elsewhere", None, args))[1]["account"] is None


def test_signed_exact_and_preview_do_not_trust_names_from_another_server(guard):
    module, api, states, _ = guard
    servlet = UserSearchPolicyFederationServlet.__new__(UserSearchPolicyFederationServlet)
    servlet._module = module
    args = {b"scope": [b"account"], b"user_id": [ME.encode()], b"searcher": [PEER.encode()]}
    code, reply = run(servlet.on_GET("elsewhere", None, args))
    assert code == 200 and reply["account"]["user_id"] == ME
    assert reply["account"]["account_company_name"] == "Компания"
    with pytest.raises(SynapseError):
        run(servlet.on_GET("personal", None, args))
    with pytest.raises(SynapseError):
        run(servlet.on_GET("foreign", None, args))
    api.get_userinfo_by_id.return_value.is_deactivated = True
    assert run(servlet.on_GET("elsewhere", None, args))[1]["account"] is None
    args = {b"scope": [b"preview"], b"room_id": [CHAT.encode()], b"searcher": [PEER.encode()]}
    with pytest.raises(SynapseError):
        run(servlet.on_GET("elsewhere", None, args))
    states[CHAT]["m.room.member", PEER] = event({"membership": "invite"})
    assert run(servlet.on_GET("elsewhere", None, args))[1]["context"]["membership"] == "invite"


@pytest.mark.parametrize("action", ["join", "knock"])
def test_federation_rejects_membership_before_persisting_on_host(guard, action):
    personal(guard)
    _, api, states, _ = guard
    e = event(
        {"membership": action}, PEER, room_id=PERSONAL, type="m.room.member",
        membership=action, state_key=PEER, event_id="$request", signatures={},
        internal_metadata=SimpleNamespace(outlier=False),
    )

    async def rule(e, context):
        return await api.third_party_rules["check_event_allowed"](e, states[e.room_id])

    handler = SimpleNamespace(
        _state_handler=SimpleNamespace(
            compute_event_context=AsyncMock(return_value=SimpleNamespace(rejected=False)),
        ),
        _third_party_event_rules=SimpleNamespace(check_event_allowed=rule),
        _check_event_auth=AsyncMock(), check_join_restrictions=AsyncMock(),
        _run_push_actions_and_persist_event=AsyncMock(),
    )
    with pytest.raises(SynapseError) as err:
        run(FederationEventHandler.on_send_membership_event(handler, "elsewhere", e))
    assert err.value.code == 403
    handler._run_push_actions_and_persist_event.assert_not_called()


def test_only_original_two_party_invite_is_a_legacy_dm(guard):
    _, api, states, _ = guard
    del states[PERSONAL]["m.room.name", ""]
    api.account_data_manager.get_global.return_value = {"m.direct": {PEER: [PERSONAL]}}
    with sqlite3.connect(":memory:") as db:
        cur = db.cursor()
        cur.executescript("""
            CREATE TABLE room_memberships(room_id, user_id, sender, membership, event_id);
            CREATE TABLE events(event_id, stream_ordering);
            CREATE TABLE event_json(event_id, json);
        """)

        def insert(uid, key, content):
            cur.execute("INSERT INTO room_memberships VALUES(?, ?, ?, 'invite', ?)", (PERSONAL, uid, ME, key))
            cur.execute("INSERT INTO event_json VALUES(?, ?)", (key, content))
            cur.execute("INSERT INTO events VALUES(?, ?)", (key, key))

        assert _legacy_peer_txn(cur, PERSONAL, ME) is None
        insert(LOCAL_GUEST, 1, '{"content":{"is_direct":true}}')
        assert _legacy_peer_txn(cur, PERSONAL, ME) == LOCAL_GUEST
        original = api.run_db_interaction

        async def interact(name, fn, *args):
            if fn == _legacy_peer_txn:
                return fn(cur, *args)
            return await original(name, fn, *args)

        api.run_db_interaction = interact
        assert invite(guard, LOCAL_GUEST, PERSONAL)
        assert not invite(guard, PEER, PERSONAL)
        insert(PEER, 2, '{"content":{"is_direct":true}}')
        assert not invite(guard, LOCAL_GUEST, PERSONAL)
        cur.execute("DELETE FROM room_memberships WHERE event_id = 1")
        assert not invite(guard, PEER, PERSONAL)
        api.account_data_manager.get_global.assert_not_called()


def test_guest_home_queries_origin_without_opening_root_directory(guard):
    first, api, states, _ = guard
    second_api = _FakeApi(hostname="elsewhere", loaded=[(SingleSpaceGuardModule, {})], main_root="!second")
    second = UserSearchGuardModule(CONFIG, second_api)
    second._federation_whitelist = lambda: [HOST]
    states[CHAT]["m.room.member", PEER] = event({"membership": "join", "displayname": "Пётр"}, PEER)
    states[CHAT]["m.room.power_levels", ""] = event({"invite": 10, "users": {ME: 100, PEER: 10}})
    states["!second"] = room(True)
    states["!second"]["m.room.create", ""] = event({"type": "m.space"}, PEER)
    states["!second"]["m.room.name", ""] = event({"name": "Партнёр"}, PEER)
    second_api._store = second.invites.store = api._store
    api._store.get_current_hosts_in_room = AsyncMock(return_value=[HOST, "elsewhere"])
    second_api.get_room_state = AsyncMock(side_effect=lambda rid, keys: states[rid] if rid != ROOT else {})
    second_api.get_userinfo_by_id = api.get_userinfo_by_id
    second_api.get_profile_for_user = api.get_profile_for_user
    second_api.http_client = api.http_client
    servers = {HOST: first, "elsewhere": second}

    def connect(source, target):
        async def get_json(destination, path, args, **options):
            assert destination == target
            servlet = UserSearchPolicyFederationServlet.__new__(UserSearchPolicyFederationServlet)
            servlet._module = servers[target]
            query = {k.encode(): [v.encode()] for k, v in args.items()}
            return (await servlet.on_GET(source, None, query))[1]

        servers[source]._fed_client._fed_http = SimpleNamespace(get_json=get_json)

    del first._fed_client.invite_query
    connect(HOST, "elsewhere")
    connect("elsewhere", HOST)
    result = run(second.invites.invite_target(CHAT, PEER, OUTSIDE))
    assert result["space_id"] == ROOT and result["company_name"] == "Компания"
    assert result["account_space_id"] == "!second" and not result["can_search_people"]
    assert _get((second, second_api, states, {}), _RoomCompanyResource, actor=PEER, room_id=CHAT) == {
        "room_id": CHAT, "space_id": ROOT,
    }
    assert result["results"][0]["external"]
    assert result["results"][0]["account_company_name"] == "Партнёр"
    remote = run(first.invites.invite_target(CHAT, ME, OUTSIDE))
    assert remote["company_name"] == "Компания"
    assert remote["results"][0]["account_company_name"] == "Партнёр"
    context = run(first.invites.context(CHAT, PEER, LOCAL_GUEST))
    assert context["inviter_name"] == "Пётр" and context["can_invite"] and context["can_join"]
    context = run(first.invites.context(CHAT, PEER, OUTSIDE))
    assert context["can_join"] and context["account_space_id"] == "!second"
    api._store.ignored_users.side_effect = lambda uid: {PEER} if uid == OUTSIDE else set()
    assert not run(first.invites.context(CHAT, PEER, OUTSIDE))["can_join"]
    api._store.ignored_users.side_effect = None
    context = run(second.invites.context(CHAT, ME, OUTSIDE))
    assert context["account_company_name"] == "Партнёр" and context["can_invite"]
    assert invite((second, second_api, states, {}), OUTSIDE, CHAT, PEER)
    states[ROOT]["m.room.member", PEER] = event({"membership": "ban"})
    assert not run(second.invites.invite_target(CHAT, PEER, OUTSIDE))["can_invite"]
    assert not run(first.invites.context(CHAT, PEER, OUTSIDE))["can_invite"]
    assert not invite((second, second_api, states, {}), OUTSIDE, CHAT, PEER)
    del states[ROOT]["m.room.member", PEER]
    states[ROOT]["m.room.member", OUTSIDE] = event({"membership": "ban"})
    assert not invite((second, second_api, states, {}), OUTSIDE, CHAT, PEER)
    api._store.get_current_hosts_in_room.return_value = [HOST]
    with pytest.raises(SynapseError):
        run(second.invites.invite_target(CHAT, PEER, OUTSIDE))


def test_new_invite_sees_verified_placement_before_reverse_link(guard):
    _, api, states, _ = guard
    config = _create(guard, invite=[PEER])
    assert config["initial_state"] == [
        {"type": "m.space.parent", "state_key": ROOT, "content": {"via": [HOST]}},
    ]
    states["!new"] = room(parent=ROOT)
    assert invite(guard, PEER, "!new")
    api.get_userinfo_by_id.return_value.suspended = True
    assert not invite(guard, PEER, "!new")
    assert not _get(guard, room_id="!new", user_id=PEER)["can_invite"]
    with pytest.raises(SynapseError):
        _create(guard, invite=[PEER])
