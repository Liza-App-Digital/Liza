-- Метаданные импорта. Открытое содержимое хранится только в событиях и медиа Matrix.
CREATE TABLE liza_history_import_rooms (
    room_id TEXT PRIMARY KEY,
    audience TEXT NOT NULL
);

CREATE TABLE liza_history_imports (
    operation_id TEXT PRIMARY KEY,
    target_room_id TEXT NOT NULL,
    source_room_id TEXT NOT NULL,
    requester TEXT NOT NULL,
    audience TEXT NOT NULL,
    manifest TEXT NOT NULL,
    started_ts BIGINT NOT NULL,
    completed BOOLEAN NOT NULL DEFAULT FALSE
);
CREATE INDEX liza_history_imports_target ON liza_history_imports (target_room_id, completed, started_ts);

CREATE TABLE liza_history_import_events (
    operation_id TEXT NOT NULL,
    ordinal INTEGER NOT NULL,
    event_id TEXT NOT NULL UNIQUE,
    target_room_id TEXT NOT NULL,
    source_event_id TEXT,
    PRIMARY KEY (operation_id, ordinal)
);
CREATE INDEX liza_history_import_event_source
    ON liza_history_import_events (operation_id, source_event_id);

CREATE TABLE liza_history_import_media (
    operation_id TEXT NOT NULL,
    sha256 TEXT NOT NULL,
    media_id TEXT NOT NULL UNIQUE,
    PRIMARY KEY (operation_id, sha256)
);
