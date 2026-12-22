//! Redis Pub/Sub is a wakeup path, never message storage. Clients repair gaps
//! using PostgreSQL history. Any gateway transport gap forces a reconnect.
use crate::{AppState, auth::Auth, error::Result, guilds::channel_role};
use axum::{
    extract::{
        Path, State, WebSocketUpgrade,
        ws::{Message, WebSocket},
    },
    response::Response,
};
use futures_util::StreamExt;
use serde_json::{Value, json};
use sqlx::Row;
use std::time::{Duration, Instant};
use tokio::{
    sync::{broadcast, oneshot},
    task::JoinHandle,
    time::{sleep, timeout},
};
use uuid::Uuid;

const TOPIC: &str = "discord:events";

pub async fn start_workers(state: AppState) -> anyhow::Result<Vec<JoinHandle<()>>> {
    // Wait for subscription before accepting requests. Otherwise the first
    // message could be published before this gateway is listening.
    let (ready_tx, ready_rx) = oneshot::channel();
    let subscriber = tokio::spawn(subscribe(state.clone(), ready_tx));
    if !matches!(timeout(Duration::from_secs(10), ready_rx).await, Ok(Ok(()))) {
        subscriber.abort();
        anyhow::bail!("Redis subscriber startup timed out");
    }
    let publisher = tokio::spawn(async move {
        loop {
            match publish_batch(&state).await {
                Ok(0) => sleep(Duration::from_millis(100)).await,
                Ok(_) => {}
                Err(e) => {
                    crate::metrics::increment(&state.metrics.publish_failures);
                    tracing::warn!(error=%e, "outbox retry");
                    sleep(Duration::from_secs(1)).await;
                }
            }
        }
    });
    Ok(vec![subscriber, publisher])
}

pub async fn publish_batch(state: &AppState) -> anyhow::Result<usize> {
    let mut tx = state.db.begin().await?;
    // A single elected publisher preserves order. Production partitions this
    // lock by channel shard; SKIP LOCKED alone would reorder same-channel jobs.
    let elected: bool = sqlx::query_scalar("SELECT pg_try_advisory_xact_lock(8099,1)")
        .fetch_one(&mut *tx)
        .await?;
    if !elected {
        return Ok(0);
    }
    let rows = sqlx::query("SELECT id,payload FROM outbox ORDER BY id LIMIT 100")
        .fetch_all(&mut *tx)
        .await?;
    let mut redis = state.redis.clone();
    for row in &rows {
        let id: i64 = row.get("id");
        let payload: Value = row.get("payload");
        let _: i64 = redis::cmd("PUBLISH")
            .arg(TOPIC)
            .arg(payload.to_string())
            .query_async(&mut redis)
            .await?;
        crate::metrics::increment(&state.metrics.published);
        sqlx::query("DELETE FROM outbox WHERE id=$1")
            .bind(id)
            .execute(&mut *tx)
            .await?;
    }
    tx.commit().await?;
    // A crash after PUBLISH but before commit repeats delivery. (channel,seq)
    // is the stable event identity, so consumers must deduplicate.
    Ok(rows.len())
}

async fn subscribe(state: AppState, ready: oneshot::Sender<()>) {
    let mut ready = Some(ready);
    loop {
        let result = async {
            let client = redis::Client::open(state.redis_url.as_str())?;
            let mut pubsub = client.get_async_pubsub().await?;
            pubsub.subscribe(TOPIC).await?;
            if let Some(ready) = ready.take() {
                let _ = ready.send(());
            }
            let mut stream = pubsub.on_message();
            while let Some(message) = stream.next().await {
                let text: String = message.get_payload()?;
                if let Ok(event) = serde_json::from_str::<Value>(&text) {
                    let _ = state.events.send(event);
                }
            }
            Ok::<(), redis::RedisError>(())
        }
        .await;
        tracing::warn!(error=?result.err(), "Redis subscription lost; reconnecting");
        crate::metrics::increment(&state.metrics.subscriber_reconnects);
        let _ = state.events.send(json!({"type": "resync_required"}));
        sleep(Duration::from_secs(1)).await;
    }
}

pub async fn upgrade(
    State(state): State<AppState>,
    Auth(user): Auth,
    Path(channel): Path<Uuid>,
    ws: WebSocketUpgrade,
) -> Result<Response> {
    channel_role(&mut *state.db.acquire().await?, channel, user).await?;
    Ok(ws
        .max_message_size(4096)
        .max_frame_size(4096)
        .on_upgrade(move |socket| session(socket, state, channel, user)))
}

async fn write(socket: &mut WebSocket, event: Value) -> bool {
    matches!(
        timeout(
            Duration::from_secs(5),
            socket.send(Message::Text(event.to_string().into()))
        )
        .await,
        Ok(Ok(()))
    )
}
async fn touch(state: &AppState, user: Uuid, session: Uuid) -> redis::RedisResult<()> {
    let key = format!("discord:presence:{user}");
    let now = chrono::Utc::now().timestamp();
    redis::pipe()
        .atomic()
        .cmd("ZREMRANGEBYSCORE")
        .arg(&key)
        .arg("-inf")
        .arg(now - 61)
        .ignore()
        .cmd("ZADD")
        .arg(&key)
        .arg(now)
        .arg(session.to_string())
        .ignore()
        .cmd("EXPIRE")
        .arg(&key)
        .arg(90)
        .ignore()
        .query_async(&mut state.redis.clone())
        .await
}
async fn session(mut socket: WebSocket, state: AppState, channel: Uuid, user: Uuid) {
    let mut shutdown = state.shutdown.subscribe();
    if *shutdown.borrow() {
        return;
    }
    let _socket_count = crate::metrics::SocketGuard::new(state.metrics.clone());
    let session_id = Uuid::new_v4();
    let mut events = state.events.subscribe();
    let channel_string = channel.to_string();
    let latest: std::result::Result<i64, _> =
        sqlx::query_scalar("SELECT last_seq FROM channels WHERE id=$1")
            .bind(channel)
            .fetch_one(&state.db)
            .await;
    let Ok(latest) = latest else {
        return;
    };
    if touch(&state, user, session_id).await.is_err() {
        return;
    }
    let ready = json!({"type": "ready", "channel_id": channel, "last_seq": latest.to_string(), "heartbeat_seconds": 20});
    if write(&mut socket, ready).await {
        let mut heartbeat = tokio::time::interval(Duration::from_secs(20));
        let mut last_pong = Instant::now();
        let mut last_typing = Instant::now() - Duration::from_secs(3);
        loop {
            tokio::select! {
                _ = shutdown.changed() => {
                    crate::metrics::increment(&state.metrics.resyncs);
                    write(&mut socket, json!({"type": "resync_required"})).await;
                    break;
                }
                incoming = socket.recv() => {
                    match incoming {
                        Some(Ok(Message::Pong(_))) => {
                            last_pong = Instant::now();
                            if touch(&state, user, session_id).await.is_err() { break; }
                        }
                        Some(Ok(Message::Text(text))) => {
                            if text.len() > 4096 { break; }
                            if serde_json::from_str::<Value>(&text).ok().and_then(|v| v["type"].as_str().map(str::to_owned)).as_deref() == Some("typing") && last_typing.elapsed() >= Duration::from_secs(3) {
                                let Ok(mut conn) = state.db.acquire().await else { break; };
                                match channel_role(&mut conn, channel, user).await {
                                    Ok(role) if role != "viewer" => {},
                                    Ok(_) => continue,
                                    Err(_) => break,
                                }
                                last_typing = Instant::now();
                                let event = json!({"type": "typing", "channel_id": channel, "user_id": user, "expires_in_seconds": 5});
                                let result: redis::RedisResult<i64> = redis::cmd("PUBLISH").arg(TOPIC).arg(event.to_string()).query_async(&mut state.redis.clone()).await;
                                if result.is_err() { break; }
                            }
                        }
                        Some(Ok(Message::Ping(bytes))) => {
                            let sent = matches!(timeout(Duration::from_secs(5), socket.send(Message::Pong(bytes))).await, Ok(Ok(())));
                            if !sent { break; }
                        }
                        Some(Ok(Message::Close(_))) | None | Some(Err(_)) => break,
                        _ => {},
                    }
                }
                event = events.recv() => {
                    match event {
                        Ok(event) if event["type"] == "resync_required" => {
                            crate::metrics::increment(&state.metrics.resyncs);
                            write(&mut socket, event).await;
                            break;
                        }
                        Ok(event) if event["channel_id"].as_str() == Some(&channel_string) => {
                            // Check again on delivery: a removed member's open
                            // connection must not continue receiving messages.
                            let Ok(mut conn) = state.db.acquire().await else { break; };
                            if channel_role(&mut conn, channel, user).await.is_err() { break; }
                            if !write(&mut socket, event).await { break; }
                        }
                        Ok(_) => {},
                        Err(broadcast::error::RecvError::Lagged(_)) => {
                            crate::metrics::increment(&state.metrics.resyncs);
                            write(&mut socket, json!({"type": "resync_required"})).await;
                            break;
                        }
                        Err(_) => break,
                    }
                }
                _ = heartbeat.tick() => {
                    if last_pong.elapsed() > Duration::from_secs(50) { break; }
                    let Ok(mut conn) = state.db.acquire().await else { break; };
                    if channel_role(&mut conn, channel, user).await.is_err() { break; }
                    let latest: std::result::Result<i64,_> = sqlx::query_scalar("SELECT last_seq FROM channels WHERE id=$1").bind(channel).fetch_one(&mut *conn).await;
                    let Ok(latest) = latest else { break; };
                    if !write(&mut socket, json!({"type": "heartbeat", "last_seq": latest.to_string()})).await { break; }
                    if !matches!(timeout(Duration::from_secs(5), socket.send(Message::Ping(Vec::new().into()))).await, Ok(Ok(()))) { break; }
                }
            }
        }
    }
    let _: redis::RedisResult<i64> = redis::cmd("ZREM")
        .arg(format!("discord:presence:{user}"))
        .arg(session_id.to_string())
        .query_async(&mut state.redis.clone())
        .await;
    let _ = timeout(Duration::from_secs(1), socket.send(Message::Close(None))).await;
}
