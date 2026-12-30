"""Права, которые не отображаются в m.room.power_levels."""


def is_power_creator(create, uid: str, has_power_levels: bool) -> bool:
    """В v12 создатели имеют неявные права даже при заданных уровнях."""
    if create is None:
        return False
    if getattr(getattr(create, "room_version", None), "msc4289_creator_power_enabled", False):
        return uid == create.sender or uid in create.content.get("additional_creators", ())
    return not has_power_levels and uid == create.sender
