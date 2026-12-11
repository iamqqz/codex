//! Optional Windows IME synchronization for the Vim composer modes.
//!
//! This follows the `im-select` convention: remember the active IME before leaving Insert, use
//! English in Normal, and restore the remembered IME when entering Insert again. The connection is
//! disabled by default and requires an explicit `CODEX_VIM_IME_SWITCH=1`.

use std::fs::File;
use std::fs::OpenOptions;
use std::io::BufRead;
use std::io::BufReader;
use std::io::Read;
use std::io::Write;
use std::net::TcpStream;
use std::net::ToSocketAddrs;
use std::path::PathBuf;
use std::sync::Mutex;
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
    StartSelection,
    EndSelection,
    Restore,
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum WorkerPhase {
    Disabled,
    Insert,
    Normal,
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
    send(request);
}

pub(crate) fn start_selection() {
    send(Request::StartSelection);
}

pub(crate) fn end_selection() {
    send(Request::EndSelection);
}

fn send(request: Request) {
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
    let mut selection_active = false;
    let mut selection_previous_mode = None;
    let mut phase = WorkerPhase::Disabled;
    while let Ok(request) = receiver.recv() {
        match request {
            Request::StartSelection => {
                if selection_active {
                    log_event("ignored duplicate StartSelection".to_string());
                    continue;
                }
                selection_active = true;
                let captured = set_english_and_capture_previous(&config);
                if captured.is_some() {
                    selection_previous_mode = captured;
                }
                log_event(format!(
                    "start-selection captured={selection_previous_mode:?} phase={phase:?}"
                ));
            }
            Request::EndSelection => {
                if !selection_active {
                    log_event("ignored EndSelection without StartSelection".to_string());
                    continue;
                }
                selection_active = false;
                if let Some(mode) = selection_previous_mode.take() {
                    let restored = set_mode(&config, mode);
                    log_event(format!(
                        "end-selection requested={mode:?} restored={restored} phase={phase:?}"
                    ));
                } else {
                    log_event(format!("end-selection has no saved mode phase={phase:?}"));
                }
            }
            Request::LeaveInsert => {
                if !transition_is_new(&mut phase, request) {
                    log_event(format!(
                        "ignored duplicate request {request:?} in phase {phase:?}"
                    ));
                    continue;
                }
                let captured = set_english_and_capture_previous(&config);
                if captured.is_some() {
                    previous_insert_mode = captured;
                }
                log_event(format!(
                    "leave-insert captured={previous_insert_mode:?} phase={phase:?}"
                ));
            }
            Request::EnterInsert | Request::Restore => {
                if !transition_is_new(&mut phase, request) {
                    log_event(format!(
                        "ignored duplicate request {request:?} in phase {phase:?}"
                    ));
                    continue;
                }
                if let Some(mode) = previous_insert_mode {
                    let restored = set_mode(&config, mode);
                    log_event(format!(
                        "enter-insert requested={mode:?} restored={restored} phase={phase:?}"
                    ));
                } else {
                    log_event(format!("enter-insert has no saved mode phase={phase:?}"));
                }
            }
        }
    }
}

fn transition_is_new(phase: &mut WorkerPhase, request: Request) -> bool {
    let next = match request {
        Request::EnterInsert => WorkerPhase::Insert,
        Request::LeaveInsert => WorkerPhase::Normal,
        Request::Restore => WorkerPhase::Disabled,
        Request::StartSelection | Request::EndSelection => return false,
    };
    if *phase == next {
        return false;
    }
    *phase = next;
    true
}

fn log_event(message: String) {
    static LOG: OnceLock<Option<Mutex<File>>> = OnceLock::new();
    let Some(log) = LOG
        .get_or_init(|| {
            let home = std::env::var_os("CODEX_HOME")
                .map(PathBuf::from)
                .or_else(|| {
                    std::env::var_os("USERPROFILE").map(|path| PathBuf::from(path).join(".codex"))
                })?;
            OpenOptions::new()
                .create(true)
                .append(true)
                .open(home.join("vim-ime.log"))
                .ok()
                .map(Mutex::new)
        })
        .as_ref()
    else {
        return;
    };
    if let Ok(mut file) = log.lock() {
        let _ = writeln!(file, "{message}");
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

fn handshake(stream: &mut TcpStream, token: &str) -> Option<BufReader<TcpStream>> {
    if !token.is_empty() {
        let _ = writeln!(stream, "AUTH {token}");
    }
    let _ = writeln!(stream, "PING");
    let _ = writeln!(stream, "HELLO codex-vim 1");
    let _ = stream.flush();
    let mut reader = BufReader::new(stream.try_clone().ok()?);
    for line in reader.by_ref().lines().take(/*n*/ 16) {
        match line.ok()?.trim() {
            "OK ime-qiao 1" => return Some(reader),
            line if line.starts_with("ERR ") => return None,
            _ => {}
        }
    }
    None
}

fn send_line(stream: &mut TcpStream, line: &str) {
    let _ = writeln!(stream, "{line}");
    let _ = stream.flush();
}

fn read_mode(reader: &mut BufReader<TcpStream>) -> Option<ImeMode> {
    for line in reader.by_ref().lines().take(/*n*/ 16) {
        match line.ok()?.trim() {
            "MODE zh" => return Some(ImeMode::Chinese),
            "MODE en" => return Some(ImeMode::English),
            line if line.starts_with("ERR ") => return None,
            _ => {}
        }
    }
    None
}

fn read_ok(reader: &mut BufReader<TcpStream>) -> bool {
    for line in reader.by_ref().lines().take(/*n*/ 16) {
        let Ok(line) = line else {
            return false;
        };
        match line.trim() {
            "OK" => return true,
            line if line.starts_with("ERR ") => return false,
            _ => {}
        }
    }
    false
}

fn set_english_and_capture_previous(config: &DaemonConfig) -> Option<ImeMode> {
    let mut stream = connect(config)?;
    let mut reader = handshake(&mut stream, &config.token)?;
    send_line(&mut stream, "GET");
    let previous = read_mode(&mut reader);
    send_line(&mut stream, "SET en");
    let switched = read_ok(&mut reader);
    debug!(
        ?previous,
        switched, "captured Vim Insert IME state and switched Normal mode to English"
    );
    log_event(format!(
        "daemon capture previous={previous:?} switched_english={switched}"
    ));
    previous
}

fn set_mode(config: &DaemonConfig, mode: ImeMode) -> bool {
    let Some(mut stream) = connect(config) else {
        return false;
    };
    let Some(mut reader) = handshake(&mut stream, &config.token) else {
        return false;
    };
    send_line(
        &mut stream,
        match mode {
            ImeMode::Chinese => "SET zh",
            ImeMode::English => "SET en",
        },
    );
    let restored = read_ok(&mut reader);
    debug!(?mode, restored, "restored Vim Insert IME state");
    restored
}

#[cfg(test)]
mod tests {
    use super::DaemonConfig;
    use super::ImeMode;
    use super::Request;
    use super::VimComposerPhase;
    use super::WorkerPhase;
    use super::request_for;
    use super::run_worker;
    use super::set_english_and_capture_previous;
    use super::transition_is_new;
    use std::io::BufRead;
    use std::io::BufReader;
    use std::io::Write;
    use std::net::TcpListener;
    use std::sync::mpsc;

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
            assert_eq!(commands.next().as_deref(), Some("PING"));
            assert!(commands.any(|line| line == "HELLO codex-vim 1"));
            writeln!(stream, "PONG").expect("write pong");
            writeln!(stream, "OK ime-qiao 1").expect("write hello response");
            stream.flush().expect("flush handshake");
            assert_eq!(commands.next().as_deref(), Some("GET"));
            writeln!(stream, "MODE zh").expect("write mode");
            stream.flush().expect("flush mode");
            assert_eq!(commands.next().as_deref(), Some("SET en"));
            writeln!(stream, "OK").expect("write set response");
            stream.flush().expect("flush set response");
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

    #[test]
    fn duplicate_requests_do_not_recapture_or_restore() {
        let mut phase = WorkerPhase::Disabled;
        assert!(transition_is_new(&mut phase, Request::LeaveInsert));
        assert!(!transition_is_new(&mut phase, Request::LeaveInsert));
        assert!(transition_is_new(&mut phase, Request::EnterInsert));
        assert!(!transition_is_new(&mut phase, Request::EnterInsert));
        assert!(transition_is_new(&mut phase, Request::LeaveInsert));
        assert!(transition_is_new(&mut phase, Request::Restore));
    }

    #[test]
    fn selection_captures_once_and_restores_its_entry_mode() {
        for (initial_mode, expected_mode) in [("zh", ImeMode::Chinese), ("en", ImeMode::English)] {
            let listener = TcpListener::bind(("127.0.0.1", 0)).expect("bind fake daemon");
            let port = listener.local_addr().expect("fake daemon address").port();
            let server = std::thread::spawn(move || {
                serve_selection_start(&listener, initial_mode);
                serve_selection_end(&listener, expected_mode);
            });

            let config = DaemonConfig {
                host: "127.0.0.1".to_string(),
                port,
                token: String::new(),
            };
            let (sender, receiver) = mpsc::channel();
            sender
                .send(Request::StartSelection)
                .expect("start selection");
            sender
                .send(Request::StartSelection)
                .expect("duplicate start");
            sender.send(Request::EndSelection).expect("end selection");
            sender.send(Request::EndSelection).expect("duplicate end");
            drop(sender);

            run_worker(config, receiver);
            server.join().expect("fake daemon");
        }
    }

    fn serve_selection_start(listener: &TcpListener, mode: &str) {
        let (mut stream, _) = listener.accept().expect("accept start client");
        let reader = BufReader::new(stream.try_clone().expect("clone start stream"));
        let mut commands = reader.lines().map_while(Result::ok);
        assert_eq!(commands.next().as_deref(), Some("PING"));
        assert_eq!(commands.next().as_deref(), Some("HELLO codex-vim 1"));
        writeln!(stream, "PONG").expect("write pong");
        writeln!(stream, "OK ime-qiao 1").expect("write hello response");
        stream.flush().expect("flush start handshake");
        assert_eq!(commands.next().as_deref(), Some("GET"));
        writeln!(stream, "MODE {mode}").expect("write mode");
        stream.flush().expect("flush mode");
        assert_eq!(commands.next().as_deref(), Some("SET en"));
        writeln!(stream, "OK").expect("write set response");
        stream.flush().expect("flush start response");
    }

    fn serve_selection_end(listener: &TcpListener, mode: ImeMode) {
        let (mut stream, _) = listener.accept().expect("accept end client");
        let reader = BufReader::new(stream.try_clone().expect("clone end stream"));
        let mut commands = reader.lines().map_while(Result::ok);
        assert_eq!(commands.next().as_deref(), Some("PING"));
        assert_eq!(commands.next().as_deref(), Some("HELLO codex-vim 1"));
        writeln!(stream, "PONG").expect("write pong");
        writeln!(stream, "OK ime-qiao 1").expect("write hello response");
        stream.flush().expect("flush end handshake");
        assert_eq!(
            commands.next().as_deref(),
            Some(match mode {
                ImeMode::Chinese => "SET zh",
                ImeMode::English => "SET en",
            })
        );
        writeln!(stream, "OK").expect("write restore response");
        stream.flush().expect("flush restore response");
    }
}
