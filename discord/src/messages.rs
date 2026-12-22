use crate::{
    AppState,
    auth::{Auth, validate_text},
    error::{ApiError, Result},
    guilds::channel_role,
};
use axum::{
    Json,
    extract::{Path, Query, State},
    http::StatusCode,
};
use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sqlx::FromRow;
use uuid::Uuid;

#[derive(Serialize, FromRow, Debug)]
pub struct ChatMessage {
    pub channel_id: Uuid,
    #[serde(serialize_with = "as_string")]
    pub seq: i64,
    pub author_id: Uuid,
    pub client_nonce: Uuid,
    pub body: String,
    pub created_at: DateTime<Utc>,
}
fn as_string<S: serde::Serializer>(n: &i64, s: S) -> std::result::Result<S::Ok, S::Error> {
    s.serialize_str(&n.to_string())
}

#[derive(Deserialize)]
pub struct NewMessage {
    body: String,
    client_nonce: Uuid,
}

pub async fn send(
    State(state): State<AppState>,
    Auth(user): Auth,
    Path(channel): Path<Uuid>,
    Json(input): Json<NewMessage>,
) -> Result<(StatusCode, Json<ChatMessage>)> {
    validate_text(&input.body, 2000)?;
    let mentions = crate::notifications::mention_handles(&input.body)?;
    let mut tx = state.db.begin().await?;
    if channel_role(&mut tx, channel, user).await? == "viewer" {
        return Err(ApiError::forbidden());
    }
    // One row lock is the channel sequencer. It also serializes nonce checks,
    // so concurrent retries cannot allocate two sequence numbers.
    sqlx::query("SELECT id FROM channels WHERE id=$1 FOR UPDATE")
        .bind(channel)
        .fetch_one(&mut *tx)
        .await?;
    if let Some(existing) = sqlx::query_as::<_, ChatMessage>(
        "SELECT * FROM messages WHERE channel_id=$1 AND author_id=$2 AND client_nonce=$3",
    )
    .bind(channel)
    .bind(user)
    .bind(input.client_nonce)
    .fetch_optional(&mut *tx)
    .await?
    {
        if existing.body != input.body {
            return Err(ApiError(
                StatusCode::CONFLICT,
                "nonce already used with a different body",
            ));
        }
        tx.commit().await?;
        crate::metrics::increment(&state.metrics.replayed);
        return Ok((StatusCode::OK, Json(existing)));
    }
    // Atomic Redis fixed-window counter: the TTL starts with the first request.
    let count: i64 = redis::Script::new("local n=redis.call('INCR',KEYS[1]); if n==1 then redis.call('EXPIRE',KEYS[1],60) end; return n")
        .key(format!("discord:rate:{user}")).invoke_async(&mut state.redis.clone()).await?;
    if count > 60 {
        return Err(ApiError(
            StatusCode::TOO_MANY_REQUESTS,
            "60 messages per minute; retry later",
        ));
    }
    let seq: i64 = sqlx::query_scalar(
        "UPDATE channels SET last_seq=last_seq+1 WHERE id=$1 RETURNING last_seq",
    )
    .bind(channel)
    .fetch_one(&mut *tx)
    .await?;
    let message = sqlx::query_as::<_,ChatMessage>("INSERT INTO messages(channel_id,seq,author_id,client_nonce,body) VALUES($1,$2,$3,$4,$5) RETURNING *")
        .bind(channel).bind(seq).bind(user).bind(input.client_nonce).bind(input.body).fetch_one(&mut *tx).await?;
    let payload = json!({"type": "message.created", "channel_id": channel, "message": message});
    sqlx::query("INSERT INTO notifications(user_id,channel_id,message_seq) SELECT u.id,$1,$2 FROM users u JOIN members m ON m.user_id=u.id JOIN channels c ON c.guild_id=m.guild_id WHERE c.id=$1 AND u.handle=ANY($3) AND u.id<>$4 ON CONFLICT DO NOTHING")
        .bind(channel).bind(seq).bind(&mentions).bind(user).execute(&mut *tx).await?;
    sqlx::query("INSERT INTO outbox(payload) VALUES($1)")
        .bind(payload)
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;
    crate::metrics::increment(&state.metrics.accepted);
    Ok((StatusCode::CREATED, Json(message)))
}

#[derive(Deserialize, Default)]
pub struct Page {
    before: Option<i64>,
    after: Option<i64>,
    limit: Option<i64>,
}
impl Page {
    fn validate(&self) -> Result<i64> {
        let limit = self.limit.unwrap_or(50);
        if !(1..=100).contains(&limit)
            || self.before.is_some_and(|v| v < 0)
            || self.after.is_some_and(|v| v < 0)
            || (self.before.is_some() && self.after.is_some())
        {
            return Err(ApiError::invalid(
                "use either before or after >= 0; limit must be 1–100",
            ));
        }
        Ok(limit)
    }
}
pub async fn history(
    State(state): State<AppState>,
    Auth(user): Auth,
    Path(channel): Path<Uuid>,
    Query(page): Query<Page>,
) -> Result<Json<Value>> {
    let limit = page.validate()?;
    let mut tx = state.db.begin().await?;
    channel_role(&mut tx, channel, user).await?;
    let sql = if page.after.is_some() {
        "SELECT * FROM messages WHERE channel_id=$1 AND seq > $2 ORDER BY seq ASC LIMIT $3"
    } else {
        "SELECT * FROM messages WHERE channel_id=$1 AND seq < $2 ORDER BY seq DESC LIMIT $3"
    };
    let cursor = page.after.or(page.before).unwrap_or(i64::MAX);
    let mut messages = sqlx::query_as::<_, ChatMessage>(sql)
        .bind(channel)
        .bind(cursor)
        .bind(limit + 1)
        .fetch_all(&mut *tx)
        .await?;
    tx.commit().await?;
    let more = messages.len() > limit as usize;
    messages.truncate(limit as usize);
    let next = if more {
        messages.last().map(|m| m.seq.to_string())
    } else {
        None
    };
    Ok(Json(
        json!({"messages": messages, "next_cursor": next, "direction": if page.after.is_some() { "after" } else { "before" }}),
    ))
}

#[derive(Deserialize)]
pub struct Ack {
    seq: String,
}
pub async fn acknowledge(
    State(state): State<AppState>,
    Auth(user): Auth,
    Path(channel): Path<Uuid>,
    Json(input): Json<Ack>,
) -> Result<Json<Value>> {
    let seq: i64 = input
        .seq
        .parse()
        .map_err(|_| ApiError::invalid("seq must be a nonnegative integer string"))?;
    let mut tx = state.db.begin().await?;
    channel_role(&mut tx, channel, user).await?;
    let last: i64 = sqlx::query_scalar("SELECT last_seq FROM channels WHERE id=$1")
        .bind(channel)
        .fetch_one(&mut *tx)
        .await?;
    if seq < 0 || seq > last {
        return Err(ApiError::invalid(
            "cannot acknowledge outside channel history",
        ));
    }
    let read: i64 = sqlx::query_scalar("INSERT INTO read_cursors(channel_id,user_id,last_read_seq) VALUES($1,$2,$3) ON CONFLICT(channel_id,user_id) DO UPDATE SET last_read_seq=GREATEST(read_cursors.last_read_seq,EXCLUDED.last_read_seq) RETURNING last_read_seq")
        .bind(channel).bind(user).bind(seq).fetch_one(&mut *tx).await?;
    tx.commit().await?;
    Ok(Json(json!({"last_read_seq": read.to_string()})))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn pagination_rejects_ambiguous_or_unbounded_queries() {
        assert!(
            Page {
                before: Some(1),
                after: Some(0),
                limit: None
            }
            .validate()
            .is_err()
        );
        assert!(
            Page {
                limit: Some(101),
                ..Page::default()
            }
            .validate()
            .is_err()
        );
        assert!(
            Page {
                after: Some(-1),
                ..Page::default()
            }
            .validate()
            .is_err()
        );
        assert_eq!(Page::default().validate().ok(), Some(50));
    }
}

#[derive(Deserialize)]
pub struct SearchQuery {
    q: String,
    before: Option<i64>,
    limit: Option<i64>,
}

pub async fn search(
    State(state): State<AppState>,
    Auth(user): Auth,
    Path(channel): Path<Uuid>,
    Query(query): Query<SearchQuery>,
) -> Result<Json<Value>> {
    validate_text(&query.q, 200)?;
    let limit = Page {
        before: query.before,
        after: None,
        limit: query.limit,
    }
    .validate()?;
    let mut tx = state.db.begin().await?;
    channel_role(&mut tx, channel, user).await?;
    let mut messages = sqlx::query_as::<_,ChatMessage>("SELECT * FROM messages WHERE channel_id=$1 AND search_document @@ plainto_tsquery('simple',$2) AND seq<$3 ORDER BY seq DESC LIMIT $4")
        .bind(channel).bind(&query.q).bind(query.before.unwrap_or(i64::MAX)).bind(limit+1).fetch_all(&mut *tx).await?;
    tx.commit().await?;
    let more = messages.len() > limit as usize;
    messages.truncate(limit as usize);
    let next = if more {
        messages.last().map(|m| m.seq.to_string())
    } else {
        None
    };
    Ok(Json(json!({"messages": messages, "next_cursor": next})))
}
