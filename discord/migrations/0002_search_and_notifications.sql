ALTER TABLE messages ADD COLUMN search_document TSVECTOR
    GENERATED ALWAYS AS (to_tsvector('simple', body)) STORED;
CREATE INDEX messages_search ON messages USING GIN(search_document);

-- Only explicit @mentions fan out into durable inboxes. Channel unread counts
-- still use one cursor per reader, not one notification per channel member.
CREATE TABLE notifications (
    id BIGSERIAL PRIMARY KEY,
    user_id UUID NOT NULL REFERENCES users(id),
    channel_id UUID NOT NULL,
    message_seq BIGINT NOT NULL,
    read_at TIMESTAMPTZ,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    FOREIGN KEY(channel_id, message_seq) REFERENCES messages(channel_id,seq) ON DELETE CASCADE,
    UNIQUE(user_id, channel_id, message_seq)
);
CREATE INDEX notifications_inbox ON notifications(user_id, id DESC);
CREATE INDEX notifications_unread ON notifications(user_id, id DESC) WHERE read_at IS NULL;
