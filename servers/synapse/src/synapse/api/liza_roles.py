# SPDX-License-Identifier: AGPL-3.0-or-later

from synapse.types import JsonMapping

USER_ROLE_ACCOUNT_DATA = "com.liza.user_role"


def has_developer_role(content: JsonMapping) -> bool:
    """Читает основную и дополнительные роли из записи модуля user_roles."""
    extra_roles = content.get("extra_roles")
    return content.get("role") == "developer" or (
        isinstance(extra_roles, (list, tuple)) and "developer" in extra_roles
    )
