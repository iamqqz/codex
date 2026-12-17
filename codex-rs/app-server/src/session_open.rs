//! Live ownership for conversations opened by an application connection.
//!
//! The OS file lock is authoritative. The adjacent JSON file only describes the
//! current holder so another process can explain a conflict. Stale descriptions
//! are ignored whenever the corresponding lock can be acquired.

use codex_app_server_protocol::ThreadOpenEntry;
use codex_app_server_protocol::ThreadOpener;
use codex_protocol::ThreadId;
use serde::Deserialize;
use serde::Serialize;
use std::collections::HashMap;
use std::collections::HashSet;
use std::fs;
use std::fs::File;
use std::fs::OpenOptions;
use std::io;
use std::io::Seek;
use std::io::SeekFrom;
use std::io::Write;
use std::path::PathBuf;
use std::sync::Arc;
use std::sync::Mutex;
use std::sync::PoisonError;

use crate::transport::ConnectionId;

const OPEN_LOCK_DIR: &str = "thread-open-locks";

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
struct StoredOpener {
    application: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    version: Option<String>,
}

struct HeldSession {
    connection_id: ConnectionId,
    opener: StoredOpener,
    pending: usize,
    successful: bool,
    connection_closed: bool,
    _lock: File,
}

#[derive(Default)]
struct RegistryState {
    held: HashMap<ThreadId, HeldSession>,
}

struct RegistryInner {
    directory: PathBuf,
    state: Mutex<RegistryState>,
}

#[derive(Clone)]
pub(crate) struct SessionOpenRegistry {
    inner: Arc<RegistryInner>,
}

#[derive(Debug)]
pub(crate) enum ClaimError {
    AlreadyOpen(ThreadOpener),
    Io(io::Error),
}

impl std::fmt::Display for ClaimError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::AlreadyOpen(opener) => write!(
                formatter,
                "conversation is already open in {}",
                opener.application
            ),
            Self::Io(error) => error.fmt(formatter),
        }
    }
}

impl std::error::Error for ClaimError {}

pub(crate) struct SessionClaim {
    inner: Arc<RegistryInner>,
    thread_id: ThreadId,
    connection_id: ConnectionId,
    rollback: bool,
}

impl SessionClaim {
    pub(crate) fn commit(mut self) {
        let owns_claim = self.rollback;
        self.rollback = false;
        if !owns_claim {
            return;
        }
        let mut state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if let Some(session) = state.held.get_mut(&self.thread_id)
            && session.connection_id == self.connection_id
        {
            session.pending = session.pending.saturating_sub(1);
            session.successful = true;
            if session.pending == 0 && session.connection_closed {
                release_held(&mut state, self.thread_id, &self.inner);
            }
        }
    }
}

impl Drop for SessionClaim {
    fn drop(&mut self) {
        if !self.rollback {
            return;
        }
        let mut state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if state
            .held
            .get(&self.thread_id)
            .is_some_and(|session| session.connection_id == self.connection_id)
        {
            let should_release = {
                let session = state.held.get_mut(&self.thread_id).expect("checked above");
                session.pending = session.pending.saturating_sub(1);
                session.pending == 0 && (!session.successful || session.connection_closed)
            };
            if should_release {
                release_held(&mut state, self.thread_id, &self.inner);
            }
        }
    }
}

impl SessionOpenRegistry {
    pub(crate) fn new(codex_home: &std::path::Path) -> Self {
        Self {
            inner: Arc::new(RegistryInner {
                directory: codex_home.join(OPEN_LOCK_DIR),
                state: Mutex::new(RegistryState::default()),
            }),
        }
    }

    pub(crate) fn claim(
        &self,
        thread_id: ThreadId,
        connection_id: ConnectionId,
        client_name: Option<&str>,
        client_version: Option<&str>,
    ) -> Result<SessionClaim, ClaimError> {
        let mut state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if let Some(existing) = state.held.get(&thread_id) {
            if existing.connection_id == connection_id {
                state
                    .held
                    .get_mut(&thread_id)
                    .expect("checked above")
                    .pending += 1;
                return Ok(SessionClaim {
                    inner: Arc::clone(&self.inner),
                    thread_id,
                    connection_id,
                    rollback: true,
                });
            }
            return Err(ClaimError::AlreadyOpen(public_opener(
                &existing.opener,
                /*is_current_connection*/ false,
            )));
        }

        let lock = self.open_lock(thread_id).map_err(ClaimError::Io)?;
        match lock.try_lock() {
            Ok(()) => {}
            Err(fs::TryLockError::WouldBlock) => {
                let opener = read_stored_opener(&self.opener_path(thread_id))
                    .map(|opener| public_opener(&opener, /*is_current_connection*/ false))
                    .unwrap_or_else(unknown_opener);
                return Err(ClaimError::AlreadyOpen(opener));
            }
            Err(fs::TryLockError::Error(error)) => return Err(ClaimError::Io(error)),
        }

        let opener = StoredOpener {
            application: application_name(client_name),
            version: client_version
                .map(str::trim)
                .filter(|version| !version.is_empty())
                .map(str::to_owned),
        };
        write_stored_opener(&self.opener_path(thread_id), &opener).map_err(ClaimError::Io)?;
        state.held.insert(
            thread_id,
            HeldSession {
                connection_id,
                opener,
                pending: 1,
                successful: false,
                connection_closed: false,
                _lock: lock,
            },
        );
        Ok(SessionClaim {
            inner: Arc::clone(&self.inner),
            thread_id,
            connection_id,
            rollback: true,
        })
    }

    pub(crate) fn release(&self, thread_id: ThreadId, connection_id: ConnectionId) -> bool {
        let mut state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if state
            .held
            .get(&thread_id)
            .is_some_and(|session| session.connection_id == connection_id && session.pending == 0)
        {
            release_held(&mut state, thread_id, &self.inner);
            return true;
        }
        if let Some(session) = state.held.get_mut(&thread_id)
            && session.connection_id == connection_id
        {
            // A resume/start is still in flight. Keep the OS lock until that
            // operation commits or rolls back so another connection cannot
            // enter halfway through loading the same conversation.
            session.connection_closed = true;
        }
        false
    }

    pub(crate) fn release_connection(&self, connection_id: ConnectionId) -> Vec<ThreadId> {
        let mut state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        let mut thread_ids = Vec::new();
        for (&thread_id, session) in &mut state.held {
            if session.connection_id != connection_id {
                continue;
            }
            if session.pending > 0 {
                session.connection_closed = true;
            } else {
                thread_ids.push(thread_id);
            }
        }
        for thread_id in &thread_ids {
            release_held(&mut state, *thread_id, &self.inner);
        }
        thread_ids
    }

    pub(crate) fn opener(
        &self,
        thread_id: ThreadId,
        requesting_connection: Option<ConnectionId>,
    ) -> Option<ThreadOpener> {
        let state = self
            .inner
            .state
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        if let Some(existing) = state.held.get(&thread_id) {
            return Some(public_opener(
                &existing.opener,
                requesting_connection == Some(existing.connection_id),
            ));
        }
        drop(state);
        self.inspect_external(thread_id, requesting_connection)
    }

    pub(crate) fn list(&self, requesting_connection: ConnectionId) -> Vec<ThreadOpenEntry> {
        let local_thread_ids = self
            .inner
            .state
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .held
            .keys()
            .copied()
            .collect::<HashSet<_>>();
        let mut thread_ids = local_thread_ids;
        if let Ok(entries) = fs::read_dir(&self.inner.directory) {
            for entry in entries.flatten() {
                let Some(file_name) = entry.file_name().to_str().map(str::to_owned) else {
                    continue;
                };
                let Some(thread_id) = file_name.strip_suffix(".lock") else {
                    continue;
                };
                if let Ok(thread_id) = ThreadId::from_string(thread_id) {
                    thread_ids.insert(thread_id);
                }
            }
        }

        let mut data = thread_ids
            .into_iter()
            .filter_map(|thread_id| {
                self.opener(thread_id, Some(requesting_connection))
                    .map(|opener| ThreadOpenEntry {
                        thread_id: thread_id.to_string(),
                        opener,
                    })
            })
            .collect::<Vec<_>>();
        data.sort_by(|left, right| left.thread_id.cmp(&right.thread_id));
        data
    }

    fn inspect_external(
        &self,
        thread_id: ThreadId,
        _requesting_connection: Option<ConnectionId>,
    ) -> Option<ThreadOpener> {
        let Ok(lock) = self.open_lock_existing(thread_id) else {
            return None;
        };
        match lock.try_lock() {
            Ok(()) => None,
            Err(fs::TryLockError::WouldBlock) => Some(
                read_stored_opener(&self.opener_path(thread_id))
                    .map(|opener| {
                        public_opener(&opener, /*is_current_connection*/ false)
                    })
                    .unwrap_or_else(unknown_opener),
            ),
            Err(fs::TryLockError::Error(_)) => None,
        }
    }

    fn open_lock(&self, thread_id: ThreadId) -> io::Result<File> {
        fs::create_dir_all(&self.inner.directory)?;
        OpenOptions::new()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(self.lock_path(thread_id))
    }

    fn open_lock_existing(&self, thread_id: ThreadId) -> io::Result<File> {
        OpenOptions::new()
            .read(true)
            .write(true)
            .open(self.lock_path(thread_id))
    }

    fn lock_path(&self, thread_id: ThreadId) -> PathBuf {
        self.inner.directory.join(format!("{thread_id}.lock"))
    }

    fn opener_path(&self, thread_id: ThreadId) -> PathBuf {
        self.inner.directory.join(format!("{thread_id}.json"))
    }
}

fn application_name(client_name: Option<&str>) -> String {
    let Some(client_name) = client_name.map(str::trim).filter(|name| !name.is_empty()) else {
        return "Codex application".to_string();
    };
    match client_name.to_ascii_lowercase().as_str() {
        "codex-tui" | "codex_cli" | "codex-cli" => "Codex CLI".to_string(),
        "codex desktop" | "codex-desktop" | "codex_desktop" => "Codex Desktop".to_string(),
        "codex_vscode" | "codex-vscode" => "Codex VS Code extension".to_string(),
        _ => client_name.to_string(),
    }
}

fn public_opener(opener: &StoredOpener, is_current_connection: bool) -> ThreadOpener {
    ThreadOpener {
        application: opener.application.clone(),
        version: opener.version.clone(),
        is_current_connection,
    }
}

fn unknown_opener() -> ThreadOpener {
    ThreadOpener {
        application: "another Codex application".to_string(),
        version: None,
        is_current_connection: false,
    }
}

fn read_stored_opener(path: &std::path::Path) -> Option<StoredOpener> {
    let contents = fs::read_to_string(path).ok()?;
    serde_json::from_str(&contents).ok()
}

fn write_stored_opener(path: &std::path::Path, opener: &StoredOpener) -> io::Result<()> {
    let mut file = OpenOptions::new()
        .create(true)
        .write(true)
        .truncate(true)
        .open(path)?;
    file.seek(SeekFrom::Start(0))?;
    serde_json::to_writer(&mut file, opener).map_err(io::Error::other)?;
    file.write_all(b"\n")?;
    file.flush()
}

fn release_held(state: &mut RegistryState, thread_id: ThreadId, inner: &RegistryInner) {
    let Some(session) = state.held.remove(&thread_id) else {
        return;
    };
    let _ = OpenOptions::new()
        .write(true)
        .truncate(true)
        .open(inner.directory.join(format!("{thread_id}.json")));
    drop(session);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn second_process_claim_reports_the_live_opener() {
        let home = tempfile::tempdir().expect("temp home");
        let first = SessionOpenRegistry::new(home.path());
        let second = SessionOpenRegistry::new(home.path());
        let thread_id = ThreadId::new();
        let claim = first
            .claim(thread_id, ConnectionId(1), Some("codex-tui"), Some("1.2.3"))
            .expect("first claim");

        let opener = match second.claim(thread_id, ConnectionId(2), Some("Codex Desktop"), None) {
            Err(ClaimError::AlreadyOpen(opener)) => opener,
            Err(error) => panic!("expected a holder conflict, got {error}"),
            Ok(_) => panic!("second process must be rejected"),
        };
        assert_eq!(opener.application, "Codex CLI");
        assert_eq!(opener.version.as_deref(), Some("1.2.3"));

        claim.commit();
    }

    #[test]
    fn stale_description_is_not_reported_after_the_lock_is_released() {
        let home = tempfile::tempdir().expect("temp home");
        let first = SessionOpenRegistry::new(home.path());
        let second = SessionOpenRegistry::new(home.path());
        let thread_id = ThreadId::new();
        let first_claim = first
            .claim(thread_id, ConnectionId(1), Some("codex-tui"), None)
            .expect("first claim");
        first.release(thread_id, ConnectionId(1));
        drop(first_claim);
        assert!(first.claim(thread_id, ConnectionId(2), None, None).is_ok());
        first.release(thread_id, ConnectionId(2));
        assert!(second.opener(thread_id, Some(ConnectionId(3))).is_none());
    }

    #[test]
    fn disconnect_keeps_an_in_flight_claim_until_it_commits_or_aborts() {
        let home = tempfile::tempdir().expect("temp home");
        let first = SessionOpenRegistry::new(home.path());
        let second = SessionOpenRegistry::new(home.path());
        let thread_id = ThreadId::new();
        let claim = first
            .claim(thread_id, ConnectionId(1), Some("codex-tui"), None)
            .expect("first claim");

        assert!(first.release_connection(ConnectionId(1)).is_empty());
        assert!(matches!(
            second.claim(thread_id, ConnectionId(2), None, None),
            Err(ClaimError::AlreadyOpen(_))
        ));

        claim.commit();
        assert!(second.claim(thread_id, ConnectionId(2), None, None).is_ok());
    }
}
