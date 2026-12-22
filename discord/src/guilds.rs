use crate::{
    AppState,
    auth::{Auth, digest, validate_text},
    error::{ApiError, Result},
};
use axum::{
    Json,
    extract::{Path, Query, State},
    http::StatusCode,
};
use serde::Deserialize;
use serde_json::{Value, json};
use sqlx::{PgConnection, Row};
use uuid::Uuid;

#[derive(Deserialize)]
pub struct Register {
    handle: String,
}
pub async fn register(
    State(state): State<AppState>,
    Json(input): Json<Register>,
) -> Result<(StatusCode, Json<Value>)> {
    let handle = input.handle.trim().to_ascii_lowercase();
    if handle.is_empty()
        || handle.len() > 32
        || !handle
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_')
    {
        return Err(ApiError::invalid(
            "handle must be 1–32 lowercase letters, digits or underscores",
        ));
    }
    let id = Uuid::new_v4();
    let token = format!("{}{}", Uuid::new_v4().simple(), Uuid::new_v4().simple());
    sqlx::query("INSERT INTO users (id, handle, token_hash) VALUES ($1,$2,$3)")
        .bind(id)
        .bind(&handle)
        .bind(digest(&token))
        .execute(&state.db)
        .await?;
    Ok((
        StatusCode::CREATED,
        Json(json!({"user": {"id": id, "handle": handle}, "token": token})),
    ))
}

// Share locks keep a role stable until a write transaction commits. Removing or
// downgrading membership must wait for already-authorized writes to finish.
pub async fn role(conn: &mut PgConnection, guild: Uuid, user: Uuid) -> Result<String> {
    sqlx::query_scalar("SELECT role FROM members WHERE guild_id=$1 AND user_id=$2 FOR SHARE")
        .bind(guild)
        .bind(user)
        .fetch_optional(conn)
        .await?
        .ok_or(ApiError::missing())
}
pub async fn channel_role(conn: &mut PgConnection, channel: Uuid, user: Uuid) -> Result<String> {
    let guild: Uuid = sqlx::query_scalar("SELECT guild_id FROM channels WHERE id=$1")
        .bind(channel)
        .fetch_one(&mut *conn)
        .await?;
    role(conn, guild, user).await
}
fn admin(role: &str) -> Result<()> {
    if role == "admin" {
        Ok(())
    } else {
        Err(ApiError::forbidden())
    }
}

#[derive(Deserialize)]
pub struct Named {
    name: String,
}
pub async fn create(
    State(state): State<AppState>,
    Auth(user): Auth,
    Json(input): Json<Named>,
) -> Result<(StatusCode, Json<Value>)> {
    validate_text(&input.name, 100)?;
    let id = Uuid::new_v4();
    let mut tx = state.db.begin().await?;
    sqlx::query("INSERT INTO guilds(id,name,owner_id) VALUES ($1,$2,$3)")
        .bind(id)
        .bind(input.name.trim())
        .bind(user)
        .execute(&mut *tx)
        .await?;
    sqlx::query("INSERT INTO members(guild_id,user_id,role) VALUES ($1,$2,'admin')")
        .bind(id)
        .bind(user)
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;
    Ok((
        StatusCode::CREATED,
        Json(json!({"id": id, "name": input.name.trim(), "owner_id": user})),
    ))
}
pub async fn list(State(state): State<AppState>, Auth(user): Auth) -> Result<Json<Value>> {
    let rows = sqlx::query("SELECT g.id,g.name,m.role FROM guilds g JOIN members m ON m.guild_id=g.id WHERE m.user_id=$1 ORDER BY g.id")
        .bind(user).fetch_all(&state.db).await?;
    Ok(Json(
        json!({"guilds": rows.iter().map(|r| json!({"id": r.get::<Uuid,_>("id"), "name": r.get::<String,_>("name"), "role": r.get::<String,_>("role")})).collect::<Vec<_>>()}),
    ))
}

#[derive(Deserialize)]
pub struct MemberInput {
    role: String,
}
pub async fn set_member(
    State(state): State<AppState>,
    Auth(actor): Auth,
    Path((guild, user)): Path<(Uuid, Uuid)>,
    Json(input): Json<MemberInput>,
) -> Result<Json<Value>> {
    if !["admin", "member", "viewer"].contains(&input.role.as_str()) {
        return Err(ApiError::invalid("unknown role"));
    }
    let mut tx = state.db.begin().await?;
    admin(&role(&mut tx, guild, actor).await?)?;
    let owner: Uuid = sqlx::query_scalar("SELECT owner_id FROM guilds WHERE id=$1")
        .bind(guild)
        .fetch_one(&mut *tx)
        .await?;
    if user == owner {
        return Err(ApiError::invalid("owner membership cannot change"));
    }
    sqlx::query("SELECT id FROM users WHERE id=$1")
        .bind(user)
        .fetch_one(&mut *tx)
        .await?;
    sqlx::query("INSERT INTO members(guild_id,user_id,role) VALUES ($1,$2,$3) ON CONFLICT(guild_id,user_id) DO UPDATE SET role=EXCLUDED.role")
        .bind(guild).bind(user).bind(&input.role).execute(&mut *tx).await?;
    tx.commit().await?;
    Ok(Json(json!({"user_id": user, "role": input.role})))
}
pub async fn remove_member(
    State(state): State<AppState>,
    Auth(actor): Auth,
    Path((guild, user)): Path<(Uuid, Uuid)>,
) -> Result<StatusCode> {
    let mut tx = state.db.begin().await?;
    admin(&role(&mut tx, guild, actor).await?)?;
    let owner: Uuid = sqlx::query_scalar("SELECT owner_id FROM guilds WHERE id=$1")
        .bind(guild)
        .fetch_one(&mut *tx)
        .await?;
    if user == owner {
        return Err(ApiError::invalid("owner membership cannot change"));
    }
    sqlx::query("DELETE FROM members WHERE guild_id=$1 AND user_id=$2")
        .bind(guild)
        .bind(user)
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;
    Ok(StatusCode::NO_CONTENT)
}
pub async fn create_channel(
    State(state): State<AppState>,
    Auth(actor): Auth,
    Path(guild): Path<Uuid>,
    Json(input): Json<Named>,
) -> Result<(StatusCode, Json<Value>)> {
    validate_text(&input.name, 100)?;
    let mut tx = state.db.begin().await?;
    admin(&role(&mut tx, guild, actor).await?)?;
    let id = Uuid::new_v4();
    sqlx::query("INSERT INTO channels(id,guild_id,name) VALUES ($1,$2,$3)")
        .bind(id)
        .bind(guild)
        .bind(input.name.trim())
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;
    Ok((
        StatusCode::CREATED,
        Json(json!({"id": id, "guild_id": guild, "name": input.name.trim()})),
    ))
}
pub async fn channels(
    State(state): State<AppState>,
    Auth(user): Auth,
    Path(guild): Path<Uuid>,
) -> Result<Json<Value>> {
    let mut tx = state.db.begin().await?;
    role(&mut tx, guild, user).await?;
    let rows = sqlx::query("SELECT c.id,c.name,c.last_seq,COALESCE(r.last_read_seq,0) AS read_seq FROM channels c LEFT JOIN read_cursors r ON r.channel_id=c.id AND r.user_id=$2 WHERE c.guild_id=$1 ORDER BY c.name")
        .bind(guild).bind(user).fetch_all(&mut *tx).await?;
    tx.commit().await?;
    Ok(Json(json!({"channels": rows.iter().map(|r| {
        let last: i64 = r.get("last_seq"); let read: i64 = r.get("read_seq");
        json!({"id": r.get::<Uuid,_>("id"), "name": r.get::<String,_>("name"), "last_seq": last.to_string(), "last_read_seq": read.to_string(), "unread_count": (last-read).to_string()})
    }).collect::<Vec<_>>()})))
}
#[derive(Deserialize)]
pub struct MemberPage {
    after: Option<String>,
    limit: Option<i64>,
}

pub async fn members(
    State(state): State<AppState>,
    Auth(user): Auth,
    Path(guild): Path<Uuid>,
    Query(page): Query<MemberPage>,
) -> Result<Json<Value>> {
    let limit = page.limit.unwrap_or(50);
    if !(1..=100).contains(&limit) || page.after.as_ref().is_some_and(|s| s.len() > 32) {
        return Err(ApiError::invalid("invalid member page"));
    }
    let mut tx = state.db.begin().await?;
    role(&mut tx, guild, user).await?;
    let mut rows = sqlx::query("SELECT u.id,u.handle,m.role FROM members m JOIN users u ON u.id=m.user_id WHERE m.guild_id=$1 AND u.handle > $2 ORDER BY u.handle LIMIT $3")
        .bind(guild).bind(page.after.unwrap_or_default()).bind(limit+1).fetch_all(&mut *tx).await?;
    tx.commit().await?;
    let more = rows.len() > limit as usize;
    rows.truncate(limit as usize);
    let cursor = if more {
        rows.last().map(|r| r.get::<String, _>("handle"))
    } else {
        None
    };
    let now = chrono::Utc::now().timestamp();
    // One Redis round trip per page, rather than one per member.
    let mut pipeline = redis::pipe();
    for row in &rows {
        pipeline
            .cmd("ZCOUNT")
            .arg(format!("discord:presence:{}", row.get::<Uuid, _>("id")))
            .arg(now - 60)
            .arg("+inf");
    }
    let counts: Vec<usize> = if rows.is_empty() {
        Vec::new()
    } else {
        pipeline.query_async(&mut state.redis.clone()).await?
    };
    let mut result = Vec::with_capacity(rows.len());
    for (r, count) in rows.into_iter().zip(counts) {
        let id: Uuid = r.get("id");
        result.push(json!({"id": id, "handle": r.get::<String,_>("handle"), "role": r.get::<String,_>("role"), "online": count > 0}));
    }
    Ok(Json(json!({"members": result, "next_cursor": cursor})))
}
