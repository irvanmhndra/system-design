//! Low-cardinality Prometheus text metrics, with no handles, tokens, guilds or
//! channel IDs as labels. Counters belong to a process; outbox gauges are shared.
use crate::AppState;
use axum::{
    extract::{Request, State},
    http::header,
    middleware::Next,
    response::Response,
};
use std::{
    fmt::Write,
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::Instant,
};

const BOUNDS_MS: [u64; 9] = [1, 5, 10, 25, 50, 100, 250, 500, 1000];

#[derive(Default)]
pub struct Metrics {
    requests: AtomicU64,
    server_errors: AtomicU64,
    latency_us: AtomicU64,
    latency_buckets: [AtomicU64; 9],
    pub accepted: AtomicU64,
    pub replayed: AtomicU64,
    pub active_sockets: AtomicU64,
    pub resyncs: AtomicU64,
    pub published: AtomicU64,
    pub publish_failures: AtomicU64,
    pub subscriber_reconnects: AtomicU64,
}

pub fn increment(counter: &AtomicU64) {
    counter.fetch_add(1, Ordering::Relaxed);
}

pub struct SocketGuard(Arc<Metrics>);
impl SocketGuard {
    pub fn new(metrics: Arc<Metrics>) -> Self {
        increment(&metrics.active_sockets);
        Self(metrics)
    }
}
impl Drop for SocketGuard {
    fn drop(&mut self) {
        self.0.active_sockets.fetch_sub(1, Ordering::Relaxed);
    }
}

pub async fn track(State(state): State<AppState>, request: Request, next: Next) -> Response {
    let start = Instant::now();
    let response = next.run(request).await;
    let micros = start.elapsed().as_micros().min(u64::MAX as u128) as u64;
    increment(&state.metrics.requests);
    if response.status().is_server_error() {
        increment(&state.metrics.server_errors);
    }
    state
        .metrics
        .latency_us
        .fetch_add(micros, Ordering::Relaxed);
    for (bound, bucket) in BOUNDS_MS.into_iter().zip(&state.metrics.latency_buckets) {
        if micros <= bound * 1000 {
            increment(bucket);
        }
    }
    response
}

pub async fn render(
    State(state): State<AppState>,
) -> ([(header::HeaderName, &'static str); 1], String) {
    let m = &state.metrics;
    let mut text = String::new();
    for (name, kind, counter) in [
        ("discord_http_requests_total", "counter", &m.requests),
        (
            "discord_http_server_errors_total",
            "counter",
            &m.server_errors,
        ),
        ("discord_messages_accepted_total", "counter", &m.accepted),
        ("discord_message_replays_total", "counter", &m.replayed),
        ("discord_active_sockets", "gauge", &m.active_sockets),
        ("discord_gateway_resyncs_total", "counter", &m.resyncs),
        ("discord_events_published_total", "counter", &m.published),
        (
            "discord_publish_failures_total",
            "counter",
            &m.publish_failures,
        ),
        (
            "discord_subscriber_reconnects_total",
            "counter",
            &m.subscriber_reconnects,
        ),
    ] {
        let _ = writeln!(
            text,
            "# TYPE {name} {kind}\n{name} {}",
            counter.load(Ordering::Relaxed)
        );
    }
    text.push_str("# TYPE discord_http_duration_seconds histogram\n");
    for (bound, bucket) in BOUNDS_MS.into_iter().zip(&m.latency_buckets) {
        let _ = writeln!(
            text,
            "discord_http_duration_seconds_bucket{{le=\"{}\"}} {}",
            bound as f64 / 1000.0,
            bucket.load(Ordering::Relaxed)
        );
    }
    let count = m.requests.load(Ordering::Relaxed);
    let _ = writeln!(
        text,
        "discord_http_duration_seconds_bucket{{le=\"+Inf\"}} {count}\ndiscord_http_duration_seconds_count {count}\ndiscord_http_duration_seconds_sum {}",
        m.latency_us.load(Ordering::Relaxed) as f64 / 1_000_000.0
    );
    // A broken database should not hide process counters from the scraper.
    let backlog=tokio::time::timeout(std::time::Duration::from_secs(2),sqlx::query_as::<_,(i64,f64)>("SELECT count(*), COALESCE(EXTRACT(EPOCH FROM now()-min(created_at)),0)::float8 FROM outbox").fetch_one(&state.db)).await;
    match backlog {
        Ok(Ok((count,age)))=>{
            text.push_str("# TYPE discord_metrics_database_available gauge\ndiscord_metrics_database_available 1\n");
            let _=writeln!(text,"# TYPE discord_outbox_pending gauge\ndiscord_outbox_pending {count}\n# TYPE discord_outbox_oldest_seconds gauge\ndiscord_outbox_oldest_seconds {}",age.max(0.0));
        }
        _=>text.push_str("# TYPE discord_metrics_database_available gauge\ndiscord_metrics_database_available 0\n"),
    }
    (
        [(
            header::CONTENT_TYPE,
            "text/plain; version=0.0.4; charset=utf-8",
        )],
        text,
    )
}
