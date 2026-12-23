# HTTP and WebSocket contract

Base URL: `http://127.0.0.1:8099`. JSON request bodies use `Content-Type:
application/json`. All `/v1` routes except registration require
`Authorization: Bearer <token>`. Tokens are shown only on registration. The API
does not accept credentials in URLs.

Domain errors return `{"error":"description"}`. Axum extractor errors (malformed
JSON, invalid UUIDs, missing query fields) use its default text responses.
Bodies larger than 16 KiB are rejected. Domain validation errors use 422,
unauthenticated requests 401, insufficient roles 403, inaccessible/missing
resources 404, conflicts 409, rate limits 429, dependency errors 503.

## Endpoints

| Method | Path | Body / query | Response |
|---|---|---|---|
| GET | `/health` | none | 200 when PostgreSQL and Redis respond, otherwise 503 |
| GET | `/metrics` | none | Prometheus text counters, latency histogram and outbox gauges; internal use |
| POST | `/v1/users` | `{"handle":"alice"}` | 201 `{user:{id,handle},token}` |
| GET | `/v1/guilds` | none | `{guilds:[{id,name,role}]}` for current user |
| POST | `/v1/guilds` | `{"name":"Rust club"}` | 201 `{id,name,owner_id}`; creator becomes admin |
| GET | `/v1/guilds/{guild}/members` | optional `after=<handle>`, `limit` | `{members:[{id,handle,role,online}],next_cursor}` |
| PUT | `/v1/guilds/{guild}/members/{user}` | `{"role":"member"}` | 200 `{user_id,role}`; admin-only add or role change |
| DELETE | `/v1/guilds/{guild}/members/{user}` | none | 204; admin-only, idempotent removal |
| GET | `/v1/guilds/{guild}/channels` | none | `{channels:[{id,name,last_seq,last_read_seq,unread_count}]}` |
| POST | `/v1/guilds/{guild}/channels` | `{"name":"general"}` | 201 `{id,guild_id,name}`; admin-only |
| POST | `/v1/channels/{channel}/messages` | `{body,client_nonce}` | 201 message; 200 if same nonce/body already accepted |
| GET | `/v1/channels/{channel}/messages` | `before` OR `after`; `limit` | `{messages,next_cursor,direction}` |
| PUT | `/v1/channels/{channel}/read` | `{"seq":"42"}` | `{last_read_seq}` |
| GET | `/v1/channels/{channel}/search` | required `q`; optional `before`, `limit` | `{messages,next_cursor}` |
| GET | `/v1/channels/{channel}/ws` | WebSocket upgrade + bearer header | protocol below |
| GET | `/v1/notifications` | optional `unread=true`, `before`, `limit` | `{notifications,next_cursor}` |
| PUT | `/v1/notifications/{id}/read` | none | 204; only recipient, idempotent |

Handles normalize to lowercase ASCII, allowing letters, digits and underscore,
1–32 characters. Guild/channel names contain 1–100 Unicode scalar values and
cannot be whitespace-only. Roles are `admin`, `member`, `viewer`. All guild
members can read every channel; there are no per-channel overrides.

Creating users is not joining a guild. An existing admin must add their returned
user UUID. The owner cannot be demoted or removed. Admins can manage other admins.

## Message contract and pagination

```json
{
  "channel_id": "6ef4ed9b-25ce-4321-a421-f54c9ab5c364",
  "seq": "42",
  "author_id": "061577b8-8097-4285-a17b-e2aa2a235ba8",
  "client_nonce": "36e67f0a-9f09-4116-a89d-1be047326cf3",
  "body": "@bob the gateway is ready",
  "created_at": "2026-11-11T07:00:00Z"
}
```

Generate a fresh UUID nonce for each new logical message. Reuse it if the request
times out or returns a retryable 5xx. Never generate a fresh nonce merely because
you did not receive a response. The same author/channel/nonce with a different
body returns 409. A viewer receives 403, including on retries after demotion.

Bodies are 1–2,000 Unicode scalar values, cannot be all whitespace or contain NUL, and preserve
their original spacing. New accepted attempts are limited to 60/user per
60-second window. Retrying an existing message does not consume quota. Failed
transactions after rate-limit accounting can consume quota, but not sequences.

History defaults to the newest 50 messages, in descending order. `limit` is
1–100. `before=42` selects sequences strictly less than 42, descending. For
recovery, `after=42` selects sequences strictly greater than 42, ascending.
Do not send both. `next_cursor` is the last item on the current page when more
results exist; use it with the same direction. A null cursor means no further
results at the time of that query, not that the channel can never receive more.

Examples:

```text
GET /v1/channels/<id>/messages?limit=20
GET /v1/channels/<id>/messages?before=42&limit=20
GET /v1/channels/<id>/messages?after=42&limit=100
GET /v1/channels/<id>/search?q=rust%20gateway&limit=20
```

Search requires all parsed query terms and returns newest matching messages.
It is not substring matching, fuzzy matching or relevance ranking. Query text is
limited to 200 characters. A punctuation-only query can match nothing.

Acknowledgements must be a JSON string containing an integer from zero through
the current channel sequence. Older device acknowledgements never move the
cursor backward. The client decides when displayed messages count as read.

## WebSocket protocol

Connect with a client that can set headers:

```bash
websocat -H="Authorization: Bearer $CHAT_TOKEN" \
  "ws://127.0.0.1:8099/v1/channels/$CHANNEL_ID/ws"
```

Or use the included Rust terminal client described in the README. The native
browser WebSocket constructor does not support arbitrary Authorization headers.
No bearer-token query parameter fallback is provided.

Server text frames:

```json
{"type":"ready","channel_id":"...","last_seq":"42","heartbeat_seconds":20}
{"type":"message.created","channel_id":"...","message":{"seq":"43","body":"..."}}
{"type":"heartbeat","last_seq":"43"}
{"type":"typing","channel_id":"...","user_id":"...","expires_in_seconds":5}
{"type":"resync_required"}
```

The message object in `message.created` has all fields in the contract above.
The server also sends standard WebSocket ping control frames. A native client
must respond with pong; many libraries implement the protocol response when
their streams are polled/flushed. A JSON heartbeat is not itself a ping or pong.

Client text frames: `{"type":"typing"}`. These publish at most once every three
seconds per connection, and viewers cannot publish them. Messages are posted by
HTTP; posting JSON message bodies on the socket is not supported. Unsupported
text frames are ignored. Incoming frames/messages are capped at 4 KiB.

### Correct reconnect algorithm

1. Keep `last_contiguous_seq` per channel. Do not use the largest sequence seen
   if earlier messages have not arrived.
2. Connect the socket. It begins buffering live events before sending `ready`.
3. Buffer live messages client-side while fetching history with
   `after=last_contiguous_seq`. Follow forward pages; merge and deduplicate by
   `(channel_id,seq)`. Advance only over contiguous sequences.
4. Catch up to at least the `ready.last_seq` snapshot, then consume buffered
   events. Live events and history may overlap; that is expected.
5. If an event skips a sequence, or a heartbeat advertises a higher sequence
   than the contiguous cursor, fetch forward history again.
6. On `resync_required` or any disconnect, reconnect with backoff and repeat.
   A socket closing does not delete messages or reset the channel cursor.
7. Acknowledge displayed messages separately through HTTP if you want unread
   counts to advance. Save the contiguous cursor if the client should resume
   across its own restart.

This version has immutable messages and no retention gaps. Deletion or retention
would require tombstones or an explicit gap protocol before reusing this algorithm.

## Offline mention inbox

An `@handle` at a token boundary mentions that user. Handles are case-insensitive;
duplicate mentions count once. Email-like `name@example` does not mention
`example`. Unknown users, users outside the guild and self-mentions receive no
notification. More than 20 distinct mention handles rejects the message.

Notification objects include `id`, `channel_id`, `message_seq`, `author_id`,
`body`, `read_at`, and `created_at`. IDs and message sequences are decimal
strings. List newest first; use `before=<notification-id>` for older pages.
For fresh unread items, poll the first page with `unread=true`; do not use the
largest observed ID as an exactly-once event subscription cursor across channels.
Database sequence allocation is not global transaction commit order.

Removing a recipient from the guild hides its notifications at read time.
Rejoining can expose their still-retained old notifications again. Marking a
notification read only affects that recipient's inbox, not channel unread state.
