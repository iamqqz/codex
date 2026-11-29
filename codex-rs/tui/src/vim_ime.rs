//! Optional Windows IME synchronization for the Vim composer modes.
//!
//! This follows the `im-select` convention: remember the active IME before leaving Insert, use
//! English in Normal, and restore the remembered IME when entering Insert again. The connection is
//! disabled by default and requires an explicit `CODEX_VIM_IME_SWITCH=1`.

use std::io::BufRead;
use std::io::BufReader;
use std::io::Write;
use std::net::TcpStream;
use std::net::ToSocketAddrs;
use std::sync::OnceLock;
use std::sync::mpsc;
use std::thread;
use std::time::Duration;
use tracing::debug;

const CONNECT_TIMEOUT: Duration = Duration::from_millis(300);
const IO_TIMEOUT: Duration = Duration::from_millis(500);

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub(crate) enum VimComposerPhase {
    Disabled,
    Insert,
    Normal,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum ImeMode {
    Chinese,
    English,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum Request {
    EnterInsert,
    LeaveInsert,
    Restore,
}

struct DaemonConfig {
    host: String,
    port: u16,
    token: String,
}

impl DaemonConfig {
    fn from_env() -> Option<Self> {
        let enabled = std::env::var("CODEX_VIM_IME_SWITCH")
            .ok()
            .is_some_and(|value| {
                matches!(
                    value.to_ascii_lowercase().as_str(),
                    "1" | "true" | "yes" | "on"
                )
            });
        if !enabled {
            return None;
        }

        Some(Self {
            host: std::env::var("CODEX_VIM_IME_HOST").unwrap_or_else(|_| "127.0.0.1".to_string()),
            port: std::env::var("CODEX_VIM_IME_PORT")
                .ok()
                .and_then(|value| value.parse().ok())
                .unwrap_or(41234),
            token: std::env::var("CODEX_VIM_IME_TOKEN").unwrap_or_default(),
        })
    }
}

pub(crate) fn sync(previous: VimComposerPhase, current: VimComposerPhase) {
    let Some(request) = request_for(previous, current) else {
        return;
    };
    let Some(sender) = sender() else {
        return;
    };
    let _ = sender.send(request);
}

fn sender() -> Option<&'static mpsc::Sender<Request>> {
    static SENDER: OnceLock<Option<mpsc::Sender<Request>>> = OnceLock::new();
    SENDER
        .get_or_init(|| {
            let config = DaemonConfig::from_env()?;
            let (sender, receiver) = mpsc::channel();
            thread::Builder::new()
                .name("codex-vim-ime".to_string())
                .spawn(move || run_worker(config, receiver))
                .ok()?;
            Some(sender)
        })
        .as_ref()
}

fn request_for(previous: VimComposerPhase, current: VimComposerPhase) -> Option<Request> {
    if previous == current {
        return None;
    }
    match current {
        VimComposerPhase::Insert => Some(Request::EnterInsert),
        VimComposerPhase::Normal => Some(Request::LeaveInsert),
        VimComposerPhase::Disabled => Some(Request::Restore),
    }
}

fn run_worker(config: DaemonConfig, receiver: mpsc::Receiver<Request>) {
    let mut previous_insert_mode = None;
    while let Ok(request) = receiver.recv() {
        match request {
            Request::LeaveInsert => {
                let captured = set_english_and_capture_previous(&config);
                if captured.is_some() {
                    previous_insert_mode = captured;
                }
            }
            Request::EnterInsert | Request::Restore => {
                if let Some(mode) = previous_insert_mode {
                    set_mode(&config, mode);
                }
            }
        }
    }
}

fn connect(config: &DaemonConfig) -> Option<TcpStream> {
    let address = (config.host.as_str(), config.port)
        .to_socket_addrs()
        .ok()?
        .next()?;
    let stream = TcpStream::connect_timeout(&address, CONNECT_TIMEOUT).ok()?;
    stream.set_read_timeout(Some(IO_TIMEOUT)).ok()?;
    stream.set_write_timeout(Some(IO_TIMEOUT)).ok()?;
    stream.set_nodelay(true).ok()?;
    Some(stream)
}

fn handshake(stream: &mut TcpStream, token: &str) {
    if !token.is_empty() {
        let _ = writeln!(stream, "AUTH {token}");
    }
    let _ = writeln!(stream, "PING");
    let _ = writeln!(stream, "HELLO codex-vim 1");
    let _ = stream.flush();
}

fn send_line(stream: &mut TcpStream, line: &str) {
    let _ = writeln!(stream, "{line}");
    let _ = stream.flush();
}

fn read_mode(stream: &TcpStream) -> Option<ImeMode> {
    let reader = BufReader::new(stream.try_clone().ok()?);
    for line in reader.lines().take(/*n*/ 16) {
        match line.ok()?.trim() {
            "MODE zh" => return Some(ImeMode::Chinese),
            "MODE en" => return Some(ImeMode::English),
            line if line.starts_with("ERR ") => return None,
            _ => {}
        }
    }
    None
}

fn set_english_and_capture_previous(config: &DaemonConfig) -> Option<ImeMode> {
    let mut stream = connect(config)?;
    handshake(&mut stream, &config.token);
    send_line(&mut stream, "GET");
    let previous = read_mode(&stream);
    send_line(&mut stream, "SET en");
    debug!(
        ?previous,
        "captured Vim Insert IME state and switched Normal mode to English"
    );
    previous
}

fn set_mode(config: &DaemonConfig, mode: ImeMode) {
    let Some(mut stream) = connect(config) else {
        return;
    };
    handshake(&mut stream, &config.token);
    send_line(
        &mut stream,
        match mode {
            ImeMode::Chinese => "SET zh",
            ImeMode::English => "SET en",
        },
    );
    debug!(?mode, "restored Vim Insert IME state");
}

#[cfg(test)]
mod tests {
    use super::DaemonConfig;
    use super::ImeMode;
    use super::Request;
    use super::VimComposerPhase;
    use super::request_for;
    use super::set_english_and_capture_previous;
    use std::io::BufRead;
    use std::io::BufReader;
    use std::io::Write;
    use std::net::TcpListener;

    #[test]
    fn phase_transitions_drive_save_and_restore_requests() {
        assert_eq!(
            request_for(VimComposerPhase::Insert, VimComposerPhase::Normal),
            Some(Request::LeaveInsert)
        );
        assert_eq!(
            request_for(VimComposerPhase::Normal, VimComposerPhase::Insert),
            Some(Request::EnterInsert)
        );
        assert_eq!(
            request_for(VimComposerPhase::Normal, VimComposerPhase::Disabled),
            Some(Request::Restore)
        );
        assert_eq!(
            request_for(VimComposerPhase::Insert, VimComposerPhase::Insert),
            None
        );
    }

    #[test]
    fn daemon_protocol_captures_and_sets_english() {
        let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind fake daemon");
        let port = listener.local_addr().expect("fake daemon address").port();
        let server = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept client");
            let reader = BufReader::new(stream.try_clone().expect("clone stream"));
            let mut commands = reader.lines().map_while(Result::ok);
            assert!(commands.any(|line| line == "HELLO codex-vim 1"));
            assert_eq!(commands.next().as_deref(), Some("GET"));
            writeln!(stream, "MODE zh").expect("write mode");
            stream.flush().expect("flush mode");
            assert_eq!(commands.next().as_deref(), Some("SET en"));
        });

        let config = DaemonConfig {
            host: "127.0.0.1".to_string(),
            port,
            token: String::new(),
        };
        assert_eq!(
            set_english_and_capture_previous(&config),
            Some(ImeMode::Chinese)
        );
        server.join().expect("fake daemon");
    }
}
