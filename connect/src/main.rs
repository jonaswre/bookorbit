mod state;
mod transport;

#[cfg(test)]
mod tests;

use anyhow::Result;
use serde::Deserialize;
use serde_json::{Value, json};
use std::net::SocketAddr;
use std::sync::Arc;
use tokio::{
    io::{self, AsyncBufReadExt, BufReader},
    sync::Mutex,
    task::JoinHandle,
};
use transport::SharedRegistry;

#[derive(Deserialize)]
#[serde(tag = "op", rename_all = "camelCase")]
enum Command {
    Status,
    Configure {
        enabled: bool,
        relay: Option<String>,
    },
    Invite,
    Cancel {
        id: String,
    },
    Revoke {
        id: String,
    },
}

struct Sidecar {
    state: SharedRegistry,
    app: SocketAddr,
    listener: Option<JoinHandle<()>>,
}

impl Sidecar {
    async fn configure(&mut self, enabled: bool, relay: Option<String>) -> Result<()> {
        let (key, changed) = {
            let state = self.state.lock().await;
            (
                state.key(),
                enabled != state.enabled() || relay != state.relay(),
            )
        };
        if !changed && self.listener.is_some() == enabled {
            return Ok(());
        }
        let endpoint = if enabled {
            Some(transport::endpoint(key, relay.as_deref()).await?)
        } else {
            None
        };
        if changed {
            self.state.lock().await.configure(enabled, relay)?;
        }
        if let Some(listener) = self.listener.take() {
            listener.abort();
            let _ = listener.await;
        }
        if let Some(endpoint) = endpoint {
            self.listener = Some(tokio::spawn(transport::listen(
                endpoint,
                self.state.clone(),
                self.app,
            )));
        }
        Ok(())
    }

    async fn command(&mut self, line: &str) -> Result<Value> {
        match serde_json::from_str(line)? {
            Command::Configure { enabled, relay } => self.configure(enabled, relay).await?,
            Command::Status => {}
            Command::Invite => return self.state.lock().await.invite(),
            Command::Cancel { id } => self.state.lock().await.cancel(&id),
            Command::Revoke { id } => self.state.lock().await.revoke(&id)?,
        }
        Ok(self.state.lock().await.status())
    }
}

#[tokio::main(worker_threads = 2)]
async fn main() -> Result<()> {
    let mut args = std::env::args().skip(1);
    let directory = args
        .next()
        .ok_or_else(|| anyhow::anyhow!("Missing data directory"))?;
    let app = args
        .next()
        .ok_or_else(|| anyhow::anyhow!("Missing server address"))?
        .parse()?;
    let registry = state::Registry::open(directory.into())?;
    let mut sidecar = Sidecar {
        app,
        state: Arc::new(Mutex::new(registry)),
        listener: None,
    };
    let (enabled, relay) = {
        let state = sidecar.state.lock().await;
        (state.enabled(), state.relay())
    };
    if enabled {
        sidecar.configure(true, relay).await?;
    }

    // Only the parent Nest process owns the control pipe. EOF terminates the sidecar.
    let mut lines = BufReader::new(io::stdin()).lines();
    while let Some(line) = lines.next_line().await? {
        let response = match sidecar.command(&line).await {
            Ok(value) => json!({ "result": value }),
            Err(_) => json!({ "error": true }),
        };
        println!("{response}");
    }
    Ok(())
}
