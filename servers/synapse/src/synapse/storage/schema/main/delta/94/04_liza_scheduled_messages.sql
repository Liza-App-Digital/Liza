-- Очередь независима от сессий и устройств. event_id записывается вместе с событием.
CREATE TABLE liza_scheduled_messages (
    user_id TEXT NOT NULL,
    room_id TEXT NOT NULL,
    message_id TEXT NOT NULL,
    version BIGINT NOT NULL,
    status TEXT NOT NULL,
    payload TEXT NOT NULL,
    audience TEXT NOT NULL,
    dispatch_token TEXT NOT NULL UNIQUE,
    event_id TEXT,
    error TEXT,
    next_attempt_ts BIGINT NOT NULL,
    created_ts BIGINT NOT NULL,
    PRIMARY KEY (user_id, room_id, message_id)
);
CREATE INDEX liza_scheduled_due ON liza_scheduled_messages(status, next_attempt_ts);
