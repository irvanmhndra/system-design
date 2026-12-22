//! These tests use real PostgreSQL, Redis, HTTP, and WebSockets. They create and
//! drop isolated databases; no existing tables or Redis databases are flushed.
use discord_system_design::{AppState, realtime, router};
use futures_util::{SinkExt, StreamExt};
use reqwest::{Client, Method};
use serde_json::{Value, json};
use sqlx::PgPool;
use std::time::Duration;
use tokio::{net::TcpStream, task::JoinHandle, time::timeout};
use tokio_tungstenite::{
    MaybeTlsStream, WebSocketStream, connect_async,
    tungstenite::{Message, client::IntoClientRequest},
};
use uuid::Uuid;

type Socket = WebSocketStream<MaybeTlsStream<TcpStream>>;
struct TestApp {
    state: AppState,
    base: String,
    db_url: String,
    db_name: String,
    admin: PgPool,
    client: Client,
    tasks: Vec<JoinHandle<()>>,
}
impl TestApp {
    async fn new() -> Self {
        let admin_url = std::env::var("TEST_DATABASE_URL")
            .expect("set TEST_DATABASE_URL (role needs CREATEDB)");
        let redis_url = std::env::var("TEST_REDIS_URL").expect("set TEST_REDIS_URL");
        let admin = PgPool::connect(&admin_url).await.unwrap();
        let db_name = format!("discord_test_{}", Uuid::new_v4().simple());
        sqlx::query(&format!("CREATE DATABASE {db_name}"))
            .execute(&admin)
            .await
            .unwrap();
        let (prefix, _) = admin_url
            .rsplit_once('/')
            .expect("URL must end in /database without query parameters");
        let db_url = format!("{prefix}/{db_name}");
        let state = AppState::connect(&db_url, &redis_url).await.unwrap();
        let (base, task) = serve(state.clone()).await;
        Self {
            state,
            base,
            db_url,
            db_name,
            admin,
            client: Client::new(),
            tasks: vec![task],
        }
    }
    async fn request(
        &self,
        method: Method,
        path: &str,
        token: &str,
        body: Value,
        expected: u16,
    ) -> Value {
        let response = self
            .client
            .request(method, format!("{}{path}", self.base))
            .bearer_auth(token)
            .json(&body)
            .send()
            .await
            .unwrap();
        let status = response.status().as_u16();
        let text = response.text().await.unwrap();
        assert_eq!(status, expected, "{path}: {text}");
        if text.is_empty() {
            Value::Null
        } else {
            serde_json::from_str(&text).unwrap()
        }
    }
    async fn user(&self, handle: &str) -> (String, String) {
        let v = self
            .request(Method::POST, "/v1/users", "", json!({"handle":handle}), 201)
            .await;
        (
            v["user"]["id"].as_str().unwrap().into(),
            v["token"].as_str().unwrap().into(),
        )
    }
    async fn fixture(&self) -> (String, String, String, String, String) {
        let (_, alice) = self.user("alice").await;
        let (bob_id, bob) = self.user("bob").await;
        let g = self
            .request(
                Method::POST,
                "/v1/guilds",
                &alice,
                json!({"name":"Rust club"}),
                201,
            )
            .await;
        let guild = g["id"].as_str().unwrap().to_owned();
        self.request(
            Method::PUT,
            &format!("/v1/guilds/{guild}/members/{bob_id}"),
            &alice,
            json!({"role":"member"}),
            200,
        )
        .await;
        let c = self
            .request(
                Method::POST,
                &format!("/v1/guilds/{guild}/channels"),
                &alice,
                json!({"name":"general"}),
                201,
            )
            .await;
        (alice, bob, bob_id, guild, c["id"].as_str().unwrap().into())
    }
    async fn post(&self, channel: &str, token: &str, body: &str) -> Value {
        self.request(
            Method::POST,
            &format!("/v1/channels/{channel}/messages"),
            token,
            json!({"body":body,"client_nonce":Uuid::new_v4()}),
            201,
        )
        .await
    }
    async fn finish(self) {
        for task in self.tasks {
            task.abort();
            let _ = task.await;
        }
        self.state.db.close().await;
        sqlx::query(&format!("DROP DATABASE {} WITH (FORCE)", self.db_name))
            .execute(&self.admin)
            .await
            .unwrap();
        self.admin.close().await;
    }
}
async fn serve(state: AppState) -> (String, JoinHandle<()>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let base = format!("http://{}", listener.local_addr().unwrap());
    let task = tokio::spawn(async move {
        axum::serve(listener, router(state)).await.unwrap();
    });
    (base, task)
}
async fn socket(base: &str, channel: &str, token: &str) -> Socket {
    let mut request = format!(
        "{}/v1/channels/{channel}/ws",
        base.replace("http://", "ws://")
    )
    .into_client_request()
    .unwrap();
    request
        .headers_mut()
        .insert("authorization", format!("Bearer {token}").parse().unwrap());
    connect_async(request).await.unwrap().0
}
async fn event(socket: &mut Socket, kind: &str) -> Value {
    timeout(Duration::from_secs(5), async {
        loop {
            match socket.next().await.expect("socket closed").unwrap() {
                Message::Text(text) => {
                    let value: Value = serde_json::from_str(&text).unwrap();
                    if value["type"] == kind {
                        return value;
                    }
                }
                Message::Ping(bytes) => {
                    socket.send(Message::Pong(bytes)).await.unwrap();
                }
                other => panic!("unexpected frame: {other:?}"),
            }
        }
    })
    .await
    .expect("event timeout")
}

#[tokio::test]
#[ignore = "requires PostgreSQL and Redis; see README"]
async fn authentication_roles_and_tenant_isolation() {
    let app = TestApp::new().await;
    let (alice, bob, bob_id, guild, channel) = app.fixture().await;
    let (_, outsider) = app.user("mallory").await;
    app.request(Method::GET, "/v1/guilds", "bad", json!(null), 401)
        .await;
    app.request(
        Method::POST,
        "/v1/users",
        "",
        json!({"handle":"ALICE"}),
        409,
    )
    .await;
    app.request(
        Method::GET,
        &format!("/v1/channels/{channel}/messages"),
        &outsider,
        json!(null),
        404,
    )
    .await;
    app.request(
        Method::POST,
        &format!("/v1/guilds/{guild}/channels"),
        &bob,
        json!({"name":"forbidden"}),
        403,
    )
    .await;
    app.request(
        Method::PUT,
        &format!("/v1/guilds/{guild}/members/{bob_id}"),
        &alice,
        json!({"role":"viewer"}),
        200,
    )
    .await;
    app.request(
        Method::POST,
        &format!("/v1/channels/{channel}/messages"),
        &bob,
        json!({"body":"no","client_nonce":Uuid::new_v4()}),
        403,
    )
    .await;
    app.request(
        Method::GET,
        &format!("/v1/channels/{channel}/messages"),
        &bob,
        json!(null),
        200,
    )
    .await;
    let stored: String = sqlx::query_scalar("SELECT token_hash FROM users WHERE handle='alice'")
        .fetch_one(&app.state.db)
        .await
        .unwrap();
    assert_eq!(stored.len(), 64);
    assert_ne!(stored, alice);
    app.finish().await;
}

#[tokio::test]
#[ignore = "requires PostgreSQL and Redis; see README"]
async fn concurrent_writes_and_retries_have_one_channel_order() {
    let app = TestApp::new().await;
    let (alice, _, _, _, channel) = app.fixture().await;
    let nonce = Uuid::new_v4();
    let mut jobs = Vec::new();
    for _ in 0..12 {
        let client = app.client.clone();
        let token = alice.clone();
        let url = format!("{}/v1/channels/{channel}/messages", app.base);
        jobs.push(tokio::spawn(async move {
            let r = client
                .post(url)
                .bearer_auth(token)
                .json(&json!({"body":"one logical message","client_nonce":nonce}))
                .send()
                .await
                .unwrap();
            assert!(r.status().is_success());
            r.json::<Value>().await.unwrap()
        }));
    }
    for job in jobs {
        assert_eq!(job.await.unwrap()["seq"], "1");
    }
    app.request(
        Method::POST,
        &format!("/v1/channels/{channel}/messages"),
        &alice,
        json!({"body":"changed","client_nonce":nonce}),
        409,
    )
    .await;
    let jobs: Vec<_> = (0..20)
        .map(|i| {
            let client = app.client.clone();
            let token = alice.clone();
            let url = format!("{}/v1/channels/{channel}/messages", app.base);
            tokio::spawn(async move {
                let r = client
                    .post(url)
                    .bearer_auth(token)
                    .json(&json!({"body":format!("m{i}"),"client_nonce":Uuid::new_v4()}))
                    .send()
                    .await
                    .unwrap();
                assert_eq!(r.status(), 201);
                r.json::<Value>().await.unwrap()["seq"]
                    .as_str()
                    .unwrap()
                    .parse::<i64>()
                    .unwrap()
            })
        })
        .collect();
    let mut seqs = Vec::new();
    for job in jobs {
        seqs.push(job.await.unwrap());
    }
    seqs.sort();
    assert_eq!(seqs, (2..=21).collect::<Vec<_>>());
    let count: i64 = sqlx::query_scalar("SELECT count(*) FROM outbox")
        .fetch_one(&app.state.db)
        .await
        .unwrap();
    assert_eq!(count, 21);
    app.finish().await;
}

#[tokio::test]
#[ignore = "requires PostgreSQL and Redis; see README"]
async fn history_reconnect_and_monotonic_unread_cursors() {
    let app = TestApp::new().await;
    let (alice, bob, _, guild, channel) = app.fixture().await;
    for i in 1..=7 {
        app.post(&channel, &alice, &format!("m{i}")).await;
    }
    let path = format!("/v1/channels/{channel}/messages");
    let p1 = app
        .request(
            Method::GET,
            &format!("{path}?limit=3"),
            &bob,
            json!(null),
            200,
        )
        .await;
    assert_eq!(p1["next_cursor"], "5");
    app.post(&channel, &alice, "arrives during pagination")
        .await;
    let p2 = app
        .request(
            Method::GET,
            &format!("{path}?before=5&limit=3"),
            &bob,
            json!(null),
            200,
        )
        .await;
    assert_eq!(p2["messages"][0]["seq"], "4");
    assert_eq!(p2["next_cursor"], "2");
    let catchup = app
        .request(
            Method::GET,
            &format!("{path}?after=6"),
            &bob,
            json!(null),
            200,
        )
        .await;
    assert_eq!(
        catchup["messages"]
            .as_array()
            .unwrap()
            .iter()
            .map(|m| m["seq"].as_str().unwrap())
            .collect::<Vec<_>>(),
        vec!["7", "8"]
    );
    for seq in ["6", "2"] {
        let r = app
            .request(
                Method::PUT,
                &format!("/v1/channels/{channel}/read"),
                &bob,
                json!({"seq":seq}),
                200,
            )
            .await;
        assert_eq!(r["last_read_seq"], "6");
    }
    app.request(
        Method::PUT,
        &format!("/v1/channels/{channel}/read"),
        &bob,
        json!({"seq":"999"}),
        422,
    )
    .await;
    let c = app
        .request(
            Method::GET,
            &format!("/v1/guilds/{guild}/channels"),
            &bob,
            json!(null),
            200,
        )
        .await;
    assert_eq!(c["channels"][0]["unread_count"], "2");
    app.request(
        Method::GET,
        &format!("{path}?before=3&after=0"),
        &bob,
        json!(null),
        422,
    )
    .await;
    app.request(
        Method::POST,
        &path,
        &alice,
        json!({"body":"🦀".repeat(2001),"client_nonce":Uuid::new_v4()}),
        422,
    )
    .await;
    assert_eq!(
        app.post(&channel, &alice, &"🦀".repeat(2000)).await["seq"],
        "9"
    );
    app.finish().await;
}

#[tokio::test]
#[ignore = "requires PostgreSQL and Redis; see README"]
async fn cross_gateway_delivery_presence_and_revocation() {
    let mut app = TestApp::new().await;
    let (alice, bob, bob_id, guild, channel) = app.fixture().await;
    app.tasks
        .extend(realtime::start_workers(app.state.clone()).await.unwrap());
    let replica = AppState::connect(&app.db_url, &app.state.redis_url)
        .await
        .unwrap();
    let workers = realtime::start_workers(replica.clone()).await.unwrap();
    app.tasks.extend(workers);
    let (base, task) = serve(replica.clone()).await;
    app.tasks.push(task);
    let mut ws = socket(&base, &channel, &bob).await;
    assert_eq!(event(&mut ws, "ready").await["last_seq"], "0");
    app.post(&channel, &alice, "cross-process").await;
    assert_eq!(
        event(&mut ws, "message.created").await["message"]["body"],
        "cross-process"
    );
    let m = app
        .request(
            Method::GET,
            &format!("/v1/guilds/{guild}/members"),
            &alice,
            json!(null),
            200,
        )
        .await;
    assert!(
        m["members"]
            .as_array()
            .unwrap()
            .iter()
            .find(|m| m["id"] == bob_id)
            .unwrap()["online"]
            .as_bool()
            .unwrap()
    );
    ws.send(Message::Text(json!({"type":"typing"}).to_string().into()))
        .await
        .unwrap();
    assert_eq!(event(&mut ws, "typing").await["user_id"], bob_id);
    app.request(
        Method::DELETE,
        &format!("/v1/guilds/{guild}/members/{bob_id}"),
        &alice,
        json!(null),
        204,
    )
    .await;
    app.post(&channel, &alice, "must not leak").await;
    timeout(Duration::from_secs(5), async {
        while let Some(Ok(frame)) = ws.next().await {
            match frame {
                Message::Close(_) => break,
                Message::Ping(p) => {
                    let _ = ws.send(Message::Pong(p)).await;
                }
                Message::Text(t) => {
                    let v: Value = serde_json::from_str(&t).unwrap();
                    assert_ne!(v["type"], "message.created");
                }
                _ => {}
            }
        }
    })
    .await
    .unwrap();
    app.request(
        Method::GET,
        &format!("/v1/channels/{channel}/messages"),
        &bob,
        json!(null),
        404,
    )
    .await;
    drop(ws);
    replica.db.close().await;
    app.finish().await;
}

#[tokio::test]
#[ignore = "requires PostgreSQL and Redis; see README"]
async fn outbox_survives_restart_and_rate_limit_rolls_back() {
    let app = TestApp::new().await;
    let (alice, _, _, _, channel) = app.fixture().await;
    app.post(&channel, &alice, "durable before publisher starts")
        .await;
    let reconnected = AppState::connect(&app.db_url, &app.state.redis_url)
        .await
        .unwrap();
    let count = realtime::publish_batch(&reconnected).await.unwrap();
    assert_eq!(count, 1);
    assert_eq!(realtime::publish_batch(&reconnected).await.unwrap(), 0);
    let author: Uuid = sqlx::query_scalar("SELECT id FROM users WHERE handle='alice'")
        .fetch_one(&app.state.db)
        .await
        .unwrap();
    let _: () = redis::cmd("SET")
        .arg(format!("discord:rate:{author}"))
        .arg(60)
        .arg("EX")
        .arg(60)
        .query_async(&mut app.state.redis.clone())
        .await
        .unwrap();
    app.request(
        Method::POST,
        &format!("/v1/channels/{channel}/messages"),
        &alice,
        json!({"body":"limited","client_nonce":Uuid::new_v4()}),
        429,
    )
    .await;
    let seq: i64 = sqlx::query_scalar("SELECT last_seq FROM channels WHERE id=$1")
        .bind(channel.parse::<Uuid>().unwrap())
        .fetch_one(&app.state.db)
        .await
        .unwrap();
    assert_eq!(seq, 1);
    reconnected.db.close().await;
    app.finish().await;
}

#[tokio::test]
#[ignore = "requires PostgreSQL and Redis; see README"]
async fn failed_outbox_insert_rolls_back_message_and_sequence() {
    let app = TestApp::new().await;
    let (alice, _, _, _, channel) = app.fixture().await;
    sqlx::raw_sql("CREATE FUNCTION reject_outbox() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'injected outbox failure'; END $$; CREATE TRIGGER reject_outbox BEFORE INSERT ON outbox FOR EACH ROW EXECUTE FUNCTION reject_outbox();")
        .execute(&app.state.db).await.unwrap();
    let nonce = Uuid::new_v4();
    let body = json!({"body": "must commit atomically", "client_nonce": nonce});
    let path = format!("/v1/channels/{channel}/messages");
    app.request(Method::POST, &path, &alice, body.clone(), 503)
        .await;
    let count: i64 = sqlx::query_scalar("SELECT count(*) FROM messages")
        .fetch_one(&app.state.db)
        .await
        .unwrap();
    assert_eq!(count, 0);
    sqlx::query("DROP TRIGGER reject_outbox ON outbox")
        .execute(&app.state.db)
        .await
        .unwrap();
    let retry = app.request(Method::POST, &path, &alice, body, 201).await;
    assert_eq!(retry["seq"], "1");
    app.finish().await;
}

#[tokio::test]
#[ignore = "requires PostgreSQL and Redis; see README"]
async fn gateway_buffer_overflow_requires_resync_and_history_recovers() {
    let app = TestApp::new().await;
    let (alice, bob, _, _, channel) = app.fixture().await;
    let mut ws = socket(&app.base, &channel, &bob).await;
    event(&mut ws, "ready").await;
    app.post(&channel, &alice, "recover from durable history")
        .await;
    // No await: deliberately outrun this gateway's bounded broadcast queue.
    for _ in 0..2048 {
        let _ = app
            .state
            .events
            .send(json!({"type":"typing", "channel_id":channel}));
    }
    assert_eq!(
        event(&mut ws, "resync_required").await["type"],
        "resync_required"
    );
    let recovered = app
        .request(
            Method::GET,
            &format!("/v1/channels/{channel}/messages?after=0"),
            &bob,
            json!(null),
            200,
        )
        .await;
    assert_eq!(
        recovered["messages"][0]["body"],
        "recover from durable history"
    );
    drop(ws);
    app.finish().await;
}

#[tokio::test]
#[ignore = "requires PostgreSQL and Redis; see README"]
async fn offline_mentions_are_durable_idempotent_and_permission_scoped() {
    let app = TestApp::new().await;
    let (alice, bob, bob_id, guild, channel) = app.fixture().await;
    let (_, outsider) = app.user("outsider").await;
    let body = json!({"body":"@bob @BOB @outsider please review the Rust gateway", "client_nonce":Uuid::new_v4()});
    let path = format!("/v1/channels/{channel}/messages");
    app.request(Method::POST, &path, &alice, body.clone(), 201)
        .await;
    app.request(Method::POST, &path, &alice, body, 200).await;
    let inbox = app
        .request(
            Method::GET,
            "/v1/notifications?unread=true",
            &bob,
            json!(null),
            200,
        )
        .await;
    assert_eq!(inbox["notifications"].as_array().unwrap().len(), 1);
    let id = inbox["notifications"][0]["id"].as_str().unwrap();
    let others = app
        .request(
            Method::GET,
            "/v1/notifications",
            &outsider,
            json!(null),
            200,
        )
        .await;
    assert!(others["notifications"].as_array().unwrap().is_empty());
    app.request(
        Method::PUT,
        &format!("/v1/notifications/{id}/read"),
        &outsider,
        json!(null),
        404,
    )
    .await;
    for _ in 0..2 {
        app.request(
            Method::PUT,
            &format!("/v1/notifications/{id}/read"),
            &bob,
            json!(null),
            204,
        )
        .await;
    }
    let inbox = app
        .request(
            Method::GET,
            "/v1/notifications?unread=true",
            &bob,
            json!(null),
            200,
        )
        .await;
    assert!(inbox["notifications"].as_array().unwrap().is_empty());
    app.request(
        Method::DELETE,
        &format!("/v1/guilds/{guild}/members/{bob_id}"),
        &alice,
        json!(null),
        204,
    )
    .await;
    let inbox = app
        .request(Method::GET, "/v1/notifications", &bob, json!(null), 200)
        .await;
    assert!(inbox["notifications"].as_array().unwrap().is_empty());
    app.finish().await;
}

#[tokio::test]
#[ignore = "requires PostgreSQL and Redis; see README"]
async fn search_is_indexed_paginated_and_channel_scoped() {
    let app = TestApp::new().await;
    let (alice, bob, _, _, channel) = app.fixture().await;
    let (_, outsider) = app.user("outsider").await;
    for body in ["Rust gateway one", "unrelated storage", "Rust gateway two"] {
        app.post(&channel, &alice, body).await;
    }
    let path = format!("/v1/channels/{channel}/search?q=rust%20gateway&limit=1");
    let first = app
        .request(Method::GET, &path, &bob, json!(null), 200)
        .await;
    assert_eq!(first["messages"][0]["seq"], "3");
    assert_eq!(first["next_cursor"], "3");
    let second = app
        .request(
            Method::GET,
            &format!("{path}&before=3"),
            &bob,
            json!(null),
            200,
        )
        .await;
    assert_eq!(second["messages"][0]["seq"], "1");
    assert!(second["next_cursor"].is_null());
    app.request(Method::GET, &path, &outsider, json!(null), 404)
        .await;
    let literal = app
        .request(
            Method::GET,
            &format!("/v1/channels/{channel}/search?q=%27%20OR%201%3D1%20--"),
            &bob,
            json!(null),
            200,
        )
        .await;
    assert!(literal["messages"].as_array().unwrap().is_empty());
    app.finish().await;
}

#[tokio::test]
#[ignore = "requires PostgreSQL and Redis; see README"]
async fn presence_tracks_multiple_sessions_and_member_pages() {
    let app = TestApp::new().await;
    let (alice, bob, bob_id, guild, channel) = app.fixture().await;
    let mut first = socket(&app.base, &channel, &bob).await;
    let mut second = socket(&app.base, &channel, &bob).await;
    event(&mut first, "ready").await;
    event(&mut second, "ready").await;
    first.close(None).await.unwrap();
    let page = app
        .request(
            Method::GET,
            &format!("/v1/guilds/{guild}/members?limit=1"),
            &alice,
            json!(null),
            200,
        )
        .await;
    assert_eq!(page["members"][0]["handle"], "alice");
    assert_eq!(page["next_cursor"], "alice");
    let page = app
        .request(
            Method::GET,
            &format!("/v1/guilds/{guild}/members?after=alice&limit=1"),
            &alice,
            json!(null),
            200,
        )
        .await;
    assert_eq!(page["members"][0]["id"], bob_id);
    assert_eq!(page["members"][0]["online"], true);
    assert!(page["next_cursor"].is_null());
    second.close(None).await.unwrap();
    // Cleanup is asynchronous: wait for both session entries to be removed.
    timeout(Duration::from_secs(3), async {
        loop {
            let page = app
                .request(
                    Method::GET,
                    &format!("/v1/guilds/{guild}/members?after=alice"),
                    &alice,
                    json!(null),
                    200,
                )
                .await;
            if page["members"][0]["online"] == false {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    // A crashed session may leave an old entry, but it must not imply online.
    let _: i64 = redis::cmd("ZADD")
        .arg(format!("discord:presence:{bob_id}"))
        .arg(chrono::Utc::now().timestamp() - 120)
        .arg("crashed-session")
        .query_async(&mut app.state.redis.clone())
        .await
        .unwrap();
    let page = app
        .request(
            Method::GET,
            &format!("/v1/guilds/{guild}/members?after=alice"),
            &alice,
            json!(null),
            200,
        )
        .await;
    assert_eq!(page["members"][0]["online"], false);
    let _: i64 = redis::cmd("DEL")
        .arg(format!("discord:presence:{bob_id}"))
        .query_async(&mut app.state.redis.clone())
        .await
        .unwrap();
    app.finish().await;
}

#[tokio::test]
#[ignore = "requires PostgreSQL and Redis; see README"]
async fn publish_before_database_commit_failure_repeats_same_event_identity() {
    let app = TestApp::new().await;
    let (alice, _, _, _, channel) = app.fixture().await;
    let redis = redis::Client::open(app.state.redis_url.as_str()).unwrap();
    let mut sub = redis.get_async_pubsub().await.unwrap();
    sub.subscribe("discord:events").await.unwrap();
    let mut events = sub.on_message();
    app.post(&channel, &alice, "at least once").await;
    sqlx::raw_sql("CREATE FUNCTION reject_outbox_delete() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'injected commit window failure'; END $$; CREATE TRIGGER reject_outbox_delete BEFORE DELETE ON outbox FOR EACH ROW EXECUTE FUNCTION reject_outbox_delete();")
        .execute(&app.state.db).await.unwrap();
    assert!(realtime::publish_batch(&app.state).await.is_err());
    let first = timeout(Duration::from_secs(3), events.next())
        .await
        .unwrap()
        .unwrap();
    let first: Value = serde_json::from_str(&first.get_payload::<String>().unwrap()).unwrap();
    assert_eq!(first["message"]["seq"], "1");
    sqlx::query("DROP TRIGGER reject_outbox_delete ON outbox")
        .execute(&app.state.db)
        .await
        .unwrap();
    assert_eq!(realtime::publish_batch(&app.state).await.unwrap(), 1);
    let retry = timeout(Duration::from_secs(3), events.next())
        .await
        .unwrap()
        .unwrap();
    let retry: Value = serde_json::from_str(&retry.get_payload::<String>().unwrap()).unwrap();
    assert_eq!(first, retry);
    assert_eq!(realtime::publish_batch(&app.state).await.unwrap(), 0);
    drop(events);
    drop(sub);
    app.finish().await;
}

#[tokio::test]
#[ignore = "requires PostgreSQL and Redis; see README"]
async fn metrics_distinguish_acceptance_retries_backlog_and_socket_lifecycle() {
    let app = TestApp::new().await;
    let (alice, bob, _, _, channel) = app.fixture().await;
    let body = json!({"body":"measure once", "client_nonce":Uuid::new_v4()});
    let path = format!("/v1/channels/{channel}/messages");
    app.request(Method::POST, &path, &alice, body.clone(), 201)
        .await;
    app.request(Method::POST, &path, &alice, body, 200).await;
    let mut ws = socket(&app.base, &channel, &bob).await;
    event(&mut ws, "ready").await;
    let metrics = app
        .client
        .get(format!("{}/metrics", app.base))
        .send()
        .await
        .unwrap();
    assert!(
        metrics.headers()["content-type"]
            .to_str()
            .unwrap()
            .starts_with("text/plain")
    );
    let metrics = metrics.text().await.unwrap();
    for line in [
        "discord_messages_accepted_total 1",
        "discord_message_replays_total 1",
        "discord_active_sockets 1",
        "discord_outbox_pending 1",
        "discord_metrics_database_available 1",
    ] {
        assert!(
            metrics.lines().any(|actual| actual == line),
            "missing {line}: {metrics}"
        );
    }
    assert!(metrics.contains("discord_http_duration_seconds_bucket{le=\"+Inf\"}"));
    assert!(!metrics.contains(&alice));
    assert!(!metrics.contains(&channel));
    ws.close(None).await.unwrap();
    timeout(Duration::from_secs(3), async {
        while app
            .state
            .metrics
            .active_sockets
            .load(std::sync::atomic::Ordering::Relaxed)
            > 0
        {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    app.finish().await;
}

#[tokio::test]
#[ignore = "requires PostgreSQL and Redis; see README"]
async fn concurrent_rate_limit_across_channels_preserves_history() {
    let app = TestApp::new().await;
    let (alice, _, _, guild, first) = app.fixture().await;
    let mut channels = vec![first];
    for i in 1..4 {
        let channel = app
            .request(
                Method::POST,
                &format!("/v1/guilds/{guild}/channels"),
                &alice,
                json!({"name":format!("channel-{i}")}),
                201,
            )
            .await;
        channels.push(channel["id"].as_str().unwrap().to_owned());
    }
    let jobs: Vec<_> = (0..64)
        .map(|i| {
            let client = app.client.clone();
            let token = alice.clone();
            let url = format!("{}/v1/channels/{}/messages", app.base, channels[i % 4]);
            tokio::spawn(async move {
                client
                    .post(url)
                    .bearer_auth(token)
                    .json(&json!({"body":"quota race","client_nonce":Uuid::new_v4()}))
                    .send()
                    .await
                    .unwrap()
                    .status()
                    .as_u16()
            })
        })
        .collect();
    let mut accepted = 0;
    let mut limited = 0;
    for job in jobs {
        match job.await.unwrap() {
            201 => accepted += 1,
            429 => limited += 1,
            status => panic!("unexpected status {status}"),
        }
    }
    assert_eq!((accepted, limited), (60, 4));
    let mut total = 0;
    for channel in channels {
        let page = app
            .request(
                Method::GET,
                &format!("/v1/channels/{channel}/messages?after=0&limit=100"),
                &alice,
                json!(null),
                200,
            )
            .await;
        let messages = page["messages"].as_array().unwrap();
        total += messages.len();
        for (index, message) in messages.iter().enumerate() {
            assert_eq!(message["seq"], (index + 1).to_string());
        }
    }
    assert_eq!(total, 60);
    app.finish().await;
}

#[tokio::test]
#[ignore = "requires PostgreSQL and Redis; see README"]
async fn shutdown_closes_live_sockets_and_does_not_miss_late_upgrades() {
    let app = TestApp::new().await;
    let (_, bob, _, _, channel) = app.fixture().await;
    let mut ws = socket(&app.base, &channel, &bob).await;
    event(&mut ws, "ready").await;
    app.state.shutdown.send_replace(true);
    event(&mut ws, "resync_required").await;
    let mut late = socket(&app.base, &channel, &bob).await;
    let frame = timeout(Duration::from_secs(3), late.next()).await.unwrap();
    assert!(!matches!(frame, Some(Ok(Message::Text(_)))));
    drop(ws);
    drop(late);
    app.finish().await;
}
