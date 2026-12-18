use anyhow::{Result, ensure};
use iroh::SecretKey;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::fs::{self, File};
use std::path::PathBuf;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tempfile::NamedTempFile;
use tokio_util::sync::CancellationToken;

use crate::transport::PairRequest;

const PAIRING_TTL: Duration = Duration::from_secs(300);
const MAX_DEVICES: usize = 256;

#[derive(Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Device {
    id: String,
    name: String,
    paired_at: u64,
    #[serde(skip)]
    revoked: CancellationToken,
}

#[derive(Clone, Serialize, Deserialize)]
struct Settings {
    secret: [u8; 32],
    enabled: bool,
    relay: Option<String>,
    devices: Vec<Device>,
}

struct Invitation {
    code: String,
    id: String,
    deadline: Instant,
}

pub struct Registry {
    directory: PathBuf,
    _lock: File,
    settings: Settings,
    invitation: Option<Invitation>,
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

impl Registry {
    pub fn open(directory: PathBuf) -> Result<Self> {
        fs::create_dir_all(&directory)?;
        let lock = File::create(directory.join("lock"))?;
        lock.try_lock()?;
        let path = directory.join("state.json");
        let settings = if path.try_exists()? {
            serde_json::from_reader(File::open(path)?)?
        } else {
            Settings {
                secret: SecretKey::generate().to_bytes(),
                enabled: false,
                relay: None,
                devices: vec![],
            }
        };
        Ok(Self {
            directory,
            _lock: lock,
            settings,
            invitation: None,
        })
    }

    fn save(&mut self, next: Settings) -> Result<()> {
        let file = NamedTempFile::new_in(&self.directory)?;
        serde_json::to_writer(file.as_file(), &next)?;
        file.as_file().sync_all()?;
        file.persist(self.directory.join("state.json"))?;
        self.settings = next;
        Ok(())
    }

    pub fn key(&self) -> SecretKey {
        SecretKey::from_bytes(&self.settings.secret)
    }

    pub fn enabled(&self) -> bool {
        self.settings.enabled
    }

    pub fn relay(&self) -> Option<String> {
        self.settings.relay.clone()
    }

    pub fn status(&self) -> Value {
        let invitation = self
            .invitation
            .as_ref()
            .filter(|i| Instant::now() < i.deadline);
        json!({
            "enabled": self.enabled(),
            "relay": self.settings.relay,
            "devices": self.settings.devices,
            "invitationId": invitation.map(|i| &i.id)
        })
    }

    pub fn configure(&mut self, enabled: bool, relay: Option<String>) -> Result<()> {
        self.save(Settings {
            enabled,
            relay,
            ..self.settings.clone()
        })?;
        self.invitation = None;
        Ok(())
    }

    pub fn invite(&mut self) -> Result<Value> {
        ensure!(self.enabled() && self.settings.devices.len() < MAX_DEVICES);
        let code = hex::encode(rand::random::<[u8; 32]>());
        let id = hex::encode(rand::random::<[u8; 16]>());
        self.invitation = Some(Invitation {
            code: code.clone(),
            id: id.clone(),
            deadline: Instant::now() + PAIRING_TTL,
        });
        Ok(json!({
            "id": id, "code": code, "expiresAt": now() + PAIRING_TTL.as_millis() as u64,
            "serverId": self.key().public().to_string(), "relay": self.settings.relay
        }))
    }

    pub fn cancel(&mut self, id: &str) {
        if self
            .invitation
            .as_ref()
            .is_some_and(|invite| invite.id == id)
        {
            self.invitation = None;
        }
    }

    pub fn access(&self, id: &str) -> Option<CancellationToken> {
        self.settings
            .devices
            .iter()
            .find(|d| d.id == id)
            .map(|d| d.revoked.clone())
    }

    // The caller holds the registry lock across validation, persistence and consumption.
    pub fn pair(&mut self, id: String, request: PairRequest) -> Result<CancellationToken> {
        ensure!(
            self.enabled()
                && self.invitation.as_ref().is_some_and(
                    |invite| Instant::now() < invite.deadline && request.code == invite.code
                )
        );
        let name = request.name.trim();
        ensure!(
            !name.is_empty() && name.chars().count() <= 80 && !name.chars().any(char::is_control)
        );
        let token = if let Some(token) = self.access(&id) {
            token
        } else {
            let mut next = self.settings.clone();
            ensure!(next.devices.len() < MAX_DEVICES);
            let token = CancellationToken::new();
            next.devices.push(Device {
                id,
                name: name.into(),
                paired_at: now(),
                revoked: token.clone(),
            });
            self.save(next)?;
            token
        };
        self.invitation = None;
        Ok(token)
    }

    pub fn revoke(&mut self, id: &str) -> Result<()> {
        if let Some(token) = self.access(id) {
            let mut next = self.settings.clone();
            next.devices.retain(|d| d.id != id);
            self.save(next)?;
            token.cancel();
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn disabled_expired_replaced_and_cancelled_invitations_fail_closed() -> Result<()> {
        let dir = tempfile::tempdir()?;
        let mut registry = Registry::open(dir.path().into())?;
        assert!(registry.invite().is_err());
        registry.configure(true, None)?;
        let request = |invite: &Value| PairRequest {
            code: invite["code"].as_str().unwrap().into(),
            name: "Phone".into(),
        };
        let old = registry.invite()?;
        let current = registry.invite()?;
        assert!(registry.pair("one".into(), request(&old)).is_err());
        registry.cancel(current["id"].as_str().unwrap());
        assert!(registry.pair("one".into(), request(&current)).is_err());
        let expired = registry.invite()?;
        registry.invitation.as_mut().unwrap().deadline = Instant::now();
        assert!(registry.pair("one".into(), request(&expired)).is_err());
        let pending = registry.invite()?;
        registry.configure(false, None)?;
        registry.configure(true, None)?;
        assert!(registry.pair("one".into(), request(&pending)).is_err());
        assert!(registry.access("one").is_none());
        Ok(())
    }
}
