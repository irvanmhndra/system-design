use crate::{
    AppState,
    auth::Auth,
    error::{ApiError, Result},
};
use axum::{
    Json,
    extract::{Path, Query, State},
    http::StatusCode,
};
use serde::Deserialize;
use serde_json::{Value, json};
use sqlx::Row;
use std::collections::BTreeSet;

/// ASCII handles following @, excluding email addresses. Repeated mentions
/// resolve to one recipient. Mention fan-out is bounded independently of body size.
pub fn mention_handles(body: &str) -> Result<Vec<String>> {
    let bytes = body.as_bytes();
    let mut handles = BTreeSet::new();
    for (i, &byte) in bytes.iter().enumerate() {
        if byte != b'@' || (i > 0 && (bytes[i - 1].is_ascii_alphanumeric() || bytes[i - 1] == b'_'))
        {
            continue;
        }
        let tail = &bytes[i + 1..];
        let length = tail
            .iter()
            .take_while(|b| b.is_ascii_alphanumeric() || **b == b'_')
            .count();
        if (1..=32).contains(&length) {
            handles.insert(body[i + 1..i + 1 + length].to_ascii_lowercase());
        }
    }
    if handles.len() > 20 {
        return Err(ApiError::invalid(
            "at most 20 distinct mentions per message",
        ));
    }
    Ok(handles.into_iter().collect())
}

#[derive(Deserialize)]
pub struct InboxQuery {
    before: Option<i64>,
    limit: Option<i64>,
    unread: Option<bool>,
}
pub async fn inbox(
    State(state): State<AppState>,
    Auth(user): Auth,
    Query(query): Query<InboxQuery>,
) -> Result<Json<Value>> {
    let limit = query.limit.unwrap_or(50);
    if !(1..=100).contains(&limit) || query.before.is_some_and(|n| n < 0) {
        return Err(ApiError::invalid("invalid inbox page"));
    }
    // Membership is checked at read time, so an old mention cannot leak a
    // channel's contents after the recipient has been removed from the guild.
    let rows = sqlx::query("SELECT n.id,n.channel_id,n.message_seq,n.read_at,n.created_at,m.body,m.author_id FROM notifications n JOIN messages m ON m.channel_id=n.channel_id AND m.seq=n.message_seq JOIN channels c ON c.id=n.channel_id JOIN members member ON member.guild_id=c.guild_id AND member.user_id=n.user_id WHERE n.user_id=$1 AND n.id<$2 AND (NOT $3 OR n.read_at IS NULL) ORDER BY n.id DESC LIMIT $4")
        .bind(user).bind(query.before.unwrap_or(i64::MAX)).bind(query.unread.unwrap_or(false)).bind(limit+1).fetch_all(&state.db).await?;
    let more = rows.len() > limit as usize;
    let values: Vec<Value> = rows
        .iter()
        .take(limit as usize)
        .map(|r| {
            json!({
                "id": r.get::<i64,_>("id").to_string(),
                "channel_id": r.get::<uuid::Uuid,_>("channel_id"),
                "message_seq": r.get::<i64,_>("message_seq").to_string(),
                "author_id": r.get::<uuid::Uuid,_>("author_id"),
                "body": r.get::<String,_>("body"),
                "read_at": r.get::<Option<chrono::DateTime<chrono::Utc>>,_>("read_at"),
                "created_at": r.get::<chrono::DateTime<chrono::Utc>,_>("created_at")
            })
        })
        .collect();
    let cursor = if more {
        values.last().map(|v| v["id"].clone())
    } else {
        None
    };
    Ok(Json(
        json!({"notifications": values, "next_cursor": cursor}),
    ))
}

pub async fn mark_read(
    State(state): State<AppState>,
    Auth(user): Auth,
    Path(id): Path<i64>,
) -> Result<StatusCode> {
    let result = sqlx::query(
        "UPDATE notifications SET read_at=COALESCE(read_at,now()) WHERE id=$1 AND user_id=$2",
    )
    .bind(id)
    .bind(user)
    .execute(&state.db)
    .await?;
    if result.rows_affected() == 0 {
        return Err(ApiError::missing());
    }
    Ok(StatusCode::NO_CONTENT)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn mentions_are_bounded_deduplicated_and_not_email_addresses() {
        assert_eq!(
            mention_handles("Hi @Bob, (@alice)! @BOB me@company.com 🦀@rust").unwrap(),
            vec!["alice", "bob", "rust"]
        );
        assert!(mention_handles("hello @ no handle").unwrap().is_empty());
        let too_many = (0..21)
            .map(|i| format!("@u{i}"))
            .collect::<Vec<_>>()
            .join(" ");
        assert!(mention_handles(&too_many).is_err());
    }
}
