"""После рестарта у каждой компании должен остаться свой root-space."""

import sqlite3
from contextlib import closing

from .. import SingleSpaceGuardModule


def test_first_local_root_after_federation_join_and_restart():
    with closing(sqlite3.connect(":memory:")) as db:
        db.executescript("""
            CREATE TABLE room_stats_state(room_id, room_type);
            CREATE TABLE current_state_events(room_id, type, state_key, event_id);
            CREATE TABLE events(event_id, origin_server_ts, sender);
        """)
        for ts, (rid, sender) in enumerate([
            ("!early:elsewhere", "@anna:elsewhere"),
            ("!sub", "@daria:local.test:8448"),
            ("!opaque", "@olga:local.test:8448"),
            ("!later:local.test:8448", "@maria:local.test:8448"),
        ]):
            db.execute("INSERT INTO room_stats_state VALUES (?, 'm.space')", (rid,))
            db.execute("INSERT INTO current_state_events VALUES (?, 'm.room.create', '', ?)", (rid, ts))
            db.execute("INSERT INTO events VALUES (?, ?, ?)", (ts, ts, sender))
        db.execute("INSERT INTO current_state_events VALUES ('!opaque', 'm.space.child', '!sub', 4)")

        find = SingleSpaceGuardModule._find_main_root_space_txn
        assert find(db.cursor(), "local.test:8448") == "!opaque"
        assert find(db.cursor(), "elsewhere") == "!early:elsewhere"
        assert find(db.cursor(), "local.test") is None
        assert find(db.cursor(), "unknown") is None
