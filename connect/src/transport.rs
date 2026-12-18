use anyhow::{Result, ensure};
use hyper::{Request, Response, body::Incoming, service::service_fn};
use hyper_util::rt::{TokioIo, TokioTimer};
use iroh::{
    Endpoint, RelayMode, SecretKey,
    endpoint::{Connection, RecvStream, SendStream, presets},
};
use serde::{Deserialize, Serialize};
use std::{net::SocketAddr, sync::Arc, time::Duration};
use tokio::{
    net::TcpStream,
    sync::{Mutex, Semaphore},
    task::JoinSet,
    time::timeout,
};

use crate::state::Registry;

pub type SharedRegistry = Arc<Mutex<Registry>>;

pub const ALPN: &[u8] = b"bookorbit/connect/1";
pub const PAIR: u8 = b'P';
pub const HTTP: u8 = b'H';

#[derive(Serialize, Deserialize)]
pub struct PairRequest {
    pub code: String,
    pub name: String,
}

pub async fn endpoint(key: SecretKey, relay: Option<&str>) -> Result<Endpoint> {
    let builder = if let Some(value) = relay {
        let url = url::Url::parse(value)?;
        ensure!(
            url.scheme() == "https"
                && url.username().is_empty()
                && url.password().is_none()
                && url.query().is_none()
                && url.fragment().is_none()
                && url.path() == "/",
            "Invalid relay"
        );
        Endpoint::builder(presets::Minimal).relay_mode(RelayMode::custom([value.parse()?]))
    } else {
        Endpoint::builder(presets::N0)
    };
    Ok(builder
        .alpns(vec![ALPN.to_vec()])
        .secret_key(key)
        .bind()
        .await?)
}

// Exactly one request per stream. Re-encode HTTP on both hops so a peer can
// never select a TCP destination, tunnel an upgrade or supply proxy headers.
async fn forward(app: SocketAddr, mut request: Request<Incoming>) -> Result<Response<Incoming>> {
    let uri = request.uri();
    ensure!(
        uri.scheme().is_none() && uri.authority().is_none() && uri.path().starts_with("/api/v1/")
    );
    ensure!(matches!(
        request.method().as_str(),
        "GET" | "HEAD" | "POST" | "PUT" | "PATCH" | "DELETE"
    ));
    let headers = request.headers_mut();
    for key in [
        "connection",
        "upgrade",
        "proxy-authorization",
        "proxy-connection",
        "forwarded",
        "x-real-ip",
        "x-forwarded-for",
        "x-forwarded-host",
        "x-forwarded-proto",
        "x-forwarded-port",
        "x-bookorbit-connect",
        "transfer-encoding",
        "te",
        "trailer",
    ] {
        headers.remove(key);
    }
    headers.insert("host", "localhost".parse()?);
    headers.insert("connection", "close".parse()?);
    let io = TcpStream::connect(app).await?;
    let (mut client, connection) = hyper::client::conn::http1::handshake(TokioIo::new(io)).await?;
    tokio::spawn(connection);
    Ok(client.send_request(request).await?)
}

async fn serve_request(app: SocketAddr, send: SendStream, recv: RecvStream) -> Result<()> {
    let stream = TokioIo::new(tokio::io::join(recv, send));
    hyper::server::conn::http1::Builder::new()
        .timer(TokioTimer::new())
        .header_read_timeout(Duration::from_secs(15))
        .half_close(true)
        .keep_alive(false)
        .serve_connection(stream, service_fn(|request| forward(app, request)))
        .await?;
    Ok(())
}

async fn serve_peer(
    connection: Connection,
    registry: SharedRegistry,
    app: SocketAddr,
    slots: Arc<Semaphore>,
) -> Result<()> {
    let id = connection.remote_id().to_string();
    let mut requests = JoinSet::new();
    let (mut send, mut recv) = timeout(Duration::from_secs(15), connection.accept_bi()).await??;
    let mut op = [0];
    timeout(Duration::from_secs(10), recv.read_exact(&mut op)).await??;
    let revoked = match op[0] {
        PAIR => {
            let message = timeout(Duration::from_secs(10), recv.read_to_end(1024)).await??;
            let request = serde_json::from_slice(&message)?;
            let token = registry.lock().await.pair(id, request)?;
            send.write_all(b"OK").await?;
            send.finish()?;
            token
        }
        HTTP => {
            let Some(token) = registry.lock().await.access(&id) else {
                connection.close(1u32.into(), b"pairing required");
                return Ok(());
            };
            let permit = slots.clone().try_acquire_owned()?;
            requests.spawn(async move {
                let _permit = permit;
                serve_request(app, send, recv).await
            });
            token
        }
        _ => anyhow::bail!("Unknown operation"),
    };

    loop {
        tokio::select! {
            biased;
            _ = revoked.cancelled() => {
                connection.close(1u32.into(), b"revoked");
                return Ok(());
            }
            Some(_) = requests.join_next(), if !requests.is_empty() => {}
            stream = connection.accept_bi(), if requests.len() < 32 => {
                let (send, mut recv) = stream?;
                let Ok(permit) = slots.clone().try_acquire_owned() else { continue };
                requests.spawn(async move {
                    let _permit = permit;
                    let mut op = [0];
                    timeout(Duration::from_secs(10), recv.read_exact(&mut op)).await??;
                    ensure!(op[0] == HTTP);
                    serve_request(app, send, recv).await
                });
            }
        }
    }
}

pub async fn listen(endpoint: Endpoint, registry: SharedRegistry, app: SocketAddr) {
    let mut peers = JoinSet::new();
    let slots = Arc::new(Semaphore::new(256));
    loop {
        tokio::select! {
            Some(_) = peers.join_next(), if !peers.is_empty() => {}
            incoming = endpoint.accept() => {
                let Some(incoming) = incoming else { break };
                if peers.len() >= 128 {
                    incoming.refuse();
                    continue;
                }
                let registry = registry.clone();
                let slots = slots.clone();
                peers.spawn(async move {
                    let connection = timeout(Duration::from_secs(15), incoming.into_future()).await??;
                    serve_peer(connection, registry, app, slots).await
                });
            }
        }
    }
}
