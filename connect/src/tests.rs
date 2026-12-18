use super::*;
use iroh::{
    Endpoint, EndpointAddr, RelayMode,
    endpoint::{Connection, RecvStream, presets},
};
use iroh_relay::tls::CaTlsConfig;
use std::time::Duration;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::TcpListener,
    time::timeout,
};
use transport::{ALPN, PairRequest};

async fn send(connection: &Connection, message: &[u8]) -> Result<RecvStream> {
    let (mut send, recv) = connection.open_bi().await?;
    send.write_all(message).await?;
    send.finish()?;
    Ok(recv)
}

async fn pair(connection: &Connection, invite: &Value) -> Result<Vec<u8>> {
    let mut message = vec![b'P'];
    serde_json::to_writer(
        &mut message,
        &PairRequest {
            name: "Phone".into(),
            code: invite["code"].as_str().unwrap().into(),
        },
    )?;
    Ok(send(connection, &message).await?.read_to_end(64).await?)
}

#[tokio::test]
async fn direct_stream_is_private_and_revocation_interrupts_playback() -> Result<()> {
    timeout(Duration::from_secs(15), direct_stream()).await?
}

async fn direct_stream() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let mut registry = state::Registry::open(dir.path().into())?;
    registry.configure(true, None)?;
    let invite = registry.invite()?;
    let server = Endpoint::builder(presets::Minimal)
        .secret_key(registry.key())
        .alpns(vec![ALPN.to_vec()])
        .bind()
        .await?;
    let port = server
        .bound_sockets()
        .into_iter()
        .find(|s| s.is_ipv4())
        .unwrap()
        .port();
    let addr = EndpointAddr::new(server.id()).with_ip_addr(([127, 0, 0, 1], port).into());
    let registry = Arc::new(Mutex::new(registry));
    let backend = TcpListener::bind("127.0.0.1:0").await?;
    let listener = tokio::spawn(transport::listen(
        server,
        registry.clone(),
        backend.local_addr()?,
    ));
    let phone = Endpoint::bind(presets::Minimal).await?;
    let peer = phone.connect(addr.clone(), ALPN).await?;
    let other = Endpoint::bind(presets::Minimal).await?;
    let unpaired = other.connect(addr.clone(), ALPN).await?;
    let request = b"HGET /api/v1/books/5/audio?track=2 HTTP/1.1\r\nHost: attacker\r\nAuthorization: Bearer test\r\nX-Forwarded-For: fake\r\nRange: bytes=100-199\r\n\r\n";
    let _ = send(&unpaired, request).await?;
    unpaired.closed().await;
    assert_eq!(pair(&peer, &invite).await?, b"OK");
    let replay = other.connect(addr.clone(), ALPN).await?;
    assert_ne!(pair(&replay, &invite).await.unwrap_or_default(), b"OK");
    let mut blocked = send(&peer, b"HGET / HTTP/1.1\r\nHost: example.org\r\n\r\n").await?;
    assert!(
        blocked
            .read_to_end(1024)
            .await
            .unwrap_or_default()
            .is_empty()
    );

    let body = r#"{"clientKind":"native","username":"reader","password":"example"}"#;
    let login = format!(
        "HPOST /api/v1/auth/login HTTP/1.1\r\nHost: books\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    );
    let mut reply = send(&peer, login.as_bytes()).await?;
    let (mut auth, _) = backend.accept().await?;
    let mut received = Vec::new();
    while !received.ends_with(body.as_bytes()) {
        received.push(auth.read_u8().await?);
    }
    assert!(received.starts_with(b"POST /api/v1/auth/login HTTP/1.1"));
    auth.write_all(b"HTTP/1.1 401 Unauthorized\r\nContent-Length: 0\r\n\r\n")
        .await?;
    assert!(reply.read_to_end(1024).await?.starts_with(b"HTTP/1.1 401"));

    peer.close(0u32.into(), b"reconnect");
    let peer = phone.connect(addr.clone(), ALPN).await?;
    let mut response = send(&peer, request).await?;
    let (mut upstream, _) = backend.accept().await?;
    let mut head = String::new();
    let mut reader = BufReader::new(&mut upstream);
    while !head.ends_with("\r\n\r\n") {
        assert_ne!(reader.read_line(&mut head).await?, 0);
    }
    let head = head.to_ascii_lowercase();
    assert!(head.starts_with("get /api/v1/books/5/audio?track=2 http/1.1"));
    assert!(head.contains("authorization: bearer test"));
    assert!(head.contains("range: bytes=100-199"));
    assert!(!head.contains("attacker") && !head.contains("forwarded"));
    upstream.write_all(b"HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 100-199/200\r\nContent-Length: 100\r\n\r\nstart").await?;
    let mut prefix = vec![];
    while !prefix.ends_with(b"start") {
        prefix.push(response.read_u8().await?);
    }
    assert!(
        String::from_utf8(prefix)?
            .to_lowercase()
            .contains("content-range: bytes 100-199/200")
    );
    registry.lock().await.revoke(&phone.id().to_string())?;
    assert!(response.read_u8().await.is_err());
    peer.closed().await;
    let denied = phone.connect(addr, ALPN).await?;
    let _ = send(&denied, request).await?;
    denied.closed().await;
    assert!(
        timeout(Duration::from_millis(100), backend.accept())
            .await
            .is_err()
    );
    listener.abort();
    Ok(())
}

#[tokio::test]
async fn pairing_over_a_local_relay_survives_restart() -> Result<()> {
    timeout(Duration::from_secs(15), async {
        let (map, url, _relay) = iroh::test_utils::run_relay_server().await?;
        // Only this loopback test relay has a self-signed certificate.
        let builder = || {
            Endpoint::builder(presets::Minimal)
                .clear_ip_transports()
                .relay_mode(RelayMode::Custom(map.clone()))
                .ca_tls_config(CaTlsConfig::insecure_skip_verify())
        };
        let dir = tempfile::tempdir()?;
        let mut registry = state::Registry::open(dir.path().into())?;
        registry.configure(true, Some(url.to_string()))?;
        let invite = registry.invite()?;
        let id = registry.key().public();
        let server = builder()
            .secret_key(registry.key())
            .alpns(vec![ALPN.to_vec()])
            .bind()
            .await?;
        server.online().await;
        let address = EndpointAddr::new(id).with_relay_url(url);
        let listener = tokio::spawn(transport::listen(
            server,
            Arc::new(Mutex::new(registry)),
            "127.0.0.1:1".parse()?,
        ));
        let phone = builder().bind().await?;
        let peer = phone.connect(address, ALPN).await?;
        assert_eq!(pair(&peer, &invite).await?, b"OK");
        peer.close(0u32.into(), b"done");
        listener.abort();
        let _ = listener.await;
        phone.close().await;
        let restored = state::Registry::open(dir.path().into())?;
        assert_eq!(restored.key().public(), id);
        assert!(restored.access(&phone.id().to_string()).is_some());
        assert_eq!(restored.status()["invitationId"], Value::Null);
        Ok::<(), anyhow::Error>(())
    })
    .await?
}
