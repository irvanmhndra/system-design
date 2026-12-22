pub mod auth;
pub mod error;
pub mod guilds;
pub mod messages;
pub mod metrics;
pub mod notifications;
pub mod realtime;

use axum::{
    Json, Router,
    extract::{DefaultBodyLimit, State},
    middleware,
    routing::{get, post, put},
};
use redis::aio::ConnectionManager;
use serde_json::{Value, json};
use sqlx::PgPool;
use tokio::sync::{broadcast, watch};
use tower_http::trace::TraceLayer;

#[derive(Clone)]
pub struct AppState {
    pub db: PgPool,
    pub redis: ConnectionManager,
    pub redis_url: String,
    pub events: broadcast::Sender<Value>,
    pub metrics: std::sync::Arc<metrics::Metrics>,
    pub shutdown: watch::Sender<bool>,
}

impl AppState {
    pub async fn connect(database_url: &str, redis_url: &str) -> anyhow::Result<Self> {
        let db = sqlx::postgres::PgPoolOptions::new()
            .max_connections(20)
            .acquire_timeout(std::time::Duration::from_secs(5))
            .connect(database_url)
            .await?;
        sqlx::migrate!().run(&db).await?;
        let client = redis::Client::open(redis_url)?;
        let config = redis::aio::ConnectionManagerConfig::new()
            .set_response_timeout(std::time::Duration::from_secs(3))
            .set_connection_timeout(std::time::Duration::from_secs(3));
        let redis = ConnectionManager::new_with_config(client, config).await?;
        let (events, _) = broadcast::channel(512);
        Ok(Self {
            db,
            redis,
            redis_url: redis_url.into(),
            events,
            metrics: Default::default(),
            shutdown: watch::channel(false).0,
        })
    }
}

pub fn router(state: AppState) -> Router {
    Router::new()
        .route("/health", get(health))
        .route("/metrics", get(metrics::render))
        .route("/v1/users", post(guilds::register))
        .route("/v1/guilds", post(guilds::create).get(guilds::list))
        .route("/v1/notifications", get(notifications::inbox))
        .route("/v1/notifications/{id}/read", put(notifications::mark_read))
        .route("/v1/guilds/{guild}/members", get(guilds::members))
        .route(
            "/v1/guilds/{guild}/members/{user}",
            put(guilds::set_member).delete(guilds::remove_member),
        )
        .route(
            "/v1/guilds/{guild}/channels",
            post(guilds::create_channel).get(guilds::channels),
        )
        .route(
            "/v1/channels/{channel}/messages",
            post(messages::send).get(messages::history),
        )
        .route("/v1/channels/{channel}/read", put(messages::acknowledge))
        .route("/v1/channels/{channel}/search", get(messages::search))
        .route("/v1/channels/{channel}/ws", get(realtime::upgrade))
        .layer(DefaultBodyLimit::max(16 * 1024))
        .layer(TraceLayer::new_for_http())
        .layer(middleware::from_fn_with_state(
            state.clone(),
            metrics::track,
        ))
        .with_state(state)
}

async fn health(State(state): State<AppState>) -> error::Result<Json<Value>> {
    sqlx::query("SELECT 1").execute(&state.db).await?;
    let _: String = redis::cmd("PING")
        .query_async(&mut state.redis.clone())
        .await?;
    Ok(Json(json!({"status": "ok"})))
}
