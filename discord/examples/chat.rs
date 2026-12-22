//! A native terminal client demonstrating retry-safe posting and gap recovery.
//! CHAT_TOKEN=... CHANNEL_ID=... cargo run --example chat
use anyhow::{Context, bail};
use futures_util::{SinkExt, StreamExt};
use reqwest::Client;
use serde_json::{Value, json};
use std::time::Duration;
use tokio::{
    io::{AsyncBufReadExt, BufReader},
    time::{sleep, timeout},
};
use tokio_tungstenite::{
    connect_async,
    tungstenite::{Message, client::IntoClientRequest},
};
use uuid::Uuid;

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let base = std::env::var("API_URL")
        .unwrap_or_else(|_| "http://127.0.0.1:8099".into())
        .trim_end_matches('/')
        .to_owned();
    let token = std::env::var("CHAT_TOKEN").context("set CHAT_TOKEN to a registration token")?;
    let channel = std::env::var("CHANNEL_ID").context("set CHANNEL_ID")?;
    Uuid::parse_str(&channel).context("CHANNEL_ID must be a UUID")?;
    let mut cursor = std::env::var("AFTER_SEQ")
        .unwrap_or_else(|_| "0".into())
        .parse::<i64>()?;
    if cursor < 0 {
        bail!("AFTER_SEQ must be nonnegative");
    }
    let client = Client::builder().timeout(Duration::from_secs(10)).build()?;
    let endpoint = format!("{base}/v1/channels/{channel}");
    let ws_url = format!(
        "{}/ws",
        endpoint
            .replacen("http://", "ws://", 1)
            .replacen("https://", "wss://", 1)
    );
    let mut lines = BufReader::new(tokio::io::stdin()).lines();
    let mut backoff = 1;
    eprintln!(
        "Type a message and press Enter. /quit exits. Use another terminal for a second user."
    );
    'reconnect: loop {
        let mut request = ws_url.clone().into_client_request()?;
        request
            .headers_mut()
            .insert("authorization", format!("Bearer {token}").parse()?);
        let connected = timeout(Duration::from_secs(10), connect_async(request)).await;
        let mut socket = match connected {
            Ok(Ok((socket, _))) => socket,
            Ok(Err(tokio_tungstenite::tungstenite::Error::Http(response)))
                if [401, 403, 404].contains(&response.status().as_u16()) =>
            {
                bail!("socket access denied: {}", response.status())
            }
            other => {
                eprintln!(
                    "Connection unavailable; retrying in {backoff}s ({})",
                    match other {
                        Err(_) => "timeout",
                        _ => "handshake failed",
                    }
                );
                sleep(Duration::from_secs(backoff)).await;
                backoff = (backoff * 2).min(30);
                continue;
            }
        };
        backoff = 1;
        loop {
            tokio::select! {
                incoming=socket.next()=>{
                    match incoming {
                        Some(Ok(Message::Text(text)))=>{
                            let event:Value=serde_json::from_str(&text)?;
                            let kind=event["type"].as_str().unwrap_or("");
                            if kind=="resync_required" {eprintln!("Gateway requested resync");break;}
                            let target=match kind {
                                "ready"|"heartbeat"=>sequence(&event["last_seq"])?,
                                "message.created"=>sequence(&event["message"]["seq"])?,
                                "typing"=>{eprintln!("{} is typing…",event["user_id"]);continue;},
                                _=>continue,
                            };
                            // Use canonical history instead of directly appending
                            // events. This small client trades extra reads for a
                            // particularly clear deduplication/recovery path.
                            if target>=cursor && let Err(error)=catch_up(&client,&endpoint,&token,&mut cursor,target).await {
                                eprintln!("Catch-up failed: {error}; reconnecting from {cursor}");break;
                            }
                        }
                        Some(Ok(Message::Ping(bytes)))=>{
                            let sent = socket.send(Message::Pong(bytes)).await;
                            if sent.is_err(){break;}
                        },
                        Some(Ok(Message::Close(_)))|Some(Err(_))|None=>break,
                        _=>{},
                    }
                }
                line=lines.next_line()=>{
                    match line? {
                        Some(body) if body=="/quit"=>{let _=socket.close(None).await;break 'reconnect;},
                        Some(body) if !body.trim().is_empty()=>{
                            if let Err(error)=post(&client,&endpoint,&token,&body).await {eprintln!("{error}");}
                        }
                        None=>{let _=socket.close(None).await;break 'reconnect;},
                        _=>{},
                    }
                }
                _=sleep(Duration::from_secs(60))=>{eprintln!("No server traffic; reconnecting");break;}
            }
        }
        sleep(Duration::from_secs(backoff)).await;
        backoff = (backoff * 2).min(30);
    }
    eprintln!("Resume this client with AFTER_SEQ={cursor}");
    Ok(())
}

fn sequence(value: &Value) -> anyhow::Result<i64> {
    value
        .as_str()
        .context("missing string sequence")?
        .parse()
        .context("invalid sequence")
}

async fn catch_up(
    client: &Client,
    endpoint: &str,
    token: &str,
    cursor: &mut i64,
    target: i64,
) -> anyhow::Result<()> {
    while *cursor < target {
        let page: Value = client
            .get(format!("{endpoint}/messages?after={cursor}&limit=100"))
            .bearer_auth(token)
            .send()
            .await?
            .error_for_status()?
            .json()
            .await?;
        let messages = page["messages"].as_array().context("missing history")?;
        if messages.is_empty() {
            bail!("history did not reach advertised sequence {target}");
        }
        for message in messages {
            let next = sequence(&message["seq"])?;
            if next != *cursor + 1 {
                bail!("history gap after {cursor}: received {next}");
            }
            println!(
                "[{}] {}: {}",
                next,
                message["author_id"].as_str().unwrap_or("?"),
                message["body"].as_str().unwrap_or("").escape_debug()
            );
            *cursor = next;
        }
    }
    client
        .put(format!("{endpoint}/read"))
        .bearer_auth(token)
        .json(&json!({"seq":cursor.to_string()}))
        .send()
        .await?
        .error_for_status()?;
    Ok(())
}

async fn post(client: &Client, endpoint: &str, token: &str, body: &str) -> anyhow::Result<()> {
    let nonce = Uuid::new_v4();
    for attempt in 0..3 {
        let result = client
            .post(format!("{endpoint}/messages"))
            .bearer_auth(token)
            .json(&json!({"body":body,"client_nonce":nonce}))
            .send()
            .await;
        match result {
            Ok(response) if response.status().is_success() => return Ok(()),
            Ok(response) if response.status().is_client_error() => bail!(
                "Post rejected: {} {}",
                response.status(),
                response.text().await?
            ),
            _ => {
                sleep(Duration::from_millis(500 * (attempt + 1))).await;
            }
        }
    }
    bail!(
        "Post outcome unknown. Retry the identical body with client_nonce={nonce}; do not use a new nonce."
    )
}
